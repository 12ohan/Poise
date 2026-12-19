import Foundation

/// Outcome of an AppleScript run. Distinguishes between "no data" (success but empty
/// because e.g. the app isn't playing) and "permission/error" so the caller can decide
/// whether to surface a user-visible diagnostic.
enum AppleScriptResult: Sendable {
    case success(String)
    case permissionDenied
    case appNotRunning
    case otherError(Int, String)
}

/// Runs short AppleScript snippets asynchronously on **per-target-app isolated serial queues**
/// with bounded in-flight depth (`maxInFlight = 2`) so a hung browser NEVER stalls Spotify,
/// Apple Music, or other apps (RT-7).
///
/// In non-App-Store builds, executes via `/usr/bin/osascript` child `Process` so timeouts or
/// `boundedRead` cancellations cleanly call `proc.terminate()`. In App Store sandboxed builds,
/// executes in-process via `NSAppleScript` on per-target isolated queues so App Sandbox Apple
/// Event entitlements remain intact.
enum AppleScriptRunner {
    private static let defaultTimeout: TimeInterval = 4.0
    private static let maxInFlightPerTarget = 2

    private final class TargetLane: @unchecked Sendable {
        let queue: DispatchQueue
        private let lock = NSLock()
        private var inFlight = 0

        init(targetKey: String) {
            self.queue = DispatchQueue(
                label: "com.12ohan.Poise.applescript.\(targetKey)",
                qos: .userInitiated
            )
        }

        func tryAcquireSlot() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard inFlight < AppleScriptRunner.maxInFlightPerTarget else { return false }
            inFlight += 1
            return true
        }

