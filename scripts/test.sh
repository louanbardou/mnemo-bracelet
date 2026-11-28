#!/bin/sh
# Host tests that need no hardware (C compiler, Python with numpy, Swift on macOS).
set -e
cd "$(dirname "$0")/.."
T=$(mktemp -d); F="-O2 -Wall -fsanitize=address,undefined"
cd firmware/bracelet
cc $F -o $T/store test/test_store.c src/store.c && $T/store
cc $F -o $T/gate_wav test/gate_wav.c src/gate.c src/preroll.c -lm && python3 test/test_gate.py $T/gate_wav
cc $F -o $T/range test/test_range.c src/gate.c && $T/range | tail -1
cc $F -o $T/pipe test/test_pipeline.c src/gate.c src/preroll.c && $T/pipe | tail -1
cc $F -o $T/sens test/test_sensitivity.c src/gate.c && $T/sens | tail -1
cc -Wall -o $T/batt test/test_battery.c && $T/batt
cd ../../ios/BraceletCore && swift test
