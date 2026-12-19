#if !APP_STORE
import Accelerate
import Foundation

/// Long-term average spectrum of what actually gets played, accumulated per artist.
///
/// Thread-safe (`@unchecked Sendable` with internal state lock + dedicated serial `ioQueue`)
/// so `accumulate(...)` runs off `@MainActor`, disk writes never race, `save(synchronous: true)`
/// guarantees 100% quit-save reliability (RT-8), and a 200-entry LRU cap bounds disk growth (ANE-8).
///
/// Compiled out of the App Store build entirely.
final class SpectrumMeasurement: @unchecked Sendable {
    static let fftSize = 8192
    static let maxEntries = 200
    private static let maxTitlesPerArtist = 50
    private let log2n: vDSP_Length = 13
    private let fftSetup: FFTSetup
    private let window: [Float]

    /// The shared analysis axis: 1/24 octave, 20 Hz → 20 kHz.
    static let gridPointsPerOctave = 24.0
    static let gridLow = 20.0
    static let gridHigh = 20_000.0
    static let grid: [Double] = {
        let n = Int((log2(gridHigh / gridLow) * gridPointsPerOctave).rounded())
        return (0...n).map { gridLow * pow(2.0, Double($0) / gridPointsPerOctave) }
    }()

    private enum CellSource {
        case bins(ClosedRange<Int>)
        case interpolate(lower: Int, upper: Int, t: Double)
    }

    private struct Entry {
        var power: [Double]        // one running sum per grid cell
        var frames: Int
        var preset: String
        var titles: Set<String>
        var lastUpdated: TimeInterval
    }

    private let stateLock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.12ohan.Poise.measurement.io", qos: .utility)
    private let storageURL: URL
    private var cellSources: [CellSource] = []
    private var cellSourceRate: Double = 0
    private var entries: [String: Entry] = [:]
    private var writesPending = 0

