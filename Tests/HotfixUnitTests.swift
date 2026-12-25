import AppKit
import Foundation

// MARK: - Minimal Test Harness

private final class TestRunner: @unchecked Sendable {
    var passed = 0
    var failed = 0

    func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if condition {
            passed += 1
        } else {
            failed += 1
            fputs("TEST FAIL (\(file):\(line)): \(message)\n", stderr)
        }
    }

    func expectEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ message: String,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        if actual == expected {
            passed += 1
        } else {
            failed += 1
            fputs("TEST FAIL (\(file):\(line)): \(message) — got \(actual), expected \(expected)\n", stderr)
        }
    }
}

// MARK: - Test Doubles

@available(macOS 14.2, *)
@MainActor
private final class FakeAudioTarget: PresetAudioTarget {
    var activePreset: EQPreset = .flat
    var isMusicPresetActive: Bool { activePreset.usesDeviceBaseline }
    var analysisRingHandle: (ring: AnalysisRingBuffer, sampleRate: Double)? { nil }
}

private final class SpyProvider: NowPlayingProvider, @unchecked Sendable {
    let bundleID: String
    private let lock = NSLock()
    private var _readCount = 0
    private var _nextTrack: NowPlayingTrack?

    init(bundleID: String, track: NowPlayingTrack? = nil) {
        self.bundleID = bundleID
        self._nextTrack = track
    }

    var readCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _readCount
    }

    func setTrack(_ track: NowPlayingTrack?) {
        lock.lock()
        _nextTrack = track
        lock.unlock()
    }

    func resetCount() {
        lock.lock()
        _readCount = 0
        lock.unlock()
    }

    private func recordReadAndGetTrack() -> NowPlayingTrack? {
        lock.withLock {
            _readCount += 1
            return _nextTrack
        }
    }

    func currentTrack() async -> NowPlayingTrack? {
        recordReadAndGetTrack()
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.current = start
    }

    func now() -> Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class CandidateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(bundle: String, priority: Int)] = []

    func set(_ next: [(bundle: String, priority: Int)]) {
        lock.lock()
        items = next
        lock.unlock()
    }

    func get() -> [(bundle: String, priority: Int)] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}

private final class GatedSpyProvider: NowPlayingProvider, @unchecked Sendable {
    let bundleID: String
    private let lock = NSLock()
    private var _readCount = 0
    private var _startedContinuation: CheckedContinuation<Void, Never>?
    private var _started = false
    private var _releaseContinuation: CheckedContinuation<NowPlayingTrack?, Never>?
    private var _queuedResult: (hasValue: Bool, track: NowPlayingTrack?) = (false, nil)

    init(bundleID: String) {
        self.bundleID = bundleID
    }

    var readCount: Int {
        lock.withLock { _readCount }
    }

    func waitUntilStarted() async {
        let alreadyStarted = lock.withLock { _started }
        if alreadyStarted { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var resumeNow = false
            lock.withLock {
                if _started {
                    resumeNow = true
                } else {
                    _startedContinuation = cont
                }
            }
            if resumeNow { cont.resume() }
        }
    }

    func release(returning track: NowPlayingTrack?) {
        let cont: CheckedContinuation<NowPlayingTrack?, Never>? = lock.withLock {
            if let c = _releaseContinuation {
                _releaseContinuation = nil
                return c
            }
            _queuedResult = (true, track)
            return nil
        }
        cont?.resume(returning: track)
    }

    func currentTrack() async -> NowPlayingTrack? {
        let startCont: CheckedContinuation<Void, Never>? = lock.withLock {
            _readCount += 1
            _started = true
            let c = _startedContinuation
            _startedContinuation = nil
            return c
        }
        startCont?.resume()

        return await withCheckedContinuation { (cont: CheckedContinuation<NowPlayingTrack?, Never>) in
            var immediate: (Bool, NowPlayingTrack?) = (false, nil)
            lock.withLock {
                if _queuedResult.hasValue {
                    immediate = (true, _queuedResult.track)
                    _queuedResult = (false, nil)
                } else {
                    _releaseContinuation = cont
                }
            }
            if immediate.0 {
                cont.resume(returning: immediate.1)
            }
        }
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            _value += 1
            return _value
        }
    }

    var value: Int {
        lock.withLock { _value }
    }
}

// MARK: - Suite

@available(macOS 14.2, *)
@MainActor
private func makeSelectorHarness(
    startPollingLoop: Bool = false,
    initialScreenLocked: Bool = false,
    customProviders: [String: NowPlayingProvider] = [:],
    spotifyConnected: (() -> Bool)? = nil,
    spotifyCurrentlyPlaying: (@MainActor () async -> NowPlayingSnapshot?)? = nil,
    spotifyQueue: (@MainActor () async -> QueueSnapshot?)? = nil,
    artworkFetcher: (@Sendable (String, String) async -> String?)? = nil
) -> (
    selector: AutoPresetSelector,
    audio: FakeAudioTarget,
    spies: [String: SpyProvider],
    candidates: CandidateBox,
    clock: MutableClock,
    distCenter: NotificationCenter,
    wsCenter: NotificationCenter
) {
    let audio = FakeAudioTarget()
    let bundleIDs = [
        "com.spotify.client",
        "com.apple.Music",
        "com.google.Chrome",
        "company.thebrowser.Browser",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "com.apple.Safari",
    ]
    var providerList: [NowPlayingProvider] = []
    var spyMap: [String: SpyProvider] = [:]
    for id in bundleIDs {
        if let custom = customProviders[id] {
            providerList.append(custom)
        } else {
            let s = SpyProvider(bundleID: id)
            providerList.append(s)
            spyMap[id] = s
        }
    }

    let candidates = CandidateBox()
    let clock = MutableClock()
    let distCenter = NotificationCenter()
    let wsCenter = NotificationCenter()

    let selector = AutoPresetSelector(
        audio: audio,
        providers: providerList,
        sourceCandidatesProvider: { candidates.get() },
        nowProvider: { clock.now() },
        distributedNotificationCenter: distCenter,
        workspaceNotificationCenter: wsCenter,
        skipNetworkLookups: true,
        initialScreenLocked: initialScreenLocked,
        startPollingLoop: startPollingLoop,
        spotifyConnectedProvider: spotifyConnected,
        spotifyCurrentlyPlayingProvider: spotifyCurrentlyPlaying,
        spotifyQueueProvider: spotifyQueue,
        artworkFetcher: artworkFetcher
    )
    return (selector, audio, spyMap, candidates, clock, distCenter, wsCenter)
}

private func totalReads(_ spies: [String: SpyProvider]) -> Int {
    spies.values.reduce(0) { $0 + $1.readCount }
}

@available(macOS 14.2, *)
@MainActor
private func testEmptyCandidatesZeroReadsAndCleanIdle(_ t: TestRunner) async {
    let h = makeSelectorHarness()
    h.spies["com.google.Chrome"]?.setTrack(
        NowPlayingTrack(artist: "Frederic Chopin", title: "Nocturne in E-flat Major, Op. 9 No. 2", genre: nil, sourceBundleID: "com.google.Chrome")
    )
    h.spies["com.spotify.client"]?.setTrack(
        NowPlayingTrack(artist: "Miles Davis", title: "So What", genre: nil, sourceBundleID: "com.spotify.client")
    )

    // Keep background polling loop disabled during tick-by-tick test? No: enable and verify,
    // or test with enabled = true and candidates = [].
    h.candidates.set([])
    h.selector.enabled = true
    for _ in 0..<5 {
        h.clock.advance(by: 1.0)
        await h.selector.runTickForTesting()
    }
    t.expectEqual(totalReads(h.spies), 0, "Empty candidates must trigger 0 provider reads")
    t.expectEqual(h.selector.lastStatus, .noSource, "Empty candidates should transition cleanly to .noSource")

    // Play from Chrome, then stop playback -> transitions cleanly back to .noSource with 0 extra reads.
    h.candidates.set([("com.google.Chrome", 80)])
    h.clock.advance(by: 1.0)
    await h.selector.runTickForTesting()
    t.expectEqual(h.selector.lastStatus, .playing, "Active Chrome YouTube should resolve to .playing")
    t.expectEqual(h.spies["com.google.Chrome"]?.readCount ?? -1, 1, "Active Chrome should be queried once")

    let readsBeforeStop = totalReads(h.spies)
    h.candidates.set([])
    for _ in 0..<3 {
        h.clock.advance(by: 1.0)
        await h.selector.runTickForTesting()
    }
    t.expectEqual(totalReads(h.spies), readsBeforeStop, "Stopping audio must trigger 0 additional provider reads")
    t.expectEqual(h.selector.lastStatus, .noSource, "Stopping audio must clear status to .noSource")
    t.expectEqual(h.selector.lastArtist, nil, "Stopping audio must clear lastArtist")
    t.expectEqual(h.selector.lastTitle, nil, "Stopping audio must clear lastTitle")

    h.selector.enabled = false
}

