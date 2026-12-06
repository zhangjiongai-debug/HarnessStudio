#!/bin/bash
# Real-window check: closing the main window while it is in fullscreen must
# exit fullscreen before hiding (otherwise the fullscreen Space stays as a
# black screen). Compiles only the window policy/chrome plus the check host.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.build/fullscreen"
mkdir -p "$BUILD/tmp" "$BUILD/module-cache"
TMPDIR="$BUILD/tmp" swiftc -parse-as-library -swift-version 5 -Onone \
  -module-name FullScreenCloseCheck \
  -module-cache-path "$BUILD/module-cache" \
  -target "$(uname -m)-apple-macos14.0" -framework AppKit \
  "$ROOT/Sources/Core/MainWindowPolicy.swift" \
  "$ROOT/Sources/App/MainWindowChrome.swift" \
  "$ROOT/Tests/FullScreenCloseCheck.swift" \
  -o "$BUILD/FullScreenCloseCheck"
"$BUILD/FullScreenCloseCheck"
