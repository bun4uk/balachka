#!/bin/bash
# Builds tinyasr as a static library, wraps it into build/TinyASR.xcframework (so SwiftPM can link it
# as the CTinyASR module) and unpacks the model files into build/models.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/vendor/tinyasr"
BUILD="$ROOT/build"
TARGET="aarch64-apple-darwin"

[ -f "$SRC/Cargo.toml" ] || { echo "vendor/tinyasr is missing: run scripts/fetch-tinyasr.sh first" >&2; exit 1; }

# The library is the hot path of the whole app: build it for the oldest Apple Silicon core we support.
export MACOSX_DEPLOYMENT_TARGET=15.0
export RUSTFLAGS="${RUSTFLAGS:-} -C target-cpu=apple-m1"
cargo build --release --features c-api \
    --manifest-path "$SRC/Cargo.toml" \
    --target "$TARGET" \
    --target-dir "$BUILD/cargo"

LIB="$BUILD/cargo/$TARGET/release/libtinyasr.a"
[ -f "$LIB" ] || { echo "cargo did not produce $LIB" >&2; exit 1; }

HEADERS="$BUILD/engine-headers"
rm -rf "${HEADERS:?}" "${BUILD:?}/TinyASR.xcframework"
mkdir -p "$HEADERS"
cp "$SRC/include/tinyasr.h" "$HEADERS/"
cat > "$HEADERS/module.modulemap" <<'EOF'
module CTinyASR {
    header "tinyasr.h"
    export *
}
EOF

xcodebuild -create-xcframework \
    -library "$LIB" -headers "$HEADERS" \
    -output "$BUILD/TinyASR.xcframework" >/dev/null

mkdir -p "$BUILD/models"
gunzip -c "$SRC/models/en-ru-uk.tzf.gz" > "$BUILD/models/en-ru-uk.tzf"
gunzip -c "$SRC/models/silero_vad.onnx.gz" > "$BUILD/models/silero_vad.onnx"

echo "engine: $BUILD/TinyASR.xcframework"
ls -lh "$BUILD/models"
