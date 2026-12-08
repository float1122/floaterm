#!/bin/sh
# Build FloatTerm.app (Ghostty fork) and sign it with a stable identity so
# macOS privacy grants (Accessibility, Screen Recording, ...) survive rebuilds.
#
# Usage: float/build.sh [--test | --quick] [--install] [--preflight-only]
#   --test            run every GhosttyTests suite (UI tests aside, via float/xctest.sh) before building; fails if one never ran
#   --quick           run only the suites in float/test-quick.txt (a fast check, not the whole suite)
#   --install         copy the signed app to /Applications/FloatTerm.app
#   --preflight-only  run only the disk/memory guard (used by tests)
# Asks before building when the home volume has under 15 GB free or FloatTerm
# reports critical memory pressure. Without a terminal to ask on (e.g. run by an
# agent) it stops instead, so the agent must ask the user and rerun with
# FLOAT_FORCE_BUILD=1.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
ZIG_VERSION=0.16.0
ZIG="${ZIG:-$HOME/.local/zig/zig-aarch64-macos-$ZIG_VERSION/zig}"
DERIVED="$ROOT/macos/build"
APP="$DERIVED/Release/FloatTerm.app"
ENTITLEMENTS="$ROOT/macos/Ghostty.entitlements"
SIGN_IDENTITY="${FLOATTERM_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')}"

run_tests=0
test_scope=all
install=0
preflight_only=0
for arg in "$@"; do
  case "$arg" in
    --test) run_tests=1 ;;
    --quick) run_tests=1; test_scope=quick ;;
    --install) install=1 ;;
    --preflight-only) preflight_only=1 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

# Guard: a build once filled the disk to 100% and the Mac crashed.
MIN_FREE_GB="${FLOAT_MIN_FREE_GB:-15}"
PRESSURE_FILE="${FLOAT_PRESSURE_FILE:-$HOME/Library/Application Support/FloatTerm/pressure}"
# Ask on the terminal; with no terminal, stop and say how to proceed.
confirm_or_stop() {
  echo "⚠️  $1" >&2
  if [ -t 0 ] && [ -t 2 ]; then
    printf '그래도 빌드할까? [y/N] ' >&2
    read -r answer || answer=""
    case "$answer" in y|Y|yes|YES) return 0 ;; esac
    echo "빌드 안 할게." >&2
  else
    echo "빌드 중단: 물어볼 터미널이 없어. 사용자에게 확인받고 FLOAT_FORCE_BUILD=1 로 다시 실행해." >&2
  fi
  exit 1
}
if [ "${FLOAT_FORCE_BUILD:-0}" != 1 ]; then
  free_kb=$(df -Pk "$HOME" | awk 'NR==2 {print $4}')
  free_gb=$((free_kb / 1048576))
  if [ "$free_gb" -lt "$MIN_FREE_GB" ]; then
    confirm_or_stop "디스크 남은 공간이 ${free_gb}GB 뿐이야 (권장 ${MIN_FREE_GB}GB 이상). 빌드가 디스크를 채우면 맥이 멈출 수 있어."
  fi
  pressure=$(awk 'NR==1 {print $1}' "$PRESSURE_FILE" 2>/dev/null || true)
  if [ "$pressure" = critical ]; then
    confirm_or_stop "메모리 압박이 critical 상태야. 지금 빌드하면 맥이 멈출 수 있어."
  fi
fi
if [ "$preflight_only" = 1 ]; then
  echo "preflight ok (free ${free_gb:-skipped}GB, pressure ${pressure:-unknown})"
  exit 0
fi

if [ ! -x "$ZIG" ]; then
  echo "zig $ZIG_VERSION not found at $ZIG (set ZIG=...)" >&2
  exit 1
fi

