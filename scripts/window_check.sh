#!/bin/bash
# Real-window check: builds Tests/WindowHost.swift against the production UI sources and runs it as a
# real app (isolated temp data). Writes /tmp/harnessstudio-real-{shown,hidden,reshown}.png and prints
# every visible sidebar-toggle control. Development check only; never touches the installed app.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.build/windowhost"
mkdir -p "$BUILD/module-cache" "$BUILD/tmp"
PLUGIN_PATH="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins"
[ -d "$PLUGIN_PATH" ] || PLUGIN_PATH="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins"
SOURCES=$(find "$ROOT/Sources" -name '*.swift' ! -name 'HarnessStudioApp.swift' | sort)
TMPDIR="$BUILD/tmp" swiftc -parse-as-library -swift-version 5 -Onone -module-name HarnessStudioHost \
    -module-cache-path "$BUILD/module-cache" -plugin-path "$PLUGIN_PATH" -target "$(uname -m)-apple-macos14.0" \
    -framework SwiftUI -framework AppKit -framework UserNotifications $SOURCES "$ROOT/Tests/WindowHost.swift" -o "$BUILD/WindowHost"
"$BUILD/WindowHost"
