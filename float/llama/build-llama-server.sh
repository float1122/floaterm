#!/bin/sh
# Build a static llama-server (llama.cpp, MIT) from a pinned commit for the memory tagger.
# No web UI (no npm, no prebuilt download): Floaterm only calls /v1/completions and /health.
# The model is never bundled; Floaterm downloads it from Hugging Face on first enable.
#
# Usage: float/llama/build-llama-server.sh <out-binary>
#   LLAMA_CACHE   where the source checkout and build live (default: macos/build/llama.cpp)
#   FLOAT_JOBS    parallel jobs (default 4)
set -eu

LLAMA_TAG=b12376
LLAMA_COMMIT=61dbf49228c8a96b72e40c89d93cb7c003411f8c

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT="${1:?usage: build-llama-server.sh <out-binary>}"
CACHE="${LLAMA_CACHE:-$ROOT/macos/build/llama.cpp}"
SRC="$CACHE/src-$LLAMA_TAG"
BUILD="$CACHE/build-$LLAMA_TAG-noui"
JOBS="${FLOAT_JOBS:-4}"

if ! command -v cmake >/dev/null 2>&1; then
  echo "cmake not found (brew install cmake); llama-server is needed for the memory tagger" >&2
  exit 1
fi

if [ ! -d "$SRC/.git" ]; then
  mkdir -p "$CACHE"
  git clone --quiet --depth 1 --branch "$LLAMA_TAG" https://github.com/ggml-org/llama.cpp "$SRC"
fi
# The pinned commit is the checksum: a moved tag or a tampered checkout stops the build.
actual=$(git -C "$SRC" rev-parse HEAD)
if [ "$actual" != "$LLAMA_COMMIT" ]; then
  echo "llama.cpp $LLAMA_TAG is $actual, expected $LLAMA_COMMIT" >&2
  exit 1
fi

if [ ! -x "$BUILD/bin/llama-server" ]; then
  cmake -S "$SRC" -B "$BUILD" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 \
    -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_NATIVE=OFF \
    -DLLAMA_CURL=OFF -DLLAMA_OPENSSL=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF \
    -DLLAMA_BUILD_SERVER=ON -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF >/dev/null
  nice -n 10 cmake --build "$BUILD" --config Release --target llama-server -j "$JOBS" >/dev/null
fi

mkdir -p "$(dirname "$OUT")"
cp "$BUILD/bin/llama-server" "$OUT"
chmod 755 "$OUT"
echo "llama-server $LLAMA_TAG ($LLAMA_COMMIT) -> $OUT"
