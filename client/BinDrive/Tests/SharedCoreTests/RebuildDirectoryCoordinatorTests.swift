import Foundation
import XCTest
@testable import BinDriveCore

final class RebuildDirectoryCoordinatorTests: XCTestCase {
    private final class DeferredOperation: RebuildDirectoryCoordinator.Operation, @unchecked Sendable {
        private let lock = NSLock()
        private var callback: (@Sendable (Error?) -> Void)?
        private(set) var cancelled = false
        func start(url: URL, verify: @escaping @Sendable (URL) throws -> Void,
                   completion: @escaping @Sendable (Error?) -> Void) {
            lock.withLock { callback = completion }
        }
        func cancel() { lock.withLock { cancelled = true } }
        func complete(_ error: Error? = nil) { let cb = lock.withLock { callback }; cb?(error) }
        var didCancel: Bool { lock.withLock { cancelled } }
    }

    @MainActor func testTimeoutKeepsActualCoordinationSlotUntilCompletion() async throws {
        let first = DeferredOperation()
        let coordinator = RebuildDirectoryCoordinator(makeOperation: { first })
        let url = FileManager.default.temporaryDirectory
        do {
            try await coordinator.coordinate(url: url, seconds: 0.02) { _ in }
            XCTFail("Expected timeout")
        } catch { XCTAssertEqual((error as NSError).code, URLError.timedOut.rawValue) }
        XCTAssertTrue(first.didCancel)
        do {
            try await coordinator.coordinate(url: url, seconds: 0.1) { _ in }
            XCTFail("An unresolved system operation must hold the slot")
        } catch RebuildDirectoryCoordinator.AdmissionError.busy {} 
        first.complete()
        let next = Task { @MainActor in try await coordinator.coordinate(url: url, seconds: 2) { _ in } }
        await Task.yield()
        first.complete()
        try await next.value
    }

    @MainActor func testDirectoryCoordinationChecksTheActualCoordinatedURL() async throws {
        let coordinator = RebuildDirectoryCoordinator()
        let url = FileManager.default.temporaryDirectory
        try await coordinator.coordinate(url: url, seconds: 5) { coordinated in
            guard coordinated.standardizedFileURL == url.standardizedFileURL else { throw CocoaError(.fileReadCorruptFile) }
        }
        do {
            try await coordinator.coordinate(url: url, seconds: 5) { _ in throw CocoaError(.fileReadCorruptFile) }
            XCTFail("Identity check must be enforced inside the coordination")
        } catch { XCTAssertEqual((error as NSError).code, CocoaError.fileReadCorruptFile.rawValue) }
    }

    @MainActor func testStuckOrphanCoordinationDoesNotOccupyRegularLane() async throws {
        final class ImmediateOperation: RebuildDirectoryCoordinator.Operation, @unchecked Sendable {
            func start(url: URL, verify: @escaping @Sendable (URL) throws -> Void,
                       completion: @escaping @Sendable (Error?) -> Void) {
                do { try verify(url); completion(nil) } catch { completion(error) }
            }
            func cancel() {}
        }
        let unresolved = DeferredOperation(), orphan = RebuildDirectoryCoordinator(makeOperation: { unresolved })
        let regular = RebuildDirectoryCoordinator(makeOperation: { ImmediateOperation() })
        let url = FileManager.default.temporaryDirectory
        do { try await orphan.coordinate(url: url, seconds: 0.02) { _ in }; XCTFail("Expected timeout") }
        catch { XCTAssertEqual((error as NSError).code, URLError.timedOut.rawValue) }
        try await regular.coordinate(url: url, seconds: 1) { _ in }
        do { try await orphan.coordinate(url: url, seconds: 0.1) { _ in }; XCTFail("orphan slot remains occupied") }
        catch RebuildDirectoryCoordinator.AdmissionError.busy {}
        unresolved.complete()
    }
}
