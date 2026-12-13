<h1 align="center">quota-prewarm（额度预热）</h1>

<p align="center">
  <img src="./docs/assets/icon.svg" width="128" height="128" alt="quota-prewarm 图标">
</p>

<p align="center"><strong>额度一刷新就自动开始新的 5 小时窗口，不再白白浪费会员额度。</strong></p>
<p align="center">macOS 菜单栏小工具，支持 Claude Code、Codex 和 Antigravity。</p>

<p align="center">
  <a href="./LICENSE"><img alt="许可证" src="https://img.shields.io/github/license/Azure12355/quota-prewarm"></a>
  <img alt="平台" src="https://img.shields.io/badge/platform-macOS%2014%2B-lightgrey">
  <a href="https://github.com/Azure12355/quota-prewarm/commits"><img alt="最近提交" src="https://img.shields.io/github/last-commit/Azure12355/quota-prewarm"></a>
</p>

<p align="center">
  <a href="./README.md">English</a> · <strong>简体中文</strong>
</p>

macOS 菜单栏小工具：自动读出 **Claude Code、Codex、Antigravity** 各自 5 小时额度窗口的重置时间，到点自动发一条很短的 "hi"（最便宜的模型），让新的 5 小时窗口提前开始计时。

> 为什么需要：这三家的 5 小时窗口都从"窗口过期后的第一条消息"开始算。10 点额度就刷新了、你 1 点才回来，窗口从 1 点才开始，中间 3 小时白白浪费。到点自动发一句 hi，窗口 10 点就开始走，1 点回来时离下次刷新只剩 2 小时。

<p align="center"><img src="docs/screenshots/menu.png" width="400" alt="菜单面板"></p>

## 安装

需要 macOS 14+ 和 Swift 工具链（只装 Command Line Tools 就够，不需要 Xcode）。

```bash
git clone https://github.com/Azure12355/quota-prewarm.git
cd quota-prewarm
./scripts/build-app.sh            # 生成 build/QuotaPrewarm.app
./scripts/build-app.sh --install  # 另外复制到 ~/Applications 并启动
```

启动后菜单栏出现一个火苗图标（没有 Dock 图标）。在"设置…"里打开"开机启动"（SMAppService）。

前提：本机已登录 `claude`、`codex`、`agy` 三个命令行（在 `~/.local/bin`）。应用从 GUI 启动时 PATH 很短，代码里会自动补上 `~/.local/bin`、`/opt/homebrew/bin` 等目录。

命令行模式（调试、留证据用，和菜单用同一套代码）：

```bash
APP=~/Applications/QuotaPrewarm.app/Contents/MacOS/QuotaPrewarm
$APP --cli status                              # 读三家状态
$APP --cli prewarm agy-3p                      # 窗口过期才发；加 --force 强制发
$APP --cli prewarm claude --method print       # Claude 指定 print / interactive / auto
$APP --snapshot menu.png [--with-settings]     # 把菜单面板渲染成图片（只读，不发送）
```

## 功能

- 菜单里每家一行：状态（计时中 / 无活动窗口 / 读取失败及原因）、重置时间、已用比例、读取来源、下次预热时间、上次预热时间和结果（是否已验证生效）。
- 每家单独开关；单家"立即预热"和"全部立即预热"。
- **发送后验证**：发完 15 秒 / 1 分钟 / 2.5 分钟各重读一次额度，确认重置时间变成"发送时间 + 约 5 小时"才算生效；不生效会记为⚠︎，并按 15 分钟起翻倍退避，避免反复烧额度。
- **安静时段**（如 2:00–7:00）：到点时"跳过"（本轮不发，等你自己用过、下一轮再接着预热）或"推迟到时段结束再发"。
- **睡眠补发**：Mac 睡眠时定时器不走，醒来（`NSWorkspace.didWakeNotification`）立刻重读额度，过期的马上补发。
- **pmset 定时唤醒**（可选，默认关）：打开后可点"为下次预热安排唤醒"，用 `osascript … with administrator privileges` 执行 `pmset schedule wake`，在下次预热前 1 分钟唤醒 Mac。每次都要输管理员密码；合盖未接电源时可能唤不醒。
- **兜底**：读不出重置时间时，用"最后一次预热或本地使用时间 + 5 小时"作为下次预热时间。
- 事件日志：`~/Library/Application Support/QuotaPrewarm/events.jsonl`（每次读取、发送、验证都有一行，不含任何令牌）。

