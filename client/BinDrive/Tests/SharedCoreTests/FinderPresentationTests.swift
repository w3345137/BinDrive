@preconcurrency import FileProvider
import Foundation
import SQLite3
import XCTest
@testable import BinDriveCore

final class FinderPresentationTests: XCTestCase, @unchecked Sendable {
    private final class LockedDatabase: @unchecked Sendable {
        let raw: OpaquePointer
        init(_ raw: OpaquePointer) { self.raw = raw }
    }

    private func fixture(extraItems: Int = 0) async throws -> (URL, MetadataStore, MetadataStore) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("metadata.sqlite")
        let writer = try MetadataStore(databaseURL: url)
        func record(_ id: String, root: Bool = false) -> RemoteDriveItem {
            RemoteDriveItem(id: id, parentID: root ? nil : "root", name: id,
                relativePath: root ? "" : id, isFolder: root, isRoot: root, isDeleted: false,
                size: root ? 0 : 10, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        }
        try await writer.beginRefresh(copyCurrentSnapshot: false)
        try await writer.ingestIntoStaging([record("root", root: true), record("a"), record("b")]
            + (0..<extraItems).map { record(String(format: "row%05d", $0)) })
        _ = try await writer.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        return (folder, writer, try MetadataStore(databaseURL: url, readOnly: true))
    }

