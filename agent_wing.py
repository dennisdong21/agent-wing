#!/usr/bin/env python3
"""Agent Wing CLI & Python SDK (zero third-party dependencies).

Controls the local Agent Wing macOS menu bar app over loopback HTTP
(default: http://127.0.0.1:18765, override via AGENT_WING_PORT).

Philosophy: Let AI Agents fly freely, while you comfortably use your Mac.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request
import uuid
from typing import Any, Optional

DEFAULT_PORT = int(os.environ.get("AGENT_WING_PORT", "18765"))
BASE_URL = f"http://127.0.0.1:{DEFAULT_PORT}"


def _req(
    method: str,
    path: str,
    payload: Optional[dict[str, Any]] = None,
    timeout: float = 4.0,
) -> tuple[bool, dict[str, Any]]:
    url = f"{BASE_URL}{path}"
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json"} if data is not None else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return True, json.loads(raw) if raw else {"ok": True}
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        try:
            return False, json.loads(raw)
        except Exception:
            return False, {"ok": False, "error": f"HTTP {e.code}: {raw}"}
    except Exception as e:
        return False, {"ok": False, "error": str(e)}


def health() -> dict[str, Any]:
    ok, data = _req("GET", "/health", timeout=1.5)
    return data if ok else {"ok": False, "error": data.get("error", "unreachable")}


def start_lease(
    title: str,
    detail: str = "",
    target_app: str = "",
    mode: str = "vdisplay",
    est_sec: float = 15.0,
    ttl_sec: Optional[float] = None,
    source: str = "Agent",
    origin: str = "",
    step: Optional[int] = None,
    total_steps: Optional[int] = None,
    lease_id: Optional[str] = None,
) -> Optional[str]:
    lid = lease_id or f"wing-{uuid.uuid4().hex[:10]}"
    payload: dict[str, Any] = {
        "id": lid,
        "title": title,
        "detail": detail,
        "target_app": target_app,
        "mode": mode,
        "est_sec": est_sec,
        "source": source,
        "origin": origin or source,
    }
    if ttl_sec is not None:
        payload["ttl_sec"] = ttl_sec
    if step is not None:
        payload["step"] = step
    if total_steps is not None:
        payload["total_steps"] = total_steps
    ok, _ = _req("POST", "/lease/start", payload, timeout=1.5)
    return lid if ok else None


def update_lease(lease_id: str, **kwargs: Any) -> bool:
    payload = {"id": lease_id, **{k: v for k, v in kwargs.items() if v is not None}}
    ok, _ = _req("POST", "/lease/update", payload, timeout=1.5)
    return ok


def end_lease(lease_id: str) -> bool:
    ok, _ = _req("POST", "/lease/end", {"id": lease_id}, timeout=1.5)
    return ok


def app_hold(app: str, hold_id: Optional[str] = None, ttl_sec: float = 60.0, auto_move: bool = True) -> dict[str, Any]:
    hid = hold_id or f"hold-{uuid.uuid4().hex[:10]}"
    _, data = _req(
        "POST",
        "/vdisplay/app-hold",
        {"app": app, "id": hid, "ttl_sec": ttl_sec, "auto_move": auto_move},
        timeout=6.0,
    )
    data.setdefault("id", hid)
    return data


def app_release(app: str, hold_id: str = "", grace_sec: float = 10.0, clear_all: bool = False) -> dict[str, Any]:
    _, data = _req(
        "POST",
        "/vdisplay/app-release",
        {"app": app, "id": hold_id, "grace_sec": grace_sec, "clear_all": clear_all},
        timeout=3.0,
    )
    return data


def open_url_on_vdisplay(url: str) -> dict[str, Any]:
    """Open a URL in a new background tab inside the virtual display's Standby Chrome window."""
    _, data = _req("POST", "/vdisplay/open-url", {"url": url}, timeout=8.0)
    return data


def close_vdisplay_tab(tab_id: int) -> dict[str, Any]:
    """Close a specific tab inside the virtual display's Standby Chrome window."""
    _, data = _req("POST", "/vdisplay/close-tab", {"tab_id": int(tab_id)}, timeout=4.0)
    return data


