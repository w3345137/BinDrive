import XCTest
@testable import BinDriveCore

final class UploadAdmissionTests: XCTestCase {
    func testCancelledWaiterDoesNotConsumeARelease() async throws {
        let controller = UploadAdmissionController()
        try await controller.acquire()
        let waiter = Task { try await controller.acquire() }
        try await Task.sleep(for: .milliseconds(10))
        waiter.cancel()
        do { try await waiter.value; XCTFail("Cancelled upload waiter acquired") }
        catch is CancellationError { }
        await controller.finish(error: nil)
        try await controller.acquire()
        await controller.finish(error: nil)
    }

    func testFailureBacksOffLaterUploadsWithoutRepeatingTheWrite() async throws {
        let controller = UploadAdmissionController()
        try await controller.acquire()
        let start = Date()
        await controller.finish(error: NSError(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed))
        try await controller.acquire()
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.85)
        await controller.finish(error: nil)
    }

    func testManyUploadsShareOneConcurrencyLimit() async throws {
        actor Counter {
            var active = 0
            var maximum = 0
            func enter() { active += 1; maximum = max(maximum, active) }
            func leave() { active -= 1 }
        }
        let controller = UploadAdmissionController()
        let counter = Counter()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    try await controller.acquire()
                    await counter.enter()
                    try await Task.sleep(for: .milliseconds(900))
                    await counter.leave()
                    await controller.finish(error: nil)
                }
            }
            try await group.waitForAll()
        }
        let maximum = await counter.maximum
        XCTAssertLessThanOrEqual(maximum, UploadAdmissionController.maximumConcurrentUploads)
        XCTAssertGreaterThan(maximum, 1, "Uploads must still make concurrent progress")
        let remaining = await counter.active
        XCTAssertEqual(remaining, 0)
    }
}

final class DownloadForegroundAdmissionTests: XCTestCase {
    func testAmbiguousPinnedApplicationReadRetainsForegroundReservation() {
        XCTAssertTrue(DownloadRequestSource.isForeground(isSystem: false, isFileViewer: false,
            keepDownloaded: true, executable: nil), "a real user read may omit requestingExecutable")
        XCTAssertFalse(DownloadRequestSource.isForeground(isSystem: false, isFileViewer: false,
            keepDownloaded: true, executable: "BinDrive"))
        XCTAssertTrue(DownloadRequestSource.isForeground(isSystem: false, isFileViewer: true,
            keepDownloaded: true, executable: nil))
        XCTAssertTrue(DownloadRequestSource.isForeground(isSystem: false, isFileViewer: false,
            keepDownloaded: true, executable: "TextEdit"))
        XCTAssertTrue(DownloadRequestSource.isForeground(isSystem: false, isFileViewer: false,
            keepDownloaded: false, executable: nil))
    }
    func testForegroundOpenDoesNotWaitForSlowBackgroundBodies() async throws {
        let controller = DownloadAdmissionController()
        for _ in 0..<3 { try await controller.acquire(userInitiated: false) }
        let foregroundStarted = expectation(description: "foreground gets bounded reserved capacity")
        let backgroundStarted = expectation(description: "background cannot use reserved capacity")
        backgroundStarted.isInverted = true
        let background = Task {
            do { try await controller.acquire(userInitiated: false); backgroundStarted.fulfill() } catch {}
        }
        let foreground = Task {
            do { try await controller.acquire(userInitiated: true); foregroundStarted.fulfill() } catch {}
        }
        await fulfillment(of: [foregroundStarted], timeout: 3)
        await fulfillment(of: [backgroundStarted], timeout: 0.15)
        background.cancel(); foreground.cancel()
        await background.value; await foreground.value
        for _ in 0..<4 { await controller.finish(error: nil) }
    }
}


extension DownloadForegroundAdmissionTests {
    func testSystemBackgroundDoesNotWaitInsideNativeCallbackPool() async throws {
        let controller = DownloadAdmissionController()
        try await controller.acquire(userInitiated: false, deferBackgroundWhenBusy: true)
        let started = Date()
        for _ in 0..<8 {
            do {
                try await controller.acquire(userInitiated: false, deferBackgroundWhenBusy: true)
                XCTFail("background must yield instead of holding native callback")
            } catch is DownloadAdmissionDeferred {}
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2)
        try await controller.acquire(userInitiated: true, deferBackgroundWhenBusy: true)
        await controller.finish(error: nil); await controller.finish(error: nil)
        try await controller.acquire(userInitiated: false, deferBackgroundWhenBusy: true)
        await controller.finish(error: nil)
    }

    func testDeferredBackgroundDoesNotTriggerEndpointBackoff() async throws {
        let controller = DownloadAdmissionController()
        try await controller.acquire(userInitiated: false)
        await controller.finish(error: DownloadAdmissionDeferred())
        let started = Date()
        try await controller.acquire(userInitiated: true)
        await controller.finish(error: nil)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.6)
    }
}
