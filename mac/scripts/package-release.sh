#!/bin/bash
# Builds a Developer ID signed, notarised and stapled disk image: build/Mixdeck-<version>.dmg
# The app carries the audio driver and installs it on first launch (admin password prompt).
#
#   scripts/package-release.sh                 build, sign, notarise and staple
#   scripts/package-release.sh --no-notarize   build and sign only (for checking)
#   VERSION=0.3.0 BUILD_NUMBER=12 scripts/...  stamp a version into the built app (the release workflow does this)
#
# Needs a "Developer ID Application" certificate in the keychain, and for notarisation either
#   an App Store Connect API key (as for SwarfGRBL): NOTARY_KEY_PATH (.p8), NOTARY_KEY_ID, NOTARY_ISSUER_ID
#   or a keychain profile: xcrun notarytool store-credentials mixdeck-notary ...
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE"

NOTARY_PROFILE="${NOTARY_PROFILE:-mixdeck-notary}"
NOTARIZE=1
[ "${1:-}" = "--no-notarize" ] && NOTARIZE=0

SIGN_ID="${APP_SIGN_ID:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | head -1)}"
[ -n "$SIGN_ID" ] || { echo "No 'Developer ID Application' certificate found in the keychain."; exit 1; }
VERSION="${VERSION:-$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' App/Info.plist)}"
echo "Signing as: $SIGN_ID"
echo "Version:    $VERSION"

if [ "$NOTARIZE" -eq 1 ]; then
    if [ -n "${NOTARY_KEY_PATH:-}" ]; then
        : "${NOTARY_KEY_ID:?set NOTARY_KEY_ID}" "${NOTARY_ISSUER_ID:?set NOTARY_ISSUER_ID}"
        NOTARY_AUTH=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
    else
        NOTARY_AUTH=(--keychain-profile "$NOTARY_PROFILE")
    fi
fi
notarize() { xcrun notarytool submit "$1" "${NOTARY_AUTH[@]}" --wait --timeout 30m; }

# --- Build (ad-hoc signed; re-signed below) ----------------------------------------
scripts/build-app.sh
STAGE="$HERE/build/release"
rm -rf "$STAGE"
mkdir -p "$STAGE/dmg"
APP="$STAGE/dmg/Mixdeck.app"
ditto build/Mixdeck.app "$APP"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
[ -n "${BUILD_NUMBER:-}" ] && /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"

# --- Sign inside-out: the driver, then the app (hardened runtime, secure timestamp) --
codesign --force --timestamp --options runtime --sign "$SIGN_ID" "$APP/Contents/PlugIns/MixdeckDriver.driver"
codesign --force --timestamp --options runtime --entitlements App/Mixdeck.entitlements --sign "$SIGN_ID" "$APP"
codesign --verify --strict --deep --verbose=2 "$APP"

# --- Notarise and staple the app, so it opens offline once copied out of the DMG -----
if [ "$NOTARIZE" -eq 1 ]; then
    ditto -c -k --keepParent "$APP" "$STAGE/Mixdeck.zip"
    notarize "$STAGE/Mixdeck.zip"
    xcrun stapler staple "$APP"
    rm "$STAGE/Mixdeck.zip"
fi

# --- Disk image: the app and an Applications shortcut to drag it onto ----------------
ln -s /Applications "$STAGE/dmg/Applications"
DMG="$HERE/build/Mixdeck-$VERSION.dmg"
rm -f "$DMG"
hdiutil create -quiet -volname "Mixdeck $VERSION" -srcfolder "$STAGE/dmg" -fs HFS+ -format UDZO "$DMG"
codesign --force --timestamp --sign "$SIGN_ID" "$DMG"

if [ "$NOTARIZE" -eq 1 ]; then
    notarize "$DMG"
    xcrun stapler staple "$DMG"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
    spctl --assess --type execute --verbose=2 "$APP"
else
    echo "Skipped notarisation (--no-notarize)."
fi
echo "built $DMG"
