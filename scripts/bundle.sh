#!/bin/bash
# Builds the release binary and assembles build/Balachka.app.
#
# Signing: ad-hoc by default. macOS ties the microphone permission to the code signature, and an ad-hoc
# signature changes with every build, so the permission prompt comes back after each rebuild. To keep it,
# sign with a stable identity:  CODESIGN_IDENTITY="Apple Development: ..." make app
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Balachka.app"
IDENTITY="${CODESIGN_IDENTITY:--}"

[ -d "$ROOT/build/TinyASR.xcframework" ] || { echo "run 'make engine' first" >&2; exit 1; }

cd "$ROOT"
swift build -c release --product Balachka
BIN="$(swift build -c release --show-bin-path)"

rm -rf "${APP:?}"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Balachka" "$APP/Contents/MacOS/Balachka"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
# Drawn by scripts/make-icon.swift (`make icon`).
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/"
# The text of the system's microphone prompt, in the system's language.
cp -R "$ROOT/Resources/en.lproj" "$ROOT/Resources/uk.lproj" "$APP/Contents/Resources/"
cp "$ROOT/build/models/en-ru-uk.tzf" "$ROOT/build/models/silero_vad.onnx" "$APP/Contents/Resources/"
# tinyasr and its models are GPL-3.0-or-later: the licence travels with the app.
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE"

if [ "$IDENTITY" = "-" ]; then
    codesign --force --sign - "$APP"
else
    # A real identity gets the hardened runtime, which needs the audio-input entitlement to record.
    codesign --force --options runtime --entitlements "$ROOT/Resources/Balachka.entitlements" \
        --sign "$IDENTITY" "$APP"
fi

echo "built $APP ($(du -sh "$APP" | cut -f1))"
