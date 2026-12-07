#!/bin/bash
# Fetches tinyasr at a pinned commit into vendor/tinyasr.
# The upstream repository is ~1 GB because every model is committed to git, so this is a
# blobless, sparse, depth-1 fetch that only downloads the sources and the two model files we use.
set -euo pipefail

TINYASR_REPO="https://github.com/dkaraush/tinyasr.git"
TINYASR_SHA="4171b3adb0b5fbeb99864435910d21cc40057652"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/vendor/tinyasr"

if [ -d "$DEST/.git" ] && [ "$(git -C "$DEST" rev-parse HEAD 2>/dev/null)" = "$TINYASR_SHA" ]; then
    echo "tinyasr already at $TINYASR_SHA"
    exit 0
fi

rm -rf "${DEST:?}"
mkdir -p "$DEST"
git -C "$DEST" init -q
git -C "$DEST" remote add origin "$TINYASR_REPO"
git -C "$DEST" sparse-checkout set --no-cone \
    '/Cargo.toml' '/Cargo.lock' '/LICENSE' '/README.md' \
    '/src/' '/include/' \
    '/models/en-ru-uk.tzf.gz' '/models/silero_vad.onnx.gz'
git -C "$DEST" fetch -q --depth 1 --filter=blob:none origin "$TINYASR_SHA"
git -C "$DEST" -c advice.detachedHead=false checkout -q FETCH_HEAD

echo "tinyasr checked out at $(git -C "$DEST" rev-parse --short HEAD)"
