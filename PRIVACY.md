# Poise Privacy Policy

Last updated: December 21, 2026

Poise is a system-wide equalizer for macOS. The app is designed to process audio locally and minimize the data it handles.

## Audio processing

Poise requests Audio Recording permission so it can capture system audio, apply equalization, and immediately play the processed signal through the active output device. Audio is processed in memory on the Mac. Poise does not record audio to disk, upload audio, or share audio with the developer or third parties.

## Now-playing information

When automatic preset selection is enabled, Poise may read the title, artist, playback state, and album artwork of the media currently playing in supported apps and browsers (Spotify, Apple Music, and regular YouTube tabs in Chrome, Safari, Arc, Brave, and Edge). Depending on the active source, this information may be obtained through in-process macOS Automation (`OSAKit`), macOS media playback notifications, the Spotify Web API, MusicBrainz, or the Apple iTunes Search API.

Track and artist names may be sent to MusicBrainz and the Apple iTunes Search API to look up genre and artwork metadata. These services process requests under their own privacy policies and terms. Poise does not operate an analytics or tracking server and the developer does not receive these requests.

For catalog misses, unreadable browser or media-player sources, speech detection, and Mix-Fixer tonal balancing, Poise analyzes short audio windows locally on your Mac using the on-device **Discogs-EffNet** classifier, Apple SoundAnalysis, and (when installed) the local **Mix-Fixer** CoreML model. All audio analysis runs entirely on-device and zero audio leaves your Mac.

## Spotify integration

Spotify integration is optional. Users provide their own Spotify Client ID and authorize access through Spotify OAuth (PKCE) via a local loopback callback (`http://127.0.0.1:38123/cb`). The Client ID and access/refresh tokens are stored in the macOS Keychain under service `com.12ohan.Poise`. Poise uses them to read current playback and queue information for next-track pre-fetching. Disconnecting Spotify from Poise removes the stored access and refresh tokens; the non-secret Client ID remains stored in Keychain to make reconnection easier.

## Storage and local logs

Poise stores local preferences (EQ on/off, active preset, Mix-Fixer state and strength, ISO 226 loudness compensation, Sony WH-1000XM5 seal trim, per-output device opt-in UIDs, per-track pinned presets, onboarding state, and launch-at-login registration) in macOS `UserDefaults` (automatic preset mode starts on at launch and can be toggled in the popover). Spotify credentials and tokens are stored in the macOS Keychain under `com.12ohan.Poise`.

Poise also writes two local diagnostic logs solely on your Mac (written automatically while Mix-Fixer and automatic preset mode are active; never uploaded):
- `~/Library/Logs/Poise/ane_telemetry.jsonl` (rotated to `ane_telemetry.prev.jsonl` at 10 MB) — Mix-Fixer performance telemetry (inference latency, compute-plan backend shares, GPU power/throttle counters, memory footprint, thermal state, and applied EQ gains; contains no audio and no track titles or artists).
- `~/Library/Application Support/Poise/detection.log` (trimmed around 200 KB) — local source-detection status transitions containing only app bundle identifiers and statuses (never track titles or artists).

The app does not include advertising, third-party analytics, behavioral tracking, or a developer-operated cloud account.

## Data retention and deletion

Poise does not retain audio recordings or maintain a developer-accessible user database. Local preferences can be removed with `defaults delete com.12ohan.Poise`, and local diagnostic logs can be deleted from `~/Library/Logs/Poise/` and `~/Library/Application Support/Poise/`. Spotify credentials can be deleted by using the disconnect action in Poise or removing `com.12ohan.Poise` entries in Keychain Access.

## Contact

Questions and privacy requests can be submitted through the public project support page:

https://github.com/12ohan/Poise/issues

## Changes

Material changes to this policy will be published in this file with an updated revision date.
