#!/bin/bash
# Sign dist/HarnessStudio.dmg with the SPARKLE_PRIVATE_KEY secret and write
# dist/appcast.xml. Intended for GitHub Actions, not a developer machine.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/sparkle.sh"
ensure_sparkle

if [ -z "${SPARKLE_PRIVATE_KEY:-}" ]; then
    echo "SPARKLE_PRIVATE_KEY is not set." >&2
    exit 1
fi

DMG="$ROOT/dist/HarnessStudio.dmg"
APP="$ROOT/dist/HarnessStudio.app"
APPCAST="$ROOT/dist/appcast.xml"
if [ ! -f "$DMG" ] || [ ! -d "$APP" ]; then
    echo "Build the app and DMG first." >&2
    exit 1
fi

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"

# Read the key from the environment via stdin so it is never argv or a log line.
# Disable xtrace while the key is in the pipe.
set +x
sig_out="$(printf '%s\n' "$SPARKLE_PRIVATE_KEY" | "$SPARKLE_ROOT/bin/sign_update" --ed-key-file - "$DMG")"
unset SPARKLE_PRIVATE_KEY

ed_sig="$(printf '%s\n' "$sig_out" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')"
length="$(printf '%s\n' "$sig_out" | sed -n 's/.*length="\([^"]*\)".*/\1/p')"
if [ -z "$ed_sig" ] || [ -z "$length" ]; then
    echo "Failed to parse sign_update output." >&2
    exit 1
fi

enclosure_url="https://github.com/zhangjiongai-debug/HarnessStudio/releases/download/v${version}/HarnessStudio.dmg"
pub_date="$(date -u +"%a, %d %b %Y %H:%M:%S +0000")"
cat > "$APPCAST" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>HarnessStudio</title>
    <language>zh</language>
    <item>
      <title>HarnessStudio $version</title>
      <pubDate>$pub_date</pubDate>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <enclosure url="$enclosure_url" length="$length" type="application/octet-stream" sparkle:edSignature="$ed_sig"/>
    </item>
  </channel>
</rss>
XML

echo "Wrote $APPCAST for $version ($build), length=$length"
