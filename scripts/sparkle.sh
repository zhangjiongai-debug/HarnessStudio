# Shared Sparkle 2 helpers. Sourced by build_app.sh and release.sh.
# The framework and tools live in .build/ and are not committed.

SPARKLE_VERSION="${SPARKLE_VERSION:-2.10.1}"
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
SPARKLE_ROOT="${SPARKLE_ROOT:-$ROOT/.build/Sparkle-dist}"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-com.harnessstudio.app}"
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

sparkle_public_key() {
    ensure_sparkle
    "$SPARKLE_ROOT/bin/generate_keys" --account "$SPARKLE_ACCOUNT" -p 2>/dev/null
}

# Create the key only if none exists. Prints the public key.
sparkle_ensure_keys() {
    ensure_sparkle
    local pub
    pub="$("$SPARKLE_ROOT/bin/generate_keys" --account "$SPARKLE_ACCOUNT" -p 2>/dev/null || true)"
    if [ -n "${pub:-}" ]; then
        printf '%s\n' "$pub"
        return 0
    fi
    echo "Generating a new Sparkle EdDSA key pair (private key stays in the login Keychain, account $SPARKLE_ACCOUNT)…" >&2
    # First run prints Info.plist hints; grab the public key line after creation.
    "$SPARKLE_ROOT/bin/generate_keys" --account "$SPARKLE_ACCOUNT" >&2
    "$SPARKLE_ROOT/bin/generate_keys" --account "$SPARKLE_ACCOUNT" -p
}