@available(macOS 14.2, *)
@MainActor
private func testScreenLockAndSleepSuspendPolling(_ t: TestRunner) async {
    let h = makeSelectorHarness(startPollingLoop: true)
    h.spies["com.google.Chrome"]?.setTrack(
        NowPlayingTrack(artist: "Frederic Chopin", title: "Nocturne in E-flat Major, Op. 9 No. 2", genre: nil, sourceBundleID: "com.google.Chrome")
    )
    h.candidates.set([("com.google.Chrome", 80)])

    // Lock screen BEFORE enabling -> polling must stay suspended and do 0 reads.
    h.distCenter.post(name: AutoPresetSelector.screenLockedNotification, object: nil)
    t.expect(h.selector.isScreenLocked, "screenIsLocked should set isScreenLocked")
    t.expect(h.selector.isSuspended, "screenIsLocked should set isSuspended")

    h.selector.enabled = true
    t.expect(!h.selector.isPollingTaskActive, "Polling task must not start while screen is locked")
    for _ in 0..<3 {
        h.clock.advance(by: 5.0)
        await h.selector.runTickForTesting()
    }
    t.expectEqual(totalReads(h.spies), 0, "Locked screen must trigger 0 provider reads")

    // Unlock -> resumes polling.
    h.distCenter.post(name: AutoPresetSelector.screenUnlockedNotification, object: nil)
    t.expect(!h.selector.isSuspended, "screenIsUnlocked should clear suspension")
    t.expect(h.selector.isPollingTaskActive, "Unlocking should resume polling task")

    // System sleep -> suspends polling completely.
    h.wsCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
    t.expect(h.selector.isSystemAsleep, "willSleepNotification should set isSystemAsleep")
    t.expect(h.selector.isSuspended, "System sleep should suspend polling")
    t.expect(!h.selector.isPollingTaskActive, "System sleep should cancel polling task")
    let readsAtSleep = totalReads(h.spies)
    h.clock.advance(by: 10.0)
    await h.selector.runTickForTesting()
    t.expectEqual(totalReads(h.spies), readsAtSleep, "System sleep must trigger 0 provider reads")

    // System wake -> resumes.
    h.wsCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    t.expect(!h.selector.isSuspended, "didWakeNotification should resume when unlocked")
    t.expect(h.selector.isPollingTaskActive, "didWakeNotification should restart polling task")

    // Display sleep + screen lock -> waking display while still locked must STAY suspended.
    h.wsCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    h.distCenter.post(name: AutoPresetSelector.screenLockedNotification, object: nil)
    t.expect(h.selector.isSuspended, "Display sleep + screen lock should suspend")
    t.expect(!h.selector.isPollingTaskActive, "Display sleep should cancel polling task")

    h.wsCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    t.expect(h.selector.isSuspended, "Waking display while still locked must remain suspended")
    t.expect(!h.selector.isPollingTaskActive, "Polling must stay cancelled while still locked")
    let readsWhileLockedAfterDisplayWake = totalReads(h.spies)
    h.clock.advance(by: 10.0)
    await h.selector.runTickForTesting()
    t.expectEqual(totalReads(h.spies), readsWhileLockedAfterDisplayWake, "Locked screen after display wake must trigger 0 reads")

    h.distCenter.post(name: AutoPresetSelector.screenUnlockedNotification, object: nil)
    t.expect(!h.selector.isSuspended, "Final unlock should clear suspension")
    h.selector.enabled = false
}

@available(macOS 14.2, *)
@MainActor
private func testNonActiveBrowsersNeverQueried(_ t: TestRunner) async {
    let h = makeSelectorHarness()
    let browserIDs = [
        "com.google.Chrome",
        "company.thebrowser.Browser",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "com.apple.Safari",
    ]
    for id in browserIDs {
        h.spies[id]?.setTrack(
            NowPlayingTrack(artist: "Test Artist", title: "Nocturne, Op. 9 No. 2", genre: nil, sourceBundleID: id)
        )
    }

    // Suspend background timer via lock->enable->unlock? Even simpler: keep enabled and drive cleanly.
    // 1. Zoom outputting audio (not a provider) -> 0 reads on ALL browsers & players, preset -> .voice.
    h.candidates.set([("us.zoom.xos", 60)])
    h.selector.enabled = true
    await h.selector.runTickForTesting()
    t.expectEqual(totalReads(h.spies), 0, "Non-provider active app (Zoom) must trigger 0 provider reads")
    t.expectEqual(h.audio.activePreset.name, EQPreset.voice.name, "Zoom should map to .voice preset")

    // 2. Only Chrome outputting non-YouTube audio (returns nil) -> ONLY Chrome is queried; all other browsers/players = 0!
    h.spies["com.google.Chrome"]?.setTrack(nil)
    h.candidates.set([("com.google.Chrome", 80)])
    h.clock.advance(by: 1.0)
    await h.selector.runTickForTesting()
    t.expectEqual(h.spies["com.google.Chrome"]?.readCount ?? -1, 1, "Active Chrome should be queried once")
    for id in browserIDs where id != "com.google.Chrome" {
        t.expectEqual(h.spies[id]?.readCount ?? -1, 0, "Inactive browser \(id) must NEVER be queried when Chrome is active")
    }
    t.expectEqual(h.spies["com.spotify.client"]?.readCount ?? -1, 0, "Inactive Spotify must NEVER be queried when Chrome is active")
    t.expectEqual(h.spies["com.apple.Music"]?.readCount ?? -1, 0, "Inactive Music must NEVER be queried when Chrome is active")

    // 3. Spotify outputting audio -> ONLY Spotify gets one-shot attach; ALL browsers = 0!
    h.spies["com.google.Chrome"]?.resetCount()
    h.spies["com.spotify.client"]?.setTrack(
        NowPlayingTrack(artist: "Frederic Chopin", title: "Nocturne, Op. 9 No. 2", genre: nil, sourceBundleID: "com.spotify.client")
    )
    h.candidates.set([("com.spotify.client", 100)])
    h.clock.advance(by: 1.0)
    await h.selector.runTickForTesting()
    t.expectEqual(h.spies["com.spotify.client"]?.readCount ?? -1, 1, "Spotify gets single one-shot attach read when no notification arrived yet")
    for id in browserIDs {
        t.expectEqual(h.spies[id]?.readCount ?? -1, 0, "Inactive browser \(id) must NEVER be queried when Spotify is active")
    }

    // 4. Subsequent ticks while Spotify stays active -> 0 additional Spotify reads (zero polling)!
    for _ in 0..<5 {
        h.clock.advance(by: 1.0)
        await h.selector.runTickForTesting()
    }
    t.expectEqual(h.spies["com.spotify.client"]?.readCount ?? -1, 1, "Spotify must NOT be polled after initial one-shot attach")

    h.selector.enabled = false
}

@available(macOS 14.2, *)
@MainActor
private func testBrowserBackoffAndTrackBoundary(_ t: TestRunner) async {
    let h = makeSelectorHarness()
    let trackA = NowPlayingTrack(
        artist: "Frederic Chopin",
        title: "Nocturne in E-flat Major, Op. 9 No. 2",
        genre: nil,
        sourceBundleID: "com.google.Chrome"
    )
    let trackB = NowPlayingTrack(
        artist: "Johann Sebastian Bach",
        title: "Partita in D Minor, BWV 1004",
        genre: nil,
        sourceBundleID: "com.google.Chrome"
    )
    h.spies["com.google.Chrome"]?.setTrack(trackA)
    h.candidates.set([("com.google.Chrome", 80)])

    // Lock before enabling, then unlock? Wait: startPolling runs an immediate Task tick asynchronously.
    // Disable background timer noise by testing after first immediate tick settles or locking->skipping.
    // Here we drive ticks with fake clock advancing past backoff thresholds cleanly.
    h.selector.enabled = true
    await h.selector.runTickForTesting()
    // Allow any initial startPolling tick (same fake clock t=0) to settle without exceeding 1 read.
    await Task.yield()
    let initialReads = h.spies["com.google.Chrome"]?.readCount ?? -1
    t.expectEqual(initialReads, 1, "Initial Chrome YouTube resolve should perform exactly 1 read")
    t.expectEqual(h.selector.lastArtist, "Frederic Chopin", "Initial Chrome track artist should match")

    // Ticks within 4 s backoff window must perform 0 additional reads.
    for dt in [1.0, 1.0, 1.0, 0.9] {
        h.clock.advance(by: dt)
        await h.selector.runTickForTesting()
    }
    t.expectEqual(h.spies["com.google.Chrome"]?.readCount ?? -1, 1, "Browser tab reads must back off for 4 s while track is resolved")

    // At t = 4.0 s -> backoff expired, performs 1 re-check.
    h.clock.advance(by: 0.2)
    await h.selector.runTickForTesting()
    t.expectEqual(h.spies["com.google.Chrome"]?.readCount ?? -1, 2, "Browser tab should re-check once backoff expires")

    // Track changes at t = 5.0 s (inside backoff window), notifyAudioTrackBoundary() expires backoff immediately.
    h.spies["com.google.Chrome"]?.setTrack(trackB)
    h.clock.advance(by: 1.0)
    h.selector.notifyAudioTrackBoundary()
    await h.selector.runTickForTesting()
    await Task.yield()
    t.expectEqual(h.spies["com.google.Chrome"]?.readCount ?? -1, 3, "notifyAudioTrackBoundary() must bypass remaining browser backoff")
    t.expectEqual(h.selector.lastArtist, "Johann Sebastian Bach", "Boundary-triggered re-check should pick up new YouTube track")

    h.selector.enabled = false
}

