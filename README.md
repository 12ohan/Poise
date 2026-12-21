# Poise

![Platform](https://img.shields.io/badge/platform-macOS%2026-000000?logo=apple&logoColor=white)
![Arch](https://img.shields.io/badge/arch-Apple%20Silicon-555)
![Swift](https://img.shields.io/badge/Swift-F05138?logo=swift&logoColor=white)
[![License](https://img.shields.io/badge/license-MIT%20(code)-blue)](LICENSE)

**A system-wide equalizer for macOS that listens to what you're playing, selects the right genre EQ curve automatically, and applies optional on-device Mix-Fixer tonal balancing.**

Poise is a lightweight menu-bar app that applies a transparent parametric equalizer to your Mac's audio system-wide. It runs entirely on-device: it captures system audio through a Core Audio process tap, runs it through a native `AVAudioUnitEQ`, and plays it back through your real output device — no virtual audio driver, no kernel extension, and no background daemon to manage.

> The bundled default headphone correction baseline (`xm5Baseline`) targets the **Sony WH-1000XM5** (wired, ANC on) toward the **Oratory1990 Harman Over-Ear 2018** curve — paired with an adjustable earpad/glasses seal trim (`-3.0` to `+4.0 dB`), **ISO 226:2023** equal-loudness compensation, and a 6-band **desktop 2.1 speaker** baseline for opted-in external outputs — and every music genre preset is a small delta layered on top of standard parametric/shelf filters.

## Features

- **System-wide EQ** applied to all audio via a Core Audio process tap (`muteBehavior = .mutedWhenTapped`) and a private aggregate device — zero virtual drivers or kexts.
- **Zero-ARC real-time audio path** using a Clang POD Objective-C render block (`Sources/RTSourceNodeFactory.{h,m}`) and a `@convention(c)` IOProc (`poiseIOProc`) with lock-free SPSC ring buffers.
- **Permanent 24-slot `AVAudioUnitEQ` + headroom & limiter**: fixed slot allocation (`0..9` hardware baseline, `10..13` genre delta or standalone voice, `14..21` Mix-Fixer 8 mastering bands, `22..23` ISO 226:2023 loudness shelves) with constant-Q RBJ prewarping, dynamic preamp headroom (plus strength-scaled static Mix-Fixer reserve), an Apple Peak Limiter, and a `-1.0 dB` post-limiter ceiling.
- **Automatic genre detection** with 21 built-in presets (Sony XM5 Natural, hip-hop, trap, EDM, drum & bass, R&B, pop, K-pop, rock, metal, acoustic, jazz, classical, blues, latin, reggae, world, indie, ambient, voice, and flat) plus per-track pinned presets.
- **On-device ML fallback & Mix-Fixer**:
  - **Discogs-EffNet** (`Resources/DiscogsEffNet.mlmodelc`, 8.8 MB) runs **100% on the Apple Neural Engine (ANE)** for catalog-miss and unreadable-source genre classification, paired with an on-device SoundAnalysis speech gate.
  - **Mix-Fixer v1.5** (`Resources/MixFixer_ced_mini_44k.mlmodelc`, ~39 MB, optional, fetched from Hugging Face via `./scripts/fetch-models.sh`) runs **Pure-FP32 on CPU** with **0% GPU ops** and **0.0 Hz steady-state inference once track-locked** (per-track energy-weighted Huber Robbins-Monro accumulation).
- **Menu-bar only** (`LSUIElement`) SwiftUI popover with a live 2048-point FFT spectrum analyzer, rendered EQ response curve, and album-art / genre-reactive accent theming.
- **Track detection & transport controls**: reads currently playing tracks from Spotify, Apple Music, and regular YouTube tabs in Chrome, Safari, Arc, Brave, and Edge (falling back to on-device audio analysis for unreadable browsers/players), and routes transport controls (previous / play-pause / next) to Spotify and Apple Music.
- **Per-output profiles & acoustic tuning**: the built-in 3.5 mm jack gets the 10-band Sony WH-1000XM5 Harman Over-Ear 2018 baseline (`xm5Baseline`), XM5 earpad/glasses seal trim (`-3.0` to `+4.0 dB`), and ISO 226:2023 equal-loudness compensation; built-in speakers are untouched; other outputs (USB DAC, HDMI speakers, Bluetooth) are opt-in per device UID with the 6-band desktop 2.1 speaker baseline.

## How it works

**Audio path.** Poise creates a global Core Audio process tap (`muteBehavior = .mutedWhenTapped`) paired with a private aggregate device. Tapped audio feeds a lock-free SPSC ring buffer into an `AVAudioSourceNode` wired via `PoiseMakeRTSourceNode` (`Sources/RTSourceNodeFactory.m`), through a permanent 24-slot `AVAudioUnitEQ` (`0..9` hardware baseline, `10..13` genre delta / `.voice`, `14..21` Mix-Fixer 8 mastering bands, `22..23` ISO 226:2023 loudness shelves), an Apple Peak Limiter, and a `-1.0 dB` post-limiter ceiling straight back to the real output device.

**Genre resolution order.**
1. **Per-track pins, Apple Music genre tags & classical title markers** — checked first so explicit pins and classical opus/catalogue works resolve immediately.
2. **MusicBrainz** (primary catalog) — album then artist community genre votes with counts (no API key).
3. **iTunes Search API** (catalog fallback) — primary genre verified against the artist name (also used for album artwork).
4. **On-device Discogs-EffNet CoreML classifier** (catalog miss or unreadable browser/player) — runs on-device with no audio leaving your Mac, paired with a continuous SoundAnalysis speech gate.
5. Falls back to the neutral **Sony XM5 — Natural (Harman)** baseline preset if all sources miss or audio analysis is uncertain.

**Mix-Fixer v1.5.** When enabled, Mix-Fixer analyzes 3-second stereo audio windows with the solo `MixFixer_ced_mini_44k` Pure-FP32 CoreML model (CPU-only, 0% GPU ops) and locks onto a per-track 8-band tonal balance curve (0.0 Hz steady-state once locked), automatically pausing for non-music presets (`Vocal / Dialogue / Podcast`, `Flat (EQ off)`) or detected speech and resetting on silence gaps, spectral track boundaries, or metadata track changes.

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

# Build build/Poise.app (with strict concurrency checks)
./build.sh

# Or build and install directly to /Applications/Poise.app
./build.sh install
```

### Models & Storage (No Git LFS)

- `Resources/DiscogsEffNet.mlmodelc` (**8.8 MB**) is tracked directly in git and runs **100% on ANE**.
- `Resources/MixFixer_ced_mini_44k.mlmodelc` (**~39 MB**) is gitignored so no Git LFS is required. Fetch and compile `coreml/MixFixer_ced_mini_44k.mlpackage` from Hugging Face (`12ohan/mixfixer-ane-eq`) with:

  ```bash
  ./scripts/fetch-models.sh
  ```

  Override `HF_REPO`, `HF_SUBDIR`, or `OUT_DIR` via environment variables if needed. To regenerate `DiscogsEffNet.mlmodelc` from the upstream ONNX model, see [`ml-pipeline/README.md`](ml-pipeline/README.md).

## Permissions you grant once

- **Audio Recording** — required to capture system audio for the EQ. Audio is processed strictly in memory and never recorded to disk or transmitted.
- **Automation** (Spotify / Music / Chrome / Safari / Arc / Brave / Edge) — used to read the currently playing track from Spotify, Apple Music, and regular YouTube browser tabs, and to send transport commands to Spotify and Apple Music.
- **Spotify pre-fetch (optional)**: paste your own Spotify Developer Client ID in settings (redirect URI `http://127.0.0.1:38123/cb`). Tokens are stored in the macOS Keychain under service `com.12ohan.Poise`.

## Credits / Third-party

Poise builds on the original open-source equalizer authored by **Göktürk Göcen**, with real-time zero-ARC Core Audio hardening, Sony WH-1000XM5 tuning, Mix-Fixer v1.5 integration, and telemetry by **Rohan Master**.

It bundles the **Discogs-EffNet** audio classification model by **MTG-UPF** (Music Technology Group, Universitat Pompeu Fabra), licensed **CC BY-NC-SA 4.0**. See [`THIRD-PARTY.md`](THIRD-PARTY.md) for full attribution and license terms.

## License

The application's own source code is released under the **MIT License** — see [`LICENSE`](LICENSE). Copyright © 2026 Göktürk Göcen & Rohan Master.

**Important caveat:** the bundled **Discogs-EffNet** model is licensed **CC BY-NC-SA 4.0** (by MTG-UPF). Any redistribution or derivative that includes the model is non-commercial and must be shared alike under CC BY-NC-SA 4.0. The MIT license covers only the app's own code, not the bundled model.
