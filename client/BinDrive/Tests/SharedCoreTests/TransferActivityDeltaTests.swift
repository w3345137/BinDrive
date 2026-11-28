import Foundation
import SQLite3
import XCTest
@testable import BinDriveCore

final class TransferActivityDeltaTests: XCTestCase, @unchecked Sendable {
    private func fixture() throws -> (URL, URL, MetadataStore, ActivityDeltaTestDatabase) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ActivityDelta-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("test.sqlite")
        let writer = try MetadataStore(databaseURL: url)
        return (folder, url, writer, try ActivityDeltaTestDatabase(url))
    }

    func testOneCompletionAfterTwelveThousandHistoricalPathsOnlyTouchesTargetAndAncestors() async throws {
        let (folder, _, writer, raw) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try raw.execute("""
            BEGIN IMMEDIATE;
            WITH RECURSIVE numbers(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM numbers WHERE n<12000)
            INSERT INTO transfer_current(id,direction,relative_path,total_bytes,transferred_bytes,status,started_at,updated_at,completed_at)
            SELECT 'old-'||n,'download','archive/'||n,1,1,'completed',n,n,n FROM numbers;
            COMMIT;
            """)
        let id = try await writer.startTransfer(direction: .download, relativePath: "target/sub/file", totalBytes: 12)
        let before = try await writer.transferActivityRevision()
        try await writer.completeTransfer(id: id, transferredBytes: 12)
        let after = try await writer.transferActivityRevision()
        let delta = try await writer.transferActivityDelta(after: before, through: after)
        XCTAssertEqual(delta, .paths(["target/sub/file"]))
        guard case let .paths(paths) = delta else { return XCTFail("unexpected full replay") }
        XCTAssertEqual(TransferActivityDelta.pathsIncludingAncestors(paths), ["target", "target/sub", "target/sub/file"])
        let snapshot = try await writer.transferActivitySnapshot()
        XCTAssertEqual(snapshot.records.count, 12_001)
        XCTAssertEqual(snapshot.records.first { $0.id == id }?.status, .completed)
        let presentation = try await writer.transferActivitySnapshot(includeCompleted: false)
        XCTAssertEqual(presentation.revision, snapshot.revision)
        XCTAssertTrue(presentation.records.isEmpty, "Finder's active projection must not load historical completed rows")
        XCTAssertEqual(FileProviderActivityIndex(transfers: presentation.records).resolve(relativePath: "target/sub/file", isFolder: false), .idle)
        XCTAssertGreaterThan(Int(try raw.scalar("SELECT value FROM metadata WHERE key='transfer_activity_change_floor'")) ?? 0, 0)
        XCTAssertLessThanOrEqual(Int(try raw.scalar("SELECT COUNT(DISTINCT revision) FROM transfer_activity_change_log")) ?? 0, 10_127)
    }

    func testRenameAndDeleteKeepOldBranchesEvenWithoutCurrentTransferRows() async throws {
        let (folder, _, writer, raw) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = try await writer.startTransfer(direction: .upload, relativePath: "old/sub/file", totalBytes: 12)
        let before = try await writer.transferActivityRevision()
        try raw.execute("UPDATE transfer_current SET relative_path='new/sub/file' WHERE id='\(id)'")
        let moved = try await writer.transferActivityRevision()
        let rename = try await writer.transferActivityDelta(after: before, through: moved)
        XCTAssertEqual(rename, .paths(["new/sub/file", "old/sub/file"]))
        guard case let .paths(paths) = rename else { return XCTFail("unexpected replay") }
        XCTAssertEqual(TransferActivityDelta.pathsIncludingAncestors(paths),
                       ["new", "new/sub", "new/sub/file", "old", "old/sub", "old/sub/file"])
        try raw.execute("DELETE FROM transfer_current WHERE id='\(id)'")
        let deleted = try await writer.transferActivityRevision()
        let deletion = try await writer.transferActivityDelta(after: moved, through: deleted)
        XCTAssertEqual(deletion, .paths(["new/sub/file"]))
        let snapshot = try await writer.transferActivitySnapshot()
        XCTAssertTrue(snapshot.records.isEmpty)
    }

    func testRestartedReaderContinuesPersistedCursorIncludingCompletedPath() async throws {
        let (folder, url, writer, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = try await writer.startTransfer(direction: .download, relativePath: "folder/file", totalBytes: 12)
        let cursor = try await writer.transferActivityRevision()
        try await writer.completeTransfer(id: id, transferredBytes: 12)
        let target = try await writer.transferActivityRevision()
        let restarted = try MetadataStore(databaseURL: url, readOnly: true)
        let delta = try await restarted.transferActivityDelta(after: cursor, through: target)
        XCTAssertEqual(delta, .paths(["folder/file"]))
    }

    func testExpiredLegacyAndIncompleteHistoryRequireExplicitFullEnumeration() async throws {
        let (folder, _, writer, raw) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = try await writer.startTransfer(direction: .download, relativePath: "folder/file", totalBytes: 12)
        let before = try await writer.transferActivityRevision()
        try await writer.completeTransfer(id: id, transferredBytes: 12)
        let after = try await writer.transferActivityRevision()
        for cursor in [nil, "3|20.0|10.0", "-1", "999999"] as [String?] {
            let delta = try await writer.transferActivityDelta(after: cursor, through: after)
            XCTAssertEqual(delta, .requiresFullEnumeration)
        }
        try raw.execute("DELETE FROM transfer_activity_change_log WHERE revision=\(after)")
        let gap = try await writer.transferActivityDelta(after: before, through: after)
        XCTAssertEqual(gap, .requiresFullEnumeration)
        try await writer.pruneTransferActivityChanges(retainingRevisions: 0)
        let expired = try await writer.transferActivityDelta(after: before, through: after)
        let current = try await writer.transferActivityDelta(after: after, through: after)
        XCTAssertEqual(expired, .requiresFullEnumeration)
        XCTAssertEqual(current, .paths([]))
    }

    func testPureProgressDoesNotAppendOrPruneSemanticHistory() async throws {
        let (folder, _, writer, raw) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = try await writer.startTransfer(direction: .download, relativePath: "file", totalBytes: 12)
        let revision = try await writer.transferActivityRevision()
        let count = try raw.scalar("SELECT COUNT(*) FROM transfer_activity_change_log")
        let floor = try raw.scalar("SELECT value FROM metadata WHERE key='transfer_activity_change_floor'")
        try await writer.updateTransfer(id: id, transferredBytes: 6)
        let progressed = try await writer.transferActivityRevision()
        XCTAssertEqual(progressed, revision)
        XCTAssertEqual(try raw.scalar("SELECT COUNT(*) FROM transfer_activity_change_log"), count)
        XCTAssertEqual(try raw.scalar("SELECT value FROM metadata WHERE key='transfer_activity_change_floor'"), floor)
        let delta = try await writer.transferActivityDelta(after: revision, through: progressed)
        XCTAssertEqual(delta, .paths([]))
    }

    func testSchemaOneMigrationStartsFloorAtExistingRevisionAndKeepsCompletedRows() async throws {
        let (folder, url, writer, raw) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = try await writer.startTransfer(direction: .download, relativePath: "legacy/file", totalBytes: 12)
        try await writer.completeTransfer(id: id, transferredBytes: 12)
        let cursor = try await writer.transferActivityRevision()
        try raw.execute("""
            DROP TRIGGER transfer_activity_insert;
            DROP TRIGGER transfer_activity_delete;
            DROP TRIGGER transfer_activity_update;
            DROP TABLE transfer_activity_change_log;
            DELETE FROM metadata WHERE key='transfer_activity_change_floor';
            PRAGMA user_version=1;
            """)
        let migrated = try MetadataStore(databaseURL: url)
        XCTAssertEqual(try raw.scalar("PRAGMA user_version"), String(MetadataStore.schemaRevision))
        XCTAssertEqual(try raw.scalar("SELECT value FROM metadata WHERE key='transfer_activity_change_floor'"), cursor)
        XCTAssertEqual(try raw.scalar("SELECT COUNT(*) FROM transfer_current WHERE status='completed'"), "1")
        let old = try await migrated.transferActivityDelta(after: "0", through: cursor)
        let current = try await migrated.transferActivityDelta(after: cursor, through: cursor)
        XCTAssertEqual(old, .requiresFullEnumeration)
        XCTAssertEqual(current, .paths([]))
        let next = try await migrated.startTransfer(direction: .download, relativePath: "new/file", totalBytes: 12)
        try await migrated.completeTransfer(id: next, transferredBytes: 12)
        let target = try await migrated.transferActivityRevision()
        let delta = try await migrated.transferActivityDelta(after: cursor, through: target)
        XCTAssertEqual(delta, .paths(["new/file"]))
    }
}

private final class ActivityDeltaTestDatabase {
    private let raw: OpaquePointer
    init(_ url: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let database else { throw MetadataStoreError.sqlite("test open failed") }
        raw = database
        sqlite3_busy_timeout(raw, 1_000)
    }
    deinit { sqlite3_close(raw) }
    func execute(_ sql: String) throws {
        guard sqlite3_exec(raw, sql, nil, nil, nil) == SQLITE_OK else {
            throw MetadataStoreError.sqlite(String(cString: sqlite3_errmsg(raw)))
        }
    }
    func scalar(_ sql: String) throws -> String {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(raw, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw MetadataStoreError.sqlite(String(cString: sqlite3_errmsg(raw)))
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else {
            throw MetadataStoreError.sqlite(String(cString: sqlite3_errmsg(raw)))
        }
        return String(cString: value)
    }
}
