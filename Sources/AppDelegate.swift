import Cocoa
import Darwin

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: StatusBarController?
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        installTerminationSignalHandlers()
        guard enforceSingleInstance() else {
            NSApp.terminate(nil)
            return
        }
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
        // RT-8 / RT-9: Tear down global muted tap unconditionally and flush telemetry synchronously.
        controller?.shutdownForTermination()
    }

    /// Guarantees only one Poise instance runs at a time across all bundle paths
    /// (e.g. `/Applications/Poise.app` vs `build/Poise.app`). Two concurrent Poise
    /// processes both hold global `.mutedWhenTapped` process taps excluding only
    /// their own PID, creating a mutual-mute deadlock (total silence) and duplicate
    /// menu bar icons.
    ///
    /// Newest-instance-wins: if a strictly newer sibling is already running, exit
    /// immediately; otherwise gracefully terminate older sibling(s) and wait for
    /// their process taps to tear down before starting `AudioEngine`.
    private func enforceSingleInstance() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return true }
        let myPID = getpid()
        let myLaunch = NSRunningApplication.current.launchDate ?? Date()
        let siblings = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != myPID && !Self.isProcessGone($0) }
        guard !siblings.isEmpty else { return true }

        for sib in siblings {
            let sibLaunch = sib.launchDate ?? .distantPast
            if sibLaunch > myLaunch || (sibLaunch == myLaunch && sib.processIdentifier > myPID) {
                NSLog("Poise: yielding to newer instance (pid %d)", sib.processIdentifier)
                return false
            }
        }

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
    /// Also ignore `SIGPIPE` so an early child-process pipe close can never terminate the app.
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
