# Poise — Engineering & Agent Rules

Poise is a macOS Swift/Objective-C/CoreML real-time parametric EQ and track-locked neural mastering EQ (`Mix-Fixer`), built directly via `./build.sh` (`swiftc` + `clang`). Do NOT migrate to SwiftPM or Xcode.

## Core Invariants
- **No speculative rewrites:** Keep `build.sh`, `AudioEngine`, `MixFixerEngine`, the Core Audio process tap, and SwiftUI popover architecture intact. Delete dead features cleanly; never leave dummy wrapper stubs behind.
- **Zero-ARC real-time audio path:** `poiseIOProc`, `renderFromRTContext`, `Sources/RTSourceNodeFactory.{h,m}`, `AudioRingBuffer`, `AnalysisRingBuffer`, and `StereoAnalysisRingBuffer` run on Core Audio RT threads. Never introduce heap allocations, Swift ARC traffic, locks, or ObjC message sends on the RT path.
- **Fixed 24-slot `AVAudioUnitEQ` layout:** Slots `0..9` hardware baseline (XM5 / desktop), `10..13` genre delta or `.voice`, `14..21` Mix-Fixer 8 mastering bands, `22..23` ISO 226 loudness shelves. Preserve `EQPreset.applePrewarpedBandwidth` constant-Q prewarping and strength-scaled static Mix-Fixer headroom.
- **Deterministic teardown:** Preserve `AudioResourceHolder.teardownAudio()` ordering (stop/destroy IOProc → stop `AVAudioEngine` → free RT context & rings → destroy aggregate device → destroy process tap).

## Protected Files (`HARD_PROTECT`)
Never modify these files during automated cleanup slices (edit only with explicit owner approval):
- `Sources/RTSourceNodeFactory.h`
- `Sources/RTSourceNodeFactory.m`
- `Sources/AudioRingBuffer.swift`
- `scripts/verify.sh`
- `scripts/graveyard_patterns.txt`
- `AGENTS.md`
- `CLEANUP_PLAN.md` (temporary cleanup ledger; removed before merge)

Additionally, `Sources/MixFixerFeatureExtractor.swift` and `Sources/StereoAnalysisRingBuffer.swift` are DSP-protected (wrapper-only removal of `#if !APP_STORE` / `#endif` in Slice 2; read-only otherwise).

## Verification & Git Discipline
- Always run `./scripts/verify.sh` after edits. It enforces:
  1. `./build.sh` with `-strict-concurrency=complete` (0 errors, 0 compiler warnings).
  2. Pure-Swift DSP characterization (constant-Q prewarping, XM5/desktop curves, preamp headroom, ISO 226 loudness shelves, and `MixFixerEngine` band-spec/preamp math).
  3. Graveyard regex scan across `Sources/`, `Resources/`, `build.sh`, and the built Mach-O binary.
- Automated slice workers are strictly edit-only (+ running `./scripts/verify.sh`). Never run `git commit`, `git reset`, `git checkout`, or edit `scripts/graveyard_patterns.txt` from a worker.
