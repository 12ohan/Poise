import AppKit
import AudioToolbox
import AVFAudio
import CoreAudio
import Darwin
import Foundation
import Synchronization

// MARK: - Real-time callback context (zero heap alloc, zero Swift ARC on RT threads)

/// Trivially-typed C-compatible context shared with Core Audio RT callbacks.
/// Allocated once in `AudioEngine` before `avEngine.start()` / `AudioDeviceStart()`
/// and freed ONLY after `AudioDeviceStop`, `AudioDeviceDestroyIOProcID`, and
/// `avEngine.stop()` have all completed.
private struct RTCallbackContext {
    let ringStorage: UnsafeMutablePointer<AudioRingBuffer.Storage>
    let analysisStorage: UnsafeMutablePointer<AnalysisRingBuffer.Storage>
    let stereoStorage: UnsafeMutablePointer<StereoAnalysisRingBuffer.Storage>
    let midSideStorage: UnsafeMutablePointer<MidSideEQRT.Storage>
    let scratch: UnsafeMutablePointer<Float>
    let scratchCapacity: Int
    let analysisMono: UnsafeMutablePointer<Float>
    let analysisMonoCapacity: Int
    let channelCount: Int
    let tapBufferIndex: Int
    let renderHeartbeat: UnsafeMutablePointer<Atomic<UInt64>>
}

/// Top-level `@convention(c)` render entry point invoked by Clang's POD Objective-C block
/// inside `PoiseMakeRTSourceNode` on the Core Audio RT thread (zero Swift closure box,
/// zero reabstraction thunk, zero Swift/ObjC ARC, compiler-verified Block ABI & PAC safety).
private func poiseRTRenderCallback(
    _ rawCtx: UnsafeMutableRawPointer,
    _ frameCount: AVAudioFrameCount,
    _ audioBufferList: UnsafeMutablePointer<AudioBufferList>
) -> OSStatus {
    let ctx = rawCtx.assumingMemoryBound(to: RTCallbackContext.self)
    return renderFromRTContext(ctx, frameCount: frameCount, audioBufferList: audioBufferList)
}

/// Constructs an `AVAudioSourceNode` wired directly to `poiseRTRenderCallback` via a
/// Clang-compiled plain-data Objective-C block (see `Sources/RTSourceNodeFactory.m`).
private func makeRTSourceNode(
    format: AVAudioFormat,
    ctx: UnsafeMutablePointer<RTCallbackContext>
) throws -> AVAudioSourceNode {
    guard let node = PoiseMakeRTSourceNode(
        format,
        UnsafeMutableRawPointer(ctx),
        poiseRTRenderCallback
    ) else {
        throw CoreAudioError.missingAudioUnit
    }
    return node
}

/// Top-level `@convention(c)` Core Audio IOProc for the private aggregate device.
/// Reads STRICTLY the process tap input buffer (`inList[ctx.tapBufferIndex]`) — never any
/// duplex sub-device microphone stream — and pushes audio into the playback SPSC ring and
/// pre-EQ analysis rings with zero heap allocations and zero Swift ARC traffic.
private func poiseIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    if let raw = inClientData {
        let ctx = raw.assumingMemoryBound(to: RTCallbackContext.self)
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        let tapIdx = ctx.pointee.tapBufferIndex
        if tapIdx >= 0 && tapIdx < inList.count {
            let tapBuf = inList[tapIdx]
            if let p = tapBuf.mData {
                let count = Int(tapBuf.mDataByteSize) / MemoryLayout<Float>.size
                if count > 0 {
                    let fp = p.assumingMemoryBound(to: Float.self)
                    AudioRingBuffer.rtWrite(storage: ctx.pointee.ringStorage, src: fp, count: count)

                    let ch = max(ctx.pointee.channelCount, 1)
                    let totalFrames = count / ch
                    if totalFrames > 0 {
                        StereoAnalysisRingBuffer.rtWriteInterleaved(
                            storage: ctx.pointee.stereoStorage,
                            interleaved: fp,
                            frames: totalFrames,
                            channels: ch
                        )

                        let mono = ctx.pointee.analysisMono
                        let monoCap = ctx.pointee.analysisMonoCapacity
                        let inv = Float(1) / Float(ch)
                        var frameOffset = 0
                        while frameOffset < totalFrames {
                            let chunkFrames = min(monoCap, totalFrames - frameOffset)
                            let chunkSrc = fp.advanced(by: frameOffset * ch)
                            if ch == 2 {
                                for f in 0..<chunkFrames {
                                    let base = f * 2
                                    mono[f] = (chunkSrc[base] + chunkSrc[base + 1]) * 0.5
                                }
                            } else {
                                for f in 0..<chunkFrames {
                                    var sum: Float = 0
                                    let base = f * ch
                                    for c in 0..<ch { sum += chunkSrc[base + c] }
                                    mono[f] = sum * inv
                                }
                            }
                            AnalysisRingBuffer.rtWrite(
                                storage: ctx.pointee.analysisStorage,
                                src: mono,
                                count: chunkFrames
                            )
                            frameOffset += chunkFrames
                        }
                    }
                }
            }
        }
    }

    // Aggregate output stays silent; actual playback runs through AVAudioEngine.
    let outList = UnsafeMutableAudioBufferListPointer(outOutputData)
    for i in 0..<outList.count {
        if let p = outList[i].mData {
            memset(p, 0, Int(outList[i].mDataByteSize))
        }
    }
    return noErr
}

/// Top-level render helper invoked from `AVAudioSourceNode`'s RT render block.
/// Pulls interleaved tapped audio from `AudioRingBuffer` in fixed pre-allocated chunks
/// with zero heap allocations and zero Swift ARC traffic.
private func renderFromRTContext(
    _ ctx: UnsafeMutablePointer<RTCallbackContext>,
    frameCount: UInt32,
    audioBufferList: UnsafeMutablePointer<AudioBufferList>
) -> OSStatus {
    _ = ctx.pointee.renderHeartbeat.pointee.wrappingAdd(1, ordering: .relaxed)
    let totalFrames = Int(frameCount)
    guard totalFrames > 0 else { return noErr }

    let ch = max(ctx.pointee.channelCount, 1)
    let bufferList = UnsafeMutableAudioBufferListPointer(audioBufferList)
    let scratch = ctx.pointee.scratch
    let maxChunkFrames = max(1, ctx.pointee.scratchCapacity / ch)

    var frameOffset = 0
    while frameOffset < totalFrames {
        let chunkFrames = min(maxChunkFrames, totalFrames - frameOffset)
        let interleavedCount = chunkFrames * ch
        let read = AudioRingBuffer.rtRead(
            storage: ctx.pointee.ringStorage,
            dst: scratch,
            count: interleavedCount
        )
        if read < interleavedCount {
            memset(
                scratch.advanced(by: read),
                0,
                (interleavedCount - read) * MemoryLayout<Float>.size
            )
        }

        // Zero-ARC 16-band Mid/Side Mix-Fixer stage (triple-buffered lock-free handoff;
        // exact bit-transparent passthrough when all 16 gains == 0.0 dB / bypassed).
        MidSideEQRT.rtProcessInterleaved(
            storage: ctx.pointee.midSideStorage,
            interleaved: scratch,
            frames: chunkFrames,
            channels: ch
        )

        let outChCount = min(bufferList.count, ch)
        for ci in 0..<outChCount {
            guard let out = bufferList[ci].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let dst = out.advanced(by: frameOffset)
            for f in 0..<chunkFrames {
                dst[f] = scratch[f * ch + ci]
            }
        }
        if bufferList.count > outChCount {
            for ci in outChCount..<bufferList.count {
                guard let out = bufferList[ci].mData?.assumingMemoryBound(to: Float.self) else { continue }
                memset(
                    out.advanced(by: frameOffset),
                    0,
                    chunkFrames * MemoryLayout<Float>.size
                )
            }
        }
        frameOffset += chunkFrames
    }
    return noErr
}

// MARK: - Nonisolated Resource Holder (safe deterministic teardown in both stopCore and deinit)

private final class AudioResourceHolder: @unchecked Sendable {
    var tapID = AudioObjectID(kAudioObjectUnknown)
    var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
    var procID: AudioDeviceIOProcID?
    var engine: AVAudioEngine?
    var eq: AVAudioUnitEQ?
    var limiter: AVAudioUnitEffect?
    var postCeilingNode: AVAudioMixerNode?
    var sourceNode: AVAudioSourceNode?
    var rtContext: UnsafeMutablePointer<RTCallbackContext>?
    var midSideEQ: MidSideEQRT?
    var ringBuffer: AudioRingBuffer?
    var analysisRing: AnalysisRingBuffer?
    var stereoAnalysisRing: StereoAnalysisRingBuffer?

    // Notification & CoreAudio listener registrations cleaned up on teardown / deinit
    var configChangeObserver: NSObjectProtocol?
    var sleepObserver: NSObjectProtocol?
    var wakeObserver: NSObjectProtocol?
    var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    var observedHardwareDevice = AudioObjectID(kAudioObjectUnknown)
    var hardwareDeviceListener: AudioObjectPropertyListenerBlock?
    var observedHardwareAddresses: [AudioObjectPropertyAddress] = []
    var volumeObservedDevice = AudioObjectID(kAudioObjectUnknown)
    var volumeListener: AudioObjectPropertyListenerBlock?
    var observedVolumeAddresses: [AudioObjectPropertyAddress] = []

