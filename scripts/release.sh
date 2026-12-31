#!/bin/bash
# Build, sign, notarize and package a release. Needs a paid Apple Developer account.
#
# SIGN_IDENTITY       "Developer ID Application: …"
# INSTALLER_IDENTITY  "Developer ID Installer: …"
# NOTARY_PROFILE      a profile saved with: xcrun notarytool store-credentials
set -euo pipefail
cd "$(dirname "$0")/.."

: "${SIGN_IDENTITY:?Set SIGN_IDENTITY to a Developer ID Application certificate}"
: "${INSTALLER_IDENTITY:?Set INSTALLER_IDENTITY to a Developer ID Installer certificate}"
: "${NOTARY_PROFILE:?Set NOTARY_PROFILE to a notarytool keychain profile}"
[[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]] || { echo "Releases need a Developer ID certificate." >&2; exit 1; }
[[ "$INSTALLER_IDENTITY" == "Developer ID Installer:"* ]] || { echo "Installers need one of their own." >&2; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "Commit or stash your changes first." >&2; exit 1; }

swift test
out="$PWD/.build/release-build"
rm -rf "$out"
export SIGN_IDENTITY INSTALLER_IDENTITY
scripts/build.sh "$out"
app="$out/MacMeeter.app"
version="$(plutil -extract CFBundleShortVersionString raw assets/Info.plist)"

# The driver's installers are opened by themselves, so each needs a ticket of its own to work offline. That changes the
# app, so sign it again.
for package in "$app"/Contents/Resources/*.pkg; do
    xcrun notarytool submit "$package" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$package"
    spctl --assess --type install --verbose "$package"
done
codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" \
    --entitlements assets/MacMeeter.entitlements "$app"
codesign --verify --deep --strict "$app"

ditto -c -k --keepParent "$app" "$out/notarize.zip"
xcrun notarytool submit "$out/notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$app"
rm "$out/notarize.zip"
spctl --assess --type execute --verbose "$app"

archive="$out/MacMeeter-$version.zip"
ditto -c -k --keepParent "$app" "$archive"
shasum -a 256 "$archive"
