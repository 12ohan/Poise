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

// MARK: - Suite

@available(macOS 14.2, *)
@MainActor
private func makeSelectorHarness() -> (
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
    var spyList: [SpyProvider] = []
    var spyMap: [String: SpyProvider] = [:]
    for id in bundleIDs {
        let s = SpyProvider(bundleID: id)
        spyList.append(s)
        spyMap[id] = s
    }

    let candidates = CandidateBox()
    let clock = MutableClock()
    let distCenter = NotificationCenter()
    let wsCenter = NotificationCenter()

    let selector = AutoPresetSelector(
        audio: audio,
        providers: spyList,
        sourceCandidatesProvider: { candidates.get() },
        nowProvider: { clock.now() },
        distributedNotificationCenter: distCenter,
        workspaceNotificationCenter: wsCenter,
        skipNetworkLookups: true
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
    let h = makeSelectorHarness()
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
    t.expect((h.spies["com.google.Chrome"]?.readCount ?? 0) >= 3, "notifyAudioTrackBoundary() must bypass remaining browser backoff")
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
    t.expectEqual(spMissingFields, nil, "Spotify Playing with empty Artist should return nil")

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
}

private func testInProcessAppleScriptRunner(_ t: TestRunner) async {
    let ok = await AppleScriptRunner.run(#"return "Song" & "‹|›" & "Artist""#)
    t.expectEqual(ok, .success("Song‹|›Artist"), "In-process NSAppleScript should return exact Unicode string")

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
}

// MARK: - Entry Point

@main
enum HotfixUnitTestMain {
    static func main() async {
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
        } else {
            runner.expect(false, "Requires macOS 14.2+")
        }
        testEnforceSingleInstanceTargetsPoiseAndLegacyEqLume(runner)
    }
}
