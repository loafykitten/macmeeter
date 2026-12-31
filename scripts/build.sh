#!/bin/bash
# Build MacMeeter.app, with its virtual audio driver and installers inside.
#
#   scripts/build.sh [output folder]     default: .build
#
# SIGN_IDENTITY       the certificate to sign with, or - for none. By default, the first Developer ID or Apple
#                     Development certificate found. Without one, macOS forgets audio permission at every build.
# INSTALLER_IDENTITY  a Developer ID Installer certificate for the driver packages. Optional.
set -euo pipefail
cd "$(dirname "$0")/.."
# Keep file metadata out of the installers.
export COPYFILE_DISABLE=1

out="${1:-$PWD/.build}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
app="$out/MacMeeter.app"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

find_identity() {
    security find-identity -v -p codesigning | sed -n "s/.*\"\($1: .*\)\"/\1/p" | head -1
}
identity="${SIGN_IDENTITY-}"
[[ -n "$identity" ]] || identity="$(find_identity 'Developer ID Application')"
[[ -n "$identity" ]] || identity="$(find_identity 'Apple Development')"
[[ -n "$identity" ]] || identity="-"
sign=(codesign --force --options runtime --sign "$identity")
# Notarization needs a trusted timestamp, which only a Developer ID can get.
[[ "$identity" == "Developer ID"* ]] && sign+=(--timestamp)

architectures=(--arch arm64 --arch x86_64)
swift build -c release --product MacMeeter "${architectures[@]}"
bin="$(swift build -c release --product MacMeeter "${architectures[@]}" --show-bin-path)"

# Assemble everything aside, so a failed build leaves the last good app alone.
new="$work/MacMeeter.app"
mkdir -p "$new/Contents/MacOS" "$new/Contents/Resources"
install -m 755 "$bin/MacMeeter" "$new/Contents/MacOS/MacMeeter"
# Debugging information holds the path of this folder, and so the name of whoever built it.
strip -S "$new/Contents/MacOS/MacMeeter"
cp assets/Info.plist "$new/Contents/Info.plist"

icons="$work/AppIcon.iconset"
mkdir -p "$icons"
for size in 16 32 128 256 512; do
    sips -s format png -z "$size" "$size" assets/icon.svg --out "$icons/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -s format png -z "$double" "$double" assets/icon.svg --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$new/Contents/Resources/AppIcon.icns"

driver="$work/driver/MacMeeter.driver"
mkdir -p "$driver/Contents/MacOS"
clang -bundle -O2 -Wall -Wextra -arch arm64 -arch x86_64 -mmacosx-version-min=26.0 \
    -ISources/VirtualAudioDriver/include Sources/VirtualAudioDriver/driver.c \
    -framework CoreAudio -framework CoreFoundation -o "$driver/Contents/MacOS/MacMeeter"
cp assets/driver/Info.plist "$driver/Contents/Info.plist"
"${sign[@]}" "$driver"

version="$(plutil -extract CFBundleShortVersionString raw assets/driver/Info.plist)"
identifier="$(plutil -extract CFBundleIdentifier raw assets/driver/Info.plist)"
installer=()
[[ -z "${INSTALLER_IDENTITY-}" ]] || installer=(--sign "$INSTALLER_IDENTITY" --timestamp)
mkdir -p "$work/install" "$work/remove"
install -m 755 scripts/installer/postinstall "$work/install/postinstall"
install -m 755 scripts/installer/remove "$work/remove/postinstall"
# Always install in place, even if a copy of the driver exists somewhere else on this Mac.
pkgbuild --analyze --root "$work/driver" "$work/components.plist" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$work/components.plist"
pkgbuild --quiet --root "$work/driver" --component-plist "$work/components.plist" \
    --install-location /Library/Audio/Plug-Ins/HAL --scripts "$work/install" \
    --identifier "$identifier" --version "$version" ${installer[@]+"${installer[@]}"} \
    "$new/Contents/Resources/MacMeeterDriver.pkg"
pkgbuild --quiet --nopayload --scripts "$work/remove" --identifier "$identifier.remove" --version "$version" \
    ${installer[@]+"${installer[@]}"} "$new/Contents/Resources/RemoveMacMeeterDriver.pkg"

"${sign[@]}" --entitlements assets/MacMeeter.entitlements "$new"
codesign --verify --deep --strict "$new"

rm -rf "$app"
ditto "$new" "$app"
printf 'Built %s\nSigned by %s\n' "$app" "$([[ "$identity" == - ]] && echo 'nobody (ad hoc)' || echo "$identity")"
