import Foundation
import SQLite3
import XCTest
@testable import BinDriveCore

final class MetadataEnergyTests: XCTestCase {
    func testAncestorBatchDeduplicatesSharedChains() async throws {
        let (directory, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ids = try await store.ancestorIdentifiers(startingAt: ["file", "folder", "file"])
        XCTAssertEqual(ids, ["file", "folder", "root"])
    }

    func testMaterializedDeltaPreservesUnchangedRowsAndRemovesEvictedFiles() async throws {
        let (directory, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await store.replaceLocalMaterializedSet(fileIDs: [], directoryIDs: ["folder"], observedAt: Date(timeIntervalSince1970: 10))
        _ = try await store.replaceLocalMaterializedSet(fileIDs: ["file"], directoryIDs: ["folder"], observedAt: Date(timeIntervalSince1970: 20))
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(directory.appendingPathComponent("metadata.sqlite").path, &database, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(database, "SELECT observed_at FROM local_materialized_items WHERE remote_id='folder'", -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_double(statement, 0), 10)
        sqlite3_finalize(statement)
        let changes = try await store.replaceLocalMaterializedSet(fileIDs: [], directoryIDs: ["folder"], observedAt: Date(timeIntervalSince1970: 30))
        XCTAssertTrue(changes.contains("file"))
        let complete = try await store.locallyCompleteItemIDs(itemIDs: ["file", "folder"])
        XCTAssertTrue(complete.isEmpty)
    }

    func testMaterializedGraceWindowProtectsRecentDownloadsButAllowsExplicitEviction() async throws {
        let (directory, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Record a freshly materialized file at t=100.
        _ = try await store.replaceLocalMaterializedSet(
            fileIDs: ["file"], directoryIDs: ["folder"],
            observedAt: Date(timeIntervalSince1970: 100), recentGraceInterval: 60
        )
        // A lagging system enumeration at t=130 omits `file`; the 60s grace window retains its badge.
        let retainedChanges = try await store.replaceLocalMaterializedSet(
            fileIDs: [], directoryIDs: ["folder"],
            observedAt: Date(timeIntervalSince1970: 130), recentGraceInterval: 60
        )
        XCTAssertTrue(retainedChanges.isEmpty)
        let stillComplete = try await store.locallyCompleteItemIDs(itemIDs: ["file"])
        XCTAssertEqual(stillComplete, ["file"])

        // Once the grace window expires (t=200 > 100 + 60), omission clears the file.
        let expiredChanges = try await store.replaceLocalMaterializedSet(
            fileIDs: [], directoryIDs: ["folder"],
            observedAt: Date(timeIntervalSince1970: 200), recentGraceInterval: 60
        )
        XCTAssertTrue(expiredChanges.contains("file"))
        let afterExpiry = try await store.locallyCompleteItemIDs(itemIDs: ["file"])
        XCTAssertTrue(afterExpiry.isEmpty)

        // Explicit eviction (present = 0) clears immediately even inside the 60s window.
        _ = try await store.replaceLocalMaterializedSet(
            fileIDs: ["file"], directoryIDs: ["folder"],
            observedAt: Date(timeIntervalSince1970: 300), recentGraceInterval: 60
        )
        _ = try await store.recordVerifiedEvictedFiles(["file"])
        let afterEvictChanges = try await store.replaceLocalMaterializedSet(
            fileIDs: [], directoryIDs: ["folder"],
            observedAt: Date(timeIntervalSince1970: 305), recentGraceInterval: 60
        )
        XCTAssertTrue(afterEvictChanges.isEmpty)
        let afterEvict = try await store.locallyCompleteItemIDs(itemIDs: ["file"])
        XCTAssertTrue(afterEvict.isEmpty)
    }

    func testMaterializedSummaryCacheObservesOtherConnectionChangesAndExpires() async throws {
        let (directory, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 10_000)
        let initial = try await store.currentLocalMaterializedSummary(now: now)
        XCTAssertEqual(initial.fileCount, 0)
        let other = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        _ = try await other.replaceLocalMaterializedSet(fileIDs: ["file"], directoryIDs: ["folder"])
        let added = try await store.currentLocalMaterializedSummary(now: now.addingTimeInterval(1))
        XCTAssertEqual(added.fileCount, 1); XCTAssertEqual(added.totalBytes, 1)
        let previousItem = try await other.item(id: "file")
        let previous = try XCTUnwrap(previousItem)
        let changed = RemoteDriveItem(id: previous.id, parentID: previous.parentID, name: previous.name,
            relativePath: previous.relativePath, isFolder: false, isRoot: false, isDeleted: false,
            size: 7, modifiedAt: nil, eTag: "v2", cTag: nil, quickXorHash: nil,
            availabilityPolicy: previous.availabilityPolicy)
        try await other.applyRemoteMutation(changed, replacing: previous)
        let resized = try await store.currentLocalMaterializedSummary(now: now.addingTimeInterval(2))
        XCTAssertEqual(resized.totalBytes, 7)
        // Even an unsupported out-of-band SQL update eventually expires the
        // cached value; normal writes publish a revision immediately.
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("metadata.sqlite").path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, "UPDATE remote_items SET size=9 WHERE id='file'", nil, nil, nil), SQLITE_OK)
        let cached = try await store.currentLocalMaterializedSummary(now: now.addingTimeInterval(3))
        XCTAssertEqual(cached.totalBytes, 7)
        let expired = try await store.currentLocalMaterializedSummary(now: now.addingTimeInterval(63))
        XCTAssertEqual(expired.totalBytes, 9)
        _ = try await other.recordVerifiedEvictedFiles(["file"])
        let evicted = try await store.currentLocalMaterializedSummary(now: now.addingTimeInterval(64))
        XCTAssertEqual(evicted.fileCount, 0)
        _ = try await other.replaceLocalMaterializedSet(fileIDs: ["file"], directoryIDs: ["folder"])
        let restored = try await store.currentLocalMaterializedSummary(now: now.addingTimeInterval(65))
        XCTAssertEqual(restored.fileCount, 1)
        let rootItem = try await other.item(id: "root")
        let root = try XCTUnwrap(rootItem)
        try await other.beginRefresh(copyCurrentSnapshot: false)
        try await other.ingestIntoStaging([root])
        _ = try await other.commitRefresh(deltaLink: URL(string: "https://example.test/next")!, rootID: "root")
        let fullRefresh = try await store.currentLocalMaterializedSummary(now: now.addingTimeInterval(66))
        XCTAssertEqual(fullRefresh.fileCount, 0, "A full snapshot with no change journal must invalidate the cache")
    }

    private func fixture() async throws -> (URL, MetadataStore) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let records = [
            RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
                isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil),
            RemoteDriveItem(id: "folder", parentID: "root", name: "Work", relativePath: "Work", isFolder: true,
                isRoot: false, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil),
            RemoteDriveItem(id: "file", parentID: "folder", name: "Report.txt", relativePath: "Work/Report.txt", isFolder: false,
                isRoot: false, isDeleted: false, size: 1, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil,
                availabilityPolicy: .keepDownloaded)
        ]
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging(records)
        _ = try await store.commitRefresh(deltaLink: URL(string: "https://example.test/delta")!, rootID: "root")
        return (directory, store)
    }

