#!/bin/bash
# Builds llama.cpp (llama-server, llama-quantize) with Metal at a pinned commit into
# ~/Library/Application Support/AIStudio/llama.cpp/<sha>/bin and points `current` at it.
# Usage: scripts/build-llama.sh [--force]     Env: LLAMA_SHA, AISTUDIO_LLAMA_ROOT
set -euo pipefail
SHA="${LLAMA_SHA:-8b8de44c287ae2390adbb7a6d7e251f514602c43}"   # llama.cpp master 2026-12-04 (Qwen4 support)
ROOT="${AISTUDIO_LLAMA_ROOT:-$HOME/Library/Application Support/AIStudio/llama.cpp}"
FORCE=0
[[ "${1:-}" == "--force" ]] && FORCE=1
SHORT="${SHA:0:9}"
DEST="$ROOT/$SHA"

if [[ -x "$DEST/bin/llama-server" && $FORCE -eq 0 ]]; then
  ln -sfn "$SHA" "$ROOT/current"
  echo "llama.cpp $SHORT is already built"
  exit 0
fi

if ! command -v cmake >/dev/null 2>&1; then
  echo "cmake is missing. Install it with: brew install cmake" >&2
  exit 1
fi
if ! xcrun --find metal >/dev/null 2>&1; then
  echo "The Metal compiler is missing. Install Xcode, then run: xcodebuild -downloadComponent MetalToolchain" >&2
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
URL="https://codeload.github.com/ggml-org/llama.cpp/tar.gz/$SHA"
echo "Downloading llama.cpp $SHORT…"
mkdir -p "$WORK/src"
curl -fsSL "$URL" | tar xz --strip-components 1 -C "$WORK/src"

echo "Configuring…"
cmake -S "$WORK/src" -B "$WORK/src/build" -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DLLAMA_CURL=OFF \
  -DBUILD_SHARED_LIBS=OFF -DCMAKE_BUILD_TYPE=Release >"$WORK/configure.log" 2>&1 || { tail -30 "$WORK/configure.log" >&2; exit 1; }

echo "Building (a few minutes)…"
cmake --build "$WORK/src/build" -j "$(sysctl -n hw.ncpu)" --target llama-server llama-quantize >"$WORK/build.log" 2>&1 \
  || { tail -40 "$WORK/build.log" >&2; exit 1; }

mkdir -p "$DEST/bin"
cp "$WORK/src/build/bin/llama-server" "$WORK/src/build/bin/llama-quantize" "$DEST/bin/"
echo "$URL ($(date +%Y-%m-%d))" > "$DEST/SOURCE"
ln -sfn "$SHA" "$ROOT/current"
"$DEST/bin/llama-server" --version 2>&1 | head -3
echo "Built llama.cpp $SHORT: $DEST/bin/llama-server"
