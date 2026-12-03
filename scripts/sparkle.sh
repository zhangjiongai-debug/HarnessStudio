# Shared Sparkle 2 helpers. Sourced by build_app.sh and the CI signing script.
# The framework and tools live in .build/ and are not committed.
# The EdDSA private key lives only in the GitHub Actions secret SPARKLE_PRIVATE_KEY.

SPARKLE_VERSION="${SPARKLE_VERSION:-2.10.1}"
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
SPARKLE_ROOT="${SPARKLE_ROOT:-$ROOT/.build/Sparkle-dist}"
FEED_URL="${FEED_URL:-https://github.com/zhangjiongai-debug/HarnessStudio/releases/latest/download/appcast.xml}"

ensure_sparkle() {
    if [ -x "$SPARKLE_ROOT/bin/generate_keys" ] && [ -d "$SPARKLE_ROOT/Sparkle.framework" ]; then
        return 0
    fi
    local archive="$ROOT/.build/Sparkle-${SPARKLE_VERSION}.tar.xz"
    mkdir -p "$ROOT/.build"
    if [ ! -f "$archive" ]; then
        echo "Downloading Sparkle ${SPARKLE_VERSION}…"
        curl -L --fail -o "$archive" "$SPARKLE_URL"
    fi
    rm -rf "$SPARKLE_ROOT"
    mkdir -p "$SPARKLE_ROOT"
    tar xf "$archive" -C "$SPARKLE_ROOT"
    if [ ! -d "$SPARKLE_ROOT/Sparkle.framework" ]; then
        echo "Sparkle.framework missing after extract" >&2
        return 1
    fi
}
