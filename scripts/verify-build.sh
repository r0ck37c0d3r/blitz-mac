#!/bin/bash
# verify-build.sh — Build Blitz from source and compare against a released binary.
#
# Usage:
#   bash scripts/verify-build.sh [version-tag]
#
# Examples:
#   bash scripts/verify-build.sh v1.0.20
#   bash scripts/verify-build.sh          # compares against local .build/
#
# This script builds the app from source with ad-hoc signing, then compares
# the resulting binary checksums against the release checksums from GitHub.
# Since code signing and timestamps make full .app.zip reproducibility
# impractical, we compare the actual Mach-O executables and resource files.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

TAG="${1:-}"
# Downloads go to a temporary folder, removed on exit; the local checksums are kept.
VERIFY_DIR=$(mktemp -d)
trap 'rm -rf "${VERIFY_DIR:?}"' EXIT

echo "==> Building from source (release, ad-hoc signed)..."
swift build -c release
APPLE_SIGNING_IDENTITY="-" bash scripts/bundle.sh release 2>/dev/null

echo "==> Generating checksums from local build..."
LOCAL_CHECKSUMS="$ROOT_DIR/.build/verify-build-checksums.txt"

# Checksum the main executable
shasum -a 256 .build/Blitz.app/Contents/MacOS/Blitz > "$LOCAL_CHECKSUMS"

# Checksum all resource files (excluding code signature which varies by identity)
find .build/Blitz.app/Contents/Resources -type f -exec shasum -a 256 {} + >> "$LOCAL_CHECKSUMS" 2>/dev/null || true

echo ""
echo "==> Local build checksums:"
cat "$LOCAL_CHECKSUMS"

if [ -n "$TAG" ]; then
    echo ""
    echo "==> Downloading the $TAG release..."
    ASSET="Blitz.app.zip"
    BASE="https://github.com/r0ck37c0d3r/blitz-mac/releases/download/$TAG"
    if curl -fsSL "$BASE/$ASSET" -o "$VERIFY_DIR/$ASSET" && curl -fsSL "$BASE/SHA256SUMS.txt" -o "$VERIFY_DIR/SHA256SUMS.txt"; then
        (cd "$VERIFY_DIR" && shasum -a 256 -c SHA256SUMS.txt --ignore-missing)
        ditto -x -k "$VERIFY_DIR/$ASSET" "$VERIFY_DIR/release"

        echo ""
        echo "==> Comparing main executable..."
        LOCAL_EXEC=$(shasum -a 256 .build/Blitz.app/Contents/MacOS/Blitz | awk '{print $1}')
        RELEASE_EXEC=$(shasum -a 256 "$VERIFY_DIR/release/Blitz.app/Contents/MacOS/Blitz" | awk '{print $1}')
        if [ "$LOCAL_EXEC" = "$RELEASE_EXEC" ]; then
            echo "MATCH: Main executable checksum matches release."
        else
            echo "MISMATCH: Main executable differs from release."
            echo "  Local:   $LOCAL_EXEC"
            echo "  Release: $RELEASE_EXEC"
            echo ""
            echo "Expected unless this checkout is the tagged commit and the Xcode version"
            echo "matches the release runner's (see the workflow log); Swift also embeds"
            echo "some source paths, which differ between checkouts."
        fi
    else
        echo "Could not download $ASSET or SHA256SUMS.txt for $TAG."
    fi
fi

echo ""
echo "==> Checksums saved to: $LOCAL_CHECKSUMS"
echo ""
echo "To compare manually against a downloaded Blitz.app.zip:"
echo "  ditto -x -k Blitz.app.zip /tmp/blitz-release"
echo "  shasum -a 256 /tmp/blitz-release/Blitz.app/Contents/MacOS/Blitz"
echo "  # Compare against the checksum above"
