import CoreML
import Darwin
import Foundation

/// Always-on, zero-`sudo` telemetry logger for Poise Mix-Fixer.
///
/// Buffers rolling JSONL records in memory and flushes every 60 s (plus synchronous flush on Quit)
/// to `~/Library/Logs/Poise/ane_telemetry.jsonl`, combining:
///   - Per-inference CoreML latency (ms), track-lock state & predicted 16-band M/S EQ gains (dB)
///   - One-time `MLComputePlan` dispatch shares (`ane_op_share`, `cpu_op_share`, `gpu_op_share`)
///     and honest execution backend label (`cpu_fp32_v2`)
///   - Live zero-sudo `libIOReport.dylib` GPU metrics (`GPU Energy`, `GPUPH`, throttler counters)
///   - Process `phys_footprint` (MB) and macOS `ProcessInfo.thermalState`
///   - Anomaly tripwire on latency spikes `> 25 ms`, GPU throttle increments, or serious/critical thermals.
final class ANETelemetryLogger: @unchecked Sendable {
    struct Snapshot: Sendable {
        var lastANEMs: Double = 0
        var p50ANEMs: Double = 0
        var maxANEMs: Double = 0
        var gpuWatts: Double = 0
        var gpuActivePct: Double = 0
        var totalGPUThrottles: Int64 = 0
        var anomalyCount: Int = 0
        var thermalState: String = "nominal"
        var footprintMB: Double = 0
        var inferenceCount: Int = 0
        var aneOpShare: Double = 0
        var cpuOpShare: Double = 0
        var gpuOpShare: Double = 0
        var computeBackend: String = "cpu_fp32_v2"
        var computePlanRecorded: Bool = false
    }

