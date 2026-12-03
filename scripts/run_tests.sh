#!/bin/bash
# Compiles Sources/Core + Tests/CoreTests.swift with swiftc and runs the test binary.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.build/tests"
mkdir -p "$BUILD/module-cache" "$BUILD/tmp"
SOURCES=$(find "$ROOT/Sources/Core" -name '*.swift' | sort)
echo "Compiling tests…"
TMPDIR="$BUILD/tmp" swiftc \
    -parse-as-library -swift-version 5 -Onone \
    -module-name HarnessStudioTests \
    -module-cache-path "$BUILD/module-cache" \
    -target "$(uname -m)-apple-macos14.0" \
    $SOURCES "$ROOT/Tests/CoreTests.swift" -o "$BUILD/CoreTests"
"$BUILD/CoreTests"
