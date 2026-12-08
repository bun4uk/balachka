.PHONY: all engine samples icon app run test verify bench clean

APP := build/Balachka.app
BENCH := .build/out/Products/Release/balachka-bench

all: app

# Fetch tinyasr at the pinned commit and build it (Rust) into build/TinyASR.xcframework, unpack the models.
engine:
	./scripts/fetch-tinyasr.sh
	./scripts/build-engine.sh

build/TinyASR.xcframework:
	$(MAKE) engine

# Synthetic Ukrainian / English recordings for tests and the benchmark.
samples build/samples/uk.wav:
	./scripts/make-samples.sh

# Redraws Resources/AppIcon.icns and docs/icon.png; both are kept in the repository.
icon:
	swift scripts/make-icon.swift

app: build/TinyASR.xcframework
	./scripts/bundle.sh

run: app
	open $(APP)

test: build/TinyASR.xcframework build/samples/uk.wav
	swift test

# Runs the built app against a recording instead of the microphone and checks the popup end to end:
# live text, editing shortcuts, copy, paste (into a stand-in, not a real app), cancel. The popup appears on
# screen for about forty seconds. Not covered: the real hotkey, the microphone, keyboard focus and pasting
# into another app, which need a person at the keyboard.
verify: app build/samples/uk.wav
	$(APP)/Contents/MacOS/Balachka --simulate-audio build/samples/uk.wav --auto-dictate 0 --self-test --verbose

# How fast the recogniser is on this machine (see `balachka-bench --help`).
bench: build/TinyASR.xcframework build/samples/uk.wav
	swift build -c release --product balachka-bench
	$(BENCH) --langs uk --matrix --no-text --audio build/samples/uk.wav

clean:
	rm -rf .build build/Balachka.app build/cargo build/engine-headers build/TinyASR.xcframework