    // Dynamic libIOReport C bindings (no root required for GPU Energy & GPU Stats)
    private typealias CopyGroupFn = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
    private typealias MergeFn = @convention(c) (CFMutableDictionary, CFDictionary, CFTypeRef?) -> Void
    private typealias CreateSubFn = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>?, UInt64, CFTypeRef?) -> UnsafeMutableRawPointer?
    private typealias CreateSamplesFn = @convention(c) (UnsafeMutableRawPointer, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias CreateDeltaFn = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias GetStrFn = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias GetIntFn = @convention(c) (CFDictionary, Int32) -> Int64
    private typealias GetFormatFn = @convention(c) (CFDictionary) -> UInt8
    private typealias StateCountFn = @convention(c) (CFDictionary) -> Int32
    private typealias StateResFn = @convention(c) (CFDictionary, Int32) -> Int64
    private typealias StateNameFn = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?

    private var libHandle: UnsafeMutableRawPointer?
    private var subRef: UnsafeMutableRawPointer?
    private var subDict: CFMutableDictionary?
    private var createSamplesFn: CreateSamplesFn?
    private var createDeltaFn: CreateDeltaFn?
    private var getGroupFn: GetStrFn?
    private var getNameFn: GetStrFn?
    private var getUnitFn: GetStrFn?
    private var getIntFn: GetIntFn?
    private var getFmtFn: GetFormatFn?
    private var stateCountFn: StateCountFn?
    private var stateResFn: StateResFn?
    private var stateNameFn: StateNameFn?

    private var prevSample: CFDictionary?
    private var prevSampleTime: Double = 0

    /// Default production JSONL telemetry file (`~/Library/Logs/Poise/ane_telemetry.jsonl`).
    static var defaultLogFileURL: URL {
        // Match `~/Library/Application Support/Poise` casing on case-sensitive APFS (ANE-7).
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Poise", isDirectory: true)
            .appendingPathComponent("ane_telemetry.jsonl")
    }

    let logFileURL: URL?
    private let prevLogURL: URL?
    private let maxLogBytes: UInt64 = 10 * 1024 * 1024 // 10 MB auto-rotation
    private let flushIntervalSeconds: Double = 60.0

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.12ohan.Poise.telemetry.io", qos: .utility)
    private var recentLatencies: [Double] = []
    private var pendingLines: [String] = []
    private var lastFlushTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var snap = Snapshot()

    /// Pass `logFileURL: nil` for strictly in-memory telemetry (zero disk I/O in unit tests),
    /// or a temporary file URL for isolated JSONL schema tests (`M4`).
    init(logFileURL: URL? = ANETelemetryLogger.defaultLogFileURL) {
        if let url = logFileURL {
            let logDir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            self.logFileURL = url
            let ext = url.pathExtension.isEmpty ? "jsonl" : url.pathExtension
            let stem = url.deletingPathExtension().lastPathComponent
            self.prevLogURL = logDir.appendingPathComponent("\(stem).prev.\(ext)")
            setupIOReport()
        } else {
            self.logFileURL = nil
            self.prevLogURL = nil
        }
    }

    deinit {
        flush(synchronous: true)
        // Release all CoreFoundation IOReport objects BEFORE dlclose (ANE-7).
        prevSample = nil
        subDict = nil
        if let sub = subRef {
            Unmanaged<AnyObject>.fromOpaque(sub).release()
            subRef = nil
        }
        if let h = libHandle {
            dlclose(h)
            libHandle = nil
        }
    }

    var currentSnapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return snap
    }

    private static func safeDouble(_ v: Double) -> Double {
        v.isFinite ? v : 0.0
    }

    private static func safeFloat(_ v: Float) -> Float {
        v.isFinite ? v : 0.0
    }

    /// Queries `MLComputePlan` once at model load and records true ANE/CPU/GPU op dispatch shares.
    func recordModelComputePlan(modelURL: URL, config: MLModelConfiguration) {
        let units = config.computeUnits
        let backend: String
        switch units {
        case .cpuOnly:
            backend = "cpu_fp32_v2"
        case .all:
            backend = "all"
        case .cpuAndGPU:
            backend = "cpu_and_gpu"
        case .cpuAndNeuralEngine:
            backend = "cpu_and_ne"
        @unknown default:
            backend = "unknown"
        }

        lock.lock()
        snap.computeBackend = backend
        lock.unlock()

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            if #available(macOS 14.4, *) {
                let cfg = MLModelConfiguration()
                cfg.computeUnits = units
                do {
                    let plan = try await MLComputePlan.load(contentsOf: modelURL, configuration: cfg)
                    var aneCount = 0
                    var cpuCount = 0
                    var gpuCount = 0

                    func tally(_ device: MLComputeDevice) {
                        switch device {
                        case .neuralEngine: aneCount += 1
                        case .cpu:          cpuCount += 1
                        case .gpu:          gpuCount += 1
                        @unknown default:   break
                        }
                    }

                    func walkBlock(_ block: MLModelStructure.Program.Block) {
                        for op in block.operations {
                            if let usage = plan.deviceUsage(for: op) {
                                tally(usage.preferred)
                            }
                            for sub in op.blocks {
                                walkBlock(sub)
                            }
                        }
                    }

                    switch plan.modelStructure {
                    case .program(let program):
                        if let mainFn = program.functions["main"] {
                            walkBlock(mainFn.block)
                        } else {
                            for fn in program.functions.values {
                                walkBlock(fn.block)
                            }
                        }
                    case .neuralNetwork(let nn):
                        for layer in nn.layers {
                            if let usage = plan.deviceUsage(for: layer) {
                                tally(usage.preferred)
                            }
                        }
                    default:
                        break
                    }

                    let total = max(1, aneCount + cpuCount + gpuCount)
                    let aneShare = Double(aneCount) / Double(total)
                    let cpuShare = Double(cpuCount) / Double(total)
                    let gpuShare = Double(gpuCount) / Double(total)

                    let ts = Self.safeDouble(Date().timeIntervalSince1970)
                    let planLine = String(
                        format: "{\"ts\":%.3f,\"event\":\"compute_plan\",\"backend\":\"%@\",\"model\":\"%@\",\"ane_ops\":%lld,\"cpu_ops\":%lld,\"gpu_ops\":%lld,\"ane_op_share\":%.4f,\"cpu_op_share\":%.4f,\"gpu_op_share\":%.4f}\n",
                        ts, backend, modelURL.lastPathComponent,
                        Int64(aneCount), Int64(cpuCount), Int64(gpuCount),
                        Self.safeDouble(aneShare), Self.safeDouble(cpuShare), Self.safeDouble(gpuShare)
                    )

                    self.lock.withLock {
                        self.snap.aneOpShare = aneShare
                        self.snap.cpuOpShare = cpuShare
                        self.snap.gpuOpShare = gpuShare
                        self.snap.computeBackend = backend
                        self.snap.computePlanRecorded = true
                        self.pendingLines.append(planLine)
                    }
                } catch {
                    // Leave defaults (0/0/0 with backend cpu_fp32_v2) without disrupting audio.
                }
            }
        }
    }

    private func setupIOReport() {
        guard let h = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return }
        guard let symCopy = dlsym(h, "IOReportCopyChannelsInGroup"),
              let symMerge = dlsym(h, "IOReportMergeChannels"),
              let symSub = dlsym(h, "IOReportCreateSubscription"),
              let symSamp = dlsym(h, "IOReportCreateSamples"),
              let symDelta = dlsym(h, "IOReportCreateSamplesDelta"),
              let symGrp = dlsym(h, "IOReportChannelGetGroup"),
              let symName = dlsym(h, "IOReportChannelGetChannelName"),
              let symUnit = dlsym(h, "IOReportChannelGetUnitLabel"),
              let symInt = dlsym(h, "IOReportSimpleGetIntegerValue"),
              let symFmt = dlsym(h, "IOReportChannelGetFormat"),
              let symSC = dlsym(h, "IOReportStateGetCount"),
              let symSR = dlsym(h, "IOReportStateGetResidency"),
              let symSN = dlsym(h, "IOReportStateGetNameForIndex") else {
            dlclose(h)
            return
        }

        let copyGroup = unsafeBitCast(symCopy, to: CopyGroupFn.self)
        let mergeCh = unsafeBitCast(symMerge, to: MergeFn.self)
        let createSub = unsafeBitCast(symSub, to: CreateSubFn.self)
        let cSamp = unsafeBitCast(symSamp, to: CreateSamplesFn.self)

        guard let eRaw = copyGroup("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue(),
              let gRaw = copyGroup("GPU Stats" as CFString, nil, 0, 0, 0)?.takeRetainedValue(),
              let merged = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, eRaw) else {
            dlclose(h)
            return
        }
        mergeCh(merged, gRaw, nil)

        var sdOut: Unmanaged<CFMutableDictionary>? = nil
        guard let sub = createSub(nil, merged, &sdOut, 0, nil),
              let sd = sdOut?.takeRetainedValue() else {
            dlclose(h)
            return
        }

        self.libHandle = h
        self.subRef = sub
        self.subDict = sd
        self.createSamplesFn = cSamp
        self.createDeltaFn = unsafeBitCast(symDelta, to: CreateDeltaFn.self)
        self.getGroupFn = unsafeBitCast(symGrp, to: GetStrFn.self)
        self.getNameFn = unsafeBitCast(symName, to: GetStrFn.self)
        self.getUnitFn = unsafeBitCast(symUnit, to: GetStrFn.self)
        self.getIntFn = unsafeBitCast(symInt, to: GetIntFn.self)
        self.getFmtFn = unsafeBitCast(symFmt, to: GetFormatFn.self)
        self.stateCountFn = unsafeBitCast(symSC, to: StateCountFn.self)
        self.stateResFn = unsafeBitCast(symSR, to: StateResFn.self)
        self.stateNameFn = unsafeBitCast(symSN, to: StateNameFn.self)

        self.prevSample = cSamp(sub, sd, nil)?.takeRetainedValue()
        self.prevSampleTime = CFAbsoluteTimeGetCurrent()
    }

    private func sampleIOReport() -> (gpuW: Double, gpuActivePct: Double, throttleTotal: Int64, throttleHWPI: Int64, throttleDPE: Int64, throttleIVDM: Int64) {
        guard let sub = subRef, let sd = subDict,
              let cSamp = createSamplesFn, let cDelta = createDeltaFn,
              let gGrp = getGroupFn, let gName = getNameFn, let gUnit = getUnitFn,
              let gInt = getIntFn, let gFmt = getFmtFn,
              let sCnt = stateCountFn, let sRes = stateResFn, let sNam = stateNameFn,
              let prev = prevSample,
              let curr = cSamp(sub, sd, nil)?.takeRetainedValue() else {
            return (0, 0, 0, 0, 0, 0)
        }
        let now = CFAbsoluteTimeGetCurrent()
        let dt = max(now - prevSampleTime, 1e-4)
        guard let delta = cDelta(prev, curr, nil)?.takeRetainedValue() as NSDictionary? else {
            self.prevSample = curr
            self.prevSampleTime = now
            return (0, 0, 0, 0, 0, 0)
        }
        self.prevSample = curr
        self.prevSampleTime = now

        var gpuMj = 0.0
        var gpuActivePct = 0.0
        var thTot: Int64 = 0
        var thHwpi: Int64 = 0
        var thDpe: Int64 = 0
        var thIvdm: Int64 = 0

        if let arr = delta["IOReportChannels"] as? NSArray {
            for item in arr {
                guard let ch = item as? NSDictionary else { continue }
                let grp = gGrp(ch)?.takeUnretainedValue() as String? ?? ""
                let name = gName(ch)?.takeUnretainedValue() as String? ?? ""
                let fmt = gFmt(ch)

                if grp == "Energy Model" && fmt == 1 && name == "GPU Energy" {
                    let v = gInt(ch, 0)
                    let unit = (gUnit(ch)?.takeUnretainedValue() as String? ?? "").trimmingCharacters(in: .whitespaces)
                    switch unit {
                    case "nJ": gpuMj += Double(v) / 1_000_000.0
                    case "uJ": gpuMj += Double(v) / 1_000.0
                    case "mJ": gpuMj += Double(v)
                    case "J":  gpuMj += Double(v) * 1_000.0
                    default:   gpuMj += Double(v)
                    }
                } else if grp == "GPU Stats" {
                    if fmt == 1 {
                        let trimmed = name.trimmingCharacters(in: .whitespaces)
                        if trimmed == "Throttle Counter Total" { thTot += gInt(ch, 0) }
                        else if trimmed == "Throttle Counter HWPI" { thHwpi += gInt(ch, 0) }
                        else if trimmed == "Throttle Counter DPE" { thDpe += gInt(ch, 0) }
                        else if trimmed == "Throttle Counter IVDM" { thIvdm += gInt(ch, 0) }
                    } else if fmt == 2 && name == "GPUPH" {
                        let n = sCnt(ch)
                        var idle: Int64 = 0
                        var active: Int64 = 0
                        for idx in 0..<n {
                            let sn = sNam(ch, idx)?.takeUnretainedValue() as String? ?? ""
                            let r = sRes(ch, idx)
                            if sn == "IDLE" || sn == "OFF" || sn == "DOWN" { idle += r } else { active += r }
                        }
                        if idle + active > 0 {
                            gpuActivePct = 100.0 * Double(active) / Double(idle + active)
                        }
                    }
                }
            }
        }
        return (Self.safeDouble((gpuMj / dt) / 1000.0), Self.safeDouble(gpuActivePct), thTot, thHwpi, thDpe, thIvdm)
    }

    private static func currentFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return safeDouble(Double(info.phys_footprint) / (1024.0 * 1024.0))
    }

    private static func thermalString() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// Record one inference tick (called from MixFixerEngine's background serial queue).
    func recordInference(
        featureMs: Double,
        inferMs: Double,
        appliedGainsDB: [Float],
        strength: Float,
        inputRMS: Float,
        lockState: String = "converging"
    ) {
        let safeFeatMs = Self.safeDouble(featureMs)
        let safeInferMs = Self.safeDouble(inferMs)
        let safeStrength = Self.safeFloat(strength)
        let safeRMS = Self.safeFloat(inputRMS)

        let io = sampleIOReport()
        let thermal = Self.thermalString()
        let footMB = Self.currentFootprintMB()
        // Honest anomaly criteria: latency spikes > 25 ms (allowing minor OS scheduling jitter
        // above ~10.7-12 ms LockedMSNet CPU inference), GPU throttle increments, or serious/critical thermals.
        let anomaly = (safeInferMs > 25.0) || (io.throttleTotal > 0) || (thermal == "serious" || thermal == "critical")

        let nowWall = CFAbsoluteTimeGetCurrent()
        var shouldFlush = false

        lock.lock()
        recentLatencies.append(safeInferMs)
        if recentLatencies.count > 120 { recentLatencies.removeFirst() }
        let sorted = recentLatencies.sorted()
        let p50 = sorted[sorted.count / 2]
        snap.lastANEMs = safeInferMs
        snap.p50ANEMs = p50
        snap.maxANEMs = max(snap.maxANEMs, safeInferMs)
        snap.gpuWatts = io.gpuW
        snap.gpuActivePct = io.gpuActivePct
        snap.totalGPUThrottles += io.throttleTotal
        if anomaly { snap.anomalyCount += 1 }
        snap.thermalState = thermal
        snap.footprintMB = footMB
        snap.inferenceCount += 1

        let backend = snap.computeBackend
        let aneShare = Self.safeDouble(snap.aneOpShare)
        let cpuShare = Self.safeDouble(snap.cpuOpShare)
        let gpuShare = Self.safeDouble(snap.gpuOpShare)

        let gainsStr = appliedGainsDB.map { String(format: "%.2f", Double(Self.safeFloat($0))) }.joined(separator: ",")
        let midSlice = (0..<8).map { $0 < appliedGainsDB.count ? appliedGainsDB[$0] : Float(0.0) }
        let sideSlice = (0..<8).map { (8 + $0) < appliedGainsDB.count ? appliedGainsDB[8 + $0] : Float(0.0) }
        let midStr = midSlice.map { String(format: "%.2f", Double(Self.safeFloat($0))) }.joined(separator: ",")
        let sideStr = sideSlice.map { String(format: "%.2f", Double(Self.safeFloat($0))) }.joined(separator: ",")
        let ts = Self.safeDouble(Date().timeIntervalSince1970)
        let line = String(
            format: "{\"ts\":%.3f,\"backend\":\"%@\",\"lock_state\":\"%@\",\"ane_op_share\":%.4f,\"cpu_op_share\":%.4f,\"gpu_op_share\":%.4f,\"feat_ms\":%.2f,\"ane_ms\":%.2f,\"mini_ms\":%.2f,\"gpu_w\":%.2f,\"gpu_active_pct\":%.1f,\"gpu_heavy\":%@,\"gpu_throttle_total\":%lld,\"gpu_throttle_hwpi\":%lld,\"gpu_throttle_dpe\":%lld,\"gpu_throttle_ivdm\":%lld,\"footprint_mb\":%.1f,\"thermal\":\"%@\",\"strength\":%.2f,\"rms\":%.4f,\"anomaly\":%@,\"gains_db\":[%@],\"mid_gains_db\":[%@],\"side_gains_db\":[%@]}\n",
            ts, backend, lockState, aneShare, cpuShare, gpuShare,
            safeFeatMs, safeInferMs, safeInferMs,
            io.gpuW, io.gpuActivePct, (io.gpuW > 50.0 || io.gpuActivePct > 80.0) ? "true" : "false",
            io.throttleTotal, io.throttleHWPI, io.throttleDPE, io.throttleIVDM,
            footMB, thermal, Double(safeStrength), Double(safeRMS), anomaly ? "true" : "false",
            gainsStr, midStr, sideStr
        )

        pendingLines.append(line)
        if nowWall - lastFlushTime >= flushIntervalSeconds || pendingLines.count >= 256 {
            lastFlushTime = nowWall
            shouldFlush = true
        }
        lock.unlock()

        if shouldFlush {
            flush(synchronous: false)
        }
    }

    /// Flush buffered JSONL lines to disk. Pass `synchronous: true` during app termination.
    func flush(synchronous: Bool = false) {
        lock.lock()
        guard let url = logFileURL, let prevURL = prevLogURL else {
            pendingLines.removeAll(keepingCapacity: true)
            lastFlushTime = CFAbsoluteTimeGetCurrent()
            lock.unlock()
            return
        }
        guard !pendingLines.isEmpty else {
            lock.unlock()
            if synchronous {
                ioQueue.sync {}
            }
            return
        }
        let batch = pendingLines.joined()
        pendingLines.removeAll(keepingCapacity: true)
        lastFlushTime = CFAbsoluteTimeGetCurrent()
        lock.unlock()

        let maxBytes = maxLogBytes

        let work: @Sendable () -> Void = {
            Self.appendBatch(batch, to: url, prevURL: prevURL, maxLogBytes: maxBytes)
        }
        if synchronous {
            ioQueue.sync(execute: work)
        } else {
            ioQueue.async(execute: work)
        }
    }

    private static func appendBatch(_ text: String, to logFileURL: URL, prevURL: URL, maxLogBytes: UInt64) {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: logFileURL.path),
           let sz = attrs[.size] as? UInt64, sz >= maxLogBytes {
            try? fm.removeItem(at: prevURL)
            try? fm.moveItem(at: logFileURL, to: prevURL)
        }
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        if fm.fileExists(atPath: logFileURL.path),
           let fh = try? FileHandle(forWritingTo: logFileURL) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        } else {
            try? data.write(to: logFileURL, options: .atomic)
        }
    }
}
