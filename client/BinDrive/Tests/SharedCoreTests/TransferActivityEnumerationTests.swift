@preconcurrency import FileProvider
import Foundation
import XCTest
@testable import BinDriveCore

final class TransferActivityEnumerationTests: XCTestCase, @unchecked Sendable {
    func testExpiredActivityHistoryResetsOnceAndFreshAnchorContinuesNormally() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ActivityEnumeration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("test.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        let file = RemoteDriveItem(id: "file", parentID: "root", name: "file", relativePath: "file", isFolder: false,
            isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, file])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://activity-enumeration")!, rootID: "root")
        let old = GuardedEnumerator(containerIdentifier: .workingSet, store: store)
        defer { old.invalidate() }
        let id = try await store.startTransfer(direction: .download, relativePath: "file", totalBytes: 12)
        let oldAnchor = try await currentAnchor(old)
        try await store.completeTransfer(id: id, transferredBytes: 12)
        try await store.pruneTransferActivityChanges(retainingRevisions: 0)

        let expiredDone = expectation(description: "Old activity cursor explicitly expires")
        let expired = ActivityChangeProbe(done: expiredDone)
        old.enumerateChanges(for: expired, from: oldAnchor)
        await fulfillment(of: [expiredDone], timeout: 10)
        XCTAssertEqual((expired.error as NSError?)?.domain, NSFileProviderErrorDomain)
        XCTAssertEqual((expired.error as NSError?)?.code, NSFileProviderError.syncAnchorExpired.rawValue)

        // Model the SDK reset: a new enumerator captures its baseline anchor
        // before delivering the complete paginated local working-set listing.
        let fresh = GuardedEnumerator(containerIdentifier: .workingSet, store: store)
        defer { fresh.invalidate() }
        let baseline = try await currentAnchor(fresh)
        let pageDone = expectation(description: "Reset enumeration delivers its local page")
        let page = ActivityPageProbe(done: pageDone)
        fresh.enumerateItems(for: page, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
        await fulfillment(of: [pageDone], timeout: 10)
        XCTAssertNil(page.error)
        XCTAssertNil(page.next)
        XCTAssertEqual(page.identifiers, ["file"])

        let settledDone = expectation(description: "New baseline no longer expires")
        let settled = ActivityChangeProbe(done: settledDone)
        fresh.enumerateChanges(for: settled, from: baseline)
        await fulfillment(of: [settledDone], timeout: 10)
        XCTAssertNil(settled.error)
        XCTAssertFalse(settled.moreComing)
        XCTAssertTrue(settled.identifiers.isEmpty)
        let settledAnchor = try XCTUnwrap(settled.anchor)

        _ = try await store.startTransfer(direction: .upload, relativePath: "file", totalBytes: 12)
        let changedDone = expectation(description: "Following semantic delta emits only touched file")
        let changed = ActivityChangeProbe(done: changedDone)
        fresh.enumerateChanges(for: changed, from: settledAnchor)
        await fulfillment(of: [changedDone], timeout: 10)
        XCTAssertNil(changed.error)
        XCTAssertFalse(changed.moreComing)
        XCTAssertEqual(changed.identifiers, ["file"])
        XCTAssertNotNil(changed.anchor)
    }

    private func currentAnchor(_ enumerator: GuardedEnumerator) async throws -> NSFileProviderSyncAnchor {
        let anchor: NSFileProviderSyncAnchor? = await withCheckedContinuation { continuation in
            enumerator.currentSyncAnchor { continuation.resume(returning: $0) }
        }
        return try XCTUnwrap(anchor)
    }
}

private final class ActivityChangeProbe: NSObject, NSFileProviderChangeObserver, @unchecked Sendable {
    private let lock = NSLock()
    private let done: XCTestExpectation
    private var storedIDs: [String] = []
    private var storedUploaded: [String: Bool] = [:]
    private var storedError: Error?
    private var storedAnchor: NSFileProviderSyncAnchor?
    private var storedMore = false
    var identifiers: [String] { lock.withLock { storedIDs } }
    var uploaded: [String: Bool] { lock.withLock { storedUploaded } }
    var error: Error? { lock.withLock { storedError } }
    var anchor: NSFileProviderSyncAnchor? { lock.withLock { storedAnchor } }
    var moreComing: Bool { lock.withLock { storedMore } }
    init(done: XCTestExpectation) { self.done = done }
    func didUpdate(_ updatedItems: [NSFileProviderItem]) {
        lock.withLock {
            storedIDs += updatedItems.map { $0.itemIdentifier.rawValue }
            for case let item as FileProviderItem in updatedItems { storedUploaded[item.itemIdentifier.rawValue] = item.isUploaded }
        }
    }
    func didDeleteItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) { }
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        lock.withLock { storedAnchor = anchor; storedMore = moreComing }
        done.fulfill()
    }
    func finishEnumeratingWithError(_ error: Error) {
        lock.withLock { storedError = error }
        done.fulfill()
    }
}

