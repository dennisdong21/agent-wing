<div align="center">
  <img src="docs/assets/icon_256.png" width="112" height="112" alt="Agent Wing Logo" />
  <h1>Agent Wing · 代理之翼</h1>
  <p><strong>Let AI Agents fly freely, while you comfortably use your Mac.</strong></p>
  <p>
    A native, zero-dependency macOS menu bar app that gives AI Agents their own <strong>2x Retina Virtual Display</strong>,
    a dedicated <strong>Standby Chrome window</strong>, <strong>on-demand auto-park &amp; auto-return</strong> for desktop apps,
    and a <strong>click-through liquid frosted-glass HUD</strong> — so agents never steal your mouse, focus, or browser again.
  </p>

  <p>
    <strong>English</strong> · <a href="README_CN.md">简体中文</a> · <a href="README_JA.md">日本語</a> · <a href="README_KO.md">한국어</a> · <a href="README_ES.md">Español</a>
  </p>

  <p>
    <img src="https://img.shields.io/badge/macOS-13.0%2B-0A84FF?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+" />
    <img src="https://img.shields.io/badge/Swift-Pure%20Native-F05138?style=flat-square&logo=swift&logoColor=white" alt="Pure Swift" />
    <img src="https://img.shields.io/badge/Dependencies-Zero-30D158?style=flat-square" alt="Zero Dependencies" />
    <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" />
  </p>
</div>

<p align="center">
  <img src="docs/assets/hero-showcase.png" width="100%" alt="Agent Wing Overview — Physical Main Display vs 2x Retina Virtual Wing" />
</p>

---

## Why Agent Wing?

If you run **Claude Code**, **Codex CLI**, **Cursor**, **OpenClaw**, **Playwright MCP**, or desktop computer-use agents on your Mac, you already know the frustration:

| Without Agent Wing | With Agent Wing |
| :--- | :--- |
| Agent hijacks your active Chrome window and disrupts your tabs | **Dedicated Standby Chrome** waits quietly on the Virtual Wing; your main-screen Chrome is **never touched** |
| Desktop apps pop over your editor and steal keyboard focus | **On-Demand Auto-Park & Auto-Return** slides target apps onto the Virtual Wing during control, then returns them after idle cooldown |
| You stare at a blank screen wondering if an agent is still clicking | **Click-Through Liquid Frosted-Glass HUD** shows exact app, action, step progress, and ETA while passing every click straight through |
| Headless virtual screens look blurry or feel like a black box | **2x Retina HiDPI Virtual Display + Live Preview (`⌘P`)** lets you peek at native 2x clarity, click/scroll/type directly, and hit `Esc` to snap right back |
| Heavy Electron wrappers or complex third-party GUI daemons | **100% Pure Swift AppKit** + Python stdlib CLI (`< 2 MB` binary, zero external runtime dependencies) |

---

## Core Features

### 1. 2x Retina HiDPI Virtual Display + Live Interactive Preview
- Creates a native macOS `CGVirtualDisplay` matching your primary display's logical resolution at true **2x Retina HiDPI**.
- Press **`⌘P`** (or click from the menu bar) to open a crisp **ScreenCaptureKit 2x `.best` 30fps live preview window**, always anchored safely on your physical main display.
- Toggle **Interactive Control** to click, drag, scroll, and type directly into the virtual display while automatically snapping your cursor back to your main screen. Press **`Esc`** or **`⌘W`** anytime to close and restore focus to your previous app.

### 2. Standby Chrome + On-Demand Auto-Park & Auto-Return
- **Standby Chrome**: One dedicated Google Chrome window stays parked on the Virtual Wing for your browser agents (Playwright, CDP, WebBridge, MCP). Your personal Chrome windows on the main display stay 100% untouched.
- **Auto-Park & Auto-Return**: When an agent acquires a refcounted hold on any desktop app (e.g., Figma, Slack, Numbers, Preview, Gemini), Agent Wing moves that app onto the Virtual Wing via native macOS `AXUIElement` APIs. Once all holds finish + idle cooldown (default 10s), the app smoothly returns to its exact original main-screen position.
- Includes crash-safe TTL expiry and manual pin overrides from the menu bar.