## 原理：三家怎么读、怎么预热

| 目标 | 读取重置时间 | 兜底读取 | 预热命令 |
| --- | --- | --- | --- |
| Claude Code | 钥匙串 `Claude Code-credentials` 里的 OAuth 令牌 → `GET https://api.anthropic.com/api/oauth/usage`（头 `anthropic-beta: oauth-2025-04-20`），读 `five_hour.resets_at` | 按 ccusage 算法扫 `~/.claude/projects/**/*.jsonl` 推算 5 小时块（只看得到本机使用） | 见下方"实测结论"，默认"自动"：先 `claude -p hi --model haiku`，验证不生效再在伪终端里启动交互式 `claude --model haiku hi`，回复后输入 `/exit` |
| Codex | `codex app-server` 的 JSON-RPC 方法 `account/rateLimits/read`，读 `primary`（300 分钟窗口）的 `resetsAt` | `~/.codex/sessions` 最近 rollout jsonl 里的 `rate_limits.primary`（`resets_at` 或 `resets_in_seconds`） | `codex exec --skip-git-repo-check --ephemeral -s read-only -m gpt-6-luna -c model_reasoning_effort="low" hi` |
| Antigravity | `agy usage --json`，每个分组的 `window: "5h"` 桶的 `reset_time`；没有 `reset_time` = 该组无活动窗口 | 失败时只能用"上次预热 + 5 小时" | Gemini 组：`agy -p hi --model gemini-4-hydrogen-low`；Claude/GPT 组：`agy -p hi --model claude-sonnet-5-5-low` |

说明：

- **Antigravity 有两个独立的 5 小时窗口**（Gemini 组、Claude/GPT 组），各自计时，所以菜单里拆成两行、两个开关。原计划参考 Antigravity Quota Bar 等项目去找 language server 进程、端口和 csrf token，但 `agy`（1.5.30）自带 `agy usage --json`，直接给出结构化的分组和重置时间，更简单稳定，就没用 language server 方案。
- 只读额度：不刷新令牌、不改任何工具的配置或登录状态。Claude 令牌过期时不去刷新，而是提示"打开一次 claude"并改用本地日志估算。凭据不写进日志、仓库。
- 子进程会去掉 `ANTHROPIC_*`、`CLAUDE*` 等环境变量，避免 `ANTHROPIC_API_KEY` 让 claude 改走 API 计费。
- 所有预热命令在 `~/Library/Application Support/QuotaPrewarm/workdir` 里执行，不碰你的项目目录。

## 实测结论

证据都在 [`docs/evidence/`](docs/evidence/)（已去掉令牌）。

### Antigravity · Claude/GPT 组：✅ 应用自动预热实测成功

- 预热前（17:14:33 PST）：`agy usage` 显示该组 5 小时桶没有 `reset_time`，剩余 100%（无活动窗口）。
- 应用启动后自动判断"已过期"，17:14:33 按"定时"发送 `agy -p hi --model claude-sonnet-5-5-low`，9 秒返回 "Hi! What can I help you with today?"。
- 预热后（17:15:01）：重置时间变成 **2026-12-12 22:14:37 PST**（= 服务端记录的开始时间 17:14:37 + 5 小时），应用记为"✓ 已生效"。
- 代价：这一句 hi 用掉该组 5 小时额度约 4%（Sonnet 低推理），每周额度约 2%。

### Claude Code：`claude -p` 能否启动 5 小时窗口

还没有完成实测。所以默认用“自动”方式：先发 `claude -p`，如果验证发现新窗口没有开始计时，再改用交互式会话。欢迎提交你的实测结果。

## 已知限制

