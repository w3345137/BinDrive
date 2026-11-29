import XCTest
import CoreGraphics
@testable import BinDrive

private final class MoveTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    private var finishedAt: Double?
    let started = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
    func add(_ value: String) {
        lock.lock(); values.append(value)
        if value == "pointer-finish" { finishedAt = ProcessInfo.processInfo.systemUptime }
        lock.unlock()
    }
    var events: [String] { lock.lock(); defer { lock.unlock() }; return values }
    var finishTime: Double? { lock.lock(); defer { lock.unlock() }; return finishedAt }
}

private enum MoveScenario: Sendable {
    case success, slotShift, watchdog, cancelDuringDown, noReceipt, destinationChanged, sourceReplaced, leaseFailure, cancelBeforeDown
}

/// Exercises the production transaction and RunLoop without creating a tap,
/// hiding the real cursor, posting input or touching any status-item position.
private final class TestMoveDriver: MenuBarMoveDriver {
    let trace: MoveTrace
    let scenario: MoveScenario
    var downDelivered = false
    var cancelled = false
    init(_ scenario: MoveScenario, trace: MoveTrace) { self.scenario = scenario; self.trace = trace }
    func reference(for window: CGWindowID) -> MenuBarWindowReference? {
        let replaced = scenario == .sourceReplaced && downDelivered && window == 1
        return MenuBarWindowReference(windowID: window, ownerPID: replaced ? 999 : 123,
            frame: CGRect(x: window == 1 ? 300 : (scenario == .destinationChanged && downDelivered ? 500 : (scenario == .slotShift && downDelivered ? 430 : 400)),
                          y: 0, width: 30, height: 24), title: "fixture")
    }
    func acquirePointer(screens: [CGRect], onInterrupt: @escaping () -> Void) throws -> any MenuBarPointerGuard {
        trace.add(Thread.isMainThread ? "wrong-thread" : "pointer-start")
        trace.started.signal()
        if scenario == .leaseFailure { throw NSError(domain: "fixture", code: 1) }
        let lease = TestPointer(trace: trace, onInterrupt: onInterrupt)
        if scenario == .watchdog { lease.deadline = MenuBarEventDeadline(seconds: 0.040) { [weak lease] in lease?.interrupt() } }
        if scenario == .cancelBeforeDown { lease.interrupt() }
        return lease
    }
    func deliver(_ event: CGEvent, to pid: pid_t, cancellation: MenuBarMoveCancellation) throws {
        if scenario == .slotShift {
            XCTAssertEqual(event.location, event.type == .leftMouseDown ? CGPoint(x: 315, y: 12) : CGPoint(x: 431, y: 12))
        }
        trace.add(event.type == .leftMouseDown ? "down" : "up")
        if event.type != .leftMouseDown { return }
        downDelivered = true
        switch scenario {
        case .cancelDuringDown:
            cancellation.cancel()
            try cancellation.check()
        case .watchdog:
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            while !cancelled && ProcessInfo.processInfo.systemUptime < deadline {
                try MenuBarEventLoop.wait(seconds: 0.005, cancellation: cancellation)
            }
            throw CancellationError()
        case .noReceipt:
            try MenuBarEventLoop.wait(seconds: 0.020, cancellation: cancellation)
            throw NSError(domain: "fixture.receipt", code: 150)
        default: break
        }
    }
    func cancelDelivery() { cancelled = true; trace.add("cancel-delivery") }
    func postCleanup(_ event: CGEvent, to pid: pid_t) { trace.add("cleanup-up") }
}

private final class TestPointer: MenuBarPointerGuard {
    let trace: MoveTrace
    let onInterrupt: () -> Void
    var ended = false
    var deadline: MenuBarEventDeadline?
    init(trace: MoveTrace, onInterrupt: @escaping () -> Void) { self.trace = trace; self.onInterrupt = onInterrupt }
    func check() throws { if ended { throw CancellationError() } }
    func interrupt() { guard !ended else { return }; onInterrupt(); finish() }
    func finish() {
        guard !ended else { return }; ended = true
        deadline?.cancel(); deadline = nil
        trace.add("pointer-finish")
    }
}

