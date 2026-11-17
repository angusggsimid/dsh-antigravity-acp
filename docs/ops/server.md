# 服务器端要做的事

插件跑在 DSH 这一侧，真正干活的是远端那台运行 `agy acp` 的机器。那台机器的资源问题会以
"插件坏了" 的样子出现，所以装完插件之后，建议在那台机器上再跑一次
[`scripts/server-guard.sh`](../../scripts/server-guard.sh)。

这份脚本的目标是**不需要人守着**：它每分钟自己看一遍，该收的收、该救的救、救不回来才重启机器。

## 为什么需要

一次真实事故，同一台机器上同时出现三件事：

- 上一个 DSH 进程留下的转发还占着远端端口，新的转发绑不上，日志里刷了 1336 次
  `cannot listen to port`。
- 那台机器只有 1.6G 内存，**没有 swap**。
- 从出现内存压力到彻底不再写日志，中间只有六分钟；之后它还能接受 TCP 连接，但不再回 SSH
  banner，`agy` 的工具通道和额度桥一起失联，只能靠人重启。

插件这一侧已经改了：远端端口被占时会换端口、所有端口都失败时会说清是主机的问题、隧道尝试
有总量预算（默认每 10 分钟 20 次），正常退出也会先把会话关掉再拆链路。但**机器本身会不会
把自己拖死**，插件管不了——那是这份脚本的事。

## 脚本装了什么

幂等安装，重复运行只补齐缺失项，不会重建已有的 swap。

1. **swap 和低 swappiness**：默认 2G，写进 `/etc/fstab`；`vm.swappiness=10`。没有 swap 的
   1.6G 机器，一次突发就是整机卡死；有 swap 最差是变慢。
2. **日志上限**：journald 限制 200M，并给看护日志配轮转。
3. **每分钟一次的看护**（`antigravity-guard.timer`），每次都做这几件事：

| 情况 | 自动动作 |
|---|---|
| `agy acp` 的父进程已经不在 | 结束它。`sshd` 正常会在会话结束时收掉，父进程变成 1 说明没收掉，这类进程会一直占内存到下次重启 |
| 真正的 `agy acp` 前端超过 `AGY_MAX`（默认 1，即一台机器一个客户端） | 保留最新的前端，先结束它下面的会话 worker、再结束它本身。多出来的前端是没被客户端收掉的 SSH 会话，每个大约 170MB。不足 45 秒的先留着，避免交接时误杀。**`--process-per-session` 的会话 worker 是前端的子进程：不计入 `AGY_MAX`，也不会被单独结束** |
| sshd 会话超过 3 分钟且没有已建立的 TCP 连接 | 结束这个会话。远端重启或网络断开后，会话会变成这种空壳 |
| `gemini-bridge` 没在跑 | 拉起来。额度服务自己也配了 `Restart=always` |
| 额度桥读的官方 CLI token 被写成 `{"token":null}`（额度查询 502，但模型调用正常） | 从隔离目录里的有效 token 复制回 CLI 路径，重启 `gemini-bridge`，记 `action=restored-cli-token`。10 分钟内最多修一次，避免重启循环 |
| 可用内存 < 400M | 按 RSS 从大到小结束 `agy acp` 进程，直到回到 400M 以上（最多 3 个）。选中的是 worker 就重建一条会话；选中的是前端就连它下面的 worker 一起收掉 |
| 磁盘占用 ≥ 85% | 收缩 journald 到 100M、删掉 3 天前的 `.gz` 日志、清空轮转中的看护日志 |
| 端口 22 连续两次拿不到 SSH banner | 重启 `sshd`，并验证它恢复应答。30 分钟内最多 3 次，防止重启循环 |
| 可用内存 < 80M **且** sshd 已经不应答 | 重启机器。这是最后手段，只在"已经冻住"这个特征同时成立时触发，且每次开机最多一次 |

