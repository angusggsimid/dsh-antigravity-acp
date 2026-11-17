#!/usr/bin/env bash
# Antigravity ACP: the host-side baseline the plugin expects from the machine
# that runs `agy acp`. Idempotent; run as root (or through sudo).
#
# Why this exists. One ACP worker is cheap, but every client reconnect can leave
# one behind, and a small VM has no room for that. The incident this was written
# for: a 1.6 GB instance with no swap retried one stale forward 1336 times, ran
# out of memory, and then sat for two hours accepting TCP without ever sending
# an SSH banner. Nothing on the host acted, so a person had to notice and reboot.
#
# This installs a guard that acts on its own, every minute:
#   1. swap with a low swappiness, so pressure slows the host instead of freezing it
#   2. capped journald and rotated guard log, so disk pressure cannot build up
#   3. reaps `agy acp` processes whose parent (the front, or its sshd) is gone
#   4. frees memory by ending the largest `agy acp` process when the host is nearly out
#   5. restarts sshd when it stops answering on port 22
#   6. reboots, as the last resort, when memory is critical and sshd is already gone
#
# Every action is written to /var/log/antigravity-guard.log; an untouched line is
# `status=ok ... actions=0`.

set -euo pipefail

SWAP_FILE="${SWAP_FILE:-/swapfile}"
SWAP_SIZE="${SWAP_SIZE:-2G}"
GUARD_LOG="/var/log/antigravity-guard.log"
GUARD_BIN="/usr/local/sbin/antigravity-guard"
STATE_DIR="/run/antigravity-guard"
MEM_WARN_MB="${MEM_WARN_MB:-200}"
MEM_FREE_MB="${MEM_FREE_MB:-400}"
# One `agy acp` front per host. A front is one SSH client; the session workers it
# forks under `--process-per-session` are children and are never counted as
# capacity, and never killed on their own. A second *front* is a leaked SSH
# session, not more capacity.
AGY_MAX="${AGY_MAX:-1}"
MEM_REBOOT_MB="${MEM_REBOOT_MB:-80}"
DISK_WARN_PCT="${DISK_WARN_PCT:-85}"
SSHD_PROBE_TIMEOUT="${SSHD_PROBE_TIMEOUT:-4}"

say() { printf '[server-guard] %s\n' "$*"; }

if [ "$(id -u)" -ne 0 ]; then
  say "needs root: re-run with sudo"
  exit 1
fi

# ---------------------------------------------------------------- 1. swap
if swapon --show 2>/dev/null | grep -q .; then
  say "swap already active, left alone"
else
  if [ -f "$SWAP_FILE" ]; then
    say "$SWAP_FILE exists, activating it"
  else
    say "creating $SWAP_SIZE swap at $SWAP_FILE"
    if ! fallocate -l "$SWAP_SIZE" "$SWAP_FILE" 2>/dev/null; then
      dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$(numfmt --from=iec "$SWAP_SIZE" | awk '{print int($1/1048576)}')" status=none
    fi
    chmod 600 "$SWAP_FILE"
    mkswap "$SWAP_FILE" >/dev/null
  fi
  swapon "$SWAP_FILE"
  grep -qs "^$SWAP_FILE" /etc/fstab || printf '%s none swap sw 0 0\n' "$SWAP_FILE" >> /etc/fstab
  say "swap active"
fi
install -d /etc/sysctl.d
cat > /etc/sysctl.d/99-antigravity-guard.conf <<'EOF'
vm.swappiness = 10
vm.vfs_cache_pressure = 50
EOF
sysctl --system >/dev/null

# A dead client used to leave its sshd session, and the agy process under it,
# until the host was rebooted. Two missed keepalives and the session is closed.
if grep -q 'sshd_config.d' /etc/ssh/sshd_config 2>/dev/null; then
  cat > /etc/ssh/sshd_config.d/99-antigravity-keepalive.conf <<'EOF'
ClientAliveInterval 30
ClientAliveCountMax 3
EOF
  if sshd -t 2>/dev/null; then
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
    say "sshd keepalive: 30s x 3"
  else
    say "sshd config rejected the keepalive drop-in; left it in place for inspection"
  fi
fi

