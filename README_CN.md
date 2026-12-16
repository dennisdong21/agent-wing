<div align="center">
  <img src="docs/assets/icon_256.png" width="104" height="104" alt="代理之翼" />
  <h1>代理之翼</h1>
  <p><strong>让 Agent 自由飞翔，同时用户也能舒适使用电脑。</strong></p>
  <p>
    一款纯 Swift 原生 macOS 菜单栏工具：为 AI Agent 创建独立的 2x HiDPI 虚拟副屏、
    在副屏常驻一个专用 Chrome 窗口、把被操控的桌面应用自动移到副屏，
    并在屏幕右上角提供鼠标可穿透的轻透悬浮提示。
  </p>

  <p>
    <a href="README.md">English</a> · <strong>简体中文</strong>
  </p>

  <p>
    <img src="https://img.shields.io/badge/macOS-13.0%2B-0A84FF?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+" />
    <img src="https://img.shields.io/badge/Swift-纯原生-F05138?style=flat-square&logo=swift&logoColor=white" alt="纯原生 Swift" />
    <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" />
  </p>
</div>

<p align="center">
  <img src="docs/assets/hero-showcase-zh.png" width="100%" alt="代理之翼 macOS 桌面展示" />
</p>

---

## 解决什么问题

在 Mac 上同时开着 **Claude Code**、**Codex CLI**、**Cursor**、**Playwright MCP** 或桌面自动化 Agent 时，最常见的问题就是人机抢屏幕：

- **浏览器互不干扰**：开启副屏后，副屏里会常驻一个专给 Agent 用的 Chrome 窗口，主屏你自己正在用的 Chrome 不会被切标签或挪走。
- **被操控的 App 自动让路**：Agent 需要操作某个桌面应用时，通过 macOS 原生 `AXUIElement` 把它移到副屏。任务结束后**默认留在副屏不乱弹回**；如果你希望跑完自动搬回主屏，可在「设置」里打开。
- **知道它在干嘛，但不挡鼠标**：右上角悬浮窗显示当前应用、步骤和耗时，鼠标点击和滚轮会直接穿透到后面的窗口。
- **随时查看或接管（`⌘P`）**：按 `⌘P` 在主屏打开 2x Retina 副屏画面，开启「可点击」就能直接操作副屏里的窗口，按 `Esc` 立刻关闭并回到刚才的应用。
- **零外部依赖**：纯 Swift AppKit 应用 + Python 3 标准库命令行与 Hook，不需要装额外的 GUI 驱动服务。

---

## 主要界面

### 悬浮提示（支持点击穿透）
macOS 26+ 使用系统原生 `NSGlassEffectView`（macOS 13 至 15 自动回退 `NSVisualEffectView`），支持 15% 至 100% 透明度调节，按位置分色区分「副屏 / 主屏 / 后台」。

<p align="center">
  <img src="docs/assets/hud-modes-zh.png" width="100%" alt="代理之翼悬浮提示样式" />
</p>

### 设置窗口与中英文实时切换（`⌘,`）
在设置里可以随时切换语言（中文界面显示「代理之翼」，英文界面显示「Agent Wing」，无需重启），也可以调节浮窗透明度、开关「任务结束后自动搬回主屏（默认关闭）」以及检查系统权限。

<p align="center">
  <img src="docs/assets/settings-window-zh.png" width="62%" alt="代理之翼设置窗口" />
</p>

### 操作记录（`⌘H`）
本地自动保留最近 500 条记录（`~/Library/Application Support/AgentWing/history.jsonl`），随时查看是哪个工具、何时操作了哪个应用以及具体耗时。

<p align="center">
  <img src="docs/assets/history-window-zh.png" width="84%" alt="代理之翼操作记录窗口" />
</p>

---

## 架构简图

