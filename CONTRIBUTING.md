# Contributing to Agent Wing

Thanks for helping make AI Agents fly freely without stealing the user's Mac screen!

## Development Setup

1. Requirements: macOS 13+ (macOS 14+ recommended for `.best` 2x Retina ScreenCaptureKit capture; macOS 26+ enables native `NSGlassEffectView` liquid frosted glass), Xcode Command Line Tools, and Python 3.9+.
2. Build into a local folder without touching `/Applications`:
   ```bash
   AGENT_WING_APP_OUT=./dist/Agent\ Wing.app ./build.sh
   AGENT_WING_PORT=18766 "./dist/Agent Wing.app/Contents/MacOS/AgentWing"
   ```
3. Run a quick smoke test:
   ```bash
   AGENT_WING_PORT=18766 python3 ./agent_wing.py health
   AGENT_WING_PORT=18766 python3 ./agent_wing.py demo
   ```

## Guidelines

- Keep the core Swift app (`src/main.swift`) zero-dependency (AppKit + native macOS frameworks only).
- Keep the CLI (`agent_wing.py`) and universal hook (`integrations/agent_wing_hook.py`) strictly Python 3 standard library only.
- Use `L("English", "中文")` for all user-facing strings in Swift so both global and Chinese macOS users get a native experience.
- Never hardcode user home paths or personal app workflows.