    /// Idempotent teardown of active audio processing resources.
    /// Ordering is strict:
    ///   1. Stop & destroy aggregate IOProc (guarantees `poiseIOProc` has exited).
    ///   2. Stop `AVAudioEngine` (guarantees `renderFromRTContext` has exited).
    ///   3. Free `rtContext` scratch memory and release ring buffers (never on RT threads).
    ///   4. Destroy private aggregate device.
    ///   5. Destroy global process tap LAST and UNCONDITIONALLY.
    func teardownAudio() {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }

        if let pid = procID {
            let agg = aggregateDeviceID
            if agg != kAudioObjectUnknown {
                _ = AudioDeviceStop(agg, pid)
                _ = AudioDeviceDestroyIOProcID(agg, pid)
            }
            procID = nil
        }

        if let eng = engine {
            eng.stop()
            eng.reset()
        }
        engine = nil
        eq = nil
        limiter = nil
        postCeilingNode = nil
        sourceNode = nil

        if let ctx = rtContext {
            let scratchPtr = ctx.pointee.scratch
            let scratchCap = ctx.pointee.scratchCapacity
            let monoPtr = ctx.pointee.analysisMono
            let monoCap = ctx.pointee.analysisMonoCapacity
            let hbPtr = ctx.pointee.renderHeartbeat

            ctx.deinitialize(count: 1)
            ctx.deallocate()
            hbPtr.deinitialize(count: 1)
            hbPtr.deallocate()
            scratchPtr.deinitialize(count: scratchCap)
            scratchPtr.deallocate()
            monoPtr.deinitialize(count: monoCap)
            monoPtr.deallocate()
            rtContext = nil
        }

        midSideEQ = nil
        ringBuffer = nil
        analysisRing = nil
        stereoAnalysisRing = nil

        if aggregateDeviceID != kAudioObjectUnknown {
            let status = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            if status != noErr {
                NSLog("Poise: AudioHardwareDestroyAggregateDevice failed (OSStatus %d)", status)
            }
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }

        if tapID != kAudioObjectUnknown {
            let status = AudioHardwareDestroyProcessTap(tapID)
            if status != noErr {
                NSLog("Poise: AudioHardwareDestroyProcessTap failed (OSStatus %d)", status)
            }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    func removeHardwareListeners() {
        if let block = hardwareDeviceListener, observedHardwareDevice != kAudioObjectUnknown {
            for var addr in observedHardwareAddresses {
                _ = AudioObjectRemovePropertyListenerBlock(observedHardwareDevice, &addr, DispatchQueue.main, block)
            }
        }
        observedHardwareAddresses.removeAll()
        observedHardwareDevice = AudioObjectID(kAudioObjectUnknown)
    }

    func removeVolumeListeners() {
        if let block = volumeListener, volumeObservedDevice != kAudioObjectUnknown {
            for var addr in observedVolumeAddresses {
                _ = AudioObjectRemovePropertyListenerBlock(volumeObservedDevice, &addr, DispatchQueue.main, block)
            }
        }
        observedVolumeAddresses.removeAll()
        volumeObservedDevice = AudioObjectID(kAudioObjectUnknown)
    }

    func teardownAll() {
        teardownAudio()
        if let obs = sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            sleepObserver = nil
        }
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        if let block = defaultDeviceListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block
            )
            defaultDeviceListener = nil
        }
        removeHardwareListeners()
        removeVolumeListeners()
    }
}

// MARK: - AudioEngine

@available(macOS 14.2, *)
@MainActor
final class AudioEngine {
    static let maxBands = 24

    // Permanent fixed-slot layout (zero slot permutation, zero band.bypass clicks):
    //   0..9   Hardware baseline (10 XM5 or 6 desktop + 4 idle)
    //   10..13 Genre delta (0..3) or .voice (4)
    //   14..21 Reserved 8 Mix-Fixer slots (pinned at 0.0 dB; live 16-band M/S Mix-Fixer runs in RT `MidSideEQRT`)
    //   22..23 LoudnessCompensation fixed 2 shelves (200 Hz LS, 8000 Hz HS)
    private static let baselineSlotStart = 0
    private static let baselineSlotCount = 10
    private static let genreSlotStart = 10
    private static let genreSlotCount = 4
    private static let mixFixerSlotStart = 14
    private static let mixFixerSlotCount = 8
    private static let loudnessLowSlot = 22
    private static let loudnessHighSlot = 23

    private static let maxRTFrames = 8192
    static let postLimiterCeilingDB: Double = -1.0
    private static let postLimiterCeilingLinear: Float = Float(pow(10.0, postLimiterCeilingDB / 20.0))

    /// Fixed 8 Mix-Fixer band geometries (frequencies, types, exact constant-Q bandwidths).
    static let mixFixerSlotSpecs: [(freq: Float, type: EQBand.FilterType, bw: Float)] = [
        (50.0,    .lowShelf,   1.899969),
        (125.0,   .parametric, 1.169925),
        (280.0,   .parametric, 1.009759),
        (650.0,   .parametric, 1.009759),
        (1500.0,  .parametric, 1.009759),
        (3200.0,  .parametric, 0.944821),
        (6500.0,  .parametric, 0.887618),
        (11000.0, .highShelf,  1.899969),
    ]

    /// Builds an 8-band `EQBand` array from an 8-element gain vector using `mixFixerSlotSpecs`.
    static func makeMixFixerBands(gains: [Float]) -> [EQBand] {
        guard gains.count == mixFixerSlotCount else { return [] }
        return zip(mixFixerSlotSpecs, gains).map { spec, g in
            EQBand(frequency: spec.freq, gain: g, bandwidth: spec.bw, filterType: spec.type)
        }
    }

    /// Exact piecewise F-14 frequency-domain ceiling (`+3.5 * scale dB <= 2150 Hz`,
    /// `+5.5 * scale dB > 2150 Hz`), reserving true F-14 headroom directly in preamp math
    /// without overlapping-band skirt over-reservation (`+1.363 dB` savings vs summing 8 bands).
    /// Reference: `v2/locked-ms:ml-pipeline-v2/approach_d1/diamond_d1_torch.py:190-280`.
    static func f14HeadroomCeiling(scale: Float) -> ((Double) -> Double)? {
        let clampedScale = min(1.0, max(0.0, scale))
        guard clampedScale > 1e-4 else { return nil }
        return { freqHz in
            FrequencyResponse.f14CeilingDB(at: freqHz, scale: clampedScale)
        }
    }

    /// S3-01 bypass gate: returns all-zero 16-band Mid/Side gains whenever global bypass,
    /// non-music preset, EQ off (`!userWantsEQ`), or Mix-Fixer inactive (`!mixFixerActive`) holds.
    static func gatedMixFixerRTGains(
        mid: [Float],
        side: [Float],
        bypassed: Bool,
        isMusicPresetActive: Bool,
        userWantsEQ: Bool,
        mixFixerActive: Bool
    ) -> (mid: [Float], side: [Float]) {
        let zeros = [Float](repeating: 0, count: mixFixerSlotCount)
        guard !bypassed, isMusicPresetActive, userWantsEQ, mixFixerActive else {
            return (zeros, zeros)
        }
        var m = zeros
        var s = zeros
        for i in 0..<min(mixFixerSlotCount, mid.count) {
            m[i] = mid[i].isFinite ? mid[i] : 0.0
        }
        for i in 0..<min(mixFixerSlotCount, side.count) {
            s[i] = side[i].isFinite ? side[i] : 0.0
        }
        return (m, s)
    }

    enum StopReason: String, Sendable {
        case userDisabled
        case deviceChanged
        case systemSleep
        case hardwareReconfiguration
        case termination
    }

    private(set) var isRunning = false
    private(set) var outputDeviceName: String = "—"
    private(set) var lastError: String?

    /// User intention. Persists across device changes and tracks whether EQ
    /// SHOULD be running when a compatible output device is connected.
    private(set) var userWantsEQ = false

    /// Human-readable explanation when `userWantsEQ == true` but `isRunning == false`.
    /// Nil means "running as expected" or "user has it off."
    private(set) var bypassReason: String? = nil

    /// Active output device UID & lifecycle stop metadata for `MixFixerEngine` (`H4` Fork 2A).
    private(set) var activeDeviceUID: String? = nil
    private(set) var lastStopReason: StopReason? = nil
    private(set) var lastStopTimestamp: CFAbsoluteTime? = nil
    private(set) var lastStopDeviceUID: String? = nil
    private(set) var stopEpoch: UInt64 = 0
    var onAudioStop: ((StopReason) -> Void)?

    private let resources = AudioResourceHolder()

    /// Generation-tokenized async startup, bypass-deferral & hardware-reconfiguration coalescing.
    private var startGeneration: UInt64 = 0
    private var startTask: Task<Void, Never>?
    private var reconfigGeneration: UInt64 = 0
    private var reconfigTask: Task<Void, Never>?
    private var bypassDeferTask: Task<Void, Never>?
    private var bypassTransitionGen: UInt64 = 0
    private var pendingBypassTargetRTGen: UInt64 = 0
    private var resumeAfterWake = false
    private var isRestarting = false

    /// Lightweight watchdog detecting silent AVAudioEngine stops or hung render callbacks.
    private var watchdogTimer: Timer?
    private var lastObservedHeartbeat: UInt64 = 0
    private var stalledWatchdogTicks: Int = 0