class WingLease:
    """Context manager combining HUD task visibility and automatic app parking.

    Example:
        with WingLease("Analyzing spreadsheet", target_app="Numbers", auto_park=True) as lease:
            lease.update(step=1, total_steps=2, detail="Reading summary sheet")
            ...
    """

    def __init__(
        self,
        title: str,
        *,
        detail: str = "",
        target_app: str = "",
        mode: str = "vdisplay",
        est_sec: float = 15.0,
        ttl_sec: Optional[float] = None,
        source: str = "Python SDK",
        origin: str = "",
        auto_park: bool = False,
        grace_sec: float = 10.0,
    ) -> None:
        self.title = title
        self.detail = detail
        self.target_app = target_app
        self.mode = mode
        self.est_sec = est_sec
        self.ttl_sec = ttl_sec
        self.source = source
        self.origin = origin or source
        self.auto_park = auto_park
        self.grace_sec = grace_sec
        self.lease_id: Optional[str] = None
        self.hold_id: Optional[str] = None

    def __enter__(self) -> "WingLease":
        if self.auto_park and self.target_app:
            res = app_hold(self.target_app, ttl_sec=max(60.0, self.est_sec + 30.0))
            self.hold_id = res.get("id")
        self.lease_id = start_lease(
            title=self.title,
            detail=self.detail,
            target_app=self.target_app,
            mode=self.mode,
            est_sec=self.est_sec,
            ttl_sec=self.ttl_sec,
            source=self.source,
            origin=self.origin,
        )
        return self

    def update(self, **kwargs: Any) -> None:
        if self.lease_id:
            update_lease(self.lease_id, **kwargs)

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if self.lease_id:
            end_lease(self.lease_id)
        if self.auto_park and self.target_app and self.hold_id:
            app_release(self.target_app, hold_id=self.hold_id, grace_sec=self.grace_sec)


