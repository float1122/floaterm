#!/bin/sh
# Regenerates everything derived from float/api/tools.json (the single source of tool names, descriptions,
# input schemas and API scopes): the MCP helper's tool table, the app's embedded copy and the OpenAPI export.
#
# Usage: float/api/generate.sh           rewrite the derived files
#        float/api/generate.sh --check   fail when a derived file is out of date (float/build.sh runs this)
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/floaterm-api-gen.XXXXXX")
trap 'rm -rf "${WORK:?}"' EXIT

xcrun swiftc -target arm64-apple-macos13.0 -o "$WORK/generator" \
  "$ROOT/float/api/generator/main.swift" \
  "$ROOT/macos/Sources/Features/Float/FloatAPIRegistry.swift"
"$WORK/generator" "$ROOT" "$@"