    /// The current output's system volume in dB, as the DRIVER reports it.
    private(set) var outputVolumeDB: Double? {
        didSet {
            if outputVolumeDB != oldValue {
                invalidateResolvedCache()
            }
        }
    }

    /// Main element first; some devices expose volume on channel 1 only.
    private nonisolated static let volumeAddresses: [AudioObjectPropertyAddress] = [
        .init(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput,
              mElement: kAudioObjectPropertyElementMain),
        .init(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput,
              mElement: 1),
    ]

    /// Equal-loudness compensation (see `LoudnessCompensation`). On by default.
    var loudnessCompensationEnabled = true {
        didSet {
            if loudnessCompensationEnabled != oldValue {
                invalidateResolvedCache()
                applyPreset()
                onStateChange?()
            }
        }
    }

    /// User XM5 earpad/glasses fit & seal low-shelf trim (-3.0 ... +4.0 dB), applied directly
    /// to baseline slot 0 (`ls(105, -3.2 + xm5SealTrimDB)`) when `activeProfile == .xm5`.
    private var _xm5SealTrimDB: Float = 0.0
    var xm5SealTrimDB: Float {
        get { _xm5SealTrimDB }
        set {
            let clamped = min(4.0, max(-3.0, newValue))
            guard abs(clamped - _xm5SealTrimDB) > 1e-5 else { return }
            _xm5SealTrimDB = clamped
            invalidateResolvedCache()
            applyPreset()
            onStateChange?()
        }
    }

    /// Per-track integrated loudness offset relative to -14.0 LUFS, clamped to `-10.0 ... +4.0 dB`.
    /// Updated once per stabilized track; feeds `LoudnessCompensation` without dynamic pumping.
    private var _trackLUFSOffsetDB: Double = 0.0
    var trackLUFSOffsetDB: Double {
        get { _trackLUFSOffsetDB }
        set {
            let clamped = min(LoudnessCompensation.maxTrackLUFSOffsetDB,
                              max(LoudnessCompensation.minTrackLUFSOffsetDB, newValue))
            guard abs(clamped - _trackLUFSOffsetDB) > 1e-5 else { return }
            _trackLUFSOffsetDB = clamped
            invalidateResolvedCache()
            applyPreset()
            onStateChange?()
        }
    }

    /// Set by `MixFixerEngine` while Mix-Fixer is active and unpaused on music with strength > 0.
    /// Holds a static strength-scaled piecewise F-14 (`+3.5 * scale dB <= 2150 Hz`,
    /// `+5.5 * scale dB > 2150 Hz`) headroom budget so live Mix-Fixer updates cause 0.000 dB
    /// `globalGain` pumping without charging a tax at 0% strength.
    var mixFixerActive: Bool = false {
        didSet {
            guard mixFixerActive != oldValue else { return }
            if !mixFixerActive {
                mixFixerHeadroomScale = 0.0
            } else if mixFixerHeadroomScale <= 1e-4 {
                mixFixerHeadroomScale = 1.0
            }
            invalidateResolvedCache()
            applyPreset()
            onStateChange?()
        }
    }

    private(set) var mixFixerHeadroomScale: Float = 0.0

    /// Atomically updates both active state and strength-scaled headroom budget (`0.0...1.0`)
    /// in a single cache invalidation + `applyPreset()` pass.
    func setMixFixerHeadroom(active: Bool, scale: Float) {
        let clampedScale = active ? min(1.0, max(0.0, scale)) : 0.0
        let effectiveActive = active && clampedScale > 0.0001
        guard effectiveActive != mixFixerActive || abs(clampedScale - mixFixerHeadroomScale) > 1e-4 else {
            return
        }
        mixFixerHeadroomScale = effectiveActive ? clampedScale : 0.0
        if effectiveActive != mixFixerActive {
            mixFixerActive = effectiveActive
        } else {
            invalidateResolvedCache()
            applyPreset()
            onStateChange?()
        }
    }

    var onStateChange: (() -> Void)?

    /// Sample rate of the active device/tap and analysis rings.
    private(set) var analysisSampleRate: Double = 48000 {
        didSet {
            if abs(analysisSampleRate - oldValue) > 0.5 {
                invalidateResolvedCache()
            }
        }
    }

    /// Public read-only getter for the active hardware sample rate.
    var currentSampleRate: Double { analysisSampleRate }

    /// Sendable ring handle so off-MainActor consumers can snapshot mono audio without blocking UI.
    var analysisRingHandle: (ring: AnalysisRingBuffer, sampleRate: Double)? {
        guard isRunning, let ring = resources.analysisRing else { return nil }
        return (ring, analysisSampleRate)
    }

    /// Snapshot the most recent `seconds` of mono pre-EQ audio for genre / spectrum analysis.
    func snapshotAnalysisAudio(seconds: Double) -> (samples: [Float], rate: Double)? {
        guard isRunning, let ring = resources.analysisRing else { return nil }
        let n = Int(analysisSampleRate * seconds)
        guard let samples = ring.snapshotLast(n) else { return nil }
        return (samples, analysisSampleRate)
    }

    /// Sendable ring handle so Mix-Fixer can snapshot stereo audio directly on its worker queue.
    var stereoAnalysisRingHandle: (ring: StereoAnalysisRingBuffer, sampleRate: Double)? {
        guard isRunning, let ring = resources.stereoAnalysisRing else { return nil }
        return (ring, analysisSampleRate)
    }

    /// Live 16-band neural Mix-Fixer gains (8 Mid + 8 Side) applied in the zero-ARC RT M/S stage.
    private(set) var mixFixerMidGains: [Float] = [Float](repeating: 0, count: 8)
    private(set) var mixFixerSideGains: [Float] = [Float](repeating: 0, count: 8)

    /// Last coefficients published to `resources.midSideEQ` (deduplicates unchanged writes).
    private var lastPublishedRTMid: [Float] = [Float](repeating: 0, count: 8)
    private var lastPublishedRTSide: [Float] = [Float](repeating: 0, count: 8)
    private var lastPublishedRTSampleRate: Double = 0
    private var lastPublishedRTGen: UInt64 = 0

    /// Effective 16-band RT Mid/Side gains after applying the S3-01 bypass/eligibility gate.
    var effectiveRTMixFixerGains: (mid: [Float], side: [Float]) {
        Self.gatedMixFixerRTGains(
            mid: mixFixerMidGains,
            side: mixFixerSideGains,
            bypassed: bypassed,
            isMusicPresetActive: isMusicPresetActive,
            userWantsEQ: userWantsEQ,
            mixFixerActive: mixFixerActive
        )
    }

    /// Updates Mix-Fixer 8 Mid + 8 Side gains atomically with optional UI notification
    /// (pass `notify: false` from inside `StatusBarController.syncVM()` to avoid re-entrant loops).
    func setMixFixerMidSideGains(mid: [Float], side: [Float], notify: Bool) {
        var normMid = [Float](repeating: 0, count: Self.mixFixerSlotCount)
        var normSide = [Float](repeating: 0, count: Self.mixFixerSlotCount)
        for i in 0..<min(Self.mixFixerSlotCount, mid.count) {
            normMid[i] = mid[i].isFinite ? mid[i] : 0.0
        }
        for i in 0..<min(Self.mixFixerSlotCount, side.count) {
            normSide[i] = side[i].isFinite ? side[i] : 0.0
        }
        guard normMid != mixFixerMidGains || normSide != mixFixerSideGains else { return }
        mixFixerMidGains = normMid
        mixFixerSideGains = normSide
        invalidateResolvedCache()
        applyPreset()
        if notify {
            onStateChange?()
        }
    }

    /// True when the active preset represents music (carries the transducer baseline).
    /// Standalone presets (`.flat`, `.voice`) are non-music and receive neither Mix-Fixer
    /// nor ISO 226 LoudnessCompensation.
    var isMusicPresetActive: Bool { activePreset.usesDeviceBaseline }

    var activePreset: EQPreset = .flat {
        didSet {
            guard activePreset != oldValue else { return }
            invalidateResolvedCache()
            applyPreset()
        }
    }

    var bypassed: Bool = false {
        didSet {
            guard bypassed != oldValue else { return }
            invalidateResolvedCache()
            applyPreset()
            onStateChange?()
        }
    }

    init() {
        refreshDeviceName()
        installDeviceChangeListener()
        installSleepWakeObservers()
    }

    deinit {
        resources.teardownAll()
    }

    private func refreshDeviceName() {
        if let id = try? getDefaultOutputDeviceID(),
           let name = try? getDeviceName(id) {
            outputDeviceName = name
        }
    }

    // MARK: User-facing on/off & shutdown

    /// Single user-facing toggle. Stores intention and reconciles against the current output.
    func setEnabled(_ on: Bool) {
        userWantsEQ = on
        reconcile(stopReason: on ? .deviceChanged : .userDisabled)
    }

    /// Public unconditional teardown for app termination (`AppDelegate.applicationWillTerminate`
    /// and `StatusBarController` quit). Guarantees no orphaned tap can outlive shutdown.
    func stop() {
        resumeAfterWake = false
        stopCore(reason: .termination)
    }