@available(macOS 14.2, *)
@MainActor
private func testDistributedNotificationParsingAndZeroPolling(_ t: TestRunner) async {
    // 1. Direct parser checks — Spotify
    let spPlaying = DistributedPlayerNotification.parse(
        name: "com.spotify.client.PlaybackStateChanged",
        userInfo: [
            "Player State": "Playing",
            "Name": "So What",
            "Artist": "Miles Davis",
            "Album": "Kind of Blue",
        ]
    )
    t.expectEqual(
        spPlaying,
        .playing(NowPlayingTrack(artist: "Miles Davis", title: "So What", genre: nil, sourceBundleID: "com.spotify.client")),
        "Spotify Playing notification should parse artist and title accurately"
    )

    let spAlbumArtistFallback = DistributedPlayerNotification.parse(
        name: "com.spotify.client.PlaybackStateChanged",
        userInfo: [
            "Player State": "Playing",
            "Name": "Track One",
            "Artist": "",
            "Album Artist": "Fallback Artist",
        ]
    )
    t.expectEqual(
        spAlbumArtistFallback,
        .playing(NowPlayingTrack(artist: "Fallback Artist", title: "Track One", genre: nil, sourceBundleID: "com.spotify.client")),
        "Spotify Playing notification should fall back to Album Artist when Artist is empty"
    )

    let spPaused = DistributedPlayerNotification.parse(
        name: "com.spotify.client.PlaybackStateChanged",
        userInfo: ["Player State": "Paused", "Name": "So What", "Artist": "Miles Davis"]
    )
    t.expectEqual(spPaused, .pausedOrStopped(bundleID: "com.spotify.client"), "Spotify Paused should parse as .pausedOrStopped")

    let spStopped = DistributedPlayerNotification.parse(
        name: "com.spotify.client.PlaybackStateChanged",
        userInfo: ["Player State": "Stopped"]
    )
    t.expectEqual(spStopped, .pausedOrStopped(bundleID: "com.spotify.client"), "Spotify Stopped should parse as .pausedOrStopped")

    let spMissingFields = DistributedPlayerNotification.parse(
        name: "com.spotify.client.PlaybackStateChanged",
        userInfo: ["Player State": "Playing", "Name": "Ad Break", "Artist": ""]
    )
    t.expectEqual(
        spMissingFields,
        .playingUnreadable(bundleID: "com.spotify.client"),
        "Spotify Playing with empty Artist should return .playingUnreadable"
    )

    // 2. Direct parser checks — Apple Music (including Genre hint)
    let amPlaying = DistributedPlayerNotification.parse(
        name: "com.apple.Music.playerInfo",
        userInfo: [
            "Player State": "Playing",
            "Name": "Waltz for Debby",
            "Artist": "Bill Evans Trio",
            "Genre": "Jazz",
        ]
    )
    t.expectEqual(
        amPlaying,
        .playing(NowPlayingTrack(artist: "Bill Evans Trio", title: "Waltz for Debby", genre: "Jazz", sourceBundleID: "com.apple.Music")),
        "Apple Music Playing notification should parse artist, title, and genre accurately"
    )

    let amPaused = DistributedPlayerNotification.parse(
        name: "com.apple.Music.playerInfo",
        userInfo: ["Player State": "Paused"]
    )
    t.expectEqual(amPaused, .pausedOrStopped(bundleID: "com.apple.Music"), "Apple Music Paused should parse as .pausedOrStopped")

    let unknown = DistributedPlayerNotification.parse(
        name: "com.other.app.playerInfo",
        userInfo: ["Player State": "Playing", "Name": "X", "Artist": "Y"]
    )
    t.expectEqual(unknown, nil, "Unrelated distributed notification should return nil")

    // 3. End-to-end event-driven AutoPresetSelector integration (0 AppleScript polling!)
    let h = makeSelectorHarness()
    h.candidates.set([])
    h.selector.enabled = true
    await h.selector.runTickForTesting()

    // Spotify starts playing -> DistributedNotificationCenter delivers track before/with CoreAudio.
    h.candidates.set([("com.spotify.client", 100)])
    h.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: [
            "Player State": "Playing",
            "Name": "Nocturne in E-flat Major, Op. 9 No. 2",
            "Artist": "Frederic Chopin",
        ]
    )
    await Task.yield()
    try? await Task.sleep(nanoseconds: 20_000_000)

    t.expectEqual(h.selector.lastSourceApp, "Spotify", "Spotify notification should update lastSourceApp immediately")
    t.expectEqual(h.selector.lastArtist, "Frederic Chopin", "Spotify notification should update lastArtist immediately")
    t.expectEqual(h.selector.lastTitle, "Nocturne in E-flat Major, Op. 9 No. 2", "Spotify notification should update lastTitle immediately")
    t.expectEqual(h.selector.lastStatus, .playing, "Spotify notification should set .playing")
    t.expectEqual(h.audio.activePreset.name, EQPreset.classical.name, "Classical work title should resolve .classical preset")
    t.expectEqual(totalReads(h.spies), 0, "Event-driven Spotify track resolution must perform 0 provider reads")

    // Run 5 ticks while Spotify keeps playing -> still 0 provider reads!
    for _ in 0..<5 {
        h.clock.advance(by: 1.0)
        await h.selector.runTickForTesting()
    }
    t.expectEqual(totalReads(h.spies), 0, "Sustained Spotify playback must perform 0 polling reads")

    // Spotify pauses while CoreAudio still momentarily reports Spotify output -> 0 reads, clean .noSource (no false permission warning).
    h.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Paused"]
    )
    h.clock.advance(by: 1.0)
    await h.selector.runTickForTesting()
    t.expectEqual(totalReads(h.spies), 0, "Paused Spotify must perform 0 provider reads")
    t.expectEqual(h.selector.lastStatus, .noSource, "Paused Spotify with no other active source should transition cleanly to .noSource")

    // Switch to Apple Music via DistributedNotificationCenter with Jazz genre hint -> 0 provider reads!
    h.candidates.set([("com.apple.Music", 95)])
    h.distCenter.post(
        name: DistributedPlayerNotification.appleMusicNotificationName,
        object: nil,
        userInfo: [
            "Player State": "Playing",
            "Name": "Waltz for Debby",
            "Artist": "Bill Evans Trio",
            "Genre": "Jazz",
        ]
    )
    await Task.yield()
    try? await Task.sleep(nanoseconds: 20_000_000)

    t.expectEqual(h.selector.lastSourceApp, "Apple Music", "Apple Music notification should update lastSourceApp")
    t.expectEqual(h.selector.lastArtist, "Bill Evans Trio", "Apple Music notification should update lastArtist")
    t.expectEqual(h.selector.lastTitle, "Waltz for Debby", "Apple Music notification should update lastTitle")
    t.expectEqual(h.selector.lastStatus, .playing, "Apple Music notification should set .playing")
    t.expectEqual(h.audio.activePreset.name, EQPreset.jazz.name, "Apple Music Genre hint should resolve .jazz preset")
    for _ in 0..<5 {
        h.clock.advance(by: 1.0)
        await h.selector.runTickForTesting()
    }
    t.expectEqual(totalReads(h.spies), 0, "Event-driven Apple Music playback must perform 0 provider reads")

    h.selector.enabled = false
}