**为什么"前端"和"worker"必须分开数**（2026-11-16 23:58 事故）：旧版本用 `pgrep -f 'agy acp'`
当客户端数量，而 `--process-per-session` 的每个会话 worker 命令行与前端完全一样，于是"标题生成
+ 主任务两个会话 = 3 个进程 > `AGY_MAX=1`"，看护脚本把两个 worker 同时 SIGTERM 掉，正在跑的
那一轮于是以 `Session not found: c31bc83b-…` 失败。现在按 `argv` 是否真的以 `agy acp` 开头匹配
（一条只是提到这几个字的命令行不算），并且只在前端之间比较 `AGY_MAX`。

4. **内核看门狗（softdog）**：上面那些都跑在用户态，如果用户态整个停住（内存冻死就是这种），
   就没有任何计划任务能执行。softdog 是内核里的计时器，systemd 每 60 秒喂一次；喂不上，
   机器 120 秒后自己重启。这正是这次事故里缺的那一层——冻住两小时没有人管。

## 怎么装

把仓库里的脚本传到那台机器上执行，两台（或多台）各跑一次：

```sh
scp scripts/server-guard.sh user@host:/tmp/
ssh user@host 'sudo bash /tmp/server-guard.sh'
```

不想落盘也可以直接管道：

```sh
ssh user@host 'sudo -n bash -s' < scripts/server-guard.sh
```

非 root 机器用 `sudo` 执行，脚本自己会检查权限。装完会打印内存、swap、sshd banner 探测结果、
定时器状态和第一行看护记录。

## 怎么读

```sh
tail -5 /var/log/antigravity-guard.log
```

```
17:04:37 status=ok  load=0.00 mem_avail=1155M swap=0/2047M iowait=0% disk=16% fronts=1 workers=2 orphan=0 reaped=0 actions=0
17:05:08 status=ok  load=0.00 mem_avail=1166M swap=0/2047M iowait=0% disk=16% fronts=1 workers=1 orphan=1 reaped=1 actions=1
17:05:08 action=reaped-orphan pid=3441
```

- `fronts` 是客户端数量（每个 SSH 连进来的 `agy acp` 前端算一个），`workers` 是这些前端下面的会话
  worker 数量。**`fronts=1 workers=2` 是正常的**：一个客户端开着两个会话。worker 不参与 `AGY_MAX`。
- `actions` 是这一轮动手的次数，`action=` 开头的行是具体做了什么的记录。
- 状态行是在动作**之后**统计的，所以 `action=capped-front` 之后看到的 `fronts` 已经是收尾后的数字。
- `status=warn` 会带上原因：`mem<200M`、`disk>=85%`、`swap>=80%`、`sshd-no-banner`。
- `orphan` / `reaped` 持续增长，说明有客户端在反复断开又没干净收尾。

## 排障

跑完一次长请求后，怎么判断它是否「完整执行」（会话侧 / 主机侧 / 插件侧三处对照），见
[`diagnostics.md`](diagnostics.md)。

## 改完之后怎么验证

看护脚本没有自动化测试，改动后应在**空闲的那台机器**上跑一遍下面三条（先
`sudo systemctl stop antigravity-guard.timer`，验证完再 `start`，免得定时器与手动执行互相干扰）。
每条都用假进程 `exec -a "agy acp ..." sleep` 冒充，不碰真实会话：

| 场景 | 期望 |
|---|---|
| 1 个前端 + 2 个会话 worker（两个会话在跑，就是 11-16 事故的形状） | `fronts=1 workers=2 actions=0`，三个进程都还在 |
| 2 个前端，各带 1 个 worker（一个是泄漏的旧客户端） | `action=capped-front`，最老那棵（前端 + worker）都没了，最新的还在，状态行显示 `fronts=1 workers=1` |
| 一个 `SIGKILL` 掉前端后留下的 worker（父进程变成 1） | `action=reaped-orphan`，状态行 `fronts=0 workers=0 orphan=1`，该 worker 消失 |

