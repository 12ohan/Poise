# Poise — Engineering & Agent Rules

Poise is a macOS Swift/Objective-C/CoreML real-time parametric EQ and track-locked neural mastering EQ (`Mix-Fixer`), built directly via `./build.sh` (`swiftc` + `clang`). Do NOT migrate to SwiftPM or Xcode.

## Core Invariants
- **No speculative rewrites:** Keep `build.sh`, `AudioEngine`, `MixFixerEngine`, the Core Audio process tap, and SwiftUI popover architecture intact. Delete dead features cleanly; never leave dummy wrapper stubs behind.
- **Zero-ARC real-time audio path:** `poiseIOProc`, `renderFromRTContext`, `MidSideEQRT.rtProcessInterleaved`, `Sources/RTSourceNodeFactory.{h,m}`, `AudioRingBuffer`, `AnalysisRingBuffer`, and `StereoAnalysisRingBuffer` run on Core Audio RT threads. Never introduce heap allocations, Swift ARC traffic, locks, or ObjC message sends on the RT path.
- **Fixed 24-slot `AVAudioUnitEQ` layout + RT 16-band Mid/Side stage:** Slots `0..9` hardware baseline (XM5 / desktop), `10..13` genre delta or `.voice`, `14..21` reserved Mix-Fixer slots pinned at `0.0 dB` (`bypass = false`), `22..23` ISO 226 loudness shelves. Live 16-band (8 Mid + 8 Side) Mix-Fixer EQ executes lock-free in `MidSideEQRT` (3-bank triple-buffered handoff + DF2T priming + 30 ms raised-cosine crossfade, gated to bit-exact `0.0` passthrough on bypass/non-music/inactive). Preserve `EQPreset.applePrewarpedBandwidth` constant-Q prewarping and strength-scaled exact piecewise F-14 (`+3.5 dB <= 2150 Hz`, `+5.5 dB > 2150 Hz`) Mix-Fixer headroom.
- **Deterministic teardown & single instance:** Preserve `AudioResourceHolder.teardownAudio()` ordering (stop/destroy IOProc → stop `AVAudioEngine` → free RT context & rings → destroy aggregate device → destroy process tap) and `AppDelegate.enforceSingleInstance()` (prevents dual `.mutedWhenTapped` tap mutual-mute deadlock).

## Protected Files (Require Explicit Owner Approval)
- `Sources/RTSourceNodeFactory.h`
- `Sources/RTSourceNodeFactory.m`
- `Sources/AudioRingBuffer.swift`
- `Sources/StereoAnalysisRingBuffer.swift`
- `Sources/MixFixerFeatureExtractor.swift`
- `scripts/verify.sh`
- `scripts/graveyard_patterns.txt`

## Verification
Always run `./scripts/verify.sh` after edits. It enforces:
1. `./build.sh` with `-strict-concurrency=complete` (0 errors, 0 compiler warnings).
2. Pure-Swift DSP characterization (constant-Q prewarping, XM5/desktop curves, preamp headroom, ISO 226 loudness shelves, and piecewise F-14 Mix-Fixer headroom/loudness coupling).
3. Permanent Slice 3 Locked M/S v2 test suite (`./scripts/test_locked_ms_v2.sh`: `S3-01..S3-05`, CoreML inference smoke, and offline Swift-vs-Python M/S biquad parity `< 1e-4 dB` at `44.1 / 48 kHz`).
4. Graveyard regex scan across `Sources/`, `Resources/`, `build.sh`, and the built Mach-O binary.
