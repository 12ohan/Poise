import Foundation

/// Equal-loudness compensation: restores the tonal balance the ear loses at low volume.
///
/// The ear's sensitivity is not flat, and how far from flat it is depends on level: turn
/// music down 30 dB and the bass and the top octave fall away much faster than the mids.
/// That is a measured property of hearing, standardised as ISO 226:2023 equal-loudness
/// contours, not a taste. This stage compares the contour at the level the listener is
/// actually at with the contour at a reference level, and adds the difference back with two
/// shelves. At or above the reference it does nothing at all.
///
/// ## Provenance — each number below was checked, not copied
///
/// - **Table 1 and Formula (1)** are read from ISO 226:2023 itself (the iTeh preview of the
///   standard carries both). All 29 rows were matched against that text one by one. Formula
///   (1) was then checked three ways: it gives L_f = L_N at 1 kHz exactly; it round-trips
///   through the standard's separately printed inverse, Formula (2), to 1e-13 phon; and it
///   agrees with pierreaubert/autoeq's independent implementation to 0.01 dB.
/// - One widely copied implementation (FineTune) uses α_r instead of α_f in the threshold
///   term. That is not the standard, and it moves the 20-phon contour by up to 1.4 dB.
///
/// ## The level model — the one part that is an estimate
///
/// A contour needs the listening level in phon, and nothing on a Mac reports that. It is
/// derived from the chain this profile exists for:
///
///     Sony WH-1000XM5 (wired, on)  102 dB/mW @ 48 Ω ≈ 115.19 dB SPL/Vrms  (Sony specification)
///     Apple Silicon 3.5 mm jack    1.25 Vrms full scale, < 150 Ω          (Apple, "Use high-impedance
///                                                                           headphones with your Mac")
///     streamed programme           −14 LUFS                               (YouTube / Spotify normalise to it)
///
/// so full-scale programme is ≈ 103.1 dB SPL, and the level is that plus the system volume in
/// dB plus whatever this EQ does at 1 kHz. Each term is a published figure, but together they
/// can be several dB off at the eardrum (fit, seal, programme that is quieter than its
/// target), which is why everything downstream is bounded by caps that keep a wrong estimate
/// harmless. The system volume must be read as `kAudioDevicePropertyVolumeDecibels`: on the
/// built-in output the device's own scalar-to-decibel translation returns a straight line
/// that disagrees with its inverse and with the decibel reading by 14 dB (measured at 7/16
/// volume: the driver reports −21.5 dB, the translation claims −35.7 dB).
///
/// ## Choices, and why
///
/// - **Reference 80 phon.** The highest level at which Formula (1) is normative at every
///   frequency (5–12.5 kHz stop at 80). It is also where streaming programme sits on a
///   K-14-calibrated system (−14 dBFS RMS ↔ 83 dB SPL).
/// - **Shelves at 200 Hz and 8 kHz, Q 0.707.** Q is not a choice: AVAudioUnitEQ's plain
///   shelves ignore the bandwidth parameter and always behave as Q = 0.707 (measured by
///   rendering an impulse through the unit at Q 0.5, 0.707 and 2 — identical). The corners
///   are the best fit to the contour difference at 55–75 phon: under 1 dB from 40 Hz up.
/// - **The treble shelf may not rise above ISO's 12.5 kHz value.** The standard has no data
///   above 12.5 kHz, and a shelf left free keeps climbing into 16–20 kHz, where this
///   headphone already has too much.
/// - **Caps: bass +6 dB, treble +3 dB.** A boost has to be paid for in preamp to stay clear
///   of clipping, and a quieter preamp lowers the listening level, which asks for still more
///   boost. Simulated over the whole volume range, uncapped compensation cost up to 6.8 dB of
///   extra level at the bottom of the range; these caps hold that to 2.9 dB and only bind
///   below roughly 15 % volume.
enum LoudnessCompensation {

    // MARK: ISO 226:2023, Table 1

