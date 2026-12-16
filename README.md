<div align="center">
  <img src="docs/assets/icon_256.png" width="104" height="104" alt="Agent Wing" />
  <h1>Agent Wing</h1>
  <p><strong>Let AI Agents fly freely, while you comfortably use your Mac.</strong></p>
  <p>
    A native Swift menu bar app for macOS that creates a 2x HiDPI virtual display for AI agents,
    keeps a dedicated Chrome window parked there, moves controlled desktop apps out of your way,
    and shows a lightweight click-through HUD in the top-right corner.
  </p>

  <p>
    <strong>English</strong> · <a href="README_CN.md">简体中文</a>
  </p>

  <p>
    <img src="https://img.shields.io/badge/macOS-13.0%2B-0A84FF?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+" />
    <img src="https://img.shields.io/badge/Swift-Native-F05138?style=flat-square&logo=swift&logoColor=white" alt="Native Swift" />
    <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" />
  </p>
</div>

<p align="center">
  <img src="docs/assets/hero-showcase.png" width="100%" alt="Agent Wing on macOS Desktop" />
</p>

---

## What It Solves

Running **Claude Code**, **Codex CLI**, **Cursor**, **Playwright MCP**, or desktop automation agents on your main Mac usually means fighting for the same screen:

- **Your browser stays yours**: Agent Wing parks one dedicated Chrome window on the virtual display for browser tools, leaving your main-screen Chrome windows alone.
- **Controlled apps stay out of your way**: When an agent drives a desktop app, Agent Wing moves it to the virtual display via native macOS Accessibility (`AXUIElement`). Apps stay there once moved; optional auto-return to the main screen is **off by default** and can be enabled in Settings.
- **Always visible, never in the way**: A translucent click-through HUD appears below the menu bar showing the app, current step, and elapsed/estimated time. Mouse clicks pass straight through.
- **Peek or take over anytime (`⌘P`)**: Open the 2x Retina ScreenCaptureKit preview window on your main display to watch or interact directly (click, drag, scroll, type), then press `Esc` to close and return focus.
- **Zero external dependencies**: Pure Swift AppKit app + Python 3 stdlib CLI and Hook.

---

## Features

### Click-Through HUD
Uses `NSGlassEffectView` on macOS 26+ (and `NSVisualEffectView` on macOS 13–15) with an opacity slider (15%–100%) and color-coded modes (`Wing`, `Main`, `Background`).

<p align="center">
  <img src="docs/assets/hud-modes.png" width="100%" alt="Agent Wing HUD Modes" />
</p>

### Settings & Live Language Switch (`⌘,`)
Switch between **English (Agent Wing)** and **简体中文 (代理之翼)** immediately without restarting, adjust HUD opacity, toggle auto-move and optional auto-return (off by default), and check macOS permissions from one window.

<p align="center">
  <img src="docs/assets/settings-window.png" width="62%" alt="Agent Wing Settings Window" />
</p>

### Activity Log (`⌘H`)
Stores the last 500 actions locally in `~/Library/Application Support/AgentWing/history.jsonl` so you can check which tool touched which app and for how long.

<p align="center">
  <img src="docs/assets/history-window.png" width="84%" alt="Agent Wing Activity Log" />
</p>

---

## Architecture

