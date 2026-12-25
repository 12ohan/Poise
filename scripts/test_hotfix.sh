#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

TEST_TMPDIR="$(mktemp -d /tmp/poise_hotfix_tests.XXXXXX)"
cleanup() {
    rm -rf "$TEST_TMPDIR"
}
trap cleanup EXIT

if [[ -z "${SDK_PATH:-}" ]]; then
    if [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]]; then
        SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    else
        SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
    fi
fi

RT_FACTORY_OBJ="$TEST_TMPDIR/RTSourceNodeFactory.o"
clang \
    -O2 \
    -fobjc-arc \
    -fblocks \
    -target arm64-apple-macos26.0 \
    -isysroot "$SDK_PATH" \
    -c Sources/RTSourceNodeFactory.m \
    -o "$RT_FACTORY_OBJ"

APP_SOURCES=()
for f in Sources/*.swift; do
    if [[ "$f" != "Sources/main.swift" ]]; then
        APP_SOURCES+=("$f")
    fi
done

echo "=== Building Hotfix Unit Tests (-strict-concurrency=complete) ==="
BUILD_LOG="$TEST_TMPDIR/build.log"
set +e
swiftc \
    -O \
    -strict-concurrency=complete \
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
    -o "$TEST_TMPDIR/hotfix_tests" \
    "$RT_FACTORY_OBJ" \
    "${APP_SOURCES[@]}" \
    Tests/HotfixUnitTests.swift >"$BUILD_LOG" 2>&1
BUILD_RC=$?
set -e
cat "$BUILD_LOG"

if [[ "$BUILD_RC" -ne 0 ]]; then
    echo "TEST BUILD FAIL: swiftc exited with code $BUILD_RC" >&2
    exit "$BUILD_RC"
fi

if grep -En '(:[0-9]+:[0-9]+: warning:|^warning:)' "$BUILD_LOG"; then
    echo "TEST BUILD FAIL: Swift compiler warning(s) detected" >&2
    exit 1
fi
echo "[OK] Hotfix unit tests compiled with 0 errors and 0 compiler warnings."

echo "=== Running Hotfix Unit Tests ==="
"$TEST_TMPDIR/hotfix_tests"

echo "=== Verifying build.sh install MixFixer guard ==="
GUARD_DIR="$TEST_TMPDIR/install_guard_check"
mkdir -p "$GUARD_DIR/Resources"
cp build.sh "$GUARD_DIR/build.sh"
chmod +x "$GUARD_DIR/build.sh"
set +e
GUARD_OUT="$("$GUARD_DIR/build.sh" install 2>&1)"
GUARD_RC=$?
set -e
if [[ "$GUARD_RC" -eq 0 ]]; then
    echo "GUARD FAIL: build.sh install succeeded despite missing Resources/MixFixer_ced_mini_44k.mlmodelc" >&2
    exit 1
fi
if ! grep -q "MixFixer_ced_mini_44k.mlmodelc" <<<"$GUARD_OUT"; then
    echo "GUARD FAIL: build.sh install error output did not mention MixFixer_ced_mini_44k.mlmodelc:" >&2
    echo "$GUARD_OUT" >&2
    exit 1
fi
echo "[OK] build.sh install fail-loud guard verified (exit=$GUARD_RC, /Applications untouched)."