    static let fileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Poise", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("spectrum-measurements.json")
    }()

    init?(fileURL: URL = SpectrumMeasurement.fileURL) {
        guard let setup = vDSP_create_fftsetup(13, FFTRadix(kFFTRadix2)) else { return nil }
        fftSetup = setup
        storageURL = fileURL
        var w = [Float](repeating: 0, count: Self.fftSize)
        vDSP_hann_window(&w, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_NORM))
        window = w
        load()
    }

    deinit { vDSP_destroy_fftsetup(fftSetup) }

    var totalFrames: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return entries.values.reduce(0) { $0 + $1.frames }
    }

    var artistCount: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return entries.count
    }

    /// Folds one snapshot of mono audio into the artist's running average. Safe to call off `@MainActor`.
    func accumulate(samples: [Float], rate: Double, artist: String, title: String, preset: String) {
        let n = Self.fftSize
        guard samples.count >= n, rate > 0 else { return }

        var shouldSave = false
        stateLock.lock()
        if rate != cellSourceRate { rebuildCellSourcesLocked(rate: rate) }

        let now = Date().timeIntervalSince1970
        let key = artist.lowercased()
        var entry = entries[key] ?? Entry(power: [Double](repeating: 0, count: Self.grid.count),
                                         frames: 0, preset: preset, titles: [], lastUpdated: now)
        entry.preset = preset
        entry.lastUpdated = now
        if !title.isEmpty {
            if entry.titles.count < Self.maxTitlesPerArtist || entry.titles.contains(title) {
                entry.titles.insert(title)
            }
        }

        var realp = [Float](repeating: 0, count: n / 2)
        var imagp = [Float](repeating: 0, count: n / 2)
        var mags  = [Float](repeating: 0, count: n / 2)
        var windowed = [Float](repeating: 0, count: n)
        var binPower = [Double](repeating: 0, count: n / 2)

        var start = 0
        while start + n <= samples.count {
            samples.withUnsafeBufferPointer { src in
                vDSP_vmul(src.baseAddress! + start, 1, window, 1, &windowed, 1, vDSP_Length(n))
            }
            windowed.withUnsafeBufferPointer { wbuf in
                realp.withUnsafeMutableBufferPointer { rp in
                    imagp.withUnsafeMutableBufferPointer { ip in
                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        wbuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { cbuf in
                            vDSP_ctoz(cbuf, 2, &split, 1, vDSP_Length(n / 2))
                        }
                        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(n / 2))
                    }
                }
            }
            for k in 0..<(n / 2) { let m = Double(mags[k]); binPower[k] = m * m }
            for (c, source) in cellSources.enumerated() {
                switch source {
                case .bins(let range):
                    var sum = 0.0
                    for k in range { sum += binPower[k] }
                    entry.power[c] += sum / Double(range.count)
                case .interpolate(let lo, let hi, let t):
                    entry.power[c] += binPower[lo] * (1 - t) + binPower[hi] * t
                }
            }
            entry.frames += 1
            start += n / 2
        }

        entries[key] = entry
        evictLRULocked()
        writesPending += 1
        if writesPending >= 60 { shouldSave = true }
        stateLock.unlock()

        if shouldSave { save(synchronous: false) }
    }

    private func evictLRULocked() {
        guard entries.count > Self.maxEntries else { return }
        let overflow = entries.count - Self.maxEntries
        let victims = entries.sorted { $0.value.lastUpdated < $1.value.lastUpdated }.prefix(overflow)
        for (k, _) in victims {
            entries.removeValue(forKey: k)
        }
    }

    private func rebuildCellSourcesLocked(rate: Double) {
        let binHz = rate / Double(Self.fftSize)
        let bins = Self.fftSize / 2
        let halfCell = pow(2.0, 1.0 / (2 * Self.gridPointsPerOctave))
        cellSources = Self.grid.map { f in
            let lo = Int((f / halfCell / binHz).rounded(.down))
            let hi = Int((f * halfCell / binHz).rounded(.up))
            let clampedLo = max(1, min(lo, bins - 1))
            let clampedHi = max(clampedLo, min(hi, bins - 1))
            if clampedHi > clampedLo { return .bins(clampedLo...clampedHi) }
            let exact = f / binHz
            let k0 = max(1, min(Int(exact.rounded(.down)), bins - 2))
            return .interpolate(lower: k0, upper: k0 + 1, t: min(max(exact - Double(k0), 0), 1))
        }
        cellSourceRate = rate
    }

    // MARK: - Persistence

    struct Stored: Codable, Sendable {
        var gridPointsPerOctave: Double
        var gridLow: Double
        var artists: [String: Artist]
        struct Artist: Codable, Sendable {
            var frames: Int
            var preset: String
            var titles: [String]
            /// Mean power per grid cell, in dB.
            var meanDB: [Float]
            /// Epoch timestamp for LRU eviction (optional for backward compatibility with older files).
            var lastUpdated: Double?
        }
    }

    /// Snapshots state under lock and writes atomically on a private serial `ioQueue`.
    /// Pass `synchronous: true` on app termination to guarantee zero quit-time data loss (RT-8).
    func save(synchronous: Bool = false) {
        let stored: Stored? = {
            stateLock.lock(); defer { stateLock.unlock() }
            writesPending = 0
            evictLRULocked()
            guard !entries.isEmpty else { return nil }
            var artists: [String: Stored.Artist] = [:]
            for (key, e) in entries where e.frames > 0 {
                let meanDB = e.power.map { Float(10 * log10($0 / Double(e.frames) + 1e-20)) }
                artists[key] = .init(frames: e.frames, preset: e.preset,
                                     titles: Array(e.titles).sorted(), meanDB: meanDB,
                                     lastUpdated: e.lastUpdated)
            }
            return Stored(gridPointsPerOctave: Self.gridPointsPerOctave,
                          gridLow: Self.gridLow, artists: artists)
        }()

        guard let stored else { return }
        let targetURL = storageURL
        let work: @Sendable () -> Void = {
            guard let data = try? JSONEncoder().encode(stored) else { return }
            try? data.write(to: targetURL, options: .atomic)
        }
        if synchronous {
            ioQueue.sync(execute: work)
        } else {
            ioQueue.async(execute: work)
        }
    }

    /// Restores previous sessions so a measurement can span weeks of ordinary listening.
    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.gridPointsPerOctave == Self.gridPointsPerOctave,
              stored.gridLow == Self.gridLow else { return }
        stateLock.lock()
        let fallbackTime = Date().timeIntervalSince1970
        for (key, a) in stored.artists where a.frames > 0 && a.meanDB.count == Self.grid.count {
            let power = a.meanDB.map { pow(10.0, Double($0) / 10.0) * Double(a.frames) }
            entries[key] = Entry(power: power, frames: a.frames,
                                 preset: a.preset, titles: Set(a.titles.prefix(Self.maxTitlesPerArtist)),
                                 lastUpdated: a.lastUpdated ?? fallbackTime)
        }
        evictLRULocked()
        stateLock.unlock()
    }
}
#endif
