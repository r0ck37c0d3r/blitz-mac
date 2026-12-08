#!/bin/bash
# Checks a release bundle built by scripts/bundle.sh before it is zipped and
# published: bundle id, version, source marker, executables, architecture (arm64
# only) and signature, the installer and setup files the updater runs, and the bundled
# App Store review agent. Used by .github/workflows/build.yml and release.yml.
#
# Usage: bash scripts/check-release-bundle.sh <path/to/Blitz.app> [expected-version]
set -euo pipefail

APP="${1:?usage: check-release-bundle.sh <app> [version]}"
WANT_VERSION="${2:-}"
PLIST="$APP/Contents/Info.plist"

fail() { echo "check-release-bundle: $*" >&2; exit 1; }
plist_value() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null || true; }

[ -f "$PLIST" ] || fail "$PLIST not found"
[ "$(plist_value CFBundleIdentifier)" = "com.blitz.macos" ] || fail "bundle id is '$(plist_value CFBundleIdentifier)', want com.blitz.macos"
[ "$(plist_value BlitzSourceRepository)" = "r0ck37c0d3r/blitz-mac" ] || fail "BlitzSourceRepository is '$(plist_value BlitzSourceRepository)'"
VERSION="$(plist_value CFBundleShortVersionString)"
[ -n "$VERSION" ] || fail "no CFBundleShortVersionString"
if [ -n "$WANT_VERSION" ] && [ "$VERSION" != "$WANT_VERSION" ]; then
    fail "bundle version is $VERSION, want $WANT_VERSION"
fi

# pkg-scripts/postinstall is the shim older releases' install.sh runs (see bundle.sh).
for exe in Contents/MacOS/Blitz Contents/Helpers/blitz-macos-mcp Contents/Resources/setup/setup.sh \
    Contents/Resources/pkg-scripts/postinstall Contents/Resources/install.sh; do
    [ -x "$APP/$exe" ] || fail "$exe missing or not executable"
done
grep -q 'setup/setup.sh' "$APP/Contents/Resources/pkg-scripts/postinstall" \
    || fail "Contents/Resources/pkg-scripts/postinstall does not run setup/setup.sh"
REQUIREMENTS="Contents/Resources/setup/fb-idb-requirements.txt"
grep -q -- '--hash=sha256:' "$APP/$REQUIREMENTS" 2>/dev/null || fail "$REQUIREMENTS missing or without hashes"
for exe in Contents/MacOS/Blitz Contents/Helpers/blitz-macos-mcp; do
    archs="$(lipo -archs "$APP/$exe")"
    [ "$archs" = "arm64" ] || fail "$exe is built for '$archs', want arm64"
done

# SwiftPM writes the resource bundle with a Contents/Resources layout (Swift 6.4)
# or flat (older toolchains); Bundle.appResources reads either.
RESOURCE_BUNDLE="Contents/Resources/Blitz_Blitz.bundle"
REVIEWER="app-store-review-agent/agents/reviewer.md"
if [ -s "$APP/$RESOURCE_BUNDLE/Contents/Resources/$REVIEWER" ] || [ -s "$APP/$RESOURCE_BUNDLE/$REVIEWER" ]; then
    :
else
    fail "$REVIEWER missing or empty in $RESOURCE_BUNDLE (looked in Contents/Resources/ and at the top)"
fi

codesign --verify --deep --strict "$APP" || fail "codesign verification failed"
SIGNATURE="$(codesign -dv "$APP" 2>&1 || true)"
grep -q '^Signature=adhoc' <<< "$SIGNATURE" || fail "expected an ad-hoc signature"

echo "OK: $APP (com.blitz.macos $VERSION, arm64, ad-hoc signed)"
