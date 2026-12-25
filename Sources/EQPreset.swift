import AVFAudio
import Foundation

// MARK: - Helpers

/// Exact Q factor → constant-Q octave bandwidth conversion:
/// `BW(oct) = 2 * asinh(0.5 / Q) / ln(2)`.
private func bw(q: Float) -> Float {
    EQPreset.constantQBandwidth(forQ: q)
}

private func pk(_ f: Float, _ g: Float, q: Float) -> EQBand {
    EQBand(frequency: f, gain: g, bandwidth: bw(q: q), filterType: .parametric)
}
private func ls(_ f: Float, _ g: Float, q: Float) -> EQBand {
    EQBand(frequency: f, gain: g, bandwidth: bw(q: q), filterType: .lowShelf)
}
private func hs(_ f: Float, _ g: Float, q: Float) -> EQBand {
    EQBand(frequency: f, gain: g, bandwidth: bw(q: q), filterType: .highShelf)
}

// MARK: - Models

struct EQBand: Codable, Equatable {
    var frequency: Float
    var gain: Float
    var bandwidth: Float
    var filterType: FilterType

    enum FilterType: String, Codable {
        case parametric, lowShelf, highShelf, lowPass, highPass
        var avType: AVAudioUnitEQFilterType {
            switch self {
            case .parametric: return .parametric
            case .lowShelf:   return .lowShelf
            case .highShelf:  return .highShelf
            case .lowPass:    return .lowPass
            case .highPass:   return .highPass
            }
        }
    }
}

enum PresetCategory: String, CaseIterable {
    case utility   = "General"
    case bass      = "Bass-heavy"
    case pop       = "Pop / Mainstream"
    case rock      = "Rock / Metal"
    case acoustic  = "Acoustic / Classical"
    case world     = "Latin / World / Reggae"
    case ambient   = "Ambient / Indie"
    case voice     = "Speech / Dialogue"
}

struct EQPreset: Codable, Equatable, Identifiable {
    var id: String { name }
    var name: String
    /// The preset's own filters. When `usesDeviceBaseline` is true these are ONLY the
    /// genre delta — the active output device's baseline correction is prepended by
    /// `resolved(baseline:)` before the preset reaches the EQ node.
    var bands: [EQBand]
    /// True for music presets, which sit on top of a per-device baseline (Sony XM5
    /// correction on the built-in jack, desktop 2.1 baseline on other allowed outputs).
    /// False for standalone presets (flat, voice) whose filters are absolute.
    var usesDeviceBaseline: Bool = false
    var categoryRaw: String

    /// Constant gain (dB) added to the EQ output to compensate for the average
    /// RMS loss caused by significant cuts (e.g. Harman correction's 100-200 Hz dip).
    /// Without this, presets with heavy bass-region cuts feel ~3-4 dB quieter than
    /// bypass even though their peak levels are similar — the energy distribution
    /// matters for perceived loudness. The limiter handles any momentary clipping.
    var makeupGainDB: Float

    /// Optional explicit global gain (dB) set by `AudioEngine` when holding a static
    /// worst-case Mix-Fixer headroom budget (preventing 1 Hz preamp pumping) while keeping
    /// the UI curve aligned 1:1 with `AVAudioUnitEQ.globalGain`. Excluded from `CodingKeys`
    /// so persisted JSON payloads remain backwards-compatible.
    var globalGainOverrideDB: Float? = nil

    private enum CodingKeys: String, CodingKey {
        case name, bands, usesDeviceBaseline, categoryRaw, makeupGainDB
    }

    var category: PresetCategory { PresetCategory(rawValue: categoryRaw) ?? .utility }
    var isFlat: Bool { bands.isEmpty || bands.allSatisfy { abs($0.gain) < 0.01 } }

    /// Minimum-phase IIR dispersion headroom margin (dB) applied whenever active EQ bands
    /// exist so cascaded high-Q phase shifts do not overshoot 0 dBFS on brickwalled masters.
    static let dispersionMarginDB: Float = 1.5

    /// Exact constant-Q octave bandwidth for a peaking biquad with quality factor `q`.
    static func constantQBandwidth(forQ q: Float) -> Float {
        2.0 * asinh(0.5 / q) / Float(log(2.0))
    }

