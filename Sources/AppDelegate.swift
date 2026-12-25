import Cocoa
import Darwin

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: StatusBarController?
    private var signalSources: [DispatchSourceSignal] = []
    private var legacyLaunchObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installTerminationSignalHandlers()
        guard enforceSingleInstance() else {
            NSApp.terminate(nil)
            return
        }
        installLegacySiblingLaunchObserver()
        self.controller = StatusBarController()
        if !UserDefaults.standard.bool(forKey: StatusBarController.onboardingKey) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                self?.controller?.showPanel()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller?.showPanel()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let observer = legacyLaunchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            legacyLaunchObserver = nil
        }
        // RT-8 / RT-9: Tear down global muted tap unconditionally and flush telemetry synchronously.
        controller?.shutdownForTermination()
    }

    /// Legacy pre-rename bundle identifiers that also create global `.mutedWhenTapped`
    /// Core Audio process taps and must be terminated before Poise starts `AudioEngine`.
    static let legacySiblingBundleIDs: [String] = ["com.gokturkgocen.Eqlume"]

    static func isLegacySiblingBundleID(_ bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        return legacySiblingBundleIDs.contains(bundleID)
    }

    private func installLegacySiblingLaunchObserver() {
        let center = NSWorkspace.shared.notificationCenter
        legacyLaunchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            MainActor.assumeIsolated {
                self?.handleLateLaunchedApplication(app)
            }
        }
    }

    private func handleLateLaunchedApplication(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != getpid(),
              !Self.isProcessGone(app),
              Self.isLegacySiblingBundleID(app.bundleIdentifier) else { return }

        NSLog("Poise: terminating late-launched legacy sibling %@ (pid %d)", app.bundleIdentifier ?? "unknown", pid)
        if !app.terminate() {
            _ = kill(pid, SIGTERM)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard !Self.isProcessGone(app) else { return }
            _ = kill(pid, SIGTERM)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard !Self.isProcessGone(app) else { return }
                NSLog("Poise: force-killing unresponsive late-launched legacy sibling (pid %d)", pid)
                _ = app.forceTerminate()
                _ = kill(pid, SIGKILL)
            }
        }
    }

    struct SiblingProcess: Equatable, Sendable {
        let pid: pid_t
        let bundleIdentifier: String
        let launchDate: Date?
        let isGone: Bool
    }

    enum SingleInstanceDecision: Equatable, Sendable {
        case proceed(terminatePIDs: [pid_t])
        case yieldToNewer(pid: pid_t)
    }

    /// Returns every bundle identifier that competes for Poise's single-instance slot:
    /// the current app's bundle ID (`com.12ohan.Poise`) plus legacy `EqLume`.
    static func siblingBundleIdentifiers(currentBundleID: String?) -> [String] {
        var ids: [String] = []
        if let currentBundleID, !currentBundleID.isEmpty {
            ids.append(currentBundleID)
        }
        for legacy in legacySiblingBundleIDs where !ids.contains(legacy) {
            ids.append(legacy)
        }
        return ids
    }

    /// Evaluates sibling processes to decide whether this instance should yield to a
    /// strictly newer same-bundle Poise instance or terminate older Poise and legacy
    /// `EqLume` siblings before starting `AudioEngine`.
    static func evaluateSingleInstance(
        myPID: pid_t,
        myBundleID: String?,
        myLaunchDate: Date,
        runningSiblings: [SiblingProcess]
    ) -> SingleInstanceDecision {
        let targetBundleIDs = Set(siblingBundleIdentifiers(currentBundleID: myBundleID))
        var seenPIDs = Set<pid_t>()
        let liveSiblings = runningSiblings.filter { sib in
            guard sib.pid != myPID,
                  !sib.isGone,
                  targetBundleIDs.contains(sib.bundleIdentifier),
                  seenPIDs.insert(sib.pid).inserted else { return false }
            return true
        }
        guard !liveSiblings.isEmpty else { return .proceed(terminatePIDs: []) }

        // Newest-instance-wins applies only among same-bundle Poise instances; Poise
        // always supersedes legacy `com.gokturkgocen.Eqlume` siblings even if both
        // launched simultaneously at login.
        for sib in liveSiblings where sib.bundleIdentifier == myBundleID {
            let sibLaunch = sib.launchDate ?? .distantPast
            if sibLaunch > myLaunchDate || (sibLaunch == myLaunchDate && sib.pid > myPID) {
                return .yieldToNewer(pid: sib.pid)
            }
        }

        return .proceed(terminatePIDs: liveSiblings.map(\.pid))
    }

    /// Guarantees only one Poise/EqLume instance runs at a time across all bundle paths
    /// (e.g. `/Applications/Poise.app`, `build/Poise.app`, and legacy `EqLume.app`).
    /// Two concurrent processes both hold global `.mutedWhenTapped` process taps excluding
    /// only their own PID, creating a mutual-mute deadlock (total silence) and duplicate
    /// menu bar icons.
    ///
    /// Newest-instance-wins for same-bundle Poise instances; legacy `com.gokturkgocen.Eqlume`
    /// siblings are always terminated and awaited before starting `AudioEngine`.
    private func enforceSingleInstance() -> Bool {
        let myBundleID = Bundle.main.bundleIdentifier
        let targetBundleIDs = Self.siblingBundleIdentifiers(currentBundleID: myBundleID)
        guard !targetBundleIDs.isEmpty else { return true }

        let myPID = getpid()
        let myLaunch = NSRunningApplication.current.launchDate ?? Date()

        var seenPIDs = Set<pid_t>()
        var runningApps: [NSRunningApplication] = []
        var descriptors: [SiblingProcess] = []
        for bundleID in targetBundleIDs {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
                let pid = app.processIdentifier
                guard seenPIDs.insert(pid).inserted else { continue }
                runningApps.append(app)
                descriptors.append(SiblingProcess(
                    pid: pid,
                    bundleIdentifier: app.bundleIdentifier ?? bundleID,
                    launchDate: app.launchDate,
                    isGone: Self.isProcessGone(app)
                ))
            }
        }

        let terminatePIDs: [pid_t]
        switch Self.evaluateSingleInstance(
            myPID: myPID,
            myBundleID: myBundleID,
            myLaunchDate: myLaunch,
            runningSiblings: descriptors
        ) {
        case .yieldToNewer(let newerPID):
            NSLog("Poise: yielding to newer instance (pid %d)", newerPID)
            return false
        case .proceed(let pids):
            terminatePIDs = pids
        }

        guard !terminatePIDs.isEmpty else { return true }
        let pidSet = Set(terminatePIDs)
        let siblings = runningApps.filter { pidSet.contains($0.processIdentifier) }
        guard !siblings.isEmpty else { return true }

        NSLog("Poise: terminating %d existing instance(s) before starting audio engine", siblings.count)
        for sib in siblings {
            if !sib.terminate() {
                _ = kill(sib.processIdentifier, SIGTERM)
            }
        }

        // Wait briefly for AppleEvent quit, then also send SIGTERM so LSUIElement siblings
        // reliably run AppDelegate's graceful shutdown (tap teardown + telemetry flush).
        if waitForExit(of: siblings, timeout: 0.5) { return true }

        for sib in siblings where !Self.isProcessGone(sib) {
            _ = kill(sib.processIdentifier, SIGTERM)
        }
        if waitForExit(of: siblings, timeout: 1.5) { return true }

        // Last resort: force-kill any wedged sibling (e.g. main thread blocked in Keychain
        // or hung Core Audio) so dual-tap silence never occurs. Note: NSRunningApplication
        // .forceTerminate() only sends SIGTERM via LaunchServices, which is ignored when
        // the sibling's main thread is blocked, so send SIGKILL directly.
        let survivors = siblings.filter { !Self.isProcessGone($0) }
        if !survivors.isEmpty {
            NSLog("Poise: force-killing %d unresponsive instance(s)", survivors.count)
            for sib in survivors {
                _ = sib.forceTerminate()
                _ = kill(sib.processIdentifier, SIGKILL)
            }
            _ = waitForExit(of: survivors, timeout: 0.5)
        }
        return true
    }

    private func waitForExit(of apps: [NSRunningApplication], timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if apps.allSatisfy(Self.isProcessGone) { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return apps.allSatisfy(Self.isProcessGone)
    }

    private static func isProcessGone(_ app: NSRunningApplication) -> Bool {
        if app.isTerminated { return true }
        let pid = app.processIdentifier
        guard pid > 0 else { return true }
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    /// Route POSIX SIGTERM/SIGINT through NSApp.terminate so graceful `kill -TERM` triggers
    /// `applicationWillTerminate(_:)` -> unconditional process-tap teardown and synchronous disk flush.
    /// Also ignore `SIGPIPE` so a closed socket or pipe write can never terminate the app.
    private func installTerminationSignalHandlers() {
        signal(SIGPIPE, SIG_IGN)
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                NSApp.terminate(nil)
            }
            src.resume()
            signalSources.append(src)
        }
    }
}
