#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="${AGENT_WING_APP_OUT:-/Applications/Agent Wing.app}"
BIN="$APP/Contents/MacOS/AgentWing"
MACOS_MIN="${AGENT_WING_MACOS_MIN:-13.0}"
ARCH="$(uname -m)"
GIT_SHA="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo dev)"
BUILD_DATE="$(git -C "$ROOT" log -1 --format=%cs 2>/dev/null || date +%Y-%m-%d)"

echo "[Agent Wing] Building for ${ARCH}-apple-macosx${MACOS_MIN} (${GIT_SHA}, ${BUILD_DATE})..."
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

if [[ -f "$ROOT/assets/AppIcon.icns" ]]; then
  cp "$ROOT/assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Agent Wing</string>
  <key>CFBundleDisplayName</key><string>Agent Wing</string>
  <key>CFBundleIdentifier</key><string>io.agentwing.app</string>
  <key>CFBundleVersion</key><string>1.0.3</string>
  <key>CFBundleShortVersionString</key><string>1.0.3</string>
  <key>CFBundleExecutable</key><string>AgentWing</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>AgentWingBuildCommit</key><string>${GIT_SHA}</string>
  <key>AgentWingBuildDate</key><string>${BUILD_DATE}</string>
  <key>AgentWingRepoPath</key><string>${ROOT}</string>
  <key>LSMinimumSystemVersion</key><string>${MACOS_MIN}</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSScreenCaptureUsageDescription</key><string>Agent Wing uses Screen Recording to render the crisp 2x Retina live preview of your AI Agent virtual display.</string>
  <key>NSAppleEventsUsageDescription</key><string>Agent Wing uses Automation to manage one dedicated Standby Chrome window on the virtual display without touching your main-screen browser.</string>
</dict>
</plist>
EOF

plutil -lint "$APP/Contents/Info.plist"

SDK="$(xcrun --show-sdk-path)"
swiftc -O \
  -sdk "$SDK" \
  -target "${ARCH}-apple-macosx${MACOS_MIN}" \
  -import-objc-header "$ROOT/src/CGVirtualDisplayPrivate.h" \
  -framework Cocoa \
  -framework CoreGraphics \
  -framework ApplicationServices \
  -framework QuartzCore \
  -framework ScreenCaptureKit \
  -framework CoreMedia \
  -framework CoreVideo \
  "$ROOT/src/main.swift" \
  -o "$BIN"

# Select a stable signing identity by SHA-1 hash so macOS preserves Screen Recording & Accessibility TCC grants
SIGN_ID="${AGENT_WING_SIGN_ID:-}"
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk '(/Developer ID Application|Apple Development/) && !/REVOKED/{print $2; exit}' || true)"
fi

if [[ -n "$SIGN_ID" ]]; then
  echo "[Agent Wing] Signing with stable identity: $SIGN_ID"
  codesign --force --deep --sign "$SIGN_ID" "$APP"
else
  echo "[Agent Wing] WARNING: No Apple Development / Developer ID certificate found in Keychain."
  echo "[Agent Wing] Falling back to ad-hoc signature (-). Note: macOS 15+ ScreenCaptureKit live preview"
  echo "[Agent Wing] requires a free Personal Team 'Apple Development' certificate from Xcode."
  codesign --force --deep --sign - "$APP"
fi

codesign --verify --deep --strict "$APP"
echo "[Agent Wing] Built and verified: $APP"
