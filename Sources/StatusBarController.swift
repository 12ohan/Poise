import Cocoa
import ServiceManagement
import SwiftUI

@available(macOS 26.0, *)
@MainActor
final class StatusBarController: NSObject, NSWindowDelegate {
    static let onboardingKey = "Poise.hasSeenOnboarding"
    private let statusItem: NSStatusItem
    private let audio = AudioEngine()
    private let loginItem = SMAppService.mainApp
    private lazy var autoSelector = AutoPresetSelector(audio: audio)

    private let vm = EQViewModel()
    private var panel: NSPanel?
    private var hostingView: NSHostingView<PopoverView>?
    private var clickMonitor: Any?
    private let spectrum = SpectrumAnalyzer()
    private var displayTimer: Timer?
    /// Level 3 Neural Mastering EQ (Locked M/S v2 + Audio-Driven Track Lock).
    private lazy var mixFixer = MixFixerEngine(audio: audio)
    private var lastMixFixerTrackKey: String = ""
    private var lastCurveKey: String = ""
    private var lastLoadedArtURL: String?
    private var syncPending = false
    private var didFlushForTermination = false

    private let presetDefaultsKey = "Poise.activePresetName"
    private let didRegisterLoginItemKey = "Poise.didRegisterLoginItem"
    private let eqEnabledKey      = "Poise.eqEnabled"
    private let loudnessKey       = "Poise.loudnessCompensation"
    private let xm5SealTrimKey    = "Poise.xm5SealTrimDB"
    private let mixFixerEnabledKey  = "Poise.mixFixerEnabled"
    private let mixFixerStrengthKey = "Poise.mixFixerStrength"

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        configureButton()
        wireActions()
        // Panel & SwiftUI hosting view are built lazily on `showPanel()` and torn down on `hidePanel()`
        // so background menu-bar execution allocates 0 B of Metal/RenderBox unmapped graphics memory.

        restoreActivePreset()
        let savedTrim = UserDefaults.standard.object(forKey: xm5SealTrimKey) as? Double ?? 0.0
        audio.xm5SealTrimDB = Float(min(4.0, max(-3.0, savedTrim)))

        audio.onStateChange = { [weak self] in self?.scheduleSyncVM() }
        autoSelector.onStatusChange = { [weak self] in self?.scheduleSyncVM() }
        // Auto detection is ON at every launch, deliberately, and not restored from the
        // last session.
        autoSelector.enabled = true