private final class ActivityPageProbe: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    private let lock = NSLock()
    private let done: XCTestExpectation
    private var storedIDs: [String] = []
    private var storedUploaded: [String: Bool] = [:]
    private var storedError: Error?
    private var storedNext: NSFileProviderPage?
    var identifiers: [String] { lock.withLock { storedIDs } }
    var uploaded: [String: Bool] { lock.withLock { storedUploaded } }
    var error: Error? { lock.withLock { storedError } }
    var next: NSFileProviderPage? { lock.withLock { storedNext } }
    init(done: XCTestExpectation) { self.done = done }
    func didEnumerate(_ updatedItems: [NSFileProviderItem]) {
        lock.withLock {
            storedIDs += updatedItems.map { $0.itemIdentifier.rawValue }
            for case let item as FileProviderItem in updatedItems { storedUploaded[item.itemIdentifier.rawValue] = item.isUploaded }
        }
    }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        lock.withLock { storedNext = nextPage }
        done.fulfill()
    }
    func finishEnumeratingWithError(_ error: Error) {
        lock.withLock { storedError = error }
        done.fulfill()
    }
}

extension TransferActivityEnumerationTests {
    func testNativeDeferredConfirmationSurvivesDirectoryWorkingSetAndChangeEnumerations() async throws {
        for container in [NSFileProviderItemIdentifier.rootContainer, .workingSet] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = try MetadataStore(databaseURL: folder.appendingPathComponent("test.sqlite"))
            let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
                isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
            let file = RemoteDriveItem(id: "file", parentID: "root", name: "file", relativePath: "file", isFolder: false,
                isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
            try await store.beginRefresh(copyCurrentSnapshot: false)
            try await store.ingestIntoStaging([root, file])
            _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://native-confirmation")!, rootID: "root")
            let reader = try MetadataStore(databaseURL: folder.appendingPathComponent("test.sqlite"), readOnly: true)
            let enumerator = GuardedEnumerator(containerIdentifier: container, store: store, readStore: reader,
                nativeScopeID: "native-scope")
            defer { enumerator.invalidate() }
            let before = try await currentAnchor(enumerator)
            let pending = NativeContentConfirmation(scopeID: "native-scope", sourceGeneration: "generation-one",
                md5: String(repeating: "a", count: 32), remote: file, contentsDeferred: true)
            _ = try await store.applyNASCreation(file, nativeConfirmation: pending)
            let pageDone = expectation(description: "Native pending survives item enumeration")
            let page = ActivityPageProbe(done: pageDone)
            enumerator.enumerateItems(for: page, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
            await fulfillment(of: [pageDone], timeout: 10)
            XCTAssertNil(page.error); XCTAssertEqual(page.uploaded["file"], false)
            let changeDone = expectation(description: "Native pending survives change enumeration")
            let changed = ActivityChangeProbe(done: changeDone)
            enumerator.enumerateChanges(for: changed, from: before)
            await fulfillment(of: [changeDone], timeout: 10)
            XCTAssertNil(changed.error); XCTAssertEqual(changed.uploaded["file"], false)
            let pendingAnchor = try XCTUnwrap(changed.anchor)
            let confirmed = NativeContentConfirmation(scopeID: "native-scope", sourceGeneration: "generation-one",
                md5: String(repeating: "a", count: 32), remote: file, contentsDeferred: false)
            try await store.recordNativeContentResponse(itemID: file.id, fact: confirmed)
            let finalDone = expectation(description: "Exact native response clears only its current generation")
            let final = ActivityChangeProbe(done: finalDone)
            enumerator.enumerateChanges(for: final, from: pendingAnchor)
            await fulfillment(of: [finalDone], timeout: 10)
            XCTAssertNil(final.error); XCTAssertEqual(final.uploaded["file"], true)
            let beforeReplay = try await store.changeRevision()
            _ = try await store.applyNASCreation(file, nativeConfirmation: pending)
            let afterReplay = try await store.changeRevision()
            XCTAssertEqual(beforeReplay, afterReplay, "Engine replay cannot flip an answered generation back to pending")
            let stillPending = try await reader.needsNativeContentConfirmation(scopeID: "native-scope", item: file)
            XCTAssertFalse(stillPending)
        }
    }
}