# --------------------------------------------------------- 2. log budgets
install -d /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/50-antigravity-guard.conf <<'EOF'
[Journal]
SystemMaxUse=200M
SystemKeepFree=1G
EOF
systemctl restart systemd-journald

# ------------------------------------------------ 3. kernel watchdog
# The guard above runs in userspace. If userspace itself stops — which is what a
# memory freeze looks like — nothing scheduled can act. softdog is a kernel timer
# that systemd pings; when the pings stop, the machine resets itself, and it works
# even when no process can run.
if modprobe softdog 2>/dev/null && [ -c /dev/watchdog ]; then
  echo softdog > /etc/modules-load.d/antigravity-watchdog.conf
  install -d /etc/systemd/system.conf.d
  cat > /etc/systemd/system.conf.d/50-antigravity-watchdog.conf <<EOF
[Manager]
RuntimeWatchdogSec=${WATCHDOG_SEC:-120s}
RebootWatchdogSec=5min
ShutdownWatchdogSec=5min
EOF
  # The manager only re-reads these on reexec; the setting is live right after.
  systemctl daemon-reexec
  WATCHDOG_LINE="watchdog: softdog, RuntimeWatchdogSec=${WATCHDOG_SEC:-120s}"
else
  WATCHDOG_LINE="watchdog: no softdog module, userspace hangs cannot self-reset"
  say "$WATCHDOG_LINE"
fi

# ------------------------------------------------------------ 4. the guard
cat > "$GUARD_BIN" <<EOF
#!/usr/bin/env bash
# Written by server-guard. Acts on the host by itself; nothing here waits for a
# person. One line per run in \$LOG, plus one line per action taken.
set -uo pipefail
LOG='$GUARD_LOG'
STATE='$STATE_DIR'
MEM_WARN_MB='$MEM_WARN_MB'
MEM_FREE_MB='$MEM_FREE_MB'
AGY_MAX='$AGY_MAX'
MEM_REBOOT_MB='$MEM_REBOOT_MB'
DISK_WARN_PCT='$DISK_WARN_PCT'
SSHD_PROBE_TIMEOUT='$SSHD_PROBE_TIMEOUT'
mkdir -p "\$STATE" 2>/dev/null

actions=0
notes=''
note() { notes="\${notes}\$1 "; }
act() { actions=\$((actions + 1)); printf '%s action=%s\n' "\$(date -Is)" "\$1" >> "\$LOG"; }

mem_avail=\$(awk '/^MemAvailable:/{print int(\$2/1024)}' /proc/meminfo)
swap_total=\$(awk '/^SwapTotal:/{print int(\$2/1024)}' /proc/meminfo)
swap_free=\$(awk '/^SwapFree:/{print int(\$2/1024)}' /proc/meminfo)
swap_used=\$((swap_total - swap_free))
read -r load1 _ < /proc/loadavg
disk_used=\$(df -P / | awk 'NR==2{gsub("%","",\$5); print \$5}')
iowait=\$(vmstat 1 2 2>/dev/null | tail -1 | awk '{print \$16}')

# sshd answers on port 22 with a banner, or it does not. This is the exact test
# that failed during the incident, and it needs no key.
banner=ok
if ! timeout "\$SSHD_PROBE_TIMEOUT" bash -c 'exec 3<>/dev/tcp/127.0.0.1/22 && IFS= read -r -t 3 line <&3 && [[ \$line == SSH-* ]]' 2>/dev/null; then
  banner=dead
fi

