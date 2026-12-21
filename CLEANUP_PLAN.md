# Poise Subtractive Cleanup Plan (Temporary — Remove Before Merge)

Baseline tag: `pre-cleanup-baseline` · Branch: `cleanup/poise` · Mode: **Pruning & consolidation ONLY (zero rewrites/stubs)**.

## Protection Tiers
- **`HARD_PROTECT` (0 edits in any slice):** `Sources/RTSourceNodeFactory.{h,m}`, `Sources/AudioRingBuffer.swift`, `scripts/verify.sh`, `scripts/graveyard_patterns.txt`, `AGENTS.md`, `CLEANUP_PLAN.md`.
- **`DSP_WRAPPER_ONLY` (Slice 2 only; exact 2 deleted lines `#if !APP_STORE` / `#endif`, 0 added lines; `HARD_PROTECT` elsewhere):** `Sources/MixFixerFeatureExtractor.swift`, `Sources/StereoAnalysisRingBuffer.swift`.
- **Orchestrator-owned gates:** Python enforces `HEAD == base_sha`, `HARD_PROTECT`, `DSP_WRAPPER_ONLY`, `SLICE_ALLOWLIST`, graveyard regex updates, `./scripts/verify.sh`, bounded 1x retry + clean rollback, and commits.

## Locked KEEP Scope
- Zero-ARC RT process tap, `RTSourceNodeFactory.{h,m}`, lock-free SPSC rings, permanent 24-slot EQ, `build.sh` (`development` default + `install`).
- `MixFixerEngine`, `MixFixerFeatureExtractor`, `StereoAnalysisRingBuffer`, `scripts/fetch-models.sh`.
- `DiscogsEffNet` stack (`Resources/DiscogsEffNet.mlmodelc`, `discogs_styles.txt`, `mel_filterbank_96x257.f32`, `selftest_*.f32`, `DiscogsEffNet.LICENSE.txt`, `ml-pipeline/`, `GenreClassifier.swift`, `MelSpectrogram.swift`, `AnalysisRingBuffer.swift`) + CC BY-NC-SA 4.0 notices.
- `Spotify` OAuth (`SpotifyAuth`, `SpotifyAPI`, `SpotifyKeychain`, `SpotifyOAuthServer`), `SpotifyProvider`, `MusicProvider`, `MusicBrainzService`, `GenreLookupService`, `ArtworkLoader`, `PinnedPresets`, `DetectionLog`, `PlaybackController` (Spotify + Apple Music).
- Browser providers (`Chrome`/`Safari`/`Arc`/`Brave`/`Edge` for regular YouTube tabs) & `audioClassifiableUnreadableBundles`.
- `desktopSpeakerBaseline` + per-output opt-in, `LoudnessCompensation.swift`, `xm5SealTrimDB`.
- `ANETelemetryLogger.swift`, `scripts/audit_ram_bw.sh`, `Resources/AppIcon.{icns,1024.png}`, `scripts/verify.sh`, `scripts/graveyard_patterns.txt`, `AGENTS.md`.

## 8-Slice Checklist

### Workflow 1 (`tier1_pruning.py`) — Slices 1–4
- [ ] **Slice 1 — Dead leaves:** Delete `Sources/AdaptiveCorrection.swift`, `Sources/SpectrumMeasurement.swift` (+ 5s timer/queue/flush in `StatusBarController.swift`), `tools/abx/` (verified identical to `EQ/abx/mixfixer_abx.py`), `Resources/AppIcon.iconset/`.
  - *Graveyard:* `AdaptiveCorrection`, `SpectrumMeasurement`
- [ ] **Slice 2 — App Store & probe flavors:** Delete `Sources/AppStoreScreenshotRenderer.swift`, `Poise.appstore.entitlements`, `scripts/preflight-appstore.sh`, `scripts/package-appstore.sh`. Remove `#if !APP_STORE` / `#if APP_STORE` / `#if SANDBOX_PROBE` / `#if APP_STORE_SCREENSHOTS` across all Swift files (exact 2-line diff on `DSP_WRAPPER_ONLY`). Simplify `build.sh` to `development` and `install`.
  - *Graveyard:* `APP_STORE`, `SANDBOX_PROBE`, `AppStoreScreenshotRenderer`
