#!/usr/bin/env bash
# Automated Slice 3 (S3-01..S3-05) & remediation (H1-H4, M1-M7, L2-L4) Swift unit test suite,
# ThreadSanitizer (`-O -g -sanitize=thread`) RT concurrency check, CoreML inference smoke test,
# and self-contained offline Swift-vs-Python M/S biquad parity test for Poise Locked M/S v2.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

TEST_TMPDIR="$(mktemp -d /tmp/poise_locked_ms_v2_test.XXXXXX)"
cleanup() {
    rm -rf "$TEST_TMPDIR"
}
trap cleanup EXIT

if [[ -z "${SDK_PATH:-}" ]]; then
    if [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]]; then
        SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    else
        SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
    fi
fi

echo "=== Compiling Slice 3 Locked M/S v2 Swift Test Suite ==="

cat > "$TEST_TMPDIR/TestRunner.swift" <<'SWIFT'
import Accelerate
import AudioToolbox
import AVFAudio
import CoreML
import Foundation

@main
@MainActor
struct LockedMSV2TestSuite {
    static var totalPassed = 0
    static var totalFailed = 0

    static func expect(_ name: String, _ cond: Bool, _ detail: String = "") {
        if cond {
            totalPassed += 1
        } else {
            totalFailed += 1
            fputs("FAIL [\(name)]\(detail.isEmpty ? "" : ": \(detail)")\n", stderr)
        }
    }

    static func expectClose(_ name: String, _ actual: Double, _ expected: Double, tol: Double) {
        let ok = actual.isFinite && abs(actual - expected) <= tol
        expect(name, ok, String(format: "got %.6f, expected %.6f (tol %.6f)", actual, expected, tol))
    }

    static func makeStereoSignal(frames: Int, sampleRate: Double, amp: Float, freqL: Double, freqR: Double) -> [Float] {
        var buf = [Float](repeating: 0, count: frames * 2)
        let wL = 2.0 * Double.pi * freqL / sampleRate
        let wR = 2.0 * Double.pi * freqR / sampleRate
        let w3 = 2.0 * Double.pi * 117.0 / sampleRate
        let w4 = 2.0 * Double.pi * 3400.0 / sampleRate
        for i in 0..<frames {
            let t = Double(i)
            let l = Double(amp) * (0.55 * sin(wL * t) + 0.25 * sin(w3 * t) + 0.20 * cos(w4 * t))
            let r = Double(amp) * (0.55 * sin(wR * t + 0.7) + 0.25 * sin(w3 * t + 0.3) - 0.20 * sin(w4 * t))
            buf[2 * i] = Float(l)
            buf[2 * i + 1] = Float(r)
        }
        return buf
    }

    static func writeStereoChunk(ring: StereoAnalysisRingBuffer, buf: [Float], frames: Int) {
        buf.withUnsafeBufferPointer { ptr in
            StereoAnalysisRingBuffer.rtWriteInterleaved(
                storage: ring.rawStorage,
                interleaved: ptr.baseAddress!,
                frames: frames,
                channels: 2
            )
        }
    }

    static func dftMagnitudeDB(impulse: [Double], freqHz: Double, sampleRate: Double) -> Double {
        let w = 2.0 * Double.pi * freqHz / sampleRate
        var re = 0.0
        var im = 0.0
        for n in 0..<impulse.count {
            let x = impulse[n]
            let ang = w * Double(n)
            re += x * cos(ang)
            im -= x * sin(ang)
        }
        return 20.0 * log10(max(hypot(re, im), 1e-12))
    }

    // MARK: - S3-01 & M6: Non-Vacuous AudioEngine Bypass Gate + Bit-Exact Passthrough + bypassed.didSet Sync

    static func testS3_01_BypassGate() {
        print("--- [S3-01 / M6] Non-vacuous AudioEngine bypass gate, UI sync & bit-exact passthrough ---")
        let nonZeroMid: [Float]  = [-4.5, -2.0, 1.2, 0.8, -1.5, 2.4, 3.8, 4.2]
        let nonZeroSide: [Float] = [1.5, -3.2, 0.5, -1.0, 2.0, -2.5, 4.5, -5.0]
        let zeros = [Float](repeating: 0, count: 8)

        // 1. All 4 static gate conditions must force exact 0.0 dB across all 16 bands.
        let gBypass = AudioEngine.gatedMixFixerRTGains(
            mid: nonZeroMid, side: nonZeroSide,
            bypassed: true, isMusicPresetActive: true, userWantsEQ: true, mixFixerActive: true
        )
        expect("S3-01 gate(bypassed=true) mid==0", gBypass.mid == zeros)
        expect("S3-01 gate(bypassed=true) side==0", gBypass.side == zeros)

        let gNonMusic = AudioEngine.gatedMixFixerRTGains(
            mid: nonZeroMid, side: nonZeroSide,
            bypassed: false, isMusicPresetActive: false, userWantsEQ: true, mixFixerActive: true
        )
        expect("S3-01 gate(!isMusicPresetActive) mid==0", gNonMusic.mid == zeros)
        expect("S3-01 gate(!isMusicPresetActive) side==0", gNonMusic.side == zeros)

        let gUserOff = AudioEngine.gatedMixFixerRTGains(
            mid: nonZeroMid, side: nonZeroSide,
            bypassed: false, isMusicPresetActive: true, userWantsEQ: false, mixFixerActive: true
        )
        expect("S3-01 gate(!userWantsEQ) mid==0", gUserOff.mid == zeros)
        expect("S3-01 gate(!userWantsEQ) side==0", gUserOff.side == zeros)

        let gMFOff = AudioEngine.gatedMixFixerRTGains(
            mid: nonZeroMid, side: nonZeroSide,
            bypassed: false, isMusicPresetActive: true, userWantsEQ: true, mixFixerActive: false
        )
        expect("S3-01 gate(!mixFixerActive) mid==0", gMFOff.mid == zeros)
        expect("S3-01 gate(!mixFixerActive) side==0", gMFOff.side == zeros)

        let gActive = AudioEngine.gatedMixFixerRTGains(
            mid: nonZeroMid, side: nonZeroSide,
            bypassed: false, isMusicPresetActive: true, userWantsEQ: true, mixFixerActive: true
        )
        expect("S3-01 gate(active) mid passes", gActive.mid == nonZeroMid)
        expect("S3-01 gate(active) side passes", gActive.side == nonZeroSide)

        // 2. Non-vacuous end-to-end AudioEngine test seam: AudioEngine itself owns & publishes to MidSideEQRT.
        let audio = AudioEngine()
        let rt = MidSideEQRT(sampleRate: 48000)
        audio.activePreset = .natural
        audio.installTestPipelineForTesting(midSideEQ: rt, sampleRate: 48000, userWantsEQ: true)
        audio.setMixFixerHeadroom(active: true, scale: 1.0)
        audio.setMixFixerMidSideGains(mid: nonZeroMid, side: nonZeroSide, notify: false)

        // Non-vacuous pre-bypass assertions: AudioEngine is genuinely driving non-zero RT gains + UI curves.
        let preGated = audio.effectiveRTMixFixerGains
        expect("S3-01/M6 pre-bypass effectiveRTMixFixerGains non-zero",
               preGated.mid == nonZeroMid && preGated.side == nonZeroSide)
        let preResolvedBands = audio.resolvedPreset.bands.count
        expect("S3-01/M6 pre-bypass resolvedPreset includes Mix-Fixer Mid bands", preResolvedBands >= 18,
               "bands=\(preResolvedBands)")
        expect("S3-01/M6 pre-bypass resolvedSidePreset != nil", audio.resolvedSidePreset != nil)

        var warmup = makeStereoSignal(frames: 4096, sampleRate: 48000, amp: 0.3, freqL: 330, freqR: 510)
        let warmupOrig = warmup
        warmup.withUnsafeMutableBufferPointer { ptr in
            rt.processInterleaved(ptr.baseAddress!, frames: 4096, channels: 2)
        }
        var activeMaxDiff: Float = 0
        for i in warmup.indices {
            activeMaxDiff = max(activeMaxDiff, abs(warmup[i] - warmupOrig[i]))
        }
        expect("S3-01/M6 AudioEngine-published RT stage modifies audio", activeMaxDiff > 0.02, "maxDiff=\(activeMaxDiff)")
        expect("S3-01/M6 RT not settled at identity while active", !rt.isSettledIdentity)

        var stateChanges = 0
        audio.onStateChange = { stateChanges += 1 }

        // Flip global Bypass ON while Mix-Fixer remains ON — AudioEngine itself publishes zero gains to `rt`!
        audio.bypassed = true
        expect("S3-01/M6 bypassed.didSet fires onStateChange", stateChanges == 1, "stateChanges=\(stateChanges)")
        expect("S3-01 Mix-Fixer still ON during bypass", audio.mixFixerActive == true)
        expect("S3-01/M6 bypassed.didSet invalidates resolvedPreset Mid bands",
               audio.resolvedPreset.bands.count < preResolvedBands,
               "after=\(audio.resolvedPreset.bands.count), before=\(preResolvedBands)")
        expect("S3-01/M6 bypassed.didSet clears resolvedSidePreset", audio.resolvedSidePreset == nil)

        let postGated = audio.effectiveRTMixFixerGains
        expect("S3-01 AudioEngine.effectiveRTMixFixerGains zeroed on bypass",
               postGated.mid == zeros && postGated.side == zeros)

        // Drain 50 ms (> 30 ms crossfade) WITHOUT manually calling rt.publish — AudioEngine drove it.
        var settle = makeStereoSignal(frames: 2400, sampleRate: 48000, amp: 0.25, freqL: 440, freqR: 660)
        settle.withUnsafeMutableBufferPointer { ptr in
            rt.processInterleaved(ptr.baseAddress!, frames: 2400, channels: 2)
        }
        expect("S3-01/M6 AudioEngine drove its own MidSideEQRT to settled identity", rt.isSettledIdentity)

        // Verify exact bit-for-bit 0.0 passthrough (including 1-ULP edge pairs L=1.0, R=1e-7).
        var testBuf = makeStereoSignal(frames: 2048, sampleRate: 48000, amp: 0.4, freqL: 220, freqR: 880)
        testBuf[0] = 1.0
        testBuf[1] = 1e-7
        testBuf[2] = -0.9999999
        testBuf[3] = 3.1415927e-6
        let origBuf = testBuf
        testBuf.withUnsafeMutableBufferPointer { ptr in
            rt.processInterleaved(ptr.baseAddress!, frames: 2048, channels: 2)
        }
        var maxBypassDiff: Float = 0
        var bitExact = true
        for i in testBuf.indices {
            maxBypassDiff = max(maxBypassDiff, abs(testBuf[i] - origBuf[i]))
            if testBuf[i].bitPattern != origBuf[i].bitPattern { bitExact = false }
        }
        expect("S3-01 bit-exact passthrough maxDiff == 0.0", maxBypassDiff == 0.0 && bitExact, "maxDiff=\(maxBypassDiff)")
        print(String(format: "  [S3-01/M6 receipts] activeMaxDiff=%.5f, bypassMaxDiff=%.9f (bitExact=%@, stateChanges=%d)",
                     activeMaxDiff, maxBypassDiff, bitExact ? "true" : "false", stateChanges))
    }

    // MARK: - H1 + Fork 1 Option A: Offline AVAudioEngine Live Bypass-Deferral (0 Clips & 0 Phase-Step Pop)

    static func testH1_OfflineAVAudioEngineBypassTransitions() async {
        print("--- [H1 / Fork 1A] Offline AVAudioEngine .flat & bypassed transitions (0 clips, 0 phase-step pop) ---")

        final class OfflineToneState: @unchecked Sendable {
            let midSideStorage: UnsafeMutablePointer<MidSideEQRT.Storage>
            let sampleRate: Double
            let freqHz: Double
            let amp: Double
            let sideOnly: Bool
            var sampleIndex: Int64 = 0
            var scratch: [Float]
            init(storage: UnsafeMutablePointer<MidSideEQRT.Storage>, sr: Double, freqHz: Double, amp: Double, sideOnly: Bool) {
                self.midSideStorage = storage
                self.sampleRate = sr
                self.freqHz = freqHz
                self.amp = amp
                self.sideOnly = sideOnly
                self.scratch = [Float](repeating: 0, count: 1024 * 2)
            }
        }

        func runTransitionCase(
            label: String,
            freqHz: Double,
            midGains: [Float],
            sideGains: [Float],
            sideOnlyTone: Bool,
            trigger: @MainActor (AudioEngine) -> Void
        ) async {
            let sr = 48000.0
            let blockFrames: AVAudioFrameCount = 256
            let amp = pow(10.0, -0.5 / 20.0) // -0.5 dBFS
            let naturalSlope = Float(amp * 2.0 * Double.pi * freqHz / sr)

            let avEngine = AVAudioEngine()
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2) else {
                expect("H1[\(label)] format", false)
                return
            }
            let rt = MidSideEQRT(sampleRate: sr)
            let state = OfflineToneState(storage: rt.rawStorage, sr: sr, freqHz: freqHz, amp: amp, sideOnly: sideOnlyTone)

            let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
                let frames = Int(frameCount)
                let w = 2.0 * Double.pi * state.freqHz / state.sampleRate
                for f in 0..<frames {
                    let s = Float(state.amp * sin(w * Double(state.sampleIndex)))
                    state.scratch[2 * f] = s
                    state.scratch[2 * f + 1] = state.sideOnly ? -s : s
                    state.sampleIndex += 1
                }
                state.scratch.withUnsafeMutableBufferPointer { ptr in
                    MidSideEQRT.rtProcessInterleaved(
                        storage: state.midSideStorage,
                        interleaved: ptr.baseAddress!,
                        frames: frames,
                        channels: 2
                    )
                }
                let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
                for ch in 0..<min(2, abl.count) {
                    guard let dst = abl[ch].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    for f in 0..<frames {
                        dst[f] = state.scratch[2 * f + ch]
                    }
                }
                return noErr
            }

            let eqNode = AVAudioUnitEQ(numberOfBands: AudioEngine.maxBands)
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

            AudioUnitSetParameter(lim.audioUnit, kLimiterParam_AttackTime, kAudioUnitScope_Global, 0, 0.007, 0)
            AudioUnitSetParameter(lim.audioUnit, kLimiterParam_DecayTime, kAudioUnitScope_Global, 0, 0.080, 0)
            AudioUnitSetParameter(lim.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, 0.0, 0)

