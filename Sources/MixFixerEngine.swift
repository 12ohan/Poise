#if !APP_STORE
import CoreML
import Foundation

/// Level 3 Real-Time Neural Mastering EQ ("Mix-Fixer") using solo Pure-FP32 `ced_mini_44k`
/// (`~2.5 ms` CPU-only, 0.0% GPU contention, machine-exact PyTorch parity) with an
/// audio-driven per-track locked mastering state machine (`FLUSHING -> CONVERGING -> LOCKED`):
///
///   - Primary track-boundary detection works even on unreadable browser tabs:
///       (a) Inter-track silence gap (`RMS < -45 dBFS` >= 1.5 s followed by `RMS >= -38 dBFS`)
///       (b) Sustained spectral novelty (62-band zero-mean cosine distance > 0.18 across 2
///           consecutive non-overlapping 3 s windows = 6 s sustained shift)
///       (c) Opportunistic non-empty metadata `trackKey` fast-path
///   - `FLUSHING`: stamps `resetFrameEpoch`, clears accumulator & `trackLUFSOffsetDB`, runs 0 Hz
///     CoreML until >= 3.25 s of fresh track audio has entered the stereo ring.
///   - `CONVERGING` (3..60 s): non-overlapping 3.0 s active windows (`RMS >= -36 dBFS`) updated via
///     unbiased energy-weighted, weight-gated Huber Robbins-Monro (`wSum >= 2.0`, ±2.5 dB clip)
///     with an actuation confidence ramp (prevents quiet-intro slams without biasing `thetaRaw`),
///     clamp-before-scale strength linearity (`clamp(thetaRaw, ±3.5) * strength`), asymmetric
///     actuation slewing (`alphaCut = 0.55`, `alphaBoost = 0.35`), and slow BS.1770-4 track-LUFS.
///   - `LOCKED`: freezes `thetaRaw` (`0.0 Hz` CoreML!), smoothly settles any residual slew lag at
///     1 Hz without a lock-step jump, and monitors cheap 62-band novelty every 3 s and silence gaps
///     every 1 s.
///   - Built-in continuous SoundAnalysis speech gate (`>= 2` consecutive speech windows) pauses
///     Mix-Fixer cleanly on podcasts even on Spotify/YT Music or manual mode.
@available(macOS 14.2, *)
@MainActor
final class MixFixerEngine {
    nonisolated static let bandCount = 8
    nonisolated static let liveClampDB: Float = 3.5
    nonisolated static let maxLockWindows = 15
    nonisolated static let minEarlyLockWindows = 8

    enum TrackLockState: String, Sendable {
        case flushing
        case converging
        case locked
    }

    /// Exact 8 mastering bands matching `train_mixfixer.py` & `AVAudioUnitEQ` RBJ biquads 1:1.
    struct BandSpec: Sendable {
        let name: String
        let freq: Float
        let filterType: EQBand.FilterType
        let bandwidthOctaves: Float
    }

    static let bandSpecs: [BandSpec] = [
        BandSpec(name: "50",   freq: 50.0,    filterType: .lowShelf,   bandwidthOctaves: 1.899969),
        BandSpec(name: "125",  freq: 125.0,   filterType: .parametric, bandwidthOctaves: 1.169925),
        BandSpec(name: "280",  freq: 280.0,   filterType: .parametric, bandwidthOctaves: 1.009759),
        BandSpec(name: "650",  freq: 650.0,   filterType: .parametric, bandwidthOctaves: 1.009759),
        BandSpec(name: "1.5k", freq: 1500.0,  filterType: .parametric, bandwidthOctaves: 1.009759),
        BandSpec(name: "3.2k", freq: 3200.0,  filterType: .parametric, bandwidthOctaves: 0.944821),
        BandSpec(name: "6.5k", freq: 6500.0,  filterType: .parametric, bandwidthOctaves: 0.887618),
        BandSpec(name: "11k",  freq: 11000.0, filterType: .highShelf,  bandwidthOctaves: 1.899969),
    ]

    static let zeroGains: [Float] = [Float](repeating: 0, count: 8)
    static let zeroBands: [EQBand] = makeEQBands(gainsDB: zeroGains)

    static func makeEQBands(gainsDB: [Float]) -> [EQBand] {
        guard gainsDB.count == bandSpecs.count else { return [] }
        return zip(bandSpecs, gainsDB).map { spec, g in
            EQBand(frequency: spec.freq, gain: g, bandwidth: spec.bandwidthOctaves, filterType: spec.filterType)
        }
    }

    // Thresholds (Report 2 §2.4.2 + RT-6): strictly monotonic
    // silenceDecayRMS (-52) < gapQuietRMS (-45) < gapResumeRMS (-38) < activeIntroRMS (-36)
    private nonisolated static let silenceDecayRMS: Float = 0.0025      // -52.0 dBFS
    private nonisolated static let gapQuietRMS: Float = 0.0056234       // -45.0 dBFS
    private nonisolated static let gapResumeRMS: Float = 0.0125893      // -38.0 dBFS
    private nonisolated static let activeIntroRMS: Float = 0.0158489    // -36.0 dBFS
    private nonisolated static let silenceGapMinSeconds: Double = 1.5
    private nonisolated static let noveltyThreshold: Float = 0.18
    private nonisolated static let alphaCut: Float = 0.55
    private nonisolated static let alphaBoost: Float = 0.35
    private nonisolated static let silenceDecayFactor: Float = 0.45
    private nonisolated static let confidenceRampPriorW: Double = 0.5
    private nonisolated static let confidenceFullWindows: Double = 6.0
    private nonisolated static let lockSettleSnapEpsDB: Float = 0.02