- [ ] **Slice 3 — Seam extraction (zero deletions):** Extract `DetectionSourceKind` and `DetectionStatus` from `Sources/Localization.swift` into `Sources/DetectionTypes.swift` with English `.label` strings.
- [ ] **Slice 4 — Complete Turkish removal (all 4 layers):** Delete `Sources/Localization.swift`; collapse all ~130 `.t(en, tr)` calls to English; remove `languageRow`, `onSetLanguage`, `setLanguage`, `Poise.language`; translate raw Turkish strings in `CoreAudioHelpers.swift`, `AudioSourceMonitor.swift`, `AudioEngine.swift`; remove `EQPreset.arabesk`, `EQPreset.turkishFolk`, folk/arabesk artist lists & genre rules in `AutoPresetSelector.swift`, and `Theme.swift` refs; switch `EQPreset.name` & `PresetCategory` raw values to English and delete `trDisplayNames`/`enDisplayNames`.
  - *Graveyard:* `Türkçe`, `AppLanguage`, `Loc\.shared`, `turkishFolk`, `arabesk`, `Varsayılan`, `Bas ağırlıklı`, `Düz \(EQ kapalı\)`, `Halk / Bozlak`

### Workflow 2 (`tier2_features_deskin_docs.py`) — Slices 5–8
- [ ] **Slice 5 — Remove YouTube Music:** Delete `Sources/YouTubeMusicService.swift`, `Sources/WebAppAccessibilityReader.swift`, `YTMRsProvider`, `SafariWebAppProvider` (plus `AccessibilityAccess`/`AtomicFlag` if unused). Remove YT Music prefetch/`ytMusicBrowsers` (`AutoPresetSelector.swift`), YT Music transport (`PlaybackController.swift`), "Test YT Music access" UI (`PopoverView`/`EQViewModel`/`StatusBarController`), and `- YouTube Music` suffix (`NowPlayingProviders.swift`); preserve regular `- YouTube` & browser audio fallback.
  - *Graveyard:* `YouTubeMusicService`, `WebAppAccessibilityReader`, `YTMRsProvider`, `SafariWebAppProvider`, `music\.youtube\.com`, `testYouTubeMusic`
- [ ] **Slice 6 — Hardware identity de-skinning (`chuII` → `xm5`):** Rename `chuIIBaseline` → `xm5Baseline`, `OutputProfile.chuII` → `.xm5`, `chu(...)` → `musicPreset(...)`, preset `"Sony XM5 — Natural (Harman)"`, remove stale Moondrop Chu II comment block in `EQPreset.swift`, update all `Sources/` refs.
  - *Graveyard:* `chuIIBaseline`, `\.chuII\b`, `Moondrop`, `Chu II`
- [ ] **Slice 7 — Residual dead-code & orphan sweep:** Remove any leftover unused helpers, unread `UserDefaults` keys, or unreferenced resources across surviving files.
- [ ] **Slice 8 — Docs, `Info.plist`, & Entitlements sync:** Sync `README.md`, `PRIVACY.md`, `THIRD-PARTY.md`, `LICENSE`, `Info.plist`, `Poise.entitlements` 1:1 with the final codebase (preserve Göktürk Göcen MIT co-copyright & Discogs-EffNet CC BY-NC-SA 4.0 notices).

## Workflow 3 & Merge Gate
- Parallel 4-auditor read-only adversarial audit (`adversarial_audit.py`) → structured verdict (`ACCEPT` / `ACCEPT WITH CONDITIONS` / `REJECT`).
- Owner confirms clean-room `./build.sh` and live listening test before removing `CLEANUP_PLAN.md` and merging `cleanup/poise` → `main`.
