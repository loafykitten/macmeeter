#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
bin="$(swift build -c release --show-bin-path)"
app="$PWD/.build/MacMeeter.app"
contents="$app/Contents"
icons="$PWD/.build/AppIcon.iconset"
mkdir -p "$contents/MacOS" "$contents/Resources" "$icons"
install -m 755 "$bin/MacMeeter" "$contents/MacOS/MacMeeter"
for size in 16 32 128 256 512; do
    sips -s format png -z "$size" "$size" assets/icon.svg --out "$icons/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -s format png -z "$double" "$double" assets/icon.svg --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$contents/Resources/AppIcon.icns"
cp assets/Info.plist "$contents/Info.plist"
codesign --force --sign - "$app"
printf 'Built %s\n' "$app"
