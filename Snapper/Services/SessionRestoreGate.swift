import Foundation

/// Bounds how long the launch placeholder waits for the cold-start
/// session restore.
///
/// ``URLRequest/timeoutInterval`` measures inactivity, so a response
/// that trickles in slowly can keep a request alive far past it. The
/// placeholder therefore waits on a wall-clock deadline instead: when
/// it passes, the caller shows ``LoginView`` while the restore keeps
/// running, and a late success still signs the user in through
/// ``AuthService/isAuthenticated``.
enum SessionRestoreGate {
    /// How long a returning user may see the launch placeholder.
    static let deadline: Duration = .seconds(10)

    /// Wait for ``restore`` until ``deadline`` elapses.
    ///
    /// Returns the restore result, or `nil` when the deadline passed
    /// first. The restore task is never cancelled here.
    @discardableResult
    static func wait(
        for restore: Task<Bool, Never>,
        deadline: Duration = deadline,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) async -> Bool? {
        let race = Race()
        return await withCheckedContinuation { continuation in
            race.install(continuation)
            let timer = Task {
                await sleep(deadline)
                guard !Task.isCancelled else { return }
                race.finish(nil)
            }
            Task {
                let result = await restore.value
                /// Publish first: cancelling the timer wakes its sleep,
                /// and an early success must never lose to that wake-up.
                race.finish(result)
                timer.cancel()
            }
        }
    }

    /// Resumes the continuation exactly once, whichever side finishes
    /// first.
    private final class Race: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool?, Never>?

        func install(_ continuation: CheckedContinuation<Bool?, Never>) {
            lock.withLock { self.continuation = continuation }
        }

        func finish(_ result: Bool?) {
            let pending = lock.withLock { () -> CheckedContinuation<Bool?, Never>? in
                let pending = continuation
                continuation = nil
                return pending
            }
            pending?.resume(returning: result)
        }
    }
}