@MainActor
private func testEnforceSingleInstanceTargetsPoiseAndLegacyEqLume(_ t: TestRunner) {
    let ids = AppDelegate.siblingBundleIdentifiers(currentBundleID: "com.12ohan.Poise")
    t.expect(ids.contains("com.12ohan.Poise"), "Single-instance check must target com.12ohan.Poise")
    t.expect(ids.contains("com.gokturkgocen.Eqlume"), "Single-instance check must target legacy com.gokturkgocen.Eqlume")

    let idsNil = AppDelegate.siblingBundleIdentifiers(currentBundleID: nil)
    t.expect(idsNil.contains("com.gokturkgocen.Eqlume"), "Single-instance check must still target legacy EqLume even if Bundle ID is nil")

    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let myPID: pid_t = 2000

    // 1. Older Poise + older legacy EqLume + unrelated app + self + terminated sibling -> terminate ONLY older Poise & EqLume.
    let decision1 = AppDelegate.evaluateSingleInstance(
        myPID: myPID,
        myBundleID: "com.12ohan.Poise",
        myLaunchDate: t0,
        runningSiblings: [
            .init(pid: myPID, bundleIdentifier: "com.12ohan.Poise", launchDate: t0, isGone: false),
            .init(pid: 1001, bundleIdentifier: "com.12ohan.Poise", launchDate: t0.addingTimeInterval(-10), isGone: false),
            .init(pid: 1002, bundleIdentifier: "com.gokturkgocen.Eqlume", launchDate: t0.addingTimeInterval(-5), isGone: false),
            .init(pid: 1003, bundleIdentifier: "com.gokturkgocen.Eqlume", launchDate: t0.addingTimeInterval(-20), isGone: true),
            .init(pid: 1004, bundleIdentifier: "com.google.Chrome", launchDate: t0.addingTimeInterval(-100), isGone: false),
        ]
    )
    t.expectEqual(decision1, .proceed(terminatePIDs: [1001, 1002]), "Must terminate older Poise and legacy EqLume, ignoring self/gone/unrelated")

    // 2. Strictly newer same-bundle Poise -> yield to newer Poise.
    let decision2 = AppDelegate.evaluateSingleInstance(
        myPID: myPID,
        myBundleID: "com.12ohan.Poise",
        myLaunchDate: t0,
        runningSiblings: [
            .init(pid: 3001, bundleIdentifier: "com.12ohan.Poise", launchDate: t0.addingTimeInterval(2), isGone: false),
        ]
    )
    t.expectEqual(decision2, .yieldToNewer(pid: 3001), "Must yield to strictly newer same-bundle Poise instance")

    // 3. Simultaneous / slightly newer legacy EqLume launched at login -> Poise MUST supersede (terminate) legacy EqLume, never yield to it!
    let decision3 = AppDelegate.evaluateSingleInstance(
        myPID: myPID,
        myBundleID: "com.12ohan.Poise",
        myLaunchDate: t0,
        runningSiblings: [
            .init(pid: 3005, bundleIdentifier: "com.gokturkgocen.Eqlume", launchDate: t0.addingTimeInterval(0.2), isGone: false),
        ]
    )
    t.expectEqual(decision3, .proceed(terminatePIDs: [3005]), "Poise must terminate simultaneous/newer legacy EqLume rather than yielding")

    t.expect(AppDelegate.isLegacySiblingBundleID("com.gokturkgocen.Eqlume"), "Legacy EqLume bundle ID must be recognized for late-launch termination")
    t.expect(!AppDelegate.isLegacySiblingBundleID("com.12ohan.Poise"), "Poise bundle ID must not be treated as legacy sibling")
    t.expect(!AppDelegate.isLegacySiblingBundleID(nil), "nil bundle ID must not be treated as legacy sibling")
}

@available(macOS 14.2, *)
@MainActor
private func testD02WakeUnlockResetPreventsWedge(_ t: TestRunner) async {
    // 1. Launch-while-locked initialization (D-09.1)
    let lockedHarness = makeSelectorHarness(startPollingLoop: true, initialScreenLocked: true)
    lockedHarness.spies["com.google.Chrome"]?.setTrack(
        NowPlayingTrack(artist: "Frederic Chopin", title: "Nocturne in E-flat Major, Op. 9 No. 2", genre: nil, sourceBundleID: "com.google.Chrome")
    )
    lockedHarness.candidates.set([("com.google.Chrome", 80)])
    lockedHarness.selector.enabled = true
    t.expect(lockedHarness.selector.isScreenLocked, "initialScreenLocked=true must initialize isScreenLocked")
    t.expect(lockedHarness.selector.isSuspended, "initialScreenLocked=true must start suspended")
    t.expect(!lockedHarness.selector.isPollingTaskActive, "Polling task must not start when launched locked")
    await lockedHarness.selector.runTickForTesting()
    t.expectEqual(totalReads(lockedHarness.spies), 0, "Launched-locked selector must perform 0 reads")
    lockedHarness.selector.enabled = false

    // 2. Track mid-.analyzing when locked must NOT wedge on wake/unlock (same track identity re-resolves).
    let h = makeSelectorHarness()
    let unknownTrack = NowPlayingTrack(
        artist: "Unknown Artist",
        title: "Untagged Session",
        genre: nil,
        sourceBundleID: "com.google.Chrome"
    )
    h.spies["com.google.Chrome"]?.setTrack(unknownTrack)
    h.candidates.set([("com.google.Chrome", 80)])
    var observedKinds: [DetectionSourceKind?] = []
    h.selector.onStatusChange = { [weak selector = h.selector] in
        observedKinds.append(selector?.lastSourceKind)
    }
    h.selector.enabled = true
    await h.selector.runTickForTesting()
    t.expectEqual(h.selector.lastSourceKind, .analyzing, "Catalog miss should enter .analyzing")
    t.expectEqual(h.spies["com.google.Chrome"]?.readCount ?? -1, 1, "Chrome queried once before lock")

    // Lock cancels audioClassifyTask; unlock must call forgetTrackIdentity() so same track re-resolves instead of wedging.
    h.distCenter.post(name: AutoPresetSelector.screenLockedNotification, object: nil)
    observedKinds.removeAll()
    h.distCenter.post(name: AutoPresetSelector.screenUnlockedNotification, object: nil)
    h.clock.advance(by: 1.0)
    await h.selector.runTickForTesting()
    t.expectEqual(h.spies["com.google.Chrome"]?.readCount ?? -1, 2, "Chrome should re-read after unlock")
    t.expect(observedKinds.contains(.resolving), "Same track must re-enter beginResolvingTrack after unlock rather than wedging")
    t.expectEqual(h.selector.lastSourceKind, .analyzing, "Post-unlock tick should re-schedule analysis cleanly")

    // 3. Unreadable browser with externalBoundaryDetectorActive=true must clear unreadableSourceBundle on unlock.
    h.selector.externalBoundaryDetectorActive = true
    h.spies["com.google.Chrome"]?.setTrack(nil)
    h.clock.advance(by: 5.0)
    await h.selector.runTickForTesting()
    t.expectEqual(h.selector.lastStatus, .unreadable, "Unreadable Chrome should enter .unreadable")

    var statusUpdatesAfterUnlock = 0
    h.selector.onStatusChange = { statusUpdatesAfterUnlock += 1 }
    h.distCenter.post(name: AutoPresetSelector.screenLockedNotification, object: nil)
    h.distCenter.post(name: AutoPresetSelector.screenUnlockedNotification, object: nil)
    h.clock.advance(by: 1.0)
    await h.selector.runTickForTesting()
    t.expectEqual(statusUpdatesAfterUnlock, 1, "Unreadable Chrome must treat itself as new bundle on unlock instead of wedging")
    h.selector.enabled = false

    // 4. Spotify Web API mode: lock/unlock clears lastTrackIdentity & resets backoff so same track re-resolves cleanly.
    var apiCalls = 0
    let chopinSpotify = SpotifyTrack(
        id: "sp-chopin-1",
        name: "Nocturne in E-flat Major, Op. 9 No. 2",
        artists: [.init(name: "Frederic Chopin", id: nil)],
        duration_ms: 270_000,
        album: .init(images: [.init(url: "https://img.example/640.jpg"), .init(url: "https://img.example/300.jpg")])
    )
    let spH = makeSelectorHarness(
        spotifyConnected: { true },
        spotifyCurrentlyPlaying: {
            apiCalls += 1
            return NowPlayingSnapshot(item: chopinSpotify, progress_ms: 5000, is_playing: true)
        },
        spotifyQueue: { nil }
    )
    spH.candidates.set([("com.spotify.client", 100)])
    spH.selector.enabled = true
    await spH.selector.runTickForTesting()
    t.expectEqual(apiCalls, 1, "Initial Spotify Web API tick should fetch once")
    t.expectEqual(spH.selector.lastArtworkURL, "https://img.example/300.jpg", "Awake Spotify Web API should apply artwork URL")

    var spStatusCount = 0
    spH.selector.onStatusChange = { spStatusCount += 1 }
    spH.distCenter.post(name: AutoPresetSelector.screenLockedNotification, object: nil)
    spH.distCenter.post(name: AutoPresetSelector.screenUnlockedNotification, object: nil)
    spH.clock.advance(by: 1.0)
    await spH.selector.runTickForTesting()
    t.expectEqual(apiCalls, 2, "Unlock must reset Spotify Web API backoff and re-sync immediately")
    t.expect(spStatusCount >= 1, "Unlock must clear lastTrackIdentity so Spotify Web API re-resolves same track")
    spH.selector.enabled = false
}