    /// Re-evaluates whether the engine should be running given (a) the user's intent
    /// and (b) the current output device.
    private func reconcile(stopReason: StopReason = .userDisabled) {
        if userWantsEQ && shouldProcessForCurrentDevice() {
            bypassReason = nil
            if !isRunning && startTask == nil {
                beginStart()
            }
        } else {
            // Unconditional teardown — NEVER guard with `if isRunning` (muted-tap invariant).
            let effectiveReason: StopReason = userWantsEQ ? .deviceChanged : stopReason
            stopCore(reason: effectiveReason)
        }
        onStateChange?()
    }

    private func shouldProcessForCurrentDevice() -> Bool {
        guard let id = try? getDefaultOutputDeviceID() else { return false }
        let uid = try? getDeviceUID(id)

        // Built-in 3.5 mm jack → always on, with the headphone baseline profile.
        if outputIsBuiltinHeadphoneJack(id) {
            activeDeviceUID = uid
            activeProfile = .xm5
            return true
        }

        // Built-in speakers stay off: Apple's own DSP already tunes them.
        if outputIsBuiltinSpeaker(id) {
            activeDeviceUID = uid
            bypassReason = "\(outputDeviceName) — EQ off (Apple's own speaker DSP is left alone)"
            return false
        }

        // Any other output is opt-in per device UID with the desktop-speaker profile.
        if let uid, DeviceEQPolicy.isAllowed(uid: uid) {
            activeDeviceUID = uid
            activeProfile = .desktopSpeakers
            return true
        }

        activeDeviceUID = uid
        bypassReason = "\(outputDeviceName) — EQ off (enable it for this output in settings)"
        return false
    }

    // MARK: Per-device profile & memoized resolve()

    private(set) var activeProfile: OutputProfile = .xm5 {
        didSet {
            if activeProfile != oldValue {
                invalidateResolvedCache()
                applyPreset()
            }
        }
    }

    private struct ResolvedState {
        let preset: EQPreset
        let sidePreset: EQPreset?
        let loudness: LoudnessCompensation.Result?
        let baselineBands: [EQBand]
        let genreBands: [EQBand]
        let loudnessLowGain: Float
        let loudnessHighGain: Float
        let globalGainDB: Float
        let isEffectivelyFlat: Bool
    }

    private var cachedResolved: ResolvedState?

    private func invalidateResolvedCache() {
        cachedResolved = nil
    }

    private func resolvedState() -> ResolvedState {
        if let cached = cachedResolved { return cached }
        let fresh = computeResolved()
        cachedResolved = fresh
        return fresh
    }

    /// The active preset with baseline, Mid Mix-Fixer, loudness, and static headroom folded in —
    /// what the UI draws as the primary response curve.
    var resolvedPreset: EQPreset { resolvedState().preset }

    /// Optional resolved Side response curve when Mix-Fixer applies distinct Side EQ gains.
    var resolvedSidePreset: EQPreset? { resolvedState().sidePreset }

    /// What loudness compensation is doing right now; nil when not applied.
    var loudnessState: LoudnessCompensation.Result? { resolvedState().loudness }

    /// Whether compensation can apply on this output at all.
    var loudnessAvailable: Bool { activeProfile == .xm5 && outputVolumeDB != nil }

    private func computeResolved() -> ResolvedState {
        let sr = analysisSampleRate > 0 ? analysisSampleRate : 48000

        // 1. Hardware baseline (slots 0..9) — music presets only; XM5 seal trim on slot 0.
        let baselineBands: [EQBand]
        if isMusicPresetActive {
            switch activeProfile {
            case .xm5:
                var b = xm5Baseline
                if !b.isEmpty {
                    b[0].gain = -3.2 + _xm5SealTrimDB
                }
                baselineBands = b
            case .desktopSpeakers:
                baselineBands = desktopSpeakerBaseline
            }
        } else {
            baselineBands = []
        }

        // 2. Genre delta or standalone preset bands (slots 10..13).
        let genreBands = Array(activePreset.bands.prefix(Self.genreSlotCount))

        // 3. Mix-Fixer 16-band Mid/Side delta (executed in RT `MidSideEQRT`; AVAudioUnitEQ slots 14..21 stay at 0 dB).
        //    Gate UI curves on `!bypassed` (`M6`); live `applyResolvedEQ` still executes its 30 ms fadeout (`H1`).
        let activeMidBands: [EQBand]
        let activeSideBands: [EQBand]
        if !bypassed && isMusicPresetActive && mixFixerActive {
            activeMidBands = Self.makeMixFixerBands(gains: mixFixerMidGains)
            activeSideBands = Self.makeMixFixerBands(gains: mixFixerSideGains)
        } else {
            activeMidBands = []
            activeSideBands = []
        }

        // S3-04: Exact piecewise F-14 static headroom reserve (`+3.5 * scale dB <= 2150 Hz`,
        // `+5.5 * scale dB > 2150 Hz`). Compute `requiredScaleFromLive` strictly from positive
        // complex L/R boost ratio so pure cuts (down to `-8.0 dB`) charge 0.0 dB headroom.
        let requiredScaleFromLive: Float = (!bypassed && isMusicPresetActive && mixFixerActive)
            ? FrequencyResponse.requiredF14HeadroomScale(
                midBands: activeMidBands,
                sideBands: activeSideBands,
                sampleRate: sr
            )
            : 0.0
        let headroomScale: Float
        if !bypassed && isMusicPresetActive && mixFixerActive {
            headroomScale = max(mixFixerHeadroomScale, requiredScaleFromLive)
        } else {
            headroomScale = 0.0
        }
        let holdMixFixerHeadroom = headroomScale > 1e-4
        let extraHeadroomCeiling = holdMixFixerHeadroom
            ? Self.f14HeadroomCeiling(scale: headroomScale)
            : nil

        // 4. Static preset WITHOUT dynamic Mix-Fixer bands — feeds LoudnessCompensation with the
        //    constant piecewise F-14 ceiling so SPL estimation matches live `globalGain` exactly
        //    while Mix-Fixer updates NEVER perturb ISO 226 shelves (fixes DSP-3).
        var staticPreset = activePreset
        staticPreset.bands = baselineBands + genreBands
        staticPreset.usesDeviceBaseline = false
        staticPreset.globalGainOverrideDB = nil

        // 5. Decoupled LoudnessCompensation (slots 22..23), strictly gated on music presets
        //    so `.voice` and `.flat` NEVER receive bass/treble loudness boosts (fixes E2E-2).
        let loudResult: LoudnessCompensation.Result?
        let loudnessLow: Float
        let loudnessHigh: Float
        let activeLoudnessBands: [EQBand]
        if loudnessCompensationEnabled, loudnessAvailable, isMusicPresetActive, let volume = outputVolumeDB {
            let res = LoudnessCompensation.apply(
                to: staticPreset,
                volumeDB: volume,
                sampleRate: sr,
                trackLUFSOffsetDB: _trackLUFSOffsetDB,
                postCeilingDB: Self.postLimiterCeilingDB,
                extraHeadroomCeilingDB: extraHeadroomCeiling
            )
            loudResult = res
            loudnessLow = Float(res.lowGainDB)
            loudnessHigh = Float(res.highGainDB)
            if res.lowGainDB > 0.01 || res.highGainDB > 0.01 {
                activeLoudnessBands = LoudnessCompensation.bands(lowGainDB: res.lowGainDB, highGainDB: res.highGainDB)
            } else {
                activeLoudnessBands = []
            }
        } else {
            loudResult = nil
            loudnessLow = 0
            loudnessHigh = 0
            activeLoudnessBands = []
        }

        // 6. Static headroom calculation matching `LoudnessCompensation`'s F-14 ceiling 1:1.
        let headroomBands = baselineBands + genreBands + activeLoudnessBands
        let globalGain = EQPreset.preampOffsetDB(
            forBands: headroomBands,
            sampleRate: sr,
            extraCeilingDB: extraHeadroomCeiling
        ) + activePreset.makeupGainDB

        // 7. Combined resolved preset for UI display (Mid curve + optional Side divergence curve).
        var combined = activePreset
        combined.bands = baselineBands + genreBands + activeMidBands + activeLoudnessBands
        combined.usesDeviceBaseline = false
        combined.globalGainOverrideDB = globalGain

        let hasSideDivergence = !bypassed && isMusicPresetActive && mixFixerActive && zip(mixFixerMidGains, mixFixerSideGains).contains { abs($0 - $1) > 0.05 }
        let sidePreset: EQPreset?
        if hasSideDivergence {
            var sideCombined = activePreset
            sideCombined.bands = baselineBands + genreBands + activeSideBands + activeLoudnessBands
            sideCombined.usesDeviceBaseline = false
            sideCombined.globalGainOverrideDB = globalGain
            sidePreset = sideCombined
        } else {
            sidePreset = nil
        }

        var syncedLoudness = loudResult
        syncedLoudness?.preset = combined

        let isEffectivelyFlat = combined.isFlat && !holdMixFixerHeadroom

        return ResolvedState(
            preset: combined,
            sidePreset: sidePreset,
            loudness: syncedLoudness,
            baselineBands: baselineBands,
            genreBands: genreBands,
            loudnessLowGain: loudnessLow,
            loudnessHighGain: loudnessHigh,
            globalGainDB: globalGain,
            isEffectivelyFlat: isEffectivelyFlat
        )
    }

    var currentOutputSupportsOptIn: Bool {
        guard let id = try? getDefaultOutputDeviceID() else { return false }
        return !outputIsBuiltinHeadphoneJack(id) && !outputIsBuiltinSpeaker(id)
    }

