#!/bin/sh
# Tests the disk and memory guard of float/build.sh without building anything.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
BUILD="$ROOT/float/build.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail=0

expect() { # name, expected exit, command...
  name=$1; want=$2; shift 2
  "$@" </dev/null >/dev/null 2>&1; got=$?  # no terminal: the guard must stop, not ask
  if [ "$got" = "$want" ]; then echo "ok   $name"; else echo "FAIL $name (exit $got, want $want)"; fail=1; fi
}

printf 'critical 1700000000\n' > "$TMP/critical"
printf 'normal 1700000000\n' > "$TMP/normal"

expect "free disk above threshold passes" 0 env FLOAT_MIN_FREE_GB=1 FLOAT_PRESSURE_FILE="$TMP/normal" "$BUILD" --preflight-only
expect "disk below threshold stops without a terminal" 1 env FLOAT_MIN_FREE_GB=100000000 FLOAT_PRESSURE_FILE="$TMP/normal" "$BUILD" --preflight-only
expect "critical pressure stops without a terminal" 1 env FLOAT_MIN_FREE_GB=1 FLOAT_PRESSURE_FILE="$TMP/critical" "$BUILD" --preflight-only
expect "warning-free pressure passes" 0 env FLOAT_MIN_FREE_GB=1 FLOAT_PRESSURE_FILE="$TMP/normal" "$BUILD" --preflight-only
expect "missing pressure file passes" 0 env FLOAT_MIN_FREE_GB=1 FLOAT_PRESSURE_FILE="$TMP/none" "$BUILD" --preflight-only
expect "override lets critical through" 0 env FLOAT_FORCE_BUILD=1 FLOAT_MIN_FREE_GB=1 FLOAT_PRESSURE_FILE="$TMP/critical" "$BUILD" --preflight-only
expect "override lets low disk through" 0 env FLOAT_FORCE_BUILD=1 FLOAT_MIN_FREE_GB=100000000 FLOAT_PRESSURE_FILE="$TMP/normal" "$BUILD" --preflight-only
exit $fail
