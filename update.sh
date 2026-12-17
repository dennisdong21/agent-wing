#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="${AGENT_WING_APP_OUT:-/Applications/Agent Wing.app}"
PORT="${AGENT_WING_PORT:-18765}"
STATUS_DIR="$HOME/Library/Application Support/AgentWing"
STATUS_FILE="$STATUS_DIR/update_status.json"
mkdir -p "$STATUS_DIR"

MODE="update"
FORCE=0
for arg in "$@"; do
  case "$arg" in
    --check) MODE="check" ;;
    --force) FORCE=1 ;;
  esac
done

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

write_status() {
  local state="$1"
  local msg="$2"
  local sha="${3:-}"
  /usr/bin/python3 - "$STATUS_FILE" "$state" "$msg" "$sha" <<'PY' 2>/dev/null || true
import json, sys, time
path, state, msg, sha = sys.argv[1:5]
with open(path, "w", encoding="utf-8") as f:
    json.dump({"state": state, "message": msg, "sha": sha, "ts": int(time.time())}, f, ensure_ascii=False)
PY
}

notify_user() {
  local title="$1"
  local body="$2"
  /usr/bin/osascript -e "display notification \"${body//\"/\'}\" with title \"${title//\"/\'}\"" >/dev/null 2>&1 || true
}

if [[ ! -d "$ROOT/.git" ]]; then
  if [[ "$MODE" == "check" ]]; then
    printf '{"ok":false,"error":"Not a git repository: %s"}\n' "$ROOT"
  else
    write_status "error" "Not a git repository: $ROOT" ""
    notify_user "Agent Wing 更新失败" "未找到源码 Git 仓库：$ROOT"
  fi
  exit 1
fi

BRANCH="$(git -C "$ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"
[[ "$BRANCH" == "HEAD" ]] && BRANCH="main"

FETCH_OK=1
if ! git -C "$ROOT" fetch --quiet origin "$BRANCH" 2>/dev/null; then
  FETCH_OK=0
fi

LOCAL_SHA="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
REMOTE_SHA="$(git -C "$ROOT" rev-parse --short "origin/$BRANCH" 2>/dev/null || echo "$LOCAL_SHA")"
REMOTE_SUBJECT="$(git -C "$ROOT" log -1 --pretty=%s "origin/$BRANCH" 2>/dev/null || echo "")"
BUILD_SHA="$(/usr/libexec/PlistBuddy -c 'Print :AgentWingBuildCommit' "$APP/Contents/Info.plist" 2>/dev/null || echo "")"

BEHIND=0
AHEAD=0
if [[ "$FETCH_OK" -eq 1 ]] && git -C "$ROOT" rev-parse --verify "origin/$BRANCH" >/dev/null 2>&1; then
  read -r AHEAD BEHIND <<< "$(git -C "$ROOT" rev-list --left-right --count "HEAD...origin/$BRANCH" 2>/dev/null || echo "0 0")"
fi

DIRTY=0
if [[ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null || true)" ]]; then
  DIRTY=1
fi

if [[ "$MODE" == "check" ]]; then
  /usr/bin/python3 - "$FETCH_OK" "$LOCAL_SHA" "$REMOTE_SHA" "$BUILD_SHA" "$BEHIND" "$AHEAD" "$DIRTY" "$REMOTE_SUBJECT" "$BRANCH" <<'PY'
import json, sys
fetch_ok, local_sha, remote_sha, build_sha, behind, ahead, dirty, subj, branch = sys.argv[1:10]
behind_i, ahead_i, dirty_b = int(behind), int(ahead), (dirty == "1")
build_stale = bool(build_sha and build_sha != local_sha) or dirty_b
print(json.dumps({
    "ok": True,
    "fetch_ok": fetch_ok == "1",
    "branch": branch,
    "local_sha": local_sha,
    "remote_sha": remote_sha,
    "build_sha": build_sha or local_sha,
    "behind": behind_i,
    "ahead": ahead_i,
    "dirty": dirty_b,
    "needs_update": (behind_i > 0) or build_stale,
    "remote_subject": subj[:120],
}, ensure_ascii=False))
PY
  exit 0
fi

echo "[Agent Wing Updater] Starting update in $ROOT (branch=$BRANCH, local=$LOCAL_SHA, remote=$REMOTE_SHA, behind=$BEHIND, dirty=$DIRTY, force=$FORCE)"
write_status "fetching" "Checking remote repository..." "$LOCAL_SHA"

STASHED=0
if [[ "$BEHIND" -gt 0 ]]; then
  write_status "pulling" "Pulling latest commits from origin/$BRANCH..." "$REMOTE_SHA"
  if [[ "$DIRTY" -eq 1 ]]; then
    git -C "$ROOT" stash push -u -m "agent-wing-auto-update-$(date +%s)"
    STASHED=1
  fi
  if ! git -C "$ROOT" pull --ff-only origin "$BRANCH"; then
    if ! git -C "$ROOT" pull --rebase origin "$BRANCH"; then
      git -C "$ROOT" rebase --abort >/dev/null 2>&1 || true
      if [[ "$STASHED" -eq 1 ]]; then
        git -C "$ROOT" stash pop >/dev/null 2>&1 || true
      fi
      write_status "error" "Git pull failed; please resolve local branch changes manually." "$LOCAL_SHA"
      notify_user "Agent Wing 更新失败" "Git 拉取冲突，请查看 /tmp/agent-wing-update.log"
      exit 1
    fi
  fi
  if [[ "$STASHED" -eq 1 ]]; then
    if ! git -C "$ROOT" stash pop; then
      write_status "error" "Updated code but local stash pop conflicted; your edits are preserved in git stash." "$REMOTE_SHA"
      notify_user "Agent Wing 更新提示" "已拉取新版，但本地修改合并有冲突（已保存在 git stash）"
      exit 1
    fi
  fi
elif [[ "$FORCE" -eq 0 ]] && [[ "$DIRTY" -eq 0 ]] && [[ -n "$BUILD_SHA" ]] && [[ "$BUILD_SHA" == "$LOCAL_SHA" ]]; then
  write_status "done" "Already up to date ($LOCAL_SHA)" "$LOCAL_SHA"
  notify_user "Agent Wing 已是最新" "当前版本已为最新提交（$LOCAL_SHA）"
  exit 0
fi

NEW_SHA="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo "$LOCAL_SHA")"
write_status "building" "Compiling and signing Agent Wing ($NEW_SHA)..." "$NEW_SHA"

if ! bash "$ROOT/install.sh"; then
  write_status "error" "Build or install failed; see /tmp/agent-wing-update.log" "$NEW_SHA"
  notify_user "Agent Wing 更新失败" "编译或安装失败，请查看 /tmp/agent-wing-update.log"
  exit 1
fi

sleep 1.2
if curl -fsS "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
  write_status "done" "Updated to $NEW_SHA and restarted cleanly." "$NEW_SHA"
  notify_user "Agent Wing 更新完成" "已更新至最新版本（$NEW_SHA）并完成重启。"
  echo "[Agent Wing Updater] Done: running $NEW_SHA on port $PORT"
else
  write_status "error" "Installed $NEW_SHA, but health check did not respond." "$NEW_SHA"
  notify_user "Agent Wing 更新完成（请手动打开）" "已安装新版 $NEW_SHA，若未自启请手动打开 Agent Wing。"
fi
