#!/bin/bash
# Run Claude Code on the free LLM pool (local FreeLLMAPI router on 127.0.0.1).
#
#   start-free-claude.sh [REPO_DIR] [--model ID] [--via-measure] [-p "task" [claude args...]]
#
# - REPO_DIR defaults to <free-pipeline>/sandbox. Main service repos listed in
#   config/blocked-repos.txt are refused.
# - Starts the router if it is down.
# - The claude process gets a clean environment: only PATH/HOME/TERM/LANG, the router URL,
#   the router's local bearer key and the model names. No production keys, no ~/.config/keys.
# - It runs with an isolated HOME per repo (~/.local/share/free-llm/homes/<repo>), so the main sessions'
#   ~/.claude CLAUDE.md, rules, hooks and MCP servers are not loaded; session/CLAUDE.md is.
# - It runs under macOS sandbox-exec (session/sandbox.sb.in): no reads of the real home except the
#   repo, fake HOME, claude install and shared Python env; outbound network only to the router port.
# - No permission prompts: claude runs with --permission-mode bypassPermissions, but only after
#   session/sandbox-gate.sh (inside the sandbox) proves the sandbox holds; otherwise it exits 70.
#   settings.json deny rules still apply.
# - Tools default to Read,Edit,Write,Bash,Glob,Grep (FLH_TOOLS overrides) to keep prompts small.
# - --model ID pins one router model (default "auto" = walk the fallback chain).
# - --via-measure sends traffic through harness/measure_proxy on :3002 (must be running).
# - A QA broker outside the sandbox lets the session check its pages in a fresh offline headless
#   Chrome (session/qa-browser.py -> REPO/.qa/; harness/qa_broker.py). It stops when the session exits.
# - Without -p it opens an interactive session; with -p it runs headless.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
DATA_DIR="$HOME/.local/share/free-llm"
FAKE_HOME=""                         # set per repo below: isolated HOME, one per repo
RO_DIR="$DATA_DIR/ro"                # gate + watcher, read-only inside the sandbox
OUTBOX="$ROOT/mailbox/to-control-room.md"

repo=""; model="auto"; port="${FLH_PORT:-3001}"; rest=()
tools="${FLH_TOOLS:-Read,Edit,Write,Bash,Glob,Grep}"   # lean tool set; FLH_TOOLS=default for all
while [ $# -gt 0 ]; do
  case "$1" in
    --model) model="$2"; shift 2 ;;
    --via-measure) port=3002; shift ;;
    -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
    -p|--print) rest=("$@"); break ;;
    *) if [ -z "$repo" ]; then repo="$1"; shift; else rest=("$@"); break; fi ;;
  esac
done
repo="${repo:-$ROOT/sandbox}"
[ -d "$repo" ] || { echo "no such directory: $repo" >&2; exit 2; }
repo="$(cd "$repo" && pwd -P)"

