import Foundation

/// Awaits `operation`, but stops waiting after `seconds` and answers nil.
///
/// Unlike an uncancelled detached race, timing out immediately cancels `operation`'s Task so
/// cooperative workers (such as `AppleScriptRunner`'s child `Process` cancellation handler)
/// terminate hung subprocesses instead of piling up in the background (RT-7).
func boundedRead<T: Sendable>(seconds: TimeInterval,
                              _ operation: @escaping @Sendable () async -> T?) async -> T? {
    await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        let gate = OnceGate()
        let box = TaskPairBox()

        let opTask = Task.detached(priority: .userInitiated) {
            let value = await operation()
            if gate.claim() {
                box.cancelTimer()
                continuation.resume(returning: value)
            }
        }
        let timerTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            if gate.claim() {
                box.cancelOp()
                continuation.resume(returning: nil)
            }
        }
        box.set(op: opTask, timer: timerTask)
    }
}

/// True for exactly one caller.
private final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}

private final class TaskPairBox: @unchecked Sendable {
    private let lock = NSLock()
    private var opTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var opCancelled = false
    private var timerCancelled = false

    func set(op: Task<Void, Never>, timer: Task<Void, Never>) {
        lock.lock()
        opTask = op
        timerTask = timer
        let cancelO = opCancelled
        let cancelT = timerCancelled
        lock.unlock()
        if cancelO { op.cancel() }
        if cancelT { timer.cancel() }
    }

    func cancelOp() {
        lock.lock()
        opCancelled = true
        let t = opTask
        lock.unlock()
        t?.cancel()
    }

    func cancelTimer() {
        lock.lock()
        timerCancelled = true
        let t = timerTask
        lock.unlock()
        t?.cancel()
    }
}
