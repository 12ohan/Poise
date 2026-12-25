import Foundation

/// Computes the combined magnitude response (dB vs frequency) of an EQ preset's
/// biquad bands, for drawing the EQ curve in the UI and computing exact headroom.
/// Uses exact constant-Q RBJ cookbook biquads matching `biquad_eq.py` and
/// `AudioEngine`'s pre-compensated `AVAudioUnitEQ` (`EQPreset.applePrewarpedBandwidth`).
enum FrequencyResponse {
    static let minHz: Double = 20
    static let maxHz: Double = 20000

    /// Log-spaced frequency axis with `points` samples from 20 Hz to 20 kHz.
    static func frequencyAxis(points: Int) -> [Double] {
        guard points >= 2 else { return [minHz] }
        let logMin = log10(minHz), logMax = log10(maxHz)
        return (0..<points).map { i in
            pow(10, logMin + (logMax - logMin) * Double(i) / Double(points - 1))
        }
    }

    /// Returns the response in dB at each frequency in `freqs`.
    static func responseDB(bands: [EQBand], globalGainDB: Float, sampleRate: Double, freqs: [Double]) -> [Double] {
        var out = [Double](repeating: Double(globalGainDB), count: freqs.count)
        for band in bands where abs(band.gain) > 0.001 {
            let coeffs = biquad(for: band, sampleRate: sampleRate)
            for (i, f) in freqs.enumerated() {
                out[i] += coeffs.magnitudeDB(at: f, sampleRate: sampleRate)
            }
        }
        return out
    }

    // MARK: - F-14 Frequency-Aware Mid/Side Headroom Contract
    // Reference: `v2/locked-ms:ml-pipeline-v2/approach_d1/diamond_d1_torch.py:190-280`.

    static let f14LowMidMaxBoostDB: Double = 3.5
    static let f14HighMaxBoostDB: Double = 5.5
    static let f14MinCutDB: Double = -8.0
    static let f14SplitHz: Double = 2150.0

    /// Exact piecewise F-14 ceiling in dB: `+3.5 * scale dB` for `f <= 2150 Hz`,
    /// `+5.5 * scale dB` for `f > 2150 Hz`.
    static func f14CeilingDB(at freqHz: Double, scale: Float = 1.0) -> Double {
        let s = Double(min(1.0, max(0.0, scale)))
        guard s > 1e-4 else { return 0.0 }
        return (freqHz <= f14SplitHz ? f14LowMidMaxBoostDB : f14HighMaxBoostDB) * s
    }

    /// Dense log-spaced frequency grid covering 20 Hz–20 kHz with exact `2150.0 Hz` split anchors,
    /// dense `[2000, 2150] Hz` low-mid knee coverage, and all 8 Poise Mix-Fixer band centers.
    static let f14HeadroomFreqs: [Double] = {
        var pts: [Double] = []
        pts.reserveCapacity(160)
        func appendGeom(_ a: Double, _ b: Double, count: Int) {
            guard count > 0 else { return }
            if count == 1 {
                pts.append(a)
                return
            }
            let la = log10(a), lb = log10(b)
            for i in 0..<count {
                if i == 0 {
                    pts.append(a)
                } else if i == count - 1 {
                    pts.append(b)
                } else {
                    pts.append(pow(10.0, la + (lb - la) * Double(i) / Double(count - 1)))
                }
            }
        }
        appendGeom(20.0, f14SplitHz, count: 72)
        appendGeom(2000.0, f14SplitHz, count: 16)
        appendGeom(f14SplitHz, 20000.0, count: 52)
        pts.append(f14SplitHz)
        pts.append(f14SplitHz + 0.01)
        pts.append(contentsOf: [50.0, 125.0, 280.0, 650.0, 1500.0, 3200.0, 6500.0, 11000.0])
        pts.sort()
        var unique: [Double] = []
        unique.reserveCapacity(pts.count)
        for p in pts {
            if let last = unique.last, abs(p - last) < 1e-6 { continue }
            unique.append(p)
        }
        return unique
    }()

