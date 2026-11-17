#!/usr/bin/env node
/**
 * Summarize one DSH session transcript: turns, steps, tool calls, retries, failures.
 *
 * Sessions live at ~/.dsh/sessions/<workspace>/session-<id>/session.v4.jsonl.zstd and
 * are stored as concatenated zstd frames (one per append), which is why this reads the
 * frames rather than calling a single decompress.
 *
 * Usage:
 *   node scripts/check-session.mjs <session-id-or-prefix>
 *   node scripts/check-session.mjs --latest [--workspace <substring>]
 *
 * Exit codes: 0 clean, 1 a turn failed, 2 session not found / unreadable.
 */
import { readdirSync, readFileSync, statSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { zstdDecompressSync } from 'node:zlib'

const MAGIC = Buffer.from([0x28, 0xb5, 0x2f, 0xfd])
const ROOT = join(homedir(), '.dsh', 'sessions')

function decode(file) {
  const buf = readFileSync(file)
  const starts = []
  for (let i = 0; i <= buf.length - 4; i += 1) {
    if (buf[i] === 0x28 && buf[i + 1] === 0xb5 && buf[i + 2] === 0x2f && buf[i + 3] === 0xfd) starts.push(i)
  }
  let text = ''
  for (let k = 0; k < starts.length; k += 1) {
    const from = starts[k]
    const to = k + 1 < starts.length ? starts[k + 1] : buf.length
    try { text += zstdDecompressSync(buf.subarray(from, to)).toString('utf8') } catch { /* partial frame */ }
  }
  return text
}

function findSession(wanted) {
  const candidates = []
  for (const workspace of readdirSync(ROOT)) {
    const dir = join(ROOT, workspace)
    let entries
    try { entries = readdirSync(dir) } catch { continue }
    for (const entry of entries) {
      const file = join(dir, entry, 'session.v4.jsonl.zstd')
      let stat
      try { stat = statSync(file) } catch { continue }
      candidates.push({ entry, workspace, file, mtime: stat.mtimeMs, size: stat.size })
    }
  }
  if (wanted === '--latest') {
    const workspaceFilter = process.argv.includes('--workspace')
      ? process.argv[process.argv.indexOf('--workspace') + 1]
      : undefined
    const pool = candidates
      .filter((c) => (workspaceFilter ? c.workspace.includes(workspaceFilter) : true))
      .sort((a, b) => b.mtime - a.mtime)
    return pool[0]
  }
  return candidates
    .filter((c) => c.entry.includes(wanted))
    .sort((a, b) => b.mtime - a.mtime)[0]
}

const arg = process.argv[2]
if (!arg || arg.startsWith('--') && arg !== '--latest') {
  console.error('usage: node scripts/check-session.mjs <session-id-or-prefix> | --latest [--workspace <substring>]')
  process.exit(2)
}

const found = findSession(arg)
if (!found) {
  console.error(`no session matching ${arg} under ${ROOT}`)
  process.exit(2)
}

const lines = decode(found.file).split('\n').filter(Boolean)
const events = []
for (const line of lines) {
  try { events.push(JSON.parse(line)) } catch { /* torn tail */ }
}

const header = events.find((e) => e.type === 'session') ?? {}
const turns = events.filter((e) => e.type === 'turn/end')
const steps = events.filter((e) => e.type === 'step/end')
const toolCalls = events.filter((e) => e.type === 'tool/call')
const retries = events.filter((e) => e.type === 'llm/retry')
const failures = events.filter((e) => e.type === 'turn/end' && (e.data?.reason?.kind === 'error' || e.data?.reason?.error))
const attempts = events.filter((e) => e.type === 'assistant/attempt')

const toolCounts = new Map()
for (const call of toolCalls) {
  const name = call.data?.name ?? call.data?.tool ?? 'unknown'
  toolCounts.set(name, (toolCounts.get(name) ?? 0) + 1)
}

const first = header.createdAt ? new Date(header.createdAt) : undefined
const last = events.length > 0 ? new Date(events[events.length - 1].time ?? Date.now()) : undefined
const duration = first && last ? Math.round((last - first) / 1000) : undefined

console.log(`session   ${header.id ?? found.entry}`)
console.log(`workspace ${header.cwd ?? found.workspace}`)
console.log(`created   ${first ? first.toISOString() : '?'}   span ${duration ?? '?'}s   transcript ${found.size}B`)
console.log(`turns=${turns.length} steps=${steps.length} model-attempts=${attempts.length} tool-calls=${toolCalls.length} retries=${retries.length} failures=${failures.length}`)
if (toolCounts.size > 0) {
  console.log(`tools     ${[...toolCounts.entries()].map(([n, c]) => `${n}×${c}`).join(', ')}`)
}
for (const attempt of attempts) {
  const failure = attempt.data?.stream?.find?.((c) => c?.chunk?.finish?.reason?.failure)?.chunk?.finish?.reason?.failure
  if (failure) console.log(`  ! step ${attempt.data?.step}: ${failure.code ?? '?'} ${String(failure.message ?? '').slice(0, 140)}`)
}
if (failures.length > 0) {
  for (const failure of failures) {
    const reason = failure.data?.reason ?? {}
    console.log(`  ✗ turn ${failure.data?.turn}: ${reason.error?.code ?? '?'} ${String(reason.error?.message ?? '').slice(0, 200)}`)
  }
}
const lastTurn = turns[turns.length - 1]
console.log(`last turn ${lastTurn?.data?.turn ?? '?'} ended: ${lastTurn?.data?.reason?.kind ?? 'unknown'}`)
process.exit(failures.length > 0 ? 1 : 0)