    private weak var audio: AudioEngine?
    let telemetry = ANETelemetryLogger()

    /// Whether Mix-Fixer neural mastering EQ is active.
    var enabled: Bool = false {
        didSet {
            if enabled != oldValue {
                epoch &+= 1
                if enabled {
                    ensureModelsLoaded()
                    syncPresetEligibility(notify: false)
                    resetTrackStateForFlush(audioDriven: false, notify: false)
                    updateAudioMixFixerActive()
                    startLoop()
                } else {
                    stopLoop()
                    resetGainsToFlat()
                }
                onUpdate?()
            }
        }
    }

    /// 0.0 ... 1.0 user strength scaling (default 0.60 = tasteful mastering touch).
    var strength: Float = 0.60 {
        didSet {
            strength = min(1.0, max(0.0, strength))
            guard abs(strength - oldValue) > 1e-6 else { return }
            if enabled {
                if strength <= 0.0001 {
                    epoch &+= 1
                    currentGainsDB = Self.zeroGains
                    audio?.setMixFixerBands(Self.zeroBands, notify: false)
                    updateAudioMixFixerActive()
                } else if strength > oldValue {
                    // Increase headroom reserve before widening live bands so peaks never outrun headroom.
                    updateAudioMixFixerActive()
                    applyScaledTarget()
                } else {
                    // Narrow live bands before shrinking headroom reserve so peaks never outrun headroom.
                    applyScaledTarget()
                    updateAudioMixFixerActive()
                }
                onUpdate?()
            }
        }
    }

    private(set) var isLoaded = false
    private(set) var loadError: String? = nil
    private(set) var currentGainsDB: [Float] = [Float](repeating: 0, count: 8)
    private(set) var rawPredictedGainsDB: [Float] = [Float](repeating: 0, count: 8)
    private(set) var isSilentHold = true
    /// True while auto-paused because the active preset is non-music (`.voice` or `.flat`) or speech gate engaged.
    private(set) var isPausedForNonMusic = false
    /// Active non-music pause reason for UI feedback (`EQPreset.voice.name`, `EQPreset.flat.name`, etc.).
    private(set) var pauseReasonPresetName: String? = nil
    /// Current per-track locking state (`flushing`, `converging`, `locked`).
    private(set) var lockState: TrackLockState = .flushing
    /// Active 3 s windows accumulated toward lock (`0...maxLockWindows`) for UI progress display.
    var lockProgressWindows: Int { activeWindows }

    var onUpdate: (() -> Void)?
    /// Fired whenever an audio-driven track boundary (silence gap or sustained spectral shift) triggers `TRACK_RESET`.
    var onTrackBoundaryDetected: (() -> Void)?

    private var timer: Timer?
    private let workQueue = DispatchQueue(label: "com.12ohan.Poise.mixfixer.inference", qos: .userInitiated)
    private var inFlight = false
    private var loadTask: Task<Void, Never>?
    private var epoch: UInt64 = 0

    // Per-track state machine fields (owned on @MainActor)
    private weak var lastObservedRing: StereoAnalysisRingBuffer?
    private var resetFrameEpoch: UInt64 = 0
    private var lastAnalyzedFrame: UInt64 = 0
    private var lastNoveltyFrame: UInt64 = 0
    private var lastSpeechCheckFrame: UInt64 = 0
    private var lastTrackKey: String = ""
    private var thetaRaw: [Float] = [Float](repeating: 0, count: 8)
    private var wSum: Double = 0.0
    private var activeWindows: Int = 0
    private var stableWindows: Int = 0
    private var refSpectralProfile: [Float]? = nil
    private var refProfileCount: Int = 0
    private var noveltyStreak: Int = 0
    private var quietStartTime: CFAbsoluteTime? = nil
    private var sawSilenceGap: Bool = false
    private var lufsEnergySum: Double = 0.0
    private var lufsCount: Int = 0
    private var lufsCommittedOnStabilize: Bool = false
    private var isPausedForSpeech: Bool = false
    private var speechStreak: Int = 0
    private var nonSpeechStreak: Int = 0

    // Owned exclusively on `workQueue`
    private nonisolated(unsafe) var extractor: MixFixerFeatureExtractor?
    private nonisolated(unsafe) var miniModel: MLModel?

    init(audio: AudioEngine) {
        self.audio = audio
    }

    func stopForTermination() {
        epoch &+= 1
        stopLoop()
        audio?.setMixFixerHeadroom(active: false, scale: 0.0)
    }

    /// Opportunistic metadata fast-path: triggers `TRACK_RESET` ONLY when `trackKey` is non-empty,
    /// not `"|"`, and differs from the last non-empty `trackKey`.
    func notifyTrackChanged(trackKey: String) {
        let trimmed = trackKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "|" else { return }
        guard trimmed != lastTrackKey else { return }
        let hadPrevious = !lastTrackKey.isEmpty
        lastTrackKey = trimmed
        guard enabled else { return }
        // If we had a previous track OR had already accumulated windows/locked on an unreadable source,
        // flush cleanly so Track A's tail never contaminates Track B.
        if hadPrevious || activeWindows > 0 || lockState != .flushing {
            resetTrackStateForFlush(audioDriven: false, notify: true)
        }
    }

