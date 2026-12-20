#!/bin/sh
# Tests float/remote/floaterm-relay locally (no ssh): reply escaping, role filtering, role charset.
# RELAY_TEST_KEEP=1 keeps the temporary directory for inspection.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
RELAY="$ROOT/float/remote/floaterm-relay"
TMP=$(mktemp -d)
if [ "${RELAY_TEST_KEEP:-0}" != 1 ]; then trap 'rm -rf "${TMP:?}"' EXIT; fi
export FLOATERM_RELAY_DIR="$TMP/relay"
fail=0

check() { # name, then a command that must succeed
  name=$1; shift
  if "$@" >/dev/null 2>&1; then echo "ok   $name"; else echo "FAIL $name"; fail=1; fi
}

json_ok() { # file, field, expected value of the last line's field
  python3 -I -c 'import json,sys; o=json.loads(open(sys.argv[1]).read().splitlines()[-1]); sys.exit(0 if o[sys.argv[2]] == sys.argv[3] else 1)' "$@"
}

tricky=$(printf 'line "one"\\path\ttab\nline two $(id) `x`')
"$RELAY" reply builder "$tricky"
check "reply writes one valid JSON line with the exact message" json_ok "$FLOATERM_RELAY_DIR/outbox.jsonl" msg "$tricky"
check "reply from is the role" json_ok "$FLOATERM_RELAY_DIR/outbox.jsonl" from builder
check "reply to defaults to controller" json_ok "$FLOATERM_RELAY_DIR/outbox.jsonl" to controller
printf '한글 메시지\n' | "$RELAY" reply builder -
check "reply reads stdin" json_ok "$FLOATERM_RELAY_DIR/outbox.jsonl" msg "한글 메시지"
check "outbox has two lines" test "$(wc -l < "$FLOATERM_RELAY_DIR/outbox.jsonl" | tr -d ' ')" = 2
# GNU stat -f means "file system" and prints to stdout before failing: try the GNU form first, then BSD.
mode=$(stat -c %a "$FLOATERM_RELAY_DIR" 2>/dev/null) || mode=$(stat -f %Lp "$FLOATERM_RELAY_DIR")
check "relay dir is private" test "$mode" = 700

check "bad role refused" sh -c '! "$1" reply "bad role" hi' _ "$RELAY"
check "option-looking role refused" sh -c '! "$1" reply -x hi' _ "$RELAY"
check "empty message refused" sh -c '! printf "" | "$1" reply builder -' _ "$RELAY"

# A message that quotes another role's key must not leak into that role's stream.
cat > "$FLOATERM_RELAY_DIR/inbox.jsonl" <<'LINES'
{"from":"controller","msg":"for builder","to":"builder","ts":"t1"}
{"from":"controller","msg":"fake \"to\":\"builder\" inside","to":"voice","ts":"t2"}
{"ts": "t3", "to": "builder", "from": "controller", "msg": "spaced keys"}
{"from":"controller","msg":"x","to":"builderx","ts":"t4"}
LINES
set -m
"$RELAY" follow builder --from-start > "$TMP/out" 2>/dev/null &
job=$!
sleep 1
printf '%s\n' '{"from":"controller","msg":"live one","to":"builder","ts":"t5"}' >> "$FLOATERM_RELAY_DIR/inbox.jsonl"
sleep 2
# The follow job runs in its own process group (set -m): stop it and its tail/grep together. Without a tty
# set -m is ignored, so also stop the job's own children (tail/grep) by parent pid, or wait never returns.
kill -TERM -- "-$job" 2>/dev/null
pkill -TERM -P "$job" 2>/dev/null
kill -TERM "$job" 2>/dev/null
wait "$job" 2>/dev/null
set +m
check "follow prints only its own role" test "$(grep -c . "$TMP/out")" = 3
check "follow keeps the first line" grep -q 'for builder' "$TMP/out"
check "follow takes spaced keys" grep -q 'spaced keys' "$TMP/out"
check "follow sees new lines" grep -q 'live one' "$TMP/out"
check "follow ignores quoted keys in other messages" sh -c '! grep -q inside "$1"' _ "$TMP/out"
exit $fail