### 3. Click-Through Liquid Frosted-Glass HUD
- Uses native macOS 26 `NSGlassEffectView` (with automatic `NSVisualEffectView` fallback on macOS 13–15) and adjustable **15%–100% opacity slider**.
- **Guaranteed Click-Through (`ignoresMouseEvents = true`)**: Never blocks a single click or scroll on the windows underneath.
- **Color-Coded Modes** at a glance:

<p align="center">
  <img src="docs/assets/hud-modes.png" width="100%" alt="Agent Wing Color-Coded HUD Modes: Virtual Wing, Main Screen, Background" />
</p>

### 4. Activity History & Full Origin Inspector
- Every task lease is automatically archived to a local 500-entry JSONL log (`~/Library/Application Support/AgentWing/history.jsonl`).
- Open the native **Activity History Window (`⌘H`)** to audit which agent/hook controlled which app, in which mode, for how long, and inspect the full command origin.

<p align="center">
  <img src="docs/assets/history-window.png" width="88%" alt="Agent Wing Native Activity History & Origin Inspector Window" />
</p>

---

## Architecture

```mermaid
flowchart LR
    subgraph Agents["AI Agents & Automation"]
        A1["Claude Code / Codex CLI<br/>(Pre/PostToolUse Hook)"]
        A2["Python Scripts<br/>(WingLease SDK)"]
        A3["Playwright / MCP / Shell<br/>(HTTP / CLI)"]
    end

    subgraph Core["Agent Wing.app (Pure Swift · 127.0.0.1:18765)"]
        API["Local Loopback HTTP Server"]
        VD["2x HiDPI Virtual Display<br/>(CGVirtualDisplay)"]
        AX["Native Window Manager<br/>(AXUIElement + Standby Chrome)"]
        PREV["2x Live Preview Window<br/>(ScreenCaptureKit + Input Pass)"]
        HUD["Click-Through Liquid HUD<br/>+ 500-Entry History Store"]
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

## Quick Start (30 Seconds)

### Requirements
- **macOS 13.0+** (macOS 14+ recommended for `.best` 2x Retina ScreenCaptureKit capture; macOS 26+ unlocks native `NSGlassEffectView`)
- **Xcode Command Line Tools** (`xcode-select --install`) and **Python 3.9+** (standard library only)

### Install & Launch

```bash
git clone https://github.com/dennisdong21/agent-wing.git
cd agent-wing
./install.sh
```

`install.sh` compiles `Agent Wing.app` into `/Applications/Agent Wing.app`, symlinks `~/.local/bin/agent-wing`, and registers a clean user `LaunchAgent`.

### Try It Immediately

```bash
# 1. Verify the local daemon is healthy
agent-wing health

# 2. Preview the click-through frosted-glass HUD (8s demo)
agent-wing demo

# 3. Enable the 2x Retina Virtual Wing + Standby Chrome window
agent-wing stage on

# 4. Open the 2x live preview window (press Esc to return)
agent-wing stage preview open
```

---

## Integrations

### 1. Claude Code / Codex CLI Universal Hook

Add `integrations/agent_wing_hook.py` to your `~/.claude/settings.json` (or equivalent MCP host hook config). It automatically detects Playwright, Puppeteer, Chrome DevTools, Computer Use, and AppleScript tool calls, updates the floating HUD, and auto-parks targeted desktop apps onto the Virtual Wing:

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

> The hook is completely non-blocking and fails open (`exit 0`) if `Agent Wing.app` is not running.

### 2. Zero-Dependency Python SDK

```python
from agent_wing import WingLease

with WingLease(
    "Exporting quarterly slides",
    target_app="Keynote",
    mode="vdisplay",
    est_sec=20,
    auto_park=True,   # Moves Keynote to Virtual Wing; returns it 10s after exit
) as lease:
    lease.update(step=1, total_steps=2, detail="Updating chart data")
    # ... your agent automation ...
    lease.update(step=2, total_steps=2, detail="Saving PDF")
