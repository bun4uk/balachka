#!/bin/bash
# Synthesises short Ukrainian and English test recordings with the system voices (build/samples/*.wav).
# Synthetic speech is only good for exercising the pipeline and timing it; judge accuracy with a real voice.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/samples"
mkdir -p "$OUT"

synth() { # name voice text
    local aiff="$OUT/$1.aiff"
    say -v "$2" -o "$aiff" "$3"
    # 48 kHz, like a built-in microphone, so the resampler is part of every test.
    afconvert -f WAVE -d LEI16@48000 -c 1 "$aiff" "$OUT/$1.wav"
    rm -f "$aiff"
    echo "$OUT/$1.wav"
}

synth uk Lesya "Привіт! Це перевірка диктування українською мовою. Сьогодні гарна погода, і ми тестуємо локальне розпізнавання мовлення. Подивимось, наскільки швидко з'являється текст."
synth en Samantha "Hello! This is a dictation test in English. The weather is nice today, and we are testing local speech recognition. Let's see how quickly the text appears."
synth mixed Lesya "Потрібно оновити сервер. Після цього перевіримо логи і напишемо звіт для команди."