@available(macOS 14.2, *)
@MainActor
private func testD03PausedEventDrivenAppDoesNotMaskLowerPriorityApps(_ t: TestRunner) async {
    // 1. Paused Spotify must NOT mask Zoom (.voice) in event/AppleScript mode.
    let h = makeSelectorHarness()
    h.candidates.set([("com.spotify.client", 100), ("us.zoom.xos", 60)])
    h.selector.enabled = true
    h.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Paused"]
    )
    await h.selector.runTickForTesting()
    t.expectEqual(h.spies["com.spotify.client"]?.readCount ?? -1, 0, "Paused Spotify must trigger 0 reads")
    t.expectEqual(h.audio.activePreset.name, EQPreset.voice.name, "Paused Spotify must fall through to active Zoom (.voice)")

    // 2. Paused Spotify must NOT mask active Chrome YouTube.
    h.spies["com.google.Chrome"]?.setTrack(
        NowPlayingTrack(artist: "Frederic Chopin", title: "Nocturne in E-flat Major, Op. 9 No. 2", genre: nil, sourceBundleID: "com.google.Chrome")
    )
    h.candidates.set([("com.spotify.client", 100), ("com.google.Chrome", 80)])
    h.clock.advance(by: 1.0)
    await h.selector.runTickForTesting()
    t.expectEqual(h.selector.lastSourceApp, "Chrome", "Paused Spotify must fall through to active Chrome YouTube")
    t.expectEqual(h.audio.activePreset.name, EQPreset.classical.name, "Chrome YouTube should apply .classical while Spotify is paused")

    // 3. Paused Spotify must NOT block Apple Music distributed push, and pausing BOTH transitions to .noSource.
    h.candidates.set([("com.spotify.client", 100), ("com.apple.Music", 95)])
    h.distCenter.post(
        name: DistributedPlayerNotification.appleMusicNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": "Waltz for Debby", "Artist": "Bill Evans Trio", "Genre": "Jazz"]
    )
    await Task.yield()
    try? await Task.sleep(nanoseconds: 20_000_000)
    t.expectEqual(h.selector.lastSourceApp, "Apple Music", "Apple Music push must succeed while higher-priority Spotify is paused")
    t.expectEqual(h.audio.activePreset.name, EQPreset.jazz.name, "Apple Music Jazz should apply while Spotify is paused")

    h.distCenter.post(
        name: DistributedPlayerNotification.appleMusicNotificationName,
        object: nil,
        userInfo: ["Player State": "Paused"]
    )
    h.clock.advance(by: 1.0)
    await h.selector.runTickForTesting()
    t.expectEqual(h.selector.lastStatus, .noSource, "When all candidates are paused, selector must transition cleanly to .noSource")
    h.selector.enabled = false

    // 4. Paused Spotify must NOT trigger Spotify Web API gate or mask Zoom when Web API is connected.
    var apiCalls = 0
    let spH = makeSelectorHarness(
        spotifyConnected: { true },
        spotifyCurrentlyPlaying: {
            apiCalls += 1
            return nil
        }
    )
    spH.candidates.set([("com.spotify.client", 100), ("us.zoom.xos", 60)])
    spH.selector.enabled = true
    spH.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Paused"]
    )
    await spH.selector.runTickForTesting()
    t.expectEqual(apiCalls, 0, "Paused Spotify must bypass Spotify Web API gate")
    t.expectEqual(spH.audio.activePreset.name, EQPreset.voice.name, "Paused Spotify with Web API connected must fall through to Zoom (.voice)")
    spH.selector.enabled = false
}

@available(macOS 14.2, *)
@MainActor
private func testD04SpotifyWebAPIPauseBackoffAndConcurrency(_ t: TestRunner) async {
    let trackA = SpotifyTrack(
        id: "sp-a",
        name: "Nocturne in E-flat Major, Op. 9 No. 2",
        artists: [.init(name: "Frederic Chopin", id: nil)],
        duration_ms: 250_000,
        album: nil
    )
    let trackB = SpotifyTrack(
        id: "sp-b",
        name: "Partita in D Minor, BWV 1004",
        artists: [.init(name: "Johann Sebastian Bach", id: nil)],
        duration_ms: 300_000,
        album: nil
    )

    // Sub-bug 1: Pause bounce-back when Spotify Web API returns HTTP 200 with is_playing == false and non-nil item.
    let snapshotToReturn: NowPlayingSnapshot? = NowPlayingSnapshot(item: trackA, progress_ms: 10_000, is_playing: false)
    var calls1 = 0
    let h1 = makeSelectorHarness(
        spotifyConnected: { true },
        spotifyCurrentlyPlaying: {
            calls1 += 1
            return snapshotToReturn
        },
        spotifyQueue: { nil }
    )
    h1.candidates.set([("com.spotify.client", 100)])
    h1.selector.enabled = true
    await h1.selector.runTickForTesting()
    t.expectEqual(calls1, 1, "Initial Spotify Web API fetch should run once")
    t.expectEqual(h1.selector.lastStatus, .noSource, "is_playing == false must treat Spotify as paused (.noSource), not .playing")

    // Next tick must NOT bounce back to .playing or hammer Web API while paused.
    h1.clock.advance(by: 10.0)
    await h1.selector.runTickForTesting()
    t.expectEqual(calls1, 1, "Paused Spotify must not re-call Spotify Web API on subsequent ticks")
    t.expectEqual(h1.selector.lastStatus, .noSource, "Paused Spotify must stay .noSource without bouncing back")

    // With Zoom also in candidates, is_playing == false falls through cleanly to Zoom (.voice).
    let h1Zoom = makeSelectorHarness(
        spotifyConnected: { true },
        spotifyCurrentlyPlaying: {
            NowPlayingSnapshot(item: trackA, progress_ms: 10_000, is_playing: false)
        },
        spotifyQueue: { nil }
    )
    h1Zoom.candidates.set([("com.spotify.client", 100), ("us.zoom.xos", 60)])
    h1Zoom.selector.enabled = true
    await h1Zoom.selector.runTickForTesting()
    t.expectEqual(h1Zoom.audio.activePreset.name, EQPreset.voice.name, "is_playing == false must fall through to active Zoom (.voice)")
    h1.selector.enabled = false
    h1Zoom.selector.enabled = false

    // Sub-bug 2: 1.0 s backoff bypass when lastTrackIdentity == nil (ad / podcast / OAuth failure).
    var calls2 = 0
    let h2 = makeSelectorHarness(
        spotifyConnected: { true },
        spotifyCurrentlyPlaying: {
            calls2 += 1
            return NowPlayingSnapshot(item: nil, progress_ms: nil, is_playing: true)
        },
        spotifyQueue: { nil }
    )
    h2.candidates.set([("com.spotify.client", 100)])
    h2.selector.enabled = true
    await h2.selector.runTickForTesting()
    t.expectEqual(calls2, 1, "Initial Spotify Web API tick should call once")

    for _ in 0..<7 {
        h2.clock.advance(by: 1.0)
        await h2.selector.runTickForTesting()
    }
    t.expectEqual(calls2, 1, "Spotify Web API must honor 8 s backoff even when lastTrackIdentity == nil")

    h2.clock.advance(by: 1.0) // t = 8.0 s
    await h2.selector.runTickForTesting()
    t.expectEqual(calls2, 2, "Spotify Web API should refresh once 8 s backoff expires")

    // Genuine source-app transition (Chrome -> Spotify) resets backoff immediately.
    h2.candidates.set([("com.google.Chrome", 80)])
    h2.clock.advance(by: 1.0)
    await h2.selector.runTickForTesting()
    h2.candidates.set([("com.spotify.client", 100)])
    h2.clock.advance(by: 1.0)
    await h2.selector.runTickForTesting()
    t.expectEqual(calls2, 3, "Genuine source transition into Spotify must reset Web API backoff immediately")
    h2.selector.enabled = false

    // Sub-bug 3: Single tracked spotifyAPITask prevents concurrent ticks & rapid-skip races.
    var pendingContinuations: [CheckedContinuation<NowPlayingSnapshot?, Never>] = []
    var calls3 = 0
    let h3 = makeSelectorHarness(
        spotifyConnected: { true },
        spotifyCurrentlyPlaying: {
            calls3 += 1
            return await withCheckedContinuation { cont in
                pendingContinuations.append(cont)
            }
        },
        spotifyQueue: { nil }
    )
    h3.candidates.set([("com.spotify.client", 100)])
    h3.selector.enabled = true

    // Distributed .playing(Track A) starts tracked spotifyAPITask #1.
    h3.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": trackA.name, "Artist": trackA.primaryArtist]
    )
    await Task.yield()
    t.expectEqual(calls3, 1, "Distributed .playing should launch one tracked spotifyAPITask")

    // A 1.0 s tick arriving while #1 is in-flight must NOT spawn a concurrent second Web API call.
    h3.clock.advance(by: 10.0)
    await h3.selector.runTickForTesting()
    t.expectEqual(calls3, 1, "In-flight spotifyAPITask must block concurrent tick() Web API calls")

    // Rapid skip to Track B cancels #1 and launches #2.
    h3.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": trackB.name, "Artist": trackB.primaryArtist]
    )
    await Task.yield()
    t.expectEqual(calls3, 2, "Rapid skip should replace previous spotifyAPITask with a fresh one")
    t.expectEqual(pendingContinuations.count, 2, "Both gated requests should be captured")

    // Resume #2 first with Track B, then resume cancelled #1 late with stale Track A.
    pendingContinuations[1].resume(returning: NowPlayingSnapshot(item: trackB, progress_ms: 1000, is_playing: true))
    await Task.yield()
    try? await Task.sleep(nanoseconds: 20_000_000)
    pendingContinuations[0].resume(returning: NowPlayingSnapshot(item: trackA, progress_ms: 1000, is_playing: true))
    await Task.yield()
    try? await Task.sleep(nanoseconds: 20_000_000)

    t.expectEqual(h3.selector.lastTitle, trackB.name, "Late cancelled spotifyAPITask #1 must never overwrite newer Track B")
    t.expectEqual(h3.selector.lastArtist, trackB.primaryArtist, "Artist must remain Track B after cancelled #1 finishes")

    // Also verify suspendPolling() cancels an in-flight spotifyAPITask.
    pendingContinuations.removeAll()
    h3.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": trackA.name, "Artist": trackA.primaryArtist]
    )
    await Task.yield()
    t.expectEqual(pendingContinuations.count, 1, "Third spotifyAPITask should be in-flight")
    h3.distCenter.post(name: AutoPresetSelector.screenLockedNotification, object: nil)
    pendingContinuations[0].resume(returning: NowPlayingSnapshot(item: trackA, progress_ms: 500, is_playing: true))
    await Task.yield()
    try? await Task.sleep(nanoseconds: 20_000_000)
    t.expectEqual(h3.selector.lastTitle, trackB.name, "spotifyAPITask cancelled by suspendPolling() must not overwrite state")
    h3.selector.enabled = false
}

