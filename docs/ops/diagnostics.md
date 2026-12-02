# 一次真实请求跑完之后，怎么判断它算"完整执行"

这套检查是为「用 /initial-coverage 对某家公司出报告」这类长任务准备的：这类请求会跑几十分钟、
几十上百次工具调用，只看界面上有没有报错不够，要能说清"每一轮模型请求都成功了、失败是否被自愈"。

想**跑一次真实验收**（不重启桌面应用，用 headless profile 跑真请求）见
[`acceptance.md`](acceptance.md)。

## 1. 会话侧：`scripts/check-session.mjs`

直接解析 `~/.dsh/sessions/<workspace>/session-<id>/session.v4.jsonl.zstd`（zstd 多帧追加，脚本会自己
拆帧），不依赖界面。

```sh
node scripts/check-session.mjs <session-id 或前缀>
node scripts/check-session.mjs --latest
node scripts/check-session.mjs --latest --workspace Default      # 按 workspace 名过滤
```

输出示例（16 日那次失败的原样现场）：

```
session   session-f833c91b-…
workspace /Users/agg/Documents/办公
created   2026-11-16T15:55:51.789Z   span 195s   transcript 151646B
turns=1 steps=5 model-attempts=6 tool-calls=4 retries=5 failures=1
tools     todo_write×1, bash×3
  ✗ turn 1: SERVER Session not found: c31bc83b-…
last turn 1 ended: error
```

判读标准：

| 字段 | 健康状态 | 说明 |
|---|---|---|
| `failures` | `0` | 非 0 时每一行给出 code + message；`SERVER Session not found` 表示会话丢失，正常情况下插件应当自愈 |
| `retries` | 0，或与 `failures` 相当 | 重试只在失败后出现；同样的错误连刷 5 次就是重试预算被烧穿（16 日那次） |
| `last turn N ended` | `completed` | `error` 即这一轮没跑完 |
| `tools` | 与研究型请求匹配 | 应该有 web/bash/write 等；如果只有 `todo_write`，说明很早就断了 |
| `span` | 与预期时长相当 | 25 页报告不会几分钟跑完 |

退出码：`0` 干净、`1` 存在失败轮次、`2` 找不到会话——可以直接放进脚本里当判据。

**注意**：`failures=1` 而 `last turn ended: completed` 是允许的组合——那表示某次请求失败后被重试救回来了
（例如宿主机回收了会话、插件重建后完成）。真正要担心的是 `ended: error`，或者多次失败后重试预算耗尽。

## 2. 主机侧：守卫与 worker

```sh
ssh admin@47.81.36.190 'tail -20 /var/log/antigravity-guard.log'
ssh admin@47.81.36.190 'ls -t ~/.dsh-antigravity/agy/log/acp-front-*.log | head -1 | xargs tail -40'
```

健康特征：

- 守卫每行 `fronts=1 workers=<会话数> … actions=0`。`workers` 等于当前打开的会话数（一个聊天通常
  1-2 个，压缩时 3 个）。
- 出现 `action=capped-front` / `action=freed-memory` 才是误动作：那是守卫在动手，不该发生在正常使用中。
- `action=reaped-orphan` 是正常的：客户端异常断开留下的 worker。
- 前端日志里 `worker N exited` + 紧接着 `session/new` 说明插件已重建；若只看到 `exited` 而这一轮
  随后报 `Session not found`，说明重建没接上（回归）。

### 内存余量（16G 以下的机器要注意）

一次 41 分钟、2 个并发 worker 的实测里，`mem_avail` 在 1,212M 与 **498M** 之间波动，没有跌破
`MEM_FREE_MB=400` 的动手线。也就是说：**同时开 3-4 个会话时，距离"守卫按内存杀 worker"只有
~100MB 余量**。如果真的出现 `action=freed-memory`，插件会在下一轮重建，代价是那一轮请求失败一次。
机器只有 1.6G 内存时，可以用 `MEM_FREE_MB=300` 重装守卫（`sudo MEM_FREE_MB=300 bash server-guard.sh`）
来降低误杀概率，swap 和 softdog 仍然兜底。

### 切换 effort / 模型时报 `fork/exec …/agy.<ts>.old: no such file or directory`

现象：`用 xhigh`（或任何会让会话 worker 重启的操作）后，回合失败：
`Failed to start a Antigravity process for the session: starting worker: fork/exec /home/admin/.local/bin/agy.1796195268336667574.old: no such file or directory`。

