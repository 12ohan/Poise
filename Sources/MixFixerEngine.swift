import CoreML
import Foundation

/// Level 3 Real-Time Neural Mastering EQ ("Mix-Fixer") using Pure-FP32 `LockedMSNet`
/// (`MixFixer_locked_ms_v2_bal_44k.mlmodelc`, `~10.7 ms` CPU-only, 0.0% GPU contention,
/// `< 0.0007 dB` PyTorch parity) with a 16-band (8 Mid + 8 Side) audio-driven per-track
/// locked mastering state machine (`FLUSHING -> CONVERGING -> LOCKED`, `0.0 Hz` steady state):
///
///   - Primary track-boundary detection works even on unreadable browser tabs:
///       (a) Sample-accurate 50 ms sub-window inter-track silence gap (`RMS < -45 dBFS` >= 1.5 s
///           followed by `RMS >= -38 dBFS`, reliably catching both aligned and unaligned 2.0 s gaps)
///       (b) Sustained spectral novelty (62-band zero-mean cosine distance > 0.18 across 2
///           consecutive non-overlapping 3 s windows = 6 s sustained shift)
///       (c) Opportunistic non-empty metadata `trackKey` fast-path (covers gapless Spotify transitions)
///   - `FLUSHING`: stamps `resetFrameEpoch`, clears accumulator & `trackLUFSOffsetDB`, runs 0 Hz
///     CoreML until >= 3.25 s of fresh track audio has entered the stereo ring.
///   - `CONVERGING`: 2.0 s hop (`1.85 * sr` jitter-tolerant) active windows (`RMS >= -36 dBFS`)
///     updated via unbiased energy-weighted, weight-gated Huber Robbins-Monro (`wSum >= 2.0`,
///     ±2.5 dB clip) with `convergenceConfidence()` ramp, F-14 frequency-aware headroom cap
///     (`[-8.0, +3.5 dB]` <= 2150 Hz, `[-8.0, +5.5 dB]` > 2150 Hz), asymmetric slewing
///     (`alphaCut = 0.75`, `alphaBoost = 0.60`), and slow BS.1770-4 track-LUFS.
///   - `LOCKED` (after `minEarlyLockWindows = 4` stable or `maxLockWindows = 6` hard lock):
///     freezes `thetaRaw` (`0.0 Hz` CoreML!), smoothly settles residual slew lag at 1 Hz via
///     `stepLockedSettleIfNeeded()`, and monitors cheap 62-band novelty every 3 s and silence gaps
///     every 1 s.
///   - Built-in continuous SoundAnalysis speech gate (`>= 2` consecutive speech windows) pauses
///     Mix-Fixer cleanly on podcasts even on Spotify/Apple Music or manual mode.
@available(macOS 14.2, *)
@MainActor
final class MixFixerEngine {
    // MARK: - F-14 Band-Spec & Contract Block (verified by scripts/verify.sh)
    nonisolated static let bandCount = 8
    nonisolated static let msBandCount = 16
    nonisolated static let f14LowMidMaxBoostDB: Float = 3.5
    nonisolated static let f14HighMaxBoostDB: Float = 5.5
    nonisolated static let f14MinCutDB: Float = -8.0
    nonisolated static let f14SplitHz: Double = 2150.0
    nonisolated static let maxLockWindows = 6
    nonisolated static let minEarlyLockWindows = 4

    enum TrackLockState: String, Sendable {
        case flushing
        case converging
        case locked
    }

    /// Exact 8 mastering bands per Mid / Side channel matching `dsp_metrics.py` & `MidSideEQRT` 1:1.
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

    nonisolated static let zeroGains: [Float] = [Float](repeating: 0, count: 8)
    nonisolated static let zeroGains16: [Float] = [Float](repeating: 0, count: 16)

    // MARK: - v2 Locked M/S Model & Contract Constants (S3-05)

    /// Preferred CoreML model basename (swapping to `bold` or any future `LockedMSNet` `.mlmodelc`
    /// is a 1-file drop-in in `Resources/`).
    nonisolated static let modelResourceName = "MixFixer_locked_ms_v2_bal_44k"
    nonisolated static let outputFeatureName = "eq_gains_ms_db"
    nonisolated static let defaultStrength: Float = 1.0

    // Thresholds (S3-05 contract, reconciled against `mixfixer_v2_contract.json`): strictly monotonic
    // silenceDecayRMS (-52) < gapQuietRMS (-45) < gapResumeRMS (-38) < activeIntroRMS (-36)
    nonisolated static let silenceDecayRMS: Float = 0.0025      // -52.0 dBFS
    nonisolated static let gapQuietRMS: Float = 0.0056234       // -45.0 dBFS
    nonisolated static let gapResumeRMS: Float = 0.0125893      // -38.0 dBFS (S3-05: preserved)
    nonisolated static let activeIntroRMS: Float = 0.0158489    // -36.0 dBFS (S3-05: preserved)
    nonisolated static let silenceGapMinSeconds: Double = 1.5
    nonisolated static let silenceSubWindowSeconds: Double = 0.05 // 50 ms sub-window framing (synced with mixfixer_v2_contract.json)
    nonisolated static let noveltyThreshold: Float = 0.18
    nonisolated static let noveltyStreakRequired: Int = 2
    nonisolated static let convergeHopSeconds: Double = 1.85    // 2.0 s hop with 150 ms jitter margin (S3-05)
    nonisolated static let lockedNoveltyHopSeconds: Double = 2.85
    nonisolated static let flushRequiredSeconds: Double = 3.25
    nonisolated static let speechIntervalFirstSeconds: Double = 2.85
    nonisolated static let speechIntervalSteadySeconds: Double = 5.85
    nonisolated static let lockedSpeechIntervalSeconds: Double = 14.85
    nonisolated static let earlyLockDeltaEpsDB: Float = 0.08
    nonisolated static let earlyLockStableWindows: Int = 2
    nonisolated static let huberWSumThreshold: Double = 2.0
    nonisolated static let huberClipDB: Float = 2.5
    nonisolated static let alphaCut: Float = 0.75               // fast 6-window convergence (synced with mixfixer_v2_contract.json)
    nonisolated static let alphaBoost: Float = 0.60             // fast 6-window convergence (synced with mixfixer_v2_contract.json)
    nonisolated static let silenceDecayFactor: Float = 0.45
    nonisolated static let silenceNearZeroEpsDB: Float = 0.05
    nonisolated static let confidenceRampPriorW: Double = 0.5   // S3-05: preserved
    nonisolated static let confidenceFullWindows: Double = 6.0  // S3-05: preserved
    nonisolated static let lockSettleSnapEpsDB: Float = 0.02    // S3-05: preserved