```mermaid
flowchart LR
    subgraph Callers["Agents & Scripts"]
        A1["Claude Code / Codex Hook"]
        A2["Python SDK (WingLease)"]
        A3["CLI / HTTP"]
    end

    subgraph App["Agent Wing.app (127.0.0.1:18765)"]
        API["Loopback HTTP Server"]
        VD["2x HiDPI Virtual Display<br/>(CGVirtualDisplay)"]
        AX["Window Manager<br/>(AXUIElement + Standby Chrome)"]
        PREV["2x Preview Window<br/>(ScreenCaptureKit)"]
        HUD["Click-Through HUD + Log"]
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

## Quick Start

### Requirements
- macOS 13.0+ (macOS 14+ recommended for `.best` 2x ScreenCaptureKit capture)
- Xcode Command Line Tools (`xcode-select --install`)
- Python 3.9+ (standard library only)

### Install

```bash
git clone https://github.com/dennisdong21/agent-wing.git
cd agent-wing
./install.sh
```

This builds `/Applications/Agent Wing.app`, links `~/.local/bin/agent-wing`, and sets up a LaunchAgent.

### Basic Commands

```bash
agent-wing health              # Check local service
agent-wing demo                # 8-second HUD test
agent-wing stage on            # Create 2x virtual display + standby Chrome
agent-wing stage preview open  # Open 2x preview window (Esc to close)
agent-wing settings            # Open Settings window
agent-wing lang zh             # Switch UI to Chinese live (auto | en | zh)
```

---

## Integrations

### Claude Code / Codex Hook

Point `PreToolUse` and `PostToolUse` in `~/.claude/settings.json` to `integrations/agent_wing_hook.py`:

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

If `Agent Wing.app` isn't running, the hook exits `0` immediately and never blocks tool calls.

### Python SDK

```python
from agent_wing import WingLease

with WingLease(
    "Exporting slides",
    target_app="Keynote",
    mode="vdisplay",
    est_sec=20,
    auto_park=True,
) as lease:
    lease.update(step=1, total_steps=2, detail="Updating charts")
    # ... automation ...
    lease.update(step=2, total_steps=2, detail="Saving PDF")
```

### Local HTTP API (`127.0.0.1:18765`)

Override port via `AGENT_WING_PORT`.

| Endpoint | Method | Description |
| :--- | :--- | :--- |
| `/health` | `GET` | App status, language, port, permissions, and virtual display state |
| `/lease/start` | `POST` | Show a HUD card (`id`, `title`, `detail`, `target_app`, `mode`, `est_sec`, `step`, `total_steps`) |
| `/lease/update` | `POST` | Update an active HUD card |
| `/lease/end` | `POST` | Dismiss card and save entry to Activity Log |
| `/vdisplay/stage-on` | `POST` | Create 2x HiDPI virtual display and standby Chrome window |
| `/vdisplay/stage-off` | `POST` | Return all windows to main display and remove virtual display |
| `/vdisplay/app-hold` | `POST` | Hold an app and move it to the virtual display |
| `/vdisplay/app-release` | `POST` | Release hold (returns app only if auto-return is enabled in Settings) |
| `/vdisplay/auto-config` | `GET/POST` | Read or toggle `enabled` (auto-move) and `auto_return_enabled` |
| `/vdisplay/preview` | `POST` | Open, close, or toggle preview window (`{"action":"toggle"}`) |
| `/settings/open` | `POST` | Open the native Settings window |
| `/language` | `POST` | Switch UI language live (`{"language":"auto"|"en"|"zh"}`) |
| `/hide-for-capture` | `POST` | Temporarily hide HUD (`duration_ms`) before taking a screenshot |

---

## macOS Permissions & Signing

- **Screen Recording** *(needed for Preview window)*: On macOS 15+, `ScreenCaptureKit` rejects ad-hoc (`-`) binaries even when enabled in System Settings. Create a free **Apple Development** certificate in **Xcode → Settings → Accounts → Manage Certificates** (no paid developer account required), then re-run `./build.sh`. The script picks up your certificate automatically and keeps TCC permissions intact across rebuilds.
- **Accessibility** *(needed for window moving & interactive preview)*: Grant access to `Agent Wing.app` in **System Settings → Privacy & Security → Accessibility**.
- **Privacy**: Listens only on `127.0.0.1`. No analytics or external network calls.

---

## Roadmap

- [x] 2x Retina HiDPI virtual display (`CGVirtualDisplay`)
- [x] Dedicated standby Chrome window
- [x] Native `AXUIElement` window moving with optional auto-return (off by default)
- [x] 2x ScreenCaptureKit preview with input forwarding
- [x] Click-through HUD + 500-entry Activity Log
- [x] Settings window (`⌘,`) with instant English / Chinese switching
- [ ] Notarized `.dmg` release & Homebrew Cask
- [ ] Per-app window rules UI
- [ ] Native MCP server (`agent-wing-mcp`)

## License

[MIT](LICENSE) · Contributions welcome ([CONTRIBUTING.md](CONTRIBUTING.md)).
