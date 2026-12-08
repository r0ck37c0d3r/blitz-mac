#!/bin/bash
# Checks a release bundle built by scripts/bundle.sh before it is zipped and
# published: bundle id, version, source marker, executables, architecture and
# signature, and the bundled App Store review agent. Used by .github/workflows/build.yml and release.yml.
#
# Usage: bash scripts/check-release-bundle.sh <path/to/Blitz.app> <arm64|x86_64> [expected-version]
set -euo pipefail

APP="${1:?usage: check-release-bundle.sh <app> <arch> [version]}"
ARCH="${2:?usage: check-release-bundle.sh <app> <arch> [version]}"
WANT_VERSION="${3:-}"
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

for exe in Contents/MacOS/Blitz Contents/Helpers/blitz-macos-mcp Contents/Resources/pkg-scripts/postinstall; do
    [ -x "$APP/$exe" ] || fail "$exe missing or not executable"
done
for exe in Contents/MacOS/Blitz Contents/Helpers/blitz-macos-mcp; do
    archs="$(lipo -archs "$APP/$exe")"
    [ "$archs" = "$ARCH" ] || fail "$exe is built for '$archs', want $ARCH"
done

REVIEW_AGENT="Contents/Resources/Blitz_Blitz.bundle/Contents/Resources/app-store-review-agent/agents/reviewer.md"
[ -s "$APP/$REVIEW_AGENT" ] || fail "$REVIEW_AGENT missing or empty"

codesign --verify --deep --strict "$APP" || fail "codesign verification failed"
SIGNATURE="$(codesign -dv "$APP" 2>&1 || true)"
grep -q '^Signature=adhoc' <<< "$SIGNATURE" || fail "expected an ad-hoc signature"

echo "OK: $APP (com.blitz.macos $VERSION, $ARCH, ad-hoc signed)"
