#!/bin/bash
# Code-sign dist/HarnessStudio.app, inside out.
#
#   CODESIGN_IDENTITY  SHA-1 hash (or name) of the signing identity. Unset = ad-hoc.
#   CODESIGN_KEYCHAIN  keychain that holds the identity (optional).
#
# With an identity the app gets a *stable designated requirement*
#   identifier "com.harnessstudio.app" and certificate leaf = H"<sha1>"
# so the Keychain "always allow" for the API key survives every update.
# Hardened Runtime is intentionally NOT enabled: library validation needs a
# Team ID, which a self-signed certificate does not have, and would stop Sparkle loading.
set -euo pipefail

APP="${1:?usage: sign_app.sh path/to/HarnessStudio.app}"
BUNDLE_ID="com.harnessstudio.app"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
IDENT="${CODESIGN_IDENTITY:--}"
KC_ARGS=()
if [ -n "${CODESIGN_KEYCHAIN:-}" ]; then KC_ARGS=(--keychain "$CODESIGN_KEYCHAIN"); fi

xattr -cr "$APP" 2>/dev/null || true

sign() { codesign --force --sign "$IDENT" ${KC_ARGS[@]+"${KC_ARGS[@]}"} --timestamp=none "$@"; }

# Sparkle's nested code first (XPC services, Autoupdate, Updater.app), then the framework.
if [ -d "$SPARKLE" ]; then
    B="$SPARKLE/Versions/B"
    for xpc in "$B"/XPCServices/*.xpc; do
        [ -e "$xpc" ] && sign --preserve-metadata=entitlements "$xpc"
    done
    [ -e "$B/Autoupdate" ] && sign "$B/Autoupdate"
    [ -e "$B/Updater.app" ] && sign "$B/Updater.app"
    sign "$SPARKLE"
fi

if [ "$IDENT" = "-" ]; then
    sign "$APP"
else
    sign -r="designated => identifier \"$BUNDLE_ID\" and certificate leaf = H\"$(printf '%s' "$IDENT" | tr 'A-F' 'a-f')\"" "$APP"
fi
codesign --verify --deep --strict "$APP"
echo "Signed $APP with identity: ${IDENT}"
codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated => /designated requirement: /p'
