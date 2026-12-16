<div align="center">
  <img src="docs/assets/icon_256.png" width="112" height="112" alt="Agent Wing Logo" />
  <h1>Agent Wing · 代理之翼</h1>
  <p><strong>让 Agent 自由飞翔，同时用户也能舒适使用电脑。</strong></p>
  <p>
    一款纯原生 Swift、零第三方依赖的 macOS 菜单栏应用：为 AI Agent 提供专属 <strong>2x Retina 虚拟副屏</strong>、
    常驻副屏的 <strong>专用 Standby Chrome 窗口</strong>、桌面应用 <strong>按需自动移入与自动归回</strong>，
    以及 <strong>鼠标可穿透的液态毛玻璃悬浮 HUD</strong>，从此告别 AI 抢鼠标、抢焦点、乱切浏览器标签页。
  </p>

  <p>
    <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="README_JA.md">日本語</a> · <a href="README_KO.md">한국어</a> · <a href="README_ES.md">Español</a>
  </p>

  <p>
    <img src="https://img.shields.io/badge/macOS-13.0%2B-0A84FF?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+" />
    <img src="https://img.shields.io/badge/Swift-纯原生-F05138?style=flat-square&logo=swift&logoColor=white" alt="Pure Swift" />
    <img src="https://img.shields.io/badge/第三方依赖-零依赖-30D158?style=flat-square" alt="Zero Dependencies" />
    <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" />
  </p>
</div>

<p align="center">
  <img src="docs/assets/hero-showcase-zh.png" width="100%" alt="Agent Wing 代理之翼 Mac 桌面右上角实景展示图" />
</p>

---

## 为什么需要 Agent Wing？

当你在 Mac 上运行 **Claude Code**、**Codex CLI**、**Cursor**、**OpenClaw**、**Playwright MCP** 或各类桌面 GUI Agent 时，最痛的体验往往是人机抢屏幕：

| 没有 Agent Wing | 使用 Agent Wing 代理之翼 |
| :--- | :--- |
| Agent 动不动抢走你的 Chrome，打断正在看的网页和标签页 | **专用 Standby Chrome** 常驻虚拟副屏专供 Agent 使用，**主屏你的 Chrome 纹丝不动** |
| 被操控的桌面 App 突然弹到最前面，打断打字和写代码 | **按需自动移入 / 自动归回**：Agent 开工时自动把目标 App 滑入副屏，任务结束冷却后平滑归回主屏原位 |
| 后台跑着一堆 Agent，完全不知道它正在点哪个 App、还要多久 | **点击穿透液态毛玻璃 HUD**：右上角轻透显示操控 App、具体动作、进度条与剩余时间，鼠标点击直接穿透 |
| 看不见副屏里发生了什么，或者副屏模糊没法直接点 | **2x Retina 实时预览窗（`⌘P`）**：原生 2 倍清晰度监看，可随时一键开启键鼠透传操作，按 `Esc` 秒回主屏 |
| 笨重的 Electron 套壳或依赖一堆外部 GUI 驱动服务 | **100% 纯 Swift AppKit 原生编写** + Python 标准库 CLI（极低内存占用，零外部依赖） |

---

## 核心特性

### 1. 2x Retina HiDPI 虚拟副屏 + 实时交互预览窗
- 基于 macOS 原生 `CGVirtualDisplay` 创建与主屏逻辑分辨率一致的 **2x Retina HiDPI 虚拟副屏**，字体与界面锐利清晰。
- 按下 **`⌘P`**（或在菜单栏一键点击）即可在物理主屏居中打开 **ScreenCaptureKit 2x `.best` 30fps 实时预览窗**。
- 支持一键开启 **「鼠标可点副屏」**：直接在预览窗内点击、拖拽、滚轮和键入操作副屏应用，操作完毕自动将鼠标归位主屏；按 **`Esc`** 或 **`⌘W`** 立刻关闭预览并把焦点还给你刚才正在用的 App。

### 2. 专用 Standby Chrome + 桌面 App 按需自动移入与归回
- **专用 Standby Chrome**：开启副屏待命后，自动在副屏维持一个专供 Agent 调度的 Chrome 窗口（完美兼容 Playwright、CDP、WebBridge、Browser MCP），绝不碰你主屏上正在浏览的 Chrome 窗口。
- **按需自动移入与归回**：通过原生 macOS `AXUIElement` 窗口引擎实现引用计数锁（Hold），当 Agent 需要操控任意桌面应用（如 Figma、Slack、Numbers、Gemini 等）时自动移入副屏；全部操作结束并经过冷却期（默认 10 秒）后，自动归回主屏原始位置与大小。
- 内置防崩溃 TTL 兜底释放，并支持在菜单栏手动锁定或一键拉回任意单个窗口。