    private func ensureModelsLoaded() {
        guard !isLoaded, loadTask == nil else { return }
        let telemetryRef = telemetry
        loadTask = Task { [weak self] in
            guard let self else { return }
            let result: Result<Void, Error> = await withCheckedContinuation { cont in
                self.workQueue.async {
                    if self.extractor == nil {
                        self.extractor = MixFixerFeatureExtractor()
                    }
                    guard let resURL = Bundle.main.resourceURL else {
                        cont.resume(returning: .failure(NSError(
                            domain: "MixFixerEngine", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Missing app Resources directory"]
                        )))
                        return
                    }
                    let miniURL = resURL.appendingPathComponent("MixFixer_ced_mini_44k.mlmodelc")
                    let cfg = MLModelConfiguration()
                    // Solo Pure-FP32 model strictly on CPU: 0.00003 dB PyTorch parity, ~2.5 ms, 0.0% GPU contention.
                    cfg.computeUnits = .cpuOnly
                    do {
                        let mMini = try MLModel(contentsOf: miniURL, configuration: cfg)
                        self.miniModel = mMini
                        telemetryRef.recordModelComputePlan(modelURL: miniURL, config: cfg)
                        cont.resume(returning: .success(()))
                    } catch {
                        cont.resume(returning: .failure(error))
                    }
                }
            }

            self.loadTask = nil
            switch result {
            case .success:
                self.isLoaded = true
                self.loadError = nil
            case .failure(let error):
                self.loadError = error.localizedDescription
            }
            self.onUpdate?()
        }
    }

