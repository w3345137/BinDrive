import Foundation
import SQLite3
import XCTest
@testable import BinDriveCore

final class MetadataSchemaInitializationTests: XCTestCase {
    private func fixture() throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MetadataSchema-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appendingPathComponent("metadata.sqlite"))
    }

    func testVersionTenWithoutTransportTableUpgradesWithoutLosingHistory() async throws {
        let (directory, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = try MetadataStore(databaseURL: url)
        let transfer = try await original.startTransfer(direction: .download, relativePath: "retained-file", totalBytes: 7)
        try await original.failTransfer(id: transfer, error: "transport interrupted")
        let raw = try SchemaTestDatabase(url)
        try raw.execute("DROP TABLE transfer_transport_failures; PRAGMA user_version=10")
        let migrated = try MetadataStore(databaseURL: url)
        try await migrated.markRetryableTransportFailure(transferID: transfer)
        let recovered = try await migrated.reconcileRecoveredTransportPresentation(before: Date().addingTimeInterval(1))
        XCTAssertEqual(recovered, 1)
        XCTAssertEqual(try raw.scalar("SELECT COUNT(*) FROM transfer_history WHERE status='failed'"), "1")
        XCTAssertEqual(try raw.scalar("PRAGMA user_version"), String(MetadataStore.schemaRevision))
        XCTAssertEqual(try raw.scalar("PRAGMA quick_check"), "ok")
    }

    func testCurrentSchemaWriterOpensAndReadsWhileAnotherConnectionOwnsWriteLock() async throws {
        let (directory, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let initial = try MetadataStore(databaseURL: url)
        let lock = try SchemaTestDatabase(url)
        try lock.execute("BEGIN IMMEDIATE")
        defer { try? lock.execute("ROLLBACK") }

        // The lock remains held until after opening and reading: this fails if
        // initialization tries journal-mode writes, DDL or a writer transaction.
        let second = try MetadataStore(databaseURL: url)
        let version = try await second.externalDataVersion()
        XCTAssertGreaterThan(version, 0)
        XCTAssertEqual(try lock.scalar("PRAGMA user_version"), String(MetadataStore.schemaRevision))
        withExtendedLifetime(initial) {}
    }

    func testLegacyZeroMigratesCompleteSchemaAndPreservesRows() async throws {
        let (directory, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let raw = try SchemaTestDatabase(url)
        try raw.execute("""
            CREATE TABLE hydration_queue(remote_id TEXT PRIMARY KEY NOT NULL, relative_path TEXT NOT NULL,
                expected_size INTEGER NOT NULL, expected_etag TEXT, status TEXT NOT NULL,
                attempt_count INTEGER NOT NULL DEFAULT 0, last_attempt_at REAL, completed_at REAL,
                downloaded_bytes INTEGER NOT NULL DEFAULT 0, last_error TEXT);
            INSERT INTO hydration_queue VALUES('legacy','legacy',12,'v1','failed',2,100,NULL,7,'preserve');
            """)
        let store = try MetadataStore(databaseURL: url)
        let progress = try await store.hydrationProgress()
        XCTAssertEqual(progress.failedFiles, 1)
        XCTAssertEqual(try raw.scalar("SELECT last_error FROM hydration_queue WHERE remote_id='legacy'"), "preserve")
        XCTAssertEqual(try raw.scalar("PRAGMA user_version"), String(MetadataStore.schemaRevision))
        XCTAssertEqual(try raw.scalar("SELECT COUNT(*) FROM pragma_table_info('hydration_queue') WHERE name IN ('attempt_id','expected_ctag')"), "2")
        XCTAssertEqual(try raw.scalar("SELECT COUNT(*) FROM pragma_table_info('transfer_history') WHERE name='owner_pid'"), "1")
        XCTAssertEqual(try raw.scalar("SELECT item_count FROM remote_item_totals WHERE singleton=1"), "0")
        XCTAssertEqual(try raw.scalar("SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('remote_item_count_insert','transfer_activity_update','directory_listing_insert')"), "3")
    }

    func testSchemaTwoUpgradeAddsReleaseIssuesWithoutErasingOldFailures() async throws {
        let (directory, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try MetadataStore(databaseURL: url)
        let raw = try SchemaTestDatabase(url)
        try raw.execute("DROP TABLE release_issues; PRAGMA user_version=2; INSERT INTO availability_action_progress VALUES('scope','file',10,'keep evidence',NULL,8)")
        let reopened = try MetadataStore(databaseURL: url)
        _ = try await reopened.externalDataVersion()
        XCTAssertEqual(try raw.scalar("SELECT last_error FROM availability_action_progress WHERE item_id='file'"), "keep evidence")
        XCTAssertEqual(try raw.scalar("SELECT COUNT(*) FROM release_issues"), "0")
        XCTAssertEqual(try raw.scalar("PRAGMA user_version"), String(MetadataStore.schemaRevision))
        withExtendedLifetime(first) {}
    }

    func testSchemaFiveUpgradePreservesUnknownDownloadFailures() async throws {
        let (directory, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try MetadataStore(databaseURL: url)
        let id = try await first.startTransfer(direction: .download, relativePath: "legacy.pdf", totalBytes: 10)
        try await first.failTransfer(id: id, error: "keep original failure")
        let raw = try SchemaTestDatabase(url)
        try raw.execute("""
            DROP TRIGGER transfer_context_history_delete;
            DROP TRIGGER transfer_context_current_delete;
            DROP TABLE transfer_request_context;
            PRAGMA user_version=5;
            """)
        let reopened = try MetadataStore(databaseURL: url)
        let records = try await reopened.transfersForFileProviderBadges(includeCompleted: false)
        let old = try XCTUnwrap(records.first { $0.id == id })
        XCTAssertEqual(old.requestSource, .unknown)
        XCTAssertTrue(old.requiresAttention)
        XCTAssertEqual(old.errorMessage, "keep original failure")
        XCTAssertEqual(try raw.scalar("PRAGMA integrity_check"), "ok")
    }

    func testSchemaNineMigrationPreservesRebuildClaimsAndCreatesEmptyRequestOwnership() async throws {
        let (directory, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = try MetadataStore(databaseURL: url)
        let raw = try SchemaTestDatabase(url)
        try raw.execute("""
            INSERT INTO rebuild_imports(item_id,epoch,path,claimed) VALUES('known','epoch','folder/known',1);
            INSERT INTO rebuild_imports(item_id,epoch,path,claimed) VALUES('pending','epoch','folder/pending',0);
            DROP TABLE rebuild_native_claims;
            PRAGMA user_version=9;
            """)
        let migrated = try MetadataStore(databaseURL: url)
        XCTAssertEqual(try raw.scalar("PRAGMA user_version"), String(MetadataStore.schemaRevision))
        XCTAssertEqual(try raw.scalar("SELECT COUNT(*) FROM rebuild_imports WHERE epoch='epoch' AND ((item_id='known' AND path='folder/known' AND claimed=1) OR (item_id='pending' AND path='folder/pending' AND claimed=0))"), "2")
        XCTAssertEqual(try raw.scalar("SELECT COUNT(*) FROM rebuild_native_claims"), "0")
        XCTAssertEqual(try raw.scalar("PRAGMA quick_check"), "ok")
        let stillPending = try await migrated.unclaimedRebuildItemIDs(["pending"])
        // No rebuild context was established in this minimal fixture; the raw
        // row check above is the migration assertion.
        XCTAssertTrue(stillPending.isEmpty)
        withExtendedLifetime(original) {}
    }

    func testConcurrentFirstMigrationsBothSucceed() async throws {
        // Include the initial DELETE-to-WAL transition, not just an already-WAL
        // legacy fixture. Repeat separate files to exercise the opening race.
        for _ in 0..<8 {
            let (directory, url) = try fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let gate = SchemaOpeningGate()
            try await withThrowingTaskGroup(of: MetadataStore.self) { group in
                for _ in 0..<2 {
                    group.addTask {
                        await gate.arrive()
                        return try MetadataStore(databaseURL: url)
                    }
                }
                var opened = 0
                for try await store in group {
                    _ = try await store.externalDataVersion()
                    opened += 1
                }
                XCTAssertEqual(opened, 2)
            }
            let raw = try SchemaTestDatabase(url)
            XCTAssertEqual(try raw.scalar("PRAGMA user_version"), String(MetadataStore.schemaRevision))
            XCTAssertEqual(try raw.scalar("PRAGMA integrity_check"), "ok")
        }
    }

    func testReopeningCurrentSchemaDoesNotCommitAnyDatabaseChanges() async throws {
        let (directory, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try MetadataStore(databaseURL: url)
        let observer = try SchemaTestDatabase(url)
        let before = try observer.scalar("PRAGMA data_version")
        for _ in 0..<3 {
            let reopened = try MetadataStore(databaseURL: url)
            _ = try await reopened.externalDataVersion()
        }
        XCTAssertEqual(try observer.scalar("PRAGMA data_version"), before)
        withExtendedLifetime(first) {}
    }

    func testNewerSchemaIsRejectedWithoutDowngradingOrChangingJournalMode() throws {
        let (directory, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let raw = try SchemaTestDatabase(url)
        try raw.execute("PRAGMA user_version=99")
        let journal = try raw.scalar("PRAGMA journal_mode")
        for readOnly in [false, true] {
            XCTAssertThrowsError(try MetadataStore(databaseURL: url, readOnly: readOnly)) { error in
                guard case let MetadataStoreError.unsupportedSchemaVersion(found, supported) = error,
                      found == 99, supported == MetadataStore.schemaRevision else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
        }
        XCTAssertEqual(try raw.scalar("PRAGMA user_version"), "99")
        XCTAssertEqual(try raw.scalar("PRAGMA journal_mode"), journal)
        XCTAssertEqual(try raw.scalar("SELECT COUNT(*) FROM sqlite_master"), "0")
    }

    func testFailedMigrationRollsBackAllDDLAndDoesNotMarkVersionCurrent() throws {
        let (directory, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let raw = try SchemaTestDatabase(url)
        // An incompatible legacy table makes a later index fail, after the
        // earlier totals SAVEPOINT has already been released.
        try raw.execute("CREATE TABLE transfer_history(id TEXT PRIMARY KEY)")
        XCTAssertThrowsError(try MetadataStore(databaseURL: url))
        XCTAssertEqual(try raw.scalar("PRAGMA user_version"), "0")
        XCTAssertEqual(try raw.scalar("SELECT COUNT(*) FROM sqlite_master WHERE name IN ('remote_items','remote_item_totals','hydration_queue','metadata')"), "0")
        try raw.execute("BEGIN IMMEDIATE")
        try raw.execute("ROLLBACK")
    }
}

private actor SchemaOpeningGate {
    private var first: CheckedContinuation<Void, Never>?
    func arrive() async {
        if let first {
            self.first = nil
            first.resume()
        } else {
            await withCheckedContinuation { first = $0 }
        }
    }
}

private final class SchemaTestDatabase {
    private let raw: OpaquePointer
    init(_ url: URL) throws {
        var database: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw MetadataStoreError.sqlite("test connection open failed: \(code)")
        }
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
