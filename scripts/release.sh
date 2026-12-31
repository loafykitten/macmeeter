#!/bin/bash
# Build a release, and publish it on GitHub.
#
#   scripts/release.sh             build and check it: .build/release-build/MacMeeter-<version>.zip
#   scripts/release.sh --publish   then tag this commit and make a GitHub release, with docs/releases/<version>.md
#
# It is signed by nobody, so people have to allow it themselves, as the README explains. To have Apple notarize it
# instead, which needs a paid developer account, set all of these:
#
# SIGN_IDENTITY       "Developer ID Application: …"
# INSTALLER_IDENTITY  "Developer ID Installer: …"
# NOTARY_PROFILE      a profile saved with: xcrun notarytool store-credentials
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "$1" >&2; exit 1; }

if [[ -n "${NOTARY_PROFILE-}" ]]; then
    [[ "${SIGN_IDENTITY-}" == "Developer ID Application:"* ]] || fail "Notarizing needs a Developer ID certificate."
    [[ "${INSTALLER_IDENTITY-}" == "Developer ID Installer:"* ]] || fail "Installers need one of their own."
else
    # A personal certificate would put its owner's name in every copy, and Gatekeeper refuses it all the same.
    SIGN_IDENTITY=- INSTALLER_IDENTITY=
fi
export SIGN_IDENTITY INSTALLER_IDENTITY

commit="$(git rev-parse HEAD)"
version="$(plutil -extract CFBundleShortVersionString raw assets/Info.plist)"
notes="docs/releases/$version.md"
[[ -z "$(git status --porcelain)" ]] || fail "Commit or stash your changes first."
if [[ "${1-}" == --publish ]]; then
    [[ -f "$notes" ]] || fail "Write $notes first."
    git fetch --quiet --tags origin main
    [[ "$commit" == "$(git rev-parse origin/main)" ]] || fail "Release what is on GitHub's main branch."
    ! git rev-parse --quiet --verify "refs/tags/v$version" >/dev/null || fail "v$version is out already."
fi

swift test
out="$PWD/.build/release-build"
rm -rf "$out"
scripts/build.sh "$out"
app="$out/MacMeeter.app"

if [[ -n "${NOTARY_PROFILE-}" ]]; then
    # The driver's installers are opened by themselves, so each needs a ticket of its own to work offline. That changes
    # the app, so sign it again.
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
fi

archive="$out/MacMeeter-$version.zip"
ditto -c -k --keepParent "$app" "$archive"

# Look inside what people will download, installers included.
check="$(mktemp -d)"
trap 'rm -rf "$check"' EXIT
ditto -x -k "$archive" "$check"
for package in "$check"/MacMeeter.app/Contents/Resources/*.pkg; do
    pkgutil --expand-full "$package" "$check/$(basename "$package" .pkg)"
done
codesign --verify --deep --strict "$check/MacMeeter.app"
if [[ "$SIGN_IDENTITY" == - ]]; then
    for bundle in "$check/MacMeeter.app" "$check/MacMeeterDriver/Payload/MacMeeter.driver"; do
        [[ "$(codesign --display --verbose=2 "$bundle" 2>&1)" == *Signature=adhoc* ]] || fail "$bundle is signed."
    done
fi
! LC_ALL=C grep -rqaF "$HOME" "$check" || fail "The release holds the path of your home folder."

(cd "$out" && shasum -a 256 "$(basename "$archive")" | tee "$archive.sha256")
[[ "${1-}" == --publish ]] || exit 0
[[ "$(git rev-parse HEAD)" == "$commit" && -z "$(git status --porcelain)" ]] || fail "The code changed during the build."
gh release create "v$version" "$archive" "$archive.sha256" --target "$commit" \
    --title "MacMeeter $version" --notes-file "$notes"