    /// Pre-compensates a constant-Q octave bandwidth for Apple's `AVAudioUnitEQ (.parametric)`,
    /// which internally applies RBJ bilinear pre-warping `alpha = sin(w0) * sinh((ln 2 / 2) * BW * w0 / sin(w0))`.
    /// Passing `BW * sin(w0) / w0` cancels the extra `w0 / sin(w0)` factor so live `AVAudioUnitEQ`
    /// matches the exact constant-Q transfer function in `FrequencyResponse` and `biquad_eq.py`.
    static func applePrewarpedBandwidth(
        constQBandwidth: Float,
        frequency: Float,
        sampleRate: Double
    ) -> Float {
        guard sampleRate > 0 else { return constQBandwidth }
        let w0 = 2.0 * Double.pi * Double(frequency) / sampleRate
        guard w0 > 1e-6, w0 < Double.pi - 1e-6 else { return constQBandwidth }
        let prewarped = Double(constQBandwidth) * (sin(w0) / w0)
        return Float(max(0.05, min(5.0, prewarped)))
    }

    /// Computes required negative preamp (dB) for an arbitrary band stack at `sampleRate`:
    /// peak combined magnitude response (plus optional frequency-domain `extraCeilingDB` such as
    /// the exact piecewise F-14 Mix-Fixer reserve) plus `dispersionMarginDB` (1.5 dB) when non-flat.
    static func preampOffsetDB(
        forBands bands: [EQBand],
        sampleRate: Double = 48000,
        extraCeilingDB: ((Double) -> Double)? = nil
    ) -> Float {
        let bandsFlat = bands.isEmpty || bands.allSatisfy { abs($0.gain) < 0.01 }
        if extraCeilingDB == nil && bandsFlat { return 0 }

        let sr = sampleRate > 0 ? sampleRate : 48000
        let baseAxis: [Double]
        if let _ = extraCeilingDB {
            // Include exact F-14 split anchors (2150.0, 2150.01 Hz) alongside the 240-pt log axis
            // so piecewise frequency-domain headroom ceilings are evaluated with zero step error.
            baseAxis = headroomAxisWithF14Anchors
        } else {
            baseAxis = headroomAxis
        }

        let nyqLimit = min(sr * 0.495, 96000.0)
        let axis: [Double]
        if sr < 40500 {
            axis = baseAxis.filter { $0 < nyqLimit }
        } else if sr > 40500 && nyqLimit > FrequencyResponse.maxHz + 1.0 {
            axis = baseAxis + FrequencyResponse.ultrasonicAnchors(upTo: nyqLimit)
        } else {
            axis = baseAxis
        }
        guard !axis.isEmpty else { return bandsFlat && extraCeilingDB == nil ? 0 : -dispersionMarginDB }

        var response = FrequencyResponse.responseDB(
            bands: bands, globalGainDB: 0, sampleRate: sr, freqs: axis
        )
        var hasExtraCeiling = false
        if let extraCeilingDB {
            for i in axis.indices {
                let extra = max(0.0, extraCeilingDB(axis[i]))
                if extra > 0.001 { hasExtraCeiling = true }
                response[i] += extra
            }
        }
        if bandsFlat && !hasExtraCeiling { return 0 }
        let combinedPeak = response.max() ?? 0
        return -(max(0, Float(combinedPeak)) + dispersionMarginDB)
    }

    /// Headroom (dB) at `sampleRate`: enough cut to keep combined EQ magnitude + minimum-phase
    /// dispersion clear of 0 dBFS.
    func preampOffsetDB(sampleRate: Double) -> Float {
        Self.preampOffsetDB(forBands: bands, sampleRate: sampleRate)
    }

    /// Headroom (dB) at the default 48 kHz rate.
    var preampOffsetDB: Float { preampOffsetDB(sampleRate: 48000) }

    private static let headroomAxis = FrequencyResponse.frequencyAxis(points: 240)
    private static let headroomAxisWithF14Anchors: [Double] = {
        var pts = FrequencyResponse.frequencyAxis(points: 240)
        pts.append(FrequencyResponse.f14SplitHz)
        pts.append(FrequencyResponse.f14SplitHz + 0.01)
        pts.sort()
        return pts
    }()

    /// Final globalGain (dB) at the default 48 kHz rate (or `globalGainOverrideDB` if set).
    var globalGainDB: Float { globalGainOverrideDB ?? (preampOffsetDB + makeupGainDB) }

    /// Final globalGain (dB) at `sampleRate` (or `globalGainOverrideDB` if set).
    func globalGainDB(sampleRate: Double) -> Float {
        globalGainOverrideDB ?? (preampOffsetDB(sampleRate: sampleRate) + makeupGainDB)
    }

    init(name: String, category: PresetCategory, bands: [EQBand],
         usesDeviceBaseline: Bool = false, makeupGainDB: Float = 0,
         globalGainOverrideDB: Float? = nil) {
        self.name = name
        self.categoryRaw = category.rawValue
        self.bands = bands
        self.usesDeviceBaseline = usesDeviceBaseline
        self.makeupGainDB = makeupGainDB
        self.globalGainOverrideDB = globalGainOverrideDB
    }