    func testCaseInsensitivePathLookupUsesIndexAndPreservesIdentity() async throws {
        let (directory, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = try await store.item(relativePath: "work/REPORT.TXT")
        XCTAssertEqual(item?.id, "file")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(directory.appendingPathComponent("metadata.sqlite").path,
            &database, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(database,
            "EXPLAIN QUERY PLAN SELECT * FROM remote_items WHERE relative_path = 'work/REPORT.TXT' COLLATE NOCASE LIMIT 1",
            -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        let plan = String(cString: sqlite3_column_text(statement, 3))
        XCTAssertTrue(plan.contains("SEARCH remote_items USING INDEX remote_items_path_nocase"), plan)
    }

    func testDiscoveryPreparationCoalescesChangesAcrossConnections() async throws {
        let (directory, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 10_000)
        var prepared = try await store.prepareDirectoryDiscoveryQueueIfNeeded(now: now)
        XCTAssertTrue(prepared)
        prepared = try await store.prepareDirectoryDiscoveryQueueIfNeeded(now: now.addingTimeInterval(40))
        XCTAssertFalse(prepared, "An unchanged catalog should stay idle")
        let other = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        _ = try await other.recordRemoteChangeIDs(["file"])
        prepared = try await store.prepareDirectoryDiscoveryQueueIfNeeded(now: now.addingTimeInterval(45))
        XCTAssertTrue(prepared, "Changes from the extension must be observed")
        _ = try await other.recordRemoteChangeIDs(["folder"])
        prepared = try await store.prepareDirectoryDiscoveryQueueIfNeeded(now: now.addingTimeInterval(46))
        XCTAssertFalse(prepared, "Burst changes must be coalesced")
        prepared = try await store.prepareDirectoryDiscoveryQueueIfNeeded(now: now.addingTimeInterval(76))
        XCTAssertTrue(prepared)
        prepared = try await store.prepareDirectoryDiscoveryQueueIfNeeded(now: now.addingTimeInterval(677))
        XCTAssertTrue(prepared, "Abandoned discovery claims still need recovery")
    }

    func testFailedDiscoveryBacksOffWithoutBlockingInitialWork() async throws {
        let (directory, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 10_000)
        _ = try await store.prepareDirectoryDiscoveryQueue(now: now)
        var candidates = try await store.reserveDirectoryDiscoveryCandidates(limit: 1, now: now)
        XCTAssertEqual(candidates.map(\.remoteID), ["folder"])
        try await store.markDirectoryDiscoveryFailed(remoteID: "folder", error: "missing child")
        candidates = try await store.reserveDirectoryDiscoveryCandidates(limit: 1, now: now.addingTimeInterval(14))
        XCTAssertTrue(candidates.isEmpty)
        candidates = try await store.reserveDirectoryDiscoveryCandidates(limit: 1, now: now.addingTimeInterval(15))
        XCTAssertEqual(candidates.count, 1)
        try await store.markDirectoryDiscoveryFailed(remoteID: "folder", error: "still missing")
        candidates = try await store.reserveDirectoryDiscoveryCandidates(limit: 1, now: now.addingTimeInterval(44))
        XCTAssertTrue(candidates.isEmpty)
        candidates = try await store.reserveDirectoryDiscoveryCandidates(limit: 1, now: now.addingTimeInterval(45))
        XCTAssertEqual(candidates.count, 1)
    }

    func testCommitRefreshClearsIdleStagingAndVacuumVerifiesIntegrity() async throws {
        let (directory, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        // commitRefresh inside fixture() must leave remote_items_staging empty.
        let stagingAfterCommit = try await store.stagingItemCount()
        XCTAssertEqual(stagingAfterCommit, 0)
        // Mutations while staging is idle must not repopulate remote_items_staging.
        try await store.setUserAvailabilityPolicy(itemIDs: ["folder"], policy: .keepDownloaded)
        let stagingAfterPolicy = try await store.stagingItemCount()
        XCTAssertEqual(stagingAfterPolicy, 0)
        // Manual staging rows (simulating legacy pre-C1 DB) are cleared by clearIdleStaging.
        try await store.beginRefresh(copyCurrentSnapshot: true)
        let stagingDuringRefresh = try await store.stagingItemCount()
        XCTAssertEqual(stagingDuringRefresh, 3)
        let cleared = try await store.clearIdleStaging()
        XCTAssertEqual(cleared, 3)
        let stagingAfterClear = try await store.stagingItemCount()
        XCTAssertEqual(stagingAfterClear, 0)
        let integrity = try await store.vacuumAndVerify()
        XCTAssertEqual(integrity, "ok")
    }
}