final class MenuBarMoveExecutorTests: XCTestCase {
    private static let request = MenuBarMoveRequest(sourcePID: 123, sourceWindowID: 1,
        destinationWindowID: 2, destinationPoint: CGPoint(x: 401, y: 12), screens: [])

    private func run(_ scenario: MoveScenario, trace: MoveTrace = MoveTrace()) async -> MoveTrace {
        let token = MenuBarMoveCancellation()
        do {
            _ = try await MenuBarEventLoop.shared.perform(cancellation: token) {
                try MenuBarMoveTransaction.run(Self.request, cancellation: token,
                    driver: TestMoveDriver(scenario, trace: trace))
            }
            trace.add("success")
        } catch { trace.add("failure") }
        return trace
    }

    func testStaleDropGeometryIsRejectedBeforePointerAcquisition() async {
        var stale = Self.request
        stale.expectedDestination = MenuBarWindowReference(windowID: 2, ownerPID: 123,
            frame: CGRect(x: 350, y: 0, width: 30, height: 24), title: "fixture")
        let request = stale
        let trace = MoveTrace(), token = MenuBarMoveCancellation()
        do {
            _ = try await MenuBarEventLoop.shared.perform(cancellation: token) {
                try MenuBarMoveTransaction.run(request, cancellation: token, driver: TestMoveDriver(.success, trace: trace))
            }
            XCTFail("Stale destination must be resolved again")
        } catch {
            XCTAssertEqual((error as NSError).code, 41)
        }
        XCTAssertTrue(trace.events.isEmpty)
    }

    func testDestinationFollowingVacatedSlotUsesUpdatedDropPoint() async {
        let trace = await run(.slotShift)
        XCTAssertEqual(trace.events, ["pointer-start", "down", "up", "pointer-finish", "success"])
    }

    func testSuccessfulPairAndPointerCleanupStayOnEventThread() async {
        let trace = await run(.success)
        XCTAssertEqual(trace.events, ["pointer-start", "down", "up", "pointer-finish", "success"])
    }

    func testCancellationDuringDownReleasesOnlyOnceBeforeReturning() async {
        let trace = await run(.cancelDuringDown)
        XCTAssertEqual(trace.events, ["pointer-start", "down", "cancel-delivery", "cleanup-up", "pointer-finish", "failure"])
    }

    func testMissingReceiptCannotLeavePointerOrSendDestinationUp() async {
        let trace = await run(.noReceipt)
        XCTAssertEqual(trace.events, ["pointer-start", "down", "cancel-delivery", "cleanup-up", "pointer-finish", "failure"])
    }

    func testDestinationChangingMidMoveAbortsAndReleasesOriginalTarget() async {
        let trace = await run(.destinationChanged)
        XCTAssertEqual(trace.events, ["pointer-start", "down", "cancel-delivery", "cleanup-up", "pointer-finish", "failure"])
    }

    func testRecycledSourceWindowNeverReceivesCleanupOrDestinationUp() async {
        let trace = await run(.sourceReplaced)
        XCTAssertEqual(trace.events, ["pointer-start", "down", "cancel-delivery", "pointer-finish", "failure"])
    }

    func testFailureToAcquirePointerPostsNoInput() async {
        let trace = await run(.leaseFailure)
        XCTAssertEqual(trace.events, ["pointer-start", "failure"])
    }

    func testInterruptionBeforeDownPostsNoCleanupClick() async {
        let trace = await run(.cancelBeforeDown)
        XCTAssertEqual(trace.events, ["pointer-start", "cancel-delivery", "pointer-finish", "cancel-delivery", "failure"])
    }

    @MainActor
    func testWatchdogReleasesWhileMainActorIsActuallyBlocked() {
        let trace = MoveTrace()
        MenuBarEventLoop.shared.enqueue {
            defer { trace.done.signal() }
            _ = try? MenuBarMoveTransaction.run(Self.request, cancellation: MenuBarMoveCancellation(),
                driver: TestMoveDriver(.watchdog, trace: trace))
        }
        XCTAssertTrue(Thread.isMainThread)
        XCTAssertEqual(trace.started.wait(timeout: .now() + 1), .success)
        let start = ProcessInfo.processInfo.systemUptime
        Thread.sleep(forTimeInterval: 0.250) // Deliberately do not pump the UI RunLoop.
        XCTAssertEqual(trace.done.wait(timeout: .now()), .success)
        XCTAssertLessThan((trace.finishTime ?? .infinity) - start, 0.150)
        XCTAssertEqual(trace.events.filter { $0 == "cleanup-up" }.count, 1)
        XCTAssertEqual(trace.events.filter { $0 == "pointer-finish" }.count, 1)
    }