            avEngine.connect(source, to: eqNode, format: format)
            avEngine.connect(eqNode, to: lim, format: format)
            avEngine.connect(lim, to: ceilingMixer, format: format)
            avEngine.connect(ceilingMixer, to: avEngine.mainMixerNode, format: format)

            do {
                try avEngine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: blockFrames)
                try avEngine.start()
            } catch {
                expect("H1[\(label)] AVAudioEngine offline start", false, error.localizedDescription)
                return
            }
            defer { avEngine.stop() }

            let audio = AudioEngine()
            audio.activePreset = .natural
            audio.installTestPipelineForTesting(
                midSideEQ: rt,
                eqNode: eqNode,
                limiter: lim,
                ceilingNode: ceilingMixer,
                sampleRate: sr,
                userWantsEQ: true
            )
            audio.setMixFixerHeadroom(active: true, scale: 1.0)
            audio.setMixFixerMidSideGains(mid: midGains, side: sideGains, notify: false)

            guard let pcmBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames) else {
                expect("H1[\(label)] pcmBuf alloc", false)
                return
            }

            // Warm up 60 ms (~12 blocks) so MidSideEQRT & AUNBandEQ reach steady state.
            for _ in 0..<12 {
                _ = try? avEngine.renderOffline(blockFrames, to: pcmBuf)
            }

            // Trigger live transition (.flat or bypassed = true).
            trigger(audio)
            expect("H1[\(label)] eqNode.bypass deferred at t=0", eqNode.bypass == false)
            expect("H1[\(label)] limiter.bypass stays false (Fork 1A)", lim.bypass == false)
            expect("H1[\(label)] bypassDeferTask active at t=0", audio.isBypassDeferPendingForTesting)

            // Render 96 ms across 18 blocks while advancing real wall-clock ~5 ms per block so
            // AudioEngine's @MainActor bypassDeferTask polls atomic settledState and completes live.
            var maxAbs: Float = 0
            var clippedFrames = 0
            var maxStep: Float = 0
            var prevL: Float = 0
            var prevR: Float = 0
            var hasPrev = false

            for _ in 0..<18 {
                let status = try? avEngine.renderOffline(blockFrames, to: pcmBuf)
                guard status == .success, let chData = pcmBuf.floatChannelData else { continue }
                let n = Int(pcmBuf.frameLength)
                for f in 0..<n {
                    let l = chData[0][f]
                    let r = chData[1][f]
                    let a = max(abs(l), abs(r))
                    maxAbs = max(maxAbs, a)
                    if a > 1.0 { clippedFrames += 1 }
                    if hasPrev {
                        maxStep = max(maxStep, max(abs(l - prevL), abs(r - prevR)))
                    }
                    prevL = l
                    prevR = r
                    hasPrev = true
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }

            expect("H1[\(label)] 0 clipped samples (maxAbs <= 1.0)", clippedFrames == 0 && maxAbs <= 1.0,
                   String(format: "clipped=%d, maxAbs=%.5f", clippedFrames, maxAbs))
            // Natural sine slope at 6.5 kHz (-0.5 dBFS) is ~0.803; a phase-step pop jumps to ~1.55.
            let stepLimit = max(naturalSlope * 1.15, 0.05)
            expect("H1[\(label)] 0 phase-step pop (maxStep <= 1.15x natural slope)", maxStep <= stepLimit,
                   String(format: "maxStep=%.5f, limit=%.5f (natural=%.5f)", maxStep, stepLimit, naturalSlope))
            expect("H1[\(label)] eqNode.bypass settled to true", eqNode.bypass == true)
            expect("H1[\(label)] limiter.bypass kept false (Fork 1A)", lim.bypass == false)
            expectClose("H1[\(label)] ceilingNode.outputVolume restored to 1.0", Double(ceilingMixer.outputVolume), 1.0, tol: 1e-4)
            expect("H1[\(label)] MidSideEQRT settled at identity", rt.isSettledIdentity)
            expect("H1[\(label)] bypassDeferTask cleared", !audio.isBypassDeferPendingForTesting)
            print(String(format: "  [H1 %@] maxAbs=%.5f (clips=%d), maxStep=%.5f (nat=%.5f), eqBypass=%@, limBypass=%@",
                         label, maxAbs, clippedFrames, maxStep, naturalSlope,
                         eqNode.bypass ? "true" : "false", lim.bypass ? "true" : "false"))

            // Verify cancellation: re-engage active EQ and make sure bypassDeferTask cannot re-bypass.
            audio.activePreset = .natural
            audio.bypassed = false
            expect("H1[\(label)] re-engage clears eqNode.bypass", eqNode.bypass == false)
            expect("H1[\(label)] re-engage keeps limiter.bypass == false", lim.bypass == false)
            // Start a second fadeout then immediately cancel mid-flight.
            trigger(audio)
            expect("H1[\(label)] second fadeout armed", audio.isBypassDeferPendingForTesting)
            try? await Task.sleep(nanoseconds: 10_000_000)
            audio.activePreset = .natural
            audio.bypassed = false
            try? await Task.sleep(nanoseconds: 50_000_000)
            expect("H1[\(label)] cancelled bypassDeferTask does not flip eqNode.bypass", eqNode.bypass == false)
        }

        await runTransitionCase(
            label: "Mid+5.5dB_6.5kHz->.flat",
            freqHz: 6500.0,
            midGains: [0, 0, 0, 0, 0, 0, 5.5, 0],
            sideGains: [0, 0, 0, 0, 0, 0, 0, 0],
            sideOnlyTone: false
        ) { audio in
            audio.activePreset = .flat
        }

        await runTransitionCase(
            label: "Mid+5.5dB_6.5kHz->bypassed",
            freqHz: 6500.0,
            midGains: [0, 0, 0, 0, 0, 0, 5.5, 0],
            sideGains: [0, 0, 0, 0, 0, 0, 0, 0],
            sideOnlyTone: false
        ) { audio in
            audio.bypassed = true
        }

        await runTransitionCase(
            label: "Side+5.5dB_11kHz->.flat",
            freqHz: 11000.0,
            midGains: [0, 0, 0, 0, 0, 0, 0, 0],
            sideGains: [0, 0, 0, 0, 0, 0, 0, 5.5],
            sideOnlyTone: true
        ) { audio in
            audio.activePreset = .flat
        }
    }

    // MARK: - S3-02, M3 & M6: Lock-Free 3-Bank Stress, 50 Hz & 96 kHz Click Bounds, NaN/Inf Sanitization

    static func testS3_02_ConcurrentStressAndM3() {
        print("--- [S3-02 / M3 / M6] 200 Hz stress (tightened click bound), 50 Hz / 96 kHz & NaN/Inf sanitization ---")
        let sr = 48000.0
        let rt = MidSideEQRT(sampleRate: sr)

        let finalMid: [Float]  = [-3.5, -2.4, 1.1, -0.8, 1.8, -1.5, 3.2, 4.1]
        let finalSide: [Float] = [1.2, -4.8, -1.4, 0.9, -2.2, 2.8, 4.4, -3.0]

        let writerDone = DispatchSemaphore(value: 0)
        let startBarrier = DispatchSemaphore(value: 0)

        final class WriterBox: @unchecked Sendable {
            let rt: MidSideEQRT
            let finalMid: [Float]
            let finalSide: [Float]
            var writesCompleted = 0
            init(_ rt: MidSideEQRT, _ fm: [Float], _ fs: [Float]) {
                self.rt = rt; self.finalMid = fm; self.finalSide = fs
            }
        }
        let box = WriterBox(rt, finalMid, finalSide)

        DispatchQueue.global(qos: .userInteractive).async {
            var seed: UInt64 = 0x5EED_C0DE_1234_5678
            func nextRand(_ lo: Float, _ hi: Float) -> Float {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let u = Float((seed >> 33) & 0x7FFF_FFFF) / Float(0x7FFF_FFFF)
                return lo + u * (hi - lo)
            }
            startBarrier.wait()
            for iter in 0..<400 {
                var m = [Float](repeating: 0, count: 8)
                var s = [Float](repeating: 0, count: 8)
                if iter % 25 == 0 {
                    m = [Float](repeating: 0, count: 8)
                    s = [Float](repeating: 0, count: 8)
                } else {
                    for b in 0..<8 {
                        let hi: Float = b < 5 ? 3.5 : 5.5
                        m[b] = nextRand(-8.0, hi)
                        s[b] = nextRand(-8.0, hi)
                    }
                }
                box.rt.publish(midGains: m, sideGains: s, sampleRate: sr)
                box.writesCompleted += 1
                usleep(5000)
            }
            box.rt.publish(midGains: box.finalMid, sideGains: box.finalSide, sampleRate: sr)
            box.writesCompleted += 1
            writerDone.signal()
        }

        let blockFrames = 256
        let amp: Double = 0.20
        let wL = 2.0 * Double.pi * 440.0 / sr
        let wR = 2.0 * Double.pi * 660.0 / sr
        var block = [Float](repeating: 0, count: blockFrames * 2)

        var sampleIndex: Int64 = 0
        var nonFiniteCount = 0
        var maxStepL: Float = 0
        var maxStepR: Float = 0
        var prevL: Float = 0
        var prevR: Float = 0
        var hasPrev = false
        var maxAbsOut: Float = 0

        startBarrier.signal()
        let tStart = CFAbsoluteTimeGetCurrent()
        while true {
            for f in 0..<blockFrames {
                let t = Double(sampleIndex)
                block[2 * f] = Float(amp * sin(wL * t))
                block[2 * f + 1] = Float(amp * sin(wR * t))
                sampleIndex += 1
            }
            block.withUnsafeMutableBufferPointer { ptr in
                rt.processInterleaved(ptr.baseAddress!, frames: blockFrames, channels: 2)
            }
            for f in 0..<blockFrames {
                let l = block[2 * f]
                let r = block[2 * f + 1]
                if !l.isFinite || !r.isFinite {
                    nonFiniteCount += 1
                } else {
                    maxAbsOut = max(maxAbsOut, max(abs(l), abs(r)))
                    if hasPrev {
                        maxStepL = max(maxStepL, abs(l - prevL))
                        maxStepR = max(maxStepR, abs(r - prevR))
                    }
                    prevL = l
                    prevR = r
                    hasPrev = true
                }
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - tStart
            if elapsed >= 2.15 && writerDone.wait(timeout: .now()) == .success {
                break
            }
            usleep(2000)
        }

        var drain = [Float](repeating: 0, count: 5760 * 2)
        drain.withUnsafeMutableBufferPointer { ptr in
            rt.processInterleaved(ptr.baseAddress!, frames: 5760, channels: 2)
        }
        for v in drain where !v.isFinite { nonFiniteCount += 1 }

        expect("S3-02 200Hz writer completed all 401 publishes", box.writesCompleted == 401, "writes=\(box.writesCompleted)")
        expect("S3-02 zero NaN/Inf across concurrent 200Hz stress", nonFiniteCount == 0, "nonFinite=\(nonFiniteCount)")
        let maxStep = max(maxStepL, maxStepR)
        // Tightened M6 bound: natural 660 Hz slope is 0.0173; boosted peak slope <= ~0.036.
        expect("S3-02/M6 tightened zero step clicks (max |y[n]-y[n-1]| < 0.045)", maxStep < 0.045,
               String(format: "maxStep=%.5f, maxAbs=%.4f", maxStep, maxAbsOut))

        // Steady-state impulse response verification
        var silence = [Float](repeating: 0, count: 4096 * 2)
        silence.withUnsafeMutableBufferPointer { ptr in
            rt.processInterleaved(ptr.baseAddress!, frames: 4096, channels: 2)
        }
        let impLen = 8192
        var impM = [Float](repeating: 0, count: impLen * 2)
        impM[0] = 1.0; impM[1] = 1.0
        impM.withUnsafeMutableBufferPointer { ptr in
            rt.processInterleaved(ptr.baseAddress!, frames: impLen, channels: 2)
        }
        let irMid = (0..<impLen).map { Double(0.5 * (impM[2 * $0] + impM[2 * $0 + 1])) }

        silence = [Float](repeating: 0, count: 4096 * 2)
        silence.withUnsafeMutableBufferPointer { ptr in
            rt.processInterleaved(ptr.baseAddress!, frames: 4096, channels: 2)
        }
        var impS = [Float](repeating: 0, count: impLen * 2)
        impS[0] = 1.0; impS[1] = -1.0
        impS.withUnsafeMutableBufferPointer { ptr in
            rt.processInterleaved(ptr.baseAddress!, frames: impLen, channels: 2)
        }
        let irSide = (0..<impLen).map { Double(0.5 * (impS[2 * $0] - impS[2 * $0 + 1])) }

        let checkFreqs: [Double] = [50, 125, 280, 650, 1500, 3200, 6500, 11000]
        let expMid = FrequencyResponse.responseDB(
            bands: AudioEngine.makeMixFixerBands(gains: finalMid), globalGainDB: 0, sampleRate: sr, freqs: checkFreqs
        )
        let expSide = FrequencyResponse.responseDB(
            bands: AudioEngine.makeMixFixerBands(gains: finalSide), globalGainDB: 0, sampleRate: sr, freqs: checkFreqs
        )
        var maxErrDB = 0.0
        for i in checkFreqs.indices {
            let gotM = dftMagnitudeDB(impulse: irMid, freqHz: checkFreqs[i], sampleRate: sr)
            let gotS = dftMagnitudeDB(impulse: irSide, freqHz: checkFreqs[i], sampleRate: sr)
            maxErrDB = max(maxErrDB, max(abs(gotM - expMid[i]), abs(gotS - expSide[i])))
        }
        expect("S3-02 final steady-state response matches last write within 0.01 dB", maxErrDB < 0.01,
               String(format: "maxErrDB=%.6f", maxErrDB))

        // M6: 50 Hz extreme low-shelf flip & 96 kHz high-shelf flip click bounds.
        for (caseLabel, caseSR, caseFreq, gA, gB, stepLimit) in [
            ("50Hz_48k", 48000.0, 50.0,
             [-8.0, 0, 0, 0, 0, 0, 0, 0] as [Float],
             [3.5, 0, 0, 0, 0, 0, 0, 0] as [Float],
             Float(0.010)),
            ("6.5kHz_96k", 96000.0, 6500.0,
             [0, 0, 0, 0, 0, 0, -8.0, -8.0] as [Float],
             [0, 0, 0, 0, 0, 0, 5.5, 5.5] as [Float],
             Float(0.32)),
        ] {
            let rtCase = MidSideEQRT(sampleRate: caseSR)
            rtCase.publish(midGains: gA, sideGains: gA, sampleRate: caseSR)
            let totalF = Int(0.12 * caseSR)
            var sig = [Float](repeating: 0, count: totalF * 2)
            let w = 2.0 * Double.pi * caseFreq / caseSR
            for f in 0..<totalF {
                let s = Float(0.25 * sin(w * Double(f)))
                sig[2 * f] = s; sig[2 * f + 1] = s
            }
            let half = totalF / 2
            sig.withUnsafeMutableBufferPointer { ptr in
                rtCase.processInterleaved(ptr.baseAddress!, frames: half, channels: 2)
                rtCase.publish(midGains: gB, sideGains: gB, sampleRate: caseSR)
                rtCase.processInterleaved(ptr.baseAddress!.advanced(by: half * 2), frames: totalF - half, channels: 2)
            }
            var caseMaxStep: Float = 0
            for f in max(1, half - 64)..<(totalF - 1) {
                caseMaxStep = max(caseMaxStep, abs(sig[2 * f] - sig[2 * (f - 1)]))
            }
            expect("S3-02/M6 \(caseLabel) click-free crossfade (maxStep < \(stepLimit))", caseMaxStep < stepLimit,
                   String(format: "maxStep=%.5f", caseMaxStep))
        }

        // M3: Single NaN / +Inf / -Inf injection must NOT latch NaN or poison history across crossfade!
        do {
            let rtNan = MidSideEQRT(sampleRate: 48000)
            let gActive: [Float] = [-4.0, 2.0, -1.5, 1.0, 2.5, -2.0, 4.5, 5.0]
            let gNext: [Float]   = [2.0, -3.0, 1.5, -2.0, -1.0, 3.0, -3.5, 4.0]
            rtNan.publish(midGains: gActive, sideGains: gActive, sampleRate: 48000)

            var buf1 = makeStereoSignal(frames: 4096, sampleRate: 48000, amp: 0.25, freqL: 440, freqR: 660)
            // Inject NaN, +Inf, -Inf within the final 512 frames (directly inside history priming window!).
            buf1[2 * 3800] = Float.nan
            buf1[2 * 3801 + 1] = Float.infinity
            buf1[2 * 3802] = -Float.infinity
            buf1.withUnsafeMutableBufferPointer { ptr in
                rtNan.processInterleaved(ptr.baseAddress!, frames: 4096, channels: 2)
            }
            let bad1 = buf1.filter { !$0.isFinite }.count
            expect("M3 active NaN/Inf injection produces 0 non-finite outputs", bad1 == 0, "bad=\(bad1)")

            // Immediately trigger a crossfade while the injected frames are inside the 512-sample history ring.
            rtNan.publish(midGains: gNext, sideGains: gNext, sampleRate: 48000)
            var buf2 = makeStereoSignal(frames: 4096, sampleRate: 48000, amp: 0.25, freqL: 330, freqR: 550)
            buf2.withUnsafeMutableBufferPointer { ptr in
                rtNan.processInterleaved(ptr.baseAddress!, frames: 4096, channels: 2)
            }
            let bad2 = buf2.filter { !$0.isFinite }.count
            expect("M3 subsequent bank crossfade has 0 history re-poisoned NaNs", bad2 == 0, "bad=\(bad2)")

            // Identity fast-path NaN sanitization + history protection
            let rtId = MidSideEQRT(sampleRate: 48000)
            var bufId = makeStereoSignal(frames: 1024, sampleRate: 48000, amp: 0.2, freqL: 220, freqR: 440)
            bufId[2 * 900] = Float.nan
            bufId[2 * 901 + 1] = Float.infinity
            bufId.withUnsafeMutableBufferPointer { ptr in
                rtId.processInterleaved(ptr.baseAddress!, frames: 1024, channels: 2)
            }
            expect("M3 identity fast-path sanitizes NaN/Inf to 0.0",
                   bufId[2 * 900] == 0.0 && bufId[2 * 901 + 1] == 0.0)
            rtId.publish(midGains: gActive, sideGains: gActive, sampleRate: 48000)
            var bufPost = makeStereoSignal(frames: 2048, sampleRate: 48000, amp: 0.2, freqL: 220, freqR: 440)
            bufPost.withUnsafeMutableBufferPointer { ptr in
                rtId.processInterleaved(ptr.baseAddress!, frames: 2048, channels: 2)
            }
            expect("M3 identity->active transition after NaN has 0 non-finite outputs",
                   bufPost.allSatisfy(\.isFinite))
        }

        print(String(format: "  [S3-02/M3 receipts] writes=%d, frames=%lld, nonFinite=%d, maxStep=%.5f, steadyStateMaxErr=%.6f dB",
                     box.writesCompleted, sampleIndex, nonFiniteCount, maxStep, maxErrDB))
    }

    // MARK: - S3-03, H2, H4 & L2: Silence-Gap Reset, .flushing Guard Fix, Lifecycle Reset & Track-Key Return

    static func testS3_03_H2_H4_L2() {
        print("--- [S3-03 / H2 / H4 / L2] Silence-gap reset, .flushing guard, lifecycle resets & trackKey return ---")
        let sr = 48000.0
        let srInt = Int(sr)
        guard let ext = MixFixerFeatureExtractor() else {
            expect("S3-03 MixFixerFeatureExtractor init", false)
            return
        }
        let songAPred: [Float] = [-3.2, -1.8, 0.9, -0.5, 1.2, 2.4, 3.6, 4.1,  1.0, -2.6, 0.4, -0.8, 1.5, -1.2, 2.8, -2.0]
        let songBPred: [Float] = [1.5, 0.8, -1.2, 0.6, -0.9, -2.1, -1.5, -0.8,  -0.5, 1.2, -0.4, 0.7, -1.1, 0.9, -1.4, 1.0]

        // M6: Exact -60.0 dBFS RMS calibration (`makeStereoSignal` has unit-amp RMS = sqrt(0.405/2) = 0.45).
        let ampMinus60dBFS: Float = 0.0022222

        func makeIsolatedEngine(preset: EQPreset = .natural, deviceUID: String = "dev-xm5") -> (AudioEngine, MixFixerEngine) {
            let audio = AudioEngine()
            audio.activePreset = preset
            audio.simulateResumeForTesting(deviceUID: deviceUID, sampleRate: sr)
            let mf = MixFixerEngine(audio: audio, telemetry: nil, startTimer: false, autoLoadModel: false)
            mf.enabled = true
            return (audio, mf)
        }

        func lockOnSongA(deviceUID: String = "dev-xm5") -> (AudioEngine, MixFixerEngine, StereoAnalysisRingBuffer, Int) {
            let (audio, mf) = makeIsolatedEngine(preset: .natural, deviceUID: deviceUID)
            let ring = StereoAnalysisRingBuffer(capacityFrames: srInt * 5)
            let songAChunk = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.25, freqL: 220, freqR: 330)
            var calls = 0
            for _ in 0..<18 {
                writeStereoChunk(ring: ring, buf: songAChunk, frames: srInt)
                mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in
                    calls += 1
                    return songAPred
                }
                if mf.lockState == .locked { break }
            }
            return (audio, mf, ring, calls)
        }

        // Verify -60 dBFS helper RMS matches label within 0.2 dB (M6).
        do {
            let probe = makeStereoSignal(frames: srInt, sampleRate: sr, amp: ampMinus60dBFS, freqL: 100, freqR: 100)
            var sumSq = 0.0
            for v in probe { sumSq += Double(v) * Double(v) }
            let rmsDB = 20.0 * log10(sqrt(sumSq / Double(probe.count)))
            expectClose("S3-03/M6 -60 dBFS quiet chunk RMS calibration", rmsDB, -60.0, tol: 0.25)
        }

        // Subtest A: Aligned 2.0 s silence gap (-60.0 dBFS) -> Song B
        do {
            let (audio, mf, ring, callsToLock) = lockOnSongA()
            defer { mf.stopForTermination(); _ = audio }
            expect("S3-03A Song A locked", mf.lockState == .locked, "state=\(mf.lockState)")
            expect("S3-03A locked in <= 6 CoreML calls", callsToLock >= 4 && callsToLock <= 6, "calls=\(callsToLock)")
            expect("S3-03A Song A thetaRaw non-zero", mf.thetaRawSnapshot.contains { abs($0) > 1.0 })

            var lockedCalls = 0
            let songAChunk = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.25, freqL: 220, freqR: 330)
            for _ in 0..<4 {
                writeStereoChunk(ring: ring, buf: songAChunk, frames: srInt)
                mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in
                    lockedCalls += 1
                    return songAPred
                }
            }
            expect("S3-03A 0.0 Hz CoreML while locked", lockedCalls == 0, "lockedCalls=\(lockedCalls)")

            var boundaryFired = 0
            mf.onTrackBoundaryDetected = { boundaryFired += 1 }

            let silent1s = makeStereoSignal(frames: srInt, sampleRate: sr, amp: ampMinus60dBFS, freqL: 100, freqR: 100)
            writeStereoChunk(ring: ring, buf: silent1s, frames: srInt)
            mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in songAPred }
            expect("S3-03A after 1.0 s silence, sawSilenceGap still false", mf.sawSilenceGap == false)

            writeStereoChunk(ring: ring, buf: silent1s, frames: srInt)
            mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in songAPred }
            expect("S3-03A after 2.0 s silence, sawSilenceGap == true", mf.sawSilenceGap == true)
            expect("S3-03A after 2.0 s silence, thetaRaw cleared", mf.thetaRawSnapshot == MixFixerEngine.zeroGains16)

            let songBChunk = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.25, freqL: 523, freqR: 784)
            var resumeCalls = 0
            writeStereoChunk(ring: ring, buf: songBChunk, frames: srInt)
            mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in
                resumeCalls += 1
                return songBPred
            }
            expect("S3-03A Song B resume resets to .flushing", mf.lockState == .flushing, "state=\(mf.lockState)")
            expect("S3-03A thetaRaw == 0 after reset", mf.thetaRawSnapshot == MixFixerEngine.zeroGains16)
            expect("S3-03A currentGainsDB == 0 after reset", mf.currentGainsDB == MixFixerEngine.zeroGains16)
            expect("S3-03A lockProgressWindows == 0 after reset", mf.lockProgressWindows == 0)
            expect("S3-03A onTrackBoundaryDetected fired", boundaryFired == 1, "count=\(boundaryFired)")
            expect("S3-03A zero wasted CoreML inference on resume tick", resumeCalls == 0, "resumeCalls=\(resumeCalls)")
        }

        // Subtest B: Unaligned 2.0 s silence gap (t = 0.4 s .. 2.4 s across 1 Hz ticks) -> Song B
        do {
            let (audio, mf, ring, _) = lockOnSongA()
            defer { mf.stopForTermination(); _ = audio }
            var boundaryFired = 0
            mf.onTrackBoundaryDetected = { boundaryFired += 1 }

            let f04 = Int(0.4 * sr)
            let f06 = srInt - f04
            let songA04 = makeStereoSignal(frames: f04, sampleRate: sr, amp: 0.25, freqL: 220, freqR: 330)
            let sil06   = makeStereoSignal(frames: f06, sampleRate: sr, amp: ampMinus60dBFS, freqL: 100, freqR: 100)
            let sil10   = makeStereoSignal(frames: srInt, sampleRate: sr, amp: ampMinus60dBFS, freqL: 100, freqR: 100)
            let sil04   = makeStereoSignal(frames: f04, sampleRate: sr, amp: ampMinus60dBFS, freqL: 100, freqR: 100)
            let songB06 = makeStereoSignal(frames: f06, sampleRate: sr, amp: 0.25, freqL: 523, freqR: 784)

            writeStereoChunk(ring: ring, buf: songA04, frames: f04)
            writeStereoChunk(ring: ring, buf: sil06, frames: f06)
            mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in songAPred }

            writeStereoChunk(ring: ring, buf: sil10, frames: srInt)
            mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in songAPred }
            expect("S3-03B unaligned 2.0 s gap sets sawSilenceGap by tick 2", mf.sawSilenceGap == true)

            writeStereoChunk(ring: ring, buf: sil04, frames: f04)
            writeStereoChunk(ring: ring, buf: songB06, frames: f06)
            mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in songBPred }
            expect("S3-03B unaligned gap resets to .flushing", mf.lockState == .flushing)
            expect("S3-03B unaligned gap thetaRaw == 0", mf.thetaRawSnapshot == MixFixerEngine.zeroGains16)
            expect("S3-03B unaligned gap boundary callback fired", boundaryFired == 1)
        }

        // Subtest C: Brief 1.0 s mid-song pause preserves Song A and restores locked gains
        do {
            let (audio, mf, ring, _) = lockOnSongA()
            defer { mf.stopForTermination(); _ = audio }
            let savedTheta = mf.thetaRawSnapshot
            let sil10 = makeStereoSignal(frames: srInt, sampleRate: sr, amp: ampMinus60dBFS, freqL: 100, freqR: 100)
            writeStereoChunk(ring: ring, buf: sil10, frames: srInt)
            mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in songAPred }
            expect("S3-03C brief 1.0 s pause keeps sawSilenceGap == false", mf.sawSilenceGap == false)
            expect("S3-03C brief 1.0 s pause preserves thetaRaw", mf.thetaRawSnapshot == savedTheta)

            let songA10 = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.25, freqL: 220, freqR: 330)
            writeStereoChunk(ring: ring, buf: songA10, frames: srInt)
            mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in songAPred }
            expect("S3-03C brief pause stays .locked on resume", mf.lockState == .locked)
            expect("S3-03C brief pause clears isSilentHold on resume", mf.isSilentHold == false)
            expect("S3-03C brief pause restores non-zero locked gains", mf.currentGainsDB.contains { abs($0) > 1.0 })
        }

        // Subtest D: Gapless Spotify transition via NowPlaying trackKey fast-path
        do {
            let (audio, mf, _, _) = lockOnSongA()
            defer { mf.stopForTermination(); _ = audio }
            mf.notifyTrackChanged(trackKey: "Artist B|Song B")
            expect("S3-03D gapless Spotify trackKey resets locked track to .flushing", mf.lockState == .flushing)
            expect("S3-03D gapless Spotify trackKey clears thetaRaw", mf.thetaRawSnapshot == MixFixerEngine.zeroGains16)
        }

        // H2 Regression: Starting in .flushing (activeWindows == 0), feeding >= 1.5 s silence then music
        // must execute 0 CoreML calls before 3.25 s of real music and 0 spurious onTrackBoundaryDetected callbacks!
        do {
            let (audio, mf) = makeIsolatedEngine()
            defer { mf.stopForTermination(); _ = audio }
            let ring = StereoAnalysisRingBuffer(capacityFrames: srInt * 6)
            var boundaryCallbacks = 0
            mf.onTrackBoundaryDetected = { boundaryCallbacks += 1 }

            let sil1s = makeStereoSignal(frames: srInt, sampleRate: sr, amp: ampMinus60dBFS, freqL: 100, freqR: 100)
            var callsDuringSilence = 0
            for _ in 0..<3 {
                writeStereoChunk(ring: ring, buf: sil1s, frames: srInt)
                mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in
                    callsDuringSilence += 1
                    return songAPred
                }
            }
            expect("H2 after 3.0 s startup silence, sawSilenceGap == true", mf.sawSilenceGap == true)
            expect("H2 0 CoreML calls during startup silence", callsDuringSilence == 0)

            // Resume with 0.25 s music first (the exact H2 failure window: 3.0 s dead silence + 0.25 s music!).
            let f025 = Int(0.25 * sr)
            let music025 = makeStereoSignal(frames: f025, sampleRate: sr, amp: 0.25, freqL: 330, freqR: 495)
            let music1s  = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.25, freqL: 330, freqR: 495)
            var callsBefore325 = 0

            // t = 0.25 s music
            writeStereoChunk(ring: ring, buf: music025, frames: f025)
            mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in
                callsBefore325 += 1
                return songAPred
            }
            // t = 1.25 s, 2.25 s, 3.00 s music (all < 3.25 s)
            for durFrames in [srInt, srInt, Int(0.75 * sr)] {
                let chunk = makeStereoSignal(frames: durFrames, sampleRate: sr, amp: 0.25, freqL: 330, freqR: 495)
                writeStereoChunk(ring: ring, buf: chunk, frames: durFrames)
                mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in
                    callsBefore325 += 1
                    return songAPred
                }
            }
            expect("H2 0 CoreML calls before 3.25 s of music after .flushing silence", callsBefore325 == 0,
                   "callsBefore325=\(callsBefore325)")
            expect("H2 0 spurious onTrackBoundaryDetected callbacks when already .flushing", boundaryCallbacks == 0,
                   "boundaryCallbacks=\(boundaryCallbacks)")

            // Push past 3.25 s of music -> Window 1 fires on pure music!
            var callsAfter325 = 0
            writeStereoChunk(ring: ring, buf: music1s, frames: srInt)
            mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in
                callsAfter325 += 1
                return songAPred
            }
            expect("H2 CoreML Window 1 fires once >= 3.25 s of pure music accumulates", callsAfter325 == 1,
                   "callsAfter325=\(callsAfter325)")
            expect("H2 still 0 spurious boundary callbacks", boundaryCallbacks == 0)
        }

        // H4 + Fork 2 Option A Regression: EQ Off/On, device change, sleep/wake reset stale gains & LUFS;
        // < 1.5 s same-device hardware rebuild preserves locked thetaRaw; stepForTesting handles fresh rings.
        do {
            // 1. User disables EQ -> immediate reset
            let (audio1, mf1, _, _) = lockOnSongA()
            defer { mf1.stopForTermination(); _ = audio1 }
            expect("H4 pre-stop trackLUFSOffsetDB non-zero", abs(audio1.trackLUFSOffsetDB) > 0.1)
            audio1.simulateStopForTesting(reason: .userDisabled)
            expect("H4 EQ Off resets lockState to .flushing", mf1.lockState == .flushing)
            expect("H4 EQ Off zeroes thetaRaw", mf1.thetaRawSnapshot == MixFixerEngine.zeroGains16)
            expect("H4 EQ Off zeroes currentGainsDB", mf1.currentGainsDB == MixFixerEngine.zeroGains16)
            expect("H4 EQ Off zeroes AudioEngine.mixFixerMid/Side",
                   audio1.mixFixerMidGains == MixFixerEngine.zeroGains && audio1.mixFixerSideGains == MixFixerEngine.zeroGains)
            expectClose("H4 EQ Off resets trackLUFSOffsetDB == 0.0", audio1.trackLUFSOffsetDB, 0.0, tol: 1e-6)

            // 2. Device switch -> immediate reset
            let (audio2, mf2, _, _) = lockOnSongA()
            defer { mf2.stopForTermination(); _ = audio2 }
            audio2.simulateStopForTesting(reason: .deviceChanged)
            expect("H4 device change resets lockState & LUFS",
                   mf2.lockState == .flushing && mf2.thetaRawSnapshot == MixFixerEngine.zeroGains16 && abs(audio2.trackLUFSOffsetDB) < 1e-6)

            // 3. System sleep -> immediate reset
            let (audio3, mf3, _, _) = lockOnSongA()
            defer { mf3.stopForTermination(); _ = audio3 }
            audio3.simulateStopForTesting(reason: .systemSleep)
            expect("H4 system sleep resets lockState & LUFS",
                   mf3.lockState == .flushing && mf3.thetaRawSnapshot == MixFixerEngine.zeroGains16 && abs(audio3.trackLUFSOffsetDB) < 1e-6)

            // 4. < 1.5 s same-device hardware rebuild preserves locked thetaRaw AND stepForTesting re-anchors fresh ring
            let (audio4, mf4, _, _) = lockOnSongA(deviceUID: "dev-xm5")
            defer { mf4.stopForTermination(); _ = audio4 }
            let savedTheta = mf4.thetaRawSnapshot
            audio4.simulateStopForTesting(reason: .hardwareReconfiguration, deviceUID: "dev-xm5")
            let tStop = audio4.lastStopTimestamp ?? CFAbsoluteTimeGetCurrent()
            expect("H4/Fork2A transient reconfig preserves .locked before resume", mf4.lockState == .locked && mf4.thetaRawSnapshot == savedTheta)

            audio4.simulateResumeForTesting(deviceUID: "dev-xm5", sampleRate: sr)
            let ring2 = StereoAnalysisRingBuffer(capacityFrames: srInt * 5)
            let songAChunk = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.25, freqL: 220, freqR: 330)
            writeStereoChunk(ring: ring2, buf: songAChunk, frames: srInt)
            mf4.stepForTesting(ring: ring2, sampleRate: sr, extractor: ext, now: tStop + 0.15) { _, _ in songAPred }
            expect("H4/Fork2A < 1.5 s same-device rebuild preserves locked thetaRaw",
                   mf4.lockState == .locked && mf4.thetaRawSnapshot == savedTheta)

            // Now feed spectrally distant Song W (12 s) into fresh ring2 -> stepForTesting re-anchored frame counters
            // so novelty detects Song W and triggers CoreML (never stalls!).
            var songWChunk = [Float](repeating: 0, count: srInt * 2)
            let wHi1 = 2.0 * Double.pi * 6800.0 / sr
            let wHi2 = 2.0 * Double.pi * 10200.0 / sr
            for f in 0..<srInt {
                let v = Float(0.25 * (0.6 * sin(wHi1 * Double(f)) + 0.4 * cos(wHi2 * Double(f))))
                songWChunk[2 * f] = v; songWChunk[2 * f + 1] = v * 0.85
            }
            var songWCalls = 0
            for k in 0..<12 {
                writeStereoChunk(ring: ring2, buf: songWChunk, frames: srInt)
                mf4.stepForTesting(ring: ring2, sampleRate: sr, extractor: ext, now: tStop + 1.0 + Double(k)) { _, _ in
                    songWCalls += 1
                    return songBPred
                }
            }
            expect("H4 stepForTesting fresh ring re-anchors & detects distant Song W (calls > 0)",
                   songWCalls > 0, "songWCalls=\(songWCalls)")

            // 5. >= 1.5 s hardware rebuild resets stale lock
            let (audio5, mf5, _, _) = lockOnSongA(deviceUID: "dev-xm5")
            defer { mf5.stopForTermination(); _ = audio5 }
            audio5.simulateStopForTesting(reason: .hardwareReconfiguration, deviceUID: "dev-xm5")
            let tStop5 = audio5.lastStopTimestamp ?? CFAbsoluteTimeGetCurrent()
            audio5.simulateResumeForTesting(deviceUID: "dev-xm5", sampleRate: sr)
            let ring5 = StereoAnalysisRingBuffer(capacityFrames: srInt * 5)
            writeStereoChunk(ring: ring5, buf: songAChunk, frames: srInt)
            mf5.stepForTesting(ring: ring5, sampleRate: sr, extractor: ext, now: tStop5 + 1.8) { _, _ in songAPred }
            expect("H4/Fork2A >= 1.5 s rebuild resets stale lock",
                   mf5.lockState == .flushing && mf5.thetaRawSnapshot == MixFixerEngine.zeroGains16)

            // 6. < 1.5 s rebuild onto a DIFFERENT device UID resets stale lock
            let (audio6, mf6, _, _) = lockOnSongA(deviceUID: "dev-xm5")
            defer { mf6.stopForTermination(); _ = audio6 }
            audio6.simulateStopForTesting(reason: .hardwareReconfiguration, deviceUID: "dev-xm5")
            let tStop6 = audio6.lastStopTimestamp ?? CFAbsoluteTimeGetCurrent()
            audio6.simulateResumeForTesting(deviceUID: "dev-usb-dac", sampleRate: sr)
            let ring6 = StereoAnalysisRingBuffer(capacityFrames: srInt * 5)
            writeStereoChunk(ring: ring6, buf: songAChunk, frames: srInt)
            mf6.stepForTesting(ring: ring6, sampleRate: sr, extractor: ext, now: tStop6 + 0.15) { _, _ in songAPred }
            expect("H4/Fork2A different device UID rebuild resets stale lock",
                   mf6.lockState == .flushing && mf6.thetaRawSnapshot == MixFixerEngine.zeroGains16)
        }

        // L2 Regression: Returning gaplessly to the same Spotify track after .unreadable audio-driven reset
        do {
            let (audio, mf, ring, _) = lockOnSongA()
            defer { mf.stopForTermination(); _ = audio }
            mf.notifyTrackChanged(trackKey: "Artist A|Song A")
            // Re-lock Song A under metadata key "Artist A|Song A"
            let songAChunk = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.25, freqL: 220, freqR: 330)
            for _ in 0..<16 {
                writeStereoChunk(ring: ring, buf: songAChunk, frames: srInt)
                mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in songAPred }
                if mf.lockState == .locked { break }
            }
            // Switch to unreadable browser -> 2.0 s silence gap triggers audioDriven reset (clears lastTrackKey!)
            let sil1s = makeStereoSignal(frames: srInt, sampleRate: sr, amp: ampMinus60dBFS, freqL: 100, freqR: 100)
            for _ in 0..<2 {
                writeStereoChunk(ring: ring, buf: sil1s, frames: srInt)
                mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in songAPred }
            }
            // YouTube plays and locks on songBPred
            let ytChunk = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.25, freqL: 523, freqR: 784)
            for _ in 0..<18 {
                writeStereoChunk(ring: ring, buf: ytChunk, frames: srInt)
                mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in songBPred }
                if mf.lockState == .locked { break }
            }
            expect("L2 YouTube locked before return to Spotify", mf.lockState == .locked)

            // Return gaplessly to the SAME Spotify track "Artist A|Song A"
            mf.notifyTrackChanged(trackKey: "Artist A|Song A")
            expect("L2 gapless return to same Spotify track after audio reset triggers .flushing",
                   mf.lockState == .flushing && mf.thetaRawSnapshot == MixFixerEngine.zeroGains16)
        }
    }

    // MARK: - S3-04 & M2 (Fork 3 Option A): Exact Piecewise F-14 Headroom + 2150.0 Hz & Ultrasonic Coverage

    static func testS3_04_And_M2_F14Headroom() {
        print("--- [S3-04 / M2 / Fork 3A] Exact F-14 headroom, 2150.0 Hz IEEE-754 anchor & 48/96/192 kHz ultrasonic coverage ---")
        let sr = 48000.0
        let ceil100 = AudioEngine.f14HeadroomCeiling(scale: 1.0)!
        let ceil050 = AudioEngine.f14HeadroomCeiling(scale: 0.5)!

        // M2: Exact 2150.0 Hz IEEE-754 endpoint present in f14HeadroomFreqs!
        let maxLeSplit = FrequencyResponse.f14HeadroomFreqs.filter { $0 <= 2150.0 }.max() ?? 0.0
        expect("M2 f14HeadroomFreqs includes exact 2150.0 Hz endpoint", maxLeSplit == 2150.0,
               String(format: "maxLeSplit=%.12f", maxLeSplit))
        let countKnee = FrequencyResponse.f14HeadroomFreqs.filter { $0 >= 2000.0 && $0 <= 2150.0 }.count
        expect("M2 dense [2000, 2150] Hz anchor coverage (>= 14 pts)", countKnee >= 14, "count=\(countKnee)")

        // 1. Flat baseline + F-14 scale=1.0 -> exact -(5.5 + 1.5) = -7.00 dB.
        let flatF14 = EQPreset.preampOffsetDB(forBands: [], sampleRate: sr, extraCeilingDB: ceil100)
        expectClose("S3-04 flat+F14(1.0) preamp == -7.00 dB", Double(flatF14), -7.0, tol: 0.05)

        let naiveBands = AudioEngine.makeMixFixerBands(gains: [3.5, 3.5, 3.5, 3.5, 3.5, 5.5, 5.5, 5.5])
        let naivePreamp = EQPreset.preampOffsetDB(forBands: naiveBands, sampleRate: sr)
        let overReserve = Double(flatF14 - naivePreamp)
        expect("S3-04 saves > 1.3 dB over naive overlapping 8-band sum", overReserve > 1.30 && overReserve < 1.45,
               String(format: "piecewise=%.3f dB, naive=%.3f dB, saved=+%.3f dB", flatF14, naivePreamp, overReserve))

        let lowPeakBand = [EQBand(frequency: 500, gain: 8.0, bandwidth: 1.0, filterType: .parametric)]
        let lowBasePreamp = EQPreset.preampOffsetDB(forBands: lowPeakBand, sampleRate: sr)
        let lowF14Preamp = EQPreset.preampOffsetDB(forBands: lowPeakBand, sampleRate: sr, extraCeilingDB: ceil100)
        expectClose("S3-04 <=2150 Hz peak reserves exact +3.5 dB", Double(lowBasePreamp - lowF14Preamp), 3.5, tol: 0.05)

        let natXM5 = EQPreset.natural.resolved(baseline: xm5Baseline)
        let natBasePreamp = EQPreset.preampOffsetDB(forBands: natXM5.bands, sampleRate: sr)
        let natF14Preamp = EQPreset.preampOffsetDB(forBands: natXM5.bands, sampleRate: sr, extraCeilingDB: ceil100)
        expectClose("S3-04 natXM5 (>2150 Hz peak) reserves exact +5.5 dB", Double(natBasePreamp - natF14Preamp), 5.5, tol: 0.05)

        let lowF14Half = EQPreset.preampOffsetDB(forBands: lowPeakBand, sampleRate: sr, extraCeilingDB: ceil050)
        let natF14Half = EQPreset.preampOffsetDB(forBands: natXM5.bands, sampleRate: sr, extraCeilingDB: ceil050)
        expectClose("S3-04 scale=0.5 <=2150 Hz reserves +1.75 dB", Double(lowBasePreamp - lowF14Half), 1.75, tol: 0.05)
        expectClose("S3-04 scale=0.5 >2150 Hz reserves +2.75 dB", Double(natBasePreamp - natF14Half), 2.75, tol: 0.05)

        let pureCutBands = AudioEngine.makeMixFixerBands(gains: [-8.0, -8.0, -8.0, -8.0, -8.0, -8.0, -8.0, -8.0])
        let cutScale = FrequencyResponse.requiredF14HeadroomScale(midBands: pureCutBands, sideBands: pureCutBands, sampleRate: sr)
        expectClose("S3-04 pure -8 dB cuts charge 0.0 headroom scale", Double(cutScale), 0.0, tol: 1e-6)

        // M2: Continuous-frequency sweep (incl. exact 2000..2150 Hz AND > 20 kHz ultrasonic) at 48/96/192 kHz
        let advVectors: [[Float]] = [
            [3.5, 3.5, 3.5, 3.5, 3.5, 5.5, 5.5, 5.5,  -8.0, 3.5, -8.0, 3.5, -8.0, 5.5, -8.0, 5.5],
            [0.0, 0.0, 0.0, 0.0, 3.5, 5.5, 0.0, 0.0,   0.0, 0.0, 0.0, 0.0, -4.0, 5.5, 0.0, 0.0],
            [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 5.5, 5.5,   0.0, 0.0, 0.0, 0.0, 0.0, 0.0, -8.0, 5.5],
            [0.0, 0.0, 0.0, 0.0, 3.5, 4.5, 5.5, -6.0,  0.0, 0.0, 0.0, 0.0, 3.5, -5.0, 5.5, 5.5],
        ]
        for testSR in [48000.0, 96000.0, 192000.0] {
            var denseFreqs: [Double] = []
            // 1 Hz steps across [2000, 2150] Hz + dense ultrasonic sweep up to min(sr * 0.495, 96000)
            for f in stride(from: 2000.0, through: 2150.0, by: 2.0) { denseFreqs.append(f) }
            let hiMax = min(testSR * 0.495, 96000.0)
            let steps = 400
            let la = log10(20.0), lb = log10(hiMax)
            for i in 0...steps {
                denseFreqs.append(i == steps ? hiMax : pow(10.0, la + (lb - la) * Double(i) / Double(steps)))
            }
            var worstLoExcess = -120.0
            var worstHiExcess = -120.0
            for vec in advVectors {
                let capped = FrequencyResponse.enforceF14HeadroomCap(
                    gains16: vec, bandSpecs: AudioEngine.mixFixerSlotSpecs, scale: 1.0, sampleRate: testSR
                )
                let lr = FrequencyResponse.midSideResponseDB(
                    midBands: AudioEngine.makeMixFixerBands(gains: Array(capped[0..<8])),
                    sideBands: AudioEngine.makeMixFixerBands(gains: Array(capped[8..<16])),
                    sampleRate: testSR,
                    freqs: denseFreqs
                ).worstCaseLRDB
                for i in denseFreqs.indices {
                    if denseFreqs[i] <= 2150.0 {
                        worstLoExcess = max(worstLoExcess, lr[i] - 3.5)
                    } else {
                        worstHiExcess = max(worstHiExcess, lr[i] - 5.5)
                    }
                }
            }
            expect("M2 enforceF14HeadroomCap @\(Int(testSR))Hz lo excess <= 0.05 dB", worstLoExcess <= 0.05,
                   String(format: "worstLoExcess=%+.5f dB", worstLoExcess))
            expect("M2 enforceF14HeadroomCap @\(Int(testSR))Hz hi/ultrasonic excess <= 0.05 dB", worstHiExcess <= 0.05,
                   String(format: "worstHiExcess=%+.5f dB", worstHiExcess))
        }

        // M2: EQPreset.preampOffsetDB + LoudnessCompensation(-45 dB) + F-14(1.0) on natXM5 & K-Pop/J-Pop at 48/96/192 kHz
        let kpopXM5 = EQPreset.kpop.resolved(baseline: xm5Baseline)
        for (pName, preset) in [("natXM5", natXM5), ("kpopXM5", kpopXM5)] {
            for testSR in [48000.0, 96000.0, 192000.0] {
                let loud = LoudnessCompensation.apply(
                    to: preset, volumeDB: -45.0, sampleRate: testSR,
                    trackLUFSOffsetDB: 0.0, postCeilingDB: -1.0,
                    extraHeadroomCeilingDB: ceil100
                )
                let stack = preset.bands + LoudnessCompensation.bands(lowGainDB: loud.lowGainDB, highGainDB: loud.highGainDB)
                let preamp = EQPreset.preampOffsetDB(forBands: stack, sampleRate: testSR, extraCeilingDB: ceil100)

                let hiMax = min(testSR * 0.495, 96000.0)
                let nPts = 512
                let la = log10(20.0), lb = log10(hiMax)
                let sweep = (0...nPts).map { i in i == nPts ? hiMax : pow(10.0, la + (lb - la) * Double(i) / Double(nPts)) }
                let resp = FrequencyResponse.responseDB(bands: stack, globalGainDB: preamp, sampleRate: testSR, freqs: sweep)
                var worstTotal = -120.0
                for i in sweep.indices {
                    worstTotal = max(worstTotal, resp[i] + ceil100(sweep[i]))
                }
                expect("M2 \(pName)+Loudness(-45dB)+F14 @\(Int(testSR))Hz <= -1.48 dB (preserves 1.5 dB dispersion margin)",
                       worstTotal <= -1.48,
                       String(format: "worstTotal=%+.5f dB (preamp=%.4f)", worstTotal, preamp))
            }
        }

        // Zero globalGain pumping during live Mix-Fixer updates
        let audio = AudioEngine()
        audio.activePreset = .natural
        audio.setMixFixerHeadroom(active: true, scale: 1.0)
        let gg0 = audio.resolvedPreset.globalGainDB(sampleRate: sr)
        audio.setMixFixerMidSideGains(
            mid: [-6.0, -3.5, 1.0, -1.5, 2.0, 3.0, 4.5, 4.0],
            side: [-4.0, 2.0, -2.5, 0.5, -1.0, -2.0, 3.5, -3.0],
            notify: false
        )
        let gg1 = audio.resolvedPreset.globalGainDB(sampleRate: sr)
        expectClose("S3-04 zero globalGain pumping during live M/S updates", Double(gg1 - gg0), 0.0, tol: 1e-5)
    }

    // MARK: - S3-05, H3 & M6: Contract Alignment (0 Pending Deltas) & Alternating-Target Slew Verification

    static func testS3_05_ContractAndSlew() {
        print("--- [S3-05 / H3 / M6] Vendored contract (0 pending deltas) & alternating-target slew ---")
        expectClose("S3-05 silenceDecayRMS (-52 dBFS)", Double(MixFixerEngine.silenceDecayRMS), 0.0025, tol: 1e-6)
        expectClose("S3-05 gapQuietRMS (-45 dBFS)", Double(MixFixerEngine.gapQuietRMS), 0.0056234, tol: 1e-6)
        expectClose("S3-05 gapResumeRMS (-38 dBFS)", Double(MixFixerEngine.gapResumeRMS), 0.0125893, tol: 1e-6)
        expectClose("S3-05 activeIntroRMS (-36 dBFS)", Double(MixFixerEngine.activeIntroRMS), 0.0158489, tol: 1e-6)
        expectClose("S3-05 convergeHopSeconds == 1.85 s", MixFixerEngine.convergeHopSeconds, 1.85, tol: 1e-9)
        expect("S3-05 maxLockWindows == 6", MixFixerEngine.maxLockWindows == 6)
        expect("S3-05 minEarlyLockWindows == 4", MixFixerEngine.minEarlyLockWindows == 4)
        expectClose("S3-05 alphaCut == 0.75", Double(MixFixerEngine.alphaCut), 0.75, tol: 1e-6)
        expectClose("S3-05 alphaBoost == 0.60", Double(MixFixerEngine.alphaBoost), 0.60, tol: 1e-6)
        expectClose("S3-05 silenceSubWindowSeconds == 0.05", MixFixerEngine.silenceSubWindowSeconds, 0.05, tol: 1e-9)
        expectClose("S3-05 confidenceRampPriorW == 0.5", MixFixerEngine.confidenceRampPriorW, 0.5, tol: 1e-9)
        expectClose("S3-05 confidenceFullWindows == 6.0", MixFixerEngine.confidenceFullWindows, 6.0, tol: 1e-9)
        expectClose("S3-05 lockSettleSnapEpsDB == 0.02", Double(MixFixerEngine.lockSettleSnapEpsDB), 0.02, tol: 1e-6)
        expectClose("S3-05 defaultStrength == 1.0", Double(MixFixerEngine.defaultStrength), 1.0, tol: 1e-6)
        expect("S3-05 outputFeatureName == eq_gains_ms_db", MixFixerEngine.outputFeatureName == "eq_gains_ms_db")

        guard let ext = MixFixerFeatureExtractor() else {
            expect("S3-05 MixFixerFeatureExtractor init", false)
            return
        }
        // M6: Test slewing with alternating targets (boost <-> cut reversals) to verify asymmetric
        // alphaCut (0.75) vs alphaBoost (0.60) and zero overshoot past live targets.
        let audio = AudioEngine()
        audio.activePreset = .natural
        let mf = MixFixerEngine(audio: audio, telemetry: nil, startTimer: false, autoLoadModel: false)
        defer { mf.stopForTermination() }
        mf.enabled = true
        let sr = 48000.0
        let srInt = Int(sr)
        let ring = StereoAnalysisRingBuffer(capacityFrames: srInt * 5)
        let songChunk = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.25, freqL: 240, freqR: 360)
        let predA: [Float] = [3.0, -4.0, 2.0, -2.0, 1.5, 4.0, -3.0, 3.5,   2.5, -3.5, 1.0, -1.5, 2.0, -2.5, 3.0, -3.0]
        let predB: [Float] = [-4.0, 2.5, -3.0, 2.0, -2.5, -4.0, 4.0, -3.5, -3.0, 2.5, -2.0, 2.0, -2.5, 3.0, -4.0, 3.5]

        var confHistory: [Float] = []
        var callIdx = 0
        var reversedSlewValid = true
        for _ in 0..<20 {
            let prevGains = mf.currentGainsDB
            writeStereoChunk(ring: ring, buf: songChunk, frames: srInt)
            let beforeWins = mf.lockProgressWindows
            mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in
                callIdx += 1
                return (callIdx % 2 == 1) ? predA : predB
            }
            if mf.lockProgressWindows > beforeWins {
                confHistory.append(mf.convergenceConfidence())
                // Confirm each band moved monotonically toward `thetaRaw * confidence` without crossing past it.
                let conf = mf.convergenceConfidence()
                let theta = mf.thetaRawSnapshot
                for i in 0..<16 {
                    let prev = prevGains[i]
                    let curr = mf.currentGainsDB[i]
                    let tgt = theta[i] * conf
                    let lo = min(prev, tgt) - 0.15
                    let hi = max(prev, tgt) + 0.15
                    if curr < lo || curr > hi {
                        reversedSlewValid = false
                    }
                }
            }
            if mf.lockState == .locked { break }
        }
        expect("S3-05/M6 alternating-target slewing stays within monotone envelope", reversedSlewValid)
        expect("S3-05 convergenceConfidence() < 1.0 early and == 1.0 on lock",
               (confHistory.first ?? 1.0) < 0.99 && mf.convergenceConfidence() == 1.0,
               "first=\(confHistory.first ?? -1), final=\(mf.convergenceConfidence())")

        for _ in 0..<10 { mf.stepLockedSettleIfNeeded() }
        var maxSettleErr: Float = 0
        for i in 0..<16 {
            maxSettleErr = max(maxSettleErr, abs(mf.currentGainsDB[i] - mf.thetaRawSnapshot[i]))
        }
        expect("S3-05 stepLockedSettleIfNeeded converges all 16 M/S bands", maxSettleErr < 0.025,
               String(format: "maxSettleErr=%.5f dB", maxSettleErr))

        // H3: Read vendored contract by default; optionally cross-check EQ_REPO when explicitly set.
        let cwd = FileManager.default.currentDirectoryPath
        var contractPaths = ["\(cwd)/scripts/mixfixer_v2_contract.json"]
        if let eqRepo = ProcessInfo.processInfo.environment["EQ_REPO"], !eqRepo.isEmpty {
            contractPaths.append("\(eqRepo)/ml-pipeline-v2/locked_ms/mixfixer_v2_contract.json")
        }

        for contractPath in contractPaths {
            guard FileManager.default.fileExists(atPath: contractPath),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: contractPath)),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                expect("H3 mixfixer_v2_contract.json readable at \(contractPath)", false)
                continue
            }
            print("  [S3-05/H3] Reconciling all 36 keys against \(URL(fileURLWithPath: contractPath).lastPathComponent) (0 pending deltas)...")
            expect("contract schema_version == mixfixer_v2_contract_v1",
                   (json["schema_version"] as? String) == "mixfixer_v2_contract_v1")
            func checkInt(_ key: String, _ actual: Int) {
                guard let v = json[key] as? Int else { expect("contract key \(key)", false, "missing"); return }
                expect("contract \(key) == \(v)", actual == v, "got \(actual)")
            }
            func checkNum(_ key: String, _ actual: Double, tol: Double = 1e-6) {
                guard let v = (json[key] as? NSNumber)?.doubleValue else { expect("contract key \(key)", false, "missing"); return }
                expectClose("contract \(key)", actual, v, tol: tol)
            }

            checkInt("band_count_per_channel", MixFixerEngine.bandCount)
            checkInt("total_ms_bands", MixFixerEngine.msBandCount)
            checkInt("max_lock_windows", MixFixerEngine.maxLockWindows)
            checkInt("min_early_lock_windows", MixFixerEngine.minEarlyLockWindows)
            if let hop = (json["converge_hop_s"] as? NSNumber)?.doubleValue,
               let jit = (json["converge_hop_jitter_tol_s"] as? NSNumber)?.doubleValue {
                expectClose("contract converge_hop_s - jitter == convergeHopSeconds", hop - jit, MixFixerEngine.convergeHopSeconds, tol: 1e-6)
            } else {
                expect("contract converge_hop_s & converge_hop_jitter_tol_s present", false)
            }
            checkNum("converge_hop_effective_s", MixFixerEngine.convergeHopSeconds)
            checkNum("locked_novelty_hop_effective_s", MixFixerEngine.lockedNoveltyHopSeconds)
            checkNum("flush_required_s", MixFixerEngine.flushRequiredSeconds)
            checkNum("speech_interval_first_s", MixFixerEngine.speechIntervalFirstSeconds)
            checkNum("speech_interval_steady_s", MixFixerEngine.speechIntervalSteadySeconds)
            checkNum("locked_speech_interval_s", MixFixerEngine.lockedSpeechIntervalSeconds)
            checkNum("silence_decay_rms", Double(MixFixerEngine.silenceDecayRMS))
            checkNum("gap_quiet_rms", Double(MixFixerEngine.gapQuietRMS))
            checkNum("gap_resume_rms", Double(MixFixerEngine.gapResumeRMS))
            checkNum("active_intro_rms", Double(MixFixerEngine.activeIntroRMS))
            checkNum("silence_gap_min_s", MixFixerEngine.silenceGapMinSeconds)
            checkNum("silence_subwindow_s", MixFixerEngine.silenceSubWindowSeconds)
            checkNum("novelty_threshold", Double(MixFixerEngine.noveltyThreshold))
            checkInt("novelty_streak_required", MixFixerEngine.noveltyStreakRequired)
            checkNum("early_lock_delta_eps_db", Double(MixFixerEngine.earlyLockDeltaEpsDB))
            checkInt("early_lock_stable_windows", MixFixerEngine.earlyLockStableWindows)
            checkNum("huber_w_sum_threshold", MixFixerEngine.huberWSumThreshold)
            checkNum("huber_clip_db", Double(MixFixerEngine.huberClipDB))
            checkNum("alpha_cut", Double(MixFixerEngine.alphaCut))
            checkNum("alpha_boost", Double(MixFixerEngine.alphaBoost))
            checkNum("silence_decay_factor", Double(MixFixerEngine.silenceDecayFactor))
            checkNum("silence_near_zero_eps_db", Double(MixFixerEngine.silenceNearZeroEpsDB))
            checkNum("confidence_ramp_prior_w", MixFixerEngine.confidenceRampPriorW)
            checkNum("confidence_full_windows", MixFixerEngine.confidenceFullWindows)
            checkNum("lock_settle_snap_eps_db", Double(MixFixerEngine.lockSettleSnapEpsDB))
            checkNum("headroom_low_mid_max_boost_db", Double(MixFixerEngine.f14LowMidMaxBoostDB))
            checkNum("headroom_high_max_boost_db", Double(MixFixerEngine.f14HighMaxBoostDB))
            checkNum("headroom_min_cut_db", Double(MixFixerEngine.f14MinCutDB))
            checkNum("headroom_split_hz", MixFixerEngine.f14SplitHz)
        }
    }

    // MARK: - M4 & L4: Telemetry Disk Isolation (>= 260 Steps) & Side Zero-Padding Schema Test

    static func testM4_And_L4_TelemetryIsolation(outDir: String) {
        print("--- [M4 / L4] Telemetry disk isolation (>= 260 stepForTesting calls) & Side zero-padding ---")
        let liveURL = ANETelemetryLogger.defaultLogFileURL
        let fm = FileManager.default
        let preSize: UInt64 = (try? fm.attributesOfItem(atPath: liveURL.path)[.size] as? UInt64) ?? 0
        let preMtime = (try? fm.attributesOfItem(atPath: liveURL.path)[.modificationDate] as? Date)

        guard let ext = MixFixerFeatureExtractor() else {
            expect("M4 MixFixerFeatureExtractor init", false)
            return
        }
        let sr = 48000.0
        let srInt = Int(sr)
        let pred: [Float] = [-2.0, -1.0, 0.5, 0.0, 1.0, 1.5, 2.0, 2.5,  -0.5, 0.5, -0.5, 0.5, -1.0, 1.0, 1.5, -1.5]
        let chunk = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.25, freqL: 260, freqR: 390)

        // Drive >= 260 synchronous inference steps using a DEFAULT MixFixerEngine (default telemetry URL)
        // to prove stepForTesting never flushes synthetic rows to live ~/Library/Logs/Poise/ane_telemetry.jsonl!
        do {
            let audio = AudioEngine()
            audio.activePreset = .natural
            let mf = MixFixerEngine(audio: audio, startTimer: false, autoLoadModel: false)
            defer { mf.stopForTermination() }
            mf.enabled = true
            let ring = StereoAnalysisRingBuffer(capacityFrames: srInt * 5)
            // Pre-fill 4 s so every reset + hop triggers inference rapidly across 265 inferences.
            var totalInferences = 0
            for cycle in 0..<67 {
                mf.notifyTrackChanged(trackKey: "Track|\(cycle)")
                for _ in 0..<11 {
                    writeStereoChunk(ring: ring, buf: chunk, frames: srInt)
                    mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in
                        totalInferences += 1
                        return pred
                    }
                    if mf.lockState == .locked { break }
                }
            }
            mf.telemetry?.flush(synchronous: true)
            expect("M4 ran >= 260 synchronous stepForTesting inferences", totalInferences >= 260, "inferences=\(totalInferences)")
        }

        // Also test in-memory telemetry (logFileURL: nil)
        let memLogger = ANETelemetryLogger(logFileURL: nil)
        for _ in 0..<265 {
            memLogger.recordInference(featureMs: 1.0, inferMs: 10.0, appliedGainsDB: pred, strength: 1.0, inputRMS: 0.1)
        }
        memLogger.flush(synchronous: true)
        expect("M4 in-memory logger tracks snapshot count == 265", memLogger.currentSnapshot.inferenceCount == 265)

        let postSize: UInt64 = (try? fm.attributesOfItem(atPath: liveURL.path)[.size] as? UInt64) ?? 0
        let postMtime = (try? fm.attributesOfItem(atPath: liveURL.path)[.modificationDate] as? Date)
        expect("M4 live ane_telemetry.jsonl size untouched (0 bytes added)", postSize == preSize,
               "pre=\(preSize), post=\(postSize)")
        expect("M4 live ane_telemetry.jsonl mtime untouched", postMtime == preMtime)

        // L4: Temp-file JSONL schema test verifying < 16-element appliedGainsDB pads Side slots with 0.0 (not Mid!)
        let tmpLog = URL(fileURLWithPath: outDir).appendingPathComponent("l4_telemetry_test.jsonl")
        let tmpLogger = ANETelemetryLogger(logFileURL: tmpLog)
        let midOnly8: [Float] = [-3.5, -2.0, 1.25, -0.5, 0.75, 2.0, 3.0, 4.0]
        tmpLogger.recordInference(featureMs: 1.2, inferMs: 9.8, appliedGainsDB: midOnly8, strength: 1.0, inputRMS: 0.15)
        tmpLogger.flush(synchronous: true)
        if let raw = try? String(contentsOf: tmpLog, encoding: .utf8),
           let firstLine = raw.split(separator: "\n").first,
           let data = String(firstLine).data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let midArr = obj["mid_gains_db"] as? [Double],
           let sideArr = obj["side_gains_db"] as? [Double] {
            expect("L4 mid_gains_db has 8 entries", midArr.count == 8)
            expect("L4 side_gains_db has 8 entries", sideArr.count == 8)
            expectClose("L4 mid_gains_db[0] == -3.5", midArr.first ?? 0, -3.5, tol: 1e-3)
            expect("L4 side_gains_db padded with 0.0 (not duplicating midSlice)",
                   sideArr.allSatisfy { abs($0) < 1e-6 }, "side=\(sideArr)")
        } else {
            expect("L4 temp JSONL parsed successfully", false)
        }
    }

    // MARK: - M7 & L3 (Fork 4 Option A): strength == 0.0 Full Idle, .voice/Speech Pause & externalBoundaryDetectorActive

    static func testM7_And_L3_StrengthIdleAndBoundaryGate() {
        print("--- [M7 / L3 / Fork 4A] strength == 0.0 full idle, .voice/speech LUFS reset & boundary detector gate ---")
        let sr = 48000.0
        let srInt = Int(sr)
        guard let ext = MixFixerFeatureExtractor() else {
            expect("M7 MixFixerFeatureExtractor init", false)
            return
        }
        let pred: [Float] = [-3.0, -1.5, 0.8, 0.0, 1.2, 2.0, 3.5, 4.0,  1.0, -2.0, 0.5, -0.5, 1.0, -1.0, 2.0, -1.5]
        let chunk = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.25, freqL: 240, freqR: 360)

        // 1. strength == 0.0 runs 0 CoreML calls, emits 0 telemetry, leaves trackLUFSOffsetDB == 0.0
        do {
            let audio = AudioEngine()
            audio.activePreset = .natural
            audio.simulateResumeForTesting(deviceUID: "dev-xm5", sampleRate: sr)
            let memLog = ANETelemetryLogger(logFileURL: nil)
            let mf = MixFixerEngine(audio: audio, telemetry: memLog, startTimer: false, autoLoadModel: false)
            defer { mf.stopForTermination() }
            mf.enabled = true
            mf.strength = 0.0

            let ring = StereoAnalysisRingBuffer(capacityFrames: srInt * 5)
            var coreMLCalls = 0
            for _ in 0..<12 {
                writeStereoChunk(ring: ring, buf: chunk, frames: srInt)
                mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in
                    coreMLCalls += 1
                    return pred
                }
            }
            expect("M7/Fork4A strength == 0.0 runs 0 CoreML calls", coreMLCalls == 0, "calls=\(coreMLCalls)")
            expect("M7/Fork4A strength == 0.0 emits 0 telemetry rows", memLog.currentSnapshot.inferenceCount == 0)
            expectClose("M7/Fork4A strength == 0.0 keeps trackLUFSOffsetDB == 0.0", audio.trackLUFSOffsetDB, 0.0, tol: 1e-6)
            expect("M7/Fork4A strength == 0.0 keeps mixFixerActive == false", audio.mixFixerActive == false)
        }

        // 2. Dialing strength from 1.0 -> 0.0 after locking resets trackLUFSOffsetDB == 0.0 & clears gains
        do {
            let audio = AudioEngine()
            audio.activePreset = .natural
            audio.simulateResumeForTesting(deviceUID: "dev-xm5", sampleRate: sr)
            let mf = MixFixerEngine(audio: audio, telemetry: nil, startTimer: false, autoLoadModel: false)
            defer { mf.stopForTermination() }
            mf.enabled = true
            let ring = StereoAnalysisRingBuffer(capacityFrames: srInt * 5)
            for _ in 0..<16 {
                writeStereoChunk(ring: ring, buf: chunk, frames: srInt)
                mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in pred }
                if mf.lockState == .locked { break }
            }
            expect("M7 locked track has non-zero trackLUFSOffsetDB", abs(audio.trackLUFSOffsetDB) > 0.1)
            mf.strength = 0.0
            expectClose("M7 dialing strength -> 0.0 resets trackLUFSOffsetDB == 0.0", audio.trackLUFSOffsetDB, 0.0, tol: 1e-6)
            expect("M7 dialing strength -> 0.0 zeroes currentGainsDB", mf.currentGainsDB == MixFixerEngine.zeroGains16)
        }

        // 3. Switching to .voice OR pausing for speech resets audio.trackLUFSOffsetDB == 0.0
        do {
            let audio = AudioEngine()
            audio.activePreset = .natural
            audio.simulateResumeForTesting(deviceUID: "dev-xm5", sampleRate: sr)
            let mf = MixFixerEngine(audio: audio, telemetry: nil, startTimer: false, autoLoadModel: false)
            defer { mf.stopForTermination() }
            mf.enabled = true
            let ring = StereoAnalysisRingBuffer(capacityFrames: srInt * 5)
            for _ in 0..<16 {
                writeStereoChunk(ring: ring, buf: chunk, frames: srInt)
                mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in pred }
                if mf.lockState == .locked { break }
            }
            expect("M7 pre-.voice trackLUFSOffsetDB non-zero", abs(audio.trackLUFSOffsetDB) > 0.1)
            audio.activePreset = .voice
            mf.syncPresetEligibility(notify: false)
            expect("M7 .voice pauses Mix-Fixer", mf.isPausedForNonMusic)
            expectClose("M7 .voice pause resets trackLUFSOffsetDB == 0.0", audio.trackLUFSOffsetDB, 0.0, tol: 1e-6)

            // Resume music, re-lock, then pause via speech gate -> also resets trackLUFSOffsetDB == 0.0
            audio.activePreset = .natural
            mf.syncPresetEligibility(notify: false)
            for _ in 0..<16 {
                writeStereoChunk(ring: ring, buf: chunk, frames: srInt)
                mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in pred }
                if mf.lockState == .locked { break }
            }
            expect("M7 pre-speech trackLUFSOffsetDB non-zero", abs(audio.trackLUFSOffsetDB) > 0.1)
            mf.applySpeechGateForTesting(isSpeech: true, isClearMusic: false, totalWritten: ring.totalFramesWritten)
            mf.applySpeechGateForTesting(isSpeech: true, isClearMusic: false, totalWritten: ring.totalFramesWritten)
            expect("M7 speech gate pauses Mix-Fixer", mf.isPausedForNonMusic)
            expectClose("M7 speech pause resets trackLUFSOffsetDB == 0.0", audio.trackLUFSOffsetDB, 0.0, tol: 1e-6)
        }

        // 4. L3 + Fork 4A: StatusBarController.shouldEnableExternalBoundaryDetector gating
        expect("L3 externalBoundaryDetectorActive == true when active music & strength > 0",
               StatusBarController.shouldEnableExternalBoundaryDetector(
                   mixFixerEnabled: true, mixFixerLoaded: true, mixFixerStrength: 1.0,
                   audioRunning: true, isMusicPresetActive: true
               ) == true)
        expect("L3 externalBoundaryDetectorActive == false on .voice (!isMusicPresetActive)",
               StatusBarController.shouldEnableExternalBoundaryDetector(
                   mixFixerEnabled: true, mixFixerLoaded: true, mixFixerStrength: 1.0,
                   audioRunning: true, isMusicPresetActive: false
               ) == false)
        expect("L3/Fork4A externalBoundaryDetectorActive == false when strength == 0.0",
               StatusBarController.shouldEnableExternalBoundaryDetector(
                   mixFixerEnabled: true, mixFixerLoaded: true, mixFixerStrength: 0.0,
                   audioRunning: true, isMusicPresetActive: true
               ) == false)
    }

    // MARK: - M5: resolveModelURL Symlink, Empty-Dir Shadowing & 1-File Drop-In Swap Tests

    static func testM5_ModelResolution(outDir: String) {
        print("--- [M5] resolveModelURL symlink, empty-dir shadowing & 1-file drop-in swap ---")
        let fm = FileManager.default
        let base = URL(fileURLWithPath: outDir).appendingPathComponent("m5_model_tests", isDirectory: true)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)

        // Create a real valid fake bundle elsewhere (for symlink target)
        let targetDir = base.appendingPathComponent("real_bold_target.mlmodelc", isDirectory: true)
        try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try? Data([0x01]).write(to: targetDir.appendingPathComponent("coremldata.bin"))

        // Case 1: Empty dir shadowing + valid bold_44k bundle
        let dir1 = base.appendingPathComponent("case1_shadow", isDirectory: true)
        let emptyStub = dir1.appendingPathComponent("MixFixer_locked_ms_aaa_empty.mlmodelc", isDirectory: true)
        let boldDir = dir1.appendingPathComponent("MixFixer_locked_ms_v2_bold_44k.mlmodelc", isDirectory: true)
        try? fm.createDirectory(at: emptyStub, withIntermediateDirectories: true)
        try? fm.createDirectory(at: boldDir, withIntermediateDirectories: true)
        try? Data([0x02]).write(to: boldDir.appendingPathComponent("model.mil"))
        let res1 = MixFixerEngine.resolveModelURL(in: dir1)
        expect("M5 empty dir does NOT shadow valid bold_44k",
               res1?.lastPathComponent == "MixFixer_locked_ms_v2_bold_44k.mlmodelc",
               res1?.lastPathComponent ?? "nil")

        // Case 2: Symlink 1-file drop-in swap
        let dir2 = base.appendingPathComponent("case2_symlink", isDirectory: true)
        try? fm.createDirectory(at: dir2, withIntermediateDirectories: true)
        let symLink = dir2.appendingPathComponent("MixFixer_locked_ms_v2_bold_44k.mlmodelc")
        try? fm.createSymbolicLink(at: symLink, withDestinationURL: targetDir)
        let res2 = MixFixerEngine.resolveModelURL(in: dir2)
        expect("M5 resolveModelURL resolves symlinked .mlmodelc bundle",
               res2?.lastPathComponent == "MixFixer_locked_ms_v2_bold_44k.mlmodelc",
               res2?.lastPathComponent ?? "nil")

        // Case 3: Empty preferred bundle is ignored in favor of valid drop-in
        let dir3 = base.appendingPathComponent("case3_empty_preferred", isDirectory: true)
        let emptyPref = dir3.appendingPathComponent("\(MixFixerEngine.modelResourceName).mlmodelc", isDirectory: true)
        let validDrop = dir3.appendingPathComponent("MixFixer_locked_ms_v2_bold_44k.mlmodelc", isDirectory: true)
        try? fm.createDirectory(at: emptyPref, withIntermediateDirectories: true)
        try? fm.createDirectory(at: validDrop, withIntermediateDirectories: true)
        try? Data([0x03]).write(to: validDrop.appendingPathComponent("coremldata.bin"))
        let res3 = MixFixerEngine.resolveModelURL(in: dir3)
        expect("M5 empty preferred dir falls back to valid drop-in",
               res3?.lastPathComponent == "MixFixer_locked_ms_v2_bold_44k.mlmodelc",
               res3?.lastPathComponent ?? "nil")
    }

    // MARK: - CoreML Swift Inference Smoke Test & Parity Fixture Export

    static func testCoreMLSmokeAndExportParityData(outDir: String) {
        print("--- [CoreML Smoke + Parity Fixture Export] ---")
        let resURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")
        guard let modelURL = MixFixerEngine.resolveModelURL(in: resURL) else {
            expect("CoreML resolveModelURL finds MixFixer_locked_ms_*.mlmodelc", false)
            return
        }
        // M5: Do NOT hardcode bal_44k — support any 1-file MixFixer_locked_ms_*.mlmodelc drop-in swap!
        let modelName = modelURL.lastPathComponent
        expect("CoreML/M5 model basename matches MixFixer_locked_ms_*.mlmodelc",
               modelName.hasPrefix("MixFixer_locked_ms_") && modelName.hasSuffix(".mlmodelc"),
               modelName)

        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuOnly
        do {
            let model = try MLModel(contentsOf: modelURL, configuration: cfg)
            guard let ext = MixFixerFeatureExtractor() else {
                expect("CoreML MixFixerFeatureExtractor init", false)
                return
            }
            let sr = 48000.0
            let nFrames = Int(ceil(3.25 * sr))
            var left = [Float](repeating: 0, count: nFrames)
            var right = [Float](repeating: 0, count: nFrames)
            for i in 0..<nFrames {
                let t = Double(i) / sr
                left[i] = Float(0.22 * sin(2.0 * Double.pi * 140.0 * t)
                              + 0.14 * sin(2.0 * Double.pi * 820.0 * t)
                              + 0.08 * sin(2.0 * Double.pi * 4200.0 * t))
                right[i] = Float(0.20 * sin(2.0 * Double.pi * 140.0 * t + 0.25)
                               + 0.13 * sin(2.0 * Double.pi * 960.0 * t + 0.5)
                               + 0.09 * sin(2.0 * Double.pi * 5100.0 * t))
            }
            guard let feats = ext.extract(left: left, right: right, sampleRate: sr, minRMS: MixFixerEngine.silenceDecayRMS) else {
                expect("CoreML feature extraction succeeds", false)
                return
            }
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "band_feats": MLFeatureValue(multiArray: feats.bandFeats),
                "band_summary": MLFeatureValue(multiArray: feats.bandSummary),
            ])
            _ = try model.prediction(from: provider)
            let t0 = CFAbsoluteTimeGetCurrent()
            let out = try model.prediction(from: provider)
            let inferMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

            guard let arr = out.featureValue(for: MixFixerEngine.outputFeatureName)?.multiArrayValue else {
                expect("CoreML output tensor eq_gains_ms_db present", false)
                return
            }
            expect("CoreML output count == 16", arr.count == 16, "count=\(arr.count)")
            var gains = [Float](repeating: 0, count: 16)
            var allFinite = true
            var obeysPerBandF14 = true
            for i in 0..<16 {
                let v = arr[i].floatValue
                gains[i] = v
                if !v.isFinite { allFinite = false }
                let maxB: Float = ((i % 8) < 5) ? 3.5 : 5.5
                if v < -8.001 || v > maxB + 0.001 { obeysPerBandF14 = false }
            }
            expect("CoreML 16 outputs all finite", allFinite)
            expect("CoreML 16 outputs obey per-band F-14 [-8.0, +3.5/+5.5]", obeysPerBandF14, "gains=\(gains)")
            let freqs = FrequencyResponse.f14HeadroomFreqs(forSampleRate: sr)
            let lrDB = FrequencyResponse.midSideResponseDB(
                midBands: AudioEngine.makeMixFixerBands(gains: Array(gains[0..<8])),
                sideBands: AudioEngine.makeMixFixerBands(gains: Array(gains[8..<16])),
                sampleRate: sr,
                freqs: freqs
            ).worstCaseLRDB
            var maxLo = -120.0, maxHi = -120.0
            for i in freqs.indices {
                if freqs[i] <= 2150.0 { maxLo = max(maxLo, lrDB[i]) }
                else { maxHi = max(maxHi, lrDB[i]) }
            }
            expect("CoreML output complex L/R peak obeys F-14", maxLo <= 3.55 && maxHi <= 5.55,
                   String(format: "maxLo=%.4f, maxHi=%.4f", maxLo, maxHi))
            let midStr = gains[0..<8].map { String(format: "%+.2f", $0) }.joined(separator: ", ")
            let sideStr = gains[8..<16].map { String(format: "%+.2f", $0) }.joined(separator: ", ")
            print(String(format: "  [CoreML smoke] model=%@ inferMs=%.2f ms | Mid=[%@] | Side=[%@]",
                         modelName, inferMs, midStr, sideStr))
        } catch {
            expect("CoreML load/predict succeeded", false, error.localizedDescription)
        }

        // Export Swift MidSideEQRT time-domain outputs at 44.1 kHz & 48 kHz for Python parity check.
        let parityMid: [Float]  = [-6.5, -5.0, 1.8, -1.2, 2.1, 3.2, -2.4, 3.9]
        let paritySide: [Float] = [2.2, -3.5, -1.9, 1.4, -3.8, -1.1, 4.5, 5.0]
        for sr in [44100.0, 48000.0] {
            let frames = 16384
            let input = makeStereoSignal(frames: frames, sampleRate: sr, amp: 0.30, freqL: 190, freqR: 740)

            let rt = MidSideEQRT(sampleRate: sr)
            rt.publish(midGains: parityMid, sideGains: paritySide, sampleRate: sr)
            var settle = [Float](repeating: 0, count: 4096 * 2)
            settle.withUnsafeMutableBufferPointer { ptr in
                rt.processInterleaved(ptr.baseAddress!, frames: 4096, channels: 2)
            }
            var outActive = input
            outActive.withUnsafeMutableBufferPointer { ptr in
                rt.processInterleaved(ptr.baseAddress!, frames: frames, channels: 2)
            }

            let rtZero = MidSideEQRT(sampleRate: sr)
            var outZero = input
            outZero.withUnsafeMutableBufferPointer { ptr in
                rtZero.processInterleaved(ptr.baseAddress!, frames: frames, channels: 2)
            }
            var maxZeroDiff: Float = 0
            for i in input.indices {
                maxZeroDiff = max(maxZeroDiff, abs(outZero[i] - input[i]))
            }
            expect("Parity(\(Int(sr))Hz) 0 dB exact bit-identity == 0.0", maxZeroDiff == 0.0, "maxDiff=\(maxZeroDiff)")

            let tag = Int(sr)
            try? Data(bytes: input, count: input.count * MemoryLayout<Float>.size)
                .write(to: URL(fileURLWithPath: "\(outDir)/in_\(tag).f32"))
            try? Data(bytes: outActive, count: outActive.count * MemoryLayout<Float>.size)
                .write(to: URL(fileURLWithPath: "\(outDir)/out_\(tag).f32"))
        }
    }

    static func main() async {
        let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp"
        testS3_01_BypassGate()
        await testH1_OfflineAVAudioEngineBypassTransitions()
        testS3_02_ConcurrentStressAndM3()
        testS3_03_H2_H4_L2()
        testS3_04_And_M2_F14Headroom()
        testS3_05_ContractAndSlew()
        testM4_And_L4_TelemetryIsolation(outDir: outDir)
        testM7_And_L3_StrengthIdleAndBoundaryGate()
        testM5_ModelResolution(outDir: outDir)
        testCoreMLSmokeAndExportParityData(outDir: outDir)
        print("=== Swift Suite Summary: \(totalPassed) passed, \(totalFailed) failed ===")
        exit(totalFailed == 0 ? 0 : 1)
    }
}
SWIFT

