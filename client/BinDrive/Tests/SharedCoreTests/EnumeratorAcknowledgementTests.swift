@preconcurrency import FileProvider
import Foundation
import XCTest
@testable import BinDriveCore

final class EnumeratorAcknowledgementTests: XCTestCase, @unchecked Sendable {
    private func fixture() async throws -> (URL, MetadataStore, GuardedEnumerator, NSFileProviderSyncAnchor, Int) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("test.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        let file = RemoteDriveItem(id: "file", parentID: "root", name: "file", relativePath: "file", isFolder: false,
            isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, file])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        let enumerator = GuardedEnumerator(containerIdentifier: .workingSet, store: store)
        let value: NSFileProviderSyncAnchor? = await withCheckedContinuation { continuation in
            enumerator.currentSyncAnchor { continuation.resume(returning: $0) }
        }
        let anchor = try XCTUnwrap(value)
        let revision = try await store.changeRevision()
        _ = try await store.recordRemoteChangeIDs(["file"])
        return (directory, store, enumerator, anchor, revision)
    }

    func testInvalidationDuringDidUpdateCannotAcknowledgeUndeliveredAnchor() async throws {
        let (directory, store, enumerator, anchor, originalRevision) = try await fixture()
        defer { enumerator.invalidate(); try? FileManager.default.removeItem(at: directory) }
        let state = AcknowledgementProbeState()
        let released = expectation(description: "Enumeration task releases its observer")
        var observer: AcknowledgementProbe? = AcknowledgementProbe(state: state, released: released,
            invalidateOnUpdate: true, invalidate: { enumerator.invalidate() })
        enumerator.enumerateChanges(for: try XCTUnwrap(observer), from: anchor)
        // Deinit is the task-completion barrier: no timing sleep or assumptions
        // about when the actor's acknowledgement request will execute.
        observer = nil
        await fulfillment(of: [released], timeout: 10)
        XCTAssertTrue(state.hadUpdates)
        XCTAssertFalse(state.didFinish, "Invalidation prevents the terminal observer callback")
        XCTAssertNil(state.error)
        // Force bounded-history pruning. The system still owns its old anchor,
        // so cancellation must keep that anchor usable through subsequent work.
        for _ in 0..<150 { _ = try await store.recordRemoteChangeIDs(["file"]) }
        try await store.validateChangeRevision(originalRevision)
    }

    func testReentrantInvalidationInsideFinishStillAcknowledgesDeliveredAnchor() async throws {
        let (directory, store, enumerator, anchor, originalRevision) = try await fixture()
        defer { enumerator.invalidate(); try? FileManager.default.removeItem(at: directory) }
        let state = AcknowledgementProbeState()
        let released = expectation(description: "Delivered enumeration task releases its observer")
        var observer: AcknowledgementProbe? = AcknowledgementProbe(state: state, released: released,
            invalidateOnUpdate: false, invalidate: { enumerator.invalidate() })
        enumerator.enumerateChanges(for: try XCTUnwrap(observer), from: anchor)
        observer = nil
        await fulfillment(of: [released], timeout: 10)
        XCTAssertTrue(state.hadUpdates)
        XCTAssertTrue(state.didFinish, "Synchronous invalidation cannot retract an already received anchor")
        XCTAssertNil(state.error)
        for _ in 0..<150 { _ = try await store.recordRemoteChangeIDs(["file"]) }
        do {
            try await store.validateChangeRevision(originalRevision)
            XCTFail("Successfully delivered newer anchor should permit obsolete history to be pruned")
        } catch MetadataStoreError.expiredSyncAnchor { }
    }
}

private final class AcknowledgementProbeState: @unchecked Sendable {
    private let lock = NSLock()
    private var updates = false
    private var finished = false
    private var failure: Error?
    var hadUpdates: Bool { lock.withLock { updates } }
    var didFinish: Bool { lock.withLock { finished } }
    var error: Error? { lock.withLock { failure } }
    func updated() { lock.withLock { updates = true } }
    func finish() { lock.withLock { finished = true } }
    func fail(_ error: Error) { lock.withLock { failure = error } }
}

private final class AcknowledgementProbe: NSObject, NSFileProviderChangeObserver, @unchecked Sendable {
    private let state: AcknowledgementProbeState
    private let released: XCTestExpectation
    private let invalidateOnUpdate: Bool
    private let invalidate: () -> Void
    init(state: AcknowledgementProbeState, released: XCTestExpectation,
         invalidateOnUpdate: Bool, invalidate: @escaping () -> Void) {
        self.state = state; self.released = released
        self.invalidateOnUpdate = invalidateOnUpdate; self.invalidate = invalidate
    }
    deinit { released.fulfill() }
    func didUpdate(_ updatedItems: [NSFileProviderItem]) {
        state.updated()
        if invalidateOnUpdate { invalidate() }
    }
    func didDeleteItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) { }
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        state.finish()
        if !invalidateOnUpdate { invalidate() }
    }
    func finishEnumeratingWithError(_ error: Error) { state.fail(error) }
}
