# Poise

![Platform](https://img.shields.io/badge/platform-macOS%2026-000000?logo=apple&logoColor=white)
![Arch](https://img.shields.io/badge/arch-Apple%20Silicon-555)
![Swift](https://img.shields.io/badge/Swift-F05138?logo=swift&logoColor=white)
[![License](https://img.shields.io/badge/license-MIT%20(code)-blue)](LICENSE)

**A system-wide equalizer for macOS that listens to what you're playing, selects the right genre EQ curve automatically, and applies optional on-device Mix-Fixer tonal balancing.**

Poise is a lightweight menu-bar app that applies a transparent parametric equalizer to your Mac's audio system-wide. It runs entirely on-device: it captures system audio through a Core Audio process tap, runs it through a native `AVAudioUnitEQ`, and plays it back through your real output device — no virtual audio driver, no kernel extension, and no background daemon to manage.

> The bundled default headphone correction baseline targets the **Moondrop Chu II** (plus an Oratory1990 **Sony WH-1000XM5** profile and a desktop-speaker baseline), and every genre preset is a small delta layered on top of standard parametric/shelf filters.

## Features

- **System-wide EQ** applied to all audio via a Core Audio process tap (`muteBehavior = .muted`) and a private aggregate device — zero virtual drivers or kexts.
- **Zero-ARC real-time audio path** using a Clang POD Objective-C render block (`Sources/RTSourceNodeFactory.{h,m}`) and a `@convention(c)` IOProc (`poiseIOProc`) with lock-free SPSC ring buffers.
- **Automatic genre detection** with 21 built-in presets (hip-hop, trap, EDM, drum & bass, R&B, pop, K-pop, rock, metal, jazz, classical, blues, latin, reggae, indie, ambient, voice, flat, and more).
- **On-device ML fallback & Mix-Fixer (development build)**:
  - **Discogs-EffNet** (`Resources/DiscogsEffNet.mlmodelc`, 8.8 MB) runs **100% on the Apple Neural Engine (ANE)** for catalog-miss genre classification.
  - **Mix-Fixer v1.5** (`Resources/MixFixer_ced_mini_44k.mlmodelc`, optional, fetched from Hugging Face via `./scripts/fetch-models.sh`) runs **Pure-FP32 on CPU** with **0% GPU ops** and **0.0 Hz steady-state inference once track-locked** (per-track energy-weighted Huber Robbins-Monro accumulation).
- **Menu-bar only** (`LSUIElement`) SwiftUI popover with bilingual EN/TR UI, live 2048-point FFT spectrum analyzer, rendered EQ response curve, and genre-reactive accent theming.
- **Transport controls** (previous / play-pause / next) routed to Spotify, Apple Music, or YouTube Music.
- **Per-output profiles**: 3.5 mm jack gets the in-ear correction; built-in speakers are untouched; other outputs (USB DAC, HDMI speakers, Bluetooth) are opt-in per device UID.
- **Peak limiter** at 0 dBFS after the EQ prevents clipping from positive filter boosts.

## How it works

**Audio path.** Poise creates a global Core Audio process tap (`muteBehavior = .muted`) paired with a private aggregate device. Tapped audio feeds a lock-free SPSC ring buffer into an `AVAudioSourceNode` wired via `PoiseMakeRTSourceNode` (`Sources/RTSourceNodeFactory.m`), through `AVAudioUnitEQ` and a peak limiter, straight back to the real output device.

**Genre resolution order.**
1. **MusicBrainz** (primary) — community genre votes with counts (no API key).
2. **iTunes Search API** (fallback) — primary genre verified against the artist name.
3. **On-device Discogs-EffNet CoreML classifier** (catalog miss) — runs on-device with no audio leaving your Mac.
4. Falls back to the Pop preset if all sources miss.

**Mix-Fixer v1.5 (development build).** When enabled, Mix-Fixer analyzes 3-second stereo audio windows with the solo `MixFixer_ced_mini_44k` Pure-FP32 CoreML model (CPU-only, 0% GPU ops) and locks onto a per-track 8-band tonal balance curve (0.0 Hz steady-state once locked), automatically pausing for non-music presets (`Voice`, `Flat`) and resetting on silence gaps or spectral track boundaries. The model is compiled out of App Store builds (`-D APP_STORE`).

## Requirements

- **Apple Silicon Mac** (`arm64`)
- **macOS 26.0 (Tahoe) or later**
- Xcode Command Line Tools with the macOS 26 SDK
- *(Optional, for Mix-Fixer)* `hf` CLI or Python `huggingface_hub` to fetch the model from Hugging Face

## Build & Install

Poise builds directly with `swiftc` and `clang` (no Xcode project required).

```bash
git clone https://github.com/12ohan/Poise.git
cd Poise

# Optional: fetch & compile the Mix-Fixer CoreML model (no Git LFS required)
./scripts/fetch-models.sh

# Build build/Poise.app (development build with strict concurrency checks)
./build.sh

# Or build and install directly to /Applications/Poise.app
./build.sh install
```

### App Store Sandbox Build & Preflight

The isolated Mac App Store build (`-D APP_STORE`) compiles out `ANETelemetryLogger`, `MixFixerEngine`, `MixFixerFeatureExtractor`, `StereoAnalysisRingBuffer`, Spotify OAuth loopback (`network.server` / Keychain), and all bundled ML models:

```bash
./scripts/preflight-appstore.sh
```

`scripts/preflight-appstore.sh` verifies entitlements, zero bundled models, zero forbidden symbols (`IOReport`, `MixFixer`, `StereoAnalysisRingBuffer`, `dlsym`, `_NSConcreteStackBlock`), and zero legacy brand strings. Before packaging for distribution with `./scripts/package-appstore.sh`, replace `$(AppIdentifierPrefix)` in `Poise.appstore.entitlements` with your Apple Developer Team ID.

### Models & Storage (No Git LFS)

- `Resources/DiscogsEffNet.mlmodelc` (**8.8 MB**) is tracked directly in git and runs **100% on ANE**.
- `Resources/MixFixer_ced_mini_44k.mlmodelc` (**~39 MB**) is gitignored so no Git LFS is required. Fetch and compile `coreml/MixFixer_ced_mini_44k.mlpackage` from Hugging Face (`12ohan/mixfixer-ane-eq`) with:

  ```bash
  ./scripts/fetch-models.sh
  ```

  Override `HF_REPO`, `HF_SUBDIR`, or `OUT_DIR` via environment variables if needed. To regenerate `DiscogsEffNet.mlmodelc` from the upstream ONNX model, see [`ml-pipeline/README.md`](ml-pipeline/README.md).

## ABX & MUSHRA-Lite Evaluation Tool

An offline double-blind ABX and MUSHRA-lite perceptual listening test script is included at [`tools/abx/mixfixer_abx.py`](tools/abx/mixfixer_abx.py). It matches Poise's exact constant-Q RBJ biquad math and ITU-R BS.1770-4 loudness normalization. Configure the path to your local `mixfixer-ane-eq-release` checkout via `MIXFIXER_RELEASE_DIR` or `--release-dir`:

```bash
MIXFIXER_RELEASE_DIR=/path/to/mixfixer-ane-eq-release \
  uv run --with torch --with numpy --with scipy --with soundfile --with safetensors --with sounddevice \
  python tools/abx/mixfixer_abx.py --track /path/to/song.flac --start 45 --dur 15 --trials 16 --mode both
```

## Permissions you grant once

- **Audio Recording** — required to capture system audio for the EQ. Audio is processed strictly in memory and never recorded to disk or transmitted.
- **Automation** (Spotify / Music / Chrome / Safari) — used to read the currently playing track and send transport commands.
- **Chrome only**: enable *View → Developer → Allow JavaScript from Apple Events* for YouTube Music detection.
- **Spotify pre-fetch (optional, dev build)**: paste your own Spotify Developer Client ID in settings (redirect URI `http://127.0.0.1:38123/cb`). Tokens are stored in the macOS Keychain under service `com.12ohan.Poise`.

## Credits / Third-party

Poise builds on the original open-source equalizer authored by **Göktürk Göcen**, with real-time zero-ARC Core Audio hardening, Mix-Fixer v1.5 integration, telemetry, and ABX evaluation tooling by **Rohan Master**.

It bundles the **Discogs-EffNet** audio classification model by **MTG-UPF** (Music Technology Group, Universitat Pompeu Fabra), licensed **CC BY-NC-SA 4.0**. See [`THIRD-PARTY.md`](THIRD-PARTY.md) for full attribution and license terms.

## License

The application's own source code is released under the **MIT License** — see [`LICENSE`](LICENSE). Copyright © 2026 Göktürk Göcen & Rohan Master.

**Important caveat:** the bundled **Discogs-EffNet** model is licensed **CC BY-NC-SA 4.0** (by MTG-UPF). Any redistribution or derivative that includes the model is non-commercial and must be shared alike under CC BY-NC-SA 4.0. The MIT license covers only the app's own code, not the bundled model.
