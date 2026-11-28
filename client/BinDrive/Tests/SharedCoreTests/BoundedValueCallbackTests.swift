import Foundation
import XCTest
@testable import BinDriveCore

final class BoundedValueCallbackTests: XCTestCase {
    @MainActor func testImmediateValueAndDuplicateReply() async throws {
        let value = try await BoundedValueCallback<String>.wait { completion in
            completion("first", nil)
            completion("duplicate", nil)
        }
        XCTAssertEqual(value, "first")
    }

    @MainActor func testTimeoutDoesNotWaitForLateSystemReply() async throws {
        let late = expectation(description: "Late callback tolerated")
        do {
            _ = try await BoundedValueCallback<String>.wait(seconds: 0.01) { completion in
                Task {
                    try? await Task.sleep(for: .milliseconds(100))
                    completion("late", nil)
                    late.fulfill()
                }
            }
            XCTFail("Expected bounded timeout")
        } catch { XCTAssertEqual((error as NSError).code, URLError.timedOut.rawValue) }
        await fulfillment(of: [late], timeout: 2)
    }

    @MainActor func testCancellationReleasesWorkerEvenIfSystemNeverReplies() async throws {
        let started = expectation(description: "System request started")
        let task = Task { @MainActor in
            try await BoundedValueCallback<String>.wait(seconds: 60) { _ in started.fulfill() }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    @MainActor func testOriginalSystemErrorIsPreserved() async throws {
        do {
            _ = try await BoundedValueCallback<String>.wait { completion in
                completion(nil, NSError(domain: "fixture", code: 42))
            }
            XCTFail("Expected original error")
        } catch {
            XCTAssertEqual((error as NSError).domain, "fixture")
            XCTAssertEqual((error as NSError).code, 42)
        }
    }
}
