#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Poise"
BUILD_DIR="./build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
BUILD_FLAVOR="${1:-development}"
ENTITLEMENTS="Poise.entitlements"
SWIFT_FLAGS=("-strict-concurrency=complete")

if [[ "$BUILD_FLAVOR" != "development" && "$BUILD_FLAVOR" != "install" ]]; then
    echo "Usage: $0 [development|install]" >&2
    exit 1
fi

collect_mixfixer_models() {
    local search_dir="$1"
    MF_MODELS=()
    shopt -s nullglob
    local mf_model
    for mf_model in "$search_dir"/MixFixer_locked_ms_*.mlmodelc; do
        if [[ -d "$mf_model" ]] && { [[ -f "$mf_model/coremldata.bin" ]] || [[ -f "$mf_model/model.mil" ]]; }; then
            MF_MODELS+=("$mf_model")
        elif [[ -e "$mf_model" || -L "$mf_model" ]]; then
            echo "BUILD FAIL: invalid Mix-Fixer model bundle (missing coremldata.bin/model.mil): $mf_model" >&2
            shopt -u nullglob
            exit 1
        fi
    done
    shopt -u nullglob
    if [[ "${#MF_MODELS[@]}" -gt 1 ]]; then
        echo "BUILD FAIL: multiple MixFixer_locked_ms_*.mlmodelc bundles found in $search_dir/ (${MF_MODELS[*]}). Keep only one active model." >&2
        exit 1
    fi
}

collect_mixfixer_models "Resources"

if [[ "$BUILD_FLAVOR" == "install" && "${ALLOW_MISSING_MIXFIXER:-0}" != "1" && "${#MF_MODELS[@]}" -ne 1 ]]; then
    echo "ERROR: Refusing to install — no valid Resources/MixFixer_locked_ms_*.mlmodelc bundle found." >&2
    echo "Installing from a checkout/worktree without the Mix-Fixer CoreML model would strip Level 3 Mix-Fixer from /Applications/$APP_NAME.app." >&2
    echo "Run './build.sh install' from a checkout containing a single valid Resources/MixFixer_locked_ms_*.mlmodelc, or set ALLOW_MISSING_MIXFIXER=1 to override." >&2
    exit 1
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

cp Info.plist "$APP_BUNDLE/Contents/Info.plist"

# Bundle ML resources and license/attribution notices: CoreML models, mel filterbank,
# style labels, self-test vectors, and MIT / CC BY-NC-SA 4.0 notices.
RES="$APP_BUNDLE/Contents/Resources"
[ -f Resources/AppIcon.icns ]                  && cp Resources/AppIcon.icns "$RES/"
[ -d Resources/DiscogsEffNet.mlmodelc ]        && cp -R Resources/DiscogsEffNet.mlmodelc "$RES/"
if [[ "${#MF_MODELS[@]}" -eq 1 ]]; then
    cp -RL "${MF_MODELS[0]}" "$RES/$(basename "${MF_MODELS[0]}")"
fi
[ -f Resources/mel_filterbank_96x257.f32 ]     && cp Resources/mel_filterbank_96x257.f32 "$RES/"
[ -f Resources/discogs_styles.txt ]            && cp Resources/discogs_styles.txt "$RES/"
[ -f Resources/selftest_input.f32 ]            && cp Resources/selftest_input.f32 "$RES/"
[ -f Resources/selftest_mel.f32 ]              && cp Resources/selftest_mel.f32 "$RES/"
[ -f Resources/DiscogsEffNet.LICENSE.txt ]     && cp Resources/DiscogsEffNet.LICENSE.txt "$RES/"
[ -f THIRD-PARTY.md ]                          && cp THIRD-PARTY.md "$RES/"
[ -f LICENSE ]                                 && cp LICENSE "$RES/"

if [[ -z "${SDK_PATH:-}" ]]; then
    if [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]]; then
        SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    else
        SDK_PATH=$(xcrun --sdk macosx --show-sdk-path)
    fi
fi

SWIFT_SOURCES=(Sources/*.swift)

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
    -framework OSAKit \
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

echo "Built: $APP_BUNDLE"

if [[ "$BUILD_FLAVOR" == "install" ]]; then
    collect_mixfixer_models "$APP_BUNDLE/Contents/Resources"
    if [[ "${ALLOW_MISSING_MIXFIXER:-0}" != "1" && "${#MF_MODELS[@]}" -ne 1 ]]; then
        echo "ERROR: Refusing to install — no valid $APP_BUNDLE/Contents/Resources/MixFixer_locked_ms_*.mlmodelc bundle found (set ALLOW_MISSING_MIXFIXER=1 to override)." >&2
        exit 1
    fi
    rm -rf "/Applications/$APP_NAME.app"
    cp -R "$APP_BUNDLE" "/Applications/"
    # Remove the build copy so Spotlight/Launchpad only ever show the installed app
    # (otherwise two "Poise" entries get indexed).
    rm -rf "$APP_BUNDLE"
    echo "Installed to /Applications/$APP_NAME.app"
fi
