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
    -framework SwiftUI \
    -o "$TEST_TMPDIR/hotfix_tests" \
    "$RT_FACTORY_OBJ" \
    "${APP_SOURCES[@]}" \
    Tests/HotfixUnitTests.swift

echo "=== Running Hotfix Unit Tests ==="
"$TEST_TMPDIR/hotfix_tests"
