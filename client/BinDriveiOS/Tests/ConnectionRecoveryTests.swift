import Foundation
import XCTest
@testable import BinDriveMobile

@MainActor final class ConnectionRecoveryTests: XCTestCase {
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 { if condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("recovery did not reach expected state")
    }
    private func make(delays: [TimeInterval] = [0, 0], attempt: @escaping (Bool) async throws -> Void) -> ConnectionRecovery {
        let recovery = ConnectionRecovery(delays: delays, sleep: { _ in await Task.yield() }, cancel: {}, attempt: attempt)
        recovery.setEnabled(true)
        return recovery
    }
    func testRouteChurnCannotBypassAttemptLimit() async {
        var calls = 0
        var recovery: ConnectionRecovery!
        recovery = make { _ in
            calls += 1
            recovery.invalidate(reason: "route-changed", resetTransport: true)
            throw ConnectionFailure.cancelled
        }
        let ok = await recovery.recover(reason: "manual", explicit: true)
        XCTAssertFalse(ok)
        XCTAssertEqual(calls, 3)
        XCTAssertFalse(recovery.pending)
        XCTAssertFalse(recovery.running)
    }
    func testRepeatedManualRequestsJoinActiveAttempt() async throws {
        var calls = 0
        var release: CheckedContinuation<Void, Never>?
        let r = make { _ in
            calls += 1
            await withCheckedContinuation { release = $0 }
        }
        let first = Task { await r.recover(reason: "manual", explicit: true) }
        try await wait { release != nil }
        let revision = r.revision
        let second = Task { await r.recover(reason: "manual", explicit: true) }
        await Task.yield()
        XCTAssertEqual(r.revision, revision)
        release?.resume()
        let firstOK = await first.value
        let secondOK = await second.value
        XCTAssertTrue(firstOK); XCTAssertTrue(secondOK); XCTAssertEqual(calls, 1)
    }
    func testTransientFailuresRecoverWithinBoundedAttempts() async {
        var calls = 0
        let r = make { _ in calls += 1; if calls < 3 { throw ConnectionFailure.network } }
        let ok = await r.recover(reason: "list-timeout")
        XCTAssertTrue(ok); XCTAssertEqual(calls, 3); XCTAssertNil(r.failure)
    }
    func testFailedRecoveryCanResumeOnNetworkRestoration() async {
        var online = false
        var calls = 0
        let r = make { _ in calls += 1; if !online { throw ConnectionFailure.network } }
        let failed = await r.recover(reason: "timeout")
        XCTAssertFalse(failed); XCTAssertEqual(calls, 3)
        r.setAvailable(false)
        online = true
        r.setAvailable(true)
        let restored = await r.recover(reason: "same-interface-restored")
        XCTAssertTrue(restored); XCTAssertEqual(calls, 4)
    }
    func testPermissionAndCredentialFailuresDoNotRetryOnRouteEvents() async {
        for kind in [ConnectionFailure.authentication, .certificate, .configuration] {
            var calls = 0
            var repaired = false
            let r = make { _ in calls += 1; if !repaired { throw kind } }
            _ = await r.recover(reason: "startup")
            r.setAvailable(false); r.setAvailable(true)
            r.invalidate(reason: "foreground", resetTransport: false)
            _ = await r.recover(reason: "foreground")
            XCTAssertEqual(calls, 1)
            repaired = true
            let ok = await r.recover(reason: "user-reauthorized", explicit: true)
            XCTAssertTrue(ok); XCTAssertEqual(calls, 2)
        }
    }
    func testConcurrentRequestsShareOneLogin() async throws {
        var calls = 0
        var release: CheckedContinuation<Void, Never>?
        let r = make { _ in calls += 1; await withCheckedContinuation { release = $0 } }
        let first = Task { await r.recover(reason: "folder") }
        try await wait { release != nil }
        let second = Task { await r.recover(reason: "video") }
        await Task.yield()
        XCTAssertEqual(calls, 1)
        release?.resume()
        let a = await first.value, b = await second.value
        XCTAssertTrue(a); XCTAssertTrue(b); XCTAssertEqual(calls, 1)
    }
    func testDownloadDefersButDoesNotDiscardRecovery() async throws {
        var calls = 0
        let r = make { _ in calls += 1 }
        r.setSuspended(true)
        r.invalidate(reason: "download-route-change", resetTransport: true)
        let deferred = await r.recover(reason: "manual")
        XCTAssertFalse(deferred); XCTAssertTrue(r.pending); XCTAssertEqual(calls, 0)
        r.setSuspended(false)
        try await wait { r.healthy }
        XCTAssertEqual(calls, 1)
    }
    func testForegroundChecksRealSessionEvenWithoutInterfaceChange() async {
        var loginFlags: [Bool] = []
        let r = make { login in loginFlags.append(login) }
        _ = await r.recover(reason: "startup")
        r.invalidate(reason: "foreground", resetTransport: false)
        _ = await r.recover(reason: "foreground")
        XCTAssertEqual(loginFlags, [true, false])
    }
    func testRouteChangedDuringLoginRejectsObsoleteSuccess() async throws {
        var calls = 0
        var release: CheckedContinuation<Void, Never>?
        let r = make { _ in
            calls += 1
            if calls == 1 { await withCheckedContinuation { release = $0 } }
        }
        let request = Task { await r.recover(reason: "startup") }
        try await wait { release != nil }
        r.invalidate(reason: "new-route", resetTransport: true)
        release?.resume()
        let ok = await request.value
        XCTAssertTrue(ok); XCTAssertEqual(calls, 2)
    }
    func testBackgroundPausesAndResumesPendingRecovery() async throws {
        var calls = 0
        var release: CheckedContinuation<Void, Never>?
        let r = make { _ in
            calls += 1
            if calls == 1 { await withCheckedContinuation { release = $0 } }
        }
        let request = Task { await r.recover(reason: "startup") }
        try await wait { release != nil }
        r.setActive(false)
        release?.resume()
        _ = await request.value
        XCTAssertFalse(r.healthy); XCTAssertTrue(r.pending); XCTAssertEqual(calls, 1)
        r.setActive(true)
        let resumed = await r.recover(reason: "foreground")
        XCTAssertTrue(resumed); XCTAssertEqual(calls, 2)
    }
    func testResetCannotPublishOldLogin() async throws {
        var release: CheckedContinuation<Void, Never>?
        let r = make { _ in await withCheckedContinuation { release = $0 } }
        let request = Task { await r.recover(reason: "startup") }
        try await wait { release != nil }
        r.setEnabled(false)
        release?.resume()
        _ = await request.value
        XCTAssertFalse(r.healthy); XCTAssertFalse(r.pending)
    }
    func testCancelledTaskDoesNotSpinOrRetryForever() async {
        var calls = 0
        let r = make { _ in calls += 1; throw CancellationError() }
        let ok = await r.recover(reason: "request")
        XCTAssertFalse(ok); XCTAssertEqual(calls, 1); XCTAssertFalse(r.pending)
    }
    func testRecoveryBudgetCancelsWorkWithoutStartingAnotherLoop() async {
        var calls = 0
        let r = ConnectionRecovery(delays: [0, 0], budget: 0.04, cancel: {}, attempt: { _ in
            calls += 1
            try await Task.sleep(for: .seconds(20))
        })
        r.setEnabled(true)
        let ok = await r.recover(reason: "stalled")
        XCTAssertFalse(ok); XCTAssertEqual(calls, 1); XCTAssertFalse(r.pending)
        XCTAssertEqual(r.failure, .network)
    }
    func testErrorClassification() {
        XCTAssertEqual(ConnectionFailure.classify(PlaybackConnectionError.httpStatus(401)), .session)
        XCTAssertEqual(ConnectionFailure.classify(PlaybackConnectionError.httpStatus(502)), .network)
        XCTAssertEqual(ConnectionFailure.classify(PlaybackConnectionError.httpStatus(403)), .configuration)
        XCTAssertEqual(ConnectionFailure.classify(URLError(.timedOut)), .network)
        XCTAssertEqual(ConnectionFailure.classify(URLError(.serverCertificateUntrusted)), .certificate)
        XCTAssertEqual(ConnectionFailure.classify(NSError(domain: "go", code: 1, userInfo: [NSLocalizedDescriptionKey:"[bindrive:authentication] NAS 错误码 403"])), .authentication)
        XCTAssertEqual(ConnectionFailure.classify(NSError(domain: "go", code: 1, userInfo: [NSLocalizedDescriptionKey:"同步服务返回 HTTP 503"])), .network)
    }
    func testDiagnosticsExportsOnlyNewSafeLogAndFlushesBeforeReading() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try "password=private old-host account=secret".write(to: base.appendingPathComponent("app.log"), atomically: true, encoding: .utf8)
        let log = ConnectionDiagnostics(base: base)
        log.record("recovery result=network")
        let url = try await log.export(bridge: "[]", version: "test")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("recovery result=network"))
        XCTAssertFalse(text.contains("private")); XCTAssertFalse(text.contains("secret")); XCTAssertFalse(text.contains("old-host"))
    }
}