### 3. 鼠标穿透的液态毛玻璃悬浮 HUD
- macOS 26+ 原生启用官方 `NSGlassEffectView` 液态毛玻璃（macOS 13 至 15 自动降级为 `NSVisualEffectView`），菜单栏内嵌 **15% 至 100% 透明度实时滑块**。
- **彻底鼠标穿透（`ignoresMouseEvents = true`）**：无论卡片浮在哪里，都不会挡住你点击、滚轮或选中背后的窗口。
- **四色状态一目了然**：天蓝（虚拟副屏隔离运行）、绯红（主屏前台操控提醒）、青绿（后台静默）、紫罗兰（超时提醒）。

<p align="center">
  <img src="docs/assets/hud-modes-zh.png" width="100%" alt="Agent Wing 四色点击穿透悬浮 HUD" />
</p>

### 4. 操控历史与命令来源审计窗口
- 自动持久化记录最近 500 条 Agent 操控历史（`~/Library/Application Support/AgentWing/history.jsonl`）。
- 按 **`⌘H`** 打开原生历史窗口，随时审计哪个工具/Hook 在何时操控了哪个 App、耗时多久，并查看完整命令来源。

<p align="center">
  <img src="docs/assets/history-window-zh.png" width="88%" alt="Agent Wing 原生操控历史与来源追踪窗口" />
</p>

---

## 系统架构

```mermaid
flowchart LR
    subgraph Agents["AI Agent 与自动化工具"]
        A1["Claude Code / Codex CLI<br/>(通用 Pre/PostToolUse Hook)"]
        A2["Python 脚本<br/>(WingLease SDK)"]
        A3["Playwright / MCP / Shell<br/>(HTTP / CLI)"]
    end

    subgraph Core["Agent Wing.app (纯 Swift 原生 · 127.0.0.1:18765)"]
        API["本地环回 HTTP 服务"]
        VD["2x HiDPI 虚拟副屏<br/>(CGVirtualDisplay)"]
        AX["原生窗口引擎<br/>(AXUIElement + Standby Chrome)"]
        PREV["2x 实时预览窗<br/>(ScreenCaptureKit + 键鼠透传)"]
        HUD["点击穿透液态 HUD<br/>+ 500 条历史审计库"]
    end

    A1 --> API
    A2 --> API
    A3 --> API
    API --> VD
    API --> AX
    API --> HUD
    VD --- PREV
    VD --- AX
```

---

## 30 秒快速上手

### 环境要求
- **macOS 13.0+**（推荐 macOS 14+ 获得 `.best` 2x Retina 预览采集；macOS 26+ 解锁原生 `NSGlassEffectView`）
- **Xcode Command Line Tools**（`xcode-select --install`）与 **Python 3.9+**（仅用标准库，无需 `pip install`）

### 一键编译安装

```bash
git clone https://github.com/dennisdong21/agent-wing.git
cd agent-wing
./install.sh
```

`install.sh` 会自动编译并签名 `/Applications/Agent Wing.app`、安装 `~/.local/bin/agent-wing` 命令行工具，并注册开机自启 `LaunchAgent`。

### 立即体验

```bash
# 1. 检查本地服务状态
agent-wing health

# 2. 运行 8 秒悬浮窗与菜单栏亮星演示
agent-wing demo

# 3. 开启 2x Retina 虚拟副屏待命 + 专用 Standby Chrome
agent-wing stage on

# 4. 打开 2x 实时预览窗（按 Esc 立刻返回主屏）
agent-wing stage preview open
```

---

## 开箱即用接入方式

### 1. Claude Code / Codex CLI 通用 Hook

将 `integrations/agent_wing_hook.py` 配入 `~/.claude/settings.json`，即可在触发 Playwright、Puppeteer、Chrome DevTools、Computer Use 或 AppleScript 工具时，自动弹出 HUD 并按需将目标 App 移入虚拟副屏：

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": ".*",
        "hooks": [
          {
            "type": "command",
            "command": "python3 /path/to/agent-wing/integrations/agent_wing_hook.py"
          }
        ]
      }
    ],
    "PostToolUse": [
      {
        "matcher": ".*",
        "hooks": [
          {
            "type": "command",
            "command": "python3 /path/to/agent-wing/integrations/agent_wing_hook.py"
          }
        ]
      }
    ]
  }
}
```

> Hook 完全非阻塞，即便未运行 `Agent Wing.app` 也会静默返回 `0`，绝不影响 Agent 正常工作。

### 2. 零依赖 Python SDK

```python
from agent_wing import WingLease

