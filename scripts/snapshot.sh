#!/bin/bash
# Renders offscreen UI snapshots to /tmp/harnessstudio-*.png (development check).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.build/snapshot"
mkdir -p "$BUILD/module-cache" "$BUILD/tmp"
PLUGIN_PATH="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins"
[ -d "$PLUGIN_PATH" ] || PLUGIN_PATH="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins"
SOURCES=$(find "$ROOT/Sources" -name '*.swift' ! -name 'HarnessStudioApp.swift' | sort)
TMPDIR="$BUILD/tmp" swiftc -parse-as-library -swift-version 5 -Onone -module-name HarnessStudioSnap \
    -module-cache-path "$BUILD/module-cache" -plugin-path "$PLUGIN_PATH" -target "$(uname -m)-apple-macos14.0" \
    -framework SwiftUI -framework AppKit -framework UserNotifications $SOURCES "$ROOT/Tests/SnapshotTests.swift" -o "$BUILD/SnapshotTests"
"$BUILD/SnapshotTests"
