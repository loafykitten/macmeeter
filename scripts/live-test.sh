#!/bin/bash
# Test real routing on this Mac: two stand-in apps to two outputs, with a third app left alone.
#
#   scripts/live-test.sh list
#   scripts/live-test.sh run --first UID --second UID [--minutes 60]
#       --loopback  also check what the interface really plays; its tones can be heard faintly
#   scripts/live-test.sh devices --input UID --outputs 'UID;UID;UID' [--minutes 60]
#   scripts/live-test.sh microphone [--minutes 60]
#       tests the installed driver; quit MacMeeter first
#
# This uses your real outputs. The tones are 110 dB down, far too quiet to hear, and only the test's own sound is
# captured. macOS asks for permission the first time, and `run` waits until someone answers. Reports go to
# docs/measurements/.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product RoutingProbe
swift build -c release --product ToneSource
bin="$(swift build -c release --show-bin-path)"
out="$PWD/.build/live-test"
identity="${SIGN_IDENTITY-}"
[[ -n "$identity" ]] || identity="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: .*\)"/\1/p' | head -1)"
bundle() {
    local app="$out/$1.app"
    mkdir -p "$app/Contents/MacOS"
    install -m 755 "$bin/$2" "$app/Contents/MacOS/$1"
    sed "s/NAME/$1/g" assets/probe/Info.plist >"$app/Contents/Info.plist"
    codesign --force --sign "${identity:--}" "$app" 2>/dev/null
}
bundle RoutingProbe RoutingProbe
for tone in ToneOne ToneTwo ToneThree; do bundle "$tone" ToneSource; done
if [[ "${1-list}" == microphone ]]; then
    ! pgrep -xq MacMeeter || { echo "Quit MacMeeter first. Only one mixer can feed the microphones." >&2; exit 1; }
    # The driver takes sound only from MacMeeter, so one test app goes by its name for a while.
    bundle Feeder RoutingProbe
    feeder="$out/Feeder.app"
    plutil -replace CFBundleIdentifier -string io.github.loafykitten.MacMeeter "$feeder/Contents/Info.plist"
    codesign --force --sign "${identity:--}" "$feeder" 2>/dev/null
    register=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    tidy() {
        # However it ended, leave nothing running and none of its microphones behind.
        pkill -KILL -f "^$out/" || true
        sleep 1
        "$out/RoutingProbe.app/Contents/MacOS/RoutingProbe" tidy ||
            echo "The test's microphones may still be listed. Opening MacMeeter removes them." >&2
        "$register" -u "$feeder"
        rm -rf "$feeder"
    }
    trap tidy EXIT
fi

if [[ "${1-list}" == list ]]; then
    exec "$out/RoutingProbe.app/Contents/MacOS/RoutingProbe" list
fi

mkdir -p docs/measurements
report="$PWD/docs/measurements/live-$(date +%Y-%m-%d-%H%M).md"
log="$out/log.txt"
: >"$log"
# Launch Services starts it as its own app, so macOS asks for permission in its name and not the terminal's.
open -W -n --stdout "$log" --stderr "$log" "$out/RoutingProbe.app" --args "$@" --report "$report"
cat "$log"
[[ -f "$report" ]] || { echo "The test stopped early." >&2; exit 1; }
! grep -q 'Fail' "$report"