@available(macOS 14.2, *)
@MainActor
private func testD05StaleOneShotAttachReadCannotOverwriteNewerEvent(_ t: TestRunner) async {
    let staleTrack = NowPlayingTrack(
        artist: "Stale Artist",
        title: "Stale Song",
        genre: nil,
        sourceBundleID: "com.spotify.client"
    )
    let freshTrack = NowPlayingTrack(
        artist: "Frederic Chopin",
        title: "Nocturne in E-flat Major, Op. 9 No. 2",
        genre: nil,
        sourceBundleID: "com.spotify.client"
    )

    // Case A: Newer distributed .playing arrives while one-shot attach read is in flight.
    let gatedSpotify = GatedSpyProvider(bundleID: "com.spotify.client")
    let hA = makeSelectorHarness(customProviders: ["com.spotify.client": gatedSpotify])
    hA.candidates.set([("com.spotify.client", 100)])
    hA.selector.enabled = true

    let tickTaskA = Task { await hA.selector.runTickForTesting() }
    await gatedSpotify.waitUntilStarted()

    hA.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": freshTrack.title, "Artist": freshTrack.artist]
    )
    await Task.yield()
    try? await Task.sleep(nanoseconds: 20_000_000)

    gatedSpotify.release(returning: staleTrack)
    await tickTaskA.value

    t.expectEqual(hA.selector.lastArtist, freshTrack.artist, "Stale one-shot read must not overwrite newer .playing artist")
    t.expectEqual(hA.selector.lastTitle, freshTrack.title, "Stale one-shot read must not overwrite newer .playing title")
    t.expectEqual(hA.audio.activePreset.name, EQPreset.classical.name, "Newer track preset must remain active")

    // Confirm stale track did NOT overwrite cachedEventTracks on next tick.
    hA.clock.advance(by: 1.0)
    await hA.selector.runTickForTesting()
    t.expectEqual(hA.selector.lastTitle, freshTrack.title, "Cached track must still be freshTrack on next tick")
    t.expectEqual(gatedSpotify.readCount, 1, "No extra one-shot read should occur")
    hA.selector.enabled = false

    // Case B: .pausedOrStopped arrives while one-shot attach read is in flight.
    let gatedMusic = GatedSpyProvider(bundleID: "com.apple.Music")
    let hB = makeSelectorHarness(customProviders: ["com.apple.Music": gatedMusic])
    hB.candidates.set([("com.apple.Music", 95)])
    hB.selector.enabled = true

    let tickTaskB = Task { await hB.selector.runTickForTesting() }
    await gatedMusic.waitUntilStarted()

    hB.distCenter.post(
        name: DistributedPlayerNotification.appleMusicNotificationName,
        object: nil,
        userInfo: ["Player State": "Paused"]
    )
    await Task.yield()

    gatedMusic.release(returning: NowPlayingTrack(artist: "Bill Evans", title: "Waltz for Debby", genre: "Jazz", sourceBundleID: "com.apple.Music"))
    await tickTaskB.value

    t.expectEqual(hB.selector.lastStatus, .noSource, "Stale one-shot read must be discarded when .pausedOrStopped arrived mid-read")
    t.expectEqual(hB.selector.lastArtist, nil, "Stale artist must not be applied after pause")
    hB.selector.enabled = false

    // Case C: Lock + unlock (resumeAfterSuspension bumps epoch) while one-shot attach read is in flight.
    let gatedSpotifyC = GatedSpyProvider(bundleID: "com.spotify.client")
    let hC = makeSelectorHarness(customProviders: ["com.spotify.client": gatedSpotifyC])
    hC.candidates.set([("com.spotify.client", 100)])
    hC.selector.enabled = true

    let tickTaskC = Task { await hC.selector.runTickForTesting() }
    await gatedSpotifyC.waitUntilStarted()

    hC.distCenter.post(name: AutoPresetSelector.screenLockedNotification, object: nil)
    hC.distCenter.post(name: AutoPresetSelector.screenUnlockedNotification, object: nil)
    gatedSpotifyC.release(returning: staleTrack)
    await tickTaskC.value

    t.expect(hC.selector.lastArtist != staleTrack.artist, "Stale one-shot read from before suspend/resume must be discarded via epoch bump")
    hC.selector.enabled = false
}

@available(macOS 14.2, *)
@MainActor
private func testD06PlayingUnreadableClearsPreviousCachedTrack(_ t: TestRunner) async {
    let h = makeSelectorHarness()
    h.candidates.set([("com.spotify.client", 100)])
    h.selector.enabled = true

    // 1. Resolve a normal song on Spotify.
    h.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": "Nocturne in E-flat Major, Op. 9 No. 2", "Artist": "Frederic Chopin"]
    )
    await Task.yield()
    try? await Task.sleep(nanoseconds: 20_000_000)
    t.expectEqual(h.selector.lastArtist, "Frederic Chopin", "Initial song artist should resolve")
    t.expectEqual(h.audio.activePreset.name, EQPreset.classical.name, "Initial song should apply .classical")

    // 2. Spotify switches to an ad break (Playing with empty Artist) -> .playingUnreadable clears stale track & preset.
    h.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": "Ad Break", "Artist": ""]
    )
    t.expectEqual(h.selector.lastArtist, nil, ".playingUnreadable must clear stale lastArtist")
    t.expectEqual(h.selector.lastTitle, nil, ".playingUnreadable must clear stale lastTitle")
    t.expectEqual(h.selector.lastStatus, .unreadable, ".playingUnreadable must set .unreadable")
    t.expectEqual(h.audio.activePreset.name, EQPreset.natural.name, ".playingUnreadable must reset preset to .natural")

    // 3. Subsequent ticks during ad break must perform 0 AppleScript/provider reads.
    for _ in 0..<5 {
        h.clock.advance(by: 1.0)
        await h.selector.runTickForTesting()
    }
    t.expectEqual(totalReads(h.spies), 0, "Ad break (.playingUnreadable) must preserve 0 AppleScript polling")
    t.expectEqual(h.selector.lastArtist, nil, "Ad break must not resurrect previous cached track")

    // 4. Next song starts via distributed notification -> resolves immediately with 0 reads.
    h.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": "Partita in D Minor, BWV 1004", "Artist": "Johann Sebastian Bach"]
    )
    await Task.yield()
    try? await Task.sleep(nanoseconds: 20_000_000)
    t.expectEqual(h.selector.lastArtist, "Johann Sebastian Bach", "Next song after ad should resolve cleanly")
    t.expectEqual(totalReads(h.spies), 0, "Resolution after ad must still perform 0 provider reads")
    h.selector.enabled = false
}

