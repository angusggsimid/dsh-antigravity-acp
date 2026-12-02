# 真实验收：不用重启桌面应用，用 headless profile 跑一次真请求

这份文档记录的验收方式，是 2026-11-17 那次「用 initial-coverage 对阅文集团出报告」端到端验证的
复现步骤。它解决的问题是：**桌面应用里跑的是启动时加载的插件版本**，改了插件又想验证真实请求，
不必重启 GUI（重启会掐掉正在被验证的会话）。

## 1. 一次性搭好 accept profile

新建 `~/.dsh/profiles/accept/`（与桌面 profile 完全独立，互不影响）：

```
accept/
  package.json          # bundles: base + headless + antigravity 插件（link 到本仓库）
  cordis.yml            # 空列表
  cordis.patch.yml      # 关闭 llm-deepseek；默认模型指向 antigravity；插入 stub 服务
  node_modules/
    dsh-antigravity-acp -> <本仓库>/antigravity-acp     # 符号链接即可
  stub-services.js      # 见下面"为什么需要 stub"
```

`package.json` 关键字段：

```json
{
  "name": "dsh-profile-accept",
  "private": true,
  "type": "module",
  "dependencies": { "dsh-antigravity-acp": "link:/path/to/antigravity-acp" },
  "dsh": { "profile": { "bundles": [
    "@deepseek-ai/dsh-base",
    "@deepseek-ai/dsh-headless",
    "dsh-antigravity-acp"
  ] } }
}
```

`cordis.patch.yml`：

```yaml
- id: llm-deepseek
  disabled: true            # 没有 DeepSeek key 时 boot 会 MISSING_CREDENTIAL
- id: agent-default-model
  config:
    provider: antigravity
    model: gemini-4-hydrogen
    reasoningEffort: medium
- insert:
    - id: accept-stub-services
      name: ./stub-services.js
```

### 为什么需要 stub

antigravity 插件声明 `export const inject = ['llm','credentials','connection','tools']`。

- headless bundle **故意禁用**了交互式 credentials（"一次性任务用启动期凭据"），
- `connection` 属于 Web 客户端平面，headless 里没有。

插件对这两者的用法都是可选的（额度查询、fetch 拦截），所以提供空实现即可激活：

```js
export const name = 'accept-stub-services'
export function apply(ctx) {
  ctx.provide('credentials', { async resolve() { return '' }, async store() { return '' }, async list() { return [] } })
  ctx.provide('connection', { fetch: { register() { return () => {} } }, onStateChange() { return () => {} } })
}
```

不装 stub 时表现为：`antigravity-acp … pending (waiting for services: credentials, connection)`，
随后 `NO_ADAPTER: no adapter registered for provider "antigravity"`。

## 2. 跑请求

应用 asar 里自带 `dsh` CLI，用 Electron 的 node 执行（Electron 能读 asar 内部路径，node 不能）：

```sh
BIN="/Applications/DeepSeek Harness.app/Contents/Resources/app.asar/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js"
ELECTRON_RUN_AS_NODE=1 "/Applications/DeepSeek Harness.app/Contents/MacOS/DeepSeek Harness" \
  "$BIN" --profile accept --permission-mode danger-full-access --approval-policy never \
  "使用 initial-coverage 技能，对阅文集团（0772.HK）做一份完整的 initial coverage 研究报告。今天是 YYYY-MM-DD。"
```

要点：

- 在**独立工作目录**里跑（例如 `mkdir -p /tmp/dsh-accept-workspace && cd` 到那里），产物不会进你的项目。
- `--permission-mode danger-full-access --approval-policy never`：headless 下没人点确认，否则工具会被拦。
- 它是 one-shot：跑完打印最终消息并退出；中间进度看会话 transcript（见下）。
- **跑之前确认该线路没有被第二个客户端占用**：一个 host 只允许一个 `agy acp` 前端（`AGY_MAX=1`），
  桌面应用若同时开着一个 antigravity 聊天，两边会互相把对方的 front 挤掉。

## 3. 验收判读

```sh
# 该 run 的会话 id 不知道时，按 workspace 目录名找
ls -dt ~/.dsh/sessions/*accept-workspace*/session-* | head -3
node scripts/check-session.mjs <session-id>
```

健康结论：`failures=0`、`last turn N ended: completed`、`retries=0`（或失败次数与重试次数相当）。

产物按技能约定落在 `<工作目录>/tmp/<ticker>_initial_coverage_<date>/`：
`*_研究报告_*.docx`、同名 `.pdf`、`charts/`、`news/0x_*.md`。用下面的方式复核，不看模型自述：

```sh
python3 -c "
from docx import Document; import zipfile
p='…/xxx.docx'; d=Document(p); z=zipfile.ZipFile(p)
print(len([x for x in d.paragraphs if x.text.strip()]), len(d.tables), len([n for n in z.namelist() if n.startswith('word/media/')]))"
# 页数：PDF 里数 /Type /Page
```

## 4. 已知差异与副作用（headless 相比桌面 profile）

