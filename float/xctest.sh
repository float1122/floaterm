#!/bin/sh
# Run the macOS unit tests (GhosttyTests) the one supported way.
#
# Usage: float/xctest.sh [--build-only] [-only-testing:GhosttyTests/Suite ...] [other xcodebuild args]
#   --build-only   compile the app and test bundles (build-for-testing) without launching anything
#
# Why a wrapper: the test host is the Debug app. It has its own bundle id
# (do.float.term.debug, shown as "Floaterm Test"), so a macOS privacy or Keychain
# prompt it raises never touches the live app's grants. This script also:
#   - builds into one stable derived-data path, so the test app path never changes
#     (FLOAT_TEST_DD, default ~/Library/Developer/floaterm-test-dd);
#   - signs with your Apple Development / Developer ID identity when there is one, so
#     the app's designated requirement is certificate-based and a permission granted
#     once survives rebuilds (ad-hoc signatures change with every build's cdhash);
#   - mirrors the source files the tests read (macos/Sources, float/, examples/, ...) to the
#     internal disk (FLOAT_TEST_SRC, default ~/Library/Developer/floaterm-test-src) and hands
#     that path to the test host as FLOAT_SOURCE_ROOT, so the test app never reads the checkout
#     and never needs removable-volume access when the checkout lives under /Volumes;
#   - stops after FLOAT_TEST_TIMEOUT seconds (default 900);
#   - afterwards stops any test host still running from that derived-data path.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DD="${FLOAT_TEST_DD:-$HOME/Library/Developer/floaterm-test-dd}"
DD="${DD%/}"
SRC="${FLOAT_TEST_SRC:-$HOME/Library/Developer/floaterm-test-src}"
SRC="${SRC%/}"
TIMEOUT="${FLOAT_TEST_TIMEOUT:-900}"
JOBS="${FLOAT_JOBS:-4}"
ACTION=test

case "${1:-}" in
  --build-only) ACTION=build-for-testing; shift ;;
esac