    private func startLoop() {
        stopLoop()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    private func stopLoop() {
        timer?.invalidate()
        timer = nil
    }

    private func updateAudioMixFixerActive() {
        guard let audio else { return }
        let eligible = enabled && !isPausedForNonMusic && !isPausedForSpeech && audio.isMusicPresetActive && strength > 0.0001
        audio.setMixFixerHeadroom(active: eligible, scale: eligible ? strength : 0.0)
    }

    private func resetGainsToFlat() {
        thetaRaw = Self.zeroGains
        rawPredictedGainsDB = Self.zeroGains
        currentGainsDB = Self.zeroGains
        wSum = 0.0
        activeWindows = 0
        stableWindows = 0
        refSpectralProfile = nil
        refProfileCount = 0
        noveltyStreak = 0
        quietStartTime = nil
        sawSilenceGap = false
        lufsEnergySum = 0.0
        lufsCount = 0
        lufsCommittedOnStabilize = false
        speechStreak = 0
        nonSpeechStreak = 0
        isPausedForSpeech = false
        isSilentHold = true
        isPausedForNonMusic = false
        pauseReasonPresetName = nil
        lockState = .flushing
        audio?.trackLUFSOffsetDB = 0.0
        audio?.setMixFixerBands([], notify: false)
        audio?.setMixFixerHeadroom(active: false, scale: 0.0)
    }

    private func resetTrackStateForFlush(audioDriven: Bool, notify: Bool) {
        epoch &+= 1
        lockState = .flushing
        let currentFrame = audio?.stereoAnalysisRingHandle?.ring.totalFramesWritten ?? 0
        resetFrameEpoch = currentFrame
        lastAnalyzedFrame = currentFrame
        lastNoveltyFrame = currentFrame
        lastSpeechCheckFrame = currentFrame
        thetaRaw = Self.zeroGains
        rawPredictedGainsDB = Self.zeroGains
        currentGainsDB = Self.zeroGains
        wSum = 0.0
        activeWindows = 0
        stableWindows = 0
        refSpectralProfile = nil
        refProfileCount = 0
        noveltyStreak = 0
        quietStartTime = nil
        sawSilenceGap = false
        lufsEnergySum = 0.0
        lufsCount = 0
        lufsCommittedOnStabilize = false
        speechStreak = 0
        nonSpeechStreak = 0
        if isPausedForSpeech {
            isPausedForSpeech = false
            if audio?.isMusicPresetActive == true {
                isPausedForNonMusic = false
                pauseReasonPresetName = nil
            }
        }
        isSilentHold = true
        audio?.trackLUFSOffsetDB = 0.0
        audio?.setMixFixerBands(Self.zeroBands, notify: false)
        updateAudioMixFixerActive()
        if audioDriven {
            onTrackBoundaryDetected?()
        }
        if notify {
            onUpdate?()
        }
    }

    /// Pause immediately on non-music presets (`.voice`, `.flat`) so Mix-Fixer neither
    /// fights speech intelligibility EQ nor wastes cycles; resume cleanly on music.
    func syncPresetEligibility(notify: Bool = true) {
        guard enabled, let audio else { return }
        if !audio.isMusicPresetActive {
            let reason = audio.activePreset.name
            let hasNonZero = currentGainsDB.contains(where: { abs($0) > 0.001 })
            let changed = !isPausedForNonMusic || pauseReasonPresetName != reason || hasNonZero
            if changed {
                epoch &+= 1
                isPausedForNonMusic = true
                pauseReasonPresetName = reason
                thetaRaw = Self.zeroGains
                rawPredictedGainsDB = Self.zeroGains
                currentGainsDB = Self.zeroGains
                isSilentHold = true
                audio.setMixFixerBands(Self.zeroBands, notify: false)
                audio.setMixFixerHeadroom(active: false, scale: 0.0)
                if notify { onUpdate?() }
            } else {
                updateAudioMixFixerActive()
            }
        } else if isPausedForSpeech {
            let reason = EQPreset.voice.name
            let hasNonZero = currentGainsDB.contains(where: { abs($0) > 0.001 })
            let changed = !isPausedForNonMusic || pauseReasonPresetName != reason || hasNonZero
            isPausedForNonMusic = true
            pauseReasonPresetName = reason
            if changed {
                epoch &+= 1
                thetaRaw = Self.zeroGains
                rawPredictedGainsDB = Self.zeroGains
                currentGainsDB = Self.zeroGains
                isSilentHold = true
                audio.setMixFixerBands(Self.zeroBands, notify: false)
                audio.setMixFixerHeadroom(active: false, scale: 0.0)
                if notify { onUpdate?() }
            } else {
                updateAudioMixFixerActive()
            }
        } else if isPausedForNonMusic {
            epoch &+= 1
            isPausedForNonMusic = false
            pauseReasonPresetName = nil
            resetTrackStateForFlush(audioDriven: false, notify: notify)
        } else {
            updateAudioMixFixerActive()
        }
    }

    /// Smooth early-convergence actuation confidence (`0...1`) decoupled from the unbiased
    /// Robbins-Monro estimator `thetaRaw`: attenuates quiet-intro window 1 (~17%) without
    /// introducing permanent zero-shrinkage bias on quiet tracks or distorting `useHuber` / early-lock.
    private func convergenceConfidence() -> Float {
        if lockState == .locked { return 1.0 }
        let energyConf = wSum / (wSum + Self.confidenceRampPriorW)
        let windowConf = Double(activeWindows) / Self.confidenceFullWindows
        return Float(min(1.0, max(energyConf, windowConf)))
    }

    /// Maps raw predicted gains to applied EQ targets using clamp-before-scale:
    /// `clamp(raw, -liveClampDB, +liveClampDB) * strength * confidence`.
    /// Guarantees `|gain_i| <= liveClampDB * strength` at every band so `AudioEngine`'s
    /// strength-scaled headroom budget is mathematically exact with 0.0% overshoot.
    private func scaledTarget(for raw: [Float], confidence: Float) -> [Float] {
        guard strength > 0.0001, confidence > 0.0001 else { return Self.zeroGains }
        let effScale = strength * min(1.0, max(0.0, confidence))
        return raw.map { g -> Float in
            let clampedRaw = min(Self.liveClampDB, max(-Self.liveClampDB, g))
            return clampedRaw * effScale
        }
    }

    private func applyScaledTarget() {
        // RT-6: Never resurrect stale gains while silent, paused, or on non-music presets.
        guard !isSilentHold, !isPausedForNonMusic, !isPausedForSpeech,
              audio?.isMusicPresetActive == true else { return }
        if strength <= 0.0001 {
            currentGainsDB = Self.zeroGains
            audio?.setMixFixerBands(Self.zeroBands, notify: false)
            return
        }
        let target = scaledTarget(for: rawPredictedGainsDB, confidence: convergenceConfidence())
        currentGainsDB = target
        audio?.setMixFixerBands(Self.makeEQBands(gainsDB: target), notify: false)
    }

    /// Smoothly finishes slewing `currentGainsDB` toward the locked target at 1 Hz (0.0 Hz CoreML)
    /// so transitioning to `.locked` never produces an audible step jump.
    private func stepLockedSettleIfNeeded() {
        guard lockState == .locked,
              !isSilentHold,
              !isPausedForNonMusic,
              !isPausedForSpeech,
              strength > 0.0001,
              let audio,
              audio.isMusicPresetActive else { return }
        let target = scaledTarget(for: thetaRaw, confidence: 1.0)
        var changed = false
        var nextGains = currentGainsDB
        for i in 0..<Self.bandCount {
            let diff = target[i] - currentGainsDB[i]
            if abs(diff) <= Self.lockSettleSnapEpsDB {
                if abs(diff) > 1e-4 {
                    nextGains[i] = target[i]
                    changed = true
                }
            } else {
                let alpha: Float = (diff < 0) ? Self.alphaCut : Self.alphaBoost
                nextGains[i] = currentGainsDB[i] + alpha * diff
                changed = true
            }
        }
        guard changed else { return }
        currentGainsDB = nextGains
        audio.setMixFixerBands(Self.makeEQBands(gainsDB: nextGains), notify: false)
        onUpdate?()
    }

    // MARK: - 1 Hz Heartbeat & Background Worker

    private enum WorkerOutcome: Sendable {
        case noop(shortRMS: Float, totalWritten: UInt64)
        case silenceDecay(shortRMS: Float, totalWritten: UInt64)
        case speechChecked(shortRMS: Float, totalWritten: UInt64, isSpeech: Bool, isClearMusic: Bool)
        case noveltyChecked(
            shortRMS: Float,
            totalWritten: UInt64,
            profile: [Float],
            winRMS: Float,
            speechGate: (isSpeech: Bool, isClearMusic: Bool)?
        )
        case quietConvergeWindow(
            shortRMS: Float,
            totalWritten: UInt64,
            profile: [Float]
        )
        case inferred(
            shortRMS: Float,
            totalWritten: UInt64,
            rawPred: [Float],
            profile: [Float],
            winRMS: Float,
            winLUFS: Double,
            featMs: Double,
            inferMs: Double,
            speechGate: (isSpeech: Bool, isClearMusic: Bool)?
        )
        case failed(String)
    }

    private func tick() {
        guard enabled, let audio else { return }
        syncPresetEligibility(notify: true)
        guard isLoaded, !inFlight, audio.isRunning else { return }
        // Only run background ticks when active on music OR when speech-paused (to detect music resumption).
        guard audio.isMusicPresetActive else { return }
        guard !isPausedForNonMusic || isPausedForSpeech else { return }
        // Smoothly finish any residual post-lock slew at 1 Hz without running CoreML.
        stepLockedSettleIfNeeded()
        // Zero @MainActor ring copy: grab only the Sendable ring handle here.
        guard let handle = audio.stereoAnalysisRingHandle else { return }

        // If the AudioEngine recreated its stereo ring (device/sample-rate change), re-anchor frame counters safely.
        if lastObservedRing !== handle.ring {
            lastObservedRing = handle.ring
            let cur = handle.ring.totalFramesWritten
            resetFrameEpoch = cur
            lastAnalyzedFrame = cur
            lastNoveltyFrame = cur
            lastSpeechCheckFrame = cur
        }

        inFlight = true
        let capturedEpoch = epoch
        let curState = lockState
        let curResetEpoch = resetFrameEpoch
        let curLastAnalyzed = lastAnalyzedFrame
        let curLastNovelty = lastNoveltyFrame
        let curLastSpeechCheck = lastSpeechCheckFrame
        let curActiveWindows = activeWindows
        let curPausedSpeech = isPausedForSpeech
        let curSpeechStreak = speechStreak

        workQueue.async { [weak self] in
            guard let self, let ext = self.extractor, let mMini = self.miniModel else {
                Task { @MainActor in self?.inFlight = false }
                return
            }

            let outcome = Self.runBackgroundStep(
                ring: handle.ring,
                sampleRate: handle.sampleRate,
                extractor: ext,
                model: mMini,
                lockState: curState,
                resetFrameEpoch: curResetEpoch,
                lastAnalyzedFrame: curLastAnalyzed,
                lastNoveltyFrame: curLastNovelty,
                lastSpeechCheckFrame: curLastSpeechCheck,
                activeWindows: curActiveWindows,
                isPausedForSpeech: curPausedSpeech,
                speechStreak: curSpeechStreak
            )

            Task { @MainActor in
                self.inFlight = false
                self.applyBackgroundOutcome(outcome, capturedEpoch: capturedEpoch, sampleRate: handle.sampleRate)
            }
        }
    }

    private nonisolated static func runBackgroundStep(
        ring: StereoAnalysisRingBuffer,
        sampleRate sr: Double,
        extractor ext: MixFixerFeatureExtractor,
        model mMini: MLModel,
        lockState: TrackLockState,
        resetFrameEpoch: UInt64,
        lastAnalyzedFrame: UInt64,
        lastNoveltyFrame: UInt64,
        lastSpeechCheckFrame: UInt64,
        activeWindows: Int,
        isPausedForSpeech: Bool,
        speechStreak: Int
    ) -> WorkerOutcome {
        let totalWritten = ring.totalFramesWritten
        let shortFrames = max(MixFixerFeatureExtractor.nFFT, Int(sr))
        guard let (sL, sR) = ring.snapshotLast(frames: shortFrames) else {
            return .noop(shortRMS: 0, totalWritten: totalWritten)
        }

        let shortRMS = MixFixerFeatureExtractor.stereoRMS(left: sL, right: sR)
        if shortRMS < Self.silenceDecayRMS {
            return .silenceDecay(shortRMS: shortRMS, totalWritten: totalWritten)
        }

        // Use 2.85 s / 5.85 s / 14.85 s thresholds (150 ms jitter tolerance) so the 1.0 Hz timer
        // hits exact 3 s / 6 s / 15 s boundaries instead of aliasing to 4 s / 7 s / 16 s whenever
        // workQueue snapshotting lands ~25 ms after the timer tick.
        let threeSecFrames = UInt64(2.85 * sr)
        let flushRequiredFrames = UInt64(3.25 * sr)
        let speechIntervalFrames = UInt64((speechStreak == 1 ? 2.85 : 5.85) * sr)
        let lockedSpeechIntervalFrames = UInt64(14.85 * sr)

        // If currently speech-paused, check periodically whether clear music has resumed (0 Hz CoreML).
        if isPausedForSpeech {
            guard totalWritten >= lastSpeechCheckFrame, (totalWritten - lastSpeechCheckFrame) >= speechIntervalFrames else {
                return .noop(shortRMS: shortRMS, totalWritten: totalWritten)
            }
            let snapFrames = Int(3.0 * sr)
            guard let (wL, wR) = ring.snapshotLast(frames: snapFrames) else {
                return .noop(shortRMS: shortRMS, totalWritten: totalWritten)
            }
            let mono = Self.downmixMono(left: wL, right: wR)
            if let gate = GenreClassifier.runSpeechGate(samples: mono, inputRate: sr) {
                return .speechChecked(
                    shortRMS: shortRMS,
                    totalWritten: totalWritten,
                    isSpeech: gate.isSpeech,
                    isClearMusic: gate.isClearMusic
                )
            }
            return .noop(shortRMS: shortRMS, totalWritten: totalWritten)
        }

        // FLUSHING: zero CoreML inference until >= 3.25 s of pure new-track audio fills the ring.
        if lockState == .flushing {
            guard totalWritten >= resetFrameEpoch, (totalWritten - resetFrameEpoch) >= flushRequiredFrames else {
                return .noop(shortRMS: shortRMS, totalWritten: totalWritten)
            }
            // Fall through into first CONVERGING window!
        }

        // LOCKED: 0.0 Hz CoreML! Monitor cheap 62-band spectral novelty every 3.0 s.
        if lockState == .locked {
            guard totalWritten >= lastNoveltyFrame, (totalWritten - lastNoveltyFrame) >= threeSecFrames else {
                return .noop(shortRMS: shortRMS, totalWritten: totalWritten)
            }
            let snapFrames = Int(3.0 * sr)
            guard let (wL, wR) = ring.snapshotLast(frames: snapFrames),
                  let stats = ext.compute62BandMeanMidDB(left: wL, right: wR, sampleRate: sr) else {
                return .noop(shortRMS: shortRMS, totalWritten: totalWritten)
            }
            var speechRes: (isSpeech: Bool, isClearMusic: Bool)? = nil
            let speechDue = (totalWritten >= lastSpeechCheckFrame) && ((totalWritten - lastSpeechCheckFrame) >= lockedSpeechIntervalFrames)
            if speechStreak == 1 || speechDue {
                let mono = Self.downmixMono(left: wL, right: wR)
                if let gate = GenreClassifier.runSpeechGate(samples: mono, inputRate: sr) {
                    speechRes = (gate.isSpeech, gate.isClearMusic)
                }
            }
            return .noveltyChecked(
                shortRMS: shortRMS,
                totalWritten: totalWritten,
                profile: stats.profile,
                winRMS: stats.rms,
                speechGate: speechRes
            )
        }

        // CONVERGING (3..60 s): enforce non-overlapping 3.0 s windows!
        if activeWindows > 0 && (totalWritten < lastAnalyzedFrame || (totalWritten - lastAnalyzedFrame) < threeSecFrames) {
            return .noop(shortRMS: shortRMS, totalWritten: totalWritten)
        }

        let snapFrames = Int(ceil(3.25 * sr))
        guard let (wL, wR) = ring.snapshotLast(frames: snapFrames),
              let stats = ext.compute62BandMeanMidDB(left: wL, right: wR, sampleRate: sr) else {
            return .noop(shortRMS: shortRMS, totalWritten: totalWritten)
        }

        // Quiet intro gate (< -36 dBFS): skip CoreML inference, still return profile for tracking.
        if stats.rms < Self.activeIntroRMS {
            return .quietConvergeWindow(shortRMS: shortRMS, totalWritten: totalWritten, profile: stats.profile)
        }

        // Lightweight SoundAnalysis speech gate during CONVERGING (every ~6 s, or 3 s to confirm streak).
        var speechRes: (isSpeech: Bool, isClearMusic: Bool)? = nil
        let speechDue = (totalWritten >= lastSpeechCheckFrame) && ((totalWritten - lastSpeechCheckFrame) >= speechIntervalFrames)
        if speechStreak == 1 || speechDue {
            let mono = Self.downmixMono(left: wL, right: wR)
            if let gate = GenreClassifier.runSpeechGate(samples: mono, inputRate: sr) {
                speechRes = (gate.isSpeech, gate.isClearMusic)
                if gate.isSpeech && speechStreak >= 1 {
                    // Second consecutive speech window confirmed -> skip CoreML immediately!
                    return .speechChecked(
                        shortRMS: shortRMS,
                        totalWritten: totalWritten,
                        isSpeech: true,
                        isClearMusic: false
                    )
                }
            }
        }

        // Extract exact features & run solo Pure-FP32 ced_mini_44k.
        let tFeat0 = CFAbsoluteTimeGetCurrent()
        guard let feats = ext.extract(left: wL, right: wR, sampleRate: sr, minRMS: Self.silenceDecayRMS) else {
            return .silenceDecay(shortRMS: shortRMS, totalWritten: totalWritten)
        }
        let featMs = (CFAbsoluteTimeGetCurrent() - tFeat0) * 1000.0

        do {
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "band_feats": MLFeatureValue(multiArray: feats.bandFeats),
                "band_summary": MLFeatureValue(multiArray: feats.bandSummary),
            ])
            let t0 = CFAbsoluteTimeGetCurrent()
            let outMini = try mMini.prediction(from: provider)
            let inferMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

            guard let arrMini = outMini.featureValue(for: "eq_gains_db")?.multiArrayValue else {
                return .noop(shortRMS: shortRMS, totalWritten: totalWritten)
            }

            var rawPred = [Float](repeating: 0, count: Self.bandCount)
            for i in 0..<Self.bandCount {
                let v = arrMini[i].floatValue
                rawPred[i] = v.isFinite ? v : 0.0
            }

            return .inferred(
                shortRMS: shortRMS,
                totalWritten: totalWritten,
                rawPred: rawPred,
                profile: stats.profile,
                winRMS: stats.rms,
                winLUFS: stats.approxLUFS,
                featMs: featMs,
                inferMs: inferMs,
                speechGate: speechRes
            )
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private nonisolated static func downmixMono(left: [Float], right: [Float]) -> [Float] {
        let n = min(left.count, right.count)
        var mono = [Float](repeating: 0, count: n)
        for i in 0..<n {
            mono[i] = 0.5 * (left[i] + right[i])
        }
        return mono
    }

    // MARK: - MainActor State Transitions

    /// Tracks inter-track silence gap (`RMS < -45 dBFS` >= 1.5 s followed by `RMS >= -38 dBFS`).
    /// Also cleanly restores a locked/converging track if audio returns after a brief `< 1.5 s`
    /// dramatic pause or quick play/pause tap (never leaving gains permanently halved or
    /// `isSilentHold` wedged true). Returns true if an audio-driven `TRACK_RESET` was triggered.
    private func updateSilenceGapTracker(shortRMS: Float, totalWritten: UInt64) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        if shortRMS < Self.gapQuietRMS {
            if let qStart = quietStartTime {
                if now - qStart >= Self.silenceGapMinSeconds {
                    sawSilenceGap = true
                }
            } else {
                quietStartTime = now
            }
            return false
        }

        // Audio rose back above -45 dBFS: reset the silence timer so separate brief pauses
        // cannot accumulate across non-silent audio into a bogus inter-track silence gap.
        quietStartTime = nil

        if shortRMS >= Self.gapResumeRMS, sawSilenceGap {
            sawSilenceGap = false
            if activeWindows > 0 || lockState != .flushing {
                resetTrackStateForFlush(audioDriven: true, notify: true)
                // Stamp exact resume frame so FLUSHING waits 3.25 s of pure Track B audio.
                resetFrameEpoch = totalWritten
                lastAnalyzedFrame = totalWritten
                lastNoveltyFrame = totalWritten
                return true
            }
        }

        // Brief (< 1.5 s) silence dip during an already-active/locked track: restore full
        // locked/converging gains from preserved `thetaRaw` and unlock the Strength slider.
        if !sawSilenceGap, isSilentHold, !isPausedForNonMusic, !isPausedForSpeech,
           (lockState == .locked || (lockState == .converging && activeWindows > 0)) {
            isSilentHold = false
            rawPredictedGainsDB = thetaRaw
            applyScaledTarget()
            onUpdate?()
        }
        return false
    }