    static let frequencies: [Double] = [
        20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800,
        1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000, 10000, 12500,
    ]
    /// Exponent for loudness perception, α_f.
    static let alphaF: [Double] = [
        0.635, 0.602, 0.569, 0.537, 0.509, 0.482, 0.456, 0.433, 0.412, 0.391, 0.373, 0.357,
        0.343, 0.330, 0.320, 0.311, 0.303, 0.300, 0.295, 0.292, 0.290, 0.290, 0.289, 0.289,
        0.289, 0.293, 0.303, 0.323, 0.354,
    ]
    /// Magnitude of the linear transfer function normalised at 1 kHz, L_U, in dB.
    static let transferDB: [Double] = [
        -31.5, -27.2, -23.1, -19.3, -16.1, -13.1, -10.4, -8.2, -6.3, -4.6, -3.2, -2.1, -1.2,
        -0.5, 0.0, 0.4, 0.5, 0.0, -2.7, -4.2, -1.2, 1.4, 2.3, 1.0, -2.3, -7.2, -11.2, -10.9,
        -3.5,
    ]
    /// Threshold of hearing, T_f, in dB.
    static let thresholdDB: [Double] = [
        78.1, 68.7, 59.5, 51.1, 44.0, 37.5, 31.5, 26.5, 22.1, 17.9, 14.4, 11.4, 8.6, 6.2,
        4.4, 3.0, 2.2, 2.4, 3.5, 1.7, -1.3, -4.2, -6.0, -5.4, -1.5, 6.0, 12.6, 13.9, 12.3,
    ]
    private static let index1kHz = 17

    /// ISO 226:2023 Formula (1): the sound pressure level, at each table frequency, of a pure
    /// tone heard as loud as `phon`. Clamped to 20–90 phon, the range where it is normative.
    static func contourDB(phon: Double) -> [Double] {
        let ln = min(max(phon, 20), 90)
        return frequencies.indices.map { i in
            let af = alphaF[i], lu = transferDB[i], tf = thresholdDB[i]
            let x = pow(4e-10, 0.3 - af) * (pow(10, 0.03 * ln) - pow(10, 0.072))
                  + pow(10, af * (tf + lu) / 10)
            return 10 / af * log10(x) - lu
        }
    }

    // MARK: Compensation

    static let referencePhon = 80.0
    static let lowShelfHz: Float = 200
    static let highShelfHz: Float = 8000
    static let maxLowGainDB = 6.0
    static let maxHighGainDB = 3.0

    /// How much each table frequency must rise, relative to 1 kHz, for `phon` to keep the
    /// balance it has at the reference level.
    static func targetDB(phon: Double) -> [Double] {
        let now = contourDB(phon: phon), ref = contourDB(phon: referencePhon)
        return frequencies.indices.map { i in
            (now[i] - now[index1kHz]) - (ref[i] - ref[index1kHz])
        }
    }

    static let minTrackLUFSOffsetDB = -10.0
    static let maxTrackLUFSOffsetDB = 4.0

    static func bands(lowGainDB: Double, highGainDB: Double) -> [EQBand] {
        let shelfBW = EQPreset.constantQBandwidth(forQ: Float(1.0 / 2.0.squareRoot()))
        return [
            EQBand(frequency: lowShelfHz, gain: Float(lowGainDB), bandwidth: shelfBW, filterType: .lowShelf),
            EQBand(frequency: highShelfHz, gain: Float(highGainDB), bandwidth: shelfBW, filterType: .highShelf),
        ]
    }

    /// Least-squares fit of the two shelves to `targetDB` at `sampleRate`. Below 40 Hz the
    /// error is weighted at 0.3: music carries little there, and every dB fitted there is
    /// paid for in preamp.
    static func shelfGains(phon: Double, sampleRate: Double = 48000) -> (low: Double, high: Double) {
        guard phon < referencePhon else { return (0, 0) }
        let sr = sampleRate > 0 ? sampleRate : 48000
        let target = targetDB(phon: phon)
        let weight = frequencies.map { $0 < 40 ? 0.3 : 1.0 }
        func response(_ low: Double, _ high: Double) -> [Double] {
            FrequencyResponse.responseDB(bands: bands(lowGainDB: low, highGainDB: high),
                                         globalGainDB: 0, sampleRate: sr, freqs: frequencies)
        }
        // The shelves' dB response is almost exactly proportional to their gain (≤ 0.33 dB
        // off up to 12 dB), so a linear solve converges in a few corrective passes.
        let basisLow  = FrequencyResponse.responseDB(bands: [bands(lowGainDB: 1, highGainDB: 0)[0]],
                                                     globalGainDB: 0, sampleRate: sr, freqs: frequencies)
        let basisHigh = FrequencyResponse.responseDB(bands: [bands(lowGainDB: 0, highGainDB: 1)[1]],
                                                     globalGainDB: 0, sampleRate: sr, freqs: frequencies)
        var low = 0.0, high = 0.0
        for _ in 0..<4 {
            let current = response(low, high)
            var a11 = 0.0, a12 = 0.0, a22 = 0.0, r1 = 0.0, r2 = 0.0
            for i in frequencies.indices {
                let w = weight[i] * weight[i], e = target[i] - current[i]
                a11 += w * basisLow[i] * basisLow[i]
                a12 += w * basisLow[i] * basisHigh[i]
                a22 += w * basisHigh[i] * basisHigh[i]
                r1 += w * basisLow[i] * e
                r2 += w * basisHigh[i] * e
            }
            let det = a11 * a22 - a12 * a12
            guard abs(det) > 1e-12 else { break }
            low  += (a22 * r1 - a12 * r2) / det
            high += (a11 * r2 - a12 * r1) / det
        }
        high = min(high, target[target.count - 1])
        return (min(max(low, 0), maxLowGainDB), min(max(high, 0), maxHighGainDB))
    }