    func testDirectoryReaderOpensAndListsDuringUncommittedWriterTransaction() async throws {
        let (folder, _, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("metadata.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "BEGIN IMMEDIATE; UPDATE remote_items SET name='unfinished' WHERE id='a'", nil, nil, nil), SQLITE_OK)
        let started = Date()
        let reader = try await MetadataStore.open(databaseURL: url, readOnly: true)
        let children = try await reader.children(parentID: "root", offset: 0, limit: 500)
        XCTAssertEqual(children.map(\.name), ["a", "b"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        do {
            _ = try await reader.recordRemoteChangeIDs(["a"])
            XCTFail("Presentation connections must not mutate the main database")
        } catch { }
    }

    func testWriterInitializationUnderContentionDoesNotOccupyMainActor() async throws {
        let (folder, _, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("metadata.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let handle = LockedDatabase(try XCTUnwrap(db))
        defer { sqlite3_close(handle.raw) }
        XCTAssertEqual(sqlite3_exec(handle.raw, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        let released = expectation(description: "Writer lock released")
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
            sqlite3_exec(handle.raw, "ROLLBACK", nil, nil, nil)
            released.fulfill()
        }
        let entered = expectation(description: "Main actor begins async open")
        let opening = Task { @MainActor in
            entered.fulfill()
            return try await MetadataStore.open(databaseURL: url)
        }
        await fulfillment(of: [entered], timeout: 2)
        let start = Date()
        await MainActor.run { }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.3,
                          "The UI executor must remain responsive while a writer is locked")
        _ = try await opening.value
        await fulfillment(of: [released], timeout: 2)
    }

    func testTelemetryReadsNeverRunWriterMaintenance() async throws {
        let (folder, writer, reader) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let transfer = try await writer.startTransfer(direction: .upload, relativePath: "a", totalBytes: 10)
        try await writer.setUserAvailabilityPolicy(itemIDs: ["a"], policy: .cloudOnly)
        try await writer.reconcileActivityState()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("metadata.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); sqlite3_close(db) }
        // Make maintenance necessary, while keeping the reader's committed view.
        XCTAssertEqual(sqlite3_exec(db, "UPDATE transfer_history SET owner_pid=2147483647 WHERE id='\(transfer)'; BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        let uploads = try await reader.recentTransfers(direction: .upload, limit: 20)
        let downloads = try await reader.recentTransfers(direction: .download, limit: 20)
        let activities = try await reader.recentNamespaceActivities(limit: 20)
        _ = try await reader.transfersForFileProviderBadges(includeCompleted: false)
        _ = try await reader.pinnedDownloadProgress()
        _ = try await reader.pendingTransferSummary()
        _ = try await reader.retainedRecoveryCopySummary()
        XCTAssertEqual(uploads.first?.id, transfer)
        XCTAssertEqual(uploads.first?.status, .active)
        XCTAssertTrue(downloads.isEmpty)
        XCTAssertFalse(activities.isEmpty)
        XCTAssertEqual(sqlite3_exec(db, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        try await writer.reconcileActivityState()
        let reconciled = try await reader.recentTransfers(direction: .upload, limit: 20)
        XCTAssertEqual(reconciled.first?.status, .failed)
    }

    func testLocalBadgeChangesImmediatelyAcrossConnectionsAndIsJournaled() async throws {
        let (folder, writer, reader) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = BadgeStateCache()
        var local = try await cache.locallyCompleteItemIDs(itemIDs: ["a"], store: reader)
        XCTAssertTrue(local.isEmpty)
        let before = try await reader.changeRevision()
        _ = try await writer.recordVerifiedLocalFiles(["a"])
        local = try await cache.locallyCompleteItemIDs(itemIDs: ["a"], store: reader)
        XCTAssertEqual(local, ["a"], "Do not reuse the pre-download TTL snapshot")
        let after = try await reader.changeRevision()
        let delta = try await reader.remoteChanges(after: before, through: after, offset: 0, limit: 500)
        XCTAssertTrue(delta.updated.contains { $0.id == "a" }, "Local state and its notification journal commit together")
        _ = try await writer.replaceLocalMaterializedSet(fileIDs: [], directoryIDs: [])
        local = try await cache.locallyCompleteItemIDs(itemIDs: ["a"], store: reader)
        XCTAssertTrue(local.isEmpty, "Eviction must clear the local badge without waiting for TTL")
        let evicted = try await reader.changeRevision()
        XCTAssertGreaterThan(evicted, after)
    }

    func testTransferCacheObservesOtherConnectionCommitWithoutWaitingForTTL() async throws {
        let (folder, writer, reader) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = BadgeStateCache()
        let initial = try await cache.transfers(store: reader)
        XCTAssertTrue(initial.isEmpty)
        let id = try await writer.startTransfer(direction: .download, relativePath: "a", totalBytes: 10)
        var records = try await cache.transfers(store: reader)
        XCTAssertEqual(records.first?.status, .active)
        try await writer.completeTransfer(id: id, transferredBytes: 10)
        records = try await cache.transfers(store: reader)
        XCTAssertFalse(records.contains { $0.status == .active })
        XCTAssertEqual(FileProviderActivityResolver.resolve(relativePath: "a", isFolder: false, transfers: records), .idle)
    }

    func testWorkingSetDoesNotLoseTransferChangeDuringPaginatedRemoteChanges() async throws {
        let (folder, writer, reader) = try await fixture(extraItems: 5_001)
        defer { try? FileManager.default.removeItem(at: folder) }
        let enumerator = GuardedEnumerator(containerIdentifier: .workingSet, store: writer, readStore: reader)
        defer { enumerator.invalidate() }
        var anchor: NSFileProviderSyncAnchor = await withCheckedContinuation { continuation in
            enumerator.currentSyncAnchor { continuation.resume(returning: $0!) }
        }
        _ = try await writer.recordRemoteChangeIDs((0..<5_001).map { String(format: "row%05d", $0) })
        _ = try await writer.startTransfer(direction: .download, relativePath: "a", totalBytes: 10)
        var sawTransfer = false
        var pages = 0
        repeat {
            let done = expectation(description: "change page")
            let observer = ChangeProbe(done: done)
            enumerator.enumerateChanges(for: observer, from: anchor)
            await fulfillment(of: [done], timeout: 10)
            XCTAssertNil(observer.error)
            sawTransfer = sawTransfer || observer.items.contains { $0.itemIdentifier.rawValue == "a" && $0.isDownloading == true }
            anchor = try XCTUnwrap(observer.anchor)
            pages += 1
            if !observer.moreComing { break }
        } while pages < 5
        XCTAssertEqual(pages, 2)
        XCTAssertTrue(sawTransfer, "A transfer-only item must be delivered before its watermark is acknowledged")
    }
}

private final class ChangeProbe: NSObject, NSFileProviderChangeObserver, @unchecked Sendable {
    let done: XCTestExpectation
    var items: [NSFileProviderItem] = []
    var anchor: NSFileProviderSyncAnchor?
    var moreComing = false
    var error: Error?
    init(done: XCTestExpectation) { self.done = done }
    func didUpdate(_ updatedItems: [NSFileProviderItem]) { items += updatedItems }
    func didDeleteItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) {}
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        self.anchor = anchor
        self.moreComing = moreComing
        done.fulfill()
    }
    func finishEnumeratingWithError(_ error: Error) { self.error = error; done.fulfill() }
}

extension FinderPresentationTests {
    func testOldScanCannotUndoVerifiedDownloadOrEviction() async throws {
        let (folder, writer, reader) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await writer.replaceLocalMaterializedSet(fileIDs: ["a"], directoryIDs: ["root"])
        let beforeScan = try await writer.localObservationRevision()
        _ = try await writer.recordVerifiedEvictedFiles(["a"])
        _ = try await writer.recordVerifiedLocalFiles(["b"])
        _ = try await writer.replaceLocalMaterializedSet(fileIDs: ["a"], directoryIDs: ["root"], observationRevision: beforeScan)
        let merged = try await reader.locallyCompleteItemIDs(itemIDs: ["a", "b"])
        XCTAssertEqual(merged, ["b"])
        // A subsequent fresh system observation remains authoritative.
        let fresh = try await writer.localObservationRevision()
        _ = try await writer.replaceLocalMaterializedSet(fileIDs: [], directoryIDs: ["root"], observationRevision: fresh)
        let empty = try await reader.locallyCompleteItemIDs(itemIDs: ["a", "b"])
        XCTAssertTrue(empty.isEmpty)
    }

    func testPrunedFailedStateFollowsRenameAndDeletion() async throws {
        let (folder, writer, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let operation = try await writer.startTransfer(direction: .upload, relativePath: "a", totalBytes: 10)
        try await writer.failTransfer(id: operation, error: "retained failure")
        _ = try await writer.clearFinishedActivityHistory()
        let previousValue = try await writer.item(id: "a")
        let previous = try XCTUnwrap(previousValue)
        let renamed = RemoteDriveItem(id: "a", parentID: "root", name: "renamed",
            relativePath: "renamed", isFolder: false, isRoot: false, isDeleted: false,
            size: 10, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        try await writer.applyRemoteMutation(renamed, replacing: previous)
        let current = try await writer.transfersForFileProviderBadges()
        XCTAssertEqual(current.first?.relativePath, "renamed")
        try await writer.applyRemoteDeletion(of: renamed)
        let remaining = try await writer.transfersForFileProviderBadges()
        XCTAssertTrue(remaining.isEmpty)
    }
}

extension FinderPresentationTests {
    func testUploadCompletionCommitsWithNamespaceAndRollsBackOnFailure() async throws {
        let (folder, writer, reader) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let transfer = try await writer.startTransfer(direction: .upload, relativePath: "created", totalBytes: 10)
        let created = RemoteDriveItem(id: "created", parentID: "root", name: "created", relativePath: "created",
            isFolder: false, isRoot: false, isDeleted: false, size: 10, modifiedAt: nil, eTag: "1", cTag: "1", quickXorHash: nil)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("metadata.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER reject_creation BEFORE INSERT ON remote_items WHEN new.id='created' BEGIN SELECT RAISE(ABORT, 'injected creation failure'); END", nil, nil, nil), SQLITE_OK)
        do {
            _ = try await writer.applyNASCreation(created, completingTransferID: transfer)
            XCTFail("Injected namespace failure must propagate")
        } catch { }
        let before = try await reader.transfersForFileProviderBadges()
        XCTAssertEqual(before.first { $0.id == transfer }?.status, .active)
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER reject_creation", nil, nil, nil), SQLITE_OK)
        _ = try await writer.applyNASCreation(created, completingTransferID: transfer)
        let after = try await reader.transfersForFileProviderBadges()
        let stored = try await reader.item(id: "created")
        XCTAssertNotNil(stored)
        XCTAssertEqual(after.first { $0.id == transfer }?.status, .completed)
    }
}

extension FinderPresentationTests {
    func testLateNativeResponseCannotClearNewerGenerationConfirmation() async throws {
        let (folder, writer, reader) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let firstRead = try await writer.item(id: "a")
        let first = try XCTUnwrap(firstRead)
        let old = NativeContentConfirmation(scopeID: "scope", sourceGeneration: "C1", md5: String(repeating: "a", count: 32),
            remote: first, contentsDeferred: true)
        _ = try await writer.applyNASCreation(first, nativeConfirmation: old)
        let second = RemoteDriveItem(id: first.id, parentID: first.parentID, name: first.name, relativePath: first.relativePath,
            isFolder: false, isRoot: false, isDeleted: false, size: 11, modifiedAt: nil, eTag: "v2", cTag: "v2", quickXorHash: nil)
        let pending = NativeContentConfirmation(scopeID: "scope", sourceGeneration: "C2", md5: String(repeating: "b", count: 32),
            remote: second, contentsDeferred: true)
        _ = try await writer.applyNASCreation(second, nativeConfirmation: pending)
        let late = NativeContentConfirmation(scopeID: "scope", sourceGeneration: "C1", md5: old.md5, remote: first, contentsDeferred: false)
        do { try await writer.recordNativeContentResponse(itemID: first.id, fact: late); XCTFail("Stale response cannot clear C2") }
        catch MetadataStoreError.staleDirectorySnapshot { }
        let protected = try await reader.needsNativeContentConfirmation(scopeID: "scope", item: second)
        XCTAssertTrue(protected)
        let otherScope = try await reader.needsNativeContentConfirmation(scopeID: "other-scope", item: second)
        XCTAssertFalse(otherScope)
        let confirmed = NativeContentConfirmation(scopeID: "scope", sourceGeneration: "C2", md5: pending.md5, remote: second, contentsDeferred: false)
        try await writer.recordNativeContentResponse(itemID: second.id, fact: confirmed)
        let done = try await reader.needsNativeContentConfirmation(scopeID: "scope", item: second)
        XCTAssertFalse(done)
    }

    func testNativeConfirmationBatchKeepsCorruptItemPendingWithoutFailingOtherItems() async throws {
        let (folder, writer, reader) = try await fixture(extraItems: 850)
        defer { try? FileManager.default.removeItem(at: folder) }
        let aRead = try await writer.item(id: "a"), bRead = try await writer.item(id: "b")
        let a = try XCTUnwrap(aRead), b = try XCTUnwrap(bRead)
        let fact = NativeContentConfirmation(scopeID: "scope", sourceGeneration: "C1", md5: String(repeating: "a", count: 32),
            remote: a, contentsDeferred: true)
        _ = try await writer.applyNASCreation(a, nativeConfirmation: fact)
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("metadata.sqlite").path, &raw), SQLITE_OK)
        defer { sqlite3_close(raw) }
        let key = NativeContentConfirmation.storageKey(scopeID: "scope", itemID: b.id)
        // Test-only generated hexadecimal key; no user text enters this SQL.
        XCTAssertEqual(sqlite3_exec(raw, "INSERT INTO metadata(key,value) VALUES('\(key)','broken')", nil, nil, nil), SQLITE_OK)
        let page = try await reader.children(parentID: "root", offset: 0, limit: 1000)
        XCTAssertGreaterThan(page.count, 800)
        let pending = try await reader.nativeContentConfirmationPendingItemIDs(scopeID: "scope", items: page)
        XCTAssertEqual(pending, Set(["a", "b"]))
    }
}

extension FinderPresentationTests {
    func testRemoteOnlyRevisionDoesNotReopenAnAnsweredNativeUpload() async throws {
        let (folder, writer, reader) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let read = try await writer.item(id: "a")
        let first = try XCTUnwrap(read)
        let pending = NativeContentConfirmation(scopeID: "scope", sourceGeneration: "local-C1", md5: String(repeating: "a", count: 32),
            remote: first, contentsDeferred: true)
        _ = try await writer.applyNASCreation(first, nativeConfirmation: pending)
        try await writer.recordNativeContentResponse(itemID: first.id, fact: NativeContentConfirmation(scopeID: "scope",
            sourceGeneration: pending.sourceGeneration, md5: pending.md5, remote: first, contentsDeferred: false))
        let remoteOnly = RemoteDriveItem(id: first.id, parentID: first.parentID, name: first.name, relativePath: first.relativePath,
            isFolder: false, isRoot: false, isDeleted: false, size: 20, modifiedAt: nil, eTag: "remote-v2", cTag: "remote-v2", quickXorHash: nil)
        _ = try await writer.applyNASCreation(remoteOnly)
        let blocked = try await reader.needsNativeContentConfirmation(scopeID: "scope", item: remoteOnly)
        XCTAssertFalse(blocked, "A remote download must not be mistaken for another unacknowledged local upload")
    }
}
