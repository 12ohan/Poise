#if !APP_STORE
import Accelerate
// @preconcurrency: AVAudioConverter's input block is declared @Sendable in the SDK header,
// but AVFAudio invokes it synchronously on the calling thread during `convert(to:error:withInputFrom:)`.
@preconcurrency import AVFAudio
import CoreML
import Foundation

/// Exact 1:1 Swift/vDSP implementation of Mix-Fixer's Python `SharedAudioFeatures`,
/// plus a cached linear-phase Kaiser(12.0) polyphase FIR resampler (exact 1:1 match to
/// `features.py::resample_stereo` / `scipy.signal.resample_poly(Kaiser 12.0, padtype="line")`
/// with flat <= 0.001 dB response through 21.5 kHz and ~0.0002 dB 48 kHz parity) and
/// lightweight native-rate 62-band spectral novelty + ITU-R BS.1770-4 K-weighted loudness analyzer.
///
/// Input:  >= 3.25 s stereo audio @ any sample rate (resampled cleanly to 44,100 Hz if needed,
///         or exact 3.0 s @ 44.1 kHz with zero resampling).
/// Output:
///   - `band_feats`:   MLMultiArray [1, 4, 62, 259] Float32 (Mid dB, Side dB, Flux, CoordFreq)
///   - `band_summary`: MLMultiArray [1, 62, 4]      Float32 (mean, unbiased std, p90, mid-side)
final class MixFixerFeatureExtractor {
    static let targetSampleRate: Double = 44100.0
    static let clipSamples: Int = 132_300       // 3.0 s @ 44.1 kHz
    static let resampleTrimMargin: Int = 2048   // >= 2048 leading & trailing samples discarded (PAR-6)
    static let nFFT: Int = 2048
    static let halfFFT: Int = 1024
    static let hopLength: Int = 512
    static let nFreqBins: Int = 1025
    static let nFrames: Int = 259               // 132300 / 512 + 1 (center=True)
    static let nBands: Int = 62

    // Exact 62 psychoacoustic frequency bands (sum = 1025) matching Mini-BS-RoFormer / train_mixfixer.py
    static let freqsPerBand: [Int] = [
        2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2,
        4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
        12, 12, 12, 12, 12, 12, 12, 12,
        24, 24, 24, 24, 24, 24, 24, 24,
        48, 48, 48, 48, 48, 48, 48, 48,
        128, 129,
    ]

    struct Features {
        let bandFeats: MLMultiArray     // [1, 4, 62, 259]
        let bandSummary: MLMultiArray   // [1, 62, 4]
        let inputRMS: Float
    }

    /// Concurrency-safe single-shot feed wrapper for synchronous `AVAudioConverter.convert` callbacks.
    private final class ConverterInputFeed: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        private var consumed = false

        init(_ buffer: AVAudioPCMBuffer) {
            self.buffer = buffer
        }

        func next(_ outStatus: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
            if consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
    }

    private let fftSetup: FFTSetup
    private let log2n: vDSP_Length = 11         // 2^11 = 2048
    private let hannWindow: [Float]
    private let bandStarts: [Int]
    private let bandInvWidths: [Float]
    private let coordFreq: [Float]

    /// Linear-phase Kaiser(12.0) polyphase FIR resampler matching
    /// `mixfixer-ane-eq-release/src/features.py::resample_stereo` (`scipy.signal.resample_poly`
    /// with `half_len = min(256 * max(up, down), 131072)`, `window=("kaiser", 12.0)`, `padtype="line"`).
    /// Evaluates only the needed interior output slice using contiguous SIMD `vDSP_dotpr`.
    private struct KaiserPolyphaseResampler {
        let sourceRate: Int
        let targetRate: Int
        let up: Int
        let down: Int
        let halfLen: Int
        let padLeft: Int
        let padRight: Int
        let branchTaps: [Float]
        let branchOffsets: [Int]
        let branchLengths: [Int]

        private static func gcd(_ a: Int, _ b: Int) -> Int {
            var x = abs(a), y = abs(b)
            while y != 0 {
                let t = x % y
                x = y
                y = t
            }
            return max(1, x)
        }

        private static func besselI0(_ x: Double) -> Double {
            let halfX = 0.5 * x
            let halfX2 = halfX * halfX
            var sum = 1.0
            var term = 1.0
            for k in 1...40 {
                term *= halfX2 / Double(k * k)
                sum += term
                if term < sum * 1e-16 { break }
            }
            return sum
        }