原因：agy **在运行中自动升级**了。升级会把正在运行的二进制改名成 `agy.<时间戳>.old` 再装新的；已启动的
ACP 前端仍持有这个旧路径，一旦需要 fork 新 worker（新会话、切换 effort/model）就找不到文件。前端进程本身
活着，所以看起来不像崩溃。

处理：5.5.18 起插件识别该错误后自动重启前端并让重试落到新二进制；更早版本重启一次 DSH 即可。
如果经常遇到，可以在主机上关掉 agy 的自动更新，或升级后用 `agy --version` 确认前端与磁盘一致。

### 重启应用后报 "20 tunnel attempts within 10 minutes; holding off"

现象：重启 DSH 后的第一或第二个 Gemini 回合失败，报「20 tunnel attempts within 10 minutes」，
而主机日志里守卫没有做任何动作。

原因：被强杀（不是正常退出）的旧 DSH 进程会把隧道 ssh 留成孤儿。孤儿仍连着主机、仍占着远端转发
端口（18991/18992），新进程的 `-R` 被 sshd 拒绝，插件反复换端口重试，直到 20 次预算耗尽。

处理：5.5.17 起插件启动时会自动杀掉本路线的孤儿隧道 ssh 并释放端口。更早的版本可手动清：

```sh
sudo ss -tlnp | grep 18991     # 主机上找到占端口的 sshd 会话
sudo kill <pid>
```

当前进程若仍停在 hold-off，重启一次 DSH 即可（预算按 10 分钟窗口计算，窗口过后也会自行恢复）。

### 额度桥返回 502 / token 变成 `{"token":null}`

症状：`gemini_quota` 报 `bridge /v1/usage returned HTTP 502`，`/v1/account` 返回 `email:null, auth:null`。

原因：额度桥读的是官方 CLI 的 token 路径（`~/.gemini/antigravity-cli/antigravity-oauth-token`），
而该文件可能被写成 `{"token":null}`（登录态丢失 / 刷新失败）。agy 自己用的是隔离目录里那份
（`~/.dsh-antigravity/agy/antigravity-oauth-token`），所以**模型调用可能仍然正常，只有额度显示坏了**。

现在主机的看护脚本会**自动修**：它发现 CLI token 无效而隔离目录那份有效时，会复制回去并重启
额度桥（`action=restored-cli-token`，10 分钟内最多一次）。需要手动处理时：

```sh
cp ~/.dsh-antigravity/agy/antigravity-oauth-token ~/.gemini/antigravity-cli/antigravity-oauth-token
chmod 600 ~/.gemini/antigravity-cli/antigravity-oauth-token
sudo systemctl restart gemini-bridge
```

插件的远端初始化现在只在隔离目录里没有**可用** token 时才从 CLI 复制（校验大小 ≥100 字节且不含
`"token":null`），不再每个 DSH 进程都覆盖 agy 已轮换过的 token——后者会与 agy 的刷新竞争。
代价：agy 的 token 真正过期时需要重新登录一次，而不是被 CLI 的旧副本悄悄覆盖。

## 3. 插件侧：它自己说了什么

`~/.dsh/cache/antigravity-acp/sessions.json` 是"会话 → ACP session id"的持久映射。配合插件日志里
这几行判断：

| 日志 | 含义 |
|---|---|
| `resumed session <id> … (no replay)` | 空闲回收 / 重启后直接复用，没有重放 |
| `released idle ACP session …` | 空闲 120s 被回收，正常 |
| `<key>: ACP session <id> is gone host-side (Session not found …); rebuilding` | 会话被宿主机丢了，插件自愈中——**出现这条但请求最终完成，属于修复生效** |
| `too many concurrent Antigravity sessions` | 4 个以上会话同时忙，需要等一个结束 |
| `20 tunnel attempts within 10 minutes; holding off` | 隧道反复失败（主机异常）；重启 DSH 或查主机 |

## 4. 一条命令跑完的验收流程

1. 报告跑完后：`node scripts/check-session.mjs --latest` → 期望 `failures=0`、`ended: completed`
2. 同一时间窗的守卫日志：`actions=0`
3. 如果第 1 步出现失败：把那段 `✗ turn` 行和远端 front 日志对应时间点一起看，判断是
   自愈失败（回归）还是宿主机/额度问题。
