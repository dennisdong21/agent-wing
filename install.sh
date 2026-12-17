#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="${AGENT_WING_APP_OUT:-/Applications/Agent Wing.app}"
BIN_DIR="$HOME/.local/bin"
PLIST="$HOME/Library/LaunchAgents/com.agentwing.app.plist"
PORT="${AGENT_WING_PORT:-18765}"

echo "[Agent Wing] Step 1/3: Building Agent Wing.app..."
bash "$ROOT/build.sh"

# Register bundle with LaunchServices so macOS 26+ ControlCenter recognizes the status bar item cleanly
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true

echo "[Agent Wing] Step 2/3: Installing CLI to $BIN_DIR/agent-wing..."
mkdir -p "$BIN_DIR"
chmod +x "$ROOT/agent_wing.py" "$ROOT/integrations/agent_wing_hook.py"
ln -sf "$ROOT/agent_wing.py" "$BIN_DIR/agent-wing"

echo "[Agent Wing] Step 3/3: Registering LaunchAgent..."
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.agentwing.app</string>
  <key>ProgramArguments</key>
  <array>
    <string>${APP}/Contents/MacOS/AgentWing</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>AGENT_WING_PORT</key><string>${PORT}</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)/com.agentwing.app" 2>/dev/null || true
sleep 0.6
if ! launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; then
  launchctl kickstart -k "gui/$(id -u)/com.agentwing.app" 2>/dev/null || open -a "$APP"
fi
sleep 1.2

if curl -fsS "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
  echo "[Agent Wing] Running cleanly on http://127.0.0.1:${PORT}"
  echo "[Agent Wing] Try: agent-wing demo"
else
  echo "[Agent Wing] Installed. Open '$APP' or check LaunchAgent logs if not yet listening."
fi