echo "==> libghostty (GhosttyKit.xcframework)"
# Fixed version string: otherwise Ghostty reads git (GitVersion.zig) and every
# commit invalidates the engine cache. Bump float/VERSION by hand when needed.
FLOAT_VERSION=$(cat "$ROOT/float/VERSION")
# Builds run next to many live Claude sessions: cap parallelism and lower
# priority so a build never starves the machine (override with FLOAT_JOBS).
JOBS="${FLOAT_JOBS:-4}"
(cd "$ROOT" && nice -n 10 "$ZIG" build -j"$JOBS" -Doptimize=ReleaseFast -Demit-macos-app=false -Dxcframework-target=native -Dversion-string="$FLOAT_VERSION")

xcode() {
  env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    nice -n 10 xcodebuild -jobs "$JOBS" -project "$ROOT/macos/Ghostty.xcodeproj" -scheme Ghostty \
    SYMROOT="$DERIVED" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES "$@"
}

if [ "$run_tests" = 1 ]; then
  echo "==> unit tests ($test_scope)"
  python3 -B "$ROOT/float/test_summary_test.py" >/dev/null 2>&1 || { python3 -B "$ROOT/float/test_summary_test.py"; exit 1; }
  TEST_LOG="$DERIVED/test-run.log"
  mkdir -p "$DERIVED"
  set --
  summary_flag=--full
  if [ "$test_scope" = quick ]; then
    summary_flag=
    for suite in $(grep -v '^#' "$ROOT/float/test-quick.txt"); do set -- "$@" "-only-testing:GhosttyTests/$suite"; done
  fi
  # Live output, xcodebuild's status kept in a file (a pipe would report tee's).
  rm -f "$TEST_LOG.status"
  # `a && b || c` keeps set -e from ending the group before the status is written.
  # float/xctest.sh: Debug test app (own bundle id), stable derived data, stable signing, timeout.
  { FLOATTERM_SIGN_IDENTITY="$SIGN_IDENTITY" FLOAT_JOBS="$JOBS" "$ROOT/float/xctest.sh" "$@" 2>&1 && echo 0 > "$TEST_LOG.status" || echo $? > "$TEST_LOG.status"; } | tee "$TEST_LOG"
  # Output lines of listed suites overcount; count distinct tests and suites/all instead.
  python3 -B "$ROOT/float/test_summary.py" "$TEST_LOG" "$ROOT/macos/Tests" $summary_flag --status "$(cat "$TEST_LOG.status")"
  echo "==> mem CLI tests (python)"
  if python3 -c "import pytest" 2>/dev/null; then
    (cd "$ROOT/float/mem" && python3 -m pytest -q -p no:cacheprovider tests)
  else
    echo "warning: pytest not installed; mem CLI tests skipped" >&2
  fi
fi

echo "==> FloatTerm.app (Release)"
xcode -configuration Release build