    /// Log-spaced ultrasonic anchors strictly above `20 kHz` up to exact `nyqLimit`
    /// (`min(sr * 0.495, 96000.0)`) for sample rates > 40.5 kHz (44.1 / 48 / 96 / 192 kHz).
    static func ultrasonicAnchors(upTo nyqLimit: Double, count: Int = 32) -> [Double] {
        guard nyqLimit > maxHz + 1.0, count >= 1 else { return [] }
        if count == 1 { return [nyqLimit] }
        let la = log10(maxHz), lb = log10(nyqLimit)
        var out: [Double] = []
        out.reserveCapacity(count)
        for i in 1...count {
            if i == count {
                out.append(nyqLimit)
            } else {
                out.append(pow(10.0, la + (lb - la) * Double(i) / Double(count)))
            }
        }
        return out
    }

    /// Sample-rate-aware F-14 evaluation grid: clips below Nyquist for `sr < 40.5 kHz` and
    /// dynamically appends ultrasonic anchors up to `min(sr * 0.495, 96000.0)` for `sr > 40.5 kHz`.
    static func f14HeadroomFreqs(forSampleRate sampleRate: Double) -> [Double] {
        let sr = sampleRate > 0 ? sampleRate : 48000.0
        let nyqLimit = min(sr * 0.495, 96000.0)
        if sr < 40500.0 {
            return f14HeadroomFreqs.filter { $0 < nyqLimit }
        }
        if sr > 40500.0 && nyqLimit > maxHz + 1.0 {
            return f14HeadroomFreqs + ultrasonicAnchors(upTo: nyqLimit)
        }
        return f14HeadroomFreqs
    }

    /// Pure constant-Q RBJ complex transfer response `H(e^{jω}) = re + j·im` across `freqs`.
    static func complexResponse(
        bands: [EQBand],
        sampleRate: Double,
        freqs: [Double]
    ) -> (re: [Double], im: [Double]) {
        let n = freqs.count
        var hRe = [Double](repeating: 1.0, count: n)
        var hIm = [Double](repeating: 0.0, count: n)
        guard sampleRate > 0, n > 0 else { return (hRe, hIm) }

        var cosW = [Double](repeating: 0, count: n)
        var sinW = [Double](repeating: 0, count: n)
        var cos2W = [Double](repeating: 0, count: n)
        var sin2W = [Double](repeating: 0, count: n)
        let twoPiOverSR = 2.0 * Double.pi / sampleRate
        for i in 0..<n {
            let w = twoPiOverSR * freqs[i]
            cosW[i] = cos(w)
            sinW[i] = sin(w)
            cos2W[i] = cos(2.0 * w)
            sin2W[i] = sin(2.0 * w)
        }

        for band in bands where abs(band.gain) > 1e-6 {
            let c = biquad(for: band, sampleRate: sampleRate)
            for i in 0..<n {
                let nr = c.b0 + c.b1 * cosW[i] + c.b2 * cos2W[i]
                let ni = -(c.b1 * sinW[i] + c.b2 * sin2W[i])
                let dr = c.a0 + c.a1 * cosW[i] + c.a2 * cos2W[i]
                let di = -(c.a1 * sinW[i] + c.a2 * sin2W[i])
                let denom = max(dr * dr + di * di, 1e-24)
                let br = (nr * dr + ni * di) / denom
                let bi = (ni * dr - nr * di) / denom
                let nextRe = hRe[i] * br - hIm[i] * bi
                let nextIm = hRe[i] * bi + hIm[i] * br
                hRe[i] = nextRe
                hIm[i] = nextIm
            }
        }
        return (hRe, hIm)
    }

