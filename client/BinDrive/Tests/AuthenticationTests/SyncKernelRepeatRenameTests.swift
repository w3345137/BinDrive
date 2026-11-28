import XCTest
import Foundation
@testable import BinDriveSyncKernel

/// A rename does not change the local identity token (dev;ino;birth). The old
/// table-level UNIQUE(object_id,generation,action) therefore rejected the second
/// rename of the same item and left the native change retrying forever.
final class SyncKernelRepeatRenameTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func openLedger(create: Bool) throws -> SyncKernelStore {
        try SyncKernelStore(url: root.appendingPathComponent("kernel.sqlite"),
                            scopeID: "scope", domainID: "domain", create: create)
    }

    private func move(_ id: String, name: String, revision: String = "rev-1") -> KernelOperation {
        KernelOperation(id: id, objectID: "object-1", generation: "dev=1;ino=2;birth=0.0",
                        action: .moveRemote, parentID: "parent-1", name: name,
                        expectedRemoteRevision: revision)
    }

    func testSecondRenameOfTheSameGenerationIsAdmitted() async throws {
        let ledger = try openLedger(create: true)
        let first = try await ledger.enqueue(move("move-1", name: "0-过程材料"), requestAlias: "request-1")
        XCTAssertEqual(first, "move-1")
        let firstStored = try await ledger.operation("move-1")
        XCTAssertEqual(firstStored?.name, "0-过程材料")

        let second = try await ledger.enqueue(move("move-2", name: "1-过程材料"), requestAlias: "request-2",
                                              expectedCurrentOperationID: "move-1")
        XCTAssertEqual(second, "move-2")
        let secondStored = try await ledger.operation("move-2")
        XCTAssertEqual(secondStored?.name, "1-过程材料")
        // The committed first rename stays in the ledger as its own record.
        let firstAfter = try await ledger.operation("move-1")
        XCTAssertEqual(firstAfter?.name, "0-过程材料")
    }

    func testRepeatedRenameIntentReusesTheCommittedOperation() async throws {
        let ledger = try openLedger(create: true)
        _ = try await ledger.enqueue(move("move-1", name: "1-过程材料"), requestAlias: "request-1")
        // Same destination, new system request: one intent, one operation.
        let reused = try await ledger.enqueue(move("move-9", name: "1-过程材料"), requestAlias: "request-9")
        XCTAssertEqual(reused, "move-1")
        let duplicate = try await ledger.operation("move-9")
        XCTAssertNil(duplicate)
    }

    func testNonRenameStillAllowsOneMutationPerGeneration() async throws {
        let ledger = try openLedger(create: true)
        let first = KernelOperation(id: "upload-1", objectID: "object-1", generation: "dev=1;ino=2;birth=0.0",
                                    action: .uploadChange, parentID: "parent-1", name: "a.txt",
                                    expectedRemoteRevision: "rev-1",
                                    contentSHA256: String(repeating: "a", count: 64), captureID: "capture-1")
        _ = try await ledger.enqueue(first, requestAlias: "request-1")
        let second = KernelOperation(id: "upload-2", objectID: "object-1", generation: "dev=1;ino=2;birth=0.0",
                                     action: .uploadChange, parentID: "parent-1", name: "a.txt",
                                     expectedRemoteRevision: "rev-1",
                                     contentSHA256: String(repeating: "b", count: 64), captureID: "capture-2")
        do {
            _ = try await ledger.enqueue(second, requestAlias: "request-2", expectedCurrentOperationID: "upload-1")
            XCTFail("a second mutation of one generation must stay rejected")
        } catch {
            XCTAssertEqual(error as? KernelError, .conflict)
        }
    }

    func testMigratedSchemaMatchesFreshlyCreatedSchema() throws {
        let legacyURL = root.appendingPathComponent("legacy.sqlite")
        do {
            let legacy = try SQLiteConnection(url: legacyURL, create: true)
            try legacy.script(SyncKernelStore.schemaV12)
            try legacy.execute("INSERT INTO kernel_identity VALUES(1,'scope','domain',1)")
            try legacy.execute("INSERT INTO adapter_identity VALUES(1,?)", [.text(UUID().uuidString)])
            try legacy.execute("PRAGMA foreign_keys=OFF")
            try legacy.script(SyncKernelStore.repeatableMoveSchema)
        }
        _ = try SyncKernelStore(url: legacyURL, scopeID: "scope", domainID: "domain")
        let freshURL = root.appendingPathComponent("fresh.sqlite")
        _ = try SyncKernelStore(url: freshURL, scopeID: "scope", domainID: "domain", create: true)

        func schemaRows(_ url: URL) throws -> [String: String] {
            let connection = try SQLiteConnection(url: url, create: false)
            let rows = try connection.rows("SELECT name,sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' AND type IN ('table','index','trigger') ORDER BY name")
            var map: [String: String] = [:]
            for row in rows where row.count == 2 {
                if let name = row[0], let sql = row[1] { map[name] = sql }
            }
            return map
        }
        let migrated = try schemaRows(legacyURL), fresh = try schemaRows(freshURL)
        for (name, sql) in fresh where migrated[name] != sql {
            XCTFail("migrated[\(name)]=\n\(migrated[name] ?? "<missing>")\nexpected=\n\(sql)")
        }
        for name in migrated.keys where fresh[name] == nil {
            XCTFail("migrated schema has extra object \(name)")
        }
    }

    /// The previous release shipped v12 ledgers. A normal open (no migration
    /// flag) must rebuild the operations table and still validate against the
    /// canonical schema, otherwise the kernel refuses to open a live ledger.
    func testVersion12LedgerMigratesAndValidatesOnOpen() async throws {
        let url = root.appendingPathComponent("kernel.sqlite")
        do {
            let legacy = try SQLiteConnection(url: url, create: true)
            try legacy.script(SyncKernelStore.schemaV12)
            try legacy.execute("INSERT INTO kernel_identity VALUES(1,'scope','domain',1)")
            try legacy.execute("INSERT INTO adapter_identity VALUES(1,?)", [.text(UUID().uuidString)])
            try legacy.execute("""
                INSERT INTO operations(id,object_id,generation,action,work_digest,request_digest,payload,state,epoch,parent_id)
                VALUES('move-1','object-1','dev=1;ino=2;birth=0.0','moveRemote','work-1','request-1','{}','committed',1,'parent-1')
                """)
            // Child rows reference operations(id); the rebuild must carry them
            // across without tripping foreign keys.
            try legacy.execute("INSERT INTO aliases VALUES('request-1','move-1')")
            try legacy.execute("INSERT INTO outbox(operation_id) VALUES('move-1')")
            let seededVersion = try legacy.scalar("PRAGMA user_version")
            XCTAssertEqual(seededVersion, "12")
        }

        let migrated = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: false)
        let version = try await migrated.db.scalar("PRAGMA user_version")
        XCTAssertEqual(version, String(SyncKernelStore.currentSchemaVersion))
        // The pre-migration row survives the rebuild.
        let survived = try await migrated.db.scalar("SELECT COUNT(*) FROM operations WHERE id='move-1'")
        XCTAssertEqual(survived, "1")
        let alias = try await migrated.db.scalar("SELECT operation_id FROM aliases WHERE request_id='request-1'")
        XCTAssertEqual(alias, "move-1")
        let outbox = try await migrated.db.scalar("SELECT COUNT(*) FROM outbox WHERE operation_id='move-1'")
        XCTAssertEqual(outbox, "1")
        // ... and no longer blocks a second rename for the same generation.
        let admitted = try await migrated.enqueue(move("move-2", name: "1-过程材料"), requestAlias: "request-2")
        XCTAssertEqual(admitted, "move-2")
    }
}