- **菜单栏图标可能看不到**：刘海屏 MacBook 上菜单栏图标太多时，新图标会被刘海挡住，点不开。解决：用 Bartender / Ice 之类整理菜单栏，或减少常驻图标。`docs/screenshots/` 里的截图是用 `--snapshot` 把菜单面板同一个 SwiftUI 视图离屏渲染出来的，开关在离屏渲染里显示为灰色。
- **Claude 交互式预热会在应用工作目录上点一次"信任此文件夹"**：伪终端里启动交互式 claude 时，第一次会弹出信任提示，应用自动选"Yes"。这会在 `~/.claude.json` 里给 `~/Library/Application Support/QuotaPrewarm/workdir` 记一条信任记录，只影响这个空目录。
- Claude 本地日志兜底只看得到本机的使用；另一台电脑上用了 Claude，这里估算不准。
- Claude 的 OAuth 用量接口不是公开 API，随时可能变；请求太频繁会 429（应用每 5 分钟读一次）。Codex `app-server` 标着 experimental。
- Mac 睡着时不会准点发送，只能醒来补发，除非开 pmset 唤醒。
- 你自己的 Claude Code 会话（包括后台 Agent）会和预热共用同一个窗口：窗口过期后谁先发消息谁就开始了新窗口，这本身没问题，只是验证时分不清是谁触发的。
- 预热会消耗少量真实额度（每次一句 hi）；验证失败时会退避，不会无限重试。

## Agent 快速上手

### 目标
一个原生 SwiftUI 菜单栏应用（无 Dock 图标），负责读取三家工具的 5 小时额度重置时间，到点发送最便宜的 "hi"。它不改各工具的配置，也不刷新令牌。

### 以哪里为准
- 入口、菜单界面、命令行模式：`Sources/QuotaPrewarm/App.swift`
- 调度、验证、退避：`Sources/QuotaPrewarm/Engine.swift`
- 三家额度读取：`Sources/QuotaPrewarm/Providers.swift`
- 预热命令：`Sources/QuotaPrewarm/Prewarm.swift`
- 子进程、路径、日志：`Sources/QuotaPrewarm/Shell.swift`
- 数据模型和设置：`Sources/QuotaPrewarm/Models.swift`
- 打包成 .app：`scripts/build-app.sh`

### 常用命令
```bash
swift build -c release                 # 编译
./scripts/build-app.sh                 # 打包成 build/QuotaPrewarm.app
build/QuotaPrewarm.app/Contents/MacOS/QuotaPrewarm --cli status   # 只读，不发送
```

### 边界
- `--cli prewarm` 和“立即预热”会消耗真实额度，执行前要先征得用户同意。
- 绝不能记录或提交令牌，也不能提交 `~/Library/Application Support/QuotaPrewarm/` 里的内容。
- 没有自动化测试；验证方法是编译，再用 `--cli status` 和 `--snapshot` 检查结果。

## 许可证

[MIT](./LICENSE)

## 参考与致谢

以下项目都是 MIT 许可证。本项目没有直接拷贝它们的代码，只参考了思路：

- [steipete/CodexBar](https://github.com/steipete/CodexBar)：用钥匙串里的 Claude OAuth 令牌读 `/api/oauth/usage`、用 `codex app-server` 读 Codex 额度的思路。
- [Utakata/CCAutoRenew](https://github.com/Utakata/CCAutoRenew)：到点发一条消息续上 Claude 5 小时块、用 ccusage 推算块的思路。
- [yesongh/quota-beat](https://github.com/yesongh/quota-beat)：用 `pmset` 定时唤醒 Mac 再发送的思路。
- [hakupao/stoker](https://github.com/hakupao/stoker)：用 launchd 定时给 Claude Code / Codex 发轻量请求预热窗口、记录额度快照的思路。
- [Henrik-3/AntigravityQuota](https://github.com/Henrik-3/AntigravityQuota)、[wusimpl/AntigravityQuotaWatcher](https://github.com/wusimpl/AntigravityQuotaWatcher)：Antigravity 额度读取思路（最终改用 `agy usage --json`）。
- ccusage：5 小时块的推算规则（块起点取整点，超过 5 小时或间隔超过 5 小时开新块）。
