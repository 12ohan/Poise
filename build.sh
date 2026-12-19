#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Poise"
BUILD_DIR="./build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
BUILD_FLAVOR="${1:-development}"
ENTITLEMENTS="Poise.entitlements"
SWIFT_FLAGS=("-strict-concurrency=complete")
BUNDLE_CLASSIFIER=true

if [[ "$BUILD_FLAVOR" == "sandbox-probe" ]]; then
    APP_NAME="Poise-SandboxProbe"
    APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
    ENTITLEMENTS="Poise.appstore.entitlements"
    SWIFT_FLAGS+=("-D" "SANDBOX_PROBE")
    BUNDLE_CLASSIFIER=false
elif [[ "$BUILD_FLAVOR" == "appstore" ]]; then
    APP_NAME="Poise-AppStore"
    APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
    ENTITLEMENTS="Poise.appstore.entitlements"
    SWIFT_FLAGS+=("-D" "APP_STORE" "-Xlinker" "-dead_strip")
    BUNDLE_CLASSIFIER=false
elif [[ "$BUILD_FLAVOR" == "screenshots" ]]; then
    APP_NAME="Poise-Screenshots"
    APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
    SWIFT_FLAGS+=("-D" "APP_STORE_SCREENSHOTS")
    BUNDLE_CLASSIFIER=false
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

cp Info.plist "$APP_BUNDLE/Contents/Info.plist"

