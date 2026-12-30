#!/bin/bash
# Time the interface and the audio callbacks in a release build. Makes no sound.
#
#   scripts/benchmark.sh [runs]     default: 3
#
# Prints the best run of each, which is the one least disturbed by whatever else the Mac is doing.
set -euo pipefail
cd "$(dirname "$0")/.."
runs="${1:-3}"
results="$(mktemp)"
trap 'rm -f "$results"' EXIT
build=(-c release -Xswiftc -enable-testing --scratch-path .build/benchmark)
swift build "${build[@]}" --build-tests >/dev/null
for ((run = 1; run <= runs; run++)); do
    BENCHMARK=1 swift test "${build[@]}" --skip-build --filter 'Benchmarks' 2>/dev/null | grep '^BENCHMARK' >>"$results"
done
sort "$results" | awk '
    { name = $2; value = $4 + 0 }
    !(name in best) || value < best[name] { best[name] = value; line[name] = $0 }
    END { for (name in line) print substr(line[name], 11) }' | sort