    /// Evaluates sustained spectral novelty (`cosine distance > 0.18` for 2 consecutive 3 s windows).
    /// Returns true if an audio-driven `TRACK_RESET` was triggered.
    private func checkSpectralNovelty(profile: [Float], totalWritten: UInt64) -> Bool {
        guard let ref = refSpectralProfile else { return false }
        let dist = MixFixerFeatureExtractor.spectralCosineDistance(profile, ref)
        if dist > Self.noveltyThreshold {
            noveltyStreak += 1
            if noveltyStreak >= 2 {
                resetTrackStateForFlush(audioDriven: true, notify: true)
                resetFrameEpoch = totalWritten
                lastAnalyzedFrame = totalWritten
                lastNoveltyFrame = totalWritten
                return true
            }
        } else {
            noveltyStreak = 0
        }
        return false
    }

    /// Applies speech-gate hysteresis (`>= 2` consecutive speech windows pauses; `>= 2` clear music resumes).
    /// Returns true if Mix-Fixer is now paused for speech.
    private func applySpeechGate(_ gate: (isSpeech: Bool, isClearMusic: Bool), totalWritten: UInt64) -> Bool {
        lastSpeechCheckFrame = totalWritten
        if gate.isSpeech {
            speechStreak += 1
            nonSpeechStreak = 0
            if speechStreak >= 2 && !isPausedForSpeech {
                isPausedForSpeech = true
                syncPresetEligibility(notify: true)
                return true
            }
        } else if gate.isClearMusic {
            speechStreak = 0
            nonSpeechStreak += 1
            if isPausedForSpeech && nonSpeechStreak >= 2 {
                isPausedForSpeech = false
                syncPresetEligibility(notify: true)
            }
        } else {
            speechStreak = 0
            nonSpeechStreak = 0
        }
        return isPausedForSpeech
    }

