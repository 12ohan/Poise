import Carbon.OpenScripting
import Foundation
import OSAKit

/// Outcome of an AppleScript run. Distinguishes between "no data" (success but empty
/// because e.g. the app isn't playing) and "permission/error" so the caller can decide
/// whether to surface a user-visible diagnostic.
enum AppleScriptResult: Equatable, Sendable {
    case success(String)
    case permissionDenied
    case appNotRunning
    case otherError(Int, String)
}

/// Runs short AppleScript snippets asynchronously in-process via per-lane `OSAScript` /
/// `OSALanguageInstance` (with `NSAppleScript` fallback) on **per-target-app isolated
/// serial queues** with bounded in-flight depth (`maxInFlightPerTarget = 2`) so a hung
/// browser NEVER stalls Spotify, Apple Music, other apps, or `@MainActor` (RT-7).
///
/// Running in-process eliminates short-lived child processes (preventing macOS
/// WindowServer Mach port exhaustion), while per-lane `OSALanguageInstance` prevents
/// the `-1751` (`errOSAInvalidID`) collisions seen when multiple threads invoke shared
/// `NSAppleScript` concurrently. Every script is wrapped in an explicit Apple Event
/// `with timeout of N seconds` block so hung targets fail cleanly with `-1712`.
enum AppleScriptRunner {
    static let defaultTimeout: TimeInterval = 3.0
    private static let maxInFlightPerTarget = 2
    private static let fallbackLock = NSLock()
    /// Non-UI active proc installed on each background lane's `OSALanguageInstance` so
    /// AppleScript execution on background GCD queues never invokes `AEDefaultActiveProc` ->
    /// `HIToolbox` `WNEInternal` (which stalls on worker threads without UI events).
    private static let backgroundOSAActiveProc: OSAActiveUPP = { _ in OSErr(noErr) }

    private final class TargetLane: @unchecked Sendable {
        let queue: DispatchQueue
        private let lock = NSLock()
        private var inFlight = 0
        /// Dedicated AppleScript OSA component instance owned exclusively by `queue`.
        private var languageInstance: OSALanguageInstance?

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

        /// Must be called ONLY on `self.queue`.
        func ensureLanguageInstance() -> OSALanguageInstance? {
            if let languageInstance { return languageInstance }
            guard let appleScript = OSALanguage(forName: "AppleScript") else { return nil }
            let instance = OSALanguageInstance(language: appleScript)
            _ = OSASetActiveProc(instance.componentInstance, AppleScriptRunner.backgroundOSAActiveProc, nil)
            languageInstance = instance
            return instance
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
    static func targetKey(from source: String) -> String {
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

    /// Wraps `source` in an explicit Apple Event reply timeout block. Inner `with timeout`
    /// blocks (e.g. `with timeout of 3 seconds`) continue to govern their own bodies while
    /// outer top-level statements (`if it is running`, transport verbs, permission probes)
    /// are also bounded.
    static func wrapWithTimeout(_ source: String, timeout: TimeInterval) -> String {
        let seconds = max(1, Int(ceil(timeout)))
        return """
        with timeout of \(seconds) seconds
        \(source)
        end timeout
        """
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

        let flag = CancellationFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<AppleScriptResult, Never>) in
                lane.queue.async {
                    defer { lane.releaseSlot() }
                    if flag.isCancelled {
                        cont.resume(returning: .otherError(-1712, "AppleScript cancelled before execution"))
                        return
                    }
                    let result = runInProcess(source: source, timeout: timeout, lane: lane)
                    if flag.isCancelled {
                        cont.resume(returning: .otherError(-1712, "AppleScript cancelled"))
                        return
                    }
                    cont.resume(returning: result)
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
    }

    private static func runInProcess(
        source: String,
        timeout: TimeInterval,
        lane: TargetLane
    ) -> AppleScriptResult {
        autoreleasepool {
            let effectiveSource = wrapWithTimeout(source, timeout: timeout)
            if let instance = lane.ensureLanguageInstance() {
                let script = OSAScript(
                    source: effectiveSource,
                    from: nil,
                    languageInstance: instance,
                    using: []
                )
                var errorInfo: NSDictionary?
                guard script.compileAndReturnError(&errorInfo) else {
                    if let err = errorInfo { return parseErrorInfo(err) }
                    return .otherError(-1, "Failed to compile AppleScript")
                }
                let descriptor = script.executeAndReturnError(&errorInfo)
                if let err = errorInfo {
                    return parseErrorInfo(err)
                }
                return .success(descriptor?.stringValue ?? "")
            }

            return fallbackLock.withLock {
                guard let script = NSAppleScript(source: effectiveSource) else {
                    return .otherError(-1, "Failed to initialize NSAppleScript")
                }
                var errorInfo: NSDictionary?
                let descriptor = script.executeAndReturnError(&errorInfo)
                if let err = errorInfo {
                    return parseErrorInfo(err)
                }
                return .success(descriptor.stringValue ?? "")
            }
        }
    }

    private static func parseErrorInfo(_ errorInfo: NSDictionary) -> AppleScriptResult {
        let code = (errorInfo[OSAScriptErrorNumber] as? NSNumber)?.intValue
            ?? (errorInfo[NSAppleScript.errorNumber] as? NSNumber)?.intValue
            ?? -1
        let msg = (errorInfo[OSAScriptErrorMessage] as? String)
            ?? (errorInfo[NSAppleScript.errorMessage] as? String)
            ?? (errorInfo[OSAScriptErrorBriefMessage] as? String)
            ?? (errorInfo[NSAppleScript.errorBriefMessage] as? String)
            ?? "AppleScript error \(code)"
        return classifyError(code: code, message: msg)
    }

    static func classifyError(code: Int, message: String) -> AppleScriptResult {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if code == -1743 || trimmed.contains("(-1743)") {
            return .permissionDenied
        }
        if code == -1728 || code == -600 || code == -10814
            || trimmed.contains("(-1728)")
            || trimmed.contains("(-600)")
            || trimmed.contains("(-10814)")
            || lower.contains("isn't running")
            || lower.contains("isn\u{2019}t running")
            || lower.contains("not running")
            || lower.contains("can't be found")
            || lower.contains("can\u{2019}t be found") {
            return .appNotRunning
        }
        return .otherError(code, trimmed)
    }
}