```

### 3. Local Loopback HTTP API (`127.0.0.1:18765`)

Override the port anytime with `AGENT_WING_PORT`.

| Endpoint | Method | Purpose |
| :--- | :--- | :--- |
| `/health` | `GET` | Check status, version, port, Accessibility grant, and stage state |
| `/lease/start` | `POST` | Show a floating HUD task card (`id`, `title`, `detail`, `target_app`, `mode`, `est_sec`, `step`, `total_steps`) |
| `/lease/update` | `POST` | Update live progress, step count, or detail text |
| `/lease/end` | `POST` | Dismiss HUD card and archive the action into History |
| `/vdisplay/stage-on` | `POST` | Create 2x HiDPI virtual display + ensure Standby Chrome window |
| `/vdisplay/stage-off` | `POST` | Return all windows to main screen and disable virtual display |
| `/vdisplay/app-hold` | `POST` | Acquire refcounted hold and auto-park target app onto Virtual Wing |
| `/vdisplay/app-release` | `POST` | Release hold and schedule auto-return after `grace_sec` cooldown |
| `/vdisplay/preview` | `POST` | Open, close, or toggle the 2x Retina live preview (`{"action":"toggle"}`) |
| `/hide-for-capture` | `POST` | Temporarily hide HUD (`duration_ms`) right before taking a clean screenshot |

---

## macOS Permissions & Signing FAQ

### Why does Live Preview require an Apple Development certificate on macOS 15+?
On macOS 15+ (Sequoia / Tahoe), `ScreenCaptureKit` rejects ad-hoc (`-`) code signatures at runtime even if the toggle appears ON in **System Settings → Privacy & Security → Screen & System Audio Recording**.

**Free 2-minute fix (no $99 Developer Account required):**
1. Open **Xcode → Settings → Accounts** and sign in with any free Apple ID.
2. Click **Manage Certificates… → `+` → Apple Development** (valid 1 year, free to renew).
3. Re-run `./build.sh` — it automatically detects your signing identity by SHA-1 hash, signs `Agent Wing.app`, and keeps your Screen Recording & Accessibility permissions intact across rebuilds!

### Which permissions does Agent Wing use?
- **Screen Recording** *(optional, for Live Preview only)*: Renders the 2x Retina ScreenCaptureKit stream of your virtual display.
- **Accessibility** *(recommended)*: Enables native `AXUIElement` window auto-park/auto-return and interactive click/scroll/type passthrough in Live Preview.
- **Automation → Google Chrome** *(optional)*: Creates and manages the single dedicated Standby Chrome window without touching your main Chrome windows.
- **Zero telemetry / zero network**: Agent Wing binds strictly to `127.0.0.1` loopback and never sends data off your Mac.

---

## Roadmap

Agent Wing follows a transparent **MIT Open-Core** approach: the entire core virtual display, Standby Chrome, native auto-park engine, liquid HUD, CLI, and universal hook remain **free and open-source under MIT**.

- [x] Native 2x Retina HiDPI Virtual Display (`CGVirtualDisplay`)
- [x] Dedicated Standby Chrome window (zero interference with main-screen Chrome)
- [x] Pure Swift `AXUIElement` Auto-Park & Auto-Return with refcounted holds
- [x] 2x ScreenCaptureKit Live Preview with click/drag/scroll/keyboard passthrough
- [x] Click-Through Liquid Frosted-Glass HUD + 500-entry Origin Inspector
- [x] Bilingual auto-localized UI (English & 简体中文)
- [ ] One-click Apple Developer ID Notarized `.dmg` & Homebrew Cask (`brew install --cask agent-wing`)
- [ ] Per-App Rules Engine UI (custom auto-park cooldowns, excluded apps, multi-wing profiles)
- [ ] Native MCP Server (`agent-wing-mcp`) for zero-config agent discovery
- [ ] Sparkle auto-updater & menu bar quick-launch setup wizard for Claude Code / Codex / Cursor

---

## Contributing & License

Pull requests, issues, and workflow recipes are warmly welcome! See [CONTRIBUTING.md](CONTRIBUTING.md).

Licensed under the [MIT License](LICENSE).
