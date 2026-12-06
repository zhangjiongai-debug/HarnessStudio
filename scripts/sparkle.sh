# Shared Sparkle 2 helpers. Sourced by build_app.sh and the CI signing script.
# The framework and tools live in .build/ and are not committed.
# The EdDSA private key lives only in the GitHub Actions secret SPARKLE_PRIVATE_KEY.

SPARKLE_VERSION="${SPARKLE_VERSION:-2.10.1}"
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
if [ "$SPARKLE_VERSION" = "2.10.1" ]; then
    SPARKLE_SHA256="${SPARKLE_SHA256:-1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27}"
fi
SPARKLE_ROOT="${SPARKLE_ROOT:-$ROOT/.build/Sparkle-dist}"
FEED_URL="${FEED_URL:-https://github.com/zhangjiongai-debug/HarnessStudio/releases/latest/download/appcast.xml}"

verify_sparkle_archive() {
    local file="$1"
    [ -s "$file" ] || return 1
    if [ -n "${SPARKLE_SHA256:-}" ]; then
        local actual
        actual="$(shasum -a 256 "$file" | awk '{print $1}')"
        if [ "$actual" != "$SPARKLE_SHA256" ]; then
            echo "Sparkle SHA-256 mismatch: expected $SPARKLE_SHA256, got $actual" >&2
            return 1
        fi
        return 0
    fi
    tar tf "$file" >/dev/null 2>&1
}

download_sparkle_archive() {
    local dest="$1"
    local tmp="${dest}.tmp.$$"
    local attempt=1
    local max_attempts=5
    local delay=3
    while [ "$attempt" -le "$max_attempts" ]; do
        rm -f "$tmp"
        echo "Downloading Sparkle ${SPARKLE_VERSION} (attempt ${attempt}/${max_attempts})…"
        if curl -fL --connect-timeout 15 --max-time 180 --retry 2 --retry-delay 2 -o "$tmp" "$SPARKLE_URL" && verify_sparkle_archive "$tmp"; then
            mv -f "$tmp" "$dest"
            return 0
        fi
        rm -f "$tmp"
        if [ "$attempt" -lt "$max_attempts" ]; then
            echo "Sparkle download attempt ${attempt} failed; retrying in ${delay}s…" >&2
            sleep "$delay"
            delay=$((delay * 2))
        fi
        attempt=$((attempt + 1))
    done
    echo "Failed to download Sparkle ${SPARKLE_VERSION} after ${max_attempts} attempts." >&2
    return 1
}

ensure_sparkle() {
    if [ -x "$SPARKLE_ROOT/bin/generate_keys" ] && [ -d "$SPARKLE_ROOT/Sparkle.framework" ]; then
        return 0
    fi
    local archive="$ROOT/.build/Sparkle-${SPARKLE_VERSION}.tar.xz"
    mkdir -p "$ROOT/.build"
    if ! verify_sparkle_archive "$archive"; then
        rm -f "$archive"
        download_sparkle_archive "$archive"
    fi
    rm -rf "$SPARKLE_ROOT"
    mkdir -p "$SPARKLE_ROOT"
    tar xf "$archive" -C "$SPARKLE_ROOT"
    if [ ! -d "$SPARKLE_ROOT/Sparkle.framework" ]; then
        echo "Sparkle.framework missing after extract" >&2
        return 1
    fi
}