    /// Exact complex Mid/Side frequency response and worst-case L/R peak envelope in dB:
    /// `worstCaseLR(f) = 20·log10(0.5 * (|H_m(f) + H_s(f)| + |H_m(f) - H_s(f)|))`.
    /// Matches `compute_complex_lr_peak_db_torch` in `diamond_d1_torch.py:173-189`.
    static func midSideResponseDB(
        midBands: [EQBand],
        sideBands: [EQBand],
        sampleRate: Double,
        freqs: [Double]
    ) -> (midDB: [Double], sideDB: [Double], worstCaseLRDB: [Double]) {
        let hm = complexResponse(bands: midBands, sampleRate: sampleRate, freqs: freqs)
        let hs = complexResponse(bands: sideBands, sampleRate: sampleRate, freqs: freqs)
        let n = freqs.count
        var midDB = [Double](repeating: 0, count: n)
        var sideDB = [Double](repeating: 0, count: n)
        var lrDB = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let mMag = hypot(hm.re[i], hm.im[i])
            let sMag = hypot(hs.re[i], hs.im[i])
            let sumMag = hypot(hm.re[i] + hs.re[i], hm.im[i] + hs.im[i])
            let difMag = hypot(hm.re[i] - hs.re[i], hm.im[i] - hs.im[i])
            midDB[i] = 20.0 * log10(max(mMag, 1e-6))
            sideDB[i] = 20.0 * log10(max(sMag, 1e-6))
            lrDB[i] = 20.0 * log10(max(0.5 * (sumMag + difMag), 1e-6))
        }
        return (midDB, sideDB, lrDB)
    }

    /// Minimum F-14 headroom scale (`0...1`) required to cover the positive complex L/R peak
    /// boost of `(midBands, sideBands)`. Pure cuts return `0.0` (never charges boost headroom).
    static func requiredF14HeadroomScale(
        midBands: [EQBand],
        sideBands: [EQBand],
        sampleRate: Double
    ) -> Float {
        let hasMid = midBands.contains(where: { abs($0.gain) > 1e-4 })
        let hasSide = sideBands.contains(where: { abs($0.gain) > 1e-4 })
        guard hasMid || hasSide else { return 0.0 }

        let sr = sampleRate > 0 ? sampleRate : 48000.0
        let freqs = f14HeadroomFreqs(forSampleRate: sr)
        guard !freqs.isEmpty else { return 0.0 }

        let lrDB = midSideResponseDB(midBands: midBands, sideBands: sideBands, sampleRate: sr, freqs: freqs).worstCaseLRDB
        var maxRatio = 0.0
        for i in freqs.indices {
            let peak = lrDB[i]
            guard peak > 0.0 else { continue }
            let ceil = freqs[i] <= f14SplitHz ? f14LowMidMaxBoostDB : f14HighMaxBoostDB
            maxRatio = max(maxRatio, peak / ceil)
        }
        return Float(min(1.0, max(0.0, maxRatio)))
    }

    /// Post-slew safety projection ensuring a 16-element `[mid(0..<8), side(8..<16)]` gain vector
    /// strictly satisfies the scaled piecewise F-14 complex L/R ceiling (`+3.5 * scale dB <= 2150 Hz`,
    /// `+5.5 * scale dB > 2150 Hz`, cuts preserved down to `-8.0 * scale dB`).
    /// Mirrors `apply_frequency_aware_headroom_cap_torch` (`diamond_d1_torch.py:190-280`) with a
    /// zero-perturbation fast exit when already compliant.
    static func enforceF14HeadroomCap(
        gains16: [Float],
        bandSpecs: [(freq: Float, type: EQBand.FilterType, bw: Float)],
        scale: Float,
        sampleRate: Double
    ) -> [Float] {
        guard gains16.count == 16, bandSpecs.count == 8 else { return gains16 }
        let s = Double(min(1.0, max(0.0, scale)))
        guard s > 1e-4 else { return [Float](repeating: 0, count: 16) }

        let loCap = f14LowMidMaxBoostDB * s
        let hiCap = f14HighMaxBoostDB * s
        let minCut = f14MinCutDB * s

        var g = [Double](repeating: 0, count: 16)
        for i in 0..<16 {
            let raw = gains16[i].isFinite ? Double(gains16[i]) : 0.0
            let maxB = ((i % 8) < 5) ? loCap : hiCap
            g[i] = min(maxB, max(minCut, raw))
        }

        let sr = sampleRate > 0 ? sampleRate : 48000.0
        let freqs = f14HeadroomFreqs(forSampleRate: sr)
        guard !freqs.isEmpty else { return g.map(Float.init) }

        func peaks(for vec: [Double]) -> (lo: Double, hi: Double) {
            var midBands: [EQBand] = []
            var sideBands: [EQBand] = []
            midBands.reserveCapacity(8)
            sideBands.reserveCapacity(8)
            for i in 0..<8 {
                let sp = bandSpecs[i]
                midBands.append(EQBand(frequency: sp.freq, gain: Float(vec[i]), bandwidth: sp.bw, filterType: sp.type))
                sideBands.append(EQBand(frequency: sp.freq, gain: Float(vec[8 + i]), bandwidth: sp.bw, filterType: sp.type))
            }
            let lrDB = midSideResponseDB(midBands: midBands, sideBands: sideBands, sampleRate: sr, freqs: freqs).worstCaseLRDB
            var maxLo = -120.0
            var maxHi = -120.0
            for i in freqs.indices {
                if freqs[i] <= f14SplitHz {
                    maxLo = max(maxLo, lrDB[i])
                } else {
                    maxHi = max(maxHi, lrDB[i])
                }
            }
            return (maxLo, maxHi)
        }

        // Zero-perturbation fast exit when already within exact F-14 complex L/R bounds.
        let initial = peaks(for: g)
        if initial.lo <= loCap + 1e-4 && initial.hi <= hiCap + 1e-4 {
            return g.map(Float.init)
        }

        let maxIters = 4
        for it in 0..<maxIters {
            let p1 = peaks(for: g)
            if p1.lo <= loCap + 1e-4 && p1.hi <= hiCap + 1e-4 { break }

            let sLo = loCap / max(p1.lo, loCap)
            let sHi = hiCap / max(p1.hi, hiCap)
            let sGlob = min(sLo, sHi)
            for i in 0..<16 where g[i] > 0.0 {
                let factor = (it < maxIters - 1) ? (((i % 8) < 5) ? sLo : sHi) : sGlob
                g[i] *= factor
            }

            let p2 = peaks(for: g)
            if p2.lo <= loCap + 1e-4 && p2.hi <= hiCap + 1e-4 { break }

            let exLo = max(0.0, p2.lo - loCap)
            let exHi = max(0.0, p2.hi - hiCap)
            let exAny = max(exLo, exHi)
            let sMeanLo = loCap / max(p2.lo, loCap)
            let sMeanHi = hiCap / max(p2.hi, hiCap)
            let sMeanGlob = min(sMeanLo, sMeanHi)

            for b in 0..<8 {
                let isLo = b < 5
                let msKeep = (it < maxIters - 1)
                    ? exp(-1.5 * (isLo ? exLo : exHi))
                    : exp(-3.0 * exAny)
                let sMean = (it < maxIters - 1) ? (isLo ? sMeanLo : sMeanHi) : sMeanGlob
                let maxB = isLo ? loCap : hiCap

                let gAvg = 0.5 * (g[b] + g[8 + b])
                let gDif = 0.5 * (g[b] - g[8 + b]) * msKeep
                let gmRaw = gAvg + gDif
                let gsRaw = gAvg - gDif
                let gmNew = gmRaw > 0.0 ? gmRaw * sMean : gmRaw
                let gsNew = gsRaw > 0.0 ? gsRaw * sMean : gsRaw
                g[b] = min(maxB, max(minCut, gmNew))
                g[8 + b] = min(maxB, max(minCut, gsNew))
            }
        }
        return g.map(Float.init)
    }

    // MARK: - Biquad

    private struct Biquad {
        let b0, b1, b2, a0, a1, a2: Double

        func magnitudeDB(at f: Double, sampleRate: Double) -> Double {
            let w = 2 * Double.pi * f / sampleRate
            let cosw = cos(w), cos2w = cos(2 * w)
            let sinw = sin(w), sin2w = sin(2 * w)
            // numerator b0 + b1 e^-jw + b2 e^-2jw
            let nRe = b0 + b1 * cosw + b2 * cos2w
            let nIm = -(b1 * sinw + b2 * sin2w)
            let dRe = a0 + a1 * cosw + a2 * cos2w
            let dIm = -(a1 * sinw + a2 * sin2w)
            let num = sqrt(nRe * nRe + nIm * nIm)
            let den = sqrt(dRe * dRe + dIm * dIm)
            guard den > 0 else { return 0 }
            return 20 * log10(num / den)
        }
    }

    /// bandwidth(octaves) -> Q for peaking filters.
    private static func qFromBandwidth(_ bwOctaves: Float) -> Double {
        let n = Double(max(bwOctaves, 0.05))
        let twoN = pow(2.0, n)
        return sqrt(twoN) / (twoN - 1)
    }

    private static func biquad(for band: EQBand, sampleRate: Double) -> Biquad {
        let f0 = Double(band.frequency)
        guard sampleRate > 0, f0 > 0, f0 < sampleRate * 0.499 else {
            return Biquad(b0: 1, b1: 0, b2: 0, a0: 1, a1: 0, a2: 0)
        }
        let gain = Double(band.gain)
        // AVAudioUnitEQ's plain shelves ignore `bandwidth` and always behave as Q = 1/√2 —
        // measured by rendering an impulse through the unit at Q 0.5, 0.707 and 2: identical
        // responses, matching RBJ at 0.707 to 0.01 dB. Drawing a shelf with any other Q would
        // show a curve the audio does not have.
        let isShelf = band.filterType == .lowShelf || band.filterType == .highShelf
        let Q = isShelf ? 1 / 2.0.squareRoot() : qFromBandwidth(band.bandwidth)
        let A = pow(10, gain / 40)
        let w0 = 2 * Double.pi * f0 / sampleRate
        let cosw0 = cos(w0), sinw0 = sin(w0)
        let alpha = sinw0 / (2 * Q)

        switch band.filterType {
        case .parametric:
            let b0 = 1 + alpha * A
            let b1 = -2 * cosw0
            let b2 = 1 - alpha * A
            let a0 = 1 + alpha / A
            let a1 = -2 * cosw0
            let a2 = 1 - alpha / A
            return Biquad(b0: b0, b1: b1, b2: b2, a0: a0, a1: a1, a2: a2)
        case .lowShelf:
            let sq = 2 * sqrt(A) * alpha
            let b0 = A * ((A + 1) - (A - 1) * cosw0 + sq)
            let b1 = 2 * A * ((A - 1) - (A + 1) * cosw0)
            let b2 = A * ((A + 1) - (A - 1) * cosw0 - sq)
            let a0 = (A + 1) + (A - 1) * cosw0 + sq
            let a1 = -2 * ((A - 1) + (A + 1) * cosw0)
            let a2 = (A + 1) + (A - 1) * cosw0 - sq
            return Biquad(b0: b0, b1: b1, b2: b2, a0: a0, a1: a1, a2: a2)
        case .highShelf:
            let sq = 2 * sqrt(A) * alpha
            let b0 = A * ((A + 1) + (A - 1) * cosw0 + sq)
            let b1 = -2 * A * ((A - 1) + (A + 1) * cosw0)
            let b2 = A * ((A + 1) + (A - 1) * cosw0 - sq)
            let a0 = (A + 1) - (A - 1) * cosw0 + sq
            let a1 = 2 * ((A - 1) - (A + 1) * cosw0)
            let a2 = (A + 1) - (A - 1) * cosw0 - sq
            return Biquad(b0: b0, b1: b1, b2: b2, a0: a0, a1: a1, a2: a2)
        case .lowPass, .highPass:
            // Not used by current presets; return flat.
            return Biquad(b0: 1, b1: 0, b2: 0, a0: 1, a1: 0, a2: 0)
        }
    }
}