        if !UserDefaults.standard.bool(forKey: didRegisterLoginItemKey) {
            try? loginItem.register()
            UserDefaults.standard.set(true, forKey: didRegisterLoginItemKey)
        }
        audio.loudnessCompensationEnabled = UserDefaults.standard.object(forKey: loudnessKey) as? Bool ?? true
        audio.setEnabled(UserDefaults.standard.bool(forKey: eqEnabledKey))
        mixFixer.onUpdate = { [weak self] in self?.scheduleSyncVM() }
        mixFixer.onTrackBoundaryDetected = { [weak self] in
            self?.autoSelector.notifyAudioTrackBoundary()
        }
        let savedStrength = UserDefaults.standard.object(forKey: mixFixerStrengthKey) as? Double ?? Double(MixFixerEngine.defaultStrength)
        mixFixer.strength = Float(savedStrength)
        let savedMixFixerOn = UserDefaults.standard.object(forKey: mixFixerEnabledKey) as? Bool ?? true
        mixFixer.enabled = savedMixFixerOn
        vm.freqs = FrequencyResponse.frequencyAxis(points: 160)
        recomputeCurve()
        syncVM(forceCurve: true)
    }

    /// Unconditional shutdown invoked from both `vm.onQuit` and `AppDelegate.applicationWillTerminate`
    /// so the global muted Core Audio tap is torn down cleanly and disk logs flush
    /// synchronously with 100% reliability (RT-8 / RT-9).
    func shutdownForTermination() {
        stopDisplayTimer()
        removeClickMonitor()
        mixFixer.stopForTermination()
        // Always stop audio unconditionally (muted-tap teardown invariant).
        audio.stop()
        if !didFlushForTermination {
            didFlushForTermination = true
            mixFixer.telemetry?.flush(synchronous: true)
        }
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Poise")
        button.image?.isTemplate = true
        button.action = #selector(togglePanel)
        button.target = self
    }

    private func wireActions() {
        vm.onToggleEQ      = { [weak self] in self?.toggleEnabled() }
        vm.onToggleAuto    = { [weak self] in self?.toggleAuto() }
        vm.onSelectPreset  = { [weak self] name in self?.selectPreset(name) }
        vm.onPrevious      = { [weak self] in self?.transport(.previous) }
        vm.onPlayPause     = { [weak self] in self?.transport(.playPause) }
        vm.onNext          = { [weak self] in self?.transport(.next) }
        vm.onConnectSpotify = { [weak self] in self?.spotifyMenu() }
        vm.onTestAutomation = { [weak self] in self?.testPermissions() }
        vm.onPinTrack = { [weak self] in self?.pinCurrentTrack() }
        vm.onShowDetection = { [weak self] in self?.showDetectionDetail() }
        vm.onToggleLogin    = { [weak self] in self?.toggleLoginItem() }
        vm.onToggleLoudness = { [weak self] in self?.toggleLoudness() }
        vm.onSetXM5SealTrim = { [weak self] val in self?.setXM5SealTrim(val) }
        vm.onToggleMixFixer = { [weak self] in self?.toggleMixFixer() }
        vm.onSetMixFixerStrength = { [weak self] val in self?.setMixFixerStrength(val) }
        vm.onOpenTelemetryLog = { [weak self] in self?.openTelemetryLog() }
        vm.onToggleCurrentOutput = { [weak self] in
            guard let self else { return }
            self.audio.setCurrentOutputAllowed(!self.audio.currentOutputAllowed)
            self.syncVM()
        }
        vm.onOpenPrivacy    = { Self.openProjectPage("PRIVACY.md") }
        vm.onOpenLicenses   = { Self.openProjectPage("THIRD-PARTY.md") }
        vm.onQuit           = { [weak self] in
            self?.shutdownForTermination()
            NSApplication.shared.terminate(nil)
        }
    }

    private static func openProjectPage(_ path: String) {
        guard let url = URL(string: "https://github.com/12ohan/Poise/blob/main/\(path)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// Routes a transport press to whatever supported player is currently playing.
    private func transport(_ action: PlaybackController.Action) {
        Task { await PlaybackController.perform(action) }
    }

    // MARK: Floating panel (lazy build & release — 0 B unmapped graphics while closed)

    @discardableResult
    private func ensurePanel() -> (NSPanel, NSHostingView<PopoverView>) {
        if let p = panel, let hv = hostingView {
            return (p, hv)
        }
        let hv = NSHostingView(rootView: PopoverView(vm: vm))
        hv.translatesAutoresizingMaskIntoConstraints = false
        hostingView = hv

        let container = NSView(frame: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 420))
        container.addSubview(hv)
        NSLayoutConstraint.activate([
            hv.widthAnchor.constraint(equalToConstant: Self.panelWidth),
            hv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hv.topAnchor.constraint(equalTo: container.topAnchor),
            container.trailingAnchor.constraint(equalTo: hv.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: hv.bottomAnchor),
        ])

        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 420),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        p.isFloatingPanel = true
        p.level = .popUpMenu
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.contentView = container
        p.delegate = self
        panel = p
        return (p, hv)
    }

    @objc private func togglePanel() {
        if panel?.isVisible == true { hidePanel() } else { showPanel() }
    }

    static let panelWidth: CGFloat = 336

    func showPanel() {
        syncVM(forceCurve: true)
        guard let button = statusItem.button, let bw = button.window else { return }
        let (p, hv) = ensurePanel()

        // Measure content height with the width hard-pinned to the panel width.
        hv.layoutSubtreeIfNeeded()
        let contentH = max(hv.fittingSize.height, 1)
        let screenH = (bw.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        let panelH = min(contentH, screenH - 24)
        p.setContentSize(NSSize(width: Self.panelWidth, height: panelH))

        let inWindow = button.convert(button.bounds, to: nil)
        let onScreen = bw.convertToScreen(inWindow)
        var x = onScreen.maxX - Self.panelWidth
        var y = onScreen.minY - panelH - 6
        if let screen = bw.screen ?? NSScreen.main {
            let vis = screen.visibleFrame
            x = min(max(vis.minX + 8, x), vis.maxX - Self.panelWidth - 8)
            if y < vis.minY + 8 { y = vis.minY + 8 }
        }
        p.setFrameOrigin(NSPoint(x: x, y: y))
        panelTopY = y + panelH
        p.makeKeyAndOrderFront(nil)

        startDisplayTimer()
        installClickMonitor()
    }

    private var panelTopY: CGFloat = 0

    /// Re-fit when content height changes (e.g. settings expands), keeping the top pinned
    /// under the menu bar. Called from the display timer while the panel is open.
    private func syncPanelSize() {
        guard let p = panel, let hv = hostingView, p.isVisible, panelTopY > 0 else { return }
        let contentH = max(hv.fittingSize.height, 1)
        let screenH = (p.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        let panelH = min(contentH, screenH - 24)
        if abs(panelH - p.frame.height) > 0.5 {
            p.setContentSize(NSSize(width: Self.panelWidth, height: panelH))
            p.setFrameOrigin(NSPoint(x: p.frame.origin.x, y: panelTopY - panelH))
        }
    }

    private func hidePanel() {
        stopDisplayTimer()
        removeClickMonitor()
        if let p = panel {
            p.delegate = nil
            p.orderOut(nil)
            p.contentView = nil
        }
        hostingView = nil
        panel = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        hidePanel()
    }

    /// Dismiss when the user clicks outside the panel (in another app or the desktop).
    private func installClickMonitor() {
        removeClickMonitor()
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.hidePanel()
        }
    }

    private func removeClickMonitor() {
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
    }

    // MARK: Live spectrum

    private func startDisplayTimer() {
        stopDisplayTimer()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickSpectrum() }
        }
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
    }

    private func stopDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = nil
        spectrum?.reset()
    }

    private func tickSpectrum() {
        guard panel?.isVisible == true else { return }
        syncPanelSize()
        if audio.isRunning,
           let (samples, rate) = audio.snapshotAnalysisAudio(seconds: 0.06),
           let analyzer = spectrum {
            vm.spectrum = analyzer.process(samples: samples, sampleRate: rate)
        } else if !vm.spectrum.isEmpty {
            // Decay to flat when nothing is playing / EQ bypassed.
            vm.spectrum = vm.spectrum.map { $0 * 0.8 }
            if (vm.spectrum.max() ?? 0) < 0.01 { vm.spectrum = [] }
        }
    }

    // MARK: Actions

    private func toggleEnabled() {
        audio.setEnabled(!audio.userWantsEQ)
        UserDefaults.standard.set(audio.userWantsEQ, forKey: eqEnabledKey)
        syncVM()
    }

    private func selectPreset(_ name: String) {
        guard let preset = EQPreset.builtIn.first(where: { $0.name == name }) else { return }
        if autoSelector.enabled {
            autoSelector.enabled = false
        }
        audio.activePreset = preset
        UserDefaults.standard.set(name, forKey: presetDefaultsKey)
        syncVM()
    }

    private func toggleAuto() {
        autoSelector.enabled.toggle()
        syncVM()
    }

    private func toggleLoudness() {
        audio.loudnessCompensationEnabled.toggle()
        UserDefaults.standard.set(audio.loudnessCompensationEnabled, forKey: loudnessKey)
        syncVM()
    }

    private func setXM5SealTrim(_ val: Double) {
        let clamped = min(4.0, max(-3.0, (val * 2.0).rounded() / 2.0))
        audio.xm5SealTrimDB = Float(clamped)
        UserDefaults.standard.set(clamped, forKey: xm5SealTrimKey)
        syncVM()
    }

    private func toggleMixFixer() {
        mixFixer.enabled.toggle()
        UserDefaults.standard.set(mixFixer.enabled, forKey: mixFixerEnabledKey)
        syncVM()
    }

    private func setMixFixerStrength(_ val: Double) {
        let clamped = min(1.0, max(0.0, val))
        mixFixer.strength = Float(clamped)
        UserDefaults.standard.set(clamped, forKey: mixFixerStrengthKey)
        syncVM()
    }

    private func openTelemetryLog() {
        mixFixer.telemetry?.flush(synchronous: true)
        let url = mixFixer.telemetry?.logFileURL ?? ANETelemetryLogger.defaultLogFileURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    private func toggleLoginItem() {
        do {
            if loginItem.status == .enabled { try loginItem.unregister() }
            else { try loginItem.register() }
        } catch {
            presentAlert(title: "Could not update login item",
                         body: error.localizedDescription)
        }
        syncVM()
    }

    // MARK: State sync → view model

    private func restoreActivePreset() {
        let savedName = UserDefaults.standard.string(forKey: presetDefaultsKey) ?? EQPreset.flat.name
        if let preset = EQPreset.builtIn.first(where: { $0.name == savedName }) {
            audio.activePreset = preset
        }
    }

    private func recomputeCurve() {
        // Draw the RESOLVED preset at the actual audio sample rate (DSP-5).
        let preset = audio.resolvedPreset
        let sr = audio.currentSampleRate
        vm.responseDB = FrequencyResponse.responseDB(
            bands: preset.bands,
            globalGainDB: preset.globalGainDB(sampleRate: sr),
            sampleRate: sr,
            freqs: vm.freqs
        )
        if !audio.bypassed, let sidePreset = audio.resolvedSidePreset {
            vm.sideResponseDB = FrequencyResponse.responseDB(
                bands: sidePreset.bands,
                globalGainDB: sidePreset.globalGainDB(sampleRate: sr),
                sampleRate: sr,
                freqs: vm.freqs
            )
        } else {
            vm.sideResponseDB = []
        }
        lastCurveKey = curveKey
    }

    /// Cache key for the drawn curve. Includes profile, sample rate, bypass, seal trim,
    /// track LUFS offset, loudness state, and both Mid & Side Mix-Fixer gains.
    private var curveKey: String {
        let loudness = audio.loudnessState
        let sr = audio.currentSampleRate
        let resolvedGlobal = audio.resolvedPreset.globalGainDB(sampleRate: sr)
        let mfMidKey = audio.isMusicPresetActive
            ? audio.mixFixerMidGains.map { String(format: "%.2f", Double($0)) }.joined(separator: ",")
            : ""
        let mfSideKey = audio.isMusicPresetActive
            ? audio.mixFixerSideGains.map { String(format: "%.2f", Double($0)) }.joined(separator: ",")
            : ""
        let mfKey = String(
            format: "%d:%d:%.3f:%@|%@",
            audio.bypassed ? 1 : 0,
            audio.mixFixerActive ? 1 : 0,
            Double(audio.mixFixerHeadroomScale),
            mfMidKey,
            mfSideKey
        )
        let lowGainDB: Double = loudness?.lowGainDB ?? 0.0
        let highGainDB: Double = loudness?.highGainDB ?? 0.0
        return "\(audio.activePreset.name)|\(audio.activeProfile)|\(Int(sr.rounded()))|\(mfKey)|"
            + String(format: "%.2f|%.1f|%.1f|%.1f|%.1f",
                     Double(resolvedGlobal),
                     Double(audio.xm5SealTrimDB),
                     audio.trackLUFSOffsetDB,
                     lowGainDB,
                     highGainDB)
    }

    /// Coalesces rapid `onStateChange` / `onStatusChange` / `onUpdate` callbacks into one
    /// `@MainActor` pass per run-loop turn (ANE-8).
    private func scheduleSyncVM() {
        guard !syncPending else { return }
        syncPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.syncPending else { return }
            self.syncPending = false
            self.syncVMNow(forceCurve: false)
        }
    }

    private func syncVM(forceCurve: Bool = false) {
        syncPending = false
        syncVMNow(forceCurve: forceCurve)
    }

    /// Pure gate for `AutoPresetSelector.externalBoundaryDetectorActive` (`L3` + Fork 4 Option A):
    /// only suppress `AutoPresetSelector`'s 60 s unreadable-source fallback while Mix-Fixer is
    /// actively monitoring music (`audio.isMusicPresetActive && mixFixer.strength > 0.0001`).
    nonisolated static func shouldEnableExternalBoundaryDetector(
        mixFixerEnabled: Bool,
        mixFixerLoaded: Bool,
        mixFixerStrength: Float,
        audioRunning: Bool,
        isMusicPresetActive: Bool
    ) -> Bool {
        mixFixerEnabled && mixFixerLoaded && audioRunning && isMusicPresetActive && mixFixerStrength > 0.0001
    }

    private func syncVMNow(forceCurve: Bool) {
        vm.userWantsEQ = audio.userWantsEQ
        vm.isRunning = audio.isRunning
        vm.bypassReason = audio.bypassReason
        vm.autoOn = autoSelector.enabled
        vm.autoHasSource = autoSelector.enabled && autoSelector.lastStatus == .playing
        vm.detectionStatus   = autoSelector.enabled ? autoSelector.lastStatus : .idle
        vm.detectionSourceApp = autoSelector.lastSourceApp ?? ""
        vm.detectionSourceKind = autoSelector.enabled ? autoSelector.lastSourceKind : nil
        vm.nowArtist = autoSelector.enabled ? (autoSelector.lastArtist ?? "") : ""
        vm.nowTitle  = autoSelector.enabled ? (autoSelector.lastTitle ?? "") : ""
        if let artist = autoSelector.lastArtist, let title = autoSelector.lastTitle,
           autoSelector.lastStatus == .playing {
            vm.canPinTrack = true
            vm.pinnedPresetName = PinnedPresets.presetName(artist: artist, title: title)
        } else {
            vm.canPinTrack = false
            vm.pinnedPresetName = nil
        }
        vm.genreLabelOverride = autoSelector.enabled ? autoSelector.lastGenreLabelOverride : nil
        vm.presetName = audio.activePreset.name
        vm.outputName = audio.outputDeviceName
        vm.canOptInCurrentOutput = audio.currentOutputSupportsOptIn
        vm.currentOutputAllowed = audio.currentOutputAllowed
        let panelVisible = (panel?.isVisible == true)
        if panelVisible || forceCurve {
            vm.spotifyConnected = autoSelector.spotifyAuth.isConnected
            vm.loginEnabled = (loginItem.status == .enabled)
        }
        vm.loudnessOn = audio.loudnessCompensationEnabled
        vm.loudnessAvailable = audio.loudnessAvailable
        let loudness = audio.loudnessState
        vm.loudnessLowDB = loudness?.lowGainDB ?? 0.0
        vm.loudnessHighDB = loudness?.highGainDB ?? 0.0
        vm.xm5SealTrimDB = Double(audio.xm5SealTrimDB)
        vm.canAdjustXM5SealTrim = (audio.activeProfile == .xm5)

        autoSelector.externalBoundaryDetectorActive = Self.shouldEnableExternalBoundaryDetector(
            mixFixerEnabled: mixFixer.enabled,
            mixFixerLoaded: mixFixer.isLoaded,
            mixFixerStrength: mixFixer.strength,
            audioRunning: audio.isRunning,
            isMusicPresetActive: audio.isMusicPresetActive
        )
        mixFixer.syncPresetEligibility(notify: false)
        if autoSelector.lastStatus == .playing {
            let trackKey = "\(autoSelector.lastArtist ?? "")|\(autoSelector.lastTitle ?? "")"
            if trackKey != "|", trackKey != lastMixFixerTrackKey {
                lastMixFixerTrackKey = trackKey
                mixFixer.notifyTrackChanged(trackKey: trackKey)
            }
        } else if !lastMixFixerTrackKey.isEmpty {
            lastMixFixerTrackKey = ""
        }
        vm.mixFixerOn = mixFixer.enabled
        vm.mixFixerLoaded = mixFixer.isLoaded
        vm.mixFixerStrength = Double(mixFixer.strength)
        vm.mixFixerGainsDB = mixFixer.currentGainsDB
        vm.mixFixerMidGainsDB = mixFixer.currentMidGainsDB
        vm.mixFixerSideGainsDB = mixFixer.currentSideGainsDB
        vm.mixFixerSilent = mixFixer.isSilentHold
        vm.mixFixerPausedForNonMusic = mixFixer.isPausedForNonMusic
        vm.mixFixerPausePresetName = mixFixer.pauseReasonPresetName
        vm.mixFixerError = mixFixer.loadError
        vm.mixFixerLockState = mixFixer.lockState.rawValue
        vm.mixFixerLockProgress = mixFixer.lockProgressWindows
        let tSnap = mixFixer.telemetry?.currentSnapshot ?? ANETelemetryLogger.Snapshot()
        vm.telemetryANEMs = tSnap.p50ANEMs > 0 ? tSnap.p50ANEMs : tSnap.lastANEMs
        vm.telemetryGPUWatts = tSnap.gpuWatts
        vm.telemetryGPUThrottles = tSnap.totalGPUThrottles
        vm.telemetryAnomalies = tSnap.anomalyCount

        // Skip expensive curve recomputation while popover is hidden; showPanel() passes forceCurve: true.
        if (forceCurve || panelVisible) && (lastCurveKey != curveKey || vm.responseDB.isEmpty) {
            recomputeCurve()
        }
        loadArtworkIfChanged()
        configureButtonState()
    }

    private func loadArtworkIfChanged() {
        let url = autoSelector.lastArtworkURL
        guard url != lastLoadedArtURL else { return }
        lastLoadedArtURL = url
        guard let url else { vm.artwork = nil; vm.artworkAccent = nil; return }
        Task { [weak self] in
            guard let data = await ArtworkLoader.loadData(url) else { return }
            guard let self, self.autoSelector.lastArtworkURL == url, let img = NSImage(data: data) else { return }
            self.vm.artwork = img
            self.vm.artworkAccent = ArtworkLoader.vibrantColor(from: img)
        }
    }

    private func configureButtonState() {
        guard let button = statusItem.button else { return }
        let symbol = audio.isRunning ? "waveform.path.ecg" : "waveform"
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Poise")
        button.image?.isTemplate = true
    }

    private func presentAlert(title: String, body: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.runModal()
    }

    // MARK: Diagnostics / Spotify

    private func testPermissions() {
        let apps: [(String, String)] = [
            ("Spotify",     #"tell application id "com.spotify.client" to if it is running then return name of current track"#),
            ("Apple Music", #"tell application id "com.apple.Music"    to if it is running then return name of current track"#),
            ("Chrome",      #"tell application id "com.google.Chrome"  to if it is running then if (count of windows) > 0 then return URL of active tab of front window"#),
            ("Safari",      #"tell application "Safari"                to if it is running then if (count of windows) > 0 then return URL of current tab of front window"#),
            ("Arc",         #"tell application id "company.thebrowser.Browser" to if it is running then if (count of windows) > 0 then return URL of active tab of front window"#),
            ("Brave",       #"tell application id "com.brave.Browser"  to if it is running then if (count of windows) > 0 then return URL of active tab of front window"#),
            ("Edge",        #"tell application id "com.microsoft.edgemac" to if it is running then if (count of windows) > 0 then return URL of active tab of front window"#),
        ]
        Task { @MainActor in
            var report = "Each line is a source. ✓ = allowed, ⚠ = not allowed, • = closed/absent\n\n"
            for (name, script) in apps {
                switch await AppleScriptRunner.run(script) {
                case .success(let s):      report += "✓ \(name): \(s.isEmpty ? "(not playing)" : String(s.prefix(50)))\n"
                case .permissionDenied:    report += "⚠ \(name): automation permission DENIED\n"
                case .appNotRunning:       report += "• \(name): not installed or not running\n"
                case .otherError(let c, let m): report += "✗ \(name): error \(c) — \(m.prefix(60))\n"
                }
            }
            report += "\nIf you see ⚠: System Settings → Privacy & Security → Automation → Poise"
            let alert = NSAlert()
            alert.messageText = "Automation access status"
            alert.informativeText = report
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Open Settings")
            if alert.runModal() == .alertSecondButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func showDetectionDetail() {
        let alert = NSAlert()
        alert.messageText = "Why this genre?"
        alert.informativeText = autoSelector.lastDetection + """


            Reading it: `[name ♪]` came from MusicBrainz votes, `[name ♯]` from a classical \
            work title, a bare `[name]` from the iTunes catalog, and `[style · NN%]` is the \
            audio classifier naming its single most probable Discogs style.
            """
        alert.runModal()
    }

    private func pinCurrentTrack() {
        guard let artist = autoSelector.lastArtist, let title = autoSelector.lastTitle else { return }
        let current = PinnedPresets.presetName(artist: artist, title: title)

        let alert = NSAlert()
        alert.messageText = "Pin a preset to this track"
        alert.informativeText = "\(artist) — \(title)\n\nA pinned track always uses this curve. Detection is skipped for it entirely."

        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 25))
        let presets = EQPreset.builtIn
        popup.addItems(withTitles: presets.map(\.name))
        popup.selectItem(at: presets.firstIndex { $0.name == (current ?? audio.activePreset.name) } ?? 0)
        alert.accessoryView = popup

        alert.addButton(withTitle: "Pin")
        alert.addButton(withTitle: "Cancel")
        if current != nil { alert.addButton(withTitle: "Remove pin") }

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let chosen = presets[max(0, popup.indexOfSelectedItem)]
            PinnedPresets.set(chosen.name, artist: artist, title: title)
        case .alertThirdButtonReturn:
            PinnedPresets.set(nil, artist: artist, title: title)
        default:
            return
        }
        autoSelector.forgetCurrentTrack()
        syncVM()
    }

    // MARK: Spotify OAuth connect flow

    private func spotifyMenu() {
        let auth = autoSelector.spotifyAuth
        if auth.isConnected {
            let alert = NSAlert()
            alert.messageText = "Spotify connection"
            alert.informativeText = "Poise is connected to your Spotify account. Pre-fetch is active.\n\nDo you want to disconnect?"
            alert.addButton(withTitle: "Stay connected")
            alert.addButton(withTitle: "Disconnect")
            if alert.runModal() == .alertSecondButtonReturn { auth.disconnect(); syncVM(forceCurve: true) }
            return
        }
        if auth.clientID == nil || auth.clientID?.isEmpty == true { promptForClientID(); return }
        startConnectFlow()
    }

    private func promptForClientID() {
        let alert = NSAlert()
        alert.messageText = "Spotify Client ID required"
        alert.informativeText = """
        Create an app in the Spotify Developer dashboard:

        1. https://developer.spotify.com/dashboard
        2. "Create app" → name: Poise
        3. Redirect URI: \(SpotifyAuth.redirectURI)
        4. Choose the Web API → Save
        5. Copy the Client ID from Settings and paste it below
        """
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        input.placeholderString = "32-character hex Client ID"
        alert.accessoryView = input
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Open Dashboard")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let id = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { return }
            autoSelector.spotifyAuth.setClientID(id)
            startConnectFlow()
        case .alertSecondButtonReturn:
            if let url = URL(string: "https://developer.spotify.com/dashboard") { NSWorkspace.shared.open(url) }
        default: break
        }
    }

    private func startConnectFlow() {
        Task { @MainActor in
            do {
                try await autoSelector.spotifyAuth.connect()
                syncVM(forceCurve: true)
                presentAlert(title: "Spotify connected ✓",
                             body: "Pre-fetch active. In automatic preset mode the next track is prepared in advance.")
            } catch {
                presentAlert(title: "Connection failed",
                             body: error.localizedDescription)
            }
        }
    }
}