        init?(sourceRate: Int, targetRate: Int, beta: Double = 12.0) {
            guard sourceRate > 0, targetRate > 0, sourceRate != targetRate else { return nil }
            let g = Self.gcd(sourceRate, targetRate)
            let up = targetRate / g
            let down = sourceRate / g
            let maxRate = max(up, down)
            guard maxRate <= 1024 else { return nil }

            let halfLen = min(256 * maxRate, 131_072)
            let totalLen = 2 * halfLen + 1
            let cutoff = 1.0 / Double(maxRate)
            let invI0Beta = 1.0 / Self.besselI0(beta)
            let invHalf = 1.0 / Double(halfLen)

            var hDouble = [Double](repeating: 0, count: totalLen)
            var hSum = 0.0
            hDouble[halfLen] = cutoff
            hSum += cutoff
            for d in 1...halfLen {
                let t = Double(d) * invHalf
                let arg = beta * sqrt(max(0.0, 1.0 - t * t))
                let w = Self.besselI0(arg) * invI0Beta
                let piX = Double.pi * cutoff * Double(d)
                let val = cutoff * (sin(piX) / piX) * w
                hDouble[halfLen - d] = val
                hDouble[halfLen + d] = val
                hSum += 2.0 * val
            }

            let scale = Double(up) / hSum
            var h = [Float](repeating: 0, count: totalLen)
            for i in 0..<totalLen {
                h[i] = Float(hDouble[i] * scale)
            }

            // Decompose into `up` contiguous reversed polyphase branches for single-call vDSP_dotpr.
            var offsets = [Int](repeating: 0, count: up)
            var lengths = [Int](repeating: 0, count: up)
            var taps: [Float] = []
            taps.reserveCapacity(totalLen)
            var maxBranchLen = 0
            for phase in 0..<up {
                let count = (totalLen - 1 - phase) / up + 1
                offsets[phase] = taps.count
                lengths[phase] = count
                if count > maxBranchLen { maxBranchLen = count }
                for t in 0..<count {
                    let j = count - 1 - t
                    taps.append(h[j * up + phase])
                }
            }

            self.sourceRate = sourceRate
            self.targetRate = targetRate
            self.up = up
            self.down = down
            self.halfLen = halfLen
            self.padLeft = maxBranchLen + 4
            self.padRight = maxBranchLen + 4
            self.branchTaps = taps
            self.branchOffsets = offsets
            self.branchLengths = lengths
        }

        func outputLength(forInputCount nIn: Int) -> Int {
            (nIn * up + down - 1) / down
        }

        func resampleSlice(
            input: [Float],
            inputCount nIn: Int,
            outStart: Int,
            outCount: Int,
            paddedScratch: inout [Float],
            output: inout [Float]
        ) {
            let needPad = padLeft + nIn + padRight
            if paddedScratch.count < needPad {
                paddedScratch = [Float](repeating: 0, count: needPad)
            }
            if output.count != outCount {
                output = [Float](repeating: 0, count: outCount)
            }

            // Exact scipy.signal.resample_poly(..., padtype="line") linear boundary extension.
            let x0 = Double(input[0])
            let xLast = Double(input[nIn - 1])
            let slope: Double = nIn > 1 ? (xLast - x0) / Double(nIn - 1) : 0.0
            for i in 0..<padLeft {
                let k = i - padLeft
                paddedScratch[i] = Float(x0 + Double(k) * slope)
            }
            input.withUnsafeBufferPointer { src in
                paddedScratch.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.advanced(by: padLeft).update(from: src.baseAddress!, count: nIn)
                }
            }
            for i in 0..<padRight {
                paddedScratch[padLeft + nIn + i] = Float(xLast + Double(i + 1) * slope)
            }