echo "==> mem CLI (shared memory, Python) -> Resources/mem"
MEM_DEST="$APP/Contents/Resources/mem"
rm -rf "$MEM_DEST"
mkdir -p "$MEM_DEST/memcore"
# Copy every top-level JSON config so a new one (e.g. recall-scopes.json) can't be left behind.
cp "$ROOT/float/mem/mem" "$ROOT"/float/mem/*.json "$MEM_DEST/"
cp "$ROOT"/float/mem/memcore/*.py "$MEM_DEST/memcore/"
chmod 755 "$MEM_DEST/mem"
# Bytecode in the bundle breaks the seal later (macOS then re-asks for volume access).
if find "$MEM_DEST" \( -name __pycache__ -o -name '*.pyc' \) | grep -q .; then
  echo "error: __pycache__ inside $MEM_DEST; it would break the code signature" >&2
  exit 1
fi

echo "==> legal-mcp (Korean law lookup MCP, Python) -> Resources/legal-mcp"
if [ "$run_tests" = 1 ]; then
  if command -v python3 >/dev/null 2>&1; then
    (cd "$ROOT/float/legal-mcp" && PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest discover -s tests)
  else
    echo "warning: python3 not installed; legal-mcp tests skipped" >&2
  fi
fi
LEGAL_DEST="$APP/Contents/Resources/legal-mcp"
rm -rf "$LEGAL_DEST"
mkdir -p "$LEGAL_DEST/legal_mcp"
cp "$ROOT/float/legal-mcp/run_server.py" "$ROOT/float/legal-mcp/LICENSE" "$ROOT/float/legal-mcp/README.md" "$LEGAL_DEST/"
cp "$ROOT"/float/legal-mcp/legal_mcp/*.py "$LEGAL_DEST/legal_mcp/"
chmod 755 "$LEGAL_DEST/run_server.py"
# Bytecode in the bundle breaks the seal later (macOS then re-asks for volume access).
if find "$LEGAL_DEST" \( -name __pycache__ -o -name '*.pyc' \) | grep -q .; then
  echo "error: __pycache__ inside $LEGAL_DEST; it would break the code signature" >&2
  exit 1
fi

echo "==> float/api (tool table, embedded registry and OpenAPI match float/api/tools.json)"
"$ROOT/float/api/generate.sh" --check
# Private builds only: the overlay the app merges at launch (never part of the public export).
if [ -f "$ROOT/float/api/tools.private.json" ]; then
  cp "$ROOT/float/api/tools.private.json" "$APP/Contents/Resources/tools.private.json"
else
  rm -f "$APP/Contents/Resources/tools.private.json"
fi
echo "==> default plugin set (float/skills/recommended.json -> Resources/recommended-plugins.json)"
cp "$ROOT/float/skills/recommended.json" "$APP/Contents/Resources/recommended-plugins.json"

echo "==> floatterm-mcp (pane browser tools for Claude Code)"
xcrun swiftc -O -target arm64-apple-macos13.0 \
  -o "$APP/Contents/MacOS/floatterm-mcp" "$ROOT/float/mcp/main.swift" \
  "$ROOT/macos/Sources/Features/Float/FloatContribute.swift" \
  "$ROOT/macos/Sources/Features/Float/FloatAssistant.swift" \
  "$ROOT/macos/Sources/Features/Float/FloatPeerPaths.swift" \
  "$ROOT/macos/Sources/Features/Float/FloatAltEngine.swift" \
  "$ROOT/macos/Sources/Features/Float/FloatCodexNotify.swift"

echo "==> llama-server (memory tagger runtime, llama.cpp pinned; the model downloads from Hugging Face)"
"$ROOT/float/llama/build-llama-server.sh" "$APP/Contents/MacOS/llama-server"

if [ -n "$SIGN_IDENTITY" ]; then
  echo "==> signing with: $SIGN_IDENTITY"
  codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" "$APP/Contents/MacOS/llama-server"
  codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" "$APP/Contents/MacOS/floatterm-mcp"
  codesign --force --deep --options runtime --timestamp=none \
    --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" "$APP"
  codesign --verify --strict "$APP"
else
  echo "warning: no signing identity; app stays ad-hoc signed and privacy grants reset on every rebuild" >&2
fi

if [ "$install" = 1 ]; then
  # pgrep can miss the running app (seen on macOS 26), so use ps; and when this
  # build runs inside a FloatTerm pane, always stage regardless.
  if [ -n "${FLOATTERM_PANE_ID:-}" ] || ps -axo command= | grep -q "^/Applications/FloatTerm.app/Contents/MacOS/ghostty"; then
    # FloatTerm is running (maybe this very build runs inside it): stage the
    # new app; FloatTerm offers "새 버전 적용" and swaps it on restart.
    STAGE="$HOME/Library/Application Support/FloatTerm/update"
    echo "==> Floaterm is running: staging update in $STAGE"
    rm -rf "$STAGE/FloatTerm.app" "$STAGE/READY"
    mkdir -p "$STAGE"
    ditto "$APP" "$STAGE/FloatTerm.app"
    touch "$STAGE/READY"
    echo "    → Floaterm 메뉴 ▸ 프리셋 ▸ 새 버전 적용 (재시작)"
  else
    echo "==> installing to /Applications/FloatTerm.app"
    rm -rf /Applications/FloatTerm.app
    ditto "$APP" /Applications/FloatTerm.app
  fi
fi

echo "done: $APP"