    /// Returns the preset with the given device baseline folded in, ready for the EQ node.
    /// Standalone presets (flat, voice) are returned unchanged. Resolving keeps `bands`,
    /// `preampOffsetDB` and `globalGainDB` correct for the device actually in use —
    /// applying the Sony XM5 headphone correction to, say, desk speakers would be wrong, so a
    /// non-headphone output resolves against its own speaker baseline (or empty baseline).
    func resolved(baseline: [EQBand]) -> EQPreset {
        guard usesDeviceBaseline else { return self }
        var copy = self
        copy.bands = baseline + bands
        copy.usesDeviceBaseline = false   // already folded in; don't apply twice
        return copy
    }
}

// MARK: - Sony WH-1000XM5 measurement-derived baseline (Oratory1990 / AutoEq)
//
// Target: Sony WH-1000XM5 (powered on / ANC on, wired) → Harman Over-Ear 2018.
// Exact 10-band GRAS measurement from jaakkopasanen/AutoEq:
//   results/oratory1990/over-ear/Sony WH-1000XM5/Sony WH-1000XM5 ParametricEQ.txt
// Preamp is computed dynamically by `EQPreset.preampOffsetDB` (~ -6.2 dB on Natural).
let xm5Baseline: [EQBand] = [
    ls(105,   -3.2, q: 0.70),   // trims XM5 low-bass bloat
    pk(63,    +0.4, q: 2.13),   // subtle sub-bass fill
    pk(173,   -5.6, q: 0.96),   // main XM5 mid-bass mud cut
    pk(875,   -1.2, q: 4.07),   // lower-mid cleanup
    pk(1197,  +1.0, q: 3.28),   // vocal body restoration
    pk(1327,  +3.3, q: 0.58),   // broad midrange clarity lift
    pk(2448,  +6.9, q: 2.46),   // fills XM5 upper-mid vocal dip
    pk(3028,  -5.4, q: 2.03),   // tames 3 kHz resonance peak
    pk(6110,  -2.3, q: 5.81),   // smooths sibilance spike
    hs(10000, +4.9, q: 0.70),   // restores rolled-off top-end air
]

// MARK: - Desktop 2.1 speaker baseline
//
// For a small desk-top 2.1 set (satellites + subwoofer, e.g. Logitech Z-series) fed from a
// monitor's audio out. NOT a measurement of one specific model — these are the failure modes
// the whole class shares, so the correction is deliberately gentle and errs toward cutting:
//
//   - Sub can't reproduce below ~45 Hz; feeding it that content only makes it flap and
//     distort → low shelf trims it away (cleaner, not thinner).
//   - Small subs have a one-note hump around 70–90 Hz → slight cut so bass has pitch
//     instead of a single boom.
//   - Small plastic cabinets plus reflection off the desk pile up around 180–250 Hz —
//     this is the "boxy / cardboard" coloration, and the single most audible fault.
//   - Satellites usually sit below ear level and off-axis, so the 2.5–4 kHz presence
//     region drops; vocals sound recessed. Lifting it is what makes the biggest
//     perceived improvement.
//   - Small full-range drivers roll off above ~10 kHz → a modest shelf restores air.
//
// Boosts are capped at +2.5 dB, so `preampOffsetDB` only costs ~2.5 dB of headroom.
// If it ends up too lean or too forward for your room, adjust by ear from here.
let desktopSpeakerBaseline: [EQBand] = [
    ls(45,    -2.0, q: 0.70),   // below the sub's usable range — remove, don't boost
    pk(80,    -2.0, q: 0.90),   // one-note sub hump
    pk(200,   -3.0, q: 1.00),   // cabinet + desk-boundary boxiness  ← most audible fix
    pk(500,   +1.0, q: 0.90),   // a little body back into the satellites
    pk(3000,  +2.5, q: 1.00),   // presence: off-axis vocal recession  ← biggest gain
    hs(10000, +2.0, q: 0.70),   // air lost to the small drivers' roll-off
]

/// Helper: a music preset carrying ONLY its genre delta. The device baseline (Sony XM5
/// correction on the built-in jack, desktop 2.1 baseline on other allowed outputs) is
/// prepended later by `EQPreset.resolved(baseline:)`, so the same preset works correctly on both.
/// No makeup gain — the volume drop from the Harman bass-cut is intentional;
/// keeping headroom means the limiter never compresses transients, so dynamics
/// stay pristine. User can compensate at the system volume control.
private func musicPreset(_ name: String, _ category: PresetCategory, delta: [EQBand] = []) -> EQPreset {
    EQPreset(name: name, category: category, bands: delta, usesDeviceBaseline: true)
}

// MARK: - Built-in presets

extension EQPreset {

    // MARK: Utility

    static let flat = EQPreset(name: "Flat (EQ off)", category: .utility, bands: [])

