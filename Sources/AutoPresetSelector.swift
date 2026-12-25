import AppKit
import Foundation

/// Minimal audio target interface used by `AutoPresetSelector`, allowing `AudioEngine`
/// in production and lightweight fakes in automated tests.
@available(macOS 14.2, *)
@MainActor
protocol PresetAudioTarget: AnyObject {
    var activePreset: EQPreset { get set }
    var isMusicPresetActive: Bool { get }
    var analysisRingHandle: (ring: AnalysisRingBuffer, sampleRate: Double)? { get }
}

@available(macOS 14.2, *)
extension AudioEngine: PresetAudioTarget {}

/// Orchestrates Now-Playing detection → genre lookup → preset selection.
///
/// Three complementary paths coexist:
///   1. Spotify Web API mode (when user has connected Spotify Premium):
///      - Reads the queue to PRE-FETCH the next track's genre while the current one
///        plays, triggered immediately by `PlaybackStateChanged` notifications.
///   2. Event-driven native players (Spotify without OAuth & Apple Music):
///      - Subscribes to `DistributedNotificationCenter` (`com.spotify.client.PlaybackStateChanged`
///        and `com.apple.Music.playerInfo`) for zero-polling instant metadata updates,
///        with at most a single one-shot in-process `OSAScript` (`OSAKit`) query on initial attach.
///   3. Active browser tabs (Chrome, Arc, Brave, Edge, Safari):
///      - Queried via in-process `OSAScript` (`OSAKit`) ONLY when that exact browser is actively
///        outputting Core Audio, with 4–5 s polling backoff (re-checked early on
///        `notifyAudioTrackBoundary()`).
///
/// Polling is suspended completely while the screen is locked or the display/system sleeps;
/// passive distributed player notifications continue switching presets while locked or display-off
/// (with artwork fetches suppressed and Core Audio confirmation required), and stop completely
/// on system sleep.
@available(macOS 14.2, *)
@MainActor
final class AutoPresetSelector {
    static let screenLockedNotification = Notification.Name("com.apple.screenIsLocked")
    static let screenUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")

