#!/bin/bash
# Creates a proper macOS .app bundle from the SPM build.
# Signs with Developer ID so TCC grants persist across rebuilds.
set -e

CONFIG="${1:-release}"
# The executable stays "Blitz" in both builds; only the bundle name and id differ,
# so macOS treats the dev build as a separate app (own TCC grants, defaults, Dock entry).
EXECUTABLE_NAME="Blitz"
if [ "$CONFIG" = "debug" ]; then
    APP_NAME="Blitz Dev"
    BUNDLE_ID="com.blitz.macos.dev"
else
    APP_NAME="Blitz"
    BUNDLE_ID="com.blitz.macos"
fi
BUNDLE_DIR=".build/${APP_NAME}.app"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

# Load .env: KEY=VALUE lines (optional "export ", optional surrounding quotes, no
# expansion). A variable already set in the environment, even to "", wins.
if [ -f "$ROOT_DIR/.env" ]; then
    while IFS= read -r env_line || [ -n "$env_line" ]; do
        case "$env_line" in ''|'#'*) continue ;; esac
        env_line="${env_line#export }"
        env_key="${env_line%%=*}"
        [ "$env_key" != "$env_line" ] || continue
        case "$env_key" in ''|[0-9]*|*[!A-Za-z0-9_]*) continue ;; esac
        [ -z "${!env_key+set}" ] || continue
        env_value="${env_line#*=}"
        case "$env_value" in
            \"*\") env_value="${env_value#\"}"; env_value="${env_value%\"}" ;;
            \'*\') env_value="${env_value#\'}"; env_value="${env_value%\'}" ;;
        esac
        export "$env_key=$env_value"
    done < "$ROOT_DIR/.env"
    unset env_line env_key env_value
fi

SIGNING_IDENTITY="${APPLE_SIGNING_IDENTITY:-}"
ENTITLEMENTS="$ROOT_DIR/scripts/Entitlements.plist"
TIMESTAMP_MODE="${CODESIGN_TIMESTAMP:-auto}"
REQUIRE_SIGNED_RELEASE="${BLITZ_REQUIRE_SIGNED_RELEASE:-0}"

# License texts copied to Contents/Resources; a bundle without them must not be produced.
LICENSE_FILES=(NOTICE LICENSE)
# install.sh ships in Contents/Resources: the in-app updater runs it (see AutoUpdateService.swift).
for license_file in "${LICENSE_FILES[@]}" install.sh; do
    if [ ! -f "$ROOT_DIR/$license_file" ]; then
        echo "ERROR: $ROOT_DIR/$license_file is missing; it must ship in the app bundle."
        exit 1
    fi
done

if [ "$CONFIG" = "debug" ] && [ "$TIMESTAMP_MODE" = "auto" ]; then
    TIMESTAMP_MODE="none"
fi

if [ -z "$SIGNING_IDENTITY" ] && [ "$REQUIRE_SIGNED_RELEASE" = "1" ]; then
    echo "ERROR: APPLE_SIGNING_IDENTITY is required for production release builds." >&2
    exit 1
fi

if [ -z "$SIGNING_IDENTITY" ]; then
    SIGNING_IDENTITY="-"
    SIGNATURE_SUMMARY="Signature: ad-hoc (APPLE_SIGNING_IDENTITY not set); macOS may ask again for Screen Recording after each rebuild."
else
    SIGNATURE_SUMMARY="Signature: certificate from APPLE_SIGNING_IDENTITY; Screen Recording approval persists across rebuilds."
fi

# Read version from package.json
VERSION=$(sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$ROOT_DIR/package.json" | head -n 1)
if [ -z "$VERSION" ]; then
    echo "error: no \"version\" in $ROOT_DIR/package.json" >&2
    exit 1
fi
echo "Building $APP_NAME.app ($BUNDLE_ID) v$VERSION ($CONFIG)..."

# Repository this build comes from, written to Info.plist as BlitzSourceRepository.
# install.sh upgrades /Applications/Blitz.app in place only when this key matches.
SOURCE_REPOSITORY="r0ck37c0d3r/blitz-mac"

# Build
swift build -c "$CONFIG" --product Blitz
swift build -c "$CONFIG" --product blitz-macos-mcp

# Create .app structure
rm -rf "${BUNDLE_DIR:?}"
mkdir -p "$BUNDLE_DIR/Contents/MacOS"
mkdir -p "$BUNDLE_DIR/Contents/Resources"
mkdir -p "$BUNDLE_DIR/Contents/Helpers"

# Copy binary
cp ".build/${CONFIG}/${EXECUTABLE_NAME}" "$BUNDLE_DIR/Contents/MacOS/${EXECUTABLE_NAME}"

# Copy the standalone MCP helper that Codex launches directly over stdio.
HELPER_BINARY=".build/${CONFIG}/blitz-macos-mcp"
if [ -f "$HELPER_BINARY" ]; then
    cp "$HELPER_BINARY" "$BUNDLE_DIR/Contents/Helpers/blitz-macos-mcp"
    chmod 755 "$BUNDLE_DIR/Contents/Helpers/blitz-macos-mcp"
    echo "Copied blitz-macos-mcp helper into app bundle"
else
    echo "WARNING: blitz-macos-mcp helper was not built; MCP integration will be unavailable."
fi

# Generate app icon (.icns) from PNG
ICON_PNG="$ROOT_DIR/src/resources/blitz-icon.png"
ICON_ICNS="$BUNDLE_DIR/Contents/Resources/AppIcon.icns"
if [ -f "$ICON_PNG" ]; then
    if [ ! -f "$ICON_ICNS" ] || [ "$ICON_PNG" -nt "$ICON_ICNS" ]; then
        ICONSET_DIR=$(mktemp -d)/Blitz.iconset
        mkdir -p "$ICONSET_DIR"
        for size in 16 32 128 256 512; do
            sips -z $size $size "$ICON_PNG" --out "$ICONSET_DIR/icon_${size}x${size}.png" >/dev/null 2>&1
            double=$((size * 2))
            sips -z $double $double "$ICON_PNG" --out "$ICONSET_DIR/icon_${size}x${size}@2x.png" >/dev/null 2>&1
        done
        iconutil -c icns "$ICONSET_DIR" -o "$ICON_ICNS"
        rm -rf "$(dirname "$ICONSET_DIR")"
        echo "Generated AppIcon.icns"
    fi
fi

# Copy SPM resource bundles into Contents/Resources/ (standard macOS location).
# NOTE: SPM's generated Bundle.module uses bundleURL (= .app root) which won't find
# bundles here. We use a custom Bundle.appResources accessor instead — see AppBundle.swift.
for bundle_dir in .build/${CONFIG}/*.bundle; do
    if [ -d "$bundle_dir" ]; then
        cp -R "$bundle_dir" "$BUNDLE_DIR/Contents/Resources/"
        echo "Copied $(basename "$bundle_dir") to Contents/Resources/"
    fi
done

# Embed Claude skills in .app bundle
SKILLS_SRC="$ROOT_DIR/src/resources/skills"
SKILLS_DST="$BUNDLE_DIR/Contents/Resources/claude-skills"
if [ -d "$SKILLS_SRC" ]; then
    rm -rf "$SKILLS_DST"
    cp -R "$SKILLS_SRC" "$SKILLS_DST"
    echo "Embedded Claude skills in .app bundle"
fi

# Embed the setup script and its fb-idb requirements file; install.sh runs
# Contents/Resources/setup/setup.sh after installing or updating the app.
SETUP_SRC="$ROOT_DIR/scripts/setup"
SETUP_DST="$BUNDLE_DIR/Contents/Resources/setup"
rm -rf "${SETUP_DST:?}"
mkdir -p "$SETUP_DST"
for file in "$SETUP_SRC"/*; do
    [ -f "$file" ] || continue
    cp "$file" "$SETUP_DST/"
done
chmod 755 "$SETUP_DST/setup.sh"
chmod 644 "$SETUP_DST/fb-idb-requirements.txt"
echo "Embedded the setup script in .app bundle"

# Compatibility shim. The install.sh inside an installed app is what updates it,
# and the install.sh of fork releases made before the setup script moved (built
# from 1bfde2e up to the first release with Contents/Resources/setup) runs the
# NEW app's Contents/Resources/pkg-scripts/postinstall --no-launch. Drop this
# once no such release is in use; if none was ever published, it can go now.
LEGACY_DST="$BUNDLE_DIR/Contents/Resources/pkg-scripts"
rm -rf "${LEGACY_DST:?}"
mkdir -p "$LEGACY_DST"
cat > "$LEGACY_DST/postinstall" <<'SHIM'
#!/bin/bash
# Runs ../setup/setup.sh for the install.sh of older Blitz releases (see scripts/bundle.sh).
exec /bin/bash "$(cd "$(dirname "$0")/../setup" && pwd -P)/setup.sh" "$@"
SHIM
chmod 755 "$LEGACY_DST/postinstall"

# Ship the license texts (Blitz's Apache-2.0 LICENSE and NOTICE)
for license_file in "${LICENSE_FILES[@]}"; do
    cp "$ROOT_DIR/$license_file" "$BUNDLE_DIR/Contents/Resources/$license_file"
done
echo "Copied ${LICENSE_FILES[*]} to Contents/Resources/"

# The installer, run by the in-app updater
cp "$ROOT_DIR/install.sh" "$BUNDLE_DIR/Contents/Resources/install.sh"
chmod 755 "$BUNDLE_DIR/Contents/Resources/install.sh"
echo "Copied install.sh to Contents/Resources/"

# Write Info.plist with correct version
cat > "$BUNDLE_DIR/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>$EXECUTABLE_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleVersion</key>
    <string>$VERSION</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>BlitzSourceRepository</key>
    <string>$SOURCE_REPOSITORY</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Blitz needs screen recording access to capture the iOS Simulator display.</string>
</dict>
</plist>
PLIST

# Remove stale codesign temp files from previous failed signing attempts
find "$BUNDLE_DIR" -name "*.cstemp" -delete 2>/dev/null || true

codesign_bundle_path() {
    local target="$1"

    if [ "$SIGNING_IDENTITY" = "-" ]; then
        codesign --force --sign - --entitlements "$ENTITLEMENTS" "$target"
        return
    fi

    if [ "$TIMESTAMP_MODE" = "none" ]; then
        codesign --force --options runtime --timestamp=none \
            --sign "$SIGNING_IDENTITY" \
            --entitlements "$ENTITLEMENTS" \
            "$target"
        return
    fi

    if ! codesign --force --options runtime --timestamp \
        --sign "$SIGNING_IDENTITY" \
        --entitlements "$ENTITLEMENTS" \
        "$target" 2>/dev/null; then
        codesign --force --options runtime --timestamp=none \
            --sign "$SIGNING_IDENTITY" \
            --entitlements "$ENTITLEMENTS" \
            "$target"
    fi
}

# Sign nested native binaries first (inside-out — also required for ad-hoc CI bundle verification)
echo "Signing native dependencies..."
find "$BUNDLE_DIR/Contents/Resources" -type f \( -name "*.node" -o -name "*.dylib" \) 2>/dev/null | while read -r f; do
    codesign_bundle_path "$f" 2>/dev/null || true
    echo "  Signed: $f"
done
if [ -f "$BUNDLE_DIR/Contents/Helpers/blitz-macos-mcp" ]; then
    codesign_bundle_path "$BUNDLE_DIR/Contents/Helpers/blitz-macos-mcp"
    echo "  Signed: $BUNDLE_DIR/Contents/Helpers/blitz-macos-mcp"
fi

# Sign the .app bundle (must be after nested signing)
if [ "$SIGNING_IDENTITY" != "-" ] && [ "$TIMESTAMP_MODE" = "auto" ]; then
    if ! codesign --force --options runtime --timestamp \
        --sign "$SIGNING_IDENTITY" \
        --entitlements "$ENTITLEMENTS" \
        "$BUNDLE_DIR" &>/dev/null; then
        echo "Timestamp server unavailable, signing without timestamp..."
        codesign --force --options runtime --timestamp=none \
            --sign "$SIGNING_IDENTITY" \
            --entitlements "$ENTITLEMENTS" \
            "$BUNDLE_DIR"
    fi
else
    codesign_bundle_path "$BUNDLE_DIR"
fi

echo ""
echo "Built: $BUNDLE_DIR ($BUNDLE_ID, v$VERSION)"
echo "$SIGNATURE_SUMMARY"
echo "Launch with: open \"$BUNDLE_DIR\""