```mermaid
flowchart LR
    subgraph Callers["Agent 与脚本"]
        A1["Claude Code / Codex Hook"]
        A2["Python SDK (WingLease)"]
        A3["命令行 / HTTP"]
    end

    subgraph App["Agent Wing.app (127.0.0.1:18765)"]
        API["本地 HTTP 服务"]
        VD["2x HiDPI 虚拟副屏<br/>(CGVirtualDisplay)"]
        AX["窗口管理<br/>(AXUIElement + 副屏 Chrome)"]
        PREV["2x 副屏画面<br/>(ScreenCaptureKit)"]
        HUD["悬浮提示 + 操作记录"]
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

## 快速安装

### 环境要求
- macOS 13.0+（推荐 macOS 14+ 以开启 2x `.best` 画面采集）
- Xcode Command Line Tools（`xcode-select --install`）
- Python 3.9+（仅用标准库）

### 编译并启动

```bash
git clone https://github.com/dennisdong21/agent-wing.git
cd agent-wing
./install.sh
```

脚本会编译 `/Applications/Agent Wing.app`，链接 `~/.local/bin/agent-wing`，并配置登录自启。

### 常用命令

```bash
agent-wing health              # 查看运行状态
agent-wing demo                # 8 秒浮窗测试
agent-wing stage on            # 开启 2x 副屏 + 专用 Chrome
agent-wing stage preview open  # 打开副屏画面（Esc 关闭）
agent-wing settings            # 打开设置窗口
agent-wing lang en             # 实时切英文（auto | en | zh）
```

---

## 接入方式

### Claude Code / Codex 通用 Hook

在 `~/.claude/settings.json` 中把 `PreToolUse` 和 `PostToolUse` 指向 `integrations/agent_wing_hook.py`：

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

即使未启动应用，Hook 也会直接返回 `0`，不会阻塞任何工具调用。

### Python SDK

```python
from agent_wing import WingLease

with WingLease(
    "导出幻灯片",
    target_app="Keynote",
    mode="vdisplay",
    est_sec=20,
    auto_park=True,
) as lease:
    lease.update(step=1, total_steps=2, detail="更新图表数据")
    # ... 执行自动化 ...
    lease.update(step=2, total_steps=2, detail="保存为 PDF")
```

### 本地 HTTP 接口（`127.0.0.1:18765`）

可通过 `AGENT_WING_PORT` 修改端口。

| 接口 | 方法 | 说明 |
| :--- | :--- | :--- |
| `/health` | `GET` | 查询状态、当前语言、端口、权限与副屏状态 |
| `/lease/start` | `POST` | 显示悬浮提示（`id`, `title`, `detail`, `target_app`, `mode`, `est_sec`, `step`, `total_steps`） |
| `/lease/update` | `POST` | 更新当前任务进度与说明 |
| `/lease/end` | `POST` | 结束提示并写入操作记录 |
| `/vdisplay/stage-on` | `POST` | 开启 2x 虚拟副屏并准备副屏 Chrome 窗口 |
| `/vdisplay/stage-off` | `POST` | 拉回所有窗口并关闭虚拟副屏 |
| `/vdisplay/app-hold` | `POST` | 申请应用锁并将其移到副屏 |
| `/vdisplay/app-release` | `POST` | 释放锁（仅在设置开启自动搬回时才会移回主屏） |
| `/vdisplay/auto-config` | `GET/POST` | 读取或开关 `enabled`（自动移入）与 `auto_return_enabled`（自动搬回） |
| `/vdisplay/preview` | `POST` | 打开/关闭副屏画面（`{"action":"toggle"}`） |
| `/settings/open` | `POST` | 打开设置窗口 |
| `/language` | `POST` | 实时切换界面语言（`{"language":"auto"|"en"|"zh"}`） |
| `/hide-for-capture` | `POST` | 截屏前短暂隐藏浮窗（`duration_ms`） |

---

## macOS 权限与签名说明

- **屏幕录制**（仅副屏预览需要）：macOS 15 及以上系统会拦截临时签名（`-`）的 `ScreenCaptureKit` 采集。在 **Xcode → Settings → Accounts → Manage Certificates** 用免费 Apple ID 生成一个 **Apple Development** 证书（无需付费开发者账号），再运行 `./build.sh` 即可稳定签名并在重编后保留权限。
- **辅助功能**（窗口移动与预览窗点击需要）：在「系统设置 → 隐私与安全性 → 辅助功能」勾选 `Agent Wing.app`。
- **本地运行**：仅监听 `127.0.0.1`，不上传任何数据。

---

## 计划功能

- [x] 2x Retina 虚拟副屏（`CGVirtualDisplay`）
- [x] 副屏专用 Chrome 窗口
- [x] 原生 `AXUIElement` 自动移入与可选自动搬回（默认关闭）
- [x] 2x ScreenCaptureKit 副屏预览与点击输入透传
- [x] 点击穿透悬浮提示 + 500 条操作记录
- [x] 原生设置窗口（`⌘,`）与中英文实时切换
- [ ] Apple Developer ID 公证安装包 `.dmg` 与 Homebrew Cask
- [ ] 按应用自定义规则面板
- [ ] 原生 MCP Server（`agent-wing-mcp`）

## 开源协议

[MIT](LICENSE) · 欢迎提 Issue 或 PR（见 [CONTRIBUTING.md](CONTRIBUTING.md)）。