    func testAlreadyCancelledSubmissionDoesNotRunOrAcquireAnything() async {
        let token = MenuBarMoveCancellation(), trace = MoveTrace()
        token.cancel()
        do {
            _ = try await MenuBarEventLoop.shared.perform(cancellation: token) { trace.add("ran"); return 1 }
            XCTFail("Cancelled work must not start")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(trace.events.isEmpty)
        XCTAssertTrue(token.waitForCleanup(seconds: 0))
    }

    @MainActor
    func testTerminalShutdownAcknowledgesCleanupWhileMainActorWaits() {
        let trace = MoveTrace(), token = MenuBarMoveCancellation()
        let task = Task.detached {
            try? await MenuBarEventLoop.shared.perform(cancellation: token) {
                defer { trace.add("worker-cleanup") }
                trace.started.signal()
                try MenuBarEventLoop.wait(seconds: 1, cancellation: token)
                return 1
            }
        }
        XCTAssertEqual(trace.started.wait(timeout: .now() + 1), .success)
        let start = ProcessInfo.processInfo.systemUptime
        token.cancel(); MenuBarEventLoop.shared.wakeUp()
        XCTAssertTrue(token.waitForCleanup(seconds: 0.450))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.150)
        XCTAssertEqual(trace.events, ["worker-cleanup"])
        task.cancel()
    }

    func testTaskCancellationWakesEventLaneWithoutMainActorHop() async {
        let trace = MoveTrace(), token = MenuBarMoveCancellation()
        let task = Task.detached {
            try await MenuBarEventLoop.shared.perform(cancellation: token) {
                trace.started.signal()
                try MenuBarEventLoop.wait(seconds: 1, cancellation: token)
                trace.add("late-success")
                return 1
            }
        }
        XCTAssertEqual(trace.started.wait(timeout: .now() + 1), .success)
        let start = ProcessInfo.processInfo.systemUptime
        task.cancel()
        do { _ = try await task.value; XCTFail("Must cancel") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.150)
        XCTAssertTrue(trace.events.isEmpty)
    }

    func testNestedSubmissionCannotAcquireSecondPointer() async {
        let trace = MoveTrace(), token = MenuBarMoveCancellation()
        let first = Task.detached {
            try await MenuBarEventLoop.shared.perform(cancellation: token) {
                trace.started.signal()
                try MenuBarEventLoop.wait(seconds: 1, cancellation: token)
                return 1
            }
        }
        XCTAssertEqual(trace.started.wait(timeout: .now() + 1), .success)
        do {
            _ = try await MenuBarEventLoop.shared.perform(cancellation: MenuBarMoveCancellation()) {
                trace.add("overlapped"); return 2
            }
            XCTFail("Nested move must be rejected while the first pumps events")
        } catch { XCTAssertEqual((error as NSError).code, 65) }
        token.cancel(); MenuBarEventLoop.shared.wakeUp()
        _ = try? await first.value
        XCTAssertTrue(trace.events.isEmpty)
    }

    func testProgressiveInterEventDelayIsRespectedDuringRetry() async throws {
        var retryRequest = Self.request
        retryRequest.interEventDelay = 0.035
        let request = retryRequest
        let trace = MoveTrace(), token = MenuBarMoveCancellation()
        let elapsedMs = try await MenuBarEventLoop.shared.perform(cancellation: token) {
            try MenuBarMoveTransaction.run(request, cancellation: token, driver: TestMoveDriver(.success, trace: trace))
        }
        XCTAssertEqual(trace.events, ["pointer-start", "down", "up", "pointer-finish"])
        XCTAssertGreaterThanOrEqual(elapsedMs, 25)
    }
}