@available(macOS 14.2, *)
@MainActor
private func testD07EventBeforeCoreAudioAndRemoteConnectNoFlicker(_ t: TestRunner) async {
    // 1. Remote Spotify Connect (candidates empty) must NOT flash .playing or trigger Web API.
    var apiCalls = 0
    let hRemote = makeSelectorHarness(
        spotifyConnected: { true },
        spotifyCurrentlyPlaying: {
            apiCalls += 1
            return nil
        }
    )
    hRemote.candidates.set([])
    hRemote.selector.enabled = true
    await hRemote.selector.runTickForTesting()
    t.expectEqual(hRemote.selector.lastStatus, .noSource, "Idle starts at .noSource")

    hRemote.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": "Nocturne in E-flat Major, Op. 9 No. 2", "Artist": "Frederic Chopin"]
    )
    await Task.yield()
    t.expectEqual(hRemote.selector.lastStatus, .noSource, "Remote Spotify Connect must NOT flash .playing when Core Audio is idle")
    t.expectEqual(hRemote.audio.activePreset.name, EQPreset.flat.name, "Remote Spotify Connect must NOT change EQ preset")
    t.expectEqual(apiCalls, 0, "Remote Spotify Connect must NOT trigger Spotify Web API call")

    // After 2.0 s grace window, cached remote track is pruned cleanly.
    hRemote.clock.advance(by: 2.5)
    await hRemote.selector.runTickForTesting()
    t.expectEqual(hRemote.selector.lastStatus, .noSource, "Remote Connect stays .noSource after grace expiry")
    t.expectEqual(totalReads(hRemote.spies), 0, "Remote Connect performs 0 provider reads")
    hRemote.selector.enabled = false

    // 2. Local notification beating Core Audio by 500 ms stays cached and resolves on next tick with 0 AppleScript!
    let hRace = makeSelectorHarness()
    hRace.candidates.set([])
    hRace.selector.enabled = true
    await hRace.selector.runTickForTesting()

    hRace.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": "Nocturne in E-flat Major, Op. 9 No. 2", "Artist": "Frederic Chopin"]
    )
    await Task.yield()
    t.expectEqual(hRace.selector.lastStatus, .noSource, "Pre-CoreAudio notification must not flash before Core Audio confirms")

    // Core Audio confirms Spotify 500 ms later -> tick resolves from cache with 0 AppleScript!
    hRace.clock.advance(by: 0.5)
    hRace.candidates.set([("com.spotify.client", 100)])
    await hRace.selector.runTickForTesting()
    t.expectEqual(hRace.selector.lastStatus, .playing, "Once Core Audio confirms, cached event track must resolve")
    t.expectEqual(hRace.selector.lastArtist, "Frederic Chopin", "Resolved artist must come from cached event track")
    t.expectEqual(hRace.audio.activePreset.name, EQPreset.classical.name, "Resolved preset must apply")
    t.expectEqual(totalReads(hRace.spies), 0, "Resolving pre-CoreAudio cached track must perform 0 provider reads")
    hRace.selector.enabled = false
}

@available(macOS 14.2, *)
@MainActor
private func testF01OptionBHeadphoneDisplayOffContinuity(_ t: TestRunner) async {
    let artworkCalls = AtomicCounter()
    let h = makeSelectorHarness(
        startPollingLoop: true,
        artworkFetcher: { _, _ in
            artworkCalls.increment()
            return "https://img.example/art.jpg"
        }
    )
    h.spies["com.google.Chrome"]?.setTrack(
        NowPlayingTrack(artist: "Chrome Artist", title: "Nocturne, Op. 9 No. 2", genre: nil, sourceBundleID: "com.google.Chrome")
    )
    h.candidates.set([("com.spotify.client", 100), ("com.google.Chrome", 80)])
    h.selector.enabled = true

    // 1. Awake & unlocked: passive push resolves AND fetches artwork.
    h.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": "Nocturne in E-flat Major, Op. 9 No. 2", "Artist": "Frederic Chopin"]
    )
    await Task.yield()
    try? await Task.sleep(nanoseconds: 25_000_000)
    t.expectEqual(h.audio.activePreset.name, EQPreset.classical.name, "Awake push should resolve .classical")
    t.expectEqual(artworkCalls.value, 1, "Awake push should fetch artwork once")

    // 2. Display turns off -> polling suspends completely (0 Chrome reads), but passive headphone track push STILL switches EQ!
    h.wsCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    t.expect(h.selector.isDisplayAsleep, "screensDidSleepNotification sets isDisplayAsleep")
    t.expect(h.selector.isSuspended, "Display sleep sets isSuspended")
    t.expect(!h.selector.isPollingTaskActive, "Polling timer must stay suspended during display sleep")

    let readsAtDisplaySleep = totalReads(h.spies)
    h.clock.advance(by: 5.0)
    await h.selector.runTickForTesting()
    t.expectEqual(totalReads(h.spies), readsAtDisplaySleep, "Display sleep must perform 0 polling reads")

    h.candidates.set([("com.apple.Music", 95), ("com.google.Chrome", 80)])
    h.distCenter.post(
        name: DistributedPlayerNotification.appleMusicNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": "Waltz for Debby", "Artist": "Bill Evans Trio", "Genre": "Jazz"]
    )
    await Task.yield()
    try? await Task.sleep(nanoseconds: 25_000_000)
    t.expectEqual(h.audio.activePreset.name, EQPreset.jazz.name, "F-01 Option B: display-off push must switch EQ preset for headphones")
    t.expectEqual(h.selector.lastArtist, "Bill Evans Trio", "Display-off push should update track metadata")
    t.expectEqual(artworkCalls.value, 1, "F-01 Option B: fetchArtwork must be suppressed while display is asleep")
    t.expectEqual(h.selector.lastArtworkURL, nil, "Artwork URL must stay nil while suppressed")
    t.expectEqual(totalReads(h.spies), readsAtDisplaySleep, "Display-off push must trigger 0 AppleScript reads")

    // 3. Screen locks -> passive push with Core Audio confirmation STILL switches EQ with artwork suppressed; remote Connect ignored!
    h.distCenter.post(name: AutoPresetSelector.screenLockedNotification, object: nil)
    t.expect(h.selector.isScreenLocked, "screenIsLocked sets isScreenLocked")
    t.expect(!h.selector.isPollingTaskActive, "Polling timer must remain suspended while screen is locked")

    // Remote Connect while locked (Spotify NOT in candidates) -> ignored via D-07!
    h.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": "Remote Symphony No. 5", "Artist": "Beethoven"]
    )
    await Task.yield()
    try? await Task.sleep(nanoseconds: 20_000_000)
    t.expectEqual(h.audio.activePreset.name, EQPreset.jazz.name, "Remote Connect while locked must NOT switch preset")
    t.expectEqual(h.selector.lastArtist, "Bill Evans Trio", "Remote Connect while locked must NOT overwrite track")

    // Local Spotify active while locked -> switches EQ preset, artwork still suppressed!
    h.candidates.set([("com.spotify.client", 100)])
    h.distCenter.post(
        name: DistributedPlayerNotification.spotifyNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": "Partita in D Minor, BWV 1004", "Artist": "Johann Sebastian Bach"]
    )
    await Task.yield()
    try? await Task.sleep(nanoseconds: 25_000_000)
    t.expectEqual(h.audio.activePreset.name, EQPreset.classical.name, "F-01 Option B: locked local push must switch EQ preset")
    t.expectEqual(h.selector.lastArtist, "Johann Sebastian Bach", "Locked local push should update artist")
    t.expectEqual(artworkCalls.value, 1, "F-01 Option B: fetchArtwork must stay suppressed while screen is locked")

    // 4. Escalate to system sleep while already locked/display-off -> passive pushes MUST be completely ignored!
    h.wsCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
    t.expect(h.selector.isSystemAsleep, "willSleepNotification sets isSystemAsleep")
    h.candidates.set([("com.apple.Music", 95)])
    h.distCenter.post(
        name: DistributedPlayerNotification.appleMusicNotificationName,
        object: nil,
        userInfo: ["Player State": "Playing", "Name": "Sleep Track", "Artist": "Sleep Artist", "Genre": "Jazz"]
    )
    await Task.yield()
    try? await Task.sleep(nanoseconds: 20_000_000)
    t.expectEqual(h.audio.activePreset.name, EQPreset.classical.name, "System sleep must silence all passive push updates")
    t.expectEqual(h.selector.lastArtist, "Johann Sebastian Bach", "System sleep must not process track pushes")
    t.expectEqual(artworkCalls.value, 1, "System sleep must never fetch artwork")
    h.selector.enabled = false
}