def _print_json(data: Any) -> None:
    print(json.dumps(data, ensure_ascii=False, indent=2))


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        prog="agent-wing",
        description="Agent Wing CLI — Give your AI Agents wings without stealing your Mac screen.",
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("health", help="Check Agent Wing app health")
    sub.add_parser("status", help="Show active HUD leases and state")
    sub.add_parser("clear", help="Clear all active HUD cards")
    sub.add_parser("settings", help="Open native Settings window")

    p_lang = sub.add_parser("lang", help="Switch UI language live (auto / en / zh)")
    p_lang.add_argument("language", choices=["auto", "en", "zh"])

    p_hist = sub.add_parser("history", help="Show recent agent activity history")
    p_hist.add_argument("--clear", action="store_true", help="Clear history")
    p_hist.add_argument("--open", action="store_true", help="Open native History window")

    p_mute = sub.add_parser("mute", help="Mute or unmute floating HUD")
    p_mute.add_argument("state", choices=["on", "off"])

    p_op = sub.add_parser("opacity", help="Set frosted glass opacity (15-100)")
    p_op.add_argument("value", type=float)
    p_op.add_argument("--preview", action="store_true")

    p_hide = sub.add_parser("hide-for-capture", help="Temporarily hide HUD before taking a screenshot")
    p_hide.add_argument("--ms", type=int, default=800)

    p_start = sub.add_parser("start", help="Start a HUD task lease")
    p_start.add_argument("--id", dest="lease_id", default=None)
    p_start.add_argument("--title", required=True)
    p_start.add_argument("--detail", default="")
    p_start.add_argument("--app", dest="target_app", default="")
    p_start.add_argument("--mode", choices=["foreground", "vdisplay", "background"], default="vdisplay")
    p_start.add_argument("--est", type=float, default=15.0)
    p_start.add_argument("--ttl", type=float, default=None)
    p_start.add_argument("--source", default="CLI")
    p_start.add_argument("--origin", default="")
    p_start.add_argument("--step", type=int, default=None)
    p_start.add_argument("--total-steps", type=int, default=None)

    p_upd = sub.add_parser("update", help="Update an active HUD task lease")
    p_upd.add_argument("--id", dest="lease_id", required=True)
    p_upd.add_argument("--title", default=None)
    p_upd.add_argument("--detail", default=None)
    p_upd.add_argument("--app", dest="target_app", default=None)
    p_upd.add_argument("--mode", choices=["foreground", "vdisplay", "background"], default=None)
    p_upd.add_argument("--est", type=float, default=None)
    p_upd.add_argument("--step", type=int, default=None)
    p_upd.add_argument("--total-steps", type=int, default=None)

    p_end = sub.add_parser("end", help="Finish a HUD task lease and archive to history")
    p_end.add_argument("--id", dest="lease_id", required=True)

    p_demo = sub.add_parser("demo", help="Run an 8-second live HUD showcase")
    p_demo.add_argument("--mode", choices=["vdisplay", "foreground", "background"], default="vdisplay")

    p_su = sub.add_parser("self-update", help="Check for updates or run one-click Git pull + rebuild + restart")
    p_su.add_argument("--check", action="store_true", help="Only check remote status without rebuilding")
    p_su.add_argument("--no-force", action="store_true", help="Skip rebuild if already up to date")

    p_vd = sub.add_parser("stage", help="Control the 2x HiDPI Virtual Wing stage")
    vd_sub = p_vd.add_subparsers(dest="stage_cmd", required=True)
    vd_sub.add_parser("on", help="Create 2x HiDPI virtual display + Standby Chrome window")
    vd_sub.add_parser("off", help="Return all windows to main screen and remove virtual display")
    vd_sub.add_parser("info", help="Show virtual display status and resolution")
    vd_sub.add_parser("windows", help="List windows currently on the virtual display")
    vd_sub.add_parser("ensure-chrome", help="Ensure Standby Chrome window is ready on virtual display")

    p_open = vd_sub.add_parser("open-url", help="Open a URL in a new background tab inside Standby Chrome on virtual display")
    p_open.add_argument("--url", required=True)

    p_ctab = vd_sub.add_parser("close-tab", help="Close a specific tab inside Standby Chrome on virtual display")
    p_ctab.add_argument("--tab-id", type=int, required=True)

    p_prev = vd_sub.add_parser("preview", help="Open, close, or toggle 2x Retina live preview window")
    p_prev.add_argument("action", choices=["open", "close", "toggle"], nargs="?", default="toggle")

    p_mv = vd_sub.add_parser("move-app", help="Move an app's windows onto the virtual display")
    p_mv.add_argument("--app", required=True)
    p_mv.add_argument("--no-pin", action="store_true", help="Do not manually pin the app")

    p_rs = vd_sub.add_parser("restore-app", help="Return an app's windows to the main display")
    p_rs.add_argument("--app", required=True)

    p_hold = vd_sub.add_parser("hold", help="Acquire an auto-park refcounted hold for an app")
    p_hold.add_argument("--app", required=True)
    p_hold.add_argument("--id", dest="hold_id", default=None)
    p_hold.add_argument("--ttl", type=float, default=60.0)

    p_rel = vd_sub.add_parser("release", help="Release an auto-park hold (returns app after grace period)")
    p_rel.add_argument("--app", required=True)
    p_rel.add_argument("--id", dest="hold_id", default="")
    p_rel.add_argument("--grace", type=float, default=10.0)

    p_auto = vd_sub.add_parser("auto-park", help="Get or toggle auto-moving apps to virtual display")
    p_auto.add_argument("state", choices=["status", "on", "off"], nargs="?", default="status")

    p_autoret = vd_sub.add_parser("auto-return", help="Get or toggle auto-returning apps after finish (off by default)")
    p_autoret.add_argument("state", choices=["status", "on", "off"], nargs="?", default="status")

    args = parser.parse_args(argv)

    if args.cmd == "health":
        _print_json(health())
        return 0
    if args.cmd == "status":
        _, data = _req("GET", "/status")
        _print_json(data)
        return 0
    if args.cmd == "clear":
        _, data = _req("POST", "/clear", {})
        _print_json(data)
        return 0
    if args.cmd == "settings":
        _, data = _req("POST", "/settings/open", {})
        _print_json(data)
        return 0
    if args.cmd == "self-update":
        if args.check:
            _, data = _req("POST", "/update/check", {}, timeout=20.0)
        else:
            _, data = _req("POST", "/update/run", {"force": not args.no_force}, timeout=10.0)
        _print_json(data)
        return 0
    if args.cmd == "lang":
        _, data = _req("POST", "/language", {"language": args.language})
        _print_json(data)
        return 0
    if args.cmd == "history":
        if args.clear:
            _, data = _req("POST", "/history/clear", {})
        elif args.open:
            _, data = _req("POST", "/history/open", {})
        else:
            _, data = _req("GET", "/history")
        _print_json(data)
        return 0
    if args.cmd == "mute":
        _, data = _req("POST", "/mute", {"muted": args.state == "on"})
        _print_json(data)
        return 0
    if args.cmd == "opacity":
        _, data = _req("POST", "/opacity", {"opacity": args.value, "preview": args.preview})
        _print_json(data)
        return 0
    if args.cmd == "hide-for-capture":
        _, data = _req("POST", "/hide-for-capture", {"duration_ms": args.ms})
        _print_json(data)
        return 0
    if args.cmd == "start":
        lid = start_lease(
            title=args.title,
            detail=args.detail,
            target_app=args.target_app,
            mode=args.mode,
            est_sec=args.est,
            ttl_sec=args.ttl,
            source=args.source,
            origin=args.origin,
            step=args.step,
            total_steps=args.total_steps,
            lease_id=args.lease_id,
        )
        _print_json({"ok": lid is not None, "id": lid})
        return 0 if lid else 1
    if args.cmd == "update":
        ok = update_lease(
            args.lease_id,
            title=args.title,
            detail=args.detail,
            target_app=args.target_app,
            mode=args.mode,
            est_sec=args.est,
            step=args.step,
            total_steps=args.total_steps,
        )
        _print_json({"ok": ok, "id": args.lease_id})
        return 0 if ok else 1
    if args.cmd == "end":
        ok = end_lease(args.lease_id)
        _print_json({"ok": ok, "id": args.lease_id})
        return 0 if ok else 1
    if args.cmd == "demo":
        lid = start_lease(
            title="Researching benchmarks on Standby Chrome",
            detail="Collecting latency tables across 12 tabs",
            target_app="Google Chrome",
            mode=args.mode,
            est_sec=8.0,
            source="Agent Wing CLI",
            origin="agent-wing demo",
            step=1,
            total_steps=3,
        )
        if not lid:
            print("Agent Wing app is not running on", BASE_URL, file=sys.stderr)
            return 1
        time.sleep(2.7)
        update_lease(lid, step=2, detail="Comparing 12 tabs and drafting Markdown summary")
        time.sleep(2.7)
        update_lease(lid, step=3, detail="Exporting report & releasing virtual wing")
        time.sleep(2.6)
        end_lease(lid)
        _print_json({"ok": True, "demo": "completed"})
        return 0
    if args.cmd == "stage":
        sc = args.stage_cmd
        if sc == "on":
            _, data = _req("POST", "/vdisplay/stage-on", {}, timeout=12.0)
        elif sc == "off":
            _, data = _req("POST", "/vdisplay/stage-off", {}, timeout=12.0)
        elif sc == "info":
            _, data = _req("GET", "/vdisplay/info")
        elif sc == "windows":
            _, data = _req("GET", "/vdisplay/windows")
        elif sc == "ensure-chrome":
            _, data = _req("POST", "/vdisplay/ensure-chrome", {}, timeout=8.0)
        elif sc == "open-url":
            data = open_url_on_vdisplay(args.url)
        elif sc == "close-tab":
            data = close_vdisplay_tab(args.tab_id)
        elif sc == "preview":
            _, data = _req("POST", "/vdisplay/preview", {"action": args.action})
        elif sc == "move-app":
            _, data = _req("POST", "/vdisplay/move-app", {"app": args.app, "pin": not args.no_pin})
        elif sc == "restore-app":
            _, data = _req("POST", "/vdisplay/restore-app", {"app": args.app, "unpin": True})
        elif sc == "hold":
            data = app_hold(args.app, hold_id=args.hold_id, ttl_sec=args.ttl)
        elif sc == "release":
            data = app_release(args.app, hold_id=args.hold_id, grace_sec=args.grace)
        elif sc == "auto-park":
            if args.state == "status":
                _, data = _req("GET", "/vdisplay/auto-config")
            else:
                _, data = _req("POST", "/vdisplay/auto-config", {"enabled": args.state == "on"})
        elif sc == "auto-return":
            if args.state == "status":
                _, data = _req("GET", "/vdisplay/auto-config")
            else:
                _, data = _req("POST", "/vdisplay/auto-config", {"auto_return_enabled": args.state == "on"})
        else:
            data = {"ok": False, "error": "unknown stage command"}
        _print_json(data)
        return 0 if data.get("ok") else 1

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