    /// Defensive per-band F-14 gain clamp (`[-8.0, +3.5]` for bands `0..4`, `[-8.0, +5.5]` for `5..7`).
    nonisolated static func clampBandGainF14(_ gain: Float, bandIndex8: Int) -> Float {
        let maxBoost: Float = (bandIndex8 < 5) ? f14LowMidMaxBoostDB : f14HighMaxBoostDB
        let safe = gain.isFinite ? gain : 0.0
        return min(maxBoost, max(f14MinCutDB, safe))
    }

    /// Validates that `url` points to a real (or symlinked) compiled CoreML `.mlmodelc` directory
    /// containing `coremldata.bin` or `model.mil` (prevents empty-dir shadowing and supports symlinks).
    private nonisolated static func isValidCompiledModelBundle(at url: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let coremlData = url.appendingPathComponent("coremldata.bin").path
        let modelMil = url.appendingPathComponent("model.mil").path
        return fm.fileExists(atPath: coremlData) || fm.fileExists(atPath: modelMil)
    }

    /// Resolves the active `LockedMSNet` `.mlmodelc` bundle in `resourceURL`.
    /// Prefers `modelResourceName`, then falls back to any single valid drop-in
    /// `MixFixer_locked_ms_*.mlmodelc` (including symlinks) so replacing the `.mlmodelc` in
    /// `Resources/` works as a pure 1-file swap.
    nonisolated static func resolveModelURL(in resourceURL: URL) -> URL? {
        let fm = FileManager.default
        let preferred = resourceURL.appendingPathComponent("\(modelResourceName).mlmodelc")
        if isValidCompiledModelBundle(at: preferred) {
            return preferred
        }
        guard let items = try? fm.contentsOfDirectory(
            at: resourceURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        let candidates = items
            .filter { url in
                let name = url.lastPathComponent
                guard name.hasPrefix("MixFixer_locked_ms_"), name.hasSuffix(".mlmodelc") else {
                    return false
                }
                return isValidCompiledModelBundle(at: url)
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return candidates.first
    }

    // MARK: - Sample-Accurate Sub-Window Silence-Gap Tracker (S3-03)

    struct SilenceGapChunk: Sendable {
        let rms: Float
        let durationSec: Double
        let startFrame: UInt64
    }

    struct SilenceGapStepResult: Sendable {
        let sawSilenceGap: Bool
        let triggeredReset: Bool
        let resumeFrame: UInt64
    }

    /// Deterministic sub-window silence tracker replacing the wall-clock `1 Hz` / `1.0 s` RMS
    /// timer (which missed real `2.0 s` inter-track gaps). Scans every newly written sample in
    /// `~50 ms` chunks so any contiguous `>= 1.5 s` silence (`< -45 dBFS`) reliably sets
    /// `sawSilenceGap = true` and fires a track reset upon resumption (`>= -38 dBFS`).
    struct SilenceGapTracker: Sendable {
        var contiguousQuietSeconds: Double = 0.0
        var sawSilenceGap: Bool = false

        mutating func reset() {
            contiguousQuietSeconds = 0.0
            sawSilenceGap = false
        }

        mutating func ingest(
            chunks: [SilenceGapChunk],
            gapQuietRMS: Float = MixFixerEngine.gapQuietRMS,
            gapResumeRMS: Float = MixFixerEngine.gapResumeRMS,
            minGapSeconds: Double = MixFixerEngine.silenceGapMinSeconds
        ) -> SilenceGapStepResult {
            var triggered = false
            var resumeFrame: UInt64 = 0
            let threshold = minGapSeconds - 1e-6

            for chunk in chunks {
                if chunk.rms < gapQuietRMS {
                    contiguousQuietSeconds += chunk.durationSec
                    if contiguousQuietSeconds >= threshold {
                        sawSilenceGap = true
                    }
                } else {
                    contiguousQuietSeconds = 0.0
                    if chunk.rms >= gapResumeRMS && sawSilenceGap {
                        sawSilenceGap = false
                        triggered = true
                        resumeFrame = chunk.startFrame
                    }
                }
            }
            return SilenceGapStepResult(
                sawSilenceGap: sawSilenceGap,
                triggeredReset: triggered,
                resumeFrame: resumeFrame
            )
        }
    }

    /// Slices newly written stereo ring frames `[prevFrame ..< totalWritten]` into chronological
    /// `~50 ms` chunks covering every frame without gaps or double-counting.
    nonisolated static func extractSilenceChunks(
        ring: StereoAnalysisRingBuffer,
        sampleRate sr: Double,
        fromFrame prevFrame: UInt64,
        toFrame totalWritten: UInt64
    ) -> [SilenceGapChunk] {
        guard sr > 0, totalWritten > prevFrame else { return [] }
        let maxWindowFrames = UInt64(4.0 * sr)
        let spanFrames = Int(min(totalWritten - prevFrame, maxWindowFrames))
        guard spanFrames > 0 else { return [] }
        guard let (l, r) = ring.snapshotLast(frames: spanFrames) else { return [] }

        let available = min(l.count, r.count)
        guard available > 0 else { return [] }
        let startAbsFrame = totalWritten - UInt64(available)
        let targetChunk = max(1, Int((silenceSubWindowSeconds * sr).rounded()))
        let chunkCount = max(1, Int((Double(available) / Double(targetChunk)).rounded()))

        var chunks: [SilenceGapChunk] = []
        chunks.reserveCapacity(chunkCount)
        for c in 0..<chunkCount {
            let sIdx = (c * available) / chunkCount
            let eIdx = ((c + 1) * available) / chunkCount
            let len = eIdx - sIdx
            guard len > 0 else { continue }
            var sumSq: Double = 0.0
            for i in sIdx..<eIdx {
                let lv = Double(l[i])
                let rv = Double(r[i])
                sumSq += lv * lv + rv * rv
            }
            let rms = Float(sqrt(sumSq / Double(2 * len)))
            chunks.append(SilenceGapChunk(
                rms: rms,
                durationSec: Double(len) / sr,
                startFrame: startAbsFrame + UInt64(sIdx)
            ))
        }
        return chunks
    }

    private weak var audio: AudioEngine?
    let telemetry: ANETelemetryLogger?
    private let startTimerEnabled: Bool
    private let autoLoadModelEnabled: Bool

    /// Whether Mix-Fixer neural mastering EQ is active.
    var enabled: Bool = false {
        didSet {
            if enabled != oldValue {
                epoch &+= 1
                if enabled {
                    if autoLoadModelEnabled {
                        ensureModelsLoaded()
                    }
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

    /// 0.0 ... 1.0 user strength scaling (default 1.0 for calibrated Locked M/S v2).
    /// Fork 4 Option A (`M7`): `strength <= 0.0001` enters full idle (`0` CoreML, `0` telemetry,
    /// `trackLUFSOffsetDB = 0.0`) and resets cleanly for a fresh lock cycle when raised again.
    var strength: Float = MixFixerEngine.defaultStrength {
        didSet {
            strength = min(1.0, max(0.0, strength))
            guard abs(strength - oldValue) > 1e-6 else { return }
            if enabled {
                if strength <= 0.0001 {
                    resetTrackStateForFlush(audioDriven: false, notify: false)
                } else if oldValue <= 0.0001 {
                    // Exiting full idle at 0%: start a fresh lock cycle on current audio.
                    resetTrackStateForFlush(audioDriven: false, notify: false)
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
            } else if strength <= 0.0001 {
                audio?.trackLUFSOffsetDB = 0.0
            }
        }
    }

    private(set) var isLoaded = false
    private(set) var loadError: String? = nil
    /// Live 16-band applied gains (`0..<8` = Mid dB, `8..<16` = Side dB).
    private(set) var currentGainsDB: [Float] = [Float](repeating: 0, count: 16)
    /// Live 16-band raw predicted estimator snapshot (`0..<8` = Mid, `8..<16` = Side).
    private(set) var rawPredictedGainsDB: [Float] = [Float](repeating: 0, count: 16)
    /// Convenience 8-band Mid slice of `currentGainsDB`.
    var currentMidGainsDB: [Float] { Array(currentGainsDB.prefix(Self.bandCount)) }
    /// Convenience 8-band Side slice of `currentGainsDB`.
    var currentSideGainsDB: [Float] { Array(currentGainsDB.suffix(Self.bandCount)) }

    private(set) var isSilentHold = true
    /// True while auto-paused because the active preset is non-music (`.voice` or `.flat`) or speech gate engaged.
    private(set) var isPausedForNonMusic = false
    /// Active non-music pause reason for UI feedback (`EQPreset.voice.name`, `EQPreset.flat.name`, etc.).
    private(set) var pauseReasonPresetName: String? = nil
    /// Current per-track locking state (`flushing`, `converging`, `locked`).
    private(set) var lockState: TrackLockState = .flushing
    /// Active windows accumulated toward lock (`0...maxLockWindows`) for UI progress display.
    var lockProgressWindows: Int { activeWindows }
    /// Read-only snapshots for diagnostics and automated tests.
    var thetaRawSnapshot: [Float] { thetaRaw }
    var sawSilenceGap: Bool { silenceTracker.sawSilenceGap }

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
    private var hasObservedAnyRing: Bool = false
    private var pendingReconfigStopTimestamp: CFAbsoluteTime? = nil
    private var pendingReconfigDeviceUID: String? = nil
    private var resetFrameEpoch: UInt64 = 0
    private var lastAnalyzedFrame: UInt64 = 0
    private var lastNoveltyFrame: UInt64 = 0
    private var lastSpeechCheckFrame: UInt64 = 0
    private var lastSilenceFrame: UInt64 = 0
    private var lastTrackKey: String = ""
    private var thetaRaw: [Float] = [Float](repeating: 0, count: 16)
    private var wSum: Double = 0.0
    private var activeWindows: Int = 0
    private var stableWindows: Int = 0
    private var refSpectralProfile: [Float]? = nil
    private var refProfileCount: Int = 0
    private var noveltyStreak: Int = 0
    private var silenceTracker = SilenceGapTracker()
    private var lufsEnergySum: Double = 0.0
    private var lufsCount: Int = 0
    private var lufsCommittedOnStabilize: Bool = false
    private var isPausedForSpeech: Bool = false
    private var speechStreak: Int = 0
    private var nonSpeechStreak: Int = 0

    // Owned exclusively on `workQueue`
    private nonisolated(unsafe) var extractor: MixFixerFeatureExtractor?
    private nonisolated(unsafe) var coreMLModel: MLModel?

    init(
        audio: AudioEngine,
        telemetry: ANETelemetryLogger? = ANETelemetryLogger(),
        startTimer: Bool = true,
        autoLoadModel: Bool = true
    ) {
        self.audio = audio
        self.telemetry = telemetry
        self.startTimerEnabled = startTimer
        self.autoLoadModelEnabled = autoLoadModel
        audio.onAudioStop = { [weak self] reason in
            self?.handleAudioEngineStopped(reason: reason)
        }
    }

    func stopForTermination() {
        epoch &+= 1
        stopLoop()
        audio?.onAudioStop = nil
        audio?.setMixFixerHeadroom(active: false, scale: 0.0)
    }

    /// Fork 2 Option A (`H4`): immediately reset track state on user off, device change/unplug,
    /// sleep, or termination; preserve locked `thetaRaw` across `< 1.5 s` same-device hardware
    /// reconfigurations (falling back to reset if rebuild exceeds `1.5 s` or changes device UID).
    private func handleAudioEngineStopped(reason: AudioEngine.StopReason) {
        switch reason {
        case .hardwareReconfiguration:
            pendingReconfigStopTimestamp = audio?.lastStopTimestamp ?? CFAbsoluteTimeGetCurrent()
            pendingReconfigDeviceUID = audio?.lastStopDeviceUID ?? audio?.activeDeviceUID
        case .userDisabled, .deviceChanged, .systemSleep, .termination:
            pendingReconfigStopTimestamp = nil
            pendingReconfigDeviceUID = nil
            lastObservedRing = nil
            hasObservedAnyRing = false
            if enabled {
                resetTrackStateForFlush(audioDriven: false, notify: true)
            } else {
                resetGainsToFlat()
                onUpdate?()
            }
        }
    }

    /// Opportunistic metadata fast-path: triggers `TRACK_RESET` ONLY when `trackKey` is non-empty,
    /// not `"|"`, and differs from the last non-empty `trackKey`. Covers gapless Spotify transitions.
    func notifyTrackChanged(trackKey: String) {
        let trimmed = trackKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "|" else { return }
        guard trimmed != lastTrackKey else { return }
        let hadPrevious = !lastTrackKey.isEmpty
        lastTrackKey = trimmed
        guard enabled else { return }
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
                    guard let modelURL = Self.resolveModelURL(in: resURL) else {
                        cont.resume(returning: .failure(NSError(
                            domain: "MixFixerEngine", code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "Missing \(Self.modelResourceName).mlmodelc in Resources"]
                        )))
                        return
                    }
                    let cfg = MLModelConfiguration()
                    // Pure-FP32 LockedMSNet strictly on CPU: < 0.0007 dB PyTorch parity, ~10.7 ms, 0.0% GPU contention.
                    cfg.computeUnits = .cpuOnly
                    do {
                        let loaded = try MLModel(contentsOf: modelURL, configuration: cfg)
                        self.coreMLModel = loaded
                        telemetryRef?.recordModelComputePlan(modelURL: modelURL, config: cfg)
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
        guard startTimerEnabled else { return }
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

    private func pushGainsToAudio(_ gains16: [Float]) {
        guard let audio else { return }
        if gains16.count == Self.msBandCount {
            audio.setMixFixerMidSideGains(
                mid: Array(gains16[0..<Self.bandCount]),
                side: Array(gains16[Self.bandCount..<Self.msBandCount]),
                notify: false
            )
        } else {
            audio.setMixFixerMidSideGains(mid: Self.zeroGains, side: Self.zeroGains, notify: false)
        }
    }

    private func updateAudioMixFixerActive() {
        guard let audio else { return }
        let eligible = enabled && !isPausedForNonMusic && !isPausedForSpeech && audio.isMusicPresetActive && strength > 0.0001
        audio.setMixFixerHeadroom(active: eligible, scale: eligible ? strength : 0.0)
    }

    private func resetGainsToFlat() {
        lastObservedRing = nil
        hasObservedAnyRing = false
        pendingReconfigStopTimestamp = nil
        pendingReconfigDeviceUID = nil
        thetaRaw = Self.zeroGains16
        rawPredictedGainsDB = Self.zeroGains16
        currentGainsDB = Self.zeroGains16
        wSum = 0.0
        activeWindows = 0
        stableWindows = 0
        refSpectralProfile = nil
        refProfileCount = 0
        noveltyStreak = 0
        silenceTracker.reset()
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
        pushGainsToAudio(Self.zeroGains16)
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
        lastSilenceFrame = currentFrame
        thetaRaw = Self.zeroGains16
        rawPredictedGainsDB = Self.zeroGains16
        currentGainsDB = Self.zeroGains16
        wSum = 0.0
        activeWindows = 0
        stableWindows = 0
        refSpectralProfile = nil
        refProfileCount = 0
        noveltyStreak = 0
        silenceTracker.reset()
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
        pushGainsToAudio(Self.zeroGains16)
        updateAudioMixFixerActive()
        if audioDriven {
            // L2: clear remembered metadata key when an audio boundary resets Mix-Fixer
            // (e.g. after switching to an unreadable browser tab) so returning gaplessly
            // to the previous Spotify/Apple Music track triggers a clean reset.
            lastTrackKey = ""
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
        // H4 (Fork 2A): clear any stale track state if user turned EQ off or output fell into bypass.
        if !audio.userWantsEQ || audio.bypassReason != nil {
            let hasStale = activeWindows > 0
                || lockState != .flushing
                || currentGainsDB.contains(where: { abs($0) > 0.001 })
                || thetaRaw.contains(where: { abs($0) > 0.001 })
                || abs(audio.trackLUFSOffsetDB) > 1e-5
            if hasStale {
                resetTrackStateForFlush(audioDriven: false, notify: notify)
            } else {
                audio.setMixFixerHeadroom(active: false, scale: 0.0)
            }
            return
        }
        if !audio.isMusicPresetActive {
            let reason = audio.activePreset.name
            let hasNonZero = currentGainsDB.contains(where: { abs($0) > 0.001 }) || abs(audio.trackLUFSOffsetDB) > 1e-5
            let changed = !isPausedForNonMusic || pauseReasonPresetName != reason || hasNonZero
            if changed {
                epoch &+= 1
                isPausedForNonMusic = true
                pauseReasonPresetName = reason
                thetaRaw = Self.zeroGains16
                rawPredictedGainsDB = Self.zeroGains16
                currentGainsDB = Self.zeroGains16
                isSilentHold = true
                audio.trackLUFSOffsetDB = 0.0
                pushGainsToAudio(Self.zeroGains16)
                audio.setMixFixerHeadroom(active: false, scale: 0.0)
                if notify { onUpdate?() }
            } else {
                updateAudioMixFixerActive()
            }
        } else if isPausedForSpeech {
            let reason = EQPreset.voice.name
            let hasNonZero = currentGainsDB.contains(where: { abs($0) > 0.001 }) || abs(audio.trackLUFSOffsetDB) > 1e-5
            let changed = !isPausedForNonMusic || pauseReasonPresetName != reason || hasNonZero
            isPausedForNonMusic = true
            pauseReasonPresetName = reason
            if changed {
                epoch &+= 1
                thetaRaw = Self.zeroGains16
                rawPredictedGainsDB = Self.zeroGains16
                currentGainsDB = Self.zeroGains16
                isSilentHold = true
                audio.trackLUFSOffsetDB = 0.0
                pushGainsToAudio(Self.zeroGains16)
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
    /// Robbins-Monro estimator `thetaRaw`: attenuates quiet-intro window 1 without introducing
    /// permanent zero-shrinkage bias on quiet tracks or distorting `useHuber` / early-lock.
    /// (S3-05: preserved verbatim with `priorW = 0.5`, `fullWindows = 6.0`.)
    func convergenceConfidence() -> Float {
        if lockState == .locked { return 1.0 }
        let energyConf = wSum / (wSum + Self.confidenceRampPriorW)
        let windowConf = Double(activeWindows) / Self.confidenceFullWindows
        return Float(min(1.0, max(energyConf, windowConf)))
    }

    /// Maps raw 16-band predicted gains to applied EQ targets obeying F-14 bounds:
    /// preserves full `-8.0 dB` cuts and `+3.5 / +5.5 dB` boosts without v1.5's symmetric `±3.5 dB`
    /// clamp, multiplying by `strength * confidence` and enforcing the scaled complex L/R F-14 cap.
    private func scaledTarget(for raw: [Float], confidence: Float, sampleRate: Double) -> [Float] {
        guard strength > 0.0001, confidence > 0.0001, raw.count == Self.msBandCount else {
            return Self.zeroGains16
        }
        let effScale = strength * min(1.0, max(0.0, confidence))
        var out = [Float](repeating: 0, count: Self.msBandCount)
        for i in 0..<Self.msBandCount {
            out[i] = Self.clampBandGainF14(raw[i], bandIndex8: i % Self.bandCount) * effScale
        }
        return FrequencyResponse.enforceF14HeadroomCap(
            gains16: out,
            bandSpecs: AudioEngine.mixFixerSlotSpecs,
            scale: strength,
            sampleRate: sampleRate
        )
    }

    private func applyScaledTarget() {
        // RT-6: Never resurrect stale gains while silent, paused, or on non-music presets.
        guard !isSilentHold, !isPausedForNonMusic, !isPausedForSpeech,
              let audio, audio.isMusicPresetActive else { return }
        if strength <= 0.0001 {
            currentGainsDB = Self.zeroGains16
            pushGainsToAudio(Self.zeroGains16)
            return
        }
        let target = scaledTarget(
            for: rawPredictedGainsDB,
            confidence: convergenceConfidence(),
            sampleRate: audio.currentSampleRate
        )
        currentGainsDB = target
        pushGainsToAudio(target)
    }

    /// Smoothly finishes slewing `currentGainsDB` toward the locked target at 1 Hz (0.0 Hz CoreML)
    /// so transitioning to `.locked` never produces an audible step jump.
    /// (S3-05: preserved intact across all 16 M/S bands.)
    func stepLockedSettleIfNeeded() {
        guard lockState == .locked,
              !isSilentHold,
              !isPausedForNonMusic,
              !isPausedForSpeech,
              strength > 0.0001,
              let audio,
              audio.isMusicPresetActive else { return }
        let sr = audio.currentSampleRate
        let target = scaledTarget(for: thetaRaw, confidence: 1.0, sampleRate: sr)
        var changed = false
        var nextGains = currentGainsDB
        for i in 0..<Self.msBandCount {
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
        let capped = FrequencyResponse.enforceF14HeadroomCap(
            gains16: nextGains,
            bandSpecs: AudioEngine.mixFixerSlotSpecs,
            scale: strength,
            sampleRate: sr
        )
        currentGainsDB = capped
        pushGainsToAudio(capped)
        onUpdate?()
    }

    // MARK: - 1 Hz Heartbeat & Background Worker

    enum WorkerOutcome: Sendable {
        case noop(shortRMS: Float, totalWritten: UInt64, silenceChunks: [SilenceGapChunk])
        case silenceGapReset(shortRMS: Float, totalWritten: UInt64, silenceChunks: [SilenceGapChunk])
        case silenceDecay(shortRMS: Float, totalWritten: UInt64, silenceChunks: [SilenceGapChunk])
        case speechChecked(
            shortRMS: Float,
            totalWritten: UInt64,
            silenceChunks: [SilenceGapChunk],
            isSpeech: Bool,
            isClearMusic: Bool
        )
        case noveltyChecked(
            shortRMS: Float,
            totalWritten: UInt64,
            silenceChunks: [SilenceGapChunk],
            profile: [Float],
            winRMS: Float,
            speechGate: (isSpeech: Bool, isClearMusic: Bool)?
        )
        case quietConvergeWindow(
            shortRMS: Float,
            totalWritten: UInt64,
            silenceChunks: [SilenceGapChunk],
            profile: [Float]
        )
        case inferred(
            shortRMS: Float,
            totalWritten: UInt64,
            silenceChunks: [SilenceGapChunk],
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

    /// Reconciles frame counters and Fork 2A hardware-rebuild preservation when the stereo ring changes.
    private func reconcileObservedRing(
        _ ring: StereoAnalysisRingBuffer,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) {
        guard lastObservedRing !== ring || pendingReconfigStopTimestamp != nil else { return }
        let wasRebuiltOrSwapped = hasObservedAnyRing || pendingReconfigStopTimestamp != nil
        lastObservedRing = ring
        hasObservedAnyRing = true

        if wasRebuiltOrSwapped {
            let sameDevice = (pendingReconfigDeviceUID != nil && pendingReconfigDeviceUID == audio?.activeDeviceUID)
            let briefRebuild: Bool = {
                guard let t0 = pendingReconfigStopTimestamp else { return false }
                return (now - t0) < Self.silenceGapMinSeconds
            }()
            let preserveAcrossBriefReconfig = (audio?.lastStopReason == .hardwareReconfiguration) && sameDevice && briefRebuild
            pendingReconfigStopTimestamp = nil
            pendingReconfigDeviceUID = nil
            if !preserveAcrossBriefReconfig
                && (activeWindows > 0 || lockState != .flushing || thetaRaw.contains(where: { abs($0) > 1e-4 })) {
                resetTrackStateForFlush(audioDriven: false, notify: true)
            }
            let cur = ring.totalFramesWritten
            resetFrameEpoch = cur
            lastAnalyzedFrame = cur
            lastNoveltyFrame = cur
            lastSpeechCheckFrame = cur
            lastSilenceFrame = cur
        } else {
            pendingReconfigStopTimestamp = nil
            pendingReconfigDeviceUID = nil
            let cur = ring.totalFramesWritten
            if resetFrameEpoch > cur {
                resetFrameEpoch = cur
                lastAnalyzedFrame = cur
                lastNoveltyFrame = cur
                lastSpeechCheckFrame = cur
                lastSilenceFrame = cur
            }
        }
    }

    private func tick() {
        guard enabled, let audio else { return }
        syncPresetEligibility(notify: true)
        // Fork 4 Option A (M7): full idle at strength == 0.0 (0 CoreML, 0 telemetry, 0 LUFS updates).
        guard strength > 0.0001 else { return }
        if !audio.isRunning {
            if let t0 = pendingReconfigStopTimestamp,
               (CFAbsoluteTimeGetCurrent() - t0) >= Self.silenceGapMinSeconds {
                pendingReconfigStopTimestamp = nil
                pendingReconfigDeviceUID = nil
                resetTrackStateForFlush(audioDriven: false, notify: true)
            }
            return
        }
        guard isLoaded, !inFlight else { return }
        // Only run background ticks when active on music OR when speech-paused (to detect music resumption).
        guard audio.isMusicPresetActive else { return }
        guard !isPausedForNonMusic || isPausedForSpeech else { return }
        // Smoothly finish any residual post-lock slew at 1 Hz without running CoreML.
        stepLockedSettleIfNeeded()
        // Zero @MainActor ring copy: grab only the Sendable ring handle here.
        guard let handle = audio.stereoAnalysisRingHandle else { return }

        reconcileObservedRing(handle.ring)

        inFlight = true
        let capturedEpoch = epoch
        let curState = lockState
        let curResetEpoch = resetFrameEpoch
        let curLastAnalyzed = lastAnalyzedFrame
        let curLastNovelty = lastNoveltyFrame
        let curLastSpeechCheck = lastSpeechCheckFrame
        let curLastSilence = lastSilenceFrame
        let curSilenceTracker = silenceTracker
        let curActiveWindows = activeWindows
        let curPausedSpeech = isPausedForSpeech
        let curSpeechStreak = speechStreak

        workQueue.async { [weak self] in
            guard let self, let ext = self.extractor, let model = self.coreMLModel else {
                Task { @MainActor in self?.inFlight = false }
                return
            }

            let outcome = Self.runBackgroundStep(
                ring: handle.ring,
                sampleRate: handle.sampleRate,
                extractor: ext,
                lockState: curState,
                resetFrameEpoch: curResetEpoch,
                lastAnalyzedFrame: curLastAnalyzed,
                lastNoveltyFrame: curLastNovelty,
                lastSpeechCheckFrame: curLastSpeechCheck,
                lastSilenceFrame: curLastSilence,
                silenceTrackerSnapshot: curSilenceTracker,
                activeWindows: curActiveWindows,
                isPausedForSpeech: curPausedSpeech,
                speechStreak: curSpeechStreak,
                enableSpeechGate: true,
                predict: { bandFeats, bandSummary in
                    try Self.predictCoreML(model: model, bandFeats: bandFeats, bandSummary: bandSummary)
                }
            )

            Task { @MainActor in
                self.inFlight = false
                self.applyBackgroundOutcome(outcome, capturedEpoch: capturedEpoch, sampleRate: handle.sampleRate)
            }
        }
    }

    private nonisolated static func predictCoreML(
        model: MLModel,
        bandFeats: MLMultiArray,
        bandSummary: MLMultiArray
    ) throws -> [Float]? {
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "band_feats": MLFeatureValue(multiArray: bandFeats),
            "band_summary": MLFeatureValue(multiArray: bandSummary),
        ])
        let out = try model.prediction(from: provider)
        guard let arr = out.featureValue(for: Self.outputFeatureName)?.multiArrayValue,
              arr.count >= Self.msBandCount else {
            return nil
        }
        var rawPred = [Float](repeating: 0, count: Self.msBandCount)
        for i in 0..<Self.msBandCount {
            let v = arr[i].floatValue
            rawPred[i] = v.isFinite ? v : 0.0
        }
        return rawPred
    }

    /// Executes one background analysis/inference tick cleanly off `@MainActor`.
    /// Accepts an injectable `predict` closure so automated unit tests can run the exact
    /// state machine over synthetic `StereoAnalysisRingBuffer` streams deterministically.
    nonisolated static func runBackgroundStep(
        ring: StereoAnalysisRingBuffer,
        sampleRate sr: Double,
        extractor ext: MixFixerFeatureExtractor,
        lockState: TrackLockState,
        resetFrameEpoch: UInt64,
        lastAnalyzedFrame: UInt64,
        lastNoveltyFrame: UInt64,
        lastSpeechCheckFrame: UInt64,
        lastSilenceFrame: UInt64,
        silenceTrackerSnapshot: SilenceGapTracker,
        activeWindows: Int,
        isPausedForSpeech: Bool,
        speechStreak: Int,
        enableSpeechGate: Bool = true,
        predict: (MLMultiArray, MLMultiArray) throws -> [Float]?
    ) -> WorkerOutcome {
        let totalWritten = ring.totalFramesWritten
        let silenceChunks = Self.extractSilenceChunks(
            ring: ring,
            sampleRate: sr,
            fromFrame: lastSilenceFrame,
            toFrame: totalWritten
        )

        let shortFrames = max(MixFixerFeatureExtractor.nFFT, Int(sr))
        guard let (sL, sR) = ring.snapshotLast(frames: shortFrames) else {
            return .noop(shortRMS: 0, totalWritten: totalWritten, silenceChunks: silenceChunks)
        }

        let shortRMS = MixFixerFeatureExtractor.stereoRMS(left: sL, right: sR)

        // Check whether incoming sub-windows already completed a >= 1.5 s silence gap + resume
        // BEFORE wasting a CoreML inference on mixed silence/Song-B audio (H2 / S3-03 / S2-06).
        // Unconditional even when already `.flushing && activeWindows == 0` so `resetFrameEpoch`
        // re-stamps to the music resume frame instead of firing CoreML on dead silence.
        var peekTracker = silenceTrackerSnapshot
        let peekRes = peekTracker.ingest(chunks: silenceChunks)
        if peekRes.triggeredReset {
            return .silenceGapReset(
                shortRMS: shortRMS,
                totalWritten: totalWritten,
                silenceChunks: silenceChunks
            )
        }

        if shortRMS < Self.silenceDecayRMS {
            return .silenceDecay(
                shortRMS: shortRMS,
                totalWritten: totalWritten,
                silenceChunks: silenceChunks
            )
        }

        // Jitter-tolerant frame thresholds (150 ms margin) so the 1.0 Hz timer hits exact
        // 2 s / 3 s / 6 s / 15 s boundaries cleanly instead of aliasing by +1 s (S3-05).
        let convergeHopFrames = UInt64(Self.convergeHopSeconds * sr)
        let threeSecFrames = UInt64(Self.lockedNoveltyHopSeconds * sr)
        let flushRequiredFrames = UInt64(Self.flushRequiredSeconds * sr)
        let speechIntervalFrames = UInt64((speechStreak == 1 ? Self.speechIntervalFirstSeconds : Self.speechIntervalSteadySeconds) * sr)
        let lockedSpeechIntervalFrames = UInt64(Self.lockedSpeechIntervalSeconds * sr)

        // If currently speech-paused, check periodically whether clear music has resumed (0 Hz CoreML).
        if isPausedForSpeech {
            guard enableSpeechGate,
                  totalWritten >= lastSpeechCheckFrame,
                  (totalWritten - lastSpeechCheckFrame) >= speechIntervalFrames else {
                return .noop(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks)
            }
            let snapFrames = Int(3.0 * sr)
            guard let (wL, wR) = ring.snapshotLast(frames: snapFrames) else {
                return .noop(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks)
            }
            let mono = Self.downmixMono(left: wL, right: wR)
            if let gate = GenreClassifier.runSpeechGate(samples: mono, inputRate: sr) {
                return .speechChecked(
                    shortRMS: shortRMS,
                    totalWritten: totalWritten,
                    silenceChunks: silenceChunks,
                    isSpeech: gate.isSpeech,
                    isClearMusic: gate.isClearMusic
                )
            }
            return .noop(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks)
        }

        // FLUSHING: zero CoreML inference until >= 3.25 s of pure new-track audio fills the ring.
        if lockState == .flushing {
            guard totalWritten >= resetFrameEpoch, (totalWritten - resetFrameEpoch) >= flushRequiredFrames else {
                return .noop(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks)
            }
            // Fall through into first CONVERGING window!
        }

        // LOCKED: 0.0 Hz CoreML! Monitor cheap 62-band spectral novelty every 3.0 s.
        if lockState == .locked {
            guard totalWritten >= lastNoveltyFrame, (totalWritten - lastNoveltyFrame) >= threeSecFrames else {
                return .noop(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks)
            }
            let snapFrames = Int(3.0 * sr)
            guard let (wL, wR) = ring.snapshotLast(frames: snapFrames),
                  let stats = ext.compute62BandMeanMidDB(left: wL, right: wR, sampleRate: sr) else {
                return .noop(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks)
            }
            var speechRes: (isSpeech: Bool, isClearMusic: Bool)? = nil
            let speechDue = enableSpeechGate
                && (totalWritten >= lastSpeechCheckFrame)
                && ((totalWritten - lastSpeechCheckFrame) >= lockedSpeechIntervalFrames)
            if enableSpeechGate && (speechStreak == 1 || speechDue) {
                let mono = Self.downmixMono(left: wL, right: wR)
                if let gate = GenreClassifier.runSpeechGate(samples: mono, inputRate: sr) {
                    speechRes = (gate.isSpeech, gate.isClearMusic)
                }
            }
            return .noveltyChecked(
                shortRMS: shortRMS,
                totalWritten: totalWritten,
                silenceChunks: silenceChunks,
                profile: stats.profile,
                winRMS: stats.rms,
                speechGate: speechRes
            )
        }

        // CONVERGING: ~2.0 s hop (`1.85 * sr` jitter margin), locks in ~9–13 s (`0.0 Hz` steady state).
        if activeWindows > 0 && (totalWritten < lastAnalyzedFrame || (totalWritten - lastAnalyzedFrame) < convergeHopFrames) {
            return .noop(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks)
        }

        let snapFrames = Int(ceil(3.25 * sr))
        guard let (wL, wR) = ring.snapshotLast(frames: snapFrames),
              let stats = ext.compute62BandMeanMidDB(left: wL, right: wR, sampleRate: sr) else {
            return .noop(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks)
        }

        // Quiet intro gate (< -36 dBFS): skip CoreML inference, still return profile for tracking.
        if stats.rms < Self.activeIntroRMS {
            return .quietConvergeWindow(
                shortRMS: shortRMS,
                totalWritten: totalWritten,
                silenceChunks: silenceChunks,
                profile: stats.profile
            )
        }

        // Lightweight SoundAnalysis speech gate during CONVERGING (every ~6 s, or 3 s to confirm streak).
        var speechRes: (isSpeech: Bool, isClearMusic: Bool)? = nil
        let speechDue = enableSpeechGate
            && (totalWritten >= lastSpeechCheckFrame)
            && ((totalWritten - lastSpeechCheckFrame) >= speechIntervalFrames)
        if enableSpeechGate && (speechStreak == 1 || speechDue) {
            let mono = Self.downmixMono(left: wL, right: wR)
            if let gate = GenreClassifier.runSpeechGate(samples: mono, inputRate: sr) {
                speechRes = (gate.isSpeech, gate.isClearMusic)
                if gate.isSpeech && speechStreak >= 1 {
                    return .speechChecked(
                        shortRMS: shortRMS,
                        totalWritten: totalWritten,
                        silenceChunks: silenceChunks,
                        isSpeech: true,
                        isClearMusic: false
                    )
                }
            }
        }

        // Extract exact features & run Pure-FP32 LockedMSNet (16-band M/S output).
        let tFeat0 = CFAbsoluteTimeGetCurrent()
        guard let feats = ext.extract(left: wL, right: wR, sampleRate: sr, minRMS: Self.silenceDecayRMS) else {
            return .silenceDecay(
                shortRMS: shortRMS,
                totalWritten: totalWritten,
                silenceChunks: silenceChunks
            )
        }
        let featMs = (CFAbsoluteTimeGetCurrent() - tFeat0) * 1000.0

        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            guard let rawPred = try predict(feats.bandFeats, feats.bandSummary),
                  rawPred.count == Self.msBandCount else {
                return .noop(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks)
            }
            let inferMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

            return .inferred(
                shortRMS: shortRMS,
                totalWritten: totalWritten,
                silenceChunks: silenceChunks,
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

    /// Runs a single synchronous test step against an external `StereoAnalysisRingBuffer` and
    /// predictor closure without requiring CoreAudio hardware or a live `Timer`.
    func stepForTesting(
        ring: StereoAnalysisRingBuffer,
        sampleRate sr: Double,
        extractor ext: MixFixerFeatureExtractor,
        enableSpeechGate: Bool = false,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        predict: (MLMultiArray, MLMultiArray) throws -> [Float]?
    ) {
        guard enabled, let audio, audio.isMusicPresetActive, strength > 0.0001 else { return }
        reconcileObservedRing(ring, now: now)
        stepLockedSettleIfNeeded()
        let outcome = Self.runBackgroundStep(
            ring: ring,
            sampleRate: sr,
            extractor: ext,
            lockState: lockState,
            resetFrameEpoch: resetFrameEpoch,
            lastAnalyzedFrame: lastAnalyzedFrame,
            lastNoveltyFrame: lastNoveltyFrame,
            lastSpeechCheckFrame: lastSpeechCheckFrame,
            lastSilenceFrame: lastSilenceFrame,
            silenceTrackerSnapshot: silenceTracker,
            activeWindows: activeWindows,
            isPausedForSpeech: isPausedForSpeech,
            speechStreak: speechStreak,
            enableSpeechGate: enableSpeechGate,
            predict: predict
        )
        applyBackgroundOutcome(outcome, capturedEpoch: epoch, sampleRate: sr, isTestStep: true)
    }

    /// Test helper to simulate speech-gate transitions synchronously without running SoundAnalysis.
    func applySpeechGateForTesting(isSpeech: Bool, isClearMusic: Bool, totalWritten: UInt64 = 0) {
        _ = applySpeechGate((isSpeech, isClearMusic), totalWritten: totalWritten)
    }

    // MARK: - MainActor State Transitions

    /// Sample-accurate silence-gap tracker (`RMS < -45 dBFS` >= 1.5 s followed by `RMS >= -38 dBFS`).
    /// Cleanly restores a locked/converging track if audio returns after a brief `< 1.5 s` dramatic
    /// pause without leaving gains halved or `isSilentHold` wedged true.
    /// Returns true if an audio-driven `TRACK_RESET` was triggered.
    private func updateSilenceGapTracker(
        shortRMS: Float,
        totalWritten: UInt64,
        silenceChunks: [SilenceGapChunk]
    ) -> Bool {
        if totalWritten > lastSilenceFrame {
            lastSilenceFrame = totalWritten
        }
        let step = silenceTracker.ingest(chunks: silenceChunks)

        if step.triggeredReset {
            if activeWindows > 0 || lockState != .flushing {
                let postTracker = silenceTracker
                resetTrackStateForFlush(audioDriven: true, notify: true)
                // Preserve any post-resume quiet tail within the same tick and stamp the exact
                // resume frame so FLUSHING waits 3.25 s of pure Track B audio.
                silenceTracker = postTracker
                resetFrameEpoch = step.resumeFrame
                lastAnalyzedFrame = step.resumeFrame
                lastNoveltyFrame = step.resumeFrame
                lastSpeechCheckFrame = step.resumeFrame
                lastSilenceFrame = totalWritten
                return true
            } else {
                // H2: already flushing with 0 active windows (e.g. startup or post-pause silence >= 1.5 s).
                // Re-stamp flush epoch to music resume so FLUSHING waits a full 3.25 s of real music
                // without firing a spurious `onTrackBoundaryDetected` callback.
                resetFrameEpoch = step.resumeFrame
                lastAnalyzedFrame = step.resumeFrame
                lastNoveltyFrame = step.resumeFrame
                lastSpeechCheckFrame = step.resumeFrame
                lastSilenceFrame = totalWritten
                return true
            }
        }

        // Brief (< 1.5 s) silence dip during an already-active/locked track: restore full
        // locked/converging gains from preserved `thetaRaw` and unlock the Strength slider.
        if shortRMS >= Self.gapQuietRMS,
           !silenceTracker.sawSilenceGap,
           isSilentHold,
           !isPausedForNonMusic,
           !isPausedForSpeech,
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
            if noveltyStreak >= Self.noveltyStreakRequired {
                resetTrackStateForFlush(audioDriven: true, notify: true)
                resetFrameEpoch = totalWritten
                lastAnalyzedFrame = totalWritten
                lastNoveltyFrame = totalWritten
                lastSilenceFrame = totalWritten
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

    func applyBackgroundOutcome(
        _ outcome: WorkerOutcome,
        capturedEpoch: UInt64,
        sampleRate: Double,
        isTestStep: Bool = false
    ) {
        // RT-6 & M7: Discard ANY stale returning background result if epoch changed or strength == 0.
        guard capturedEpoch == epoch, enabled, strength > 0.0001, let audio, audio.isMusicPresetActive else { return }

        switch outcome {
        case .noop(let shortRMS, let totalWritten, let silenceChunks):
            _ = updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks)

        case .silenceGapReset(let shortRMS, let totalWritten, let silenceChunks):
            _ = updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks)

        case .silenceDecay(let shortRMS, let totalWritten, let silenceChunks):
            if updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks) {
                return
            }
            let sawGap = silenceTracker.sawSilenceGap
            let alreadyZero = isSilentHold
                && currentGainsDB.allSatisfy { $0 == 0 }
                && rawPredictedGainsDB.allSatisfy { $0 == 0 }
                && (!sawGap || thetaRaw.allSatisfy { $0 == 0 })
            guard !alreadyZero else { return }
            // RT-6: Decay BOTH `currentGainsDB` and `rawPredictedGainsDB` by 0.45/s while setting
            // `isSilentHold = true` so moving the Strength slider during silence never resurrects
            // stale gains. Preserve `thetaRaw` ONLY until `sawSilenceGap` (>= 1.5 s) commits so a
            // brief < 1.5 s mid-song pause recovers seamlessly on locked tracks.
            let decayedCur = currentGainsDB.map { $0 * Self.silenceDecayFactor }
            let decayedRaw = rawPredictedGainsDB.map { $0 * Self.silenceDecayFactor }
            let nearZero = decayedCur.allSatisfy { abs($0) < Self.silenceNearZeroEpsDB }
                && decayedRaw.allSatisfy { abs($0) < Self.silenceNearZeroEpsDB }
            if sawGap {
                thetaRaw = Self.zeroGains16
            }
            if nearZero || sawGap {
                currentGainsDB = Self.zeroGains16
                rawPredictedGainsDB = Self.zeroGains16
                isSilentHold = true
                pushGainsToAudio(Self.zeroGains16)
            } else {
                currentGainsDB = decayedCur
                rawPredictedGainsDB = decayedRaw
                isSilentHold = true
                pushGainsToAudio(decayedCur)
            }
            onUpdate?()

        case .speechChecked(let shortRMS, let totalWritten, let silenceChunks, let isSpeech, let isClearMusic):
            if updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks) { return }
            _ = applySpeechGate((isSpeech, isClearMusic), totalWritten: totalWritten)

        case .noveltyChecked(let shortRMS, let totalWritten, let silenceChunks, let profile, _, let speechGate):
            if updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks) { return }
            lastNoveltyFrame = totalWritten
            if let sg = speechGate, applySpeechGate(sg, totalWritten: totalWritten) { return }
            _ = checkSpectralNovelty(profile: profile, totalWritten: totalWritten)

        case .quietConvergeWindow(let shortRMS, let totalWritten, let silenceChunks, let profile):
            if updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks) { return }
            if lockState == .flushing { lockState = .converging }
            lastAnalyzedFrame = totalWritten
            lastNoveltyFrame = totalWritten
            _ = checkSpectralNovelty(profile: profile, totalWritten: totalWritten)

        case .inferred(let shortRMS, let totalWritten, let silenceChunks, let rawPred, let profile, let winRMS, let winLUFS, let featMs, let inferMs, let speechGate):
            if updateSilenceGapTracker(shortRMS: shortRMS, totalWritten: totalWritten, silenceChunks: silenceChunks) { return }
            if silenceTracker.sawSilenceGap { return }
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

            // Weight-gated Huber Robbins-Monro update across all 16 M/S bands.
            let normRMS = Double(min(1.0, max(0.25, winRMS / 0.15)))
            let wM = normRMS * normRMS
            let useHuber = (wSum >= Self.huberWSumThreshold)
            wSum += wM
            let eta = Float(wM / wSum)

            var maxDelta: Float = 0
            for i in 0..<Self.msBandCount {
                let diff = rawPred[i] - thetaRaw[i]
                let innov = useHuber ? min(Self.huberClipDB, max(-Self.huberClipDB, diff)) : diff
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

            // Check convergence / lock transition (early lock ~9–11 s when stable, hard lock ~13 s).
            if activeWindows >= Self.minEarlyLockWindows && maxDelta < Self.earlyLockDeltaEpsDB {
                stableWindows += 1
            } else {
                stableWindows = 0
            }

            let shouldLock = (activeWindows >= Self.maxLockWindows)
                || (activeWindows >= Self.minEarlyLockWindows && stableWindows >= Self.earlyLockStableWindows)
            if shouldLock {
                lockState = .locked
                if lufsCount > 0 {
                    let trackLUFS = -0.691 + 10.0 * log10(max(lufsEnergySum / Double(lufsCount), 1e-12))
                    audio.trackLUFSOffsetDB = min(4.0, max(-10.0, trackLUFS - (-14.0)))
                }
            }

            // Asymmetric actuation slewing: faster for cuts (`0.75`), gentler for boosts (`0.60`).
            // On lock, freeze `thetaRaw` (0 Hz CoreML) and take a normal slewed step; any residual
            // gap settles smoothly at 1 Hz in `stepLockedSettleIfNeeded()` with zero lock-step jump.
            let targets = scaledTarget(for: thetaRaw, confidence: convergenceConfidence(), sampleRate: sampleRate)
            var nextGains = currentGainsDB
            for i in 0..<Self.msBandCount {
                let target = targets[i]
                let alpha = (target < currentGainsDB[i]) ? Self.alphaCut : Self.alphaBoost
                nextGains[i] = currentGainsDB[i] + alpha * (target - currentGainsDB[i])
            }
            // Enforce scaled complex L/R F-14 ceiling post-slew so asymmetric slew can never
            // transiently outrun AudioEngine's static piecewise F-14 headroom reserve (S3-04).
            let cappedGains = FrequencyResponse.enforceF14HeadroomCap(
                gains16: nextGains,
                bandSpecs: AudioEngine.mixFixerSlotSpecs,
                scale: strength,
                sampleRate: sampleRate
            )

            currentGainsDB = cappedGains
            updateAudioMixFixerActive()
            // ANE-8: pass notify: false before onUpdate?() so syncVM() is never double-triggered.
            pushGainsToAudio(cappedGains)

            if let telemetryRef = telemetry,
               (!isTestStep || telemetryRef.logFileURL != ANETelemetryLogger.defaultLogFileURL) {
                let lockLabel = lockState.rawValue
                let curStrength = strength
                let appliedSnapshot = cappedGains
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
            }
            onUpdate?()

        case .failed(let msg):
            loadError = msg
            onUpdate?()
        }
    }
}
