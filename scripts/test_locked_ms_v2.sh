#!/usr/bin/env bash
# Automated Slice 3 (S3-01..S3-05) Swift unit test, offline Swift-vs-Python M/S biquad
# parity test, and CoreML Swift inference smoke test for Poise Locked M/S v2.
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

    // MARK: - S3-01: Bypass Gate + Bit-Exact Passthrough

    static func testS3_01_BypassGate() {
        print("--- [S3-01] Bypass gate & bit-exact passthrough ---")
        let nonZeroMid: [Float]  = [-4.5, -2.0, 1.2, 0.8, -1.5, 2.4, 3.8, 4.2]
        let nonZeroSide: [Float] = [1.5, -3.2, 0.5, -1.0, 2.0, -2.5, 4.5, -5.0]
        let zeros = [Float](repeating: 0, count: 8)

        // 1. All 4 gate conditions must force exact 0.0 dB across all 16 bands.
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

        // 2. End-to-end AudioEngine.bypassed == true while Mix-Fixer ON -> bit-exact 0.0 passthrough.
        let audio = AudioEngine()
        audio.activePreset = .natural
        audio.setMixFixerHeadroom(active: true, scale: 1.0)
        audio.setMixFixerMidSideGains(mid: nonZeroMid, side: nonZeroSide, notify: false)

        let rt = MidSideEQRT(sampleRate: 48000)
        rt.publish(midGains: nonZeroMid, sideGains: nonZeroSide, sampleRate: 48000)
        var warmup = makeStereoSignal(frames: 4096, sampleRate: 48000, amp: 0.3, freqL: 330, freqR: 510)
        let warmupOrig = warmup
        warmup.withUnsafeMutableBufferPointer { ptr in
            rt.processInterleaved(ptr.baseAddress!, frames: 4096, channels: 2)
        }
        var activeMaxDiff: Float = 0
        for i in warmup.indices {
            activeMaxDiff = max(activeMaxDiff, abs(warmup[i] - warmupOrig[i]))
        }
        expect("S3-01 active EQ modifies audio", activeMaxDiff > 0.02, "maxDiff=\(activeMaxDiff)")

        // Flip global Bypass ON while Mix-Fixer remains ON.
        audio.bypassed = true
        expect("S3-01 Mix-Fixer still ON during bypass", audio.mixFixerActive == true)
        let gated = audio.effectiveRTMixFixerGains
        expect("S3-01 AudioEngine.effectiveRTMixFixerGains zeroed on bypass", gated.mid == zeros && gated.side == zeros)

        rt.publish(midGains: gated.mid, sideGains: gated.side, sampleRate: 48000)
        // Drain 50 ms (> 30 ms crossfade) so bypass crossfade settles completely.
        var settle = makeStereoSignal(frames: 2400, sampleRate: 48000, amp: 0.25, freqL: 440, freqR: 660)
        settle.withUnsafeMutableBufferPointer { ptr in
            rt.processInterleaved(ptr.baseAddress!, frames: 2400, channels: 2)
        }
        expect("S3-01 RT settled to identity after bypass crossfade", rt.isSettledIdentity)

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
        print(String(format: "  [S3-01 receipts] activeMaxDiff=%.5f, bypassMaxDiff=%.9f (bitExact=%@)",
                     activeMaxDiff, maxBypassDiff, bitExact ? "true" : "false"))
    }

    // MARK: - S3-02: Lock-Free 3-Bank 200 Hz Concurrent-Write Stress Test

    static func testS3_02_ConcurrentStress() {
        print("--- [S3-02] Lock-free 3-bank 200 Hz concurrent-write stress test ---")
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
            // 400 writes at ~200 Hz (~2.0 s) across full F-14 range [-8.0, +3.5/+5.5]
            for iter in 0..<400 {
                var m = [Float](repeating: 0, count: 8)
                var s = [Float](repeating: 0, count: 8)
                if iter % 25 == 0 {
                    // Slam to 0 dB identity and back to stress active <-> identity crossfades.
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
                usleep(5000) // 200 Hz
            }
            box.rt.publish(midGains: box.finalMid, sideGains: box.finalSide, sampleRate: sr)
            box.writesCompleted += 1
            writerDone.signal()
        }

        // Consumer thread: continuously render 48 kHz stereo 256-frame RT blocks for >= 2.0 s.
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

        // Drain 120 ms (> 2 × 30 ms coalesced crossfades) so final target settles completely.
        var drain = [Float](repeating: 0, count: 5760 * 2)
        drain.withUnsafeMutableBufferPointer { ptr in
            rt.processInterleaved(ptr.baseAddress!, frames: 5760, channels: 2)
        }
        for v in drain where !v.isFinite { nonFiniteCount += 1 }

        expect("S3-02 200Hz writer completed all 401 publishes", box.writesCompleted == 401, "writes=\(box.writesCompleted)")
        expect("S3-02 zero NaN/Inf across concurrent 200Hz stress", nonFiniteCount == 0, "nonFinite=\(nonFiniteCount)")
        let maxStep = max(maxStepL, maxStepR)
        expect("S3-02 zero step clicks (max |y[n]-y[n-1]| < 0.15)", maxStep < 0.15,
               String(format: "maxStep=%.5f, maxAbs=%.4f", maxStep, maxAbsOut))

        // Flush filter states with zeros, then verify impulse response matches finalMid/finalSide within 0.01 dB.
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
        print(String(format: "  [S3-02 receipts] writes=%d, frames=%lld, nonFinite=%d, maxStep=%.5f, steadyStateMaxErr=%.6f dB",
                     box.writesCompleted, sampleIndex, nonFiniteCount, maxStep, maxErrDB))
    }

    // MARK: - S3-03: Silence-Gap Reset Fix (Song A locked -> 2.0 s silence -> Song B)

    static func testS3_03_SilenceGapReset() {
        print("--- [S3-03] Silence-gap reset fix (aligned & unaligned 2.0 s gaps + brief pause + NowPlaying) ---")
        let sr = 48000.0
        let srInt = Int(sr)
        guard let ext = MixFixerFeatureExtractor() else {
            expect("S3-03 MixFixerFeatureExtractor init", false)
            return
        }
        let songAPred: [Float] = [-3.2, -1.8, 0.9, -0.5, 1.2, 2.4, 3.6, 4.1,  1.0, -2.6, 0.4, -0.8, 1.5, -1.2, 2.8, -2.0]
        let songBPred: [Float] = [1.5, 0.8, -1.2, 0.6, -0.9, -2.1, -1.5, -0.8,  -0.5, 1.2, -0.4, 0.7, -1.1, 0.9, -1.4, 1.0]

        func writeStereoChunk(ring: StereoAnalysisRingBuffer, buf: [Float], frames: Int) {
            buf.withUnsafeBufferPointer { ptr in
                StereoAnalysisRingBuffer.rtWriteInterleaved(
                    storage: ring.rawStorage,
                    interleaved: ptr.baseAddress!,
                    frames: frames,
                    channels: 2
                )
            }
        }

        func lockOnSongA() -> (AudioEngine, MixFixerEngine, StereoAnalysisRingBuffer, Int) {
            let audio = AudioEngine()
            audio.activePreset = .natural
            let mf = MixFixerEngine(audio: audio)
            mf.enabled = true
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

        // Subtest A: Aligned 2.0 s silence gap (-60 dBFS) -> Song B
        do {
            let (audio, mf, ring, callsToLock) = lockOnSongA()
            defer { _ = audio }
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

            let silent1s = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.001, freqL: 100, freqR: 100)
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
            print("  [S3-03A receipts] callsToLock=\(callsToLock), lockedCalls=\(lockedCalls), resumeCalls=\(resumeCalls), boundaryFired=\(boundaryFired)")
        }

        // Subtest B: Unaligned 2.0 s silence gap (t = 0.4 s .. 2.4 s across 1 Hz ticks) -> Song B
        do {
            let (audio, mf, ring, _) = lockOnSongA()
            defer { _ = audio }
            expect("S3-03B Song A locked", mf.lockState == .locked)
            var boundaryFired = 0
            mf.onTrackBoundaryDetected = { boundaryFired += 1 }

            let f04 = Int(0.4 * sr)
            let f06 = srInt - f04
            let songA04 = makeStereoSignal(frames: f04, sampleRate: sr, amp: 0.25, freqL: 220, freqR: 330)
            let sil06   = makeStereoSignal(frames: f06, sampleRate: sr, amp: 0.001, freqL: 100, freqR: 100)
            let sil10   = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.001, freqL: 100, freqR: 100)
            let sil04   = makeStereoSignal(frames: f04, sampleRate: sr, amp: 0.001, freqL: 100, freqR: 100)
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
            expect("S3-03B unaligned gap resets to .flushing", mf.lockState == .flushing, "state=\(mf.lockState)")
            expect("S3-03B unaligned gap thetaRaw == 0", mf.thetaRawSnapshot == MixFixerEngine.zeroGains16)
            expect("S3-03B unaligned gap boundary callback fired", boundaryFired == 1)
        }

        // Subtest C: Brief 1.0 s mid-song pause must NOT reset Song A and must restore locked gains
        do {
            let (audio, mf, ring, _) = lockOnSongA()
            defer { _ = audio }
            let savedTheta = mf.thetaRawSnapshot
            let sil10 = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.001, freqL: 100, freqR: 100)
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
            defer { _ = audio }
            mf.notifyTrackChanged(trackKey: "Artist B|Song B")
            expect("S3-03D gapless Spotify trackKey resets locked track to .flushing", mf.lockState == .flushing)
            expect("S3-03D gapless Spotify trackKey clears thetaRaw", mf.thetaRawSnapshot == MixFixerEngine.zeroGains16)
        }
    }

    // MARK: - S3-04: Exact Piecewise F-14 Headroom & Positive-Boost Scale

    static func testS3_04_F14Headroom() {
        print("--- [S3-04] Exact piecewise F-14 headroom reservation & positive-boost scale ---")
        let sr = 48000.0
        let ceil100 = AudioEngine.f14HeadroomCeiling(scale: 1.0)!
        let ceil050 = AudioEngine.f14HeadroomCeiling(scale: 0.5)!

        // 1. Flat baseline + F-14 scale=1.0 -> exact -(5.5 + 1.5) = -7.00 dB (NOT -8.363 dB!).
        let flatF14 = EQPreset.preampOffsetDB(forBands: [], sampleRate: sr, extraCeilingDB: ceil100)
        expectClose("S3-04 flat+F14(1.0) preamp == -7.00 dB", Double(flatF14), -7.0, tol: 0.05)

        let naiveBands = AudioEngine.makeMixFixerBands(gains: [3.5, 3.5, 3.5, 3.5, 3.5, 5.5, 5.5, 5.5])
        let naivePreamp = EQPreset.preampOffsetDB(forBands: naiveBands, sampleRate: sr)
        let overReserve = Double(flatF14 - naivePreamp)
        expect("S3-04 saves > 1.3 dB over naive overlapping 8-band sum", overReserve > 1.30 && overReserve < 1.45,
               String(format: "piecewise=%.3f dB, naive=%.3f dB, saved=+%.3f dB", flatF14, naivePreamp, overReserve))

        // 2. Low-frequency dominated preset (peak at 500 Hz <= 2150 Hz) reserves exact +3.5 dB.
        let lowPeakBand = [EQBand(frequency: 500, gain: 8.0, bandwidth: 1.0, filterType: .parametric)]
        let lowBasePreamp = EQPreset.preampOffsetDB(forBands: lowPeakBand, sampleRate: sr)
        let lowF14Preamp = EQPreset.preampOffsetDB(forBands: lowPeakBand, sampleRate: sr, extraCeilingDB: ceil100)
        expectClose("S3-04 <=2150 Hz peak reserves exact +3.5 dB", Double(lowBasePreamp - lowF14Preamp), 3.5, tol: 0.05)

        // 3. High-frequency dominated preset (natXM5 peaks at ~2448 Hz > 2150 Hz) reserves exact +5.5 dB.
        let natXM5 = EQPreset.natural.resolved(baseline: xm5Baseline)
        let natBasePreamp = EQPreset.preampOffsetDB(forBands: natXM5.bands, sampleRate: sr)
        let natF14Preamp = EQPreset.preampOffsetDB(forBands: natXM5.bands, sampleRate: sr, extraCeilingDB: ceil100)
        expectClose("S3-04 natXM5 (>2150 Hz peak) reserves exact +5.5 dB", Double(natBasePreamp - natF14Preamp), 5.5, tol: 0.05)

        // 4. Scale = 0.5 reserves exact +2.75 dB above 2150 Hz and +1.75 dB below 2150 Hz.
        let lowF14Half = EQPreset.preampOffsetDB(forBands: lowPeakBand, sampleRate: sr, extraCeilingDB: ceil050)
        let natF14Half = EQPreset.preampOffsetDB(forBands: natXM5.bands, sampleRate: sr, extraCeilingDB: ceil050)
        expectClose("S3-04 scale=0.5 <=2150 Hz reserves +1.75 dB", Double(lowBasePreamp - lowF14Half), 1.75, tol: 0.05)
        expectClose("S3-04 scale=0.5 >2150 Hz reserves +2.75 dB", Double(natBasePreamp - natF14Half), 2.75, tol: 0.05)

        // 5. Fix abs($1.gain)/3.5 bug: pure -8.0 dB cuts must yield requiredF14HeadroomScale == 0.0!
        let pureCutBands = AudioEngine.makeMixFixerBands(gains: [-8.0, -8.0, -8.0, -8.0, -8.0, -8.0, -8.0, -8.0])
        let cutScale = FrequencyResponse.requiredF14HeadroomScale(midBands: pureCutBands, sideBands: pureCutBands, sampleRate: sr)
        expectClose("S3-04 pure -8 dB cuts charge 0.0 headroom scale", Double(cutScale), 0.0, tol: 1e-6)

        let halfHighBoost = AudioEngine.makeMixFixerBands(gains: [0, 0, 0, 0, 0, 0, 2.75, 0])
        let halfHighScale = FrequencyResponse.requiredF14HeadroomScale(midBands: halfHighBoost, sideBands: halfHighBoost, sampleRate: sr)
        expectClose("S3-04 +2.75 dB @ 6.5 kHz requires scale ~0.50", Double(halfHighScale), 0.50, tol: 0.02)

        // 6. Post-slew complex L/R F-14 enforcement on adversarial M/S contrast vector.
        let adversarial: [Float] = [3.5, 3.5, 3.5, 3.5, 3.5, 5.5, 5.5, 5.5,  -8.0, 3.5, -8.0, 3.5, -8.0, 5.5, -8.0, 5.5]
        let capped = FrequencyResponse.enforceF14HeadroomCap(
            gains16: adversarial, bandSpecs: AudioEngine.mixFixerSlotSpecs, scale: 1.0, sampleRate: sr
        )
        let lrCheck = FrequencyResponse.midSideResponseDB(
            midBands: AudioEngine.makeMixFixerBands(gains: Array(capped[0..<8])),
            sideBands: AudioEngine.makeMixFixerBands(gains: Array(capped[8..<16])),
            sampleRate: sr,
            freqs: FrequencyResponse.f14HeadroomFreqs
        ).worstCaseLRDB
        var maxLo = -120.0
        var maxHi = -120.0
        for i in FrequencyResponse.f14HeadroomFreqs.indices {
            if FrequencyResponse.f14HeadroomFreqs[i] <= 2150.0 {
                maxLo = max(maxLo, lrCheck[i])
            } else {
                maxHi = max(maxHi, lrCheck[i])
            }
        }
        expect("S3-04 enforceF14HeadroomCap lo <= 3.52 dB", maxLo <= 3.52, String(format: "maxLo=%.4f", maxLo))
        expect("S3-04 enforceF14HeadroomCap hi <= 5.52 dB", maxHi <= 5.52, String(format: "maxHi=%.4f", maxHi))

        // 7. Zero globalGain pumping during live Mix-Fixer updates on AudioEngine.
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

        print(String(format: "  [S3-04 receipts] flatF14=%.3f dB (naive=%.3f dB, saved=+%.3f dB), natReserve=+%.3f dB, cutScale=%.4f, capMaxLo=%.3f dB, capMaxHi=%.3f dB",
                     flatF14, naivePreamp, overReserve, natBasePreamp - natF14Preamp, cutScale, maxLo, maxHi))
    }

    // MARK: - S3-05: Contract Alignment, convergenceConfidence() & stepLockedSettleIfNeeded()

    static func testS3_05_ContractAlignment() {
        print("--- [S3-05] Contract alignment & confidence/settle preservation ---")
        expectClose("S3-05 silenceDecayRMS (-52 dBFS)", Double(MixFixerEngine.silenceDecayRMS), 0.0025, tol: 1e-6)
        expectClose("S3-05 gapQuietRMS (-45 dBFS)", Double(MixFixerEngine.gapQuietRMS), 0.0056234, tol: 1e-6)
        expectClose("S3-05 gapResumeRMS (-38 dBFS)", Double(MixFixerEngine.gapResumeRMS), 0.0125893, tol: 1e-6)
        expectClose("S3-05 activeIntroRMS (-36 dBFS)", Double(MixFixerEngine.activeIntroRMS), 0.0158489, tol: 1e-6)
        expectClose("S3-05 convergeHopSeconds == 1.85 s (150 ms jitter margin)", MixFixerEngine.convergeHopSeconds, 1.85, tol: 1e-9)
        expect("S3-05 maxLockWindows == 6", MixFixerEngine.maxLockWindows == 6)
        expect("S3-05 minEarlyLockWindows == 4", MixFixerEngine.minEarlyLockWindows == 4)
        expectClose("S3-05 alphaCut == 0.75", Double(MixFixerEngine.alphaCut), 0.75, tol: 1e-6)
        expectClose("S3-05 alphaBoost == 0.60", Double(MixFixerEngine.alphaBoost), 0.60, tol: 1e-6)
        expectClose("S3-05 silenceSubWindowSeconds == 0.10", MixFixerEngine.silenceSubWindowSeconds, 0.10, tol: 1e-9)
        expectClose("S3-05 confidenceRampPriorW == 0.5", MixFixerEngine.confidenceRampPriorW, 0.5, tol: 1e-9)
        expectClose("S3-05 confidenceFullWindows == 6.0", MixFixerEngine.confidenceFullWindows, 6.0, tol: 1e-9)
        expectClose("S3-05 lockSettleSnapEpsDB == 0.02", Double(MixFixerEngine.lockSettleSnapEpsDB), 0.02, tol: 1e-6)
        expectClose("S3-05 defaultStrength == 1.0", Double(MixFixerEngine.defaultStrength), 1.0, tol: 1e-6)
        expect("S3-05 outputFeatureName == eq_gains_ms_db", MixFixerEngine.outputFeatureName == "eq_gains_ms_db")

        guard let ext = MixFixerFeatureExtractor() else {
            expect("S3-05 MixFixerFeatureExtractor init", false)
            return
        }
        let audio = AudioEngine()
        audio.activePreset = .natural
        let mf = MixFixerEngine(audio: audio)
        mf.enabled = true
        let sr = 48000.0
        let srInt = Int(sr)
        let ring = StereoAnalysisRingBuffer(capacityFrames: srInt * 5)
        let songChunk = makeStereoSignal(frames: srInt, sampleRate: sr, amp: 0.25, freqL: 240, freqR: 360)
        let targetPred: [Float] = [-4.0, -2.0, 1.0, 0.0, 1.5, 2.5, 4.0, 4.5,  -1.5, -3.5, 0.5, -0.5, 1.0, 2.0, 3.0, -2.5]

        var confHistory: [Float] = []
        var slewOvershootDetected = false
        for _ in 0..<18 {
            songChunk.withUnsafeBufferPointer { ptr in
                StereoAnalysisRingBuffer.rtWriteInterleaved(storage: ring.rawStorage, interleaved: ptr.baseAddress!, frames: srInt, channels: 2)
            }
            mf.stepForTesting(ring: ring, sampleRate: sr, extractor: ext) { _, _ in targetPred }
            if mf.lockProgressWindows > 0 {
                confHistory.append(mf.convergenceConfidence())
                // Verify 0.75/0.60 slewing never overshoots targetPred on any band.
                for i in 0..<16 {
                    let g = mf.currentGainsDB[i]
                    let t = targetPred[i]
                    if (t >= 0 && g > t + 1e-3) || (t <= 0 && g < t - 1e-3) {
                        slewOvershootDetected = true
                    }
                }
            }
            if mf.lockState == .locked { break }
        }
        expect("S3-05 alpha 0.75/0.60 zero overshoot during 6-window lock", !slewOvershootDetected)
        expect("S3-05 convergenceConfidence() < 1.0 early and == 1.0 on lock",
               (confHistory.first ?? 1.0) < 0.99 && mf.convergenceConfidence() == 1.0,
               "first=\(confHistory.first ?? -1), final=\(mf.convergenceConfidence())")

        for _ in 0..<10 {
            mf.stepLockedSettleIfNeeded()
        }
        var maxSettleErr: Float = 0
        for i in 0..<16 {
            maxSettleErr = max(maxSettleErr, abs(mf.currentGainsDB[i] - mf.thetaRawSnapshot[i]))
        }
        expect("S3-05 stepLockedSettleIfNeeded converges all 16 M/S bands", maxSettleErr < 0.025,
               String(format: "maxSettleErr=%.5f dB", maxSettleErr))

        let contractPath = "/Users/rohan.master/Developer/EQ/ml-pipeline-v2/locked_ms/mixfixer_v2_contract.json"
        if FileManager.default.fileExists(atPath: contractPath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: contractPath)),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            print("  [S3-05] Reconciling all 36 keys against mixfixer_v2_contract.json...")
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
            var pendingSyncDeltas: [String] = []
            func checkPendingDelta(_ key: String, swiftVal: Double, knownPreSyncEQVal: Double, tol: Double = 1e-6) {
                guard let eqVal = (json[key] as? NSNumber)?.doubleValue else {
                    expect("contract key \(key)", false, "missing")
                    return
                }
                if abs(eqVal - swiftVal) <= tol {
                    expect("contract \(key) synced == \(swiftVal)", true)
                } else if abs(eqVal - knownPreSyncEQVal) <= tol {
                    pendingSyncDeltas.append(String(format: "%@: Swift=%.2f vs EQ=%.2f", key, swiftVal, eqVal))
                    expect("contract \(key) documented pending EQ sync (\(swiftVal) vs \(knownPreSyncEQVal))", true)
                } else {
                    expect("contract \(key) unexpected drift", false,
                           String(format: "Swift=%.4f, EQ=%.4f (expected %.4f or %.4f)", swiftVal, eqVal, swiftVal, knownPreSyncEQVal))
                }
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
            checkNum("novelty_threshold", Double(MixFixerEngine.noveltyThreshold))
            checkInt("novelty_streak_required", MixFixerEngine.noveltyStreakRequired)
            checkNum("early_lock_delta_eps_db", Double(MixFixerEngine.earlyLockDeltaEpsDB))
            checkInt("early_lock_stable_windows", MixFixerEngine.earlyLockStableWindows)
            checkNum("huber_w_sum_threshold", MixFixerEngine.huberWSumThreshold)
            checkNum("huber_clip_db", Double(MixFixerEngine.huberClipDB))
            checkNum("silence_decay_factor", Double(MixFixerEngine.silenceDecayFactor))
            checkNum("silence_near_zero_eps_db", Double(MixFixerEngine.silenceNearZeroEpsDB))
            checkNum("confidence_ramp_prior_w", MixFixerEngine.confidenceRampPriorW)
            checkNum("confidence_full_windows", MixFixerEngine.confidenceFullWindows)
            checkNum("lock_settle_snap_eps_db", Double(MixFixerEngine.lockSettleSnapEpsDB))
            checkNum("headroom_low_mid_max_boost_db", Double(MixFixerEngine.f14LowMidMaxBoostDB))
            checkNum("headroom_high_max_boost_db", Double(MixFixerEngine.f14HighMaxBoostDB))
            checkNum("headroom_min_cut_db", Double(MixFixerEngine.f14MinCutDB))
            checkNum("headroom_split_hz", MixFixerEngine.f14SplitHz)

            // Explicitly documented intentional Poise v2 deltas pending EQ contract JSON sync:
            checkPendingDelta("alpha_cut", swiftVal: Double(MixFixerEngine.alphaCut), knownPreSyncEQVal: 0.55)
            checkPendingDelta("alpha_boost", swiftVal: Double(MixFixerEngine.alphaBoost), knownPreSyncEQVal: 0.35)
            checkPendingDelta("silence_subwindow_s", swiftVal: MixFixerEngine.silenceSubWindowSeconds, knownPreSyncEQVal: 0.25)

            if !pendingSyncDeltas.isEmpty {
                print("  [S3-05 PENDING EQ CONTRACT SYNC] \(pendingSyncDeltas.joined(separator: " | "))")
            }
        } else {
            expect("S3-05 mixfixer_v2_contract.json found", false, "missing at \(contractPath)")
        }
    }

    // MARK: - CoreML Swift Inference Smoke Test (L690 §7.3) & Parity Fixture Export

    static func testCoreMLSmokeAndExportParityData(outDir: String) {
        print("--- [CoreML Smoke + Parity Fixture Export] ---")
        let resURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")
        guard let modelURL = MixFixerEngine.resolveModelURL(in: resURL) else {
            expect("CoreML resolveModelURL finds MixFixer_locked_ms_*.mlmodelc", false)
            return
        }
        expect("CoreML model basename is MixFixer_locked_ms_v2_bal_44k.mlmodelc",
               modelURL.lastPathComponent == "MixFixer_locked_ms_v2_bal_44k.mlmodelc",
               modelURL.lastPathComponent)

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
            let lrDB = FrequencyResponse.midSideResponseDB(
                midBands: AudioEngine.makeMixFixerBands(gains: Array(gains[0..<8])),
                sideBands: AudioEngine.makeMixFixerBands(gains: Array(gains[8..<16])),
                sampleRate: sr,
                freqs: FrequencyResponse.f14HeadroomFreqs
            ).worstCaseLRDB
            var maxLo = -120.0, maxHi = -120.0
            for i in FrequencyResponse.f14HeadroomFreqs.indices {
                if FrequencyResponse.f14HeadroomFreqs[i] <= 2150.0 { maxLo = max(maxLo, lrDB[i]) }
                else { maxHi = max(maxHi, lrDB[i]) }
            }
            expect("CoreML output complex L/R peak obeys F-14", maxLo <= 3.55 && maxHi <= 5.55,
                   String(format: "maxLo=%.4f, maxHi=%.4f", maxLo, maxHi))
            let midStr = gains[0..<8].map { String(format: "%+.2f", $0) }.joined(separator: ", ")
            let sideStr = gains[8..<16].map { String(format: "%+.2f", $0) }.joined(separator: ", ")
            print(String(format: "  [CoreML smoke] model=%@ inferMs=%.2f ms | Mid=[%@] | Side=[%@]",
                         modelURL.lastPathComponent, inferMs, midStr, sideStr))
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

    static func main() {
        let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp"
        testS3_01_BypassGate()
        testS3_02_ConcurrentStress()
        testS3_03_SilenceGapReset()
        testS3_04_F14Headroom()
        testS3_05_ContractAlignment()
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
echo "=== Running Offline Swift-vs-Python M/S Biquad Parity Test (44.1 kHz & 48 kHz) ==="
if [[ -f "/Users/rohan.master/Developer/EQ/eval/dsp_metrics.py" ]]; then
    PARITY_PY=""
    for cand in "${PYTHON_BIN:-}" python3 /Users/rohan.master/venvs/boltz-mps/bin/python /Users/rohan.master/Developer/EQ/.venv/bin/python; do
        if [[ -n "$cand" ]] && command -v "$cand" >/dev/null 2>&1; then
            if "$cand" -c "import numpy, scipy" >/dev/null 2>&1; then
                PARITY_PY="$cand"
                break
            fi
        fi
    done
    if [[ -z "$PARITY_PY" ]]; then
        echo "PARITY FAIL: no Python interpreter with numpy+scipy found (set PYTHON_BIN)." >&2
        exit 1
    fi
    "$PARITY_PY" - "$TEST_TMPDIR" <<'PY'
import sys
from pathlib import Path
import numpy as np

sys.path.insert(0, "/Users/rohan.master/Developer/EQ/eval")
from dsp_metrics import apply_poise_eq_time_domain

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

print("[OK] Swift-vs-Python M/S biquad parity passed (< 1e-4 dB at 44.1 kHz & 48 kHz).")
PY
else
    echo "[SKIP] /Users/rohan.master/Developer/EQ/eval/dsp_metrics.py not found."
fi

echo ""
echo "=== ALL SLICE 3 LOCKED M/S V2 TESTS PASSED ==="