| 官方 CLI 的 token 被写成 `{"token":null}`（额度查询 502、模型调用仍正常） | 下一 tick 出现 `action=restored-cli-token home=<家目录>`，token 被恢复、`gemini-bridge` 重启、额度接口回到 200；随后 tick 不再重复动作（10 分钟节流） |

另外两种反例也要看：一条只是**提及** `agy acp` 字样的命令行（例如 `grep agy acp /var/log`）
不能被计入 `fronts`，也不能被杀；`fronts` 为 0 时守卫必须完全不动手。

## 阈值

用环境变量覆盖，不用改代码：

| 变量 | 默认 | 含义 |
|---|---|---|
| `SWAP_SIZE` | `2G` | 新建 swap 的大小 |
| `MEM_WARN_MB` | `200` | 可用内存低于它记 warn |
| `MEM_FREE_MB` | `400` | 低于它开始结束 worker |
| `AGY_MAX` | `1` | 每台机器保留的 `agy acp` 前端数，多出来的是泄漏的 SSH 会话，结束最老的。交接过程中不足 45 秒的进程先留着 |
| `MEM_REBOOT_MB` | `80` | 低于它且 sshd 无应答时重启机器 |
| `DISK_WARN_PCT` | `85` | 磁盘占用超过它记 warn 并清日志 |
| `SSHD_PROBE_TIMEOUT` | `4` | banner 探测的超时秒数 |
| `WATCHDOG_SEC` | `120s` | 用户态停住多久后由内核看门狗重启机器 |

重跑脚本会按新阈值重写看护脚本；swap 不会被重建。

不需要自动重启机器的话，把 `MEM_REBOOT_MB` 设成 `0` 就能关掉这一条（其余自动化照旧）。

## 和云监控的关系

自动化全在这台机器上，不需要人值守，也不需要报警规则：

- 主机监控需要装 `argusagent` 才能看到内存/swap，装它只是为了事后回看曲线，不是为了报警。
- 内存、磁盘、孤儿 worker、sshd 卡死、机器冻死，都已经有自动动作。
- 唯一没有自动答案的情况是**整台实例彻底失联**（宿主机故障、网络中断）。那种情况机器自身
  无法上报，任何告警都只是通知人——如果要求完全不需要人，就别配告警，接受这一种情况由
  云厂商兜底。

## 本机的额度隧道

额度面板走的是本机 `ssh -L`（`com.agg.gemini-bridge-tunnel` 和 `-tunnel-2`），不是插件建的那条反向隧道。launchd 只在进程退出后才拉起新的。远端重启后可能出现：进程还在、本地端口已经不听，面板就一直 `fetch failed`。

[`scripts/local-tunnel-watch.sh`](../../scripts/local-tunnel-watch.sh) 每 30 秒检查每个 `-L` 端口。端口不回答就杀掉对应的 ssh，让 launchd 的 KeepAlive 重新连。同一个端口 3 分钟内只杀一次，避免远端额度服务真挂了的时候来回重启。

```sh
./scripts/install-local-watch.sh
```

安装脚本会把看护脚本复制到 `~/.dsh/`，按 `scripts/launchd/` 里的模板生成 LaunchAgent（把 `__HOME__` 换成真实路径，launchd 不展开变量），然后加载它。重复执行只会重装并重新加载，不会留下重复的定时器。

两条隧道的 ssh 还带 `ServerAliveInterval=15`、`ServerAliveCountMax=2`、`TCPKeepAlive=yes`。对端没响应时大约 30 秒进程自己退出，不必等到看护来杀。

## 卸载

```sh
sudo systemctl disable --now antigravity-guard.timer
sudo rm -f /etc/systemd/system/antigravity-guard.{service,timer} \
           /usr/local/sbin/antigravity-guard \
           /etc/logrotate.d/antigravity-guard \
           /etc/systemd/journald.conf.d/50-antigravity-guard.conf \
           /etc/sysctl.d/99-antigravity-guard.conf
sudo systemctl daemon-reload
```

swap 需要单独处理：`sudo swapoff /swapfile && sudo rm /swapfile`，并从 `/etc/fstab` 里删掉那一行。