# ---- processes: fronts are clients, workers are their children
#
# agy acp --process-per-session forks one worker per ACP session, and a worker's
# command line is identical to the front's. Counting agy acp therefore counted
# workers as clients: two open sessions meant agy=3 > AGY_MAX=1, and the guard
# ended the two workers — killing sessions that a live client was still using.
# A pid counts only when its argv really is agy acp, so a shell that merely
# mentions the words (an ops command, this script) is not mistaken for a client.
AGY_RE='(^|/)agy acp( |\$)'
agy_pids=\$(pgrep -f "\$AGY_RE" 2>/dev/null || true)
agy=0; fronts=0; workers=0; orphan=0; reaped=0; killed_heavy=0
front_pids=''
# Walk up the ancestry instead of trusting one ppid hop: today a worker is a
# direct child of its front, but classifying a worker as a front is the exact
# mistake that killed live sessions, so the check must not depend on that detail.
has_agy_ancestor() {
  local up=\$1 hops=0
  while [ "\$hops" -lt 8 ] && [ "\${up:-0}" != "0" ] && [ "\$up" != "1" ]; do
    printf '%s\n' \$agy_pids | grep -qx "\$up" && return 0
    up=\$(awk '{print \$4}' "/proc/\$up/stat" 2>/dev/null || echo 1)
    hops=\$((hops + 1))
  done
  return 1
}
for pid in \$agy_pids; do
  agy=\$((agy + 1))
  ppid=\$(awk '{print \$4}' "/proc/\$pid/stat" 2>/dev/null || echo 1)
  if [ "\${ppid:-1}" = "1" ]; then
    orphan=\$((orphan + 1))
    kill -TERM "\$pid" 2>/dev/null && { reaped=\$((reaped + 1)); act "reaped-orphan pid=\$pid"; }
    continue
  fi
  if has_agy_ancestor "\$ppid"; then
    workers=\$((workers + 1))
  else
    fronts=\$((fronts + 1))
    front_pids="\$front_pids \$pid"
  fi
done
# One front per host. Anything beyond AGY_MAX is a leaked SSH session whose
# client already went away. Keep the newest front — that is the live client — and
# end an older one whole: end the workers under it first, or they outlive their
# front for a cycle. A process younger than 45s is left alone so a handover can
# overlap for one cycle.
if [ "\$fronts" -gt "\$AGY_MAX" ]; then
  excess=\$((fronts - AGY_MAX))
  # Work from the pid list already classified above, never from a fresh text
  # match: -p fails loudly on a pid that just exited instead of silently pairing
  # the count with another process. Descending etimes = oldest first.
  for pid in \$(ps -o pid=,etimes= -p \$front_pids 2>/dev/null | sort -k2 -rn | awk '{print \$1}'); do
    [ "\$excess" -le 0 ] && break
    printf '%s\n' \$front_pids | grep -qx "\$pid" || continue
    age=\$(ps -o etimes= -p "\$pid" 2>/dev/null | tr -d ' ')
    [ "\${age:-0}" -lt 45 ] && continue
    pkill -TERM -P "\$pid" -f "\$AGY_RE" 2>/dev/null
    kill -TERM "\$pid" 2>/dev/null && { act "capped-front pid=\$pid fronts=\$fronts cap=\$AGY_MAX"; excess=\$((excess - 1)); }
  done
  sleep 2
  agy=\$(pgrep -fc "\$AGY_RE" 2>/dev/null || true)
  mem_avail=\$(awk '/^MemAvailable:/{print int(\$2/1024)}' /proc/meminfo)
fi
# An sshd session with no established socket is a leftover from a client that
# disappeared (remote reboot, dropped network). The listener is not a session.
for pid in \$(ps -eo pid=,etimes=,args= | awk '/sshd:/ && !/listener/ && !/sshd: \\/usr/ && \$2+0 >= 180 {print \$1}'); do
  ppid=\$(awk '{print \$4}' "/proc/\$pid/stat" 2>/dev/null || echo 0)
  if ss -tnp state established 2>/dev/null | grep -Eq "pid=\${pid},|pid=\${ppid},"; then continue; fi
  kill -TERM "\$pid" 2>/dev/null && act "reaped-ghost-sshd pid=\$pid"
done
if ! systemctl is-active --quiet gemini-bridge 2>/dev/null; then
  systemctl start gemini-bridge 2>/dev/null && act "started-gemini-bridge"