    // MARK: Level model (Sony WH-1000XM5 wired & powered on, built-in 3.5 mm jack)

    /// Sony WH-1000XM5 wired/powered-on voltage sensitivity (dB SPL/Vrms), converted from
    /// Sony's 102 dB/mW @ 48 Ω specification: 102 + 10·log10(1000 / 48) ≈ 115.19 dB SPL/Vrms.
    static let transducerSensitivityDBSPLPerVrms = 102.0 + 10.0 * log10(1000.0 / 48.0)

    /// Full-scale streamed programme at the eardrum, dB SPL: sensitivity + jack + programme.
    /// Built-in Apple Silicon 3.5 mm jack delivers 1.25 Vrms into loads < 150 Ω (XM5 = 48 Ω).
    static let fullScaleProgrammeSPL = transducerSensitivityDBSPLPerVrms + 20 * log10(1.25) - 14.0

    struct Result {
        var preset: EQPreset
        /// Estimated listening level, phon, with the compensation itself applied.
        var phon: Double
        var lowGainDB: Double
        var highGainDB: Double
    }

    /// Appends the compensation to `preset` for a system volume of `volumeDB` at `sampleRate`,
    /// adjusted by a clamped per-track integrated loudness offset `trackLUFSOffsetDB`
    /// (`-10.0 ... +4.0 dB` relative to `-14.0 LUFS`).
    ///
    /// Optional frequency-domain `extraHeadroomCeilingDB` (e.g. exact piecewise F-14 Mix-Fixer
    /// ceiling) is folded into the preamp headroom term ONLY (not into the 1 kHz spectral shape),
    /// keeping the SPL estimate exact while remaining 100% decoupled from live Mix-Fixer gain updates.
    ///
    /// Solved as a fixed point, because the compensation changes the very level it is
    /// computed from: a boost lowers the preamp, which lowers the level, which asks for more.
    /// Damped, and bounded by the caps, it settles within a dozen passes.
    static func apply(
        to preset: EQPreset,
        volumeDB: Double,
        sampleRate: Double = 48000,
        trackLUFSOffsetDB: Double = 0.0,
        postCeilingDB: Double = 0.0,
        extraHeadroomCeilingDB: ((Double) -> Double)? = nil
    ) -> Result {
        let sr = sampleRate > 0 ? sampleRate : 48000
        let clampedOffset = min(max(trackLUFSOffsetDB, minTrackLUFSOffsetDB), maxTrackLUFSOffsetDB)
        func levelAt1kHz(_ p: EQPreset) -> Double {
            let effectiveGlobalGain: Float
            if extraHeadroomCeilingDB == nil {
                effectiveGlobalGain = p.globalGainDB(sampleRate: sr)
            } else {
                effectiveGlobalGain = EQPreset.preampOffsetDB(
                    forBands: p.bands,
                    sampleRate: sr,
                    extraCeilingDB: extraHeadroomCeilingDB
                ) + p.makeupGainDB
            }
            return FrequencyResponse.responseDB(
                bands: p.bands,
                globalGainDB: effectiveGlobalGain,
                sampleRate: sr,
                freqs: [1000]
            )[0]
        }
        var phon = fullScaleProgrammeSPL + volumeDB + clampedOffset + postCeilingDB + levelAt1kHz(preset)
        var result = Result(preset: preset, phon: phon, lowGainDB: 0, highGainDB: 0)
        for _ in 0..<40 {
            let g = shelfGains(phon: phon, sampleRate: sr)
            var p = preset
            if g.low > 0.01 || g.high > 0.01 {          // at or above reference: no bands at all
                p.bands += bands(lowGainDB: g.low, highGainDB: g.high)
            }
            let next = fullScaleProgrammeSPL + volumeDB + clampedOffset + postCeilingDB + levelAt1kHz(p)
            result = Result(preset: p, phon: next, lowGainDB: g.low, highGainDB: g.high)
            if abs(next - phon) < 0.05 { break }
            phon = 0.5 * (phon + next)
        }
        return result
    }
}