# Guard: the Debug (test host) app must never share the release app's bundle id, or its
# privacy/Keychain grants and prompts land on the live app again.
IDS=$(awk '
  /PRODUCT_BUNDLE_IDENTIFIER = do\.float\.term/ { id = $3; sub(/;$/, "", id) }
  /^[[:space:]]*name = / { n = $3; sub(/;$/, "", n); if (id != "") print n, id; id = "" }
' "$ROOT/macos/Ghostty.xcodeproj/project.pbxproj")
DEBUG_ID=$(echo "$IDS" | awk '$1 == "Debug" {print $2; exit}')
RELEASE_ID=$(echo "$IDS" | awk '$1 == "Release" {print $2; exit}')
if [ -z "$DEBUG_ID" ] || [ -z "$RELEASE_ID" ] || [ "$DEBUG_ID" = "$RELEASE_ID" ]; then
  echo "error: app Debug bundle id ('$DEBUG_ID') must differ from Release ('$RELEASE_ID') in macos/Ghostty.xcodeproj; refusing to run tests" >&2
  exit 3
fi

# Same lookup as float/build.sh.
SIGN_IDENTITY="${FLOATTERM_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')}"

# Team id = the certificate subject's OU (the "(...)" in an Apple Development name is not the team).
team_id() {
  security find-certificate -c "$1" -p 2>/dev/null \
    | openssl x509 -noout -subject -nameopt multiline 2>/dev/null \
    | awk -F'= ' '/organizationalUnitName/ {print $2; exit}'
}

if [ -n "$SIGN_IDENTITY" ]; then
  TEAM=$(team_id "$SIGN_IDENTITY")
  if [ -n "$TEAM" ]; then
    echo "==> signing test build with: $SIGN_IDENTITY" >&2
    set -- "$@" CODE_SIGN_STYLE=Manual "DEVELOPMENT_TEAM=$TEAM" \
      "CODE_SIGN_IDENTITY=$SIGN_IDENTITY"
  else
    echo "warning: no team id found for '$SIGN_IDENTITY'; test build stays ad-hoc signed" >&2
  fi
else
  echo "warning: no signing identity; test build stays ad-hoc signed, so macOS may ask for permissions again after every rebuild" >&2
fi

# Stop test hosts (and anything else) launched from this derived-data path.
# xcodebuild's own command line only has "$DD" followed by a space, never "$DD/".
stop_test_hosts() {
  # pgrep never lists itself; this script's own command line has no "$DD/".
  pids=$(pgrep -f -- "$DD/" | grep -vx "$$")
  [ -n "$pids" ] || return 0
  echo "==> stopping leftover test processes: $pids" >&2
  # shellcheck disable=SC2086
  kill -TERM $pids 2>/dev/null
  i=0
  while [ $i -lt 5 ]; do
    alive=
    for p in $pids; do kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
    [ -n "$alive" ] || return 0
    sleep 1
    i=$((i + 1))
  done
  # shellcheck disable=SC2086
  kill -KILL $alive 2>/dev/null
  return 0
}

mkdir -p "$DD"

# Mirror only what the source-reading tests need. Excluded paths are never deleted from the
# mirror (no --delete-excluded), so a mistaken FLOAT_TEST_SRC cannot lose unrelated files.
if [ "$ACTION" = test ]; then
  case "$SRC" in
    ""|/|"$HOME") echo "error: FLOAT_TEST_SRC ('$SRC') must be a dedicated folder" >&2; exit 2 ;;
  esac
  mkdir -p "$SRC"
  if ! rsync -a --delete --prune-empty-dirs \
      --exclude='.build/' --exclude='.zig-cache/' --exclude='zig-out/' --exclude='*.xcframework/' \
      --exclude='__pycache__/' --exclude='.pytest_cache/' --exclude='.DS_Store' \
      --include='/macos/' --include='/macos/Sources/***' --include='/macos/Tests/***' \
      --include='/macos/Ghostty.xcodeproj/' --include='/macos/Ghostty.xcodeproj/project.pbxproj' \
      --include='/float/***' --include='/examples/***' --include='/skills/***' \
      --include='/docs/' --include='/docs/floaterm/***' --exclude='*' \
      "$ROOT/" "$SRC/"; then
    echo "error: could not mirror the test sources to $SRC" >&2
    exit 2
  fi
fi

TIMED_OUT="$DD/.xctest-timed-out"
rm -f "$TIMED_OUT"

# Clean environment like float/build.sh, low priority so live sessions keep running smoothly.
# xcodebuild strips the TEST_RUNNER_ prefix and hands FLOAT_SOURCE_ROOT to the test host.
env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin TEST_RUNNER_FLOAT_SOURCE_ROOT="$SRC" \
  nice -n 10 xcodebuild -jobs "$JOBS" -project "$ROOT/macos/Ghostty.xcodeproj" -scheme Ghostty \
  -configuration Debug -derivedDataPath "$DD" -skip-testing GhosttyUITests \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES "$@" "$ACTION" &
XPID=$!

(
  sleep "$TIMEOUT" &
  SPID=$!
  trap 'kill $SPID 2>/dev/null; exit 0' TERM
  wait $SPID
  if kill -0 $XPID 2>/dev/null; then
    touch "$TIMED_OUT"
    echo "error: tests still running after ${TIMEOUT}s (FLOAT_TEST_TIMEOUT); stopping xcodebuild" >&2
    kill -TERM $XPID 2>/dev/null
    sleep 10
    kill -KILL $XPID 2>/dev/null
  fi
) &
WPID=$!

trap 'kill -TERM $XPID 2>/dev/null; kill -TERM $WPID 2>/dev/null; stop_test_hosts; exit 130' INT TERM

wait $XPID
status=$?
kill -TERM $WPID 2>/dev/null
wait $WPID 2>/dev/null

stop_test_hosts

if [ -f "$TIMED_OUT" ]; then
  rm -f "$TIMED_OUT"
  status=124
fi
exit $status
