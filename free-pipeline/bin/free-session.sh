#!/bin/bash
# Keep a free-model Claude Code session in a detached GNU screen (/usr/bin/screen), so the
# controller can restart it and type into it without the user.
#
#   free-session.sh start   <repo>          start screen "free-<repo-id>" unless it exists
#   free-session.sh restart <repo>          quit that one screen session, then start
#   free-session.sh send    <repo> "<text>" type one line (no newlines, <=500 chars) + Enter
#   free-session.sh status  <repo>          running or not + last 15 lines of the screen (redacted;
#                                           screen 4.0 hardcopy mangles non-ASCII, shown as ?)
#   free-session.sh attach  <repo>          attach (shared, -x) from your Floaterm pane
#   free-session.sh stop    <repo>          quit that one screen session
#
# The session runs <free-pipeline>/start-free-claude.sh <repo> (router + qa broker + sandbox).
# Only the screen session with the exact name free-<repo-id> is touched; it is addressed by
# its "pid.name" id, never by prefix. No pkill/killall.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCREEN=/usr/bin/screen
REDACT="${FLH_REDACT:-$ROOT/bin/redact.sh}"
MAX_TEXT=500
STATUS_LINES=15

die() { echo "free-session: $*" >&2; exit 2; }

resolve_repo() {
  [ -n "${1:-}" ] || die "repo missing"
  [ -d "$1" ] || die "no such directory: $1"
  (cd "$1" && pwd -P)
}

# prints "pid.name" of the session whose name is exactly $1, or nothing
session_id() {
  { "$SCREEN" -ls 2>/dev/null || true; } | awk -v n="$1" '{ d = index($1, "."); if (d > 1 && substr($1, 1, d - 1) ~ /^[0-9]+$/ && substr($1, d + 1) == n) print $1 }' | head -1
}

start() {
  local repo="$1" name="$2"
  if [ -n "$(session_id "$name")" ]; then echo "already running: $name"; return 0; fi
  # -U: UTF-8 (Korean text), TERM for the claude TUI; screen sets its own TERM inside
  (cd "$repo" && TERM=xterm-256color "$SCREEN" -U -dmS "$name" -h 2000 \
      env TERM=screen-256color LANG="${LANG:-en_US.UTF-8}" "$ROOT/start-free-claude.sh" "$repo")
  local i; for i in 1 2 3 4 5 6 7 8 9 10; do
    [ -n "$(session_id "$name")" ] && { echo "started: $name"; return 0; }
    sleep 0.5
  done
  die "screen session did not come up: $name"
}

stop() {
  local id; id="$(session_id "$1")"
  [ -n "$id" ] || { echo "not running: $1"; return 0; }
  "$SCREEN" -S "$id" -X quit
  local i; for i in 1 2 3 4 5 6 7 8 9 10; do
    [ -z "$(session_id "$1")" ] && { echo "stopped: $1"; return 0; }
    sleep 0.5
  done
  die "screen session still there: $1"
}

send() {
  local name="$1" text="$2" id
  [ -n "$text" ] || die "empty text refused"
  case "$text" in *$'\n'*|*$'\r'*) die "text with newlines refused" ;; esac
  [ "${#text}" -le "$MAX_TEXT" ] || die "text longer than $MAX_TEXT chars refused"
  id="$(session_id "$name")"; [ -n "$id" ] || die "not running: $name"
  "$SCREEN" -S "$id" -p 0 -X stuff "$text"
  sleep 0.3
  "$SCREEN" -S "$id" -p 0 -X stuff $'\r'
  echo "sent to $name"
}

status() {
  local name="$1" id tmp
  id="$(session_id "$name")"
  if [ -z "$id" ]; then echo "not running: $name"; return 1; fi
  echo "running: $id"
  tmp="$(mktemp "${TMPDIR:-/tmp}/free-session.XXXXXX")"
  "$SCREEN" -S "$id" -p 0 -X hardcopy "$tmp"
  sleep 0.3
  LC_ALL=C sed -e 's/[[:space:]]*$//' "$tmp" | LC_ALL=C awk 'NF { last = NR } { l[NR] = $0 } END { for (i = 1; i <= last; i++) print l[i] }' \
    | tail -n "$STATUS_LINES" | LC_ALL=C tr -c '\11\12\40-\176' '?' | "$REDACT"
  rm -f "$tmp"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  -h|--help|"") sed -n '2,15p' "$0"; exit 0 ;;
esac
repo="$(resolve_repo "${1:-}")"; shift
repo_id="$(cd "$ROOT" && .venv/bin/python -m harness.repo_id "$repo")"
name="free-$repo_id"
case "$cmd" in
  start)   start "$repo" "$name" ;;
  restart) stop "$name"; start "$repo" "$name" ;;
  stop)    stop "$name" ;;
  send)    [ $# -eq 1 ] || die "usage: send <repo> \"<text>\""; send "$name" "$1" ;;
  status)  status "$name" ;;
  attach)  id="$(session_id "$name")"; [ -n "$id" ] || die "not running: $name"; exec "$SCREEN" -x "$id" ;;
  *) die "unknown command: $cmd" ;;
esac