    private func applyBackgroundOutcome(_ outcome: WorkerOutcome, capturedEpoch: UInt64, sampleRate: Double) {
        // RT-6: Discard ANY stale returning background result if epoch changed while in flight.
        guard capturedEpoch == epoch, enabled, let audio, audio.isMusicPresetActive else { return }

        switch outcome {
        case .noop(let shortRMS, let totalWritten):
            _ = updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten)

        case .silenceDecay(let shortRMS, let totalWritten):
            _ = updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten)
            let alreadyZero = isSilentHold
                && currentGainsDB.allSatisfy { $0 == 0 }
                && rawPredictedGainsDB.allSatisfy { $0 == 0 }
                && (!sawSilenceGap || thetaRaw.allSatisfy { $0 == 0 })
            guard !alreadyZero else { return }
            // RT-6: Decay BOTH `currentGainsDB` and `rawPredictedGainsDB` by 0.45/s while setting
            // `isSilentHold = true` so moving the Strength slider during silence never resurrects
            // stale gains. Preserve `thetaRaw` ONLY until `sawSilenceGap` (>= 1.5 s) commits so a
            // brief < 1.5 s mid-song pause recovers seamlessly on locked tracks.
            let decayedCur = currentGainsDB.map { $0 * Self.silenceDecayFactor }
            let decayedRaw = rawPredictedGainsDB.map { $0 * Self.silenceDecayFactor }
            let nearZero = decayedCur.allSatisfy { abs($0) < 0.05 } && decayedRaw.allSatisfy { abs($0) < 0.05 }
            if sawSilenceGap {
                thetaRaw = Self.zeroGains
            }
            if nearZero || sawSilenceGap {
                currentGainsDB = Self.zeroGains
                rawPredictedGainsDB = Self.zeroGains
                isSilentHold = true
                audio.setMixFixerBands(Self.zeroBands, notify: false)
            } else {
                currentGainsDB = decayedCur
                rawPredictedGainsDB = decayedRaw
                isSilentHold = true
                audio.setMixFixerBands(Self.makeEQBands(gainsDB: decayedCur), notify: false)
            }
            onUpdate?()

