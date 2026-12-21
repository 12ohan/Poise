import Cocoa
import Darwin

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: StatusBarController?
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        installTerminationSignalHandlers()
        self.controller = StatusBarController()
        if !UserDefaults.standard.bool(forKey: StatusBarController.onboardingKey) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                self?.controller?.showPanel()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // RT-8 / RT-9: Tear down global muted tap unconditionally and flush measurements/telemetry synchronously.
        controller?.shutdownForTermination()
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