        func releaseSlot() {
            lock.lock()
            inFlight = max(0, inFlight - 1)
            lock.unlock()
        }
    }

    private final class LaneRegistry: @unchecked Sendable {
        static let shared = LaneRegistry()
        private let lock = NSLock()
        private var lanes: [String: TargetLane] = [:]

        func lane(for targetKey: String) -> TargetLane {
            lock.lock(); defer { lock.unlock() }
            if let existing = lanes[targetKey] { return existing }
            let created = TargetLane(targetKey: targetKey)
            lanes[targetKey] = created
            return created
        }
    }

    /// Parses target app bundle ID or app name from `tell application [id] "..."` so each
    /// target app gets its own isolated serial lane.
    private static func targetKey(from source: String) -> String {
        let patterns = [
            #"tell\s+application\s+id\s+"([^"]+)""#,
            #"tell\s+application\s+"([^"]+)""#,
        ]
        for pattern in patterns {
            if let rx = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
               let m = rx.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
               m.numberOfRanges >= 2,
               let r = Range(m.range(at: 1), in: source) {
                let raw = String(source[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty { return raw.lowercased() }
            }
        }
        return "default"
    }

    /// Returns just the string output, or nil on any failure. Use `run(_:)` for diagnostics.
    static func runString(_ source: String, timeout: TimeInterval = defaultTimeout) async -> String? {
        if case .success(let s) = await run(source, timeout: timeout) {
            return s.isEmpty ? nil : s
        }
        return nil
    }

    /// Returns a categorized result for diagnostics.
    static func run(_ source: String, timeout: TimeInterval = defaultTimeout) async -> AppleScriptResult {
        let key = targetKey(from: source)
        let lane = LaneRegistry.shared.lane(for: key)
        guard lane.tryAcquireSlot() else {
            return .otherError(-1712, "Target queue busy (\(key))")
        }

        #if !APP_STORE
        let handle = ProcessHandle()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<AppleScriptResult, Never>) in
                lane.queue.async {
                    defer { lane.releaseSlot() }
                    let result = runViaOsascript(source: source, timeout: timeout, handle: handle)
                    cont.resume(returning: result)
                }
            }
        } onCancel: {
            handle.terminate()
        }
        #else
        return await withCheckedContinuation { (cont: CheckedContinuation<AppleScriptResult, Never>) in
            lane.queue.async {
                defer { lane.releaseSlot() }
                cont.resume(returning: runViaNSAppleScript(source: source))
            }
        }
        #endif
    }

    #if !APP_STORE
    private final class ProcessHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var proc: Process?
        private var didCancel = false

        func attach(_ process: Process) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if didCancel { return false }
            proc = process
            return true
        }

        func detach() {
            lock.lock()
            proc = nil
            lock.unlock()
        }

        func terminate() {
            lock.lock()
            didCancel = true
            let p = proc
            lock.unlock()
            if let p, p.isRunning {
                p.terminate()
            }
        }

        var wasCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return didCancel
        }
    }

    private static func runViaOsascript(source: String, timeout: TimeInterval, handle: ProcessHandle) -> AppleScriptResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-"]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        guard handle.attach(proc) else {
            return .otherError(-1712, "AppleScript cancelled before launch")
        }
        defer { handle.detach() }

        let doneSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in doneSem.signal() }

        do {
            try proc.run()
        } catch {
            proc.terminationHandler = nil
            return .otherError(-1, "osascript launch failed: \(error.localizedDescription)")
        }

        if let data = source.data(using: .utf8) {
            // Use throwing Swift FileHandle API so an early child exit (EPIPE) never throws an
            // uncatchable Objective-C NSException (SIGABRT).
            try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
        }
        try? stdinPipe.fileHandleForWriting.close()

        // Drain stdout/stderr asynchronously to avoid pipe-buffer deadlock on large DOM returns.
        let outBox = DataBox()
        let errBox = DataBox()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
            readGroup.leave()
        }
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
            readGroup.leave()
        }

        let waitResult = doneSem.wait(timeout: .now() + max(0.5, timeout))
        if waitResult == .timedOut {
            if proc.isRunning {
                proc.terminate()
            }
            // Brief grace period; escalate to SIGKILL if child ignores SIGTERM.
            if doneSem.wait(timeout: .now() + 0.25) == .timedOut, proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                _ = doneSem.wait(timeout: .now() + 0.25)
            }
            _ = readGroup.wait(timeout: .now() + 0.25)
            return .otherError(-1712, "AppleScript timed out after \(timeout)s")
        }

        _ = readGroup.wait(timeout: .now() + 0.5)

        if handle.wasCancelled {
            return .otherError(-1712, "AppleScript cancelled")
        }

        let outStr = String(data: outBox.get(), encoding: .utf8) ?? ""
        let errStr = (String(data: errBox.get(), encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if proc.terminationStatus == 0 {
            // Strip only the single trailing newline emitted by osascript.
            let cleaned = outStr.hasSuffix("\n") ? String(outStr.dropLast()) : outStr
            return .success(cleaned)
        }

        return parseOsascriptError(errStr)
    }

    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ d: Data) { lock.lock(); data = d; lock.unlock() }
        func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
    }

    private static func parseOsascriptError(_ msg: String) -> AppleScriptResult {
        var code = -1
        if let rx = try? NSRegularExpression(pattern: #"\((-?\d+)\)\s*$"#),
           let m = rx.firstMatch(in: msg, range: NSRange(msg.startIndex..., in: msg)),
           m.numberOfRanges >= 2,
           let r = Range(m.range(at: 1), in: msg),
           let parsed = Int(msg[r]) {
            code = parsed
        }
        if code == -1743 || msg.contains("(-1743)") {
            return .permissionDenied
        }
        if code == -1728 || msg.contains("(-1728)") || msg.lowercased().contains("isn't running") {
            return .appNotRunning
        }
        return .otherError(code, msg)
    }
    #else
    private static func runViaNSAppleScript(source: String) -> AppleScriptResult {
        guard let script = NSAppleScript(source: source) else {
            return .otherError(-1, "NSAppleScript init failed")
        }
        var errorDict: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorDict)
        if let err = errorDict {
            let code = (err[NSAppleScript.errorNumber] as? Int) ?? -1
            let msg  = (err[NSAppleScript.errorMessage] as? String) ?? ""
            if code == -1743 { return .permissionDenied }
            if code == -1728 || msg.lowercased().contains("isn't running") { return .appNotRunning }
            return .otherError(code, msg)
        }
        return .success(descriptor.stringValue ?? "")
    }
    #endif
}