        case .speechChecked(let shortRMS, let totalWritten, let isSpeech, let isClearMusic):
            if updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten) { return }
            _ = applySpeechGate((isSpeech, isClearMusic), totalWritten: totalWritten)

        case .noveltyChecked(let shortRMS, let totalWritten, let profile, _, let speechGate):
            if updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten) { return }
            lastNoveltyFrame = totalWritten
            if let sg = speechGate, applySpeechGate(sg, totalWritten: totalWritten) { return }
            _ = checkSpectralNovelty(profile: profile, totalWritten: totalWritten)

        case .quietConvergeWindow(let shortRMS, let totalWritten, let profile):
            if updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten) { return }
            if lockState == .flushing { lockState = .converging }
            lastAnalyzedFrame = totalWritten
            lastNoveltyFrame = totalWritten
            _ = checkSpectralNovelty(profile: profile, totalWritten: totalWritten)

        case .inferred(let shortRMS, let totalWritten, let rawPred, let profile, let winRMS, let winLUFS, let featMs, let inferMs, let speechGate):
            if updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten) { return }
            if sawSilenceGap { return }
            if let sg = speechGate, applySpeechGate(sg, totalWritten: totalWritten) { return }
            guard !isPausedForNonMusic, !isPausedForSpeech else { return }

            if lockState == .flushing {
                lockState = .converging
            }
            lastAnalyzedFrame = totalWritten
            lastNoveltyFrame = totalWritten

            // Check spectral novelty against running reference before folding into accumulator.
            if activeWindows >= 2, checkSpectralNovelty(profile: profile, totalWritten: totalWritten) {
                return
            }

            // Weight-gated Huber Robbins-Monro update (Report 2 §2.4.2).
            let normRMS = Double(min(1.0, max(0.25, winRMS / 0.15)))
            let wM = normRMS * normRMS
            let useHuber = (wSum >= 2.0)
            wSum += wM
            let eta = Float(wM / wSum)

            var maxDelta: Float = 0
            for i in 0..<Self.bandCount {
                let diff = rawPred[i] - thetaRaw[i]
                let innov = useHuber ? min(2.5, max(-2.5, diff)) : diff
                let step = eta * innov
                thetaRaw[i] += step
                maxDelta = max(maxDelta, abs(step))
            }
            activeWindows += 1
            rawPredictedGainsDB = thetaRaw
            isSilentHold = false

            // Update running 62-band track reference spectral profile.
            if var ref = refSpectralProfile, ref.count == profile.count {
                refProfileCount += 1
                let invN = 1.0 / Float(refProfileCount)
                for b in 0..<ref.count {
                    ref[b] += (profile[b] - ref[b]) * invN
                }
                refSpectralProfile = ref
            } else {
                refSpectralProfile = profile
                refProfileCount = 1
            }

            // Accumulate slow BS.1770-4 K-weighted track loudness energy.
            if winLUFS > -70.0 && winLUFS.isFinite {
                lufsEnergySum += pow(10.0, (winLUFS + 0.691) / 10.0)
                lufsCount += 1
            }

            // Commit slow track LUFS offset once upon stabilization (activeWindows >= 4).
            if activeWindows >= 4 && !lufsCommittedOnStabilize && lufsCount > 0 {
                let trackLUFS = -0.691 + 10.0 * log10(max(lufsEnergySum / Double(lufsCount), 1e-12))
                audio.trackLUFSOffsetDB = min(4.0, max(-10.0, trackLUFS - (-14.0)))
                lufsCommittedOnStabilize = true
            }

            // Check convergence / lock transition (early lock ~27-30 s when stable, hard lock ~45 s).
            if activeWindows >= Self.minEarlyLockWindows && maxDelta < 0.08 {
                stableWindows += 1
            } else {
                stableWindows = 0
            }

            let shouldLock = (activeWindows >= Self.maxLockWindows)
                || (activeWindows >= Self.minEarlyLockWindows && stableWindows >= 2)
            if shouldLock {
                lockState = .locked
                // One final slow LUFS update upon lock.
                if lufsCount > 0 {
                    let trackLUFS = -0.691 + 10.0 * log10(max(lufsEnergySum / Double(lufsCount), 1e-12))
                    audio.trackLUFSOffsetDB = min(4.0, max(-10.0, trackLUFS - (-14.0)))
                }
            }
            // Asymmetric actuation slewing: faster for cuts / peak reduction, gentler for boosts.
            // On lock, freeze `thetaRaw` (0 Hz CoreML) and take a normal slewed step; any residual
            // gap settles smoothly at 1 Hz in `stepLockedSettleIfNeeded()` with zero lock-step jump.
            let targets = scaledTarget(for: thetaRaw, confidence: convergenceConfidence())
            var nextGains = currentGainsDB
            for i in 0..<Self.bandCount {
                let target = targets[i]
                let alpha = (target < currentGainsDB[i]) ? Self.alphaCut : Self.alphaBoost
                nextGains[i] = currentGainsDB[i] + alpha * (target - currentGainsDB[i])
            }

            currentGainsDB = nextGains
            updateAudioMixFixerActive()
            // ANE-8: pass notify: false before onUpdate?() so syncVM() is never double-triggered.
            audio.setMixFixerBands(Self.makeEQBands(gainsDB: nextGains), notify: false)

            let lockLabel = lockState.rawValue
            let telemetryRef = telemetry
            let curStrength = strength
            let appliedSnapshot = nextGains
            workQueue.async {
                telemetryRef.recordInference(
                    featureMs: featMs,
                    inferMs: inferMs,
                    appliedGainsDB: appliedSnapshot,
                    strength: curStrength,
                    inputRMS: winRMS,
                    lockState: lockLabel
                )
            }
            onUpdate?()

        case .failed(let msg):
            loadError = msg
            onUpdate?()
        }
    }
}
#endif
