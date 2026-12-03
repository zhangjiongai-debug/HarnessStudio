#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.build/app"
DIST="$ROOT/dist"
APP_NAME="HarnessStudio"
APP="$DIST/$APP_NAME.app"
PLUGIN_PATH="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins"
if [ ! -d "$PLUGIN_PATH" ]; then
    PLUGIN_PATH="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins"
fi

# Sparkle 2 is fetched into .build/ (gitignored) and embedded in the app.
. "$ROOT/scripts/sparkle.sh"
ensure_sparkle

rm -rf "$BUILD"
mkdir -p "$BUILD/module-cache" "$BUILD/tmp" "$DIST"
# Drop the previous app name so dist/ does not keep both.
rm -rf "$DIST/Agent Studio.app" "$DIST/Agent Studio.dmg" "$DIST/Harness Studio.app" "$DIST/Harness Studio.dmg"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

SOURCES=$(find "$ROOT/Sources" -name '*.swift' | sort)

for ARCH in arm64 x86_64; do
    echo "Building ${ARCH}…"
    TMPDIR="$BUILD/tmp" swiftc \
        -parse-as-library -swift-version 5 -O -whole-module-optimization \
        -module-name HarnessStudio \
        -module-cache-path "$BUILD/module-cache" \
        -plugin-path "$PLUGIN_PATH" \
        -target ${ARCH}-apple-macos14.0 \
        -framework SwiftUI -framework AppKit -framework Security -framework Sparkle \
        -F "$SPARKLE_ROOT" \
        -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
        $SOURCES -o "$BUILD/HarnessStudio-${ARCH}"
done

lipo -create "$BUILD/HarnessStudio-arm64" "$BUILD/HarnessStudio-x86_64" -output "$APP/Contents/MacOS/HarnessStudio"
chmod +x "$APP/Contents/MacOS/HarnessStudio"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Embed Sparkle (preserve symlinks). The app is ad-hoc signed; do not enable
# Hardened Runtime / Library Validation, or the system may refuse to load the framework.
mkdir -p "$APP/Contents/Frameworks"
rm -rf "$APP/Contents/Frameworks/Sparkle.framework"
cp -a "$SPARKLE_ROOT/Sparkle.framework" "$APP/Contents/Frameworks/"

xattr -cr "$APP" 2>/dev/null || true
codesign --force --sign - --timestamp=none "$APP/Contents/Frameworks/Sparkle.framework/Versions/Current" 2>/dev/null || true
codesign --force --sign - --timestamp=none --deep "$APP/Contents/Frameworks/Sparkle.framework"
codesign --force --deep --sign - --timestamp=none "$APP"
codesign --verify --deep --strict "$APP"

echo "Built: $APP"
file "$APP/Contents/MacOS/HarnessStudio"
du -sh "$APP"