private func testInProcessAppleScriptRunner(_ t: TestRunner) async {
    let ok = await AppleScriptRunner.run(#"return "Song" & "‹|›" & "Artist""#)
    t.expectEqual(ok, .success("Song‹|›Artist"), "In-process OSAScript (OSAKit) should return exact Unicode string")

    let empty = await AppleScriptRunner.run(#"if false then return "never""#)
    t.expectEqual(empty, .success(""), "No-return AppleScript should resolve to .success(\"\")")

    let missing = await AppleScriptRunner.run(#"tell application id "com.poise.definitely.not.installed" to if it is running then return "ok""#)
    t.expectEqual(missing, .appNotRunning, "Uninstalled bundle ID should resolve to .appNotRunning")

    t.expectEqual(
        AppleScriptRunner.classifyError(code: -1743, message: "Not authorized to send Apple events"),
        .permissionDenied,
        "-1743 must classify as .permissionDenied"
    )
    t.expectEqual(
        AppleScriptRunner.classifyError(code: -1728, message: "Can\u{2019}t get application id \"x\"."),
        .appNotRunning,
        "-1728 must classify as .appNotRunning"
    )
    t.expectEqual(
        AppleScriptRunner.classifyError(code: -600, message: "Application isn\u{2019}t running."),
        .appNotRunning,
        "-600 must classify as .appNotRunning"
    )
    t.expectEqual(
        AppleScriptRunner.classifyError(code: -1712, message: "AppleEvent timed out."),
        .otherError(-1712, "AppleEvent timed out."),
        "-1712 must classify as .otherError(-1712, ...)"
    )

    t.expectEqual(
        AppleScriptRunner.targetKey(from: #"tell application id "com.google.Chrome" to return 1"#),
        "com.google.chrome",
        "targetKey should extract bundle ID"
    )
    t.expectEqual(
        AppleScriptRunner.targetKey(from: #"tell application "Safari" to return 1"#),
        "safari",
        "targetKey should extract app name"
    )

    // Verify concurrent execution across 6 distinct target lanes (2 in-flight per lane == maxInFlightPerTarget)
    // has 0 OSA collisions (-1751) and 0 spurious busy rejections.
    await withTaskGroup(of: (Int, AppleScriptResult).self) { group in
        for lane in 0..<6 {
            for iter in 0..<2 {
                let tag = lane * 10 + iter
                group.addTask {
                    let res = await AppleScriptRunner.run("""
                        -- tell application id "com.poise.test.lane\(lane)"
                        return "lane\(lane)-iter\(iter)"
                        """, timeout: 3.0)
                    return (tag, res)
                }
            }
        }
        for await (tag, res) in group {
            let lane = tag / 10
            let iter = tag % 10
            t.expectEqual(res, .success("lane\(lane)-iter\(iter)"), "Concurrent multi-lane OSA run must succeed without -1751 collision")
        }
    }

    // 1. -1712 timeout error propagation through real OSAScript execution + timeout wrapper verification.
    let wrapped = AppleScriptRunner.wrapWithTimeout("return 1", timeout: 2.3)
    t.expect(wrapped.hasPrefix("with timeout of 3 seconds\n"), "wrapWithTimeout must round up and wrap with timeout header")
    t.expect(wrapped.hasSuffix("\nend timeout"), "wrapWithTimeout must close timeout block")
    let timeoutRes = await AppleScriptRunner.run("""
        -- tell application id "com.poise.test.timeout"
        error "AppleEvent timed out." number -1712
        """, timeout: 1.0)
    if case .otherError(let code, _) = timeoutRes {
        t.expectEqual(code, -1712, "Real OSAScript -1712 error must surface as .otherError(-1712, ...)")
    } else {
        t.expect(false, "Expected .otherError(-1712, ...), got \(timeoutRes)")
    }

    // 2. CancellationFlag pre-execution cancel while queued behind an active script on the same lane.
    let blockerCancel = Task {
        await AppleScriptRunner.run("""
            -- tell application id "com.poise.test.cancel"
            delay 0.35
            return "blocker-done"
            """, timeout: 3.0)
    }
    try? await Task.sleep(nanoseconds: 50_000_000)
    let queuedToCancel = Task {
        await AppleScriptRunner.run("""
            -- tell application id "com.poise.test.cancel"
            return "should-not-run"
            """, timeout: 3.0)
    }
    try? await Task.sleep(nanoseconds: 30_000_000)
    queuedToCancel.cancel()
    let cancelRes = await queuedToCancel.value
    let blockerCancelRes = await blockerCancel.value
    t.expectEqual(blockerCancelRes, .success("blocker-done"), "Active script on cancel lane must finish cleanly")
    t.expectEqual(
        cancelRes,
        .otherError(-1712, "AppleScript cancelled before execution"),
        "Queued script cancelled before execution must return pre-execution cancel error"
    )

    // 3. maxInFlightPerTarget = 2 busy rejection + slot release recovery.
    let busy1 = Task {
        await AppleScriptRunner.run("""
            -- tell application id "com.poise.test.busy"
            delay 0.35
            return "b1"
            """, timeout: 3.0)
    }
    let busy2 = Task {
        await AppleScriptRunner.run("""
            -- tell application id "com.poise.test.busy"
            delay 0.10
            return "b2"
            """, timeout: 3.0)
    }
    try? await Task.sleep(nanoseconds: 50_000_000)
    let busy3 = await AppleScriptRunner.run("""
        -- tell application id "com.poise.test.busy"
        return "b3"
        """, timeout: 3.0)
    t.expectEqual(
        busy3,
        .otherError(-1712, "Target queue busy (com.poise.test.busy)"),
        "3rd concurrent call on same lane must be rejected immediately with busy error"
    )
    t.expectEqual(await busy1.value, .success("b1"), "1st busy-lane task must succeed")
    t.expectEqual(await busy2.value, .success("b2"), "2nd busy-lane task must succeed")
    let busyRecovered = await AppleScriptRunner.run("""
        -- tell application id "com.poise.test.busy"
        return "recovered"
        """, timeout: 3.0)
    t.expectEqual(busyRecovered, .success("recovered"), "Lane slots must recover cleanly after in-flight tasks complete")

    // 4. Cross-lane non-blocking execution: slow OSAScript delay on Lane A must NOT block Lane B.
    let slowLaneA = Task {
        await AppleScriptRunner.run("""
            -- tell application id "com.poise.test.slowlane"
            delay 0.40
            return "slow"
            """, timeout: 3.0)
    }
    try? await Task.sleep(nanoseconds: 50_000_000)
    let fastStart = CFAbsoluteTimeGetCurrent()
    let fastRes = await AppleScriptRunner.run("""
        -- tell application id "com.poise.test.fastlane"
        return "fast"
        """, timeout: 3.0)
    let fastElapsed = CFAbsoluteTimeGetCurrent() - fastStart
    t.expectEqual(fastRes, .success("fast"), "Fast sibling lane must succeed while slow lane is delayed")
    t.expect(fastElapsed < 0.25, "Fast sibling lane must not block behind slow lane delay (elapsed=\(fastElapsed)s)")
    t.expectEqual(await slowLaneA.value, .success("slow"), "Slow lane must finish cleanly")
}

// MARK: - Entry Point

@main
enum HotfixUnitTestMain {
    static func main() async {
        DetectionLog.isEnabled = false
        let runner = TestRunner()
        await runMainActorSuite(runner)
        await testInProcessAppleScriptRunner(runner)

        if runner.failed > 0 {
            fputs("HOTFIX UNIT TESTS FAILED: \(runner.failed) failed, \(runner.passed) passed.\n", stderr)
            exit(1)
        }
        print("[OK] All \(runner.passed) hotfix unit assertions passed.")
        exit(0)
    }

    @MainActor
    private static func runMainActorSuite(_ runner: TestRunner) async {
        if #available(macOS 14.2, *) {
            await testEmptyCandidatesZeroReadsAndCleanIdle(runner)
            await testScreenLockAndSleepSuspendPolling(runner)
            await testNonActiveBrowsersNeverQueried(runner)
            await testBrowserBackoffAndTrackBoundary(runner)
            await testDistributedNotificationParsingAndZeroPolling(runner)
            await testD02WakeUnlockResetPreventsWedge(runner)
            await testD03PausedEventDrivenAppDoesNotMaskLowerPriorityApps(runner)
            await testD04SpotifyWebAPIPauseBackoffAndConcurrency(runner)
            await testD05StaleOneShotAttachReadCannotOverwriteNewerEvent(runner)
            await testD06PlayingUnreadableClearsPreviousCachedTrack(runner)
            await testD07EventBeforeCoreAudioAndRemoteConnectNoFlicker(runner)
            await testF01OptionBHeadphoneDisplayOffContinuity(runner)
        } else {
            runner.expect(false, "Requires macOS 14.2+")
        }
        testEnforceSingleInstanceTargetsPoiseAndLegacyEqLume(runner)
    }
}