    private final class ObserverBag: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(center: NotificationCenter, token: NSObjectProtocol)] = []

        func add(center: NotificationCenter, token: NSObjectProtocol) {
            lock.lock()
            entries.append((center, token))
            lock.unlock()
        }

        func removeAll() {
            lock.lock()
            let current = entries
            entries.removeAll()
            lock.unlock()
            for entry in current {
                entry.center.removeObserver(entry.token)
            }
        }

        deinit {
            removeAll()
        }
    }

    private struct CachedEventTrack {
        let track: NowPlayingTrack
        let receivedAt: Date
    }

    private let audio: PresetAudioTarget
    private let providers: [NowPlayingProvider]
    private let sourceCandidatesProvider: () -> [(bundle: String, priority: Int)]
    private let nowProvider: () -> Date
    private let skipNetworkLookups: Bool
    private let startPollingLoop: Bool
    private let spotifyConnectedProvider: (() -> Bool)?
    private let spotifyCurrentlyPlayingProvider: (@MainActor () async -> NowPlayingSnapshot?)?
    private let spotifyQueueProvider: (@MainActor () async -> QueueSnapshot?)?
    private let artworkFetcher: (@Sendable (String, String) async -> String?)?
    private let observerBag = ObserverBag()
    private let genreLookup = GenreLookupService()
    private let musicBrainz = MusicBrainzService()

    // Audio-content genre classifier (SoundAnalysis + local Discogs-EffNet CoreML).
    // Shared load task guarantees concurrent callers await one single load (RT-7).
    private var genreClassifier: GenreClassifier?
    private var classifierLoadTask: Task<GenreClassifier?, Never>?
    private var resolveTask: Task<Void, Never>?
    private var spotifyAPITask: Task<Void, Never>?
    private var spotifyAPITaskID: UUID?
    private var prefetchTask: Task<Void, Never>?
    private var speechMonitorTask: Task<Void, Never>?
    private var speechOverrideOriginalPreset: EQPreset?

    // Lifecycle suspension flags (screen lock / system sleep / display sleep).
    private(set) var isScreenLocked: Bool = false
    private(set) var isSystemAsleep: Bool = false
    private(set) var isDisplayAsleep: Bool = false
    var isSuspended: Bool { isScreenLocked || isSystemAsleep || isDisplayAsleep }

    // Event-driven player state & browser polling backoff caches.
    private var cachedEventTracks: [String: CachedEventTrack] = [:]
    private var eventDrivenInitialQueryDone: Set<String> = []
    private var eventDrivenPausedBundles: Set<String> = []
    private var eventDrivenEpoch: [String: UInt64] = [:]
    private var lastBrowserPollAt: [String: Date] = [:]
    private var cachedBrowserTracks: [String: NowPlayingTrack] = [:]
    private var lastActiveSourceBundle: String?
    private var lastSpotifyAPIPollAt: Date = .distantPast
    private var isTickRunning: Bool = false

    /// Set by StatusBarController when Mix-Fixer's audio-driven track-boundary detector is active,
    /// gating unreadable-browser re-classification behind real track changes (E2E-7 / Report 2 #2).
    var externalBoundaryDetectorActive: Bool = false

    // Spotify OAuth / Web API queue pre-fetch
    lazy var spotifyAuth = SpotifyAuth()
    private lazy var spotifyAPI = SpotifyAPI(auth: spotifyAuth)
    private var isSpotifyWebAPIConnected: Bool {
        if let provider = spotifyConnectedProvider { return provider() }
        return !skipNetworkLookups && spotifyAuth.isConnected
    }

    private var task: Task<Void, Never>?
    private var lastTrackIdentity: String?
    private(set) var lastDetection: String = "—"
    private(set) var lastArtworkURL: String?

    // Structured detection state — the source of truth for the UI.
    private(set) var lastArtist: String?
    private(set) var lastTitle: String?
    private(set) var lastSourceApp: String?          // "Spotify", "Apple Music", "Chrome" …
    private(set) var lastSourceKind: DetectionSourceKind?
    private(set) var lastStatus: DetectionStatus = .idle
    /// UI-only label used when the local classifier cannot make a trustworthy choice.
    /// The neutral preset remains active instead of presenting a fabricated genre.
    private(set) var lastGenreLabelOverride: String?

    /// Drops the memo of what is playing so the next poll resolves it again. Used after a
    /// pin changes, so the new curve lands without waiting for the track to change.
    func forgetCurrentTrack() {
        lastTrackIdentity = nil
        resolveTask?.cancel()
        resolveTask = nil
        cancelSpotifyAPITask()
        audioClassifyTask?.cancel()
        audioClassifyTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        speechMonitorTask?.cancel()
        speechMonitorTask = nil
        speechOverrideOriginalPreset = nil
        nextTrackID = nil
        nextTrackPreset = nil
        nextTrackInfo = nil
        lastSpotifyAPIPollAt = .distantPast
        if cachedEventTracks.isEmpty {
            eventDrivenInitialQueryDone.removeAll()
        }
        if cachedBrowserTracks.isEmpty {
            lastBrowserPollAt.removeAll()
        }
    }

    /// Invoked when Mix-Fixer's audio-driven change-point detector detects a new track boundary
    /// (silence gap or sustained 6 s spectral shift), re-triggering unreadable-browser analysis
    /// and expiring active browser tab-polling backoff so YouTube track changes are caught
    /// without 1 s browser hammering (E2E-7 / Report 2 #2).
    func notifyAudioTrackBoundary() {
        guard enabled, !isSuspended else { return }
        let hadBrowserBackoff = !lastBrowserPollAt.isEmpty
        lastBrowserPollAt.removeAll()
        if hadBrowserBackoff && task != nil {
            Task { [weak self] in await self?.tick() }
        }
        if let bundle = unreadableSourceBundle {
            unreadableVoiceStreak = 0
            scheduleUnreadableAudioClassification(for: bundle, delaySeconds: 3.5)
        } else if lastStatus == .playing, let identity = lastTrackIdentity {
            let basePreset = speechOverrideOriginalPreset ?? audio.activePreset
            scheduleSpeechMonitor(identity: identity, resolvedPreset: basePreset)
        }
    }

    /// Record a resolved now-playing track structurally for the view.
    private func markResolved(app: String, artist: String, title: String, kind: DetectionSourceKind?) {
        lastSourceApp = app; lastArtist = artist; lastTitle = title
        lastSourceKind = kind; lastStatus = .playing
        lastGenreLabelOverride = nil
    }

    /// Pre-fetched preset for whatever Spotify will play after the current track.
    /// Filled when we read the queue; consumed when a track change is detected.
    private var nextTrackID: String?
    private var nextTrackPreset: EQPreset?
    private var nextTrackInfo: String?

    var onStatusChange: (() -> Void)?

    /// Core Audio source-monitor tick interval (pure in-process CoreAudio read; zero AppleScript
    /// when idle, locked, asleep, or playing event-driven native players).
    private let appleScriptPollInterval: TimeInterval = 1.0
    /// Backoff between AppleScript tab re-reads while a browser track is already resolved.
    let browserResolvedPollInterval: TimeInterval = 4.0
    /// Backoff between AppleScript tab re-reads while an active browser has no readable YouTube tab.
    let browserUnreadablePollInterval: TimeInterval = 5.0
    /// Safety refresh interval for Spotify Web API while the same track remains active.
    private let spotifyAPIBackoffInterval: TimeInterval = 8.0

    var enabled: Bool = false {
        didSet {
            if enabled {
                if !isSuspended { startPolling() }
            } else {
                stopPolling()
            }
        }
    }

    private static func queryCurrentScreenLockedState() -> Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    convenience init(audio: AudioEngine) {
        self.init(
            audio: audio as PresetAudioTarget,
            providers: [
                SpotifyProvider(),
                MusicProvider(),
                ChromeProvider(),
                ArcProvider(),
                BraveProvider(),
                EdgeProvider(),
                SafariProvider(),
            ],
            sourceCandidatesProvider: AudioSourceMonitor.currentSourceCandidates,
            nowProvider: Date.init,
            distributedNotificationCenter: DistributedNotificationCenter.default(),
            workspaceNotificationCenter: NSWorkspace.shared.notificationCenter,
            skipNetworkLookups: false,
            initialScreenLocked: Self.queryCurrentScreenLockedState(),
            startPollingLoop: true
        )
    }

    init(
        audio: PresetAudioTarget,
        providers: [NowPlayingProvider],
        sourceCandidatesProvider: @escaping () -> [(bundle: String, priority: Int)] = AudioSourceMonitor.currentSourceCandidates,
        nowProvider: @escaping () -> Date = Date.init,
        distributedNotificationCenter: NotificationCenter? = DistributedNotificationCenter.default(),
        workspaceNotificationCenter: NotificationCenter? = NSWorkspace.shared.notificationCenter,
        skipNetworkLookups: Bool = false,
        initialScreenLocked: Bool = false,
        startPollingLoop: Bool = true,
        spotifyConnectedProvider: (() -> Bool)? = nil,
        spotifyCurrentlyPlayingProvider: (@MainActor () async -> NowPlayingSnapshot?)? = nil,
        spotifyQueueProvider: (@MainActor () async -> QueueSnapshot?)? = nil,
        artworkFetcher: (@Sendable (String, String) async -> String?)? = nil
    ) {
        self.audio = audio
        self.providers = providers
        self.sourceCandidatesProvider = sourceCandidatesProvider
        self.nowProvider = nowProvider
        self.skipNetworkLookups = skipNetworkLookups
        self.isScreenLocked = initialScreenLocked
        self.startPollingLoop = startPollingLoop
        self.spotifyConnectedProvider = spotifyConnectedProvider
        self.spotifyCurrentlyPlayingProvider = spotifyCurrentlyPlayingProvider
        self.spotifyQueueProvider = spotifyQueueProvider
        self.artworkFetcher = artworkFetcher
        installObservers(
            distributedCenter: distributedNotificationCenter,
            workspaceCenter: workspaceNotificationCenter
        )
    }

    private func installObservers(
        distributedCenter: NotificationCenter?,
        workspaceCenter: NotificationCenter?
    ) {
        if let dc = distributedCenter {
            let lockToken = dc.addObserver(
                forName: Self.screenLockedNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                Self.deliverOnMain { self.updateSuspensionState(screenLocked: true) }
            }
            observerBag.add(center: dc, token: lockToken)

            let unlockToken = dc.addObserver(
                forName: Self.screenUnlockedNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                Self.deliverOnMain {
                    self.updateSuspensionState(screenLocked: false, systemAsleep: false, displayAsleep: false)
                }
            }
            observerBag.add(center: dc, token: unlockToken)

            for name in [
                DistributedPlayerNotification.spotifyNotificationName,
                DistributedPlayerNotification.appleMusicNotificationName,
            ] {
                let token = dc.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                    guard let self,
                          let event = DistributedPlayerNotification.parse(
                            name: note.name.rawValue,
                            userInfo: note.userInfo
                          ) else { return }
                    Self.deliverOnMain { self.handleDistributedPlayerEvent(event) }
                }
                observerBag.add(center: dc, token: token)
            }
        }

        if let wc = workspaceCenter {
            let sysSleepToken = wc.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                Self.deliverOnMain { self.updateSuspensionState(systemAsleep: true) }
            }
            observerBag.add(center: wc, token: sysSleepToken)

            let sysWakeToken = wc.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                Self.deliverOnMain { self.updateSuspensionState(systemAsleep: false) }
            }
            observerBag.add(center: wc, token: sysWakeToken)

            let dispSleepToken = wc.addObserver(
                forName: NSWorkspace.screensDidSleepNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                Self.deliverOnMain { self.updateSuspensionState(displayAsleep: true) }
            }
            observerBag.add(center: wc, token: dispSleepToken)

            let dispWakeToken = wc.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                Self.deliverOnMain { self.updateSuspensionState(displayAsleep: false) }
            }
            observerBag.add(center: wc, token: dispWakeToken)
        }
    }

    private nonisolated static func deliverOnMain(_ block: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(block)
        } else {
            Task { @MainActor in block() }
        }
    }

    private func bumpEventDrivenEpoch(for bundleID: String) {
        eventDrivenEpoch[bundleID, default: 0] &+= 1
    }

    private func bumpAllEventDrivenEpochs() {
        for bundleID in Set(eventDrivenEpoch.keys).union(DistributedPlayerNotification.eventDrivenBundleIDs) {
            eventDrivenEpoch[bundleID, default: 0] &+= 1
        }
    }

    private func cancelSpotifyAPITask() {
        spotifyAPITask?.cancel()
        spotifyAPITask = nil
        spotifyAPITaskID = nil
    }

    private func startSpotifyAPITask() -> Task<Void, Never> {
        cancelSpotifyAPITask()
        let runID = UUID()
        spotifyAPITaskID = runID
        let created = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.spotifyAPITaskID == runID {
                    self.spotifyAPITask = nil
                    self.spotifyAPITaskID = nil
                }
            }
            await self.tickSpotifyAPI(runID: runID)
        }
        spotifyAPITask = created
        return created
    }

    private func updateSuspensionState(
        screenLocked: Bool? = nil,
        systemAsleep: Bool? = nil,
        displayAsleep: Bool? = nil
    ) {
        let wasSuspended = isSuspended
        let wasSystemAsleep = isSystemAsleep
        if let screenLocked { isScreenLocked = screenLocked }
        if let systemAsleep { isSystemAsleep = systemAsleep }
        if let displayAsleep { isDisplayAsleep = displayAsleep }
        let nowSuspended = isSuspended

        if nowSuspended != wasSuspended {
            if nowSuspended {
                suspendPolling()
            } else {
                resumeAfterSuspension()
            }
        } else if !wasSystemAsleep && isSystemAsleep {
            // Escalating from lock/display-sleep to full system sleep must cancel any
            // passive push-initiated work (F-01 Option B).
            suspendPolling()
        }
    }

    private func suspendPolling() {
        task?.cancel()
        task = nil
        resolveTask?.cancel()
        resolveTask = nil
        cancelSpotifyAPITask()
        audioClassifyTask?.cancel()
        audioClassifyTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        speechMonitorTask?.cancel()
        speechMonitorTask = nil
        speechOverrideOriginalPreset = nil
        unreadableClassifyTask?.cancel()
        unreadableClassifyTask = nil
        unreadableClassifyRunID = nil
        DetectionLog.note("suspended locked=\(isScreenLocked) sysSleep=\(isSystemAsleep) dispSleep=\(isDisplayAsleep)")
    }

    private func resumeAfterSuspension() {
        forgetTrackIdentity()
        cancelUnreadableClassification()
        cancelSpotifyAPITask()
        prefetchTask?.cancel()
        prefetchTask = nil
        nextTrackID = nil
        nextTrackPreset = nil
        nextTrackInfo = nil
        cachedEventTracks.removeAll()
        eventDrivenInitialQueryDone.removeAll()
        eventDrivenPausedBundles.removeAll()
        bumpAllEventDrivenEpochs()
        lastBrowserPollAt.removeAll()
        cachedBrowserTracks.removeAll()
        lastActiveSourceBundle = nil
        lastSpotifyAPIPollAt = .distantPast
        DetectionLog.note("resumed")
        if enabled {
            startPolling()
        }
    }

    private func startPolling() {
        guard enabled, !isSuspended, startPollingLoop else { return }
        task?.cancel()
        task = Task { [weak self] in
            // Immediate first tick so user doesn't wait.
            await self?.tick()
            while !Task.isCancelled {
                let interval = self?.appleScriptPollInterval ?? 1.0
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled else { break }
                await self?.tick()
            }
        }
    }

    private func stopPolling() {
        task?.cancel()
        task = nil
        resolveTask?.cancel()
        resolveTask = nil
        cancelSpotifyAPITask()
        audioClassifyTask?.cancel()
        audioClassifyTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        speechMonitorTask?.cancel()
        speechMonitorTask = nil
        speechOverrideOriginalPreset = nil
        cancelUnreadableClassification()
        cachedEventTracks.removeAll()
        eventDrivenInitialQueryDone.removeAll()
        eventDrivenPausedBundles.removeAll()
        bumpAllEventDrivenEpochs()
        lastBrowserPollAt.removeAll()
        cachedBrowserTracks.removeAll()
        lastActiveSourceBundle = nil
        lastSpotifyAPIPollAt = .distantPast
        lastTrackIdentity = nil
        nextTrackID = nil
        nextTrackPreset = nil
        nextTrackInfo = nil
        lastDetection = "—"
        lastArtworkURL = nil
        lastArtist = nil; lastTitle = nil; lastSourceApp = nil
        lastSourceKind = nil; lastStatus = .idle
        lastGenreLabelOverride = nil
        onStatusChange?()
    }

    /// True while the background polling task is active (exposed for unit tests).
    var isPollingTaskActive: Bool { task != nil }

    /// Runs a single tick directly (exposed for deterministic unit tests).
    func runTickForTesting() async {
        await tick()
    }

    // MARK: - Preset resolution (catalog → audio analysis → default)

    /// Catalog resolution (no audio). Order:
    ///   0. direct genre hint (Music.app gives genre) — trust it
    ///   1. classical work markers in the TITLE — better than any catalog for this one genre
    ///   2. catalog (MusicBrainz → iTunes) WITH artist-name verification
    ///   3. the same, retried with an "Artist - Title" parsed out of the title
    /// Returns nil when the catalog can't confidently resolve → caller defers to
    /// the audio-content classifier. Used for both now-playing and prefetch.
    private func catalogPreset(artist: String, title: String, genreHint: String?) async -> (EQPreset, String)? {
        // 0. A pin is the user's own answer for this exact track, so it outranks everything
        //    below it — including a genre hint the player supplied.
        if let pinned = PinnedPresets.preset(artist: artist, title: title) {
            return (pinned, "[pinned \u{2605}]")
        }
        if let g = genreHint, !g.isEmpty, let preset = mapGenreToPreset(g) {
            return (preset, "[\(g)]")
        }
        // 1. Classical works announce themselves in the title (see `looksLikeClassicalWork`).
        //    This runs BEFORE any lookup on purpose: on a classical upload the artist field
        //    holds the performer, who is usually in no catalog at all, while the title states
        //    exactly what the piece is.
        if Self.looksLikeClassicalWork(title) {
            return (.classical, "[classical work ♯]")
        }
        // 2. Resolve the reported (artist, title). Skipped when there is no artist to look
        //    up — an artist search on an empty string is a wasted round trip through the
        //    throttle.
        guard !artist.isEmpty else {
            return await resolveFromTitleAlone(title)
        }
        switch await resolveGenre(artist: artist, title: title) {
        case .resolved(let preset, let tag):
            return (preset, tag)
        case .unavailable:
            // A source we trust could not be reached. Guessing from a weaker one, or
            // re-querying with a mangled artist name, would both just be noise — hand the
            // track to audio analysis, which needs no network and can say "I don't know".
            return nil
        case .noData:
            break
        }
        // 3. "Artist - Title" embedded in the title field. Common on YouTube where
        //    a compilation/upload channel lands in the artist field (e.g. "NEA ZIXNH") and the
        //    real artist sits inside the title ("Gary Moore - Parisienne Walkways"). Split on
        //    the first dash and retry with the artist parsed from the title.
        if let (embArtist, embTitle) = Self.splitArtistTitle(title),
           !artistNamesRoughlyMatch(embArtist, artist),   // skip if it just repeats the artist
           case .resolved(let preset, let tag) = await resolveGenre(artist: embArtist, title: embTitle) {
            return (preset, tag)
        }
        return nil
    }

    /// Looks up cover art in the background and applies it only if the same track is still
    /// playing and the display is awake/unlocked. An artist is not required: a title-only
    /// search still finds the release.
    private func fetchArtwork(artist: String, title: String, identity: String) {
        guard !isSuspended else { return }
        let customFetcher = artworkFetcher
        Task { [weak self] in
            guard let self, !self.isSuspended else { return }
            let url: String?
            if let customFetcher {
                url = await customFetcher(artist, title)
            } else {
                url = await self.genreLookup.artworkURL(artist: artist, title: title)
            }
            guard let url, !self.isSuspended, self.lastTrackIdentity == identity else { return }
            self.lastArtworkURL = url
            self.onStatusChange?()
        }
    }

    /// With a title but no artist, both readings of "A - B" are tried and the catalog's own
    /// artist verification decides which one names a real artist. Uploaders use both orders,
    /// so guessing is worse than asking twice.
    private func resolveFromTitleAlone(_ title: String) async -> (EQPreset, String)? {
        guard let (left, right) = Self.splitArtistTitle(title) else { return nil }
        for (artist, song) in [(left, right), (right, left)] {
            if case .resolved(let preset, let tag) = await resolveGenre(artist: artist, title: song) {
                return (preset, tag)
            }
        }
        return nil
    }

    /// Resolves a genre for one (artist, title) candidate, best source first:
    ///   1. MusicBrainz artist-genres — community genre votes WITH counts, count-weighted
    ///      into a family. Accurate for style and free/no-key; fixes the per-track mislabels
    ///      iTunes produces (Buckethead → "Electronic", Dire Straits → "Pop"). Spotify is NOT
    ///      used for genre — it removed `genres` from its Web API in 2024.
    ///   2. iTunes track lookup, verified against the artist name (fallback for artists
    ///      MusicBrainz doesn't cover).
    /// Returns nil if neither resolves confidently → caller defers to the audio classifier.
    /// What one (artist, title) lookup concluded.
    enum GenreResolution {
        case resolved(EQPreset, String)
        /// Every source answered and none of them recognised the track.
        case noData
        /// A source we trust more than the others could not be reached. NOT the same thing:
        /// committing to a weaker source here is how a momentary network failure becomes a
        /// wrong curve for the whole play. Bocelli is `classical` 6 / `classical crossover` 3
        /// in MusicBrainz, and one unanswered request handed him to iTunes, which says Pop.
        case unavailable
    }

    private func resolveGenre(artist: String, title: String) async -> GenreResolution {
        if skipNetworkLookups { return .noData }
        var trustedSourceFailed = false

        // Album votes before artist votes: they describe THIS record, where artist votes
        // describe a career. Tame Impala is psychedelic rock by career and dance/house on
        // "Deadbeat", and it is the record that should pick the curve. Album coverage is
        // thinner than artist coverage, so this is a preference, not a replacement.
        switch await musicBrainz.albumGenres(artist: artist, title: title) {
        case .genres(let g):
            if let (preset, top) = Self.mapWeightedGenresToPreset(g) { return .resolved(preset, "[\(top) ♪]") }
        case .unavailable: trustedSourceFailed = true
        case .none: break
        }
        switch await musicBrainz.artistGenres(name: artist) {
        case .genres(let g):
            if let (preset, top) = Self.mapWeightedGenresToPreset(g) { return .resolved(preset, "[\(top) ♪]") }
        case .unavailable: trustedSourceFailed = true
        case .none: break
        }
        // iTunes is the fallback for artists MusicBrainz does not cover — not a substitute
        // for MusicBrainz having failed to answer.
        if trustedSourceFailed { return .unavailable }
        if let hit = await genreLookup.lookup(artist: artist, title: title),
           artistNamesRoughlyMatch(hit.matchedArtist, artist) {
            // Apple's storefront taxonomy returns "World"/"Worldwide" for many regional
            // releases. That is a broad sales category, not a usable musical genre.
            let normalizedGenre = hit.genre.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalizedGenre == "world" || normalizedGenre == "worldwide"
                || normalizedGenre == "world music" {
                return .noData
            }
            if let preset = mapGenreToPreset(hit.genre) {
                return .resolved(preset, "[\(hit.genre)]")
            }
        }
        return .noData
    }

    /// True when a title carries an unambiguous classical-publishing marker. Classical
    /// uploads are the one case where the title is a better genre source than any catalog:
    /// the artist field names a performer nobody has indexed ("Johannes Helmer Pedersen"),
    /// while the title spells the work out ("Chopin: Nocturne in E-flat Major, Op. 9 No. 2").
    ///
    /// Two ways to qualify, both chosen to stay out of popular music:
    ///   • an opus or thematic-catalogue number (Op. 9, BWV 846, K. 545) — these appear
    ///     essentially nowhere else, so one is enough on its own;
    ///   • a classical form word TOGETHER WITH a movement number or a stated tonality.
    ///     The tonality alone would not do: "In A Major Way" is a soul album.
    static func looksLikeClassicalWork(_ title: String) -> Bool {
        let t = title.lowercased()
        func has(_ pattern: String) -> Bool { t.range(of: pattern, options: .regularExpression) != nil }

        // Single-letter catalogues (Mozart's K., Schubert's D.) require their period —
        // a bare "d 2" is far likelier to be anything else.
        let opusOrCatalogue = has(#"\bop(\.|us)?\s*\d"#)
            || has(#"\b(bwv|hwv|hob|woo|rv|kv)\.?\s*\d{1,4}\b"#)
            || has(#"\b[kd]\.\s*\d{1,4}\b"#)
        if opusOrCatalogue { return true }

        let formWord = has(#"\b(symphony|sonata|concerto|nocturne|prelude|etude|étude|fugue|mazurka|polonaise|rhapsody|waltz|quartet|quintet|cantata|oratorio|requiem|overture)\b"#)
        guard formWord else { return false }
        return has(#"\bno\.?\s*\d"#)
            || has(#"\bin\s+[a-h](\s*-?\s*(flat|sharp))?\s+(major|minor)\b"#)
    }

    /// Splits "Artist - Title" so a channel name sitting in the artist slot can be bypassed.
    ///
    /// Spaced separators (" - ", " – ", " — ") are tried first and are unambiguous. If none
    /// matches we fall back to a BARE dash, because plenty of uploads are titled
    /// "Artist Name-Song Title" with no spaces — without this the real artist is never
    /// looked up and the track ends up misclassified by the audio fallback.
    ///
    /// The bare-dash pass is deliberately conservative, since dashes are also part of names
    /// (Jay-Z, T-Pain, Blink-182, AC-DC). It only splits when BOTH sides are at least 3
    /// characters AND at least one side is multi-word — a hyphenated name almost never
    /// satisfies both, while "Artist Name-Song Name" reliably does.
    private static func splitArtistTitle(_ s: String) -> (artist: String, title: String)? {
        for sep in [" - ", " – ", " — "] {
            guard let r = s.range(of: sep) else { continue }
            let left = s[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
            let right = s[r.upperBound...].trimmingCharacters(in: .whitespaces)
            if left.count >= 2 && right.count >= 2 { return (left, right) }
        }
        for sep in ["-", "–", "—"] {
            guard let r = s.range(of: sep) else { continue }
            let left = s[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
            let right = s[r.upperBound...].trimmingCharacters(in: .whitespaces)
            guard left.count >= 3, right.count >= 3,
                  left.contains(" ") || right.contains(" ") else { continue }
            // A musical key is not "Artist-Title": in "Nocturne in E-flat Major" the text
            // just left of the dash is a single letter. Splitting there yielded the artist
            // query "Chopin: Nocturne in E", which then matched a metal band named Nocturne.
            if left.split(separator: " ").last?.count == 1 { continue }
            return (left, right)
        }
        return nil
    }

    /// Deferred audio-content classification. When the catalog misses, we wait a few
    /// seconds so the analysis ring fills with the CURRENT track (not the previous one's
    /// tail), then classify and apply. Keyed to `identity` so a track change cancels it.
    private var audioClassifyTask: Task<Void, Never>?

    /// Players that only ever hold a music library. On these the audio classifier is not
    /// allowed to answer `.voice`, because there it is always a misfire: the 16 Non-Music
    /// and Children's Discogs styles are where sparse acoustic material leaks — a string
    /// quartet reads as room tone — and genuine speech on these services carries a catalog
    /// genre that resolves long before analysis ever runs. A browser tab is NOT in this set:
    /// a YouTube talk really can be speech, so it keeps the voice verdict.
    static let musicOnlyBundles: Set<String> = ["com.spotify.client", "com.apple.Music"]

    /// Audio-content classification when a browser or media player produces audio
    /// whose tab/track title cannot be read (non-YouTube site or missing Automation access).
    /// Gated behind `notifyAudioTrackBoundary()` (with slow 60 s fallback only when Mix-Fixer
    /// is off) and requires >= 2 consecutive `.voice` windows before leaving a music preset (E2E-7).
    private var unreadableClassifyTask: Task<Void, Never>?
    private var unreadableClassifyRunID: UUID?
    private var unreadableSourceBundle: String?
    private var lastUnreadableClassifyAt: Date = .distantPast
    private var unreadableVoiceStreak: Int = 0

    private static let audioClassifiableUnreadableBundles: Set<String> = [
        "com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox",
        "org.videolan.vlc", "io.mpv", "com.apple.QuickTimePlayerX", "com.netflix.Netflix",
        "company.thebrowser.Browser", "com.brave.Browser", "com.microsoft.edgemac",
    ]

    private func cancelUnreadableClassification() {
        unreadableClassifyTask?.cancel()
        unreadableClassifyTask = nil
        unreadableClassifyRunID = nil
        unreadableSourceBundle = nil
        lastUnreadableClassifyAt = .distantPast
        unreadableVoiceStreak = 0
    }

    private func scheduleUnreadableAudioClassification(for bundle: String, delaySeconds: Double) {
        unreadableClassifyTask?.cancel()
        let runID = UUID()
        unreadableClassifyRunID = runID
        unreadableClassifyTask = Task { [weak self] in
            if delaySeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            }
            guard let self, !Task.isCancelled, self.enabled,
                  self.unreadableClassifyRunID == runID,
                  self.unreadableSourceBundle == bundle else { return }
            defer {
                if self.unreadableClassifyRunID == runID {
                    self.unreadableClassifyTask = nil
                    self.unreadableClassifyRunID = nil
                }
            }
            guard let handle = self.audio.analysisRingHandle else {
                self.lastUnreadableClassifyAt = Date()
                return
            }
            // Offload 768 KB ring copy + RMS calculation OFF @MainActor (E2E-5 / Report 2 #1).
            let snap: (samples: [Float], rate: Double, rms: Double)? = await Task.detached(priority: .userInitiated) {
                let count = Int(handle.sampleRate * 4.0)
                guard let samples = handle.ring.snapshotLast(count) else { return nil }
                let rms = GenreClassifier.monoRMS(samples)
                return (samples, handle.sampleRate, rms)
            }.value
            guard !Task.isCancelled, self.enabled,
                  self.unreadableClassifyRunID == runID,
                  self.unreadableSourceBundle == bundle else { return }
            guard let snap, snap.rms >= GenreClassifier.silenceRMSThreshold else {
                self.lastUnreadableClassifyAt = Date()
                return
            }
            guard let clf = await self.ensureClassifier() else {
                self.lastUnreadableClassifyAt = Date()
                return
            }
            let result = await clf.classify(samples: snap.samples, inputRate: snap.rate, allowVoice: true)
            guard !Task.isCancelled, self.enabled,
                  self.unreadableClassifyRunID == runID,
                  self.unreadableSourceBundle == bundle else { return }
            self.lastUnreadableClassifyAt = Date()
            if let r = result, r.isReliable {
                if r.family == .voice {
                    // E2E-7: Require >= 2 consecutive .voice windows before leaving an active music preset
                    // so 4 s acapella breaks never drop XM5 EQ or Mix-Fixer mid-song.
                    if self.audio.isMusicPresetActive && self.audio.activePreset != .flat {
                        self.unreadableVoiceStreak += 1
                        if self.unreadableVoiceStreak < 2 {
                            self.unreadableClassifyTask = nil
                            self.unreadableClassifyRunID = nil
                            self.scheduleUnreadableAudioClassification(for: bundle, delaySeconds: 6.0)
                            return
                        }
                    }
                    self.applyIfChanged(.voice)
                } else {
                    self.unreadableVoiceStreak = 0
                    self.applyIfChanged(r.family.preset)
                }
                self.lastGenreLabelOverride = nil
                self.lastSourceKind = .analyzed
                self.lastDetection = String(format: "%@ [%@ · %.0f%%] → %@",
                                            self.shortAppName(bundle), r.topStyle,
                                            Double(r.confidence * 100), r.family.preset.name)
            } else {
                self.unreadableVoiceStreak = 0
                // Uncertain/transitional audio: return to neutral XM5 baseline if we were in `.voice`.
                if self.audio.activePreset == .voice {
                    self.applyIfChanged(.natural)
                }
                self.lastGenreLabelOverride = "Genre uncertain"
                self.lastSourceKind = .analyzed
                self.lastDetection = "\(self.shortAppName(bundle)) [analysis uncertain] → \(self.audio.activePreset.name)"
            }
            self.onStatusChange?()
        }
    }

    /// Lightweight continuous SoundAnalysis speech hysteresis monitor for readable players
    /// (Spotify, Apple Music, YouTube) so podcasts — including intro-jingle podcasts —
    /// transition cleanly to `.voice` after >= 2 consecutive speech windows (E2E-6).
    private func scheduleSpeechMonitor(identity: String, resolvedPreset: EQPreset, isPinned: Bool = false) {
        speechMonitorTask?.cancel()
        speechMonitorTask = nil
        speechOverrideOriginalPreset = nil
        guard !isPinned, resolvedPreset != .voice, resolvedPreset != .flat else { return }

        speechMonitorTask = Task { [weak self] in
            var speechStreak = 0
            var musicStreak = 0
            // Initial delay allows intro jingles (4.5..10 s) to finish before probing speech.
            var delaySec: Double = 10.0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
                guard let self, !Task.isCancelled, self.enabled, !self.isSystemAsleep,
                      self.lastTrackIdentity == identity else { return }
                guard let handle = self.audio.analysisRingHandle else {
                    delaySec = 10.0
                    continue
                }
                let gate = await Task.detached(priority: .utility) { () -> GenreClassifier.SpeechGateResult? in
                    let count = Int(handle.sampleRate * 3.5)
                    guard let samples = handle.ring.snapshotLast(count) else { return nil }
                    guard GenreClassifier.monoRMS(samples) >= GenreClassifier.silenceRMSThreshold else { return nil }
                    return GenreClassifier.runSpeechGate(samples: samples, inputRate: handle.sampleRate)
                }.value
                guard !Task.isCancelled, self.enabled, !self.isSystemAsleep, self.lastTrackIdentity == identity else { return }

                if let gate {
                    if gate.isSpeech {
                        speechStreak += 1
                        musicStreak = 0
                        if speechStreak >= 2 {
                            if self.audio.activePreset != .voice {
                                self.speechOverrideOriginalPreset = resolvedPreset
                                self.applyIfChanged(.voice)
                                self.lastDetection = "\(self.lastSourceApp ?? "Audio"): \(self.lastTitle ?? "") [Speech] → \(EQPreset.voice.name)"
                                self.onStatusChange?()
                            }
                            delaySec = 15.0
                        } else {
                            // First speech window detected: confirm quickly 6 s later.
                            delaySec = 6.0
                        }
                    } else if gate.isClearMusic {
                        speechStreak = 0
                        musicStreak += 1
                        if self.speechOverrideOriginalPreset != nil && musicStreak >= 2 {
                            let restore = self.speechOverrideOriginalPreset ?? resolvedPreset
                            self.speechOverrideOriginalPreset = nil
                            self.applyIfChanged(restore)
                            self.onStatusChange?()
                        }
                        delaySec = (self.speechOverrideOriginalPreset != nil) ? 6.0 : 20.0
                    } else {
                        speechStreak = 0
                        musicStreak = 0
                        delaySec = 15.0
                    }
                } else {
                    delaySec = 12.0
                }
            }
        }
    }

    private func scheduleAudioClassification(identity: String, displayPrefix: String,
                                             allowVoice: Bool) {
        audioClassifyTask?.cancel()
        let prefix = displayPrefix
        audioClassifyTask = Task { [weak self] in
            // Let ~4.5s of the current track accumulate in the analysis ring.
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard let self, !Task.isCancelled, self.enabled, !self.isSystemAsleep else { return }
            guard self.lastTrackIdentity == identity else { return }   // track changed → abort
            guard let handle = self.audio.analysisRingHandle else { return }
            // Offload 768 KB ring snapshot + RMS check OFF @MainActor (E2E-5 / Report 2 #1).
            let snap: (samples: [Float], rate: Double, rms: Double)? = await Task.detached(priority: .userInitiated) {
                let count = Int(handle.sampleRate * 4.0)
                guard let samples = handle.ring.snapshotLast(count) else { return nil }
                let rms = GenreClassifier.monoRMS(samples)
                return (samples, handle.sampleRate, rms)
            }.value
            guard !Task.isCancelled, self.enabled, !self.isSystemAsleep, self.lastTrackIdentity == identity else { return }
            // E2E-5: Never classify digital silence as EDM; stay neutral and let speech monitor track playback.
            guard let snap, snap.rms >= GenreClassifier.silenceRMSThreshold else { return }

            guard let clf = await self.ensureClassifier() else {
                guard !Task.isCancelled, self.enabled, !self.isSystemAsleep, self.lastTrackIdentity == identity else { return }
                self.applyIfChanged(.natural)
                self.lastDetection = "\(prefix) [no catalog, no classifier] → \(EQPreset.natural.name)"
                self.lastSourceKind = .catalog
                self.scheduleSpeechMonitor(identity: identity, resolvedPreset: .natural)
                self.onStatusChange?()
                return
            }
            let result = await clf.classify(samples: snap.samples, inputRate: snap.rate, allowVoice: allowVoice)
            guard !Task.isCancelled, self.enabled, !self.isSystemAsleep, self.lastTrackIdentity == identity else { return }
            guard let r = result, r.isReliable else {
                self.applyIfChanged(.natural)
                self.lastGenreLabelOverride = "Genre uncertain"
                self.lastDetection = "\(prefix) [analysis uncertain] → \(EQPreset.natural.name)"
                self.lastSourceKind = .analyzed
                self.scheduleSpeechMonitor(identity: identity, resolvedPreset: .natural)
                self.onStatusChange?()
                return
            }
            self.applyIfChanged(r.family.preset)
            self.lastGenreLabelOverride = nil
            self.lastDetection = String(format: "%@ [%@ · %.0f%%] → %@",
                                        prefix, r.topStyle, Double(r.confidence * 100), r.family.preset.name)
            self.lastSourceKind = .analyzed   // artist/title/app already set when analysis was scheduled
            self.scheduleSpeechMonitor(identity: identity, resolvedPreset: r.family.preset)
            self.onStatusChange?()
        }
    }

    /// RT-7: Shared `classifierLoadTask` ensures concurrent callers await the single load instead
    /// of receiving `nil` during Discogs-EffNet's ~870 ms initialization.
    private func ensureClassifier() async -> GenreClassifier? {
        if let c = genreClassifier { return c }
        if let existing = classifierLoadTask { return await existing.value }
        let resDir = Bundle.main.resourceURL
        let task = Task.detached(priority: .userInitiated) {
            GenreClassifier(resourceDir: resDir)
        }
        classifierLoadTask = task
        let loaded = await task.value
        genreClassifier = loaded
        if loaded == nil { classifierLoadTask = nil }
        return loaded
    }

    // MARK: - Distributed media notifications (zero-polling Spotify & Apple Music)

    private static func eventDrivenPriority(for bundleID: String) -> Int {
        switch bundleID {
        case "com.spotify.client": return 100
        case "com.apple.Music":    return 95
        default:                   return 0
        }
    }

    func handleDistributedPlayerEvent(_ event: DistributedPlayerEvent) {
        // F-01 Option B: Passive push notifications continue switching presets while locked
        // or display-off (headphone listening), and stop completely on system sleep.
        guard enabled, !isSystemAsleep else { return }
        let now = nowProvider()

        switch event {
        case .playing(let track):
            let bundle = track.sourceBundleID
            bumpEventDrivenEpoch(for: bundle)
            cachedEventTracks[bundle] = CachedEventTrack(track: track, receivedAt: now)
            eventDrivenInitialQueryDone.insert(bundle)
            eventDrivenPausedBundles.remove(bundle)

            let candidates = activeSourceCandidates()
            // D-07: Require Core Audio confirmation before eager resolution so remote
            // Spotify Connect never flashes or triggers lookups while local audio is idle.
            guard candidates.contains(where: { $0.bundle == bundle }) else {
                DetectionLog.note("event=\(bundle) state=playing deferred(no-coreaudio)")
                return
            }

            let myPriority = Self.eventDrivenPriority(for: bundle)
            if let top = candidates.first(where: { !eventDrivenPausedBundles.contains($0.bundle) }),
               top.bundle != bundle, top.priority > myPriority {
                return
            }

            if bundle == "com.spotify.client" && isSpotifyWebAPIConnected {
                lastActiveSourceBundle = bundle
                lastSpotifyAPIPollAt = now
                DetectionLog.note("event=\(bundle) state=playing path=spotify-api")
                _ = startSpotifyAPITask()
                return
            }

            lastActiveSourceBundle = bundle
            lastAnsweredBy = bundle
            DetectionLog.note("event=\(bundle) state=playing")
            guard let pending = beginResolvingTrack(track) else { return }
            resolveTask = Task { [weak self] in
                await self?.finishResolvingTrack(
                    track,
                    identity: pending.identity,
                    app: pending.app,
                    prefix: pending.prefix,
                    allowWhileDisplaySuspended: true
                )
            }

        case .playingUnreadable(let bundleID):
            bumpEventDrivenEpoch(for: bundleID)
            cachedEventTracks.removeValue(forKey: bundleID)
            eventDrivenPausedBundles.remove(bundleID)
            eventDrivenInitialQueryDone.insert(bundleID)
            if bundleID == "com.spotify.client" {
                cancelSpotifyAPITask()
            }
            DetectionLog.note("event=\(bundleID) state=playingUnreadable")

            if lastSourceApp == shortAppName(bundleID) {
                forgetTrackIdentity()
                let appName = shortAppName(bundleID)
                let preset = mapBundleToPreset(bundleID)
                applyIfChanged(preset)
                lastSourceApp = appName
                lastArtist = nil
                lastTitle = nil
                lastArtworkURL = nil
                lastSourceKind = nil
                lastStatus = .unreadable
                lastGenreLabelOverride = nil
                lastDetection = "\(appName) → \(preset.name)"
                onStatusChange?()
            }

        case .pausedOrStopped(let bundleID):
            bumpEventDrivenEpoch(for: bundleID)
            cachedEventTracks.removeValue(forKey: bundleID)
            eventDrivenPausedBundles.insert(bundleID)
            eventDrivenInitialQueryDone.insert(bundleID)
            if bundleID == "com.spotify.client" {
                cancelSpotifyAPITask()
            }
            DetectionLog.note("event=\(bundleID) state=pausedOrStopped")

            let otherCandidates = activeSourceCandidates().filter {
                $0.bundle != bundleID && !eventDrivenPausedBundles.contains($0.bundle)
            }
            if otherCandidates.isEmpty && lastSourceApp == shortAppName(bundleID) {
                transitionToNoSource()
            }
        }
    }

    // MARK: - Main tick

    private func activeSourceCandidates() -> [(bundle: String, priority: Int)] {
        sourceCandidatesProvider().filter { $0.priority >= 0 }
    }

    private func pruneInactiveCaches(activeBundles: Set<String>) {
        let now = nowProvider()
        for bundle in Array(eventDrivenInitialQueryDone) where !activeBundles.contains(bundle) {
            eventDrivenInitialQueryDone.remove(bundle)
        }
        for bundle in Array(eventDrivenPausedBundles) where !activeBundles.contains(bundle) {
            eventDrivenPausedBundles.remove(bundle)
        }
        for (bundle, entry) in cachedEventTracks where !activeBundles.contains(bundle) {
            if now.timeIntervalSince(entry.receivedAt) >= 2.0 {
                cachedEventTracks.removeValue(forKey: bundle)
            }
        }
        for bundle in Array(lastBrowserPollAt.keys) where !activeBundles.contains(bundle) {
            lastBrowserPollAt.removeValue(forKey: bundle)
            cachedBrowserTracks.removeValue(forKey: bundle)
        }
    }

    private func tick() async {
        guard enabled, !isSuspended, !isTickRunning else { return }
        isTickRunning = true
        defer { isTickRunning = false }

        let candidates = activeSourceCandidates()

        // Gate strictly on active CoreAudio output: zero AppleScript/API calls when idle.
        guard !candidates.isEmpty else {
            pruneInactiveCaches(activeBundles: [])
            cancelSpotifyAPITask()
            lastActiveSourceBundle = nil
            lastSpotifyAPIPollAt = .distantPast
            transitionToNoSource()
            DetectionLog.note("source=nil candidates=[] answered=none status=\(lastStatus)")
            return
        }

        let activeBundles = Set(candidates.map(\.bundle))
        pruneInactiveCaches(activeBundles: activeBundles)

        let activeBundle = candidates.first(where: { !eventDrivenPausedBundles.contains($0.bundle) })?.bundle
        let sourceNote = "source=\(activeBundle ?? "nil") candidates=["
            + candidates.map { "\($0.bundle):\($0.priority)" }.joined(separator: ",") + "]"

        let previousActiveBundle = lastActiveSourceBundle
        lastActiveSourceBundle = activeBundle

        if activeBundle != "com.spotify.client" {
            cancelSpotifyAPITask()
        }

        // Spotify + Web API path — prefer this when available; gives us queue lookahead.
        if activeBundle == "com.spotify.client" && isSpotifyWebAPIConnected {
            if previousActiveBundle != "com.spotify.client" {
                lastSpotifyAPIPollAt = .distantPast
            }
            if spotifyAPITask == nil {
                let now = nowProvider()
                if now.timeIntervalSince(lastSpotifyAPIPollAt) >= spotifyAPIBackoffInterval {
                    lastSpotifyAPIPollAt = now
                    let apiTask = startSpotifyAPITask()
                    await apiTask.value
                }
            }
            DetectionLog.note("\(sourceNote) answered=\(lastAnsweredBy ?? "spotify-api") status=\(lastStatus)")
            return
        }

        await tickAppleScript(candidates: candidates)
        DetectionLog.note("\(sourceNote) answered=\(lastAnsweredBy ?? "none") status=\(lastStatus)")
    }

    // MARK: - Spotify Web API path (with pre-fetch)

    private func fetchSpotifyCurrentlyPlaying() async -> NowPlayingSnapshot? {
        if let provider = spotifyCurrentlyPlayingProvider {
            return await provider()
        }
        return await spotifyAPI.currentlyPlaying()
    }

    private func fetchSpotifyQueue() async -> QueueSnapshot? {
        if let provider = spotifyQueueProvider {
            return await provider()
        }
        return await spotifyAPI.queue()
    }

    private func tickSpotifyAPI(runID: UUID) async {
        let snapshot = await fetchSpotifyCurrentlyPlaying()
        guard !Task.isCancelled, enabled, !isSystemAsleep, spotifyAPITaskID == runID else { return }

        if let snapshot, snapshot.is_playing == false {
            bumpEventDrivenEpoch(for: "com.spotify.client")
            cachedEventTracks.removeValue(forKey: "com.spotify.client")
            eventDrivenPausedBundles.insert("com.spotify.client")
            eventDrivenInitialQueryDone.insert("com.spotify.client")
            let freshCandidates = activeSourceCandidates()
            if !isSuspended {
                await tickAppleScript(candidates: freshCandidates)
            } else if freshCandidates.filter({ !eventDrivenPausedBundles.contains($0.bundle) }).isEmpty
                        && lastSourceApp == "Spotify" {
                transitionToNoSource()
            }
            return
        }

        guard let snapshot, let item = snapshot.item else {
            let freshCandidates = activeSourceCandidates()
            if !isSuspended {
                // Premium expired? Token failed? Fall back to active-candidate event/AppleScript path.
                await tickAppleScript(candidates: freshCandidates)
            } else if freshCandidates.contains(where: { $0.bundle == "com.spotify.client" }),
                      !eventDrivenPausedBundles.contains("com.spotify.client"),
                      let cached = cachedEventTracks["com.spotify.client"] {
                // While locked/display-off, resolve from the passive push cache with zero AppleScript.
                lastAnsweredBy = "com.spotify.client"
                if let pending = beginResolvingTrack(cached.track) {
                    await finishResolvingTrack(
                        cached.track,
                        identity: pending.identity,
                        app: pending.app,
                        prefix: pending.prefix,
                        allowWhileDisplaySuspended: true
                    )
                }
            }
            return
        }

        lastAnsweredBy = "com.spotify.client"
        let trackID = item.id ?? "\(item.primaryArtist)|\(item.name)"
        cancelUnreadableClassification()

        // Track change detected.
        if trackID != lastTrackIdentity {
            lastTrackIdentity = trackID
            lastArtworkURL = isSuspended ? nil : item.artworkURL
            resolveTask?.cancel()
            resolveTask = nil
            audioClassifyTask?.cancel()
            audioClassifyTask = nil
            speechMonitorTask?.cancel()
            speechMonitorTask = nil
            speechOverrideOriginalPreset = nil
            let prefix = "Spotify: \(item.primaryArtist) — \(item.name)"

            if nextTrackID == trackID, let cached = nextTrackPreset {
                // 1. Pre-fetched preset for this track → apply instantly.
                applyIfChanged(cached)
                lastDetection = "\(prefix) [pre-fetch ✓] → \(cached.name)"
                markResolved(app: "Spotify", artist: item.primaryArtist, title: item.name, kind: .prefetch)
                scheduleSpeechMonitor(identity: trackID, resolvedPreset: cached)
            } else {
                markResolved(app: "Spotify", artist: item.primaryArtist, title: item.name, kind: .resolving)
                lastDetection = "\(prefix) [looking up…]"
                onStatusChange?()

                let resolved = await catalogPreset(artist: item.primaryArtist, title: item.name, genreHint: nil)
                // RT-7: Guard post-await so a slow lookup never overwrites a newer track or disabled Auto mode.
                guard !Task.isCancelled, enabled, !isSystemAsleep, spotifyAPITaskID == runID,
                      lastTrackIdentity == trackID else { return }

                if let (preset, tag) = resolved {
                    // 2. Catalog resolved (verified) → apply instantly.
                    applyIfChanged(preset)
                    lastDetection = "\(prefix) \(tag) → \(preset.name)"
                    let kind = DetectionSourceKind.forTag(tag)
                    markResolved(app: "Spotify", artist: item.primaryArtist, title: item.name, kind: kind)
                    scheduleSpeechMonitor(identity: trackID, resolvedPreset: preset, isPinned: kind == .pinned)
                } else {
                    // 3. Catalog miss → defer to audio-content classification.
                    lastDetection = "\(prefix) [no catalog · analyzing audio…]"
                    markResolved(app: "Spotify", artist: item.primaryArtist, title: item.name, kind: .analyzing)
                    scheduleAudioClassification(identity: trackID, displayPrefix: prefix,
                                                allowVoice: false)
                }
            }
            onStatusChange?()

            // 4. Schedule prefetch of the NEXT-after-this track (RT-7: cancel prior prefetch first).
            prefetchTask?.cancel()
            prefetchTask = nil
            nextTrackID = nil
            nextTrackPreset = nil
            nextTrackInfo = nil
            prefetchTask = Task { [weak self] in await self?.prefetchNext() }
        } else {
            // Same track — keep status fresh but don't churn.
            let lookahead = nextTrackInfo.map { "  ⤴ next: " + $0 } ?? ""
            let updated = "Spotify: \(item.primaryArtist) — \(item.name)\(lookahead)"
            if updated != lastDetection {
                lastDetection = updated
                onStatusChange?()
            }
        }
    }

    private func prefetchNext() async {
        guard let queueSnap = await fetchSpotifyQueue(),
              !Task.isCancelled, enabled, !isSystemAsleep,
              let next = queueSnap.nextTrack
        else {
            if !Task.isCancelled && enabled {
                nextTrackID = nil; nextTrackPreset = nil; nextTrackInfo = nil
            }
            return
        }
        if let (preset, _) = await catalogPreset(artist: next.primaryArtist, title: next.name, genreHint: nil) {
            guard !Task.isCancelled, enabled, !isSystemAsleep else { return }
            nextTrackID = next.id ?? "\(next.primaryArtist)|\(next.name)"
            nextTrackPreset = preset
            nextTrackInfo = "\(next.primaryArtist) — \(next.name) → \(preset.name)"
            onStatusChange?()
        } else {
            guard !Task.isCancelled, enabled else { return }
            nextTrackID = nil; nextTrackPreset = nil; nextTrackInfo = nil
        }
    }

    // MARK: - Active-candidate metadata path (event-driven + backed-off browsers)

    /// How long one source may take to answer before the loop moves on. Generous next to the
    /// 3 s Apple Event limit inside the scripts, tight next to "never".
    private static let providerReadLimit: TimeInterval = 4

    /// Which provider produced the track on the latest read, for the detection log.
    private var lastAnsweredBy: String?

    private func read(_ provider: NowPlayingProvider) async -> NowPlayingTrack? {
        await boundedRead(seconds: Self.providerReadLimit) { await provider.currentTrack() }
    }

    private func tickAppleScript(candidates: [(bundle: String, priority: Int)]) async {
        guard !candidates.isEmpty else {
            transitionToNoSource()
            return
        }

        let now = nowProvider()
        var track: NowPlayingTrack? = nil
        lastAnsweredBy = nil

        // Query ONLY providers matching active CoreAudio candidates (priority order).
        // Never scan open browsers/players that are not outputting audio.
        for candidate in candidates {
            let bundle = candidate.bundle
            guard let provider = providers.first(where: { $0.bundleID == bundle }) else {
                continue
            }

            if DistributedPlayerNotification.eventDrivenBundleIDs.contains(bundle) {
                if let cached = cachedEventTracks[bundle] {
                    track = cached.track
                    lastAnsweredBy = bundle
                    break
                }
                if eventDrivenPausedBundles.contains(bundle) {
                    continue
                }
                if !eventDrivenInitialQueryDone.contains(bundle) {
                    // One-shot query on initial attach / source transition when no notification arrived yet.
                    eventDrivenInitialQueryDone.insert(bundle)
                    let epoch = eventDrivenEpoch[bundle, default: 0]
                    let fetched = await read(provider)
                    guard enabled, !isSuspended else { return }
                    if eventDrivenEpoch[bundle, default: 0] != epoch
                        || eventDrivenPausedBundles.contains(bundle)
                        || cachedEventTracks[bundle] != nil {
                        if !eventDrivenPausedBundles.contains(bundle),
                           let newer = cachedEventTracks[bundle]?.track {
                            track = newer
                            lastAnsweredBy = bundle
                            break
                        }
                        continue
                    }
                    if let t = fetched {
                        cachedEventTracks[bundle] = CachedEventTrack(track: t, receivedAt: nowProvider())
                        track = t
                        lastAnsweredBy = bundle
                        break
                    }
                }
                continue
            }

            // Browser provider: apply polling backoff instead of hammering every 1.0 s.
            if let lastPoll = lastBrowserPollAt[bundle] {
                let cached = cachedBrowserTracks[bundle]
                let backoff = (cached != nil) ? browserResolvedPollInterval : browserUnreadablePollInterval
                if now.timeIntervalSince(lastPoll) < backoff {
                    if let cached {
                        track = cached
                        lastAnsweredBy = bundle
                        break
                    }
                    continue
                }
            }

            lastBrowserPollAt[bundle] = now
            let browserTrack = await read(provider)
            guard enabled, !isSuspended else { return }
            if let t = browserTrack {
                cachedBrowserTracks[bundle] = t
                track = t
                lastAnsweredBy = bundle
                break
            } else {
                cachedBrowserTracks.removeValue(forKey: bundle)
            }
        }

        guard enabled, !isSuspended else { return }

        if let track {
            if let pending = beginResolvingTrack(track) {
                await finishResolvingTrack(
                    track,
                    identity: pending.identity,
                    app: pending.app,
                    prefix: pending.prefix,
                    allowWhileDisplaySuspended: false
                )
            }
            return
        }

        guard let sourceBundle = candidates.first(where: { !eventDrivenPausedBundles.contains($0.bundle) })?.bundle else {
            transitionToNoSource()
            return
        }

        if Self.audioClassifiableUnreadableBundles.contains(sourceBundle) {
            let isNewBundle = (unreadableSourceBundle != sourceBundle)
            if isNewBundle {
                cancelUnreadableClassification()
                unreadableSourceBundle = sourceBundle
                applyIfChanged(.natural)
                lastGenreLabelOverride = nil
                lastSourceApp = shortAppName(sourceBundle)
                lastArtist = nil; lastTitle = nil
                lastSourceKind = .analyzing
                lastStatus = .unreadable
                lastDetection = "\(shortAppName(sourceBundle)) [analyzing audio…]"
                forgetTrackIdentity()
                scheduleUnreadableAudioClassification(for: sourceBundle, delaySeconds: 3.5)
                onStatusChange?()
            } else if !externalBoundaryDetectorActive,
                      unreadableClassifyTask == nil,
                      now.timeIntervalSince(lastUnreadableClassifyAt) >= 60.0 {
                // Slow 60 s fallback ONLY when Mix-Fixer's audio-driven boundary detector is off.
                // When Mix-Fixer is active, re-classification is triggered strictly via notifyAudioTrackBoundary().
                scheduleUnreadableAudioClassification(for: sourceBundle, delaySeconds: 0.0)
            }
            return
        }

        cancelUnreadableClassification()
        let preset = mapBundleToPreset(sourceBundle)
        let appName = shortAppName(sourceBundle)
        let nextDetection = "\(appName) → \(preset.name)  ⚠ track couldn't be read (Automation permission?)"
        let changed = (lastStatus != .unreadable || lastSourceApp != appName || lastDetection != nextDetection)
        lastDetection = nextDetection
        applyIfChanged(preset)
        lastSourceApp = appName
        lastArtist = nil; lastTitle = nil; lastSourceKind = nil; lastStatus = .unreadable
        forgetTrackIdentity()
        if changed { onStatusChange?() }
    }

    private func beginResolvingTrack(_ track: NowPlayingTrack) -> (identity: String, app: String, prefix: String)? {
        cancelUnreadableClassification()
        if track.identity == lastTrackIdentity && lastStatus == .playing { return nil }
        let identity = track.identity
        lastTrackIdentity = identity
        lastArtworkURL = nil
        resolveTask?.cancel()
        resolveTask = nil
        audioClassifyTask?.cancel()
        speechMonitorTask?.cancel()
        speechOverrideOriginalPreset = nil
        let app = shortAppName(track.sourceBundleID)
        let prefix = "\(app): \(track.artist) — \(track.title)"

        markResolved(app: app, artist: track.artist, title: track.title, kind: .resolving)
        lastDetection = "\(prefix) [looking up…]"
        onStatusChange?()

        if (artworkFetcher != nil || !skipNetworkLookups) && !isSuspended {
            fetchArtwork(artist: track.artist, title: track.title, identity: identity)
        }
        return (identity, app, prefix)
    }

    private func finishResolvingTrack(
        _ track: NowPlayingTrack,
        identity: String,
        app: String,
        prefix: String,
        allowWhileDisplaySuspended: Bool = false
    ) async {
        let resolved = await catalogPreset(artist: track.artist, title: track.title,
                                           genreHint: track.genre)
        let allowed = allowWhileDisplaySuspended ? !isSystemAsleep : !isSuspended
        guard !Task.isCancelled, enabled, allowed, lastTrackIdentity == identity else { return }

        if let (preset, tag) = resolved {
            applyIfChanged(preset)
            lastDetection = "\(prefix) \(tag) → \(preset.name)"
            let kind = DetectionSourceKind.forTag(tag)
            markResolved(app: app, artist: track.artist, title: track.title, kind: kind)
            scheduleSpeechMonitor(identity: identity, resolvedPreset: preset, isPinned: kind == .pinned)
        } else {
            lastDetection = "\(prefix) [no catalog · analyzing audio…]"
            markResolved(app: app, artist: track.artist, title: track.title, kind: .analyzing)
            scheduleAudioClassification(
                identity: identity, displayPrefix: prefix,
                allowVoice: !Self.musicOnlyBundles.contains(track.sourceBundleID))
        }
        onStatusChange?()
    }

    private func transitionToNoSource() {
        cancelUnreadableClassification()
        lastActiveSourceBundle = nil
        let changed = (lastStatus != .noSource
                       || lastSourceApp != nil
                       || lastArtist != nil
                       || lastTitle != nil
                       || lastArtworkURL != nil
                       || lastTrackIdentity != nil)
        lastDetection = "No audio source"
        lastSourceApp = nil; lastArtist = nil; lastTitle = nil
        lastArtworkURL = nil
        lastSourceKind = nil; lastStatus = .noSource
        lastGenreLabelOverride = nil
        forgetTrackIdentity()
        if changed { onStatusChange?() }
    }

    // MARK: - Common helpers

    private func forgetTrackIdentity() {
        lastTrackIdentity = nil
        resolveTask?.cancel()
        resolveTask = nil
        audioClassifyTask?.cancel()
        audioClassifyTask = nil
        speechMonitorTask?.cancel()
        speechMonitorTask = nil
        speechOverrideOriginalPreset = nil
    }

    private func applyIfChanged(_ preset: EQPreset) {
        if audio.activePreset.name != preset.name {
            audio.activePreset = preset
        }
    }

    /// Returns nil when the string matches no rule. It used to answer `.pop` for anything
    /// unrecognised, which dressed a non-answer up as a confident one — and pop is not a
    /// neutral choice, it lifts 80 Hz.
    private func mapGenreToPreset(_ genre: String?) -> EQPreset? {
        guard let raw = genre?.lowercased() else { return nil }

        // Trap / Phonk — extreme sub-bass, check before generic rap.
        if raw.contains("trap") || raw.contains("phonk")                     { return .trap }
        // Hip-hop / rap / drill
        if raw.contains("hip-hop") || raw.contains("hip hop") || raw.contains("rap")
            || raw.contains("drill")                                         { return .hipHop }
        // Drum & bass / dubstep / jungle / breakbeat / future bass
        if raw.contains("dubstep") || raw.contains("drum and bass") || raw.contains("drum & bass")
            || raw.contains("dnb")  || raw.contains("jungle")
            || raw.contains("breakbeat") || raw.contains("future bass")     { return .dnb }
        // EDM family
        if raw.contains("electronic") || raw.contains("dance") || raw.contains("edm")
            || raw.contains("house")  || raw.contains("techno")
            || raw.contains("trance") || raw.contains("synthwave")
            || raw.contains("electronica") || raw.contains("idm")            { return .edm }
        // R&B / Soul / Funk / Disco / Neo-Soul
        if raw.contains("r&b") || raw.contains("r and b") || raw.contains("rnb")
            || raw.contains("soul") || raw.contains("funk")
            || raw.contains("disco") || raw.contains("neo-soul")             { return .rnb }
        // K-Pop / J-Pop / Anime / Vocaloid
        if raw.contains("k-pop") || raw.contains("kpop") || raw.contains("k pop")
            || raw.contains("j-pop") || raw.contains("jpop")
            || raw.contains("korean") || raw.contains("japanese")
            || raw.contains("anime") || raw.contains("vocaloid")             { return .kpop }
        // Latin family
        if raw.contains("reggaeton") || raw.contains("latin")
            || raw.contains("salsa") || raw.contains("bachata")
            || raw.contains("cumbia") || raw.contains("merengue")            { return .latin }
        // Reggae / Ska / Dub / Dancehall
        if raw.contains("reggae") || raw.contains("ska")
            || raw.contains("dancehall") || raw.contains("dub")              { return .reggae }
        // Metal (check before generic rock). Removed "hardcore" — too ambiguous.
        if raw.contains("metal") || raw.contains("heavy metal")
            || raw.contains("death metal") || raw.contains("thrash")
            || raw.contains("metalcore") || raw.contains("grindcore")        { return .metal }
        // Rock — incl. punk, emo, shoegaze, grunge, post-rock
        if raw.contains("rock") || raw.contains("punk") || raw.contains("grunge")
            || raw.contains("emo") || raw.contains("shoegaze")               { return .rock }
        // Indie / alternative / hyperpop / dream pop / bedroom pop
        if raw.contains("indie") || raw.contains("alternative") || raw.contains("alt-rock")
            || raw.contains("hyperpop") || raw.contains("dream pop")
            || raw.contains("bedroom pop")                                   { return .indie }
        // Jazz family — bossa nova, big band, swing
        if raw.contains("jazz") || raw.contains("bossa nova")
            || raw.contains("big band") || raw.contains("swing")             { return .jazz }
        // Classical / film score / video game music (all orchestral / cinematic).
        if raw.contains("classical") || raw.contains("orchestral")
            || raw.contains("opera") || raw.contains("symphony")
            || raw.contains("chamber") || raw.contains("soundtrack")
            || raw.contains("score") || raw.contains("film music")
            || raw.contains("video game")                                    { return .classical }
        // Blues
        if raw.contains("blues")                                             { return .blues }
        // Acoustic / Folk / Country / Singer-songwriter / Americana / Bluegrass
        if raw.contains("acoustic") || raw.contains("folk")
            || raw.contains("country") || raw.contains("singer-songwriter")
            || raw.contains("bluegrass") || raw.contains("americana")        { return .acoustic }
        // Ambient family — downtempo, trip-hop, lo-fi, easy listening, vaporwave, chill
        if raw.contains("ambient") || raw.contains("new age")
            || raw.contains("chillout") || raw.contains("meditation")
            || raw.contains("lo-fi") || raw.contains("lofi")
            || raw.contains("downtempo") || raw.contains("trip-hop")
            || raw.contains("trip hop") || raw.contains("easy listening")
            || raw.contains("vaporwave") || raw.contains("chill")            { return .ambient }
        // World / ethnic — Celtic, Flamenco, traditional
        if raw.contains("world") || raw.contains("ethnic")
            || raw.contains("worldbeat") || raw.contains("traditional")
            || raw.contains("flamenco") || raw.contains("celtic")            { return .world }
        // Spoken / podcast / audiobook / comedy / children's content
        if raw.contains("spoken") || raw.contains("audiobook")
            || raw.contains("podcast") || raw.contains("comedy")
            || raw.contains("speech") || raw.contains("children")            { return .voice }
        // Generic pop LAST. Every compound containing "pop" — k-pop, dream pop, bedroom pop,
        // synth-pop — is claimed by a rule above, so reaching here means plain pop. This rule
        // has to be explicit now: pop used to be the function's fallback return, so removing
        // that fallback silently stopped "Pop" from mapping to anything at all.
        if raw.contains("pop")                                               { return .pop }
        return nil
    }

    /// Granular genre tags ("avant-garde metal", "dance pop", "instrumental rock", …) →
    /// preset family. Each artist tag is matched against the FIRST rule it satisfies.
    /// Rule ORDER matters: more specific / less-ambiguous families first, and `.pop`
    /// precedes `.edm`/`.rock` so compounds like "dance pop" / "art pop" / "synth-pop"
    /// resolve to pop instead of EDM. Used to score MusicBrainz's count-weighted votes.
    private static let genreKeywordRules: [(EQPreset, [String])] = [
        (.trap,      ["trap", "phonk"]),
        (.hipHop,    ["hip hop", "hip-hop", "rap", "drill"]),
        (.dnb,       ["drum and bass", "drum & bass", "dnb", "dubstep", "jungle", "breakbeat", "breakcore"]),
        (.kpop,      ["k-pop", "kpop", "j-pop", "jpop", "anime", "vocaloid"]),
        (.metal,     ["metal", "grindcore", "thrash", "metalcore", "deathcore", "djent"]),
        (.pop,       ["pop"]),   // before edm/rock: "dance pop"/"art pop"/"synth-pop" → pop
        (.rnb,       ["r&b", "rnb", "soul", "funk", "disco", "motown", "new jack"]),
        (.reggae,    ["reggae", "ska", "dancehall", "dub "]),
        (.latin,     ["reggaeton", "latin", "salsa", "bachata", "cumbia", "merengue", "mariachi", "tango"]),
        (.rock,      ["rock", "punk", "grunge", "emo", "shoegaze"]),
        (.indie,     ["indie", "alternative", "hyperpop"]),
        (.jazz,      ["jazz", "bossa", "swing", "big band", "bebop"]),
        (.classical, ["classical", "orchestral", "opera", "symphony", "chamber", "soundtrack", "score", "baroque"]),
        (.blues,     ["blues"]),
        (.acoustic,  ["folk", "country", "acoustic", "singer-songwriter", "bluegrass", "americana"]),
        (.ambient,   ["ambient", "downtempo", "lo-fi", "lofi", "new age", "chillout", "chillwave", "trip hop", "trip-hop", "vaporwave", "drone"]),
        (.edm,       ["electronic", "techno", "house", "edm", "trance", "electro", "dance", "idm", "synthwave", "big room", "garage"]),
        (.world,     ["world", "flamenco", "celtic", "ethnic", "afrobeat", "fado", "balkan"]),
        (.voice,     ["spoken word", "audiobook", "podcast", "comedy"]),
    ]

    /// Picks a preset family from count-weighted genre votes (MusicBrainz). Each vote's
    /// count is added to the family its name maps to; the highest-scoring family wins, so
    /// low-count noise (e.g. a stray "chillout" vote on a metal artist) can't beat the
    /// dominant style. Returns the family plus the genre name to display, which is the
    /// strongest vote INSIDE the winning family — not the strongest vote overall, or the
    /// label could contradict the preset it sits next to (the album "Deadbeat" leads with
    /// `dance-pop`, yet its house/techno/electronic votes add up to the EDM family).
    /// nil when nothing recognizable matched.
    static func mapWeightedGenresToPreset(_ genres: [MusicBrainzService.WeightedGenre]) -> (EQPreset, String)? {
        guard !genres.isEmpty else { return nil }
        var tally = [Int: Int]()               // rule index → summed vote count
        var topVote = [Int: (String, Int)]()   // rule index → its highest single vote
        func record(_ idx: Int, _ wg: MusicBrainzService.WeightedGenre) {
            tally[idx, default: 0] += wg.count
            if wg.count > (topVote[idx]?.1 ?? -1) { topVote[idx] = (wg.name, wg.count) }
        }
        for wg in genres {
            let g = wg.name.lowercased()
            for (idx, rule) in genreKeywordRules.enumerated() where rule.1.contains(where: { g.contains($0) }) {
                record(idx, wg)
                break   // first matching rule wins for this tag
            }
        }
        // Highest summed count wins; ties break toward the earlier (more specific) rule.
        var bestIdx = -1, bestScore = 0
        for (idx, _) in genreKeywordRules.enumerated() {
            let s = tally[idx] ?? 0
            if s > bestScore { bestScore = s; bestIdx = idx }
        }
        guard bestIdx >= 0 else { return nil }
        return (genreKeywordRules[bestIdx].0, topVote[bestIdx]?.0 ?? genres.first?.name ?? "MusicBrainz")
    }

    private func mapBundleToPreset(_ bundle: String) -> EQPreset {
        switch bundle {
        case "com.apple.podcasts",
             "us.zoom.xos", "com.microsoft.teams", "com.tinyspeck.slackmacgap",
             "com.apple.FaceTime", "com.hnc.Discord", "net.whatsapp.WhatsApp":
            return .voice
        case "org.videolan.vlc", "io.mpv", "com.apple.QuickTimePlayerX",
             "com.netflix.Netflix":
            return .natural
        case "com.spotify.client", "com.apple.Music",
             "com.google.Chrome", "company.thebrowser.Browser", "com.brave.Browser",
             "com.microsoft.edgemac", "com.apple.Safari", "org.mozilla.firefox":
            return .natural
        default:
            return audio.activePreset
        }
    }

    private func shortAppName(_ bundle: String) -> String {
        switch bundle {
        case "com.spotify.client":              return "Spotify"
        case "com.apple.Music":                 return "Apple Music"
        case "com.apple.podcasts":              return "Podcasts"
        case "com.google.Chrome":               return "Chrome"
        case "company.thebrowser.Browser":      return "Arc"
        case "com.brave.Browser":               return "Brave"
        case "com.microsoft.edgemac":           return "Edge"
        case "com.apple.Safari":                return "Safari"
        case "org.mozilla.firefox":             return "Firefox"
        default:                                return bundle
        }
    }
}