# Refuse main service repos (and anything inside them).
while IFS= read -r line; do
  line="${line%%#*}"; line="$(echo "$line" | xargs)"; [ -n "$line" ] || continue
  blocked="${line/#\~/$HOME}"
  [ -d "$blocked" ] && blocked="$(cd "$blocked" && pwd -P)"
  case "$repo/" in "$blocked"/*)
    echo "refused: $repo is a main service repo ($line in config/blocked-repos.txt)" >&2; exit 3 ;;
  esac
done < "$ROOT/config/blocked-repos.txt"

# one HOME per repo, so concurrent sessions cannot touch each other's config, state or tools
FAKE_HOME="$DATA_DIR/homes/$(basename "$repo")"
CC_CONFIG="$FAKE_HOME/.claude"
"$ROOT/bin/router.sh" start >/dev/null
token="$(cd "$ROOT" && .venv/bin/python -c 'from harness.router_api import unified_key; print(unified_key())')"

mkdir -p "$CC_CONFIG" "$(dirname "$OUTBOX")"
sed "s|__HOME__|$HOME|g" "$ROOT/session/CLAUDE.md" > "$CC_CONFIG/CLAUDE.md"   # __HOME__ -> real home (read-only tools path)
(cd "$ROOT" && .venv/bin/python -m harness.sandbox settings) > "$CC_CONFIG/settings.json"   # absolute-path denies
profile="$DATA_DIR/session-$(basename "$repo")-$$.sb"   # per launch: concurrent sessions never share one
(cd "$ROOT" && .venv/bin/python -m harness.sandbox render "$repo" "$port" "$FAKE_HOME") > "$profile"
touch "$OUTBOX"
mkdir -p "$FAKE_HOME/tmp"
# what the launcher runs or the session trusts lives in RO_DIR, which the sandbox cannot write;
# refreshed from the harness repo on every launch
mkdir -p "$RO_DIR"
install -m 0444 "$ROOT/session/sandbox-gate.sh" "$RO_DIR/sandbox-gate.sh"
install -m 0444 "$ROOT/session/wait-mail.py" "$RO_DIR/wait-mail.py"
install -m 0444 "$ROOT/session/mail-hook.py" "$RO_DIR/mail-hook.py"
install -m 0444 "$ROOT/session/qa-browser.py" "$RO_DIR/qa-browser.py"
(cd "$ROOT" && .venv/bin/python -c 'import sys; from pathlib import Path; from harness.relay import ensure_mailbox; ensure_mailbox(Path(sys.argv[1]))' "$repo")
[ -f "$FAKE_HOME/.gitconfig" ] || printf '[user]\n\tname = free-claude\n\temail = free-claude@localhost\n[init]\n\tdefaultBranch = main\n' > "$FAKE_HOME/.gitconfig"

# QA browser broker (outside the sandbox): serves REPO/.qa/requests with a fresh, offline headless
# Chrome. One broker per repo; it exits once every session pid listed for the repo is gone. exec below
# keeps this shell's pid ($$) for the whole session, so $$ is the session pid.
qa_name="$(basename "$repo")"
qa_pids="$DATA_DIR/qa-broker-$qa_name.pids"; qa_pid="$DATA_DIR/qa-broker-$qa_name.pid"
echo $$ >> "$qa_pids"
if ! { [ -f "$qa_pid" ] && kill -0 "$(cat "$qa_pid")" 2>/dev/null; }; then
  echo $$ > "$qa_pids"
  # all fds detached, so a caller reading this script's stdout/stderr never waits on the broker
  (cd "$ROOT" && exec nohup .venv/bin/python -m harness.qa_broker serve "$repo" --watch-pid $$) </dev/null >/dev/null 2>&1 &
  echo $! > "$qa_pid"
fi

cd "$repo"
exec /usr/bin/sandbox-exec -f "$profile" env -i \
  DEVELOPER_DIR=/Library/Developer/CommandLineTools HOME="$FAKE_HOME" TMPDIR="$FAKE_HOME/tmp" CLAUDE_CODE_TMPDIR="$FAKE_HOME/tmp" USER="${USER:-}" TERM="${TERM:-xterm-256color}" LANG="${LANG:-en_US.UTF-8}" \
  PATH="$DATA_DIR/py/bin:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  CLAUDE_CONFIG_DIR="$CC_CONFIG" FLH_REPO="$repo" \
  ANTHROPIC_BASE_URL="http://127.0.0.1:$port" \
  ANTHROPIC_AUTH_TOKEN="$token" \
  ANTHROPIC_MODEL="$model" \
  ANTHROPIC_DEFAULT_OPUS_MODEL="$model" \
  ANTHROPIC_DEFAULT_SONNET_MODEL="$model" \
  ANTHROPIC_DEFAULT_HAIKU_MODEL="$model" \
  CLAUDE_CODE_SUBAGENT_MODEL="$model" \
  CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
  DISABLE_TELEMETRY=1 DISABLE_ERROR_REPORTING=1 DISABLE_AUTOUPDATER=1 \
  CLAUDE_CODE_AUTO_MODE_SERVER=0 \
  FLH_OUTBOX="$OUTBOX" \
  /bin/sh "$RO_DIR/sandbox-gate.sh" "$HOME" \
  "${FLH_CLAUDE_BIN:-$HOME/.local/bin/claude}" --permission-mode bypassPermissions --tools "$tools" ${rest[@]+"${rest[@]}"}