with WingLease(
    "正在整理季度演示文稿",
    target_app="Keynote",
    mode="vdisplay",
    est_sec=20,
    auto_park=True,   # 自动移入虚拟副屏；结束 10 秒后平滑归回主屏
) as lease:
    lease.update(step=1, total_steps=2, detail="正在更新图表数据")
    # ... 执行 Agent 自动化步骤 ...
    lease.update(step=2, total_steps=2, detail="导出 PDF 文件")
```

### 3. 本地 HTTP 接口（`127.0.0.1:18765`）

可通过环境变量 `AGENT_WING_PORT` 自定义端口，界面语言自动跟随 macOS 系统语言（也支持 `AGENT_WING_LANG=zh|en` 显式指定）。

| 接口 | 方法 | 说明 |
| :--- | :--- | :--- |
| `/health` | `GET` | 查询运行状态、版本、辅助功能授权与副屏状态 |
| `/lease/start` | `POST` | 开启悬浮 HUD 任务卡片（`id`, `title`, `detail`, `target_app`, `mode`, `est_sec`, `step`, `total_steps`） |
| `/lease/update` | `POST` | 实时更新进度、步骤或具体任务描述 |
| `/lease/end` | `POST` | 结束任务卡片并归档进操控历史 |
| `/vdisplay/stage-on` | `POST` | 创建 2x HiDPI 虚拟副屏并确保专用 Standby Chrome 就绪 |
| `/vdisplay/stage-off` | `POST` | 将副屏窗口全部归回主屏并卸载虚拟副屏 |
| `/vdisplay/app-hold` | `POST` | 为指定 App 申请引用计数锁并自动移入副屏 |
| `/vdisplay/app-release` | `POST` | 释放锁并在冷却期（`grace_sec`）后自动归回主屏 |
| `/vdisplay/preview` | `POST` | 打开/关闭/切换 2x 实时预览窗（`{"action":"toggle"}`） |
| `/hide-for-capture` | `POST` | 截屏前临时隐藏 HUD（`duration_ms`）避免入镜 |

---

## macOS 权限与签名常见问题

### 为什么 macOS 15+ 上实时预览需要 Apple Development 证书签名？
在 macOS 15+（Sequoia / Tahoe）中，`ScreenCaptureKit` 会在运行时拦截临时签名（ad-hoc `-`），哪怕你在「系统设置 → 隐私与安全性 → 录屏与系统录音」里打开了开关也会报 TCC 拒绝。

**免费 2 分钟解决（无需购买 $99 开发者账号）：**
1. 打开 **Xcode → Settings → Accounts**，登录任意免费 Apple ID。
2. 点击 **Manage Certificates… → `+` → Apple Development**（免费有效期 1 年，到期可免费续签）。
3. 重新运行 `./build.sh`，脚本会自动按 SHA-1 指纹选用你的证书签名，重编后录屏与辅助功能权限也会持久保留。

### 隐私与权限边界
- **屏幕录制**（可选，仅实时预览需要）：用于通过 ScreenCaptureKit 渲染虚拟副屏 2x 实时画面。
- **辅助功能**（推荐开启）：用于原生 `AXUIElement` 自动移入/归回窗口以及预览窗键鼠透传。
- **自动化 → Google Chrome**（可选）：用于在副屏创建和管理唯一的 Standby Chrome 窗口，绝不读取或修改你主屏的浏览器内容。
- **纯本地运行、零遥测**：服务严格仅监听 `127.0.0.1`，不联网上传任何信息。

---

## 路线图（Roadmap）

Agent Wing 采用透明的 **MIT Open-Core** 路线：核心 2x 虚拟副屏、Standby Chrome、原生自动移入/归回、液态 HUD、CLI 与通用 Hook 永久 **MIT 开源免费**。

- [x] 原生 2x Retina HiDPI 虚拟副屏（`CGVirtualDisplay`）
- [x] 副屏专用 Standby Chrome（与主屏 Chrome 彻底隔离）
- [x] 纯 Swift `AXUIElement` 按需自动移入与归回引擎
- [x] 2x ScreenCaptureKit 实时预览窗（含键鼠透传与 `Esc` 秒回）
- [x] 鼠标穿透液态毛玻璃 HUD + 500 条命令来源审计窗
- [x] 中英文自动双语界面
- [ ] Apple Developer ID 公证版一键安装 `.dmg` 与 Homebrew Cask
- [ ] 可视化按 App 自动移入/归回规则引擎与多副屏配置
- [ ] 原生 MCP Server（`agent-wing-mcp`）零配置接入
- [ ] Sparkle 自动更新与 Claude Code / Codex / Cursor 一键配置向导

---

## 贡献与开源协议

欢迎提交 Issue、PR 或分享你的 Agent 工作流配置！详见 [CONTRIBUTING.md](CONTRIBUTING.md)。

本项目基于 [MIT License](LICENSE) 开源。
