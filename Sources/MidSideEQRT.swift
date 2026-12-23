import Foundation
import Synchronization

/// Zero-ARC, lock-free 3-bank (triple-buffered) real-time 16-band Mid/Side RBJ biquad cascade.
///
/// Runs directly on the Core Audio render thread (`renderFromRTContext`) with:
///   - Zero heap allocations, zero locks, zero Swift ARC traffic on RT threads.
///   - Exact pure constant-Q RBJ cookbook coefficients in `Float64` (`Double`) DF2T state
///     (NO Apple prewarp; 1:1 parity with `dsp_metrics.py:apply_poise_eq_time_domain`).
///   - Provably race-free **3-bank triple-buffered** SPSC handoff (`{writerIdx, mailbox, readerIdx}`
///     is always a permutation of `{0, 1, 2}` via `.acquiringAndReleasing` atomic exchange), so
///     60–200 Hz `@MainActor` slider drags or rapid bypass toggles never tear live IIR poles.
///   - Clean DF2T state reset + 512-sample (`~10.7 ms @ 48 kHz`) historical `(M, S)` pre-roll
///     priming before each 30 ms raised-cosine crossfade (`active -> next`), preventing cold-state
///     transients and step clicks.
///   - Exact bit-transparent (`0.0` sample-for-sample diff) passthrough whenever all 16 gains are
///     `0.0 dB` (`activeIsIdentity && fadeLength == 0`), avoiding even 1-ULP Float32 M/S roundtrip error.
final class MidSideEQRT: @unchecked Sendable {
    static let perChannelBandCount = 8
    static let totalBandCount = 16
    static let bankCount = 3
    static let crossfadeSeconds: Double = 0.030
    static let historyCapacity = 512
    static let historyMask = historyCapacity - 1

    struct BandGeometry: Sendable {
        let freq: Double
        let filterType: EQBand.FilterType
        let bandwidthOctaves: Double
    }

    /// Fixed 8 Mix-Fixer mastering bands matching `MixFixerEngine.bandSpecs` & `dsp_metrics.py` 1:1.
    static let bandGeometries: [BandGeometry] = [
        BandGeometry(freq: 50.0,    filterType: .lowShelf,   bandwidthOctaves: 1.899969),
        BandGeometry(freq: 125.0,   filterType: .parametric, bandwidthOctaves: 1.169925),
        BandGeometry(freq: 280.0,   filterType: .parametric, bandwidthOctaves: 1.009759),
        BandGeometry(freq: 650.0,   filterType: .parametric, bandwidthOctaves: 1.009759),
        BandGeometry(freq: 1500.0,  filterType: .parametric, bandwidthOctaves: 1.009759),
        BandGeometry(freq: 3200.0,  filterType: .parametric, bandwidthOctaves: 0.944821),
        BandGeometry(freq: 6500.0,  filterType: .parametric, bandwidthOctaves: 0.887618),
        BandGeometry(freq: 11000.0, filterType: .highShelf,  bandwidthOctaves: 1.899969),
    ]

    /// Normalized `Float64` RBJ biquad coefficients (`b0/a0 ... a2/a0`).
    struct BiquadCoeffs: Sendable {
        var b0: Double
        var b1: Double
        var b2: Double
        var a1: Double
        var a2: Double
        var isActive: Bool

        static let identity = BiquadCoeffs(b0: 1.0, b1: 0.0, b2: 0.0, a1: 0.0, a2: 0.0, isActive: false)

