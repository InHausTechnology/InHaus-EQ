#!/bin/bash
# Run the standalone macOS checks without starting an audio tap or modifying profiles.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/InHausEQ-tests.XXXXXX")
trap 'rm -rf "$work"' EXIT

clang -O2 -Wall -Wextra -c InHausEQ/DSP/eq_dsp.c -o "$work/dsp.o"
for suite in audio_quality spectrum; do
    clang -O2 -Wall -Wextra -IInHausEQ/DSP "Tests/$suite.c" "$work/dsp.o" -o "$work/$suite"
    "$work/$suite"
done

swiftc InHausEQ/UI/EQWindowLayout.swift Tests/WindowLayoutChecks.swift -o "$work/layout"
"$work/layout"
for suite in ImportChecks RoutingChecks UpdateChecks; do
    swiftc "$@" -import-objc-header InHausEQ/InHausEQ-Bridging-Header.h \
        InHausEQ/{Audio,Model,UI}/*.swift "$work/dsp.o" "Tests/$suite.swift" -o "$work/$suite"
    "$work/$suite"
done