    var currentOutputAllowed: Bool {
        guard let id = try? getDefaultOutputDeviceID(),
              let uid = try? getDeviceUID(id) else { return false }
        return DeviceEQPolicy.isAllowed(uid: uid)
    }

    func setCurrentOutputAllowed(_ allowed: Bool) {
        guard let id = try? getDefaultOutputDeviceID(),
              let uid = try? getDeviceUID(id) else { return }
        DeviceEQPolicy.setAllowed(allowed, uid: uid)
        // Unconditional teardown — NEVER guard with `if isRunning` (muted-tap invariant).
        stopCore(reason: .deviceChanged)
        reconcile(stopReason: .deviceChanged)
    }

    // MARK: Async startup (zero MainActor blocking)

    private func beginStart() {
        if startTask != nil {
            teardownAudioResources()
        }
        startTask?.cancel()
        startGeneration &+= 1
        let gen = startGeneration
        lastError = nil

        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runStartCore(generation: gen)
            if self.startGeneration == gen {
                self.startTask = nil
            }
        }
    }

    private func runStartCore(generation gen: UInt64) async {
        guard !Task.isCancelled, gen == startGeneration, !isRunning else { return }
        guard userWantsEQ, shouldProcessForCurrentDevice() else { return }

        // Exception safety: any failure or cancellation partway through tears down every
        // CoreAudio object created so far so no orphaned tap can ever persist, gated on
        // generation ownership so a stale cancelled task can never tear down a newer generation.
        var started = false
        defer {
            if !started && gen == startGeneration {
                teardownAudioResources()
            }
        }

        do {
            // Ensure clean slate before creating a new tap/aggregate.
            teardownAudioResources()

            let outputDeviceID = try getDefaultOutputDeviceID()
            let outputUID = try getDeviceUID(outputDeviceID)
            activeDeviceUID = outputUID
            outputDeviceName = try getDeviceName(outputDeviceID)

            // 1. Resolve our own process AudioObjectID — NEVER fall back to `excludes = []`
            //    (which would either silence our own AVAudioEngine or cause feedback).
            let myProcID = getOwnProcessAudioObjectID()
            guard myProcID != kAudioObjectUnknown else {
                throw CoreAudioError.invalidProcessID
            }

            let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [myProcID])
            let tapUUID = UUID()
            tapDesc.uuid = tapUUID
            // `.mutedWhenTapped` guarantees the Mac is NEVER muted unless our IOProc is actively running.
            tapDesc.muteBehavior = .mutedWhenTapped
            tapDesc.name = "Poise"

            var newTapID = AudioObjectID(kAudioObjectUnknown)
            try caCheck(
                AudioHardwareCreateProcessTap(tapDesc, &newTapID),
                "Failed to create process tap"
            )
            resources.tapID = newTapID

            // 2. Read tap stream format (channels, sample rate).
            var fmtAddr = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var tapFormat = AudioStreamBasicDescription()
            var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try caCheck(
                AudioObjectGetPropertyData(newTapID, &fmtAddr, 0, nil, &fmtSize, &tapFormat),
                "Failed to read tap format"
            )

            // 3. Read output device native sample rate.
            let deviceRate = getDeviceNominalSampleRate(outputDeviceID) ?? 0
            let usedRate = deviceRate > 0 ? deviceRate : (tapFormat.mSampleRate > 0 ? tapFormat.mSampleRate : 48000)
            let channels = max(Int(tapFormat.mChannelsPerFrame), 1)

            // 4. Create private aggregate device without duplex microphone contamination (RT-2).
            let subInBufs = deviceInputBufferCount(outputDeviceID)
            let (newAggID, initialTapBufferIndex) = try createAggregateDevice(
                outputUID: outputUID,
                tapUUID: tapUUID,
                subDeviceInputBufferCount: subInBufs,
                targetSampleRate: usedRate
            )
            resources.aggregateDeviceID = newAggID

            // 5. Wait asynchronously (off MainActor) for aggregate device to become alive (<= 3.0 s).
            if !isAudioDeviceAlive(newAggID) {
                var becameAlive = false
                for _ in 0..<60 {
                    try Task.checkCancellation()
                    guard gen == startGeneration else { throw CancellationError() }
                    try await Task.sleep(nanoseconds: 50_000_000)
                    if isAudioDeviceAlive(newAggID) {
                        becameAlive = true
                        break
                    }
                }
                guard becameAlive else {
                    throw CoreAudioError.deviceNotAlive
                }
            }

            try Task.checkCancellation()
            guard gen == startGeneration, userWantsEQ, shouldProcessForCurrentDevice() else {
                throw CancellationError()
            }

            // Re-verify tap stream buffer index now that aggregate device is alive.
            let liveAggInBufs = deviceInputBufferCount(newAggID)
            let tapBufferIndex: Int
            if liveAggInBufs > 0 {
                tapBufferIndex = min(max(0, initialTapBufferIndex), liveAggInBufs - 1)
            } else {
                tapBufferIndex = 0
            }

            self.analysisSampleRate = usedRate

            // 6. Allocate lock-free rings and fixed-capacity RT callback context ONCE (zero RT alloc).
            let ring = AudioRingBuffer(
                capacityFrames: Int(usedRate * 0.5),
                channels: channels
            )
            let analysis = AnalysisRingBuffer(capacity: Int(usedRate * 6.0))
            resources.ringBuffer = ring
            resources.analysisRing = analysis
            let stereo = StereoAnalysisRingBuffer(capacityFrames: Int(usedRate * 5.0))
            resources.stereoAnalysisRing = stereo
            let midSide = MidSideEQRT(sampleRate: usedRate)
            resources.midSideEQ = midSide
            lastPublishedRTMid = [Float](repeating: 0, count: Self.mixFixerSlotCount)
            lastPublishedRTSide = [Float](repeating: 0, count: Self.mixFixerSlotCount)
            lastPublishedRTSampleRate = usedRate
            lastPublishedRTGen = 0

            let scratchCap = Self.maxRTFrames * channels
            let scratchPtr = UnsafeMutablePointer<Float>.allocate(capacity: scratchCap)
            scratchPtr.initialize(repeating: 0, count: scratchCap)

            let monoCap = Self.maxRTFrames
            let monoPtr = UnsafeMutablePointer<Float>.allocate(capacity: monoCap)
            monoPtr.initialize(repeating: 0, count: monoCap)

            let heartbeatPtr = UnsafeMutablePointer<Atomic<UInt64>>.allocate(capacity: 1)
            heartbeatPtr.initialize(to: Atomic<UInt64>(0))

            let ctxPtr = UnsafeMutablePointer<RTCallbackContext>.allocate(capacity: 1)
            ctxPtr.initialize(to: RTCallbackContext(
                ringStorage: ring.rawStorage,
                analysisStorage: analysis.rawStorage,
                stereoStorage: stereo.rawStorage,
                midSideStorage: midSide.rawStorage,
                scratch: scratchPtr,
                scratchCapacity: scratchCap,
                analysisMono: monoPtr,
                analysisMonoCapacity: monoCap,
                channelCount: channels,
                tapBufferIndex: tapBufferIndex,
                renderHeartbeat: heartbeatPtr
            ))
            resources.rtContext = ctxPtr

            // 7. Build AVAudioEngine graph: source -> eq(24 fixed slots) -> limiter -> -1 dB ceiling -> outputNode
            let avEngine = AVAudioEngine()

            var hwID = outputDeviceID
            guard let outAU = avEngine.outputNode.audioUnit else {
                throw CoreAudioError.missingAudioUnit
            }
            try caCheck(
                AudioUnitSetProperty(
                    outAU,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global, 0,
                    &hwID, UInt32(MemoryLayout<AudioDeviceID>.size)
                ),
                "Failed to set AVAudioEngine output device"
            )

            guard let avFormat = AVAudioFormat(
                standardFormatWithSampleRate: usedRate,
                channels: AVAudioChannelCount(channels)
            ) else {
                throw CoreAudioError.invalidAudioFormat
            }

            let source = try makeRTSourceNode(format: avFormat, ctx: ctxPtr)
            resources.sourceNode = source

            let eqNode = AVAudioUnitEQ(numberOfBands: AudioEngine.maxBands)
            initializeFixedEQSlots(eqNode, sampleRate: usedRate)
            resources.eq = eqNode

            let limDesc = AudioComponentDescription(
                componentType: kAudioUnitType_Effect,
                componentSubType: kAudioUnitSubType_PeakLimiter,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0, componentFlagsMask: 0
            )
            let lim = AVAudioUnitEffect(audioComponentDescription: limDesc)
            let ceilingMixer = AVAudioMixerNode()

            avEngine.attach(source)
            avEngine.attach(eqNode)
            avEngine.attach(lim)
            avEngine.attach(ceilingMixer)

            // Configure limiter & post-limiter -1.0 dB ceiling AFTER `attach` (AVAudioMixerNode
            // ignores `outputVolume` set prior to graph attachment).
            try caCheck(
                AudioUnitSetParameter(lim.audioUnit, kLimiterParam_AttackTime, kAudioUnitScope_Global, 0, 0.007, 0),
                "Failed to set limiter attack"
            )
            try caCheck(
                AudioUnitSetParameter(lim.audioUnit, kLimiterParam_DecayTime, kAudioUnitScope_Global, 0, 0.080, 0),
                "Failed to set limiter decay"
            )
            try caCheck(
                AudioUnitSetParameter(lim.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, 0.0, 0),
                "Failed to set limiter preGain"
            )
            resources.limiter = lim
            resources.postCeilingNode = ceilingMixer
            applyResolvedEQ(to: eqNode, limiter: lim, ceilingNode: ceilingMixer, isInitialSetup: true)

            avEngine.connect(source, to: eqNode, format: avFormat)
            avEngine.connect(eqNode, to: lim, format: avFormat)
            avEngine.connect(lim, to: ceilingMixer, format: avFormat)
            avEngine.connect(ceilingMixer, to: avEngine.outputNode, format: avFormat)

            // Observe AVAudioEngineConfigurationChange so sample-rate/buffer changes recover cleanly (RT-1).
            let capturedGen = gen
            resources.configChangeObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: avEngine,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.startGeneration == capturedGen, self.resources.engine != nil else { return }
                    self.handleHardwareReconfiguration()
                }
            }

            try avEngine.start()
            resources.engine = avEngine

            // 8. Install `@convention(c)` IOProc directly (zero ObjC block thunk, zero ARC).
            var newProcID: AudioDeviceIOProcID?
            try caCheck(
                AudioDeviceCreateIOProcID(newAggID, poiseIOProc, UnsafeMutableRawPointer(ctxPtr), &newProcID),
                "Failed to create IOProc"
            )
            resources.procID = newProcID

            try caCheck(
                AudioDeviceStart(newAggID, newProcID),
                "Failed to start aggregate device"
            )

            isRunning = true
            started = true
            startWatchdog()
            onStateChange?()
        } catch is CancellationError {
            // Cancelled cleanly by stop/reconcile/reconfigure; `defer` tears down partial resources.
        } catch {
            lastError = error.localizedDescription
            onStateChange?()
        }
    }

    /// Creates the private aggregate device for the process tap while preventing duplex
    /// microphone stream contamination (RT-2).
    /// - For output-only devices (`subDeviceInputBufferCount == 0`, e.g. built-in 3.5 mm jack):
    ///   includes `outputUID` as main clock sub-device with drift compensation (`tapBufferIndex = 0`).
    /// - For duplex devices (`subDeviceInputBufferCount > 0`, e.g. BlackHole 2ch, USB DAC+mic):
    ///   prefers a tap-only aggregate (zero mic streams opened, `tapBufferIndex = 0`); falls back
    ///   to clock-synced aggregate with exact `tapBufferIndex = subDeviceInputBufferCount` only if
    ///   the tap-only aggregate cannot match the device sample rate.
    private func createAggregateDevice(
        outputUID: String,
        tapUUID: UUID,
        subDeviceInputBufferCount subInBufs: Int,
        targetSampleRate: Double
    ) throws -> (AudioObjectID, Int) {
        if subInBufs > 0 {
            let tapOnlyDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Poise-TapOnly",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapDriftCompensationKey: true,
                        kAudioSubTapUIDKey: tapUUID.uuidString,
                    ]
                ],
            ]
            var tapOnlyAgg = AudioObjectID(kAudioObjectUnknown)
            if AudioHardwareCreateAggregateDevice(tapOnlyDesc as CFDictionary, &tapOnlyAgg) == noErr,
               tapOnlyAgg != kAudioObjectUnknown {
                let inBufs = deviceInputBufferCount(tapOnlyAgg)
                let aggRate = getDeviceNominalSampleRate(tapOnlyAgg) ?? targetSampleRate
                if inBufs == 1 && abs(aggRate - targetSampleRate) <= 1.0 {
                    return (tapOnlyAgg, 0)
                }
                _ = AudioHardwareDestroyAggregateDevice(tapOnlyAgg)
            }
        }

        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Poise-Aggregate",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                ]
            ],
        ]
        var newAggID = AudioObjectID(kAudioObjectUnknown)
        try caCheck(
            AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID),
            "Failed to create aggregate device"
        )
        let aggInBufs = deviceInputBufferCount(newAggID)
        // CoreAudio appends the process tap stream AFTER sub-device input streams (`0..<subInBufs`).
        let tapIdx: Int
        if aggInBufs > subInBufs {
            tapIdx = aggInBufs - 1
        } else {
            tapIdx = max(0, aggInBufs - 1)
        }
        return (newAggID, tapIdx)
    }

    // MARK: Stop & Watchdog

    private func startWatchdog() {
        stopWatchdog()
        lastObservedHeartbeat = resources.rtContext?.pointee.renderHeartbeat.pointee.load(ordering: .relaxed) ?? 0
        stalledWatchdogTicks = 0

        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkWatchdog()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        stalledWatchdogTicks = 0
    }

    private func checkWatchdog() {
        guard isRunning else {
            stopWatchdog()
            return
        }
        guard let eng = resources.engine else {
            handleHardwareReconfiguration()
            return
        }
        if !eng.isRunning {
            handleHardwareReconfiguration()
            return
        }
        if let ctx = resources.rtContext {
            let hb = ctx.pointee.renderHeartbeat.pointee.load(ordering: .relaxed)
            if hb == lastObservedHeartbeat {
                stalledWatchdogTicks += 1
                if stalledWatchdogTicks >= 2 {
                    handleHardwareReconfiguration()
                }
            } else {
                lastObservedHeartbeat = hb
                stalledWatchdogTicks = 0
            }
        }
    }

    private func cancelBypassDefer() {
        bypassDeferTask?.cancel()
        bypassDeferTask = nil
        bypassTransitionGen &+= 1
        pendingBypassTargetRTGen = 0
    }

    private func teardownAudioResources() {
        cancelBypassDefer()
        stopWatchdog()
        resources.teardownAudio()
        lastPublishedRTMid = [Float](repeating: 0, count: Self.mixFixerSlotCount)
        lastPublishedRTSide = [Float](repeating: 0, count: Self.mixFixerSlotCount)
        lastPublishedRTSampleRate = 0
        lastPublishedRTGen = 0
    }

    private func stopCore(reason: StopReason) {
        cancelBypassDefer()
        startGeneration &+= 1
        startTask?.cancel()
        startTask = nil
        reconfigGeneration &+= 1
        reconfigTask?.cancel()
        reconfigTask = nil

        let wasRunning = isRunning
        isRunning = false
        lastStopReason = reason
        lastStopTimestamp = CFAbsoluteTimeGetCurrent()
        lastStopDeviceUID = activeDeviceUID
        stopEpoch &+= 1

        var clearedStaleState = false
        if reason != .hardwareReconfiguration {
            let zeros = [Float](repeating: 0, count: Self.mixFixerSlotCount)
            if mixFixerMidGains != zeros || mixFixerSideGains != zeros || abs(_trackLUFSOffsetDB) > 1e-5 {
                mixFixerMidGains = zeros
                mixFixerSideGains = zeros
                _trackLUFSOffsetDB = 0.0
                invalidateResolvedCache()
                clearedStaleState = true
            }
        }

        // Always tear down unconditionally — never early-return on `!isRunning`.
        teardownAudioResources()
        onAudioStop?(reason)
        if wasRunning || clearedStaleState { onStateChange?() }
    }

    // MARK: Permanent 24-Slot EQ Application (zero slot permutation, zero band.bypass clicks)

    /// Initializes all 24 permanent `AVAudioUnitEQ` slots once at engine creation with
    /// `bypass = false` across every slot and exact RBJ pre-compensated bandwidths.
    private func initializeFixedEQSlots(_ node: AVAudioUnitEQ, sampleRate sr: Double) {
        let count = node.bands.count

        // Slots 0..9: default to XM5 baseline geometries at 0 dB gain.
        for i in 0..<Self.baselineSlotCount where (Self.baselineSlotStart + i) < count {
            let nb = node.bands[Self.baselineSlotStart + i]
            if i < xm5Baseline.count {
                let b = xm5Baseline[i]
                nb.filterType = b.filterType.avType
                nb.frequency = b.frequency
                nb.bandwidth = effectiveAppleBandwidth(for: b, sampleRate: sr)
            } else {
                nb.filterType = .parametric
                nb.frequency = 1000
                nb.bandwidth = 1.0
            }
            nb.gain = 0
            nb.bypass = false
        }

        // Slots 10..13: genre delta / voice slots initialized flat at 0 dB.
        let defaultGenreFreqs: [Float] = [100, 500, 2500, 8000]
        for i in 0..<Self.genreSlotCount where (Self.genreSlotStart + i) < count {
            let nb = node.bands[Self.genreSlotStart + i]
            nb.filterType = .parametric
            nb.frequency = defaultGenreFreqs[i]
            nb.bandwidth = EQPreset.applePrewarpedBandwidth(constQBandwidth: 1.0, frequency: defaultGenreFreqs[i], sampleRate: sr)
            nb.gain = 0
            nb.bypass = false
        }

        // Slots 14..21: permanently pinned 8 Mix-Fixer mastering bands.
        for i in 0..<Self.mixFixerSlotCount where (Self.mixFixerSlotStart + i) < count {
            let spec = Self.mixFixerSlotSpecs[i]
            let nb = node.bands[Self.mixFixerSlotStart + i]
            nb.filterType = spec.type.avType
            nb.frequency = spec.freq
            nb.bandwidth = (spec.type == .parametric)
                ? EQPreset.applePrewarpedBandwidth(constQBandwidth: spec.bw, frequency: spec.freq, sampleRate: sr)
                : spec.bw
            nb.gain = 0
            nb.bypass = false
        }

        // Slots 22..23: permanently pinned 2 LoudnessCompensation shelves.
        let shelfBW = EQPreset.constantQBandwidth(forQ: Float(1.0 / 2.0.squareRoot()))
        if Self.loudnessLowSlot < count {
            let nb = node.bands[Self.loudnessLowSlot]
            nb.filterType = .lowShelf
            nb.frequency = LoudnessCompensation.lowShelfHz
            nb.bandwidth = shelfBW
            nb.gain = 0
            nb.bypass = false
        }
        if Self.loudnessHighSlot < count {
            let nb = node.bands[Self.loudnessHighSlot]
            nb.filterType = .highShelf
            nb.frequency = LoudnessCompensation.highShelfHz
            nb.bandwidth = shelfBW
            nb.gain = 0
            nb.bypass = false
        }
    }

    private func effectiveAppleBandwidth(for band: EQBand, sampleRate sr: Double) -> Float {
        if band.filterType == .parametric {
            return EQPreset.applePrewarpedBandwidth(
                constQBandwidth: band.bandwidth,
                frequency: band.frequency,
                sampleRate: sr
            )
        }
        return band.bandwidth
    }

    private func applyResolvedEQ(
        to node: AVAudioUnitEQ,
        limiter: AVAudioUnitEffect?,
        ceilingNode: AVAudioMixerNode?,
        isInitialSetup: Bool = false
    ) {
        let state = resolvedState()
        let sr = analysisSampleRate > 0 ? analysisSampleRate : 48000
        let count = node.bands.count
        let bypassChain = bypassed || state.isEffectivelyFlat

        // Fork 1 Option A (H1): keep AUPeakLimiter in-graph (`bypass = false`, `preGain = 0 dB`)
        // across all live toggles so engaging/disengaging `.flat` or `bypassed` incurs 0 clips
        // AND 0 phase-step pop from AUPeakLimiter's 7.0 ms (336-frame) lookahead delay.
        if let limiter, limiter.bypass {
            limiter.bypass = false
        }

        if bypassChain {
            // Publish gated zero gains lock-free to MidSideEQRT and capture target generation.
            let targetRTGen = publishMixFixerToRT(sampleRate: sr)

            // Ramp all 24 eqNode bands AND globalGain to 0.0 dB while preserving frequencies and
            // filter types (AUNBandEQ smooths gain & globalGain linearly over 30.0 ms).
            for i in 0..<count {
                let nb = node.bands[i]
                if abs(nb.gain) > 1e-5 { nb.gain = 0 }
                if nb.bypass { nb.bypass = false }
            }
            if abs(node.globalGain) > 1e-5 {
                node.globalGain = 0
            }

            let rtAlreadySettled = resources.midSideEQ?.hasSettledIdentity(atLeast: targetRTGen) ?? true
            if isInitialSetup || (node.bypass && bypassDeferTask == nil && rtAlreadySettled) {
                cancelBypassDefer()
                if !node.bypass { node.bypass = true }
                if let ceilingNode, abs(ceilingNode.outputVolume - 1.0) > 1e-5 {
                    ceilingNode.outputVolume = 1.0
                }
                return
            }

            // Live `false -> true` bypass transition: hold `eqNode.bypass = false`,
            // `limiter.bypass = false`, and `ceilingNode.outputVolume = postLimiterCeilingLinear`
            // until both MidSideEQRT (`settledState` atomic) and AUNBandEQ finish their 30 ms ramp.
            if node.bypass { node.bypass = false }
            if let ceilingNode, abs(ceilingNode.outputVolume - Self.postLimiterCeilingLinear) > 1e-5 {
                ceilingNode.outputVolume = Self.postLimiterCeilingLinear
            }
            if bypassDeferTask == nil || pendingBypassTargetRTGen != targetRTGen {
                scheduleBypassDefer(targetRTGen: targetRTGen)
            }
            return
        }

        // Active EQ path (`bypassChain == false`): cancel any in-flight bypass deferral.
        cancelBypassDefer()

        // Permanent fixed-slot writes: NEVER toggle `nodeBand.bypass = true` during playback
        // (Apple AUNBandEQ internally smooths fixed-slot gain & globalGain linearly over 30.0 ms
        // with zero Swift gain-slewing timer needed). For idle baseline/genre slots, ramp ONLY
        // `gain = 0.0` while preserving previous frequency/filterType so live switches never sweep
        // an active resonance.

        // 1. Hardware baseline (slots 0..9)
        for i in 0..<Self.baselineSlotCount where (Self.baselineSlotStart + i) < count {
            let nb = node.bands[Self.baselineSlotStart + i]
            if i < state.baselineBands.count {
                let b = state.baselineBands[i]
                let avType = b.filterType.avType
                if nb.filterType != avType { nb.filterType = avType }
                if abs(nb.frequency - b.frequency) > 1e-3 { nb.frequency = b.frequency }
                let bw = effectiveAppleBandwidth(for: b, sampleRate: sr)
                if abs(nb.bandwidth - bw) > 1e-5 { nb.bandwidth = bw }
                if abs(nb.gain - b.gain) > 1e-5 { nb.gain = b.gain }
            } else {
                if abs(nb.gain) > 1e-5 { nb.gain = 0 }
            }
            if nb.bypass { nb.bypass = false }
        }

        // 2. Genre delta / standalone bands (slots 10..13)
        for i in 0..<Self.genreSlotCount where (Self.genreSlotStart + i) < count {
            let nb = node.bands[Self.genreSlotStart + i]
            if i < state.genreBands.count {
                let b = state.genreBands[i]
                let avType = b.filterType.avType
                if nb.filterType != avType { nb.filterType = avType }
                if abs(nb.frequency - b.frequency) > 1e-3 { nb.frequency = b.frequency }
                let bw = effectiveAppleBandwidth(for: b, sampleRate: sr)
                if abs(nb.bandwidth - bw) > 1e-5 { nb.bandwidth = bw }
                if abs(nb.gain - b.gain) > 1e-5 { nb.gain = b.gain }
            } else {
                if abs(nb.gain) > 1e-5 { nb.gain = 0 }
            }
            if nb.bypass { nb.bypass = false }
        }

        // 3. Reserved Mix-Fixer slots (14..21) stay pinned at 0.0 dB / bypass = false;
        //    live 16-band Mid/Side Mix-Fixer runs in `MidSideEQRT` inside `renderFromRTContext`.
        for i in 0..<Self.mixFixerSlotCount where (Self.mixFixerSlotStart + i) < count {
            let nb = node.bands[Self.mixFixerSlotStart + i]
            if abs(nb.gain) > 1e-5 { nb.gain = 0 }
            if nb.bypass { nb.bypass = false }
        }

        // Publish gated 16-band Mid/Side coefficients lock-free into the triple-buffered RT stage.
        _ = publishMixFixerToRT(sampleRate: sr)

        // 4. LoudnessCompensation fixed 2 shelves (slots 22..23) — ONLY gain mutates; bypass stays false!
        if Self.loudnessLowSlot < count {
            let nb = node.bands[Self.loudnessLowSlot]
            if abs(nb.gain - state.loudnessLowGain) > 1e-5 { nb.gain = state.loudnessLowGain }
            if nb.bypass { nb.bypass = false }
        }
        if Self.loudnessHighSlot < count {
            let nb = node.bands[Self.loudnessHighSlot]
            if abs(nb.gain - state.loudnessHighGain) > 1e-5 { nb.gain = state.loudnessHighGain }
            if nb.bypass { nb.bypass = false }
        }

        if abs(node.globalGain - state.globalGainDB) > 1e-5 {
            node.globalGain = state.globalGainDB
        }

        if node.bypass { node.bypass = false }
        if let ceilingNode, abs(ceilingNode.outputVolume - Self.postLimiterCeilingLinear) > 1e-5 {
            ceilingNode.outputVolume = Self.postLimiterCeilingLinear
        }
    }

    private func scheduleBypassDefer(targetRTGen: UInt64) {
        bypassDeferTask?.cancel()
        bypassTransitionGen &+= 1
        let gen = bypassTransitionGen
        pendingBypassTargetRTGen = targetRTGen
        let startTime = CFAbsoluteTimeGetCurrent()
        let minRampSeconds: Double = 0.036
        let maxFallbackSeconds: Double = 0.065

        bypassDeferTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000)
                guard !Task.isCancelled, let self, gen == self.bypassTransitionGen else { return }
                let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                let rtSettled = self.resources.midSideEQ?.hasSettledIdentity(atLeast: targetRTGen) ?? true
                if (elapsed >= minRampSeconds && rtSettled) || elapsed >= maxFallbackSeconds {
                    self.completeBypassDeferIfCurrent(generation: gen)
                    return
                }
            }
        }
    }

    private func completeBypassDeferIfCurrent(generation gen: UInt64) {
        guard gen == bypassTransitionGen else { return }
        bypassDeferTask = nil
        pendingBypassTargetRTGen = 0
        let stillBypassed = bypassed || resolvedState().isEffectivelyFlat
        guard stillBypassed else { return }
        if let eq = resources.eq, !eq.bypass {
            eq.bypass = true
        }
        if let limiter = resources.limiter, limiter.bypass {
            limiter.bypass = false
        }
        if let ceiling = resources.postCeilingNode, abs(ceiling.outputVolume - 1.0) > 1e-5 {
            ceiling.outputVolume = 1.0
        }
    }

    @discardableResult
    private func publishMixFixerToRT(sampleRate sr: Double) -> UInt64 {
        guard let midSideEQ = resources.midSideEQ else { return lastPublishedRTGen }
        let gated = effectiveRTMixFixerGains
        let srChanged = abs(sr - lastPublishedRTSampleRate) > 0.5
        var gainsChanged = false
        for i in 0..<Self.mixFixerSlotCount {
            if abs(gated.mid[i] - lastPublishedRTMid[i]) > 1e-5 ||
               abs(gated.side[i] - lastPublishedRTSide[i]) > 1e-5 {
                gainsChanged = true
                break
            }
        }
        guard srChanged || gainsChanged else { return lastPublishedRTGen }
        let gen = midSideEQ.publish(midGains: gated.mid, sideGains: gated.side, sampleRate: sr)
        lastPublishedRTMid = gated.mid
        lastPublishedRTSide = gated.side
        lastPublishedRTSampleRate = sr
        lastPublishedRTGen = gen
        return gen
    }

    private func applyPreset() {
        let sr = analysisSampleRate > 0 ? analysisSampleRate : 48000
        if let eq = resources.eq {
            applyResolvedEQ(
                to: eq,
                limiter: resources.limiter,
                ceilingNode: resources.postCeilingNode,
                isInitialSetup: false
            )
        } else {
            _ = publishMixFixerToRT(sampleRate: sr)
        }
    }

    // MARK: Internal Test Seams (no CoreAudio process tap required)

    /// Installs offline DSP nodes into `AudioEngine` so automated tests exercise the exact
    /// production `publishMixFixerToRT` and `applyResolvedEQ` bypass-deferral paths without hardware.
    func installTestPipelineForTesting(
        midSideEQ: MidSideEQRT,
        eqNode: AVAudioUnitEQ? = nil,
        limiter: AVAudioUnitEffect? = nil,
        ceilingNode: AVAudioMixerNode? = nil,
        sampleRate: Double = 48000.0,
        userWantsEQ: Bool = true,
        isRunning: Bool = true,
        deviceUID: String = "test-device-uid"
    ) {
        teardownAudioResources()
        self.analysisSampleRate = sampleRate
        self.userWantsEQ = userWantsEQ
        self.isRunning = isRunning
        self.activeDeviceUID = deviceUID
        self.resources.midSideEQ = midSideEQ
        self.resources.eq = eqNode
        self.resources.limiter = limiter
        self.resources.postCeilingNode = ceilingNode
        self.lastPublishedRTSampleRate = sampleRate
        self.lastPublishedRTGen = 0
        if let eqNode {
            initializeFixedEQSlots(eqNode, sampleRate: sampleRate)
            applyResolvedEQ(to: eqNode, limiter: limiter, ceilingNode: ceilingNode, isInitialSetup: true)
        } else {
            _ = publishMixFixerToRT(sampleRate: sampleRate)
        }
    }

    var isBypassDeferPendingForTesting: Bool {
        bypassDeferTask != nil
    }

    func simulateStopForTesting(reason: StopReason, deviceUID: String? = nil) {
        if let deviceUID { activeDeviceUID = deviceUID }
        if reason == .userDisabled {
            userWantsEQ = false
        }
        stopCore(reason: reason)
    }

    func simulateResumeForTesting(deviceUID: String, sampleRate: Double = 48000.0) {
        activeDeviceUID = deviceUID
        analysisSampleRate = sampleRate
        userWantsEQ = true
        bypassReason = nil
        isRunning = true
        onStateChange?()
    }

    // MARK: CoreAudio & Sleep/Wake Lifecycle Listeners (RT-1, RT-9, E2E-8)

    private func installDeviceChangeListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleDeviceChange()
                }
            }
        }
        resources.defaultDeviceListener = block
        _ = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &addr,
            DispatchQueue.main, block
        )
        updateHardwareDeviceListeners()
        updateVolumeListener()
    }

    private func installSleepWakeObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        resources.sleepObserver = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.resumeAfterWake = self.userWantsEQ
                self.stopCore(reason: .systemSleep)
            }
        }

        resources.wakeObserver = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let shouldResume = self.resumeAfterWake || self.userWantsEQ
                self.resumeAfterWake = false
                guard shouldResume else { return }
                self.scheduleCoalescedRebuild(delayNanoseconds: 500_000_000)
            }
        }
    }

    /// (Re)attaches CoreAudio listeners for data source (`ispk` <-> `hdpn`), nominal sample rate,
    /// stream configuration, and device-is-alive to the current default output device.
    private func updateHardwareDeviceListeners() {
        let newDevice = (try? getDefaultOutputDeviceID()) ?? kAudioObjectUnknown
        guard newDevice != resources.observedHardwareDevice else { return }

        resources.removeHardwareListeners()
        resources.observedHardwareDevice = newDevice
        guard newDevice != kAudioObjectUnknown else { return }

        let block = resources.hardwareDeviceListener ?? { [weak self] count, addressesPtr in
            var isDataSource = false
            var isReconfig = false
            let addresses = UnsafeBufferPointer(start: addressesPtr, count: Int(count))
            for addr in addresses {
                if addr.mSelector == kAudioDevicePropertyDataSource {
                    isDataSource = true
                } else {
                    isReconfig = true
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if isDataSource {
                        self?.handleDeviceChange()
                    } else if isReconfig {
                        self?.handleHardwareReconfiguration()
                    }
                }
            }
        }
        resources.hardwareDeviceListener = block

        let candidateAddresses: [AudioObjectPropertyAddress] = [
            .init(mSelector: kAudioDevicePropertyDataSource, mScope: kAudioObjectPropertyScopeOutput,
                  mElement: kAudioObjectPropertyElementMain),
            .init(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeOutput,
                  mElement: kAudioObjectPropertyElementMain),
            .init(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
                  mElement: kAudioObjectPropertyElementMain),
            .init(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeOutput,
                  mElement: kAudioObjectPropertyElementMain),
            .init(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal,
                  mElement: kAudioObjectPropertyElementMain),
        ]

        var registered: [AudioObjectPropertyAddress] = []
        for var addr in candidateAddresses where AudioObjectHasProperty(newDevice, &addr) {
            if AudioObjectAddPropertyListenerBlock(newDevice, &addr, DispatchQueue.main, block) == noErr {
                registered.append(addr)
            }
        }
        resources.observedHardwareAddresses = registered
    }

    /// (Re)attach the volume listener to the current default output and read its volume.
    private func updateVolumeListener() {
        let device = (try? getDefaultOutputDeviceID()) ?? kAudioObjectUnknown
        if device != resources.volumeObservedDevice {
            resources.removeVolumeListeners()
            resources.volumeObservedDevice = device
            if device != kAudioObjectUnknown {
                let block = resources.volumeListener ?? { [weak self] _, _ in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.handleVolumeChange() } }
                }
                resources.volumeListener = block
                var registered: [AudioObjectPropertyAddress] = []
                for var addr in Self.volumeAddresses where AudioObjectHasProperty(device, &addr) {
                    if AudioObjectAddPropertyListenerBlock(device, &addr, DispatchQueue.main, block) == noErr {
                        registered.append(addr)
                    }
                }
                resources.observedVolumeAddresses = registered
            }
        }
        outputVolumeDB = Self.readVolumeDB(device)
    }

    private func handleVolumeChange() {
        let volume = Self.readVolumeDB(resources.volumeObservedDevice)
        if let a = volume, let b = outputVolumeDB, abs(a - b) < 0.1 { return }
        outputVolumeDB = volume
        guard loudnessCompensationEnabled, activeProfile == .xm5 else { return }
        applyPreset()
        onStateChange?()
    }

    private static func readVolumeDB(_ device: AudioObjectID) -> Double? {
        guard device != kAudioObjectUnknown else { return nil }
        for element in [kAudioObjectPropertyElementMain, 1] as [AudioObjectPropertyElement] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeDecibels,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element
            )
            guard AudioObjectHasProperty(device, &addr) else { continue }
            var value = Float32(0)
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr {
                return Double(value)
            }
        }
        return nil
    }

    private func handleHardwareReconfiguration() {
        guard !isRestarting else { return }
        // Immediately tear down tap & engine so the system can NEVER stay muted during
        // sample-rate or hardware stream reconfiguration (RT-1).
        stopCore(reason: .hardwareReconfiguration)
        guard userWantsEQ else { return }
        scheduleCoalescedRebuild(delayNanoseconds: 120_000_000)
    }

    private func scheduleCoalescedRebuild(delayNanoseconds: UInt64) {
        reconfigTask?.cancel()
        reconfigGeneration &+= 1
        let gen = reconfigGeneration
        reconfigTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled, let self, gen == self.reconfigGeneration else { return }
            self.reconfigTask = nil
            self.refreshDeviceName()
            self.updateHardwareDeviceListeners()
            self.updateVolumeListener()
            self.reconcile(stopReason: .deviceChanged)
        }
    }

    private func handleDeviceChange() {
        guard !isRestarting else { return }
        isRestarting = true
        defer { isRestarting = false }

        refreshDeviceName()
        updateHardwareDeviceListeners()
        updateVolumeListener()

        stopCore(reason: .deviceChanged)
        if userWantsEQ && shouldProcessForCurrentDevice() {
            bypassReason = nil    // E2E-8: always clear stale bypassReason when processing resumes!
            beginStart()
        }
        onStateChange?()
    }
}
