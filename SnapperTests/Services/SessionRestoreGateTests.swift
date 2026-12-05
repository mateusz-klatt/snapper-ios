import XCTest
@testable import Snapper

/// Finding 3: the launch placeholder waits on a wall-clock deadline,
/// not on the request's inactivity timeout, and a restore that misses
/// the deadline keeps running so a late success still signs in.
@MainActor
final class SessionRestoreGateTests: XCTestCase {

    func testDeadlineIsTenSeconds() {
        XCTAssertEqual(SessionRestoreGate.deadline, .seconds(10))
    }

    func testReturnsRestoreResultWhenRestoreFinishesFirst() async {
        let restore = Task<Bool, Never> { true }

        let result = await SessionRestoreGate.wait(
            for: restore,
            deadline: .seconds(10),
            sleep: { _ in await Self.parkForever() }
        )

        XCTAssertEqual(result, true)
    }

    func testDeadlineEndsWaitWhileRestoreKeepsRunning() async {
        let release = AsyncLatch()
        let restore = Task<Bool, Never> {
            await release.wait()
            return true
        }
        let requestedDeadlines = DurationLog()

        let result = await SessionRestoreGate.wait(
            for: restore,
            deadline: .seconds(10),
            sleep: { requestedDeadlines.append($0) }
        )

        XCTAssertNil(result, "The placeholder must give way to login once the deadline passes.")
        XCTAssertEqual(requestedDeadlines.values, [.seconds(10)])
        XCTAssertFalse(restore.isCancelled, "A slow restore must keep running past the deadline.")
        release.open()
        let late = await restore.value
        XCTAssertTrue(late, "A late success can still promote the app to authenticated.")
    }

    func testDefaultSleepHonoursTheDeadline() async {
        let restore = Task<Bool, Never> {
            try? await Task.sleep(for: .seconds(30))
            return true
        }
        let started = ContinuousClock.now

        let result = await SessionRestoreGate.wait(for: restore, deadline: .milliseconds(50))

        XCTAssertNil(result)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        restore.cancel()
    }

    /// Follow-up: an early success is published before the timer is
    /// cancelled, so the timer's cancellation wake-up never reports it
    /// as a timeout.
    func testEarlySuccessIsNeverReportedAsTimeout() async {
        for _ in 0..<200 {
            let restore = Task<Bool, Never> { true }

            let result = await SessionRestoreGate.wait(
                for: restore,
                deadline: .seconds(3600),
                sleep: { duration in try? await Task.sleep(for: duration) }
            )

            XCTAssertEqual(result, true)
        }
    }

    /// RootView routing: the placeholder shows only until the gate
    /// finishes, and an authenticated session always wins, including a
    /// restore that succeeds after the deadline.
    func testRootViewRouting() {
        XCTAssertEqual(RootView.Route.resolve(isAuthenticated: false, restoreFinished: false), .restoring)
        XCTAssertEqual(RootView.Route.resolve(isAuthenticated: false, restoreFinished: true), .login)
        XCTAssertEqual(RootView.Route.resolve(isAuthenticated: true, restoreFinished: false), .main)
        XCTAssertEqual(RootView.Route.resolve(isAuthenticated: true, restoreFinished: true), .main)
    }

    nonisolated private static func parkForever() async {
        try? await Task.sleep(for: .seconds(3600))
    }
}

/// Opened once by the test to let a parked restore finish.
private final class AsyncLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { waiters.removeAll() }
            return waiters
        }
        pending.forEach { $0.resume() }
    }
}

private final class DurationLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Duration] = []

    func append(_ duration: Duration) {
        lock.withLock { stored.append(duration) }
    }

    var values: [Duration] {
        lock.withLock { stored }
    }
}