        /// Pure constant-Q RBJ Audio EQ Cookbook coefficients matching `dsp_metrics.py` verbatim.
        static func rbj(
            freqHz: Double,
            gainDB: Double,
            bandwidthOctaves: Double,
            filterType: EQBand.FilterType,
            sampleRate: Double
        ) -> BiquadCoeffs {
            guard sampleRate > 0, freqHz > 0, freqHz < sampleRate * 0.499 else {
                return .identity
            }
            guard gainDB.isFinite, abs(gainDB) > 1e-6 else {
                return .identity
            }

            let clampedGain = min(18.0, max(-18.0, gainDB))
            let isShelf = (filterType == .lowShelf || filterType == .highShelf)
            let q: Double
            if isShelf {
                q = 1.0 / 2.0.squareRoot()
            } else {
                let n = max(bandwidthOctaves, 0.05)
                let twoN = pow(2.0, n)
                q = sqrt(twoN) / (twoN - 1.0)
            }

            let A = pow(10.0, clampedGain / 40.0)
            let w0 = 2.0 * Double.pi * freqHz / sampleRate
            let cosw0 = cos(w0)
            let sinw0 = sin(w0)
            let alpha = sinw0 / (2.0 * q)

            let b0, b1, b2, a0, a1, a2: Double
            switch filterType {
            case .parametric:
                b0 = 1.0 + alpha * A
                b1 = -2.0 * cosw0
                b2 = 1.0 - alpha * A
                a0 = 1.0 + alpha / A
                a1 = -2.0 * cosw0
                a2 = 1.0 - alpha / A
            case .lowShelf:
                let sq = 2.0 * sqrt(A) * alpha
                b0 = A * ((A + 1.0) - (A - 1.0) * cosw0 + sq)
                b1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * cosw0)
                b2 = A * ((A + 1.0) - (A - 1.0) * cosw0 - sq)
                a0 = (A + 1.0) + (A - 1.0) * cosw0 + sq
                a1 = -2.0 * ((A - 1.0) + (A + 1.0) * cosw0)
                a2 = (A + 1.0) + (A - 1.0) * cosw0 - sq
            case .highShelf:
                let sq = 2.0 * sqrt(A) * alpha
                b0 = A * ((A + 1.0) + (A - 1.0) * cosw0 + sq)
                b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cosw0)
                b2 = A * ((A + 1.0) + (A - 1.0) * cosw0 - sq)
                a0 = (A + 1.0) - (A - 1.0) * cosw0 + sq
                a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cosw0)
                a2 = (A + 1.0) - (A - 1.0) * cosw0 - sq
            case .lowPass, .highPass:
                return .identity
            }

            guard a0.isFinite, abs(a0) > 1e-18 else { return .identity }
            let invA0 = 1.0 / a0
            return BiquadCoeffs(
                b0: b0 * invA0,
                b1: b1 * invA0,
                b2: b2 * invA0,
                a1: a1 * invA0,
                a2: a2 * invA0,
                isActive: true
            )
        }
    }

    /// `Float64` Direct Form II Transposed filter delay state.
    struct BiquadState: Sendable {
        var z1: Double
        var z2: Double

        static let zero = BiquadState(z1: 0.0, z2: 0.0)
    }

    /// Raw heap-allocated C-layout storage touched directly by the RT render callback
    /// with zero Swift class references or ARC traffic.
    struct Storage: ~Copyable {
        // Shared triple-buffered banks (indices 0, 1, 2).
        // Each bank owns 16 contiguous BiquadCoeffs: 0..<8 Mid, 8..<16 Side.
        let bankCoeffs: UnsafeMutablePointer<BiquadCoeffs>
        let bankIsIdentity: UnsafeMutablePointer<UInt8>
        let bankSampleRate: UnsafeMutablePointer<Double>

        // Lock-free triple-buffer mailbox: bits 0..1 = ready bank index (0..2), bit 2 = dirty flag.
        // Invariant: {writerIdx, mailbox & 0x3, readerIdx} is ALWAYS a permutation of {0, 1, 2}.
        let mailbox: Atomic<UInt32>

        // Exclusively owned by single writer thread (`publish`).
        var writerIdx: Int

        // Exclusively owned by RT audio render thread (`rtProcessInterleaved`).
        var readerIdx: Int
        let activeCoeffs: UnsafeMutablePointer<BiquadCoeffs>
        var activeIsIdentity: Bool
        var activeSampleRate: Double
        let activeStates: UnsafeMutablePointer<BiquadState>
        let nextStates: UnsafeMutablePointer<BiquadState>
        var fadePos: Int
        var fadeLength: Int
        let historyM: UnsafeMutablePointer<Double>
        let historyS: UnsafeMutablePointer<Double>
        var historyWritePos: Int
        var historyCount: Int

        init(sampleRate: Double) {
            let sr = sampleRate > 0 ? sampleRate : 48000.0

            let totalBankCoeffs = MidSideEQRT.bankCount * MidSideEQRT.totalBandCount
            let bCoeffs = UnsafeMutablePointer<BiquadCoeffs>.allocate(capacity: totalBankCoeffs)
            bCoeffs.initialize(repeating: .identity, count: totalBankCoeffs)

            let bIdent = UnsafeMutablePointer<UInt8>.allocate(capacity: MidSideEQRT.bankCount)
            bIdent.initialize(repeating: 1, count: MidSideEQRT.bankCount)

            let bSR = UnsafeMutablePointer<Double>.allocate(capacity: MidSideEQRT.bankCount)
            bSR.initialize(repeating: sr, count: MidSideEQRT.bankCount)

            let aCoeffs = UnsafeMutablePointer<BiquadCoeffs>.allocate(capacity: MidSideEQRT.totalBandCount)
            aCoeffs.initialize(repeating: .identity, count: MidSideEQRT.totalBandCount)

            let aStates = UnsafeMutablePointer<BiquadState>.allocate(capacity: MidSideEQRT.totalBandCount)
            aStates.initialize(repeating: .zero, count: MidSideEQRT.totalBandCount)

            let nStates = UnsafeMutablePointer<BiquadState>.allocate(capacity: MidSideEQRT.totalBandCount)
            nStates.initialize(repeating: .zero, count: MidSideEQRT.totalBandCount)

            let hM = UnsafeMutablePointer<Double>.allocate(capacity: MidSideEQRT.historyCapacity)
            hM.initialize(repeating: 0.0, count: MidSideEQRT.historyCapacity)

            let hS = UnsafeMutablePointer<Double>.allocate(capacity: MidSideEQRT.historyCapacity)
            hS.initialize(repeating: 0.0, count: MidSideEQRT.historyCapacity)

            self.bankCoeffs = bCoeffs
            self.bankIsIdentity = bIdent
            self.bankSampleRate = bSR
            // Initial permutation: readerIdx = 0, writerIdx = 1, mailbox = 2 (dirty = 0).
            self.mailbox = Atomic<UInt32>(2)
            self.writerIdx = 1
            self.readerIdx = 0
            self.activeCoeffs = aCoeffs
            self.activeIsIdentity = true
            self.activeSampleRate = sr
            self.activeStates = aStates
            self.nextStates = nStates
            self.fadePos = 0
            self.fadeLength = 0
            self.historyM = hM
            self.historyS = hS
            self.historyWritePos = 0
            self.historyCount = 0
        }
    }

    let rawStorage: UnsafeMutablePointer<Storage>

    init(sampleRate: Double) {
        let ptr = UnsafeMutablePointer<Storage>.allocate(capacity: 1)
        ptr.initialize(to: Storage(sampleRate: sampleRate))
        self.rawStorage = ptr
    }

    deinit {
        let bCoeffs = rawStorage.pointee.bankCoeffs
        let bIdent = rawStorage.pointee.bankIsIdentity
        let bSR = rawStorage.pointee.bankSampleRate
        let aCoeffs = rawStorage.pointee.activeCoeffs
        let aStates = rawStorage.pointee.activeStates
        let nStates = rawStorage.pointee.nextStates
        let hM = rawStorage.pointee.historyM
        let hS = rawStorage.pointee.historyS

        rawStorage.deinitialize(count: 1)
        rawStorage.deallocate()

        bCoeffs.deinitialize(count: Self.bankCount * Self.totalBandCount)
        bCoeffs.deallocate()
        bIdent.deinitialize(count: Self.bankCount)
        bIdent.deallocate()
        bSR.deinitialize(count: Self.bankCount)
        bSR.deallocate()
        aCoeffs.deinitialize(count: Self.totalBandCount)
        aCoeffs.deallocate()
        aStates.deinitialize(count: Self.totalBandCount)
        aStates.deallocate()
        nStates.deinitialize(count: Self.totalBandCount)
        nStates.deallocate()
        hM.deinitialize(count: Self.historyCapacity)
        hM.deallocate()
        hS.deinitialize(count: Self.historyCapacity)
        hS.deallocate()
    }

    /// Wait-free single-writer publish of 8 Mid + 8 Side dB gains at `sampleRate`.
    /// Writes strictly into the writer-owned staging bank (`writerIdx`) and publishes via
    /// atomic swap with the triple-buffer mailbox. Safe to call at 60–200+ Hz concurrently
    /// with `rtProcessInterleaved`.
    func publish(midGains: [Float], sideGains: [Float], sampleRate: Double) {
        let sr = sampleRate > 0 ? sampleRate : 48000.0
        let wIdx = rawStorage.pointee.writerIdx
        let dst = rawStorage.pointee.bankCoeffs.advanced(by: wIdx * Self.totalBandCount)

        var anyActive = false
        for b in 0..<Self.perChannelBandCount {
            let geom = Self.bandGeometries[b]
            let gm = (b < midGains.count && midGains[b].isFinite) ? Double(midGains[b]) : 0.0
            let cm = BiquadCoeffs.rbj(
                freqHz: geom.freq,
                gainDB: gm,
                bandwidthOctaves: geom.bandwidthOctaves,
                filterType: geom.filterType,
                sampleRate: sr
            )
            dst[b] = cm
            if cm.isActive { anyActive = true }

            let gs = (b < sideGains.count && sideGains[b].isFinite) ? Double(sideGains[b]) : 0.0
            let cs = BiquadCoeffs.rbj(
                freqHz: geom.freq,
                gainDB: gs,
                bandwidthOctaves: geom.bandwidthOctaves,
                filterType: geom.filterType,
                sampleRate: sr
            )
            dst[Self.perChannelBandCount + b] = cs
            if cs.isActive { anyActive = true }
        }

        rawStorage.pointee.bankIsIdentity[wIdx] = anyActive ? 0 : 1
        rawStorage.pointee.bankSampleRate[wIdx] = sr

        // Publish staging bank with dirty bit (0x4) and reclaim previous mailbox bank.
        let prev = rawStorage.pointee.mailbox.exchange(UInt32(wIdx) | 0x4, ordering: .acquiringAndReleasing)
        rawStorage.pointee.writerIdx = Int(prev & 0x3)
    }

    /// Convenience helper for offline/test direct processing on interleaved Float32 audio.
    func processInterleaved(_ interleaved: UnsafeMutablePointer<Float>, frames: Int, channels: Int) {
        Self.rtProcessInterleaved(storage: rawStorage, interleaved: interleaved, frames: frames, channels: channels)
    }

    /// Returns whether the RT side has settled at identity (bit-exact passthrough).
    /// Intended for diagnostics/unit tests after processing completes.
    var isSettledIdentity: Bool {
        rawStorage.pointee.fadeLength == 0 && rawStorage.pointee.activeIsIdentity
    }

    // MARK: - Real-Time Audio Path (Zero ARC, Zero Locks, Zero Heap Allocs)

    @inline(__always)
    private static func stepBiquad(
        _ x: Double,
        _ c: BiquadCoeffs,
        _ state: UnsafeMutablePointer<BiquadState>
    ) -> Double {
        let y = c.b0 * x + state.pointee.z1
        state.pointee.z1 = c.b1 * x - c.a1 * y + state.pointee.z2
        state.pointee.z2 = c.b2 * x - c.a2 * y
        return y
    }

    @inline(__always)
    private static func runCascade8(
        _ x: Double,
        coeffs: UnsafeMutablePointer<BiquadCoeffs>,
        states: UnsafeMutablePointer<BiquadState>
    ) -> Double {
        var v = x
        for b in 0..<perChannelBandCount {
            let c = coeffs[b]
            if c.isActive {
                v = stepBiquad(v, c, states.advanced(by: b))
            }
        }
        return v
    }

    @inline(__always)
    private static func zeroStates(_ states: UnsafeMutablePointer<BiquadState>) {
        for i in 0..<totalBandCount {
            states[i] = .zero
        }
    }

    @inline(__always)
    private static func pushHistory(_ storage: UnsafeMutablePointer<Storage>, m: Double, s: Double) {
        let pos = storage.pointee.historyWritePos
        storage.pointee.historyM[pos] = m
        storage.pointee.historyS[pos] = s
        storage.pointee.historyWritePos = (pos + 1) & historyMask
        if storage.pointee.historyCount < historyCapacity {
            storage.pointee.historyCount += 1
        }
    }

    /// Checks triple-buffer mailbox when no crossfade is active, claims the latest published
    /// bank atomically, resets and primes incoming DF2T states from the recent `(M, S)` history
    /// ring, and arms a 30 ms raised-cosine crossfade.
    private static func pollMailboxIfIdle(_ storage: UnsafeMutablePointer<Storage>) {
        guard storage.pointee.fadeLength == 0 else { return }
        let peek = storage.pointee.mailbox.load(ordering: .relaxed)
        guard (peek & 0x4) != 0 else { return }

        // Atomically hand back our previous reader bank and claim the newly published bank.
        let prev = storage.pointee.mailbox.exchange(
            UInt32(storage.pointee.readerIdx),
            ordering: .acquiringAndReleasing
        )
        let newIdx = Int(prev & 0x3)
        storage.pointee.readerIdx = newIdx

        let nextBase = storage.pointee.bankCoeffs.advanced(by: newIdx * totalBandCount)
        let nextIdentity = (storage.pointee.bankIsIdentity[newIdx] != 0)
        let nextSR = storage.pointee.bankSampleRate[newIdx]

        // Sample-rate change: reset all filter states cleanly and commit immediately.
        if nextSR > 0 && abs(nextSR - storage.pointee.activeSampleRate) > 0.5 {
            storage.pointee.activeCoeffs.update(from: nextBase, count: totalBandCount)
            storage.pointee.activeIsIdentity = nextIdentity
            storage.pointee.activeSampleRate = nextSR
            zeroStates(storage.pointee.activeStates)
            zeroStates(storage.pointee.nextStates)
            storage.pointee.historyCount = 0
            storage.pointee.historyWritePos = 0
            storage.pointee.fadePos = 0
            storage.pointee.fadeLength = 0
            return
        }

        // Identity -> Identity: stay on exact bit-transparent fast path.
        if storage.pointee.activeIsIdentity && nextIdentity {
            storage.pointee.fadePos = 0
            storage.pointee.fadeLength = 0
            return
        }

        // Reset incoming DF2T delay states and prime them over historical (M, S) samples
        // strictly preceding the current sample so incoming Bank B starts phase-aligned and warm.
        let nextStates = storage.pointee.nextStates
        zeroStates(nextStates)
        if !nextIdentity {
            let count = storage.pointee.historyCount
            if count > 0 {
                let start = (storage.pointee.historyWritePos - count) & historyMask
                let histM = storage.pointee.historyM
                let histS = storage.pointee.historyS
                let nextMidCoeffs = nextBase
                let nextSideCoeffs = nextBase.advanced(by: perChannelBandCount)
                let nextMidStates = nextStates
                let nextSideStates = nextStates.advanced(by: perChannelBandCount)

                for k in 0..<count {
                    let hi = (start + k) & historyMask
                    _ = runCascade8(histM[hi], coeffs: nextMidCoeffs, states: nextMidStates)
                    _ = runCascade8(histS[hi], coeffs: nextSideCoeffs, states: nextSideStates)
                }
            }
        }

        storage.pointee.fadeLength = max(1, Int((crossfadeSeconds * storage.pointee.activeSampleRate).rounded()))
        storage.pointee.fadePos = 0
    }

    /// Commits the completed crossfade target (`readerIdx`) to `active` and immediately checks
    /// the mailbox for any coalesced updates published during the 30 ms fade.
    private static func finishCrossfade(_ storage: UnsafeMutablePointer<Storage>) {
        let rIdx = storage.pointee.readerIdx
        let nextBase = storage.pointee.bankCoeffs.advanced(by: rIdx * totalBandCount)
        let nextIdentity = (storage.pointee.bankIsIdentity[rIdx] != 0)

        storage.pointee.activeCoeffs.update(from: nextBase, count: totalBandCount)
        storage.pointee.activeIsIdentity = nextIdentity
        if nextIdentity {
            zeroStates(storage.pointee.activeStates)
        } else {
            storage.pointee.activeStates.update(from: storage.pointee.nextStates, count: totalBandCount)
        }
        storage.pointee.fadePos = 0
        storage.pointee.fadeLength = 0

        // Immediately pick up any coalesced write that landed while crossfade was in flight.
        pollMailboxIfIdle(storage)
    }

    /// Real-time in-place interleaved Float32 Mid/Side processor.
    /// Touches ONLY raw pointers inside `storage` — zero ARC, zero locks, zero heap allocations.
    static func rtProcessInterleaved(
        storage: UnsafeMutablePointer<Storage>,
        interleaved: UnsafeMutablePointer<Float>,
        frames: Int,
        channels: Int
    ) {
        guard frames > 0, channels >= 1 else { return }

        pollMailboxIfIdle(storage)

        if channels >= 2 {
            var f = 0
            while f < frames {
                let fadeLen = storage.pointee.fadeLength
                if fadeLen == 0 {
                    if storage.pointee.activeIsIdentity {
                        // Fast path: EXACT bit-transparent passthrough (0.0 diff).
                        // Keep (M, S) history ring warm without touching output samples.
                        while f < frames {
                            let base = f * channels
                            let l = Double(interleaved[base])
                            let r = Double(interleaved[base + 1])
                            pushHistory(storage, m: 0.5 * (l + r), s: 0.5 * (l - r))
                            f += 1
                        }
                        return
                    }

                    // Steady-state active 16-band Mid/Side DF2T cascade.
                    let activeMidCoeffs = storage.pointee.activeCoeffs
                    let activeSideCoeffs = activeMidCoeffs.advanced(by: perChannelBandCount)
                    let activeMidStates = storage.pointee.activeStates
                    let activeSideStates = activeMidStates.advanced(by: perChannelBandCount)

                    while f < frames {
                        let base = f * channels
                        let l = Double(interleaved[base])
                        let r = Double(interleaved[base + 1])
                        let mIn = 0.5 * (l + r)
                        let sIn = 0.5 * (l - r)

                        let mOut = runCascade8(mIn, coeffs: activeMidCoeffs, states: activeMidStates)
                        let sOut = runCascade8(sIn, coeffs: activeSideCoeffs, states: activeSideStates)

                        interleaved[base] = Float(mOut + sOut)
                        interleaved[base + 1] = Float(mOut - sOut)
                        pushHistory(storage, m: mIn, s: sIn)
                        f += 1
                    }
                    return
                }

                // Active 30 ms raised-cosine crossfade: active bank A -> reader bank B.
                let rIdx = storage.pointee.readerIdx
                let activeIsIdent = storage.pointee.activeIsIdentity
                let nextIsIdent = (storage.pointee.bankIsIdentity[rIdx] != 0)
                let activeMidCoeffs = storage.pointee.activeCoeffs
                let activeSideCoeffs = activeMidCoeffs.advanced(by: perChannelBandCount)
                let activeMidStates = storage.pointee.activeStates
                let activeSideStates = activeMidStates.advanced(by: perChannelBandCount)
                let nextMidCoeffs = storage.pointee.bankCoeffs.advanced(by: rIdx * totalBandCount)
                let nextSideCoeffs = nextMidCoeffs.advanced(by: perChannelBandCount)
                let nextMidStates = storage.pointee.nextStates
                let nextSideStates = nextMidStates.advanced(by: perChannelBandCount)

                let invFadeLen = 1.0 / Double(fadeLen)
                var pos = storage.pointee.fadePos
                let endF = min(frames, f + (fadeLen - pos))

                while f < endF {
                    let base = f * channels
                    let l = Double(interleaved[base])
                    let r = Double(interleaved[base + 1])
                    let mIn = 0.5 * (l + r)
                    let sIn = 0.5 * (l - r)

                    let mA = activeIsIdent ? mIn : runCascade8(mIn, coeffs: activeMidCoeffs, states: activeMidStates)
                    let sA = activeIsIdent ? sIn : runCascade8(sIn, coeffs: activeSideCoeffs, states: activeSideStates)
                    let mB = nextIsIdent ? mIn : runCascade8(mIn, coeffs: nextMidCoeffs, states: nextMidStates)
                    let sB = nextIsIdent ? sIn : runCascade8(sIn, coeffs: nextSideCoeffs, states: nextSideStates)

                    let w = 0.5 * (1.0 - cos(Double.pi * Double(pos) * invFadeLen))
                    let mOut = mA + w * (mB - mA)
                    let sOut = sA + w * (sB - sA)

                    interleaved[base] = Float(mOut + sOut)
                    interleaved[base + 1] = Float(mOut - sOut)
                    pushHistory(storage, m: mIn, s: sIn)

                    pos += 1
                    f += 1
                }

                storage.pointee.fadePos = pos
                if pos >= fadeLen {
                    finishCrossfade(storage)
                }
            }
        } else {
            // Mono fallback: apply Mid cascade (0..<8) cleanly with bit-exact identity bypass.
            var f = 0
            while f < frames {
                let fadeLen = storage.pointee.fadeLength
                if fadeLen == 0 {
                    if storage.pointee.activeIsIdentity {
                        while f < frames {
                            pushHistory(storage, m: Double(interleaved[f]), s: 0.0)
                            f += 1
                        }
                        return
                    }
                    let activeMidCoeffs = storage.pointee.activeCoeffs
                    let activeMidStates = storage.pointee.activeStates
                    while f < frames {
                        let mIn = Double(interleaved[f])
                        let mOut = runCascade8(mIn, coeffs: activeMidCoeffs, states: activeMidStates)
                        interleaved[f] = Float(mOut)
                        pushHistory(storage, m: mIn, s: 0.0)
                        f += 1
                    }
                    return
                }

                let rIdx = storage.pointee.readerIdx
                let activeIsIdent = storage.pointee.activeIsIdentity
                let nextIsIdent = (storage.pointee.bankIsIdentity[rIdx] != 0)
                let activeMidCoeffs = storage.pointee.activeCoeffs
                let activeMidStates = storage.pointee.activeStates
                let nextMidCoeffs = storage.pointee.bankCoeffs.advanced(by: rIdx * totalBandCount)
                let nextMidStates = storage.pointee.nextStates

                let invFadeLen = 1.0 / Double(fadeLen)
                var pos = storage.pointee.fadePos
                let endF = min(frames, f + (fadeLen - pos))
                while f < endF {
                    let mIn = Double(interleaved[f])
                    let mA = activeIsIdent ? mIn : runCascade8(mIn, coeffs: activeMidCoeffs, states: activeMidStates)
                    let mB = nextIsIdent ? mIn : runCascade8(mIn, coeffs: nextMidCoeffs, states: nextMidStates)
                    let w = 0.5 * (1.0 - cos(Double.pi * Double(pos) * invFadeLen))
                    interleaved[f] = Float(mA + w * (mB - mA))
                    pushHistory(storage, m: mIn, s: 0.0)
                    pos += 1
                    f += 1
                }
                storage.pointee.fadePos = pos
                if pos >= fadeLen {
                    finishCrossfade(storage)
                }
            }
        }
    }
}
