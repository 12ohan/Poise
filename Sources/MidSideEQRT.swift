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

    /// RT-thread-exclusive mutable state stored behind its own dedicated heap pointer
    /// so every stored property of `Storage` remains immutable `let` (passes ThreadSanitizer
    /// with zero Swift exclusivity access races).
    struct ReaderState {
        var readerIdx: Int
        var activeIsIdentity: Bool
        var activeSampleRate: Double
        var activeGeneration: UInt64
        var fadePos: Int
        var fadeLength: Int
        var historyWritePos: Int
        var historyCount: Int
    }

    /// Raw heap-allocated C-layout storage touched directly by the RT render callback
    /// with zero Swift class references or ARC traffic.
    /// Every stored property is immutable `let` to satisfy Swift's Law of Exclusivity
    /// concurrently across single-writer `publish` and RT `rtProcessInterleaved`.
    struct Storage: ~Copyable {
        // Shared triple-buffered banks (indices 0, 1, 2).
        // Each bank owns 16 contiguous BiquadCoeffs: 0..<8 Mid, 8..<16 Side.
        let bankCoeffs: UnsafeMutablePointer<BiquadCoeffs>
        let bankIsIdentity: UnsafeMutablePointer<UInt8>
        let bankSampleRate: UnsafeMutablePointer<Double>
        let bankGeneration: UnsafeMutablePointer<UInt64>

        // Lock-free triple-buffer mailbox: bits 0..1 = ready bank index (0..2), bit 2 = dirty flag.
        // Invariant: {writerIdx, mailbox & 0x3, readerIdx} is ALWAYS a permutation of {0, 1, 2}.
        let mailbox: Atomic<UInt32>

        // Generation-tagged atomic settled state: `(generation << 1) | (isSettledIdentity ? 1 : 0)`.
        // Written with `.releasing` by RT thread and read with `.acquiring` off-RT for TSan-clean
        // bypass deferral (`H1`) and diagnostics.
        let settledState: Atomic<UInt64>

        // Exclusively owned by RT audio render thread (`rtProcessInterleaved`).
        // Always bind `let rs = storage.pointee.readerState` to a local before mutating `rs.pointee`.
        let readerState: UnsafeMutablePointer<ReaderState>
        let activeCoeffs: UnsafeMutablePointer<BiquadCoeffs>
        let activeStates: UnsafeMutablePointer<BiquadState>
        let nextStates: UnsafeMutablePointer<BiquadState>
        let historyM: UnsafeMutablePointer<Double>
        let historyS: UnsafeMutablePointer<Double>

        init(sampleRate: Double) {
            let sr = sampleRate > 0 ? sampleRate : 48000.0

            let totalBankCoeffs = MidSideEQRT.bankCount * MidSideEQRT.totalBandCount
            let bCoeffs = UnsafeMutablePointer<BiquadCoeffs>.allocate(capacity: totalBankCoeffs)
            bCoeffs.initialize(repeating: .identity, count: totalBankCoeffs)

            let bIdent = UnsafeMutablePointer<UInt8>.allocate(capacity: MidSideEQRT.bankCount)
            bIdent.initialize(repeating: 1, count: MidSideEQRT.bankCount)

            let bSR = UnsafeMutablePointer<Double>.allocate(capacity: MidSideEQRT.bankCount)
            bSR.initialize(repeating: sr, count: MidSideEQRT.bankCount)

            let bGen = UnsafeMutablePointer<UInt64>.allocate(capacity: MidSideEQRT.bankCount)
            bGen.initialize(repeating: 0, count: MidSideEQRT.bankCount)

            let rsPtr = UnsafeMutablePointer<ReaderState>.allocate(capacity: 1)
            rsPtr.initialize(to: ReaderState(
                readerIdx: 0,
                activeIsIdentity: true,
                activeSampleRate: sr,
                activeGeneration: 0,
                fadePos: 0,
                fadeLength: 0,
                historyWritePos: 0,
                historyCount: 0
            ))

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
            self.bankGeneration = bGen
            // Initial permutation: readerIdx = 0, writerIdx = 1, mailbox = 2 (dirty = 0).
            self.mailbox = Atomic<UInt32>(2)
            // Initial settled state: generation 0, identity = true.
            self.settledState = Atomic<UInt64>(MidSideEQRT.packSettledState(generation: 0, isIdentity: true))
            self.readerState = rsPtr
            self.activeCoeffs = aCoeffs
            self.activeStates = aStates
            self.nextStates = nStates
            self.historyM = hM
            self.historyS = hS
        }
    }

    let rawStorage: UnsafeMutablePointer<Storage>

    // Exclusively owned by single writer thread (`publish`).
    private var writerIdx: Int = 1
    private var publishGeneration: UInt64 = 0

    init(sampleRate: Double) {
        let ptr = UnsafeMutablePointer<Storage>.allocate(capacity: 1)
        ptr.initialize(to: Storage(sampleRate: sampleRate))
        self.rawStorage = ptr
    }

    deinit {
        let bCoeffs = rawStorage.pointee.bankCoeffs
        let bIdent = rawStorage.pointee.bankIsIdentity
        let bSR = rawStorage.pointee.bankSampleRate
        let bGen = rawStorage.pointee.bankGeneration
        let rsPtr = rawStorage.pointee.readerState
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
        bGen.deinitialize(count: Self.bankCount)
        bGen.deallocate()
        rsPtr.deinitialize(count: 1)
        rsPtr.deallocate()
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

    @inline(__always)
    static func packSettledState(generation: UInt64, isIdentity: Bool) -> UInt64 {
        (generation << 1) | (isIdentity ? 1 : 0)
    }

    /// Wait-free single-writer publish of 8 Mid + 8 Side dB gains at `sampleRate`.
    /// Writes strictly into the writer-owned staging bank (`writerIdx`) and publishes via
    /// atomic swap with the triple-buffer mailbox. Returns the monotonic publish generation.
    /// Safe to call at 60–200+ Hz concurrently with `rtProcessInterleaved`.
    @discardableResult
    func publish(midGains: [Float], sideGains: [Float], sampleRate: Double) -> UInt64 {
        let sr = sampleRate > 0 ? sampleRate : 48000.0
        let wIdx = writerIdx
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

        publishGeneration &+= 1
        let gen = publishGeneration
        rawStorage.pointee.bankIsIdentity[wIdx] = anyActive ? 0 : 1
        rawStorage.pointee.bankSampleRate[wIdx] = sr
        rawStorage.pointee.bankGeneration[wIdx] = gen

        // Publish staging bank with dirty bit (0x4) and reclaim previous mailbox bank.
        let prev = rawStorage.pointee.mailbox.exchange(UInt32(wIdx) | 0x4, ordering: .acquiringAndReleasing)
        writerIdx = Int(prev & 0x3)
        return gen
    }

    /// Convenience helper for offline/test direct processing on interleaved Float32 audio.
    func processInterleaved(_ interleaved: UnsafeMutablePointer<Float>, frames: Int, channels: Int) {
        Self.rtProcessInterleaved(storage: rawStorage, interleaved: interleaved, frames: frames, channels: channels)
    }

    /// Atomic snapshot of `(generation << 1) | (isSettledIdentity ? 1 : 0)` safe to poll from any thread.
    var settledStateRaw: UInt64 {
        rawStorage.pointee.settledState.load(ordering: .acquiring)
    }

    /// Latest generation settled on the RT thread (thread-safe atomic load).
    var settledGeneration: UInt64 {
        settledStateRaw >> 1
    }

    /// Returns whether the RT side has settled at identity (bit-exact passthrough).
    /// Thread-safe via `.acquiring` atomic load of `settledState`.
    var isSettledIdentity: Bool {
        (settledStateRaw & 1) != 0
    }

    /// Returns true once the RT thread has finished crossfading and settled at identity
    /// for at least `targetGeneration` (thread-safe atomic load).
    func hasSettledIdentity(atLeast targetGeneration: UInt64) -> Bool {
        let raw = settledStateRaw
        return (raw & 1) != 0 && (raw >> 1) >= targetGeneration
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
    private static func sanitizeStates(_ states: UnsafeMutablePointer<BiquadState>) {
        for i in 0..<totalBandCount {
            if !states[i].z1.isFinite || !states[i].z2.isFinite {
                states[i] = .zero
            }
        }
    }

    @inline(__always)
    private static func pushHistory(_ storage: UnsafeMutablePointer<Storage>, m: Double, s: Double) {
        let rs = storage.pointee.readerState
        let pos = rs.pointee.historyWritePos
        storage.pointee.historyM[pos] = m
        storage.pointee.historyS[pos] = s
        rs.pointee.historyWritePos = (pos + 1) & historyMask
        if rs.pointee.historyCount < historyCapacity {
            rs.pointee.historyCount += 1
        }
    }

    /// Checks triple-buffer mailbox when no crossfade is active, claims the latest published
    /// bank atomically, resets and primes incoming DF2T states from the recent `(M, S)` history
    /// ring, and arms a 30 ms raised-cosine crossfade.
    private static func pollMailboxIfIdle(_ storage: UnsafeMutablePointer<Storage>) {
        let rs = storage.pointee.readerState
        guard rs.pointee.fadeLength == 0 else { return }
        let peek = storage.pointee.mailbox.load(ordering: .relaxed)
        guard (peek & 0x4) != 0 else { return }

        // Atomically hand back our previous reader bank and claim the newly published bank.
        let prev = storage.pointee.mailbox.exchange(
            UInt32(rs.pointee.readerIdx),
            ordering: .acquiringAndReleasing
        )
        let newIdx = Int(prev & 0x3)
        rs.pointee.readerIdx = newIdx

        let nextBase = storage.pointee.bankCoeffs.advanced(by: newIdx * totalBandCount)
        let nextIdentity = (storage.pointee.bankIsIdentity[newIdx] != 0)
        let nextSR = storage.pointee.bankSampleRate[newIdx]
        let nextGen = storage.pointee.bankGeneration[newIdx]

        // Sample-rate change: reset all filter states cleanly and commit immediately.
        if nextSR > 0 && abs(nextSR - rs.pointee.activeSampleRate) > 0.5 {
            storage.pointee.activeCoeffs.update(from: nextBase, count: totalBandCount)
            rs.pointee.activeIsIdentity = nextIdentity
            rs.pointee.activeSampleRate = nextSR
            rs.pointee.activeGeneration = nextGen
            zeroStates(storage.pointee.activeStates)
            zeroStates(storage.pointee.nextStates)
            rs.pointee.historyCount = 0
            rs.pointee.historyWritePos = 0
            rs.pointee.fadePos = 0
            rs.pointee.fadeLength = 0
            storage.pointee.settledState.store(
                packSettledState(generation: nextGen, isIdentity: nextIdentity),
                ordering: .releasing
            )
            return
        }

        // Identity -> Identity: stay on exact bit-transparent fast path.
        if rs.pointee.activeIsIdentity && nextIdentity {
            rs.pointee.activeGeneration = nextGen
            rs.pointee.fadePos = 0
            rs.pointee.fadeLength = 0
            storage.pointee.settledState.store(
                packSettledState(generation: nextGen, isIdentity: true),
                ordering: .releasing
            )
            return
        }

        // Defensively guard existing active states before crossfade starts.
        sanitizeStates(storage.pointee.activeStates)

        // Reset incoming DF2T delay states and prime them over historical (M, S) samples
        // strictly preceding the current sample so incoming Bank B starts phase-aligned and warm.
        let nextStates = storage.pointee.nextStates
        zeroStates(nextStates)
        if !nextIdentity {
            let count = rs.pointee.historyCount
            if count > 0 {
                let start = (rs.pointee.historyWritePos - count) & historyMask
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
                sanitizeStates(nextStates)
            }
        }

        rs.pointee.fadeLength = max(1, Int((crossfadeSeconds * rs.pointee.activeSampleRate).rounded()))
        rs.pointee.fadePos = 0
        // Mark in-flight crossfade as not settled at identity while transition is active.
        storage.pointee.settledState.store(
            packSettledState(generation: rs.pointee.activeGeneration, isIdentity: false),
            ordering: .releasing
        )
    }

    /// Commits the completed crossfade target (`readerIdx`) to `active` and immediately checks
    /// the mailbox for any coalesced updates published during the 30 ms fade.
    private static func finishCrossfade(_ storage: UnsafeMutablePointer<Storage>) {
        let rs = storage.pointee.readerState
        let rIdx = rs.pointee.readerIdx
        let nextBase = storage.pointee.bankCoeffs.advanced(by: rIdx * totalBandCount)
        let nextIdentity = (storage.pointee.bankIsIdentity[rIdx] != 0)
        let nextGen = storage.pointee.bankGeneration[rIdx]

        storage.pointee.activeCoeffs.update(from: nextBase, count: totalBandCount)
        rs.pointee.activeIsIdentity = nextIdentity
        rs.pointee.activeGeneration = nextGen
        if nextIdentity {
            zeroStates(storage.pointee.activeStates)
        } else {
            storage.pointee.activeStates.update(from: storage.pointee.nextStates, count: totalBandCount)
            sanitizeStates(storage.pointee.activeStates)
        }
        rs.pointee.fadePos = 0
        rs.pointee.fadeLength = 0
        storage.pointee.settledState.store(
            packSettledState(generation: nextGen, isIdentity: nextIdentity),
            ordering: .releasing
        )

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
        let rs = storage.pointee.readerState

        if channels >= 2 {
            var f = 0
            while f < frames {
                let fadeLen = rs.pointee.fadeLength
                if fadeLen == 0 {
                    if rs.pointee.activeIsIdentity {
                        // Fast path: EXACT bit-transparent passthrough (0.0 diff) for finite audio;
                        // sanitizes any non-finite input sample so history & output never latch NaN/Inf.
                        while f < frames {
                            let base = f * channels
                            let rawL = interleaved[base]
                            let rawR = interleaved[base + 1]
                            let l: Double
                            if rawL.isFinite {
                                l = Double(rawL)
                            } else {
                                l = 0.0
                                interleaved[base] = 0.0
                            }
                            let r: Double
                            if rawR.isFinite {
                                r = Double(rawR)
                            } else {
                                r = 0.0
                                interleaved[base + 1] = 0.0
                            }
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
                        let rawL = interleaved[base]
                        let rawR = interleaved[base + 1]
                        let l = rawL.isFinite ? Double(rawL) : 0.0
                        let r = rawR.isFinite ? Double(rawR) : 0.0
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
                let rIdx = rs.pointee.readerIdx
                let activeIsIdent = rs.pointee.activeIsIdentity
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
                var pos = rs.pointee.fadePos
                let endF = min(frames, f + (fadeLen - pos))

                while f < endF {
                    let base = f * channels
                    let rawL = interleaved[base]
                    let rawR = interleaved[base + 1]
                    let l = rawL.isFinite ? Double(rawL) : 0.0
                    let r = rawR.isFinite ? Double(rawR) : 0.0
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

                rs.pointee.fadePos = pos
                if pos >= fadeLen {
                    finishCrossfade(storage)
                }
            }
        } else {
            // Mono fallback: apply Mid cascade (0..<8) cleanly with bit-exact identity bypass.
            var f = 0
            while f < frames {
                let fadeLen = rs.pointee.fadeLength
                if fadeLen == 0 {
                    if rs.pointee.activeIsIdentity {
                        while f < frames {
                            let rawM = interleaved[f]
                            let m: Double
                            if rawM.isFinite {
                                m = Double(rawM)
                            } else {
                                m = 0.0
                                interleaved[f] = 0.0
                            }
                            pushHistory(storage, m: m, s: 0.0)
                            f += 1
                        }
                        return
                    }
                    let activeMidCoeffs = storage.pointee.activeCoeffs
                    let activeMidStates = storage.pointee.activeStates
                    while f < frames {
                        let rawM = interleaved[f]
                        let mIn = rawM.isFinite ? Double(rawM) : 0.0
                        let mOut = runCascade8(mIn, coeffs: activeMidCoeffs, states: activeMidStates)
                        interleaved[f] = Float(mOut)
                        pushHistory(storage, m: mIn, s: 0.0)
                        f += 1
                    }
                    return
                }

                let rIdx = rs.pointee.readerIdx
                let activeIsIdent = rs.pointee.activeIsIdentity
                let nextIsIdent = (storage.pointee.bankIsIdentity[rIdx] != 0)
                let activeMidCoeffs = storage.pointee.activeCoeffs
                let activeMidStates = storage.pointee.activeStates
                let nextMidCoeffs = storage.pointee.bankCoeffs.advanced(by: rIdx * totalBandCount)
                let nextMidStates = storage.pointee.nextStates

                let invFadeLen = 1.0 / Double(fadeLen)
                var pos = rs.pointee.fadePos
                let endF = min(frames, f + (fadeLen - pos))
                while f < endF {
                    let rawM = interleaved[f]
                    let mIn = rawM.isFinite ? Double(rawM) : 0.0
                    let mA = activeIsIdent ? mIn : runCascade8(mIn, coeffs: activeMidCoeffs, states: activeMidStates)
                    let mB = nextIsIdent ? mIn : runCascade8(mIn, coeffs: nextMidCoeffs, states: nextMidStates)
                    let w = 0.5 * (1.0 - cos(Double.pi * Double(pos) * invFadeLen))
                    interleaved[f] = Float(mA + w * (mB - mA))
                    pushHistory(storage, m: mIn, s: 0.0)
                    pos += 1
                    f += 1
                }
                rs.pointee.fadePos = pos
                if pos >= fadeLen {
                    finishCrossfade(storage)
                }
            }
        }
    }
}
