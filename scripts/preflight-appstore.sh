#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

APP="build/Poise-AppStore.app"

./build.sh appstore

test -d "$APP"
test ! -e "$APP/Contents/Resources/DiscogsEffNet.mlmodelc"
test ! -e "$APP/Contents/Resources/discogs_styles.txt"
test ! -e "$APP/Contents/Resources/MixFixer_ced_mini_44k.mlmodelc"
test ! -e "$APP/Contents/Resources/MixFixer_ced_tiny_44k.mlmodelc"

codesign --verify --deep --strict "$APP"

ENTITLEMENTS=$(codesign -d --entitlements - "$APP" 2>/dev/null)
[[ "$ENTITLEMENTS" == *"com.apple.security.app-sandbox"* ]]
[[ "$ENTITLEMENTS" == *"com.apple.security.network.client"* ]]
[[ "$ENTITLEMENTS" == *"com.apple.security.device.audio-input"* ]]
[[ "$ENTITLEMENTS" == *"com.apple.security.automation.apple-events"* ]]
[[ "$ENTITLEMENTS" != *"com.apple.security.get-task-allow"* ]]

# Guideline 2.4.5(i): ship only entitlements with matching functionality. Build 3 was
# rejected for carrying network.server with no reachable feature behind it. Both of these
# belong to the Spotify OAuth pre-fetch path, which is compiled out with `#if !APP_STORE`.
[[ "$ENTITLEMENTS" != *"com.apple.security.network.server"* ]]
[[ "$ENTITLEMENTS" != *"keychain-access-groups"* ]]

BIN="$APP/Contents/MacOS/Poise-AppStore"

# The OAuth loopback listener must leave no trace in the binary.
if hits=$(strings "$BIN" | grep -E "38123|api\.spotify\.com|SpotifyOAuthServer" || true) && [[ -n "$hits" ]]; then
    echo "PREFLIGHT FAIL: Spotify OAuth traces found in $BIN:" >&2
    echo "$hits" | head -n 20 >&2
    exit 1
fi

# Guideline 2.5.1 / ITMS-90338 (ANE-2 / E2E-1): fail on ANY private IOReport or dev-only
# telemetry / Mix-Fixer / StereoAnalysisRingBuffer / dlsym / manual ObjC block ABI trace.
# Note: Clang emits an undefined external import `U __NSConcreteStackBlock` for any legitimate
# ObjC block literal (e.g. RTSourceNodeFactory.m), so we forbid `_NSConcreteStackBlock` in
# `strings` and `nm -U` rather than blocking libSystem's standard block-isa import.
FORBIDDEN_REGEX='IOReport|libIOReport|ANETelemetry|MixFixer|StereoAnalysisRingBuffer|\bdlsym\b'
FORBIDDEN_STRINGS_REGEX="${FORBIDDEN_REGEX}|_NSConcreteStackBlock"

if hits=$(strings "$BIN" | grep -E "$FORBIDDEN_STRINGS_REGEX" || true) && [[ -n "$hits" ]]; then
    echo "PREFLIGHT FAIL: forbidden private/dev strings found in $BIN:" >&2
    echo "$hits" | head -n 20 >&2
    exit 1
fi

if hits=$(nm -U "$BIN" 2>/dev/null | grep -E "$FORBIDDEN_STRINGS_REGEX" || true) && [[ -n "$hits" ]]; then
    echo "PREFLIGHT FAIL: forbidden private/dev defined symbols (nm -U) found in $BIN:" >&2
    echo "$hits" | head -n 20 >&2
    exit 1
fi

if hits=$(nm "$BIN" 2>/dev/null | grep -E "$FORBIDDEN_REGEX" || true) && [[ -n "$hits" ]]; then
    echo "PREFLIGHT FAIL: forbidden private/dev symbols (nm) found in $BIN:" >&2
    echo "$hits" | head -n 20 >&2
    exit 1
fi

LEGACY_BRAND="eq""lume"
if hits=$(strings "$BIN" | grep -i "$LEGACY_BRAND" || true) && [[ -n "$hits" ]]; then
    echo "PREFLIGHT FAIL: legacy brand strings found in $BIN:" >&2
    echo "$hits" | head -n 20 >&2
    exit 1
fi

INFO="$APP/Contents/Info.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INFO")" == "com.12ohan.Poise" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :LSApplicationCategoryType' "$INFO")" == "public.app-category.utilities" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :ITSAppUsesNonExemptEncryption' "$INFO")" == "false" ]]

echo "App Store preflight passed: $APP"
