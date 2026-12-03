#!/bin/bash
# Publish a HarnessStudio update:
#   ./scripts/release.sh           # bump the patch version (0.1.0 -> 0.1.1)
#   ./scripts/release.sh 1.0.0     # set that marketing version
#
# Steps: bump Info.plist, build the universal app and DMG, sign the DMG with
# the Sparkle key in your Keychain, write appcast.xml, and create a GitHub
# Release with both files. The feed URL is:
#   https://github.com/zhangjiongai-debug/HarnessStudio/releases/latest/download/appcast.xml
# appcast.xml is uploaded as a release asset and is not committed (master
# requires a pull request).

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/sparkle.sh"
ensure_sparkle

cd "$ROOT"
PLIST="$ROOT/Resources/Info.plist"
if [ ! -d "$ROOT/.git" ]; then
    echo "Not a git repository." >&2
    exit 1
fi
if ! git diff --quiet || ! git diff --cached --quiet; then
    echo "Working tree is not clean. Commit or stash first." >&2
    exit 1
fi
if ! command -v gh >/dev/null; then
    echo "gh is required to create the GitHub Release." >&2
    exit 1
fi
if ! gh auth status >/dev/null 2>&1; then
    echo "gh is not logged in." >&2
    exit 1
fi

current="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
if [ -n "${1:-}" ]; then
    version="$1"
else
    IFS=. read -r major minor patch <<<"$current"
    patch="${patch:-0}"
    version="${major}.${minor}.$((patch + 1))"
fi

if [ "$version" = "$current" ]; then
    new_build="$build"
    echo "Publishing existing $version ($new_build) without bumping Info.plist"
else
    new_build=$((build + 1))
    echo "Version $current ($build) → $version ($new_build)"
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$PLIST"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $new_build" "$PLIST"
fi

# Keep the public key in Info.plist in sync with the Keychain key.
pub="$(sparkle_ensure_keys)"
if [ -z "$pub" ]; then
    echo "Could not read the Sparkle public key. Run: $SPARKLE_ROOT/bin/generate_keys --account $SPARKLE_ACCOUNT" >&2
    exit 1
fi
if /usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$PLIST" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $pub" "$PLIST"
else
    /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $pub" "$PLIST"
fi
if /usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$PLIST" >/dev/null 2>&1; then
    /usr/libexec/PlistBuddy -c "Set :SUFeedURL $FEED_URL" "$PLIST"
else
    /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $FEED_URL" "$PLIST"
fi

if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git add "$PLIST"
    if ! git diff --cached --quiet; then
        git commit -m "Release $version"
        echo "Created a local commit for the version bump. If master requires a pull request, open one for this commit; the GitHub Release itself is created from a tag."
    fi
fi

"$ROOT/scripts/build_app.sh"
"$ROOT/scripts/create_dmg.sh"

DMG="$ROOT/dist/HarnessStudio.dmg"
APPCAST="$ROOT/dist/appcast.xml"
sig_out="$("$SPARKLE_ROOT/bin/sign_update" --account "$SPARKLE_ACCOUNT" "$DMG")"
# sign_update prints: sparkle:edSignature="..." length="..."
echo "sign_update: $sig_out"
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
      <sparkle:version>$new_build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <enclosure url="$enclosure_url" length="$length" type="application/octet-stream" sparkle:edSignature="$ed_sig"/>
    </item>
  </channel>
</rss>
XML

git tag -f "v$version"
# Tag push may also need approval. Ignore failure; gh release can create the tag.
git push origin "v$version" || true

notes="HarnessStudio $version

ad-hoc 签名。第一次打开若被拦截，请在 Finder 中右键应用 →「打开」。"
gh release create "v$version" \
    --title "HarnessStudio $version" \
    --notes "$notes" \
    --target "$(git rev-parse HEAD)" \
    "$DMG" \
    "$APPCAST"

echo ""
echo "Released: https://github.com/zhangjiongai-debug/HarnessStudio/releases/tag/v$version"
echo "Appcast:  $FEED_URL"