            paddedScratch.withUnsafeBufferPointer { xPtr in
                branchTaps.withUnsafeBufferPointer { hPtr in
                    output.withUnsafeMutableBufferPointer { yPtr in
                        let xBase = xPtr.baseAddress!
                        let hBase = hPtr.baseAddress!
                        let yBase = yPtr.baseAddress!
                        for idx in 0..<outCount {
                            let m = outStart + idx
                            let num = halfLen + m * down
                            let q = num / up
                            let phase = num - q * up
                            let len = branchLengths[phase]
                            let off = branchOffsets[phase]
                            let xStart = padLeft + q - len + 1
                            var dot: Float = 0
                            vDSP_dotpr(
                                xBase.advanced(by: xStart), 1,
                                hBase.advanced(by: off), 1,
                                &dot,
                                vDSP_Length(len)
                            )
                            yBase[idx] = dot
                        }
                    }
                }
            }
        }
    }

    // Cached exact Kaiser(12.0) polyphase resampler + reusable scratch buffers
    private var cachedPolyphase: KaiserPolyphaseResampler?
    private var polyphasePadScratch: [Float] = []
    private var resampledLeft: [Float] = []
    private var resampledRight: [Float] = []

    // Fallback cached Mastering AVAudioConverter (for non-integer or high-denominator sample rates)
    private var cachedSourceRate: Double = 0
    private var cachedConverter: AVAudioConverter?
    private var cachedSrcFormat: AVAudioFormat?
    private var cachedDstFormat: AVAudioFormat?
    private var cachedInBuf: AVAudioPCMBuffer?
    private var cachedOutBuf: AVAudioPCMBuffer?

    // Cached native-rate 62-band bin mapping & BS.1770-4 K-weighting setup
    private var cachedNativeRate: Double = 0
    private var nativeBandRanges: [(lo: Int, hi: Int)] = []
    private var kWeightSetup: vDSP_biquad_Setup?
    private var kWeightScratchL: [Float] = []
    private var kWeightScratchR: [Float] = []

    // Reusable scratch buffers (extractor runs on a single serial work queue)
    private var midPadded: [Float]
    private var sidePadded: [Float]
    private var frameBuf: [Float]
    private var realBuf: [Float]
    private var imagBuf: [Float]
    private var powBins: [Float]
    private var midDB: [Float]                  // 62 * 259
    private var sideDB: [Float]                 // 62 * 259
    private var midNorm: [Float]                // 62 * 259
    private var sideNorm: [Float]               // 62 * 259
    private var sortScratch: [Float]            // 259

    init?() {
        guard let setup = vDSP_create_fftsetup(11, FFTRadix(kFFTRadix2)) else {
            return nil
        }
        self.fftSetup = setup

        // Periodic Hann window matching torch.hann_window(2048, periodic=True)
        var win = [Float](repeating: 0, count: Self.nFFT)
        let twoPiOverN = 2.0 * Double.pi / Double(Self.nFFT)
        for n in 0..<Self.nFFT {
            win[n] = Float(0.5 * (1.0 - cos(twoPiOverN * Double(n))))
        }
        self.hannWindow = win

        var starts: [Int] = []
        var invW: [Float] = []
        var idx = 0
        for w in Self.freqsPerBand {
            starts.append(idx)
            invW.append(1.0 / Float(w))
            idx += w
        }
        self.bandStarts = starts
        self.bandInvWidths = invW

        var coord = [Float](repeating: 0, count: Self.nBands)
        for b in 0..<Self.nBands {
            coord[b] = -1.0 + 2.0 * Float(b) / Float(Self.nBands - 1)
        }
        self.coordFreq = coord

        let paddedLen = Self.clipSamples + Self.nFFT
        self.midPadded = [Float](repeating: 0, count: paddedLen)
        self.sidePadded = [Float](repeating: 0, count: paddedLen)
        self.frameBuf = [Float](repeating: 0, count: Self.nFFT)
        self.realBuf = [Float](repeating: 0, count: Self.halfFFT)
        self.imagBuf = [Float](repeating: 0, count: Self.halfFFT)
        self.powBins = [Float](repeating: 0, count: Self.nFreqBins)
        let btCount = Self.nBands * Self.nFrames
        self.midDB = [Float](repeating: 0, count: btCount)
        self.sideDB = [Float](repeating: 0, count: btCount)
        self.midNorm = [Float](repeating: 0, count: btCount)
        self.sideNorm = [Float](repeating: 0, count: btCount)
        self.sortScratch = [Float](repeating: 0, count: Self.nFrames)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
        if let kw = kWeightSetup {
            vDSP_biquad_DestroySetup(kw)
        }
    }

    // MARK: - Lightweight Helpers (RMS, Spectral Novelty, BS.1770-4 LUFS)

    /// Fast stereo RMS via vDSP (`< 0.02 ms`).
    static func stereoRMS(left: [Float], right: [Float]) -> Float {
        let n = min(left.count, right.count)
        guard n > 0 else { return 0 }
        var sumSqL: Float = 0
        var sumSqR: Float = 0
        vDSP_svesq(left, 1, &sumSqL, vDSP_Length(n))
        vDSP_svesq(right, 1, &sumSqR, vDSP_Length(n))
        let meanSq = Double(sumSqL + sumSqR) / Double(2 * n)
        guard meanSq.isFinite else { return 0 }
        return Float(sqrt(max(meanSq, 0.0)))
    }

    /// Cosine distance `1 - cos(a_c, b_c)` over zero-mean centered bands `2...58`
    /// (`~86 Hz .. ~15.5 kHz`, immune to DC/sub-bass rumble, level changes, and >15.5 kHz codec edges).
    static func spectralCosineDistance(_ a: [Float], _ b: [Float]) -> Float {
        let lo = 2
        let hi = 58
        guard a.count > hi, b.count > hi else { return 0 }
        let count = hi - lo + 1
        var meanA: Double = 0
        var meanB: Double = 0
        for i in lo...hi {
            meanA += Double(a[i])
            meanB += Double(b[i])
        }
        meanA /= Double(count)
        meanB /= Double(count)

        var dot: Double = 0
        var normA: Double = 0
        var normB: Double = 0
        for i in lo...hi {
            let da = Double(a[i]) - meanA
            let db = Double(b[i]) - meanB
            dot += da * db
            normA += da * da
            normB += db * db
        }
        let denom = sqrt(normA * normB)
        guard denom > 1e-8 else { return 0 }
        let cosSim = min(1.0, max(-1.0, dot / denom))
        return Float(1.0 - cosSim)
    }

    /// Ultra-cheap (`~0.1–0.2 ms`) native-rate 62-band mean mid dB spectral profile +
    /// stereo RMS + exact ITU-R BS.1770-4 K-weighted integrated loudness estimate.
    /// Runs ZERO resampling and ZERO CoreML so `MixFixerEngine` can monitor spectral novelty
    /// in `LOCKED` state at `0.0 Hz` CoreML while also integrating slow per-track LUFS.
    func compute62BandMeanMidDB(
        left: [Float],
        right: [Float],
        sampleRate: Double
    ) -> (profile: [Float], rms: Float, approxLUFS: Double)? {
        let n = min(left.count, right.count)
        guard n >= Self.nFFT, sampleRate > 0 else { return nil }

        let rms = Self.stereoRMS(left: left, right: right)
        ensureNativeAnalysisState(sampleRate: sampleRate)

        let approxLUFS = measureBS1770LUFS(left: left, right: right, count: n, sampleRate: sampleRate)

        // Strided 2048-pt FFTs across the buffer (up to 32 frames -> ~0.06 ms total, zero heap allocs).
        let maxStart = n - Self.nFFT
        let numFrames = max(1, min(32, maxStart / Self.hopLength + 1))
        let invSqrt2: Float = 0.7071067811865476
        let N = Self.nFFT
        let half = Self.halfFFT

        var bandAcc = [Double](repeating: 0, count: Self.nBands)
        realBuf.withUnsafeMutableBufferPointer { rPtr in
            imagBuf.withUnsafeMutableBufferPointer { iPtr in
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                for f in 0..<numFrames {
                    let start = numFrames > 1 ? (f * maxStart) / (numFrames - 1) : 0
                    for i in 0..<N {
                        frameBuf[i] = (left[start + i] + right[start + i]) * invSqrt2 * hannWindow[i]
                    }
                    frameBuf.withUnsafeBytes { raw in
                        let cpx = raw.bindMemory(to: DSPComplex.self)
                        vDSP_ctoz(cpx.baseAddress!, 2, &split, 1, vDSP_Length(half))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))

                    let dc = split.realp[0]
                    let nyq = split.imagp[0]
                    powBins[0] = 0.25 * dc * dc
                    powBins[half] = 0.25 * nyq * nyq
                    for k in 1..<half {
                        let re = split.realp[k]
                        let im = split.imagp[k]
                        powBins[k] = 0.25 * (re * re + im * im)
                    }

                    for b in 0..<Self.nBands {
                        let r = nativeBandRanges[b]
                        var sum: Float = 0
                        for k in r.lo..<r.hi {
                            sum += powBins[k]
                        }
                        let meanPow = sum / Float(max(1, r.hi - r.lo))
                        bandAcc[b] += Double(10.0 * log10f(meanPow + 1e-8))
                    }
                }
            }
        }

        let invFrames = 1.0 / Double(numFrames)
        let profile = bandAcc.map { Float($0 * invFrames) }
        return (profile, rms, approxLUFS)
    }

    private func ensureNativeAnalysisState(sampleRate: Double) {
        guard abs(sampleRate - cachedNativeRate) >= 1.0 || kWeightSetup == nil || nativeBandRanges.count != Self.nBands else {
            return
        }
        cachedNativeRate = sampleRate

        // Map the 62 psychoacoustic band Hz edges (defined at 44.1 kHz / 2048 FFT) onto native FFT bins.
        let refBinHz = Self.targetSampleRate / Double(Self.nFFT)
        let nativeBinHz = sampleRate / Double(Self.nFFT)
        var ranges: [(lo: Int, hi: Int)] = []
        ranges.reserveCapacity(Self.nBands)
        for b in 0..<Self.nBands {
            let fLo = Double(bandStarts[b]) * refBinHz
            let fHi = Double(bandStarts[b] + Self.freqsPerBand[b]) * refBinHz
            let lo = min(Self.nFreqBins - 1, max(0, Int((fLo / nativeBinHz).rounded())))
            let hi = min(Self.nFreqBins, max(lo + 1, Int((fHi / nativeBinHz).rounded())))
            ranges.append((lo, hi))
        }
        nativeBandRanges = ranges

        // Rebuild exact ITU-R BS.1770-4 K-weighting 2-stage biquad cascade for `sampleRate`.
        if let old = kWeightSetup {
            vDSP_biquad_DestroySetup(old)
            kWeightSetup = nil
        }
        let coeffs = Self.bs1770KWeightingCoeffs(sampleRate: sampleRate)
        kWeightSetup = vDSP_biquad_CreateSetup(coeffs, 2)
    }

    /// Exact ITU-R BS.1770-4 Stage 1 (pre-filter high-shelf) + Stage 2 (RLB high-pass)
    /// biquad coefficients for arbitrary sample rates (`[b0, b1, b2, a1, a2]` × 2).
    private static func bs1770KWeightingCoeffs(sampleRate sr: Double) -> [Double] {
        // Stage 1: Acoustic head-effect pre-filter high-shelf
        let f0_1 = 1681.974450955533
        let g_1 = 3.999843853973347
        let q_1 = 0.7071752369554196
        let k1 = tan(Double.pi * f0_1 / sr)
        let vh = pow(10.0, g_1 / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        let a0_1 = 1.0 + k1 / q_1 + k1 * k1
        let s1: [Double] = [
            (vh + vb * k1 / q_1 + k1 * k1) / a0_1,
            2.0 * (k1 * k1 - vh) / a0_1,
            (vh - vb * k1 / q_1 + k1 * k1) / a0_1,
            2.0 * (k1 * k1 - 1.0) / a0_1,
            (1.0 - k1 / q_1 + k1 * k1) / a0_1,
        ]

        // Stage 2: Revised Low-frequency B-weighting (RLB) high-pass
        let f0_2 = 38.13547087602444
        let q_2 = 0.5003270373238773
        let k2 = tan(Double.pi * f0_2 / sr)
        let a0_2 = 1.0 + k2 / q_2 + k2 * k2
        let s2: [Double] = [
            1.0,
            -2.0,
            1.0,
            2.0 * (k2 * k2 - 1.0) / a0_2,
            (1.0 - k2 / q_2 + k2 * k2) / a0_2,
        ]
        return s1 + s2
    }

    private func measureBS1770LUFS(left: [Float], right: [Float], count n: Int, sampleRate sr: Double) -> Double {
        guard let setup = kWeightSetup, n > 0 else { return -70.0 }
        if kWeightScratchL.count < n {
            kWeightScratchL = [Float](repeating: 0, count: n)
            kWeightScratchR = [Float](repeating: 0, count: n)
        }
        var delayL = [Float](repeating: 0, count: 6)
        var delayR = [Float](repeating: 0, count: 6)
        left.withUnsafeBufferPointer { lSrc in
            kWeightScratchL.withUnsafeMutableBufferPointer { lDst in
                vDSP_biquad(setup, &delayL, lSrc.baseAddress!, 1, lDst.baseAddress!, 1, vDSP_Length(n))
            }
        }
        right.withUnsafeBufferPointer { rSrc in
            kWeightScratchR.withUnsafeMutableBufferPointer { rDst in
                vDSP_biquad(setup, &delayR, rSrc.baseAddress!, 1, rDst.baseAddress!, 1, vDSP_Length(n))
            }
        }

        let win = Int((0.400 * sr).rounded())
        let hop = max(1, Int((0.100 * sr).rounded()))
        if n < win {
            var sL: Float = 0, sR: Float = 0
            vDSP_svesq(kWeightScratchL, 1, &sL, vDSP_Length(n))
            vDSP_svesq(kWeightScratchR, 1, &sR, vDSP_Length(n))
            let e = Double(sL + sR) / Double(n)
            return -0.691 + 10.0 * log10(max(e, 1e-12))
        }

        let nBlk = (n - win) / hop + 1
        var energies = [Double](repeating: 0, count: nBlk)
        var absSum = 0.0
        var absCount = 0

        kWeightScratchL.withUnsafeBufferPointer { lBuf in
            kWeightScratchR.withUnsafeBufferPointer { rBuf in
                let invWin = 1.0 / Double(win)
                for i in 0..<nBlk {
                    let off = i * hop
                    var sL: Float = 0, sR: Float = 0
                    vDSP_svesq(lBuf.baseAddress!.advanced(by: off), 1, &sL, vDSP_Length(win))
                    vDSP_svesq(rBuf.baseAddress!.advanced(by: off), 1, &sR, vDSP_Length(win))
                    let e = Double(sL + sR) * invWin
                    energies[i] = e
                    let lBlk = -0.691 + 10.0 * log10(max(e, 1e-12))
                    if lBlk > -70.0 {
                        absSum += e
                        absCount += 1
                    }
                }
            }
        }

        guard absCount > 0 else { return -70.0 }
        let absMean = absSum / Double(absCount)
        let relThresh = -0.691 + 10.0 * log10(max(absMean, 1e-12)) - 10.0

        var relSum = 0.0
        var relCount = 0
        for e in energies {
            let lBlk = -0.691 + 10.0 * log10(max(e, 1e-12))
            if lBlk > -70.0 && lBlk > relThresh {
                relSum += e
                relCount += 1
            }
        }
        let finalE = relCount > 0 ? (relSum / Double(relCount)) : absMean
        return -0.691 + 10.0 * log10(max(finalE, 1e-12))
    }

    // MARK: - Cached Kaiser(12.0) Polyphase FIR Resampler (PAR-3 / PAR-6)

    /// Resample stereo arrays to 44,100 Hz using an exact linear-phase Kaiser(12.0) polyphase FIR
    /// filter matching `features.py::resample_stereo` (`scipy.signal.resample_poly`, `padtype="line"`),
    /// slicing a symmetric centered `132,300`-sample interior window (discarding >= 2048 leading &
    /// trailing edge samples whenever available). Falls back to Mastering `AVAudioConverter` only
    /// for non-integer or very high-denominator sample rates.
    private func resampleTo44100(left: [Float], right: [Float], sourceRate: Double) -> (left: [Float], right: [Float])? {
        if abs(sourceRate - Self.targetSampleRate) < 1.0 {
            guard left.count >= Self.clipSamples, right.count >= Self.clipSamples else { return nil }
            if left.count == Self.clipSamples && right.count == Self.clipSamples {
                return (left, right)
            }
            let start = left.count - Self.clipSamples
            return (Array(left[start..<left.count]), Array(right[start..<right.count]))
        }

        let nIn = min(left.count, right.count)
        guard nIn > 1024, sourceRate > 0 else { return nil }

        // Fast, machine-exact rational path (covers 48 kHz, 96 kHz, 88.2 kHz, 192 kHz, 32 kHz, etc.)
        let roundedSrc = Int(sourceRate.rounded())
        let targetInt = Int(Self.targetSampleRate)
        if abs(sourceRate - Double(roundedSrc)) < 0.01 {
            if cachedPolyphase?.sourceRate != roundedSrc {
                cachedPolyphase = KaiserPolyphaseResampler(sourceRate: roundedSrc, targetRate: targetInt)
            }
            if let poly = cachedPolyphase {
                let nOut = poly.outputLength(forInputCount: nIn)
                guard nOut >= Self.clipSamples else { return nil }
                let start = max(0, (nOut - Self.clipSamples) / 2)
                poly.resampleSlice(
                    input: left,
                    inputCount: nIn,
                    outStart: start,
                    outCount: Self.clipSamples,
                    paddedScratch: &polyphasePadScratch,
                    output: &resampledLeft
                )
                poly.resampleSlice(
                    input: right,
                    inputCount: nIn,
                    outStart: start,
                    outCount: Self.clipSamples,
                    paddedScratch: &polyphasePadScratch,
                    output: &resampledRight
                )
                return (resampledLeft, resampledRight)
            }
        }

        // Fallback: persistent Mastering AVAudioConverter for non-integer / exotic rates.
        if abs(sourceRate - cachedSourceRate) >= 1.0 || cachedConverter == nil {
            guard let srcFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: 2, interleaved: false),
                  let dstFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.targetSampleRate, channels: 2, interleaved: false),
                  let conv = AVAudioConverter(from: srcFmt, to: dstFmt) else {
                return nil
            }
            conv.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            conv.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            cachedSourceRate = sourceRate
            cachedSrcFormat = srcFmt
            cachedDstFormat = dstFmt
            cachedConverter = conv
            cachedInBuf = nil
            cachedOutBuf = nil
        }

        guard let converter = cachedConverter,
              let srcFmt = cachedSrcFormat,
              let dstFmt = cachedDstFormat else {
            return nil
        }

        let inCapNeeded = AVAudioFrameCount(max(nIn, Int(ceil(sourceRate * 3.5))))
        if cachedInBuf == nil || cachedInBuf!.frameCapacity < AVAudioFrameCount(nIn) {
            cachedInBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: inCapNeeded)
        }
        let estOut = Int(ceil(Double(nIn) * (Self.targetSampleRate / sourceRate))) + 4096
        let outCapNeeded = AVAudioFrameCount(estOut)
        if cachedOutBuf == nil || cachedOutBuf!.frameCapacity < outCapNeeded {
            cachedOutBuf = AVAudioPCMBuffer(pcmFormat: dstFmt, frameCapacity: outCapNeeded)
        }

        guard let inBuf = cachedInBuf, let outBuf = cachedOutBuf,
              let inCh = inBuf.floatChannelData else {
            return nil
        }

        inBuf.frameLength = AVAudioFrameCount(nIn)
        left.withUnsafeBufferPointer { inCh[0].update(from: $0.baseAddress!, count: nIn) }
        right.withUnsafeBufferPointer { inCh[1].update(from: $0.baseAddress!, count: nIn) }

        converter.reset()
        outBuf.frameLength = 0

        let feed = ConverterInputFeed(inBuf)
        var err: NSError?
        let status = converter.convert(to: outBuf, error: &err) { _, outStatus in
            feed.next(outStatus)
        }
        guard status != .error, err == nil else { return nil }

        let nOut = Int(outBuf.frameLength)
        guard nOut >= Self.clipSamples, let outCh = outBuf.floatChannelData else { return nil }

        let start = max(0, (nOut - Self.clipSamples) / 2)
        let outL = Array(UnsafeBufferPointer(start: outCh[0].advanced(by: start), count: Self.clipSamples))
        let outR = Array(UnsafeBufferPointer(start: outCh[1].advanced(by: start), count: Self.clipSamples))
        return (outL, outR)
    }

    /// Extract exact `band_feats` [1, 4, 62, 259] and `band_summary` [1, 62, 4] matching Python `SharedAudioFeatures`.
    /// Returns nil if audio is too short or silent (`rms < minRMS`).
    ///
    /// - Parameter maskUltrasonic: Defaults to `true` for v1 SonicMaster-trained weights. Occludes
    ///   feature bands 59–61 (15.5–22.05 kHz) to the Jamendo MP3-96k floor (Report 1 Arm F1e),
    ///   eliminating codec/ultrasonic-driven ±3 dB treble swings on modern full-bandwidth & YouTube
    ///   streams while keeping 0–15.5 kHz intact. Set `false` for raw unmasked parity checks or
    ///   future v2 full-bandwidth retrained weights.
    func extract(
        left: [Float],
        right: [Float],
        sampleRate: Double,
        minRMS: Float = 0.0025,
        maskUltrasonic: Bool = true
    ) -> Features? {
        guard let (l44, r44) = resampleTo44100(left: left, right: right, sourceRate: sampleRate) else {
            return nil
        }
        let L = Self.clipSamples
        let pad = Self.halfFFT

        // 1. RMS across both channels & all 132,300 samples
        var sumSqL: Float = 0
        var sumSqR: Float = 0
        vDSP_svesq(l44, 1, &sumSqL, vDSP_Length(L))
        vDSP_svesq(r44, 1, &sumSqR, vDSP_Length(L))
        let meanSq = Double(sumSqL + sumSqR) / Double(2 * L)
        let rms = Float(sqrt(max(meanSq, 1e-10)))
        if rms < minRMS {
            return nil
        }

        // 2. RMS-normalize to 0.1 and form Mid=(L+R)/sqrt(2), Side=(L-R)/sqrt(2) directly into reflection-padded buffers
        let scale = (0.1 / rms) * 0.7071067811865476
        for i in 0..<L {
            let lv = l44[i]
            let rv = r44[i]
            midPadded[pad + i] = (lv + rv) * scale
            sidePadded[pad + i] = (lv - rv) * scale
        }
        // Exact torch.stft(center=True, pad_mode='reflect') reflection boundaries
        for k in 0..<pad {
            midPadded[k] = midPadded[pad + (pad - k)]
            sidePadded[k] = sidePadded[pad + (pad - k)]
            midPadded[pad + L + k] = midPadded[pad + L - 2 - k]
            sidePadded[pad + L + k] = sidePadded[pad + L - 2 - k]
        }

        // 3. STFT power -> 62 psychoacoustic bands -> 10*log10(band + 1e-8)
        computeBandDB(signal: midPadded, outDB: &midDB)
        computeBandDB(signal: sidePadded, outDB: &sideDB)

        // 4. Global clip-mean centering (on mid_db), normalize by /20.0, clamp [-4, 4]
        let btCount = Self.nBands * Self.nFrames
        var meanMidDB: Float = 0
        vDSP_meanv(midDB, 1, &meanMidDB, vDSP_Length(btCount))

        let inv20: Float = 1.0 / 20.0
        for i in 0..<btCount {
            let m = (midDB[i] - meanMidDB) * inv20
            let s = (sideDB[i] - meanMidDB) * inv20
            midNorm[i] = min(4.0, max(-4.0, m))
            sideNorm[i] = min(4.0, max(-4.0, s))
        }

        // 5. Pack MLMultiArray band_feats [1, 4, 62, 259] and band_summary [1, 62, 4]
        guard let bfArr = try? MLMultiArray(shape: [1, 4, NSNumber(value: Self.nBands), NSNumber(value: Self.nFrames)], dataType: .float32),
              let smArr = try? MLMultiArray(shape: [1, NSNumber(value: Self.nBands), 4], dataType: .float32) else {
            return nil
        }

        let bfPtr = bfArr.dataPointer.assumingMemoryBound(to: Float.self)
        let smPtr = smArr.dataPointer.assumingMemoryBound(to: Float.self)

        let chStride = Self.nBands * Self.nFrames
        let c0 = bfPtr                       // mid_norm
        let c1 = bfPtr.advanced(by: chStride)       // side_norm
        let c2 = bfPtr.advanced(by: 2 * chStride)   // flux
        let c3 = bfPtr.advanced(by: 3 * chStride)   // coord_freq

        midNorm.withUnsafeBufferPointer { c0.update(from: $0.baseAddress!, count: chStride) }
        sideNorm.withUnsafeBufferPointer { c1.update(from: $0.baseAddress!, count: chStride) }

        let T = Self.nFrames
        for b in 0..<Self.nBands {
            let rowOff = b * T
            let cf = coordFreq[b]

            // Channel 2: temporal spectral flux; Channel 3: coord_freq
            c2[rowOff] = 0.0
            c3[rowOff] = cf
            for t in 1..<T {
                let d = midNorm[rowOff + t] - midNorm[rowOff + t - 1]
                c2[rowOff + t] = min(2.0, max(-2.0, d))
                c3[rowOff + t] = cf
            }

            // Summary statistics for band b: [mean, unbiased std, p90, clamped mean(mid - side)]
            var sumM: Double = 0
            var sumMS: Double = 0
            for t in 0..<T {
                let mv = midNorm[rowOff + t]
                sumM += Double(mv)
                sumMS += Double(mv - sideNorm[rowOff + t])
                sortScratch[t] = mv
            }
            let meanM = sumM / Double(T)
            var varAcc: Double = 0
            for t in 0..<T {
                let diff = Double(midNorm[rowOff + t]) - meanM
                varAcc += diff * diff
            }
            // Bessel-corrected std (N - 1), matching torch.std(dim=-1) default unbiased=True
            let stdM = sqrt(varAcc / Double(T - 1))

            // Exact linear quantile(0.90) matching torch.quantile(mid_norm, 0.90, dim=-1)
            sortScratch.sort()
            let qPos = 0.90 * Double(T - 1)   // 232.2
            let lo = Int(floor(qPos))
            let hi = min(lo + 1, T - 1)
            let frac = Float(qPos - Double(lo))
            let p90 = sortScratch[lo] + frac * (sortScratch[hi] - sortScratch[lo])

            let msMean = Float(sumMS / Double(T))
            let msClamped = min(3.0, max(-3.0, msMean))

            let smOff = b * 4
            smPtr[smOff]     = Float(meanM)
            smPtr[smOff + 1] = Float(stdM)
            smPtr[smOff + 2] = p90
            smPtr[smOff + 3] = msClamped
        }

        // 6. Optional ultrasonic feature occlusion (Report 1 Arm F1e / mixfixer_abx.py `apply_ultrasonic_mask`):
        //    Replaces ONLY bands 59, 60, 61 (15.5–22.05 kHz) while leaving 0–15.5 kHz and coord_freq untouched.
        if maskUltrasonic {
            for b in 59..<Self.nBands {
                let rowOff = b * T
                for t in 0..<T {
                    c0[rowOff + t] = -3.8
                    c1[rowOff + t] = -3.8
                    c2[rowOff + t] = 0.0
                }
                let smOff = b * 4
                smPtr[smOff]     = -3.8
                smPtr[smOff + 1] = 0.05
                smPtr[smOff + 2] = -3.7
                smPtr[smOff + 3] = 0.0
            }
        }

        return Features(bandFeats: bfArr, bandSummary: smArr, inputRMS: rms)
    }

    private func computeBandDB(signal: [Float], outDB: inout [Float]) {
        let N = Self.nFFT
        let half = Self.halfFFT
        let T = Self.nFrames
        let hop = Self.hopLength

        realBuf.withUnsafeMutableBufferPointer { rPtr in
            imagBuf.withUnsafeMutableBufferPointer { iPtr in
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)

                for t in 0..<T {
                    let start = t * hop
                    // Multiply frame by periodic Hann window
                    signal.withUnsafeBufferPointer { sPtr in
                        vDSP_vmul(sPtr.baseAddress!.advanced(by: start), 1, hannWindow, 1, &frameBuf, 1, vDSP_Length(N))
                    }
                    // Pack even/odd into split complex for real FFT
                    frameBuf.withUnsafeBytes { raw in
                        let cpx = raw.bindMemory(to: DSPComplex.self)
                        vDSP_ctoz(cpx.baseAddress!, 2, &split, 1, vDSP_Length(half))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))

                    // vDSP_fft_zrip scales output by 2.0 relative to unnormalized DFT (torch.stft) -> power *= 0.25.
                    // Bin 0 (DC) is in realp[0], bin N/2 (Nyquist) is packed in imagp[0].
                    let dc = split.realp[0]
                    let nyq = split.imagp[0]
                    powBins[0] = 0.25 * dc * dc
                    powBins[half] = 0.25 * nyq * nyq
                    for k in 1..<half {
                        let re = split.realp[k]
                        let im = split.imagp[k]
                        powBins[k] = 0.25 * (re * re + im * im)
                    }

                    // Aggregate 1025 FFT bins into 62 contiguous psychoacoustic bands
                    for b in 0..<Self.nBands {
                        let bStart = bandStarts[b]
                        let width = Self.freqsPerBand[b]
                        var sum: Float = 0
                        for k in bStart..<(bStart + width) {
                            sum += powBins[k]
                        }
                        let meanPow = sum * bandInvWidths[b]
                        outDB[b * T + t] = 10.0 * log10f(meanPow + 1e-8)
                    }
                }
            }
        }
    }
}
#endif
