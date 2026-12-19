# Poise Privacy Policy

Last updated: December 19, 2026

Poise is a system-wide equalizer for macOS. The app is designed to process audio locally and minimize the data it handles.

## Audio processing

Poise requests Audio Recording permission so it can capture system audio, apply equalization, and immediately play the processed signal through the active output device. Audio is processed in memory on the Mac. Poise does not record audio to disk, upload audio, or share audio with the developer or third parties.

## Now-playing information

When automatic preset selection is enabled, Poise may read the title, artist, playback state, and album artwork of the media currently playing in supported apps and browsers. Depending on the selected integration, this information may be obtained through macOS Automation, the Spotify Web API, MusicBrainz, or the Apple iTunes Search API.

Track and artist names may be sent to MusicBrainz and the Apple iTunes Search API to look up genre and artwork metadata. These services process requests under their own privacy policies and terms. Poise does not operate an analytics or tracking server and the developer does not receive these requests.

In builds that include the optional local classifier and Mix-Fixer engine, Poise can analyze short audio windows locally on the Mac. This analysis occurs entirely on-device and no audio is transmitted. The Mac App Store build does not include these models and falls back to catalog lookup and a general sound profile instead.

## Spotify integration

Spotify integration is optional (development build only). Users provide their own Spotify Client ID and authorize access through Spotify OAuth. Access and refresh tokens are stored in the macOS Keychain under `com.12ohan.Poise`. Poise uses them to read current playback and queue information. Disconnecting Spotify from Poise removes the stored access and refresh tokens; the non-secret Client ID remains locally stored to make reconnection easier.

## Storage

Poise stores language, preset, automatic-mode, and launch-at-login preferences locally. Spotify credentials and tokens are stored in the macOS Keychain. The app does not include advertising, third-party analytics, behavioral tracking, or a developer-operated cloud account.

## Data retention and deletion

Poise does not retain audio recordings or maintain a developer-accessible user database. Local preferences can be removed by deleting the app's container or preferences. Spotify credentials can be deleted by using the disconnect action in Poise or Keychain Access.

## Contact

Questions and privacy requests can be submitted through the public project support page:

https://github.com/12ohan/Poise/issues

## Changes

Material changes to this policy will be published in this file with an updated revision date.