RT_OBJ="$TEST_TMPDIR/RTSourceNodeFactory.o"
clang -O2 -fobjc-arc -fblocks \
    -target arm64-apple-macos26.0 \
    -isysroot "$SDK_PATH" \
    -c Sources/RTSourceNodeFactory.m \
    -o "$RT_OBJ"

TEST_SRCS=()
for f in Sources/*.swift; do
    if [[ "$(basename "$f")" != "main.swift" ]]; then
        TEST_SRCS+=("$f")
    fi
done
TEST_SRCS+=("$TEST_TMPDIR/TestRunner.swift")

TEST_BUILD_LOG="$TEST_TMPDIR/build.log"
swiftc \
    -O \
    -strict-concurrency=complete \
    -target arm64-apple-macos26.0 \
    -sdk "$SDK_PATH" \
    -import-objc-header Sources/RTSourceNodeFactory.h \
    -framework Cocoa \
    -framework AVFoundation \
    -framework AVFAudio \
    -framework AudioToolbox \
    -framework CoreAudio \
    -framework CoreMedia \
    -framework CoreML \
    -framework SoundAnalysis \
    -framework Accelerate \
    -framework OSAKit \
    -framework SwiftUI \
    -o "$TEST_TMPDIR/locked_ms_v2_tests" \
    "$RT_OBJ" \
    "${TEST_SRCS[@]}" >"$TEST_BUILD_LOG" 2>&1
cat "$TEST_BUILD_LOG"
if grep -En '(:[0-9]+:[0-9]+: warning:|^warning:)' "$TEST_BUILD_LOG"; then
    echo "TEST BUILD FAIL: compiler warning(s) detected" >&2
    exit 1
fi

echo "=== Running Slice 3 Swift Unit Tests ==="
"$TEST_TMPDIR/locked_ms_v2_tests" "$TEST_TMPDIR"

echo ""
echo "=== [M1] Running ThreadSanitizer (-O -g -sanitize=thread) MidSideEQRT Concurrency Test ==="
cat > "$TEST_TMPDIR/TSanRunner.swift" <<'SWIFT'
import Foundation
import Synchronization

@main
struct MidSideTSanTest {
    static func main() {
        let sr = 48000.0
        let rt = MidSideEQRT(sampleRate: sr)
        let stopFlag = Atomic<Bool>(false)

        final class SharedBox: @unchecked Sendable {
            let rt: MidSideEQRT
            var lastPublishedGen: UInt64 = 0
            init(_ rt: MidSideEQRT) { self.rt = rt }
        }
        let box = SharedBox(rt)

        let group = DispatchGroup()

        // Thread 1: Writer publishing 300 active/identity transitions concurrently
        group.enter()
        DispatchQueue.global(qos: .userInteractive).async {
            defer { group.leave() }
            let zeros = [Float](repeating: 0, count: 8)
            var seed: UInt64 = 0x1234_5678_9ABC_DEF0
            func rand(_ lo: Float, _ hi: Float) -> Float {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let u = Float((seed >> 33) & 0x7FFF_FFFF) / Float(0x7FFF_FFFF)
                return lo + u * (hi - lo)
            }
            for i in 0..<300 {
                if i % 3 == 0 {
                    box.lastPublishedGen = box.rt.publish(midGains: zeros, sideGains: zeros, sampleRate: sr)
                } else {
                    var m = [Float](repeating: 0, count: 8)
                    var s = [Float](repeating: 0, count: 8)
                    for b in 0..<8 {
                        let hi: Float = b < 5 ? 3.5 : 5.5
                        m[b] = rand(-8.0, hi)
                        s[b] = rand(-8.0, hi)
                    }
                    box.lastPublishedGen = box.rt.publish(midGains: m, sideGains: s, sampleRate: sr)
                }
                usleep(1500)
            }
            // Final identity publish for H1 settledState handshake verification
            box.lastPublishedGen = box.rt.publish(midGains: zeros, sideGains: zeros, sampleRate: sr)
            usleep(60_000)
            stopFlag.store(true, ordering: .releasing)
        }

        // Thread 2: Off-RT poller hammering settledState / isSettledIdentity concurrently (H1 pattern)
        let pollObserved = Atomic<UInt64>(0)
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { group.leave() }
            var count: UInt64 = 0
            while !stopFlag.load(ordering: .acquiring) {
                _ = box.rt.isSettledIdentity
                _ = box.rt.settledGeneration
                _ = box.rt.hasSettledIdentity(atLeast: 1)
                count &+= 1
                usleep(200)
            }
            pollObserved.store(count, ordering: .releasing)
        }

        // Main thread: RT audio renderer (stereo + occasional NaN sanitization)
        let blockFrames = 256
        var buf = [Float](repeating: 0, count: blockFrames * 2)
        var blocksRendered = 0
        var nonFinite = 0
        while !stopFlag.load(ordering: .acquiring) {
            for f in 0..<blockFrames {
                let x = Float(0.25 * sin(Double(blocksRendered * blockFrames + f) * 0.05))
                buf[2 * f] = x
                buf[2 * f + 1] = -x
            }
            if blocksRendered == 50 {
                buf[10] = Float.nan
                buf[11] = Float.infinity
            }
            buf.withUnsafeMutableBufferPointer { ptr in
                MidSideEQRT.rtProcessInterleaved(
                    storage: rt.rawStorage,
                    interleaved: ptr.baseAddress!,
                    frames: blockFrames,
                    channels: 2
                )
            }
            for v in buf where !v.isFinite { nonFinite += 1 }
            blocksRendered += 1
            usleep(500)
        }
        group.wait()

        // Drain 50 ms after final zero publish so final identity settles cleanly
        var drain = [Float](repeating: 0, count: 2400 * 2)
        drain.withUnsafeMutableBufferPointer { ptr in
            MidSideEQRT.rtProcessInterleaved(
                storage: rt.rawStorage,
                interleaved: ptr.baseAddress!,
                frames: 2400,
                channels: 2
            )
        }

        let settledFinal = rt.hasSettledIdentity(atLeast: box.lastPublishedGen)
        let polls = pollObserved.load(ordering: .acquiring)
        print("  [TSan receipts] blocks=\(blocksRendered), polls=\(polls), finalGen=\(box.lastPublishedGen), settledGen=\(rt.settledGeneration), settledIdentity=\(settledFinal), nonFinite=\(nonFinite)")
        if !settledFinal || nonFinite != 0 || polls == 0 {
            fputs("TSAN ASSERTION FAIL: settledFinal=\(settledFinal), nonFinite=\(nonFinite), polls=\(polls)\n", stderr)
            exit(1)
        }
    }
}
SWIFT

TSAN_BUILD_LOG="$TEST_TMPDIR/tsan_build.log"
swiftc \
    -O -g -sanitize=thread \
    -strict-concurrency=complete \
    -target arm64-apple-macos26.0 \
    -sdk "$SDK_PATH" \
    -framework Foundation \
    -framework AVFAudio \
    -o "$TEST_TMPDIR/midside_tsan" \
    Sources/EQPreset.swift \
    Sources/FrequencyResponse.swift \
    Sources/MidSideEQRT.swift \
    "$TEST_TMPDIR/TSanRunner.swift" >"$TSAN_BUILD_LOG" 2>&1
cat "$TSAN_BUILD_LOG"
if grep -En '(:[0-9]+:[0-9]+: warning:|^warning:)' "$TSAN_BUILD_LOG"; then
    echo "TSAN BUILD FAIL: compiler warning(s) detected" >&2
    exit 1
fi

TSAN_RUN_LOG="$TEST_TMPDIR/tsan_run.log"
set +e
TSAN_OPTIONS="halt_on_error=1:exitcode=66" "$TEST_TMPDIR/midside_tsan" >"$TSAN_RUN_LOG" 2>&1
TSAN_RC=$?
set -e
cat "$TSAN_RUN_LOG"
if [[ "$TSAN_RC" -ne 0 ]] || grep -qi 'ThreadSanitizer' "$TSAN_RUN_LOG"; then
    echo "TSAN FAIL: exit=$TSAN_RC or ThreadSanitizer warning detected!" >&2
    exit 1
fi
echo "[OK] ThreadSanitizer (-O -g -sanitize=thread) passed with 0 warnings."

echo ""
echo "=== [Gate 6 / H3] Running Self-Contained Offline Swift-vs-Python M/S Biquad Parity Test (44.1 kHz & 48 kHz) ==="
PARITY_CMD=()
if [[ -n "${PYTHON_BIN:-}" ]] && command -v "$PYTHON_BIN" >/dev/null 2>&1 && "$PYTHON_BIN" -c "import numpy, scipy" >/dev/null 2>&1; then
    PARITY_CMD=("$PYTHON_BIN")
elif command -v python3 >/dev/null 2>&1 && python3 -c "import numpy, scipy" >/dev/null 2>&1; then
    PARITY_CMD=("python3")
elif command -v uv >/dev/null 2>&1; then
    PARITY_CMD=("uv" "run" "--python" "3.12" "--no-project" "--with" "numpy" "--with" "scipy" "python3")
else
    echo "PARITY FAIL: neither python3 (with numpy+scipy) nor uv is available (set PYTHON_BIN)." >&2
    exit 1
fi

"${PARITY_CMD[@]}" - "$TEST_TMPDIR" <<'PY'
import math
import sys
from pathlib import Path
import numpy as np
from scipy import signal

# Inlined canonical pure-NumPy/SciPy Poise Mid/Side constant-Q RBJ biquad reference
# (1:1 parity with `dsp_metrics.py:apply_poise_eq_time_domain` — zero sibling-repo dependency).
POISE_BAND_FREQS_HZ = (50.0, 125.0, 280.0, 650.0, 1500.0, 3200.0, 6500.0, 11000.0)
POISE_BAND_TYPES = ("lowShelf", "parametric", "parametric", "parametric", "parametric", "parametric", "parametric", "highShelf")
POISE_BAND_BW_OCTAVES = (1.899969, 1.169925, 1.009759, 1.009759, 1.009759, 0.944821, 0.887618, 1.899969)

def rbj_biquad_coeffs(freq_hz, gain_db, bw_octaves, filter_type, sample_rate):
    if sample_rate <= 0 or freq_hz <= 0 or freq_hz >= sample_rate * 0.499 or abs(gain_db) <= 1e-6:
        return (1.0, 0.0, 0.0, 1.0, 0.0, 0.0)
    is_shelf = filter_type in ("lowShelf", "highShelf")
    if is_shelf:
        q = 1.0 / math.sqrt(2.0)
    else:
        two_n = 2.0 ** max(float(bw_octaves), 0.05)
        q = math.sqrt(two_n) / (two_n - 1.0)
    A = 10.0 ** (gain_db / 40.0)
    w0 = 2.0 * math.pi * freq_hz / sample_rate
    cosw0, sinw0 = math.cos(w0), math.sin(w0)
    alpha = sinw0 / (2.0 * q)
    if filter_type == "parametric":
        return (1.0 + alpha * A, -2.0 * cosw0, 1.0 - alpha * A, 1.0 + alpha / A, -2.0 * cosw0, 1.0 - alpha / A)
    sq = 2.0 * math.sqrt(A) * alpha
    if filter_type == "lowShelf":
        return (
            A * ((A + 1.0) - (A - 1.0) * cosw0 + sq),
            2.0 * A * ((A - 1.0) - (A + 1.0) * cosw0),
            A * ((A + 1.0) - (A - 1.0) * cosw0 - sq),
            (A + 1.0) + (A - 1.0) * cosw0 + sq,
            -2.0 * ((A - 1.0) + (A + 1.0) * cosw0),
            (A + 1.0) + (A - 1.0) * cosw0 - sq,
        )
    return (
        A * ((A + 1.0) + (A - 1.0) * cosw0 + sq),
        -2.0 * A * ((A - 1.0) + (A + 1.0) * cosw0),
        A * ((A + 1.0) + (A - 1.0) * cosw0 - sq),
        (A + 1.0) - (A - 1.0) * cosw0 + sq,
        2.0 * ((A - 1.0) - (A + 1.0) * cosw0),
        (A + 1.0) - (A - 1.0) * cosw0 - sq,
    )

def build_poise_sos(gains_db, sample_rate):
    rows = []
    for f0, ftype, bw, g in zip(POISE_BAND_FREQS_HZ, POISE_BAND_TYPES, POISE_BAND_BW_OCTAVES, gains_db):
        gv = float(np.clip(g, -18.0, 18.0))
        if abs(gv) <= 1e-6:
            continue
        b0, b1, b2, a0, a1, a2 = rbj_biquad_coeffs(f0, gv, bw, ftype, sample_rate)
        rows.append([b0 / a0, b1 / a0, b2 / a0, 1.0, a1 / a0, a2 / a0])
    return np.asarray(rows, dtype=np.float64) if rows else np.zeros((0, 6), dtype=np.float64)

def apply_poise_eq_time_domain(wav_2ch, mid_gains_db, side_gains_db, sample_rate):
    x = np.ascontiguousarray(wav_2ch, dtype=np.float64)
    mid = 0.5 * (x[0] + x[1])
    side = 0.5 * (x[0] - x[1])
    sos_m = build_poise_sos(mid_gains_db, sample_rate)
    sos_s = build_poise_sos(side_gains_db, sample_rate)
    if len(sos_m) > 0:
        mid = signal.sosfilt(sos_m, mid)
    if len(sos_s) > 0:
        side = signal.sosfilt(sos_s, side)
    return np.stack([mid + side, mid - side], axis=0).astype(np.float32)

td = Path(sys.argv[1])
parity_mid  = [-6.5, -5.0, 1.8, -1.2, 2.1, 3.2, -2.4, 3.9]
parity_side = [2.2, -3.5, -1.9, 1.4, -3.8, -1.1, 4.5, 5.0]

for sr in (44100, 48000):
    inp = np.fromfile(td / f"in_{sr}.f32", dtype=np.float32).reshape(-1, 2).T
    sw  = np.fromfile(td / f"out_{sr}.f32", dtype=np.float32).reshape(-1, 2).T
    py  = apply_poise_eq_time_domain(inp, parity_mid, parity_side, sample_rate=sr)

    max_wav_diff = float(np.max(np.abs(sw - py)))

    sw_m = 0.5 * (sw[0].astype(np.float64) + sw[1].astype(np.float64))
    sw_s = 0.5 * (sw[0].astype(np.float64) - sw[1].astype(np.float64))
    py_m = 0.5 * (py[0].astype(np.float64) + py[1].astype(np.float64))
    py_s = 0.5 * (py[0].astype(np.float64) - py[1].astype(np.float64))

    w = np.hanning(len(sw_m) - 2048)
    def spec_diff_db(a, b):
        fa = np.abs(np.fft.rfft(a[2048:] * w))
        fb = np.abs(np.fft.rfft(b[2048:] * w))
        mask = fb > (np.max(fb) * 1e-3)
        da = 20.0 * np.log10(np.maximum(fa[mask], 1e-12))
        db = 20.0 * np.log10(np.maximum(fb[mask], 1e-12))
        return float(np.max(np.abs(da - db)))

    m_db = spec_diff_db(sw_m, py_m)
    s_db = spec_diff_db(sw_s, py_s)
    print(f"  [Parity {sr} Hz] max_wav_diff={max_wav_diff:.3e}, max_mid_spec_diff={m_db:.6f} dB, max_side_spec_diff={s_db:.6f} dB")
    assert max_wav_diff < 1e-5, f"Waveform diff too large at {sr} Hz: {max_wav_diff}"
    assert m_db < 1e-4 and s_db < 1e-4, f"Spectral diff >= 1e-4 dB at {sr} Hz: mid={m_db}, side={s_db}"

print("[OK] Self-contained Swift-vs-Python M/S biquad parity passed (< 1e-4 dB at 44.1 kHz & 48 kHz).")
PY

echo ""
echo "=== ALL SLICE 3 LOCKED M/S V2 TESTS PASSED ==="
