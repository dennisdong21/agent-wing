#!/usr/bin/env python3
"""Universal PreToolUse / PostToolUse Hook for Agent Wing.

Works out-of-the-box with Claude Code, Codex CLI, Cursor, and MCP hosts that
emit JSON hook events on stdin:
  {"hook_event_name": "PreToolUse" | "PostToolUse", "tool_name": "...", "tool_input": {...}}

Behavior:
  - Detects GUI / browser / desktop automation tool calls (Playwright, Puppeteer,
    Chrome DevTools, AppleScript, Computer Use, etc.).
  - On PreToolUse:
      1. If a desktop app is targeted, acquires an auto-park hold so Agent Wing
         automatically moves that app to the 2x HiDPI Virtual Wing.
      2. Starts a liquid frosted-glass HUD lease showing the concrete action.
  - On PostToolUse:
      1. Ends the HUD lease (logging it into Activity History).
      2. Releases the auto-park hold so the app returns smoothly after cooldown.
  - Always exits 0 silently (never blocks your AI agent if Agent Wing isn't running).
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import sys
import urllib.request
from typing import Any, Optional

PORT = int(os.environ.get("AGENT_WING_PORT", "18765"))
BASE_URL = f"http://127.0.0.1:{PORT}"
STATE_FILE = os.path.join(
    os.path.expanduser("~"),
    "Library",
    "Application Support",
    "AgentWing",
    "hook_leases.json",
)


def _post(path: str, payload: dict[str, Any], timeout: float = 0.8) -> None:
    try:
        req = urllib.request.Request(
            f"{BASE_URL}{path}",
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=timeout):
            pass
    except Exception:
        pass


def _load_state() -> dict[str, Any]:
    try:
        with open(STATE_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {}


def _save_state(state: dict[str, Any]) -> None:
    try:
        os.makedirs(os.path.dirname(STATE_FILE), exist_ok=True)
        with open(STATE_FILE, "w", encoding="utf-8") as f:
            json.dump(state, f)
    except Exception:
        pass


def _classify_tool(tool_name: str, tool_input: dict[str, Any]) -> Optional[dict[str, Any]]:
    tl = tool_name.lower()

    # 1. Browser automation MCPs (Playwright, Puppeteer, Chrome DevTools, WebBridge)
    if any(k in tl for k in ("playwright", "puppeteer", "browser_", "chrome", "webbridge", "devtools")):
        action = tool_name.split("__")[-1].replace("browser_", "").replace("_", " ").strip()
        url = str(tool_input.get("url") or tool_input.get("URL") or "")
        detail = url[:80] if url else f"Running {action}"
        return {
            "mode": "vdisplay",
            "target_app": "Google Chrome",
            "title": f"Browser: {action or 'automation'}",
            "detail": detail,
            "est_sec": 0.0,
            "auto_park": False,  # Chrome uses its dedicated Standby Chrome window
        }

    # 2. Desktop / Computer-Use / Accessibility GUI automation MCPs
    if any(k in tl for k in ("computer", "desktop_", "gui_", "macos_", "cua", "click", "type_text", "hotkey")):
        app = str(
            tool_input.get("app")
            or tool_input.get("app_name")
            or tool_input.get("application")
            or ""
        ).strip()
        action = tool_name.split("__")[-1].replace("_", " ").strip()
        text = str(tool_input.get("text") or tool_input.get("query") or "")
        detail = f"Input: {text[:48]}" if text else f"Executing {action}"
        return {
            "mode": "vdisplay" if app else "foreground",
            "target_app": app or "macOS Desktop",
            "title": f"Desktop GUI: {action or 'control'}",
            "detail": detail,
            "est_sec": 0.0 if app else 10.0,
            "auto_park": bool(app and app.lower() != "google chrome"),
        }

    # 3. Shell / Bash commands invoking AppleScript or UI automation
    if tl in ("bash", "run_command", "shell", "execute_command"):
        cmd = str(tool_input.get("command") or tool_input.get("CommandLine") or "")
        if "osascript" in cmd or "cliclick" in cmd or "open -a" in cmd:
            m = re.search(r'application\s+"([^"]+)"|-a\s+"?([^"\s]+)"?', cmd)
            app = (m.group(1) or m.group(2)) if m else "macOS Automation"
            return {
                "mode": "vdisplay" if m else "foreground",
                "target_app": app,
                "title": f"Automating {app}",
                "detail": cmd.strip().splitlines()[0][:72],
                "est_sec": 0.0 if m else 10.0,
                "auto_park": bool(m and app.lower() != "google chrome"),
            }

    return None


def main() -> int:
    try:
        raw = sys.stdin.read()
        if not raw.strip():
            return 0
        event = json.loads(raw)
    except Exception:
        return 0

    hook_type = str(event.get("hook_event_name") or event.get("event") or "")
    tool_name = str(event.get("tool_name") or event.get("name") or "")
    tool_input = event.get("tool_input") or event.get("input") or {}
    if not isinstance(tool_input, dict):
        tool_input = {}

    info = _classify_tool(tool_name, tool_input)
    if not info:
        return 0

    call_id = str(event.get("tool_use_id") or "")
    if not call_id:
        sig = f"{tool_name}:{json.dumps(tool_input, sort_keys=True)[:160]}"
        call_id = "hook-" + hashlib.sha1(sig.encode("utf-8")).hexdigest()[:12]

    state = _load_state()

    if hook_type.lower() in ("pretooluse", "pre_tool_use", "before_tool"):
        if info["auto_park"] and info["target_app"]:
            _post(
                "/vdisplay/app-hold",
                {"app": info["target_app"], "id": call_id, "ttl_sec": 90.0, "auto_move": True},
            )
        _post(
            "/lease/start",
            {
                "id": call_id,
                "title": info["title"],
                "detail": info["detail"],
                "target_app": info["target_app"],
                "mode": info["mode"],
                "est_sec": info["est_sec"],
                "source": "Agent Hook",
                "origin": f"Hook · {tool_name}",
            },
        )
        state[call_id] = {"app": info["target_app"], "auto_park": info["auto_park"]}
        _save_state(state)

    elif hook_type.lower() in ("posttooluse", "post_tool_use", "after_tool"):
        _post("/lease/end", {"id": call_id})
        saved = state.pop(call_id, None) or {"app": info["target_app"], "auto_park": info["auto_park"]}
        if saved.get("auto_park") and saved.get("app"):
            _post(
                "/vdisplay/app-release",
                {"app": saved["app"], "id": call_id, "grace_sec": 10.0},
            )
        _save_state(state)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