if [[ "$BUILD_FLAVOR" == "sandbox-probe" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.12ohan.Poise.SandboxProbe" "$APP_BUNDLE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName Poise Sandbox Probe" "$APP_BUNDLE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName Poise-SandboxProbe" "$APP_BUNDLE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable Poise-SandboxProbe" "$APP_BUNDLE/Contents/Info.plist"
elif [[ "$BUILD_FLAVOR" == "appstore" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable Poise-AppStore" "$APP_BUNDLE/Contents/Info.plist"
elif [[ "$BUILD_FLAVOR" == "screenshots" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.12ohan.Poise.Screenshots" "$APP_BUNDLE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName Poise Screenshots" "$APP_BUNDLE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName Poise-Screenshots" "$APP_BUNDLE/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable Poise-Screenshots" "$APP_BUNDLE/Contents/Info.plist"
fi

# Bundle ML resources: CoreML models (solo Pure-FP32 MixFixer_ced_mini_44k; ced_tiny dropped),
# mel filterbank, style labels, self-test vectors.
RES="$APP_BUNDLE/Contents/Resources"
[ -f Resources/AppIcon.icns ]            && cp Resources/AppIcon.icns "$RES/"
if [[ "$BUNDLE_CLASSIFIER" == true ]]; then
    [ -d Resources/DiscogsEffNet.mlmodelc ]  && cp -R Resources/DiscogsEffNet.mlmodelc "$RES/"
    [ -d Resources/MixFixer_ced_mini_44k.mlmodelc ] && cp -R Resources/MixFixer_ced_mini_44k.mlmodelc "$RES/"
    [ -f Resources/mel_filterbank_96x257.f32 ] && cp Resources/mel_filterbank_96x257.f32 "$RES/"
    [ -f Resources/discogs_styles.txt ]      && cp Resources/discogs_styles.txt "$RES/"
    [ -f Resources/selftest_input.f32 ]      && cp Resources/selftest_input.f32 "$RES/"
    [ -f Resources/selftest_mel.f32 ]        && cp Resources/selftest_mel.f32 "$RES/"
fi

if [[ -z "${SDK_PATH:-}" ]]; then
    if [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]]; then
        SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    else
        SDK_PATH=$(xcrun --sdk macosx --show-sdk-path)
    fi
fi

# Build explicit source list; exclude private/dev-only Mix-Fixer & telemetry files from App Store builds (ANE-2 / E2E-1).
SWIFT_SOURCES=()
for src in Sources/*.swift; do
    if [[ "$BUILD_FLAVOR" == "appstore" ]]; then
        case "$src" in
            Sources/ANETelemetryLogger.swift|\
            Sources/MixFixerEngine.swift|\
            Sources/MixFixerFeatureExtractor.swift|\
            Sources/StereoAnalysisRingBuffer.swift)
                continue
                ;;
        esac
    fi
    SWIFT_SOURCES+=("$src")
done

# Compile Clang POD-block helper for AVAudioSourceNode (zero Swift ARC on RT render thread,
# zero manual ObjC block ABI / dlsym / method_getImplementation).
RT_FACTORY_OBJ="$BUILD_DIR/RTSourceNodeFactory.${BUILD_FLAVOR}.o"
clang \
    -O2 \
    -fobjc-arc \
    -fblocks \
    -target arm64-apple-macos26.0 \
    -isysroot "$SDK_PATH" \
    -c Sources/RTSourceNodeFactory.m \
    -o "$RT_FACTORY_OBJ"

swiftc \
    -O \
    ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} \
    -target arm64-apple-macos26.0 \
    -sdk "$SDK_PATH" \
    -import-objc-header Sources/RTSourceNodeFactory.h \
    -framework Cocoa \
    -framework AVFoundation \
    -framework AVFAudio \
    -framework AudioToolbox \
    -framework CoreAudio \
    -framework CoreMedia \
    -framework CoreML \
    -framework SoundAnalysis \
    -framework Accelerate \
    -framework SwiftUI \
    -o "$APP_BUNDLE/Contents/MacOS/$APP_NAME" \
    "$RT_FACTORY_OBJ" \
    "${SWIFT_SOURCES[@]}"

# Sign the app. Prefer a real "Apple Development" identity (keeps TCC permissions stable
# across rebuilds); if none exists, fall back to ad-hoc signing so anyone can build without
# an Apple Developer account. Override with: SIGN_ID="Your Identity" ./build.sh
SIGN_ID="${SIGN_ID:-Apple Development}"
if codesign --force --sign "$SIGN_ID" --entitlements "$ENTITLEMENTS" --options runtime "$APP_BUNDLE" 2>/dev/null \
   || codesign --force --sign "$SIGN_ID" --entitlements "$ENTITLEMENTS" "$APP_BUNDLE" 2>/dev/null; then
    echo "Signed with: $SIGN_ID"
else
    echo "No '$SIGN_ID' identity found — using ad-hoc signing."
    codesign --force --sign - --entitlements "$ENTITLEMENTS" "$APP_BUNDLE"
fi

xattr -rc "$APP_BUNDLE" 2>/dev/null || true

# Preflight: the App Store build must ship only the minimum entitlements (App Review
# guideline 2.4.5(i)), zero private IOReport/Mix-Fixer artifacts, and zero bundled models.
if [[ "$BUILD_FLAVOR" == "appstore" ]]; then
    SIGNED_ENTS=$(codesign -d --entitlements - --xml "$APP_BUNDLE" 2>/dev/null \
                  | plutil -convert xml1 -o - - 2>/dev/null)
    preflight_fail=0
    for forbidden in "com.apple.security.network.server" "keychain-access-groups"; do
        if grep -q "$forbidden" <<< "$SIGNED_ENTS"; then
            echo "PREFLIGHT FAIL: '$forbidden' is present in the signed App Store build." >&2
            preflight_fail=1
        fi
    done
    for required in "com.apple.security.app-sandbox" "com.apple.security.network.client" \
                    "com.apple.security.device.audio-input" "com.apple.security.automation.apple-events"; do
        if ! grep -q "$required" <<< "$SIGNED_ENTS"; then
            echo "PREFLIGHT FAIL: required entitlement '$required' is missing." >&2
            preflight_fail=1
        fi
    done
    for forbidden_model in \
        "$APP_BUNDLE/Contents/Resources/DiscogsEffNet.mlmodelc" \
        "$APP_BUNDLE/Contents/Resources/MixFixer_ced_mini_44k.mlmodelc" \
        "$APP_BUNDLE/Contents/Resources/MixFixer_ced_tiny_44k.mlmodelc"; do
        if [ -e "$forbidden_model" ]; then
            echo "PREFLIGHT FAIL: forbidden model '$forbidden_model' must not ship in the App Store build." >&2
            preflight_fail=1
        fi
    done
    [ "$preflight_fail" -eq 0 ] || exit 1
    echo "Preflight OK: no network.server / keychain-access-groups, required entitlements present, no bundled models."
fi

echo "Built: $APP_BUNDLE"

if [[ "$BUILD_FLAVOR" == "install" ]]; then
    rm -rf "/Applications/$APP_NAME.app"
    cp -R "$APP_BUNDLE" "/Applications/"
    # Remove the build copy so Spotlight/Launchpad only ever show the installed app
    # (otherwise two "Poise" entries get indexed).
    rm -rf "$APP_BUNDLE"
    echo "Installed to /Applications/$APP_NAME.app"
fi