    /// Pure measurement-derived correction. Goal: Sony WH-1000XM5 → Harman Over-Ear 2018 target.
    /// This is what the headphone "should" sound like according to controlled-listening research.
    static let natural = musicPreset("Sony XM5 — Natural (Harman)", .utility)

    // MARK: Bass-driven (baseline + sub-bass extension on top)

    static let hipHop = musicPreset("Hip-Hop / Rap", .bass, delta: [
        pk(50, +2.0, q: 0.7),    // extra 808 sub-bass
    ])

    static let trap = musicPreset("Trap", .bass, delta: [
        pk(40, +4.0, q: 0.6),    // extreme sub for trap 808s
        pk(200, -1.5, q: 1.0),   // keep low-mid clean against heavy sub
    ])

    static let edm = musicPreset("EDM / Electronic / House", .bass, delta: [
        pk(50, +2.0, q: 0.7),    // sub-bass push for dance floor energy
    ])

    static let dnb = musicPreset("Drum & Bass / Dubstep", .bass, delta: [
        pk(50, +3.0, q: 0.7),    // strong sub
        pk(80, -1.0, q: 1.0),    // separation between sub and kick
    ])

    static let rnb = musicPreset("R&B / Soul / Funk", .bass, delta: [
        pk(250, +1.0, q: 1.0),   // warmth fill
        pk(2500, +1.0, q: 1.0),  // gentle vocal presence
    ])

    // MARK: Pop / Mainstream

    static let pop = musicPreset("Pop", .pop, delta: [
        pk(80, +1.0, q: 0.7),    // hint of extra warmth
    ])

    static let kpop = musicPreset("K-Pop / J-Pop", .pop, delta: [
        pk(80, +1.0, q: 0.7),
        pk(12500, -1.5, q: 1.0), // Korean/Japanese mixes often have hot upper treble
    ])

    // MARK: Rock / Metal

    static let rock = musicPreset("Rock", .rock, delta: [
        pk(100, +1.0, q: 0.7),   // bass warmth
        pk(1500, +1.0, q: 1.0),  // guitar body
    ])

    static let metal = musicPreset("Metal", .rock, delta: [
        pk(100, +1.0, q: 0.7),
        pk(1500, +1.0, q: 1.0),
        pk(6000, -1.0, q: 1.2),  // cymbal fizz / digital harshness
    ])

    // MARK: Acoustic / Classical

    static let acoustic = musicPreset("Acoustic / Folk / Country", .acoustic)
    static let jazz     = musicPreset("Jazz", .acoustic)

    static let classical = musicPreset("Classical / Orchestral", .acoustic, delta: [
        pk(40, +1.5, q: 0.7),    // orchestral low extension
    ])

    static let blues = musicPreset("Blues", .acoustic, delta: [
        pk(80, +1.0, q: 0.7),
    ])

    // MARK: World / Latin / Reggae

    static let latin = musicPreset("Latin / Reggaeton", .world, delta: [
        pk(50, +3.0, q: 0.7),    // perreo bass
    ])

    static let reggae = musicPreset("Reggae / Ska / Dancehall", .world, delta: [
        pk(80, +2.0, q: 0.7),
    ])

    static let world = musicPreset("World Music", .world)

    // MARK: Ambient / Indie

    static let indie = musicPreset("Indie / Alternative", .ambient, delta: [
        pk(80, +0.5, q: 0.7),
    ])

    static let ambient = musicPreset("Ambient / New Age", .ambient, delta: [
        pk(50, +1.0, q: 0.7),
    ])

    // MARK: Voice — NOT measurement-derived (different target than music)
    //
    // Speech/podcast goal is intelligibility, not music neutrality. Harman target
    // doesn't apply. Standalone preset focused on:
    //   - cut rumble below speech fundamentals (~150 Hz)
    //   - lift vocal presence band (2-3 kHz)
    //   - kill sibilance harshness (8 kHz, 12 kHz)
    static let voice = EQPreset(
        name: "Vocal / Dialogue / Podcast",
        category: .voice,
        bands: [
            pk(150,   -1.5, q: 0.7),
            pk(2500,  +2.0, q: 1.0),
            pk(8000,  -1.5, q: 1.2),
            pk(12500, -3.0, q: 1.0),
        ]
    )

    // MARK: List

    static let builtIn: [EQPreset] = [
        // Utility
        .flat, .natural,
        // Bass
        .hipHop, .trap, .edm, .dnb, .rnb,
        // Pop
        .pop, .kpop,
        // Rock
        .rock, .metal,
        // Acoustic
        .acoustic, .jazz, .classical, .blues,
        // World
        .latin, .reggae, .world,
        // Ambient
        .indie, .ambient,
        // Voice
        .voice,
    ]
}
