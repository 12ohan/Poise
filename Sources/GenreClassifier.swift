import Accelerate
// @preconcurrency: AVAudioConverter's input block is declared @Sendable but is called
// SYNCHRONOUSLY, on the calling thread, during `convert(to:error:withInputFrom:)`. The buffer it
// captures never crosses a thread. AVFAudio simply predates strict concurrency annotations, and
// this states that rather than silencing a real race.
@preconcurrency import AVFoundation
import CoreMedia
#if !APP_STORE
import CoreML
#endif
import Foundation
import SoundAnalysis

/// Runs Apple's built-in SoundAnalysis speech-vs-music gate (all builds, zero bundled weights)
/// and, in non-App-Store builds, the Discogs-EffNet CoreML model to classify music style
/// when catalog lookup (Spotify/iTunes) fails or returns a low-confidence match.
///
/// An actor, not a class, so overlapping classifications never race on shared `FFTSetup`.
@available(macOS 14.2, *)
actor GenreClassifier {
    #if !APP_STORE
    private let model: MLModel?
    private let mel: MelSpectrogram?
    private let styles: [String]            // 400 labels, "Parent---Style"
    private let families: [PresetFamily]    // precomputed family per style index
    #endif

    /// Minimum RMS required before running SoundAnalysis or Discogs-EffNet (E2E-5).
    static let silenceRMSThreshold: Double = 0.0025

    /// Result of a classification pass.
    struct Result: Sendable {
        let family: PresetFamily
        let confidence: Float        // share of aggregate evidence the winning family holds
        let topStyle: String         // most probable individual style (for display)
        let isReliable: Bool         // false means the UI should avoid forcing a genre
    }

    /// Concurrency-safe single-shot feed wrapper for synchronous `AVAudioConverter.convert` callbacks (RT-10).
    private final class MonoConverterFeed: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        private var fed = false

        init(_ buffer: AVAudioPCMBuffer) {
            self.buffer = buffer
        }

        func next(_ outStatus: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
    }

    /// Reuses a SINGLE `SNClassifySoundRequest(.version1)` across all speech-gate invocations
    /// (ANE-8: recreating it per call retained +17.6 MB Malloc memory across repeated runs).
    private final class SharedSpeechGate: @unchecked Sendable {
        static let shared = SharedSpeechGate()

        private let lock = NSLock()
        private var cachedRequest: SNClassifySoundRequest?

        func run(samples: [Float], inputRate: Double) -> SpeechGateResult? {
            guard !samples.isEmpty, inputRate > 0 else { return nil }
            guard GenreClassifier.monoRMS(samples) >= GenreClassifier.silenceRMSThreshold else {
                return nil
            }
            guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate,
                                          channels: 1, interleaved: false),
                  let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count)),
                  let ch = buf.floatChannelData
            else { return nil }

            buf.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { src in
                ch[0].update(from: src.baseAddress!, count: samples.count)
            }

            lock.lock()
            defer { lock.unlock() }

            do {
                let req: SNClassifySoundRequest
                if let existing = cachedRequest {
                    req = existing
                } else {
                    let created = try SNClassifySoundRequest(classifierIdentifier: .version1)
                    created.windowDuration = CMTime(seconds: 1.5, preferredTimescale: 48_000)
                    created.overlapFactor = 0.5
                    cachedRequest = created
                    req = created
                }

                let analyzer = SNAudioStreamAnalyzer(format: fmt)
                let collector = SpeechCollector()
                try analyzer.add(req, withObserver: collector)
                analyzer.analyze(buf, atAudioFramePosition: 0)
                analyzer.completeAnalysis()
                guard collector.windowCount > 0 else { return nil }
                let n = Double(collector.windowCount)
                let speech = collector.speechSum / n
                let music = collector.musicSum / n
                // Pure speech: dominant speech, minimal musical backing (keeps rap/vocals as music).
                let isSpeech = speech >= 0.55 && music < 0.25 && (speech - music) >= 0.35
                let isClearMusic = music >= 0.50 && speech < 0.30
                return SpeechGateResult(isSpeech: isSpeech, isClearMusic: isClearMusic,
                                        speechScore: speech, musicScore: music)
            } catch {
                return nil
            }
        }
    }

    /// Initializes the classifier. Always succeeds so SoundAnalysis speech/music detection
    /// remains active even in `APP_STORE` builds where `DiscogsEffNet.mlmodelc` is absent (E2E-6).
    init?(resourceDir: URL?) {
        #if !APP_STORE
        if let resourceDir {
            let modelURL = resourceDir.appendingPathComponent("DiscogsEffNet.mlmodelc")
            let config = MLModelConfiguration()
            // Pin to ANE + CPU so periodic audio classification never contends with GPU workloads.
            config.computeUnits = .cpuAndNeuralEngine

            if let m = try? MLModel(contentsOf: modelURL, configuration: config),
               let melExtractor = MelSpectrogram(
                   filterbankURL: resourceDir.appendingPathComponent("mel_filterbank_96x257.f32")
               ),
               let txt = try? String(contentsOf: resourceDir.appendingPathComponent("discogs_styles.txt"),
                                     encoding: .utf8) {
                let parsed = txt.split(separator: "\n")
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                if parsed.count == 400 {
                    self.model = m
                    self.mel = melExtractor
                    self.styles = parsed
                    self.families = parsed.map { PresetFamily.fromDiscogsStyle($0) }

                    // Launch self-test: verify the Swift mel matches the Python reference.
                    let selfTest = melExtractor.selfTestMaxDiff(
                        inputURL: resourceDir.appendingPathComponent("selftest_input.f32"),
                        expectedMelURL: resourceDir.appendingPathComponent("selftest_mel.f32")
                    )
                    if let d = selfTest {
                        NSLog("GenreClassifier: mel self-test max diff = \(d) (expect < 0.01)")
                    } else {
                        NSLog("GenreClassifier: mel self-test could not run (missing reference files)")
                    }
                    return
                }
            }
            NSLog("GenreClassifier: DiscogsEffNet unavailable; running SoundAnalysis speech gate only")
        }
        self.model = nil
        self.mel = nil
        self.styles = []
        self.families = []
        #endif
    }

    /// Fast mono RMS via vDSP.
    static func monoRMS(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Float = 0
        vDSP_svesq(samples, 1, &sumSq, vDSP_Length(samples.count))
        let meanSq = Double(sumSq) / Double(samples.count)
        guard meanSq.isFinite else { return 0 }
        return sqrt(max(meanSq, 0))
    }

    /// Apple's built-in SoundAnalysis speech-vs-music gate.
    ///
    /// `SNClassifySoundRequest(.version1)` separates pure speech from music (and keeps
    /// vocals/rap over music classified as music) in ~15–25 ms with zero bundled weights.
    struct SpeechGateResult: Sendable {
        let isSpeech: Bool
        let isClearMusic: Bool
        let speechScore: Double
        let musicScore: Double
    }

    private final class SpeechCollector: NSObject, SNResultsObserving {
        var speechSum: Double = 0
        var musicSum: Double = 0
        var windowCount: Int = 0

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let r = result as? SNClassificationResult else { return }
            windowCount += 1
            let sp = max(
                r.classification(forIdentifier: "speech")?.confidence ?? 0,
                r.classification(forIdentifier: "conversation")?.confidence ?? 0,
                r.classification(forIdentifier: "narration")?.confidence ?? 0
            )
            let mu = max(
                r.classification(forIdentifier: "music")?.confidence ?? 0,
                r.classification(forIdentifier: "musical_instrument")?.confidence ?? 0,
                r.classification(forIdentifier: "singing")?.confidence ?? 0
            )
            speechSum += sp
            musicSum += mu
        }
    }

    static func runSpeechGate(samples: [Float], inputRate: Double) -> SpeechGateResult? {
        SharedSpeechGate.shared.run(samples: samples, inputRate: inputRate)
    }

    /// Classify mono audio at `inputRate`. Returns nil if audio is silent (`rms < 0.0025`),
    /// too short, or inference is unavailable/fails.
    func classify(samples: [Float], inputRate: Double, allowVoice: Bool = true) -> Result? {
        // E2E-5: Never feed digital silence into SoundAnalysis or Discogs-EffNet.
        guard !samples.isEmpty, inputRate > 0,
              Self.monoRMS(samples) >= Self.silenceRMSThreshold else {
            return nil
        }

        var allowDiscogsVoice = allowVoice
        if allowVoice, let gate = Self.runSpeechGate(samples: samples, inputRate: inputRate) {
            if gate.isSpeech {
                return Result(family: .voice,
                              confidence: Float(gate.speechScore),
                              topStyle: "Speech",
                              isReliable: true)
            }
            if gate.isClearMusic {
                allowDiscogsVoice = false
            }
        }

        #if !APP_STORE
        guard let model, let mel, styles.count == 400 else { return nil }

        guard let audio16k = Self.resampleTo16k(samples, inputRate: inputRate) else { return nil }
        let need = (MelSpectrogram.patchFrames - 1) * MelSpectrogram.hop + MelSpectrogram.frameSize
        guard audio16k.count >= need else { return nil }

        // Take up to 4 overlapping patches across the buffer; average the activations.
        var starts: [Int] = []
        let maxStart = audio16k.count - need
        let step = max(MelSpectrogram.hop * (MelSpectrogram.patchFrames / 2), 1)
        var s = 0
        while s <= maxStart && starts.count < 4 { starts.append(s); s += step }
        if starts.isEmpty { starts = [0] }

        var summed = [Float](repeating: 0, count: 400)
        var n = 0
        for start in starts {
            guard let patch = mel.patch(from: audio16k, startSample: start),
                  let acts = runModel(model: model, patch: patch) else { continue }
            for i in 0..<400 { summed[i] += acts[i] }
            n += 1
        }
        guard n > 0 else { return nil }
        for i in 0..<400 { summed[i] /= Float(n) }

        // Bounded top-style score prevents broad Discogs buckets ("Folk, World, & Country")
        // from winning on accumulated low-probability noise.
        var familyScore: [PresetFamily: Float] = [:]
        var total: Float = 0
        var activationsByFamily: [PresetFamily: [Float]] = [:]
        for i in 0..<400 {
            activationsByFamily[families[i], default: []].append(summed[i])
        }
        for (family, activations) in activationsByFamily {
            let top = activations.sorted(by: >).prefix(3)
            let weights: [Float] = [1.0, 0.5, 0.25]
            let score = zip(top, weights).reduce(Float.zero) { $0 + $1.0 * $1.1 }
            familyScore[family] = score
            total += score
        }

        var topIdx = 0
        for i in 1..<400 where summed[i] > summed[topIdx] { topIdx = i }
        let topFamily = families[topIdx]

        guard let (sumWinner, sumWinnerScore) = familyScore.max(by: { $0.value < $1.value }) else { return nil }

        var chosenFamily = sumWinner
        var chosenScore = sumWinnerScore
        let shouldRejectAggregateWinner =
            (sumWinner == .voice && (!allowDiscogsVoice || topFamily != .voice))
            || (sumWinner == .world && topFamily != .world)
        if shouldRejectAggregateWinner {
            if let (fam, score) = familyScore.filter({ $0.key != sumWinner })
                                             .max(by: { $0.value < $1.value }) {
                chosenFamily = fam
                chosenScore = score
            }
        }

        let confidence = total > 0 ? chosenScore / total : 0
        let runnerUpScore = familyScore
            .filter { $0.key != chosenFamily }
            .map(\.value)
            .max() ?? 0
        let margin = total > 0 ? (chosenScore - runnerUpScore) / total : 0
        let isReliable: Bool
        if chosenFamily == .world {
            isReliable = topFamily == .world && confidence >= 0.16 && margin >= 0.025
        } else {
            isReliable = confidence >= 0.11 && margin >= 0.012
        }
        return Result(family: chosenFamily, confidence: confidence,
                      topStyle: styles[topIdx], isReliable: isReliable)
        #else
        return nil
        #endif
    }

    #if !APP_STORE
    private func runModel(model: MLModel, patch: [Float]) -> [Float]? {
        guard let arr = try? MLMultiArray(shape: [1, 128, 96], dataType: .float32) else { return nil }
        let ptr = arr.dataPointer.bindMemory(to: Float.self, capacity: patch.count)
        for i in 0..<patch.count { ptr[i] = patch[i] }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["melspectrogram": arr]),
              let out = try? model.prediction(from: provider),
              let acts = out.featureValue(for: "activations")?.multiArrayValue
        else { return nil }

        var result = [Float](repeating: 0, count: 400)
        let unitInnerStride = (acts.strides.last?.intValue == 1)
        if unitInnerStride && acts.dataType == .float16 {
            let aptr = acts.dataPointer.bindMemory(to: Float16.self, capacity: 400)
            for i in 0..<400 { result[i] = Float(aptr[i]) }
        } else if unitInnerStride && acts.dataType == .float32 {
            let aptr = acts.dataPointer.bindMemory(to: Float.self, capacity: 400)
            for i in 0..<400 { result[i] = aptr[i] }
        } else {
            for i in 0..<400 { result[i] = acts[i].floatValue }
        }
        return result
    }
    #endif

    /// High-quality resample to 16kHz mono via AVAudioConverter.
    static func resampleTo16k(_ samples: [Float], inputRate: Double) -> [Float]? {
        if abs(inputRate - 16000) < 1 { return samples }
        guard !samples.isEmpty,
              let inFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate,
                                        channels: 1, interleaved: false),
              let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFmt, to: outFmt),
              let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(samples.count))
        else { return nil }

        inBuf.frameLength = AVAudioFrameCount(samples.count)
        if let ch = inBuf.floatChannelData {
            samples.withUnsafeBufferPointer { src in
                ch[0].update(from: src.baseAddress!, count: samples.count)
            }
        }

        let outCapacity = AVAudioFrameCount(Double(samples.count) * 16000.0 / inputRate + 16)
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: outCapacity) else { return nil }

        let feed = MonoConverterFeed(inBuf)
        var convErr: NSError?
        let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
            feed.next(outStatus)
        }
        guard status != .error, convErr == nil, let ch = outBuf.floatChannelData else { return nil }
        let count = Int(outBuf.frameLength)
        return Array(UnsafeBufferPointer(start: ch[0], count: count))
    }
}