| 项 | 表现 |
|---|---|
| Notion MCP | headless 无该插件；但**桌面应用在运行时**，模型可能通过桌面暴露的 MCP 代理成功归档（凭据、端口从 `~/.dsh/profiles/desktop` 里能找到）。归档会写入真实数据库，测试后按需删除/修正属性 |
| `omd`（open-market-data） | 未安装时模型会降级到 Yahoo/雪球/新浪等公开源，符合技能约定 |
| Playwright 等其他 MCP | 不存在，相关步骤会跳过或失败 |
| 标题属性 | Notion 归档时 markdown 链接语法可能落进 `Name`/`Ticker` 属性，测试后建议手动修正 |

## 5. 参考基线（2026-11-17，两次独立运行）

同一请求、同一 profile、不同工作目录，两次都完整跑完，可复现：

| | 运行 1（session-9f070f8e…） | 运行 2（session-618b6664…） |
|---|---|---|
| 时长 / 步数 | 5,069s（84.5 分钟）/ 117 步 | 1,659s（27.6 分钟）/ 70 步 |
| 结果 | `turns=1 retries=0 failures=0 completed` | 同左 |
| 产物 | docx 1.36 MB（197 段 / 25 表 / 8 图）· pdf **37 页** | docx 2.06 MB（181 段 / 26 表 / 9 图）· pdf **45 页** |
| 新闻扫描 | 90 篇（Markdown 表格） | 90 篇（JSON + 汇总文件） |
| 守卫 | 全程 `actions=0` | 全程 `actions=0` |

运行 2 的 QC 循环值得注意：初稿只有 21 页（低于 25 页门槛），模型自己数了 PDF 页数、
判定不合格，随后按章节扩写（新增工作流对比表、历史三表、分部预测等），最终到 45 页。
也就是说篇幅要求是靠内容挣来的，不是硬分页。

两轮都未重启桌面应用；运行 1 经桌面 MCP 代理完成 Notion 归档（正文 39,827 字符），
运行 2 按指令跳过归档。

## 5a. 交付质量的独立复核（不要只信模型自述）

用下面的口径复核产物，两轮都这么查过：

```sh
python3 - <<'EOF'
import re, zipfile
from docx import Document
d = Document(path); z = zipfile.ZipFile(path)
media = [n for n in z.namelist() if n.startswith('word/media/')]
paras = [p.text for p in d.paragraphs if p.text.strip()]
cells = [c.text for t in d.tables for r in t.rows for c in r.cells if c.text.strip()]
text = "\n".join(paras + cells)
print('pages', len(re.findall(rb'/Type\s*/Page[^s]', open(path.replace('.docx','.pdf'),'rb').read())))
print('tables', len(d.tables), 'images', len(media), 'chars', len(text))
print('违禁词', sum(text.count(w) for w in ['值得注意的是','总而言之','综上所述','不难发现']))
print('操作清单', sum(text.count(w) for w in ['后续建议','下一步','投资者应如何操作','Next Steps']))
print('占位符', sum(text.count(w) for w in ['TODO','TBD','待补','占位']))
EOF
```

**已知偏差（两轮实测）**：

| 项 | 运行 1 | 运行 2 |
|---|---|---|
| 页数 ≥25 / 90 篇新闻 / 无违禁词 / 无操作清单 / 无占位 | 全部通过 | 全部通过 |
| 技能规定的八章编号（一、投资摘要 … 八、主要风险） | 符合 | **偏离**：自拟成"第七章…第十二章"共 12 章 |
| Word Heading 样式（大纲/导航/自动目录） | 未使用（手动加粗） | 未使用 |

结论：数值与禁则这类**可校验的硬要求模型都守住了**；"结构必须按技能规定"这类**描述性要求会被模型自行改写成更长的版本**。
如果要求严格八章制，应在技能里把它写成 QC 阶段逐条比对的校验项，而不是仅作描述。

### 建议：把"结构合规"写成技能里的 QC 校验项（未执行）

两次实测显示：可校验的硬要求（页数、90 篇新闻、违禁词、占位符）模型都守住了，而"必须使用
技能规定的八章编号"这类**描述性**要求会被模型按自己的大纲改掉（运行 2 改成了 12 章）。
如果你希望严格八章制，最省事的是在技能的「Quality check」步骤里追加下面这段（我没有改你的
`~/.agents/skills/initial-coverage/SKILL.md`，需要你自己决定是否加入）：

```markdown
### 结构合规校验（逐条比对，不通过则修文档后再交付）

在 QC 阶段，用 `python-docx` 读出文档段落文本，逐条断言：

1. 一级标题**恰好**为技能规定的八章，顺序一致：一、投资摘要 / 二、公司概览 /
   三、业务/产品/资产分析 / 四、财务分析 / 五、行业分析与竞争格局 /
   六、估值分析与目标价 / 七、主要风险因素 / 附录。
   不接受"第X章"等自拟编号；新增内容放进对应章节或附录，不新开一级章。
2. 每章至少包含：结论句、数字或引用证据、投资含义、跟踪变量。
3. 正文使用 Word Heading 样式（Heading 1/2），保证导航与目录可用。
4. 上述三项任一不满足时，不得进入 Notion 归档与交付步骤。
```

即便不采用，现在这套偏差也已被记录，验收时能识别出来。

## 6. 停用

删掉 `~/.dsh/profiles/accept/` 即可；它不被桌面 profile 引用，删除无副作用。
