#!/bin/bash
# One-time setup: pinned FreeLLMAPI build, harness venv, shared Python env for the free session.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
commit=$(grep '^commit=' "$ROOT/config/vendor.lock" | cut -d= -f2)
repo=$(grep '^repo=' "$ROOT/config/vendor.lock" | cut -d= -f2)
mkdir -p "$ROOT/vendor"
[ -d "$ROOT/vendor/freellmapi/.git" ] || git clone -q "$repo" "$ROOT/vendor/freellmapi"
git -C "$ROOT/vendor/freellmapi" fetch -q origin "$commit" || true
git -C "$ROOT/vendor/freellmapi" checkout -q "$commit"
# no install scripts except the one native module we need
(cd "$ROOT/vendor/freellmapi" && npm ci --ignore-scripts --no-audit --no-fund && npm rebuild better-sqlite3 && npm run build -w server)
[ -x "$ROOT/.venv/bin/python" ] || python3.12 -m venv "$ROOT/.venv"
"$ROOT/.venv/bin/pip" install -q pytest pyyaml httpx
PY="$HOME/.local/share/free-llm/py"
[ -x "$PY/bin/python" ] || python3.12 -m venv "$PY"
"$PY/bin/pip" install -q pytest pyproj
mkdir -p "$HOME/.config/free-llm" && chmod 700 "$HOME/.config/free-llm"
echo "setup done. Keys go in ~/.config/free-llm/keys.env (mode 600); router secrets in freellmapi.env."