fi
# The quota bridge authenticates with the official CLI's token file, and a
# logged-out stub there ({"token":null}) turns every quota call into 502 while
# model calls keep working through agy's own copy. Repair it from the isolated
# copy and restart the bridge once; throttled so a repeatedly-broken file cannot
# turn into a restart loop. The guard runs as root while a client may run as a
# normal user, so find the home that actually holds the isolated token.
token_ok() { [ -s "\$1" ] && [ "\$(wc -c < "\$1" 2>/dev/null || echo 0)" -ge 100 ] && ! grep -q '"token":null' "\$1"; }
for token_home in /root /home/*; do
  [ -s "\$token_home/.dsh-antigravity/agy/antigravity-oauth-token" ] || continue
  CLI_TOKEN="\$token_home/.gemini/antigravity-cli/antigravity-oauth-token"
  AGY_TOKEN="\$token_home/.dsh-antigravity/agy/antigravity-oauth-token"
  token_ok "\$AGY_TOKEN" || continue
  token_ok "\$CLI_TOKEN" && break
  last="\$(cat "\$STATE/cli-token-fix" 2>/dev/null || echo 0)"
  [ \$(( \$(date +%s) - last )) -le 600 ] && break
  mkdir -p "\$(dirname "\$CLI_TOKEN")"
  if cp "\$AGY_TOKEN" "\$CLI_TOKEN" && chmod 600 "\$CLI_TOKEN"; then
    date +%s > "\$STATE/cli-token-fix"
    systemctl restart gemini-bridge 2>/dev/null
    act "restored-cli-token home=\$token_home"
  fi
  break
done

if [ "\$mem_avail" -lt "\$MEM_FREE_MB" ] && [ "\$agy" -gt 0 ]; then
  # Nearly out of memory: end the largest process rather than let the box freeze.
  # A worker takes one ACP session with it, which the plugin rebuilds next turn; a
  # front takes every session on that client, which is the bigger win under real
  # pressure, and its workers go with it instead of being left orphaned.
  while [ "\$killed_heavy" -lt 3 ]; do
    # Same rule as the cap above: victims come from the anchored pgrep list, so a
    # shell that merely mentions "agy acp" in its arguments is never a candidate.
    victims=\$(pgrep -f "\$AGY_RE" 2>/dev/null || true)
    [ -z "\${victims:-}" ] && break
    victim=\$(ps -o pid=,rss= -p \$victims 2>/dev/null | sort -k2 -nr | head -1 | awk '{print \$1}')
    [ -z "\${victim:-}" ] && break
    if printf '%s\n' \$front_pids | grep -qx "\$victim"; then
      pkill -TERM -P "\$victim" -f "\$AGY_RE" 2>/dev/null
      kill -TERM "\$victim" 2>/dev/null || break
      act "freed-memory pid=\$victim kind=front mem_avail=\${mem_avail}M"
    else
      kill -TERM "\$victim" 2>/dev/null || break
      act "freed-memory pid=\$victim kind=worker mem_avail=\${mem_avail}M"
    fi
    killed_heavy=\$((killed_heavy + 1))
    sleep 2
    mem_avail=\$(awk '/^MemAvailable:/{print int(\$2/1024)}' /proc/meminfo)
    [ "\$mem_avail" -ge "\$MEM_FREE_MB" ] && break
  done
  agy=\$(pgrep -fc "\$AGY_RE" 2>/dev/null || true)
fi
# Report what is left, not what was seen before the actions above: a status line
# claiming fronts=2 right after ending one is the kind of line that hides a bug.
if [ "\$actions" -gt 0 ]; then
  agy=0; fronts=0; workers=0
  left=\$(pgrep -f "\$AGY_RE" 2>/dev/null || true)
  for pid in \$left; do
    agy=\$((agy + 1))
    ppid=\$(awk '{print \$4}' "/proc/\$pid/stat" 2>/dev/null || echo 1)
    if printf '%s\n' \$left | grep -qx "\$ppid"; then workers=\$((workers + 1)); else fronts=\$((fronts + 1)); fi
  done
fi

# ---- disk pressure: shrink logs before anything else needs space
if [ "\$disk_used" -ge "\$DISK_WARN_PCT" ]; then
  journalctl --vacuum-size=100M >/dev/null 2>&1 && act 'vacuumed-journal'
  find /var/log -maxdepth 1 -name '*.gz' -mtime +3 -delete 2>/dev/null && act 'removed-old-logs'
  : > "\$LOG.1" 2>/dev/null || true
  disk_used=\$(df -P / | awk 'NR==2{gsub("%","",\$5); print \$5}')
fi

# ---- sshd: restart it when it stops answering, at most three times per half hour
banner_restarts=0
if [ "\$banner" = dead ]; then
  fails=\$(( \$(cat "\$STATE/banner-fail" 2>/dev/null || echo 0) + 1 ))
  echo "\$fails" > "\$STATE/banner-fail"
  if [ "\$fails" -ge 2 ]; then
    window=\$(( \$(date +%s) - \$(cat "\$STATE/last-restart" 2>/dev/null || echo 0) ))
    count=\$(cat "\$STATE/restart-count" 2>/dev/null || echo 0)
    [ "\$window" -gt 1800 ] && count=0
    if [ "\$count" -lt 3 ]; then
      act "restarting-sshd banner=dead consecutive=\$fails"
      systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
      echo 0 > "\$STATE/banner-fail"
      date +%s > "\$STATE/last-restart"
      echo \$((count + 1)) > "\$STATE/restart-count"
      sleep 2
      timeout "\$SSHD_PROBE_TIMEOUT" bash -c 'exec 3<>/dev/tcp/127.0.0.1/22 && IFS= read -r -t 3 line <&3 && [[ \$line == SSH-* ]]' 2>/dev/null && banner=ok
    else
      note 'sshd-restart-budget-spent'
    fi
  fi
else
  echo 0 > "\$STATE/banner-fail"
fi

# ---- last resort: memory critical and sshd unreachable means the host is frozen
if [ "\$mem_avail" -lt "\$MEM_REBOOT_MB" ] && [ "\$banner" = dead ]; then
  if [ "\$(cat "\$STATE/rebooted" 2>/dev/null || echo 0)" = "0" ]; then
    act "reboot mem_avail=\${mem_avail}M banner=dead"
    echo 1 > "\$STATE/rebooted"
    sync
    ( sleep 1; systemctl reboot ) >/dev/null 2>&1 &
  fi
fi

status=ok
[ "\$mem_avail" -lt "\$MEM_WARN_MB" ] && { status=warn; note "mem<\${MEM_WARN_MB}M"; }
[ "\$disk_used" -ge "\$DISK_WARN_PCT" ] && { status=warn; note "disk>=\${DISK_WARN_PCT}%"; }
[ "\$swap_total" -gt 0 ] && [ "\$swap_used" -gt \$((swap_total * 8 / 10)) ] && { status=warn; note 'swap>=80%'; }
[ "\$banner" = dead ] && { status=warn; note 'sshd-no-banner'; }

printf '%s status=%s load=%s mem_avail=%sM swap=%s/%sM iowait=%s%% disk=%s%% fronts=%s workers=%s orphan=%s reaped=%s actions=%s %s\n' \
  "\$(date -Is)" "\$status" "\$load1" "\$mem_avail" "\$swap_used" "\$swap_total" "\$iowait" "\$disk_used" \
  "\$fronts" "\$workers" "\$orphan" "\$reaped" "\$actions" "\$notes" >> "\$LOG"
EOF
chmod 755 "$GUARD_BIN"
install -d "$STATE_DIR"
touch "$GUARD_LOG"

cat > /etc/systemd/system/antigravity-guard.service <<'EOF'
[Unit]
Description=Antigravity ACP host guard: keep the host running without a human
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/antigravity-guard
EOF

cat > /etc/systemd/system/antigravity-guard.timer <<'EOF'
[Unit]
Description=Run the Antigravity ACP host guard every minute

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
Persistent=true

[Install]
WantedBy=timers.target
EOF

cat > /etc/logrotate.d/antigravity-guard <<EOF
$GUARD_LOG {
  weekly
  rotate 8
  compress
  missingok
  notifempty
  copytruncate
}
EOF

systemctl daemon-reload
systemctl enable --now antigravity-guard.timer >/dev/null 2>&1
systemctl start antigravity-guard.service

# ---------------------------------------------------------------- summary
say 'installed:'
awk '/^MemTotal:|^SwapTotal:/{printf "[server-guard]   %s %d MB\n", $1, $2/1024}' /proc/meminfo
say "  sshd banner: $(timeout "$SSHD_PROBE_TIMEOUT" bash -c 'exec 3<>/dev/tcp/127.0.0.1/22 && IFS= read -r -t 3 line <&3 && [[ $line == SSH-* ]]' 2>/dev/null && echo ok || echo dead)"
say "  timer: $(systemctl is-active antigravity-guard.timer 2>/dev/null || echo unknown) (every minute)"
say "  ${WATCHDOG_LINE:-watchdog: not configured}"
say "  last line: $(tail -1 "$GUARD_LOG" 2>/dev/null || echo '(none)')"
