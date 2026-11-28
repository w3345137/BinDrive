import XCTest
import SQLite3
@testable import BinDriveSyncKernel

final class LegacyMigrationTests: XCTestCase, @unchecked Sendable {
    func fixture() throws -> (SyncKernelStore, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        addTeardownBlock { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        return (try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true), url)
    }
    func obligation(_ key: String = "namespace:old", path: String = "held") -> KernelLegacyObligation {
        .init(key: key, source: "namespace-operation", reason: "pendingRemoteOutcome",
            originalPayload: Data("{\"original\":\"immutable\"}".utf8), objectIDs: ["old"], paths: [path])
    }
    func migration(_ rows: [KernelLegacyObligation]) throws -> KernelLegacyMigration {
        .init(id: "cutover", scope: "scope", domain: "domain", rootIdentity: "root-identity",
            backupManifestSHA256: String(repeating: "a", count: 64), obligationsSHA256: try KernelLegacyObligation.collectionDigest(rows), count: rows.count)
    }
    func root(_ store: SyncKernelStore) async throws {
        let observation = KernelBaselineObservation(domainID: "domain", rootIdentity: "root-identity", parentID: nil,
            local: .init(objectID: "root", path: "", kind: .directory, presence: .materialized, generation: "root-identity"))
        let request = NASBaselineImport(scope: "scope", client: "mac", decision: "root-baseline", nativeID: "root", parent: "", localGeneration: "root-identity", localPresence: "materialized", localSHA256: "", evidenceDigest: try observation.evidenceDigest(),
            expected: .init(path: "", kind: "directory", device: 1, inode: 1, size: 0, mtime_ns: 1, ctime_ns: 1, sha256: "", md5: ""))
        let receipt = NASBaselineReceipt(decision: request.decision, request_digest: try request.requestDigest(), object: .init(id: request.remoteID, client: "mac", native_id: "root", parent: "", revision: try request.requestDigest(), observation: request.expected, deleted: false))
        try await store.prepareBaselineImport(.init(observation: observation, request: request))
        try await store.importBaseline(.init(observation: observation, request: request, receipt: receipt))
    }
    func testPartialMigrationBlocksDispatchThenSealedGuardsSurviveRestart() async throws {
        let (store, url) = try fixture(); try await root(store)
        let first = obligation(), second = obligation("native:old", path: "other-held")
        let manifest = try migration([first, second]); try await store.beginLegacyMigration(manifest)
        try await store.stageLegacyObligations([first], migrationID: manifest.id)
        do { try await store.sealLegacyMigration(migrationID: manifest.id); XCTFail("partial migration sealed") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
        let fresh = KernelOperation(id: "new", objectID: "new", generation: "g", action: .createDirectory, parentID: "root", name: "healthy")
        do { _ = try await store.enqueue(fresh, requestAlias: "callback"); XCTFail("partial migration admitted new work") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        try await reopened.beginLegacyMigration(manifest)
        try await reopened.stageLegacyObligations([first, second], migrationID: manifest.id)
        try await reopened.sealLegacyMigration(migrationID: manifest.id)
        let saved = try await reopened.legacyObligation(first.key); XCTAssertEqual(saved, first)
        let sealed = try await reopened.legacyMigrationSealed(); XCTAssertTrue(sealed)
        for (id, name) in [("old", "renamed"), ("new-id", "HELD")] {
            let work = KernelOperation(id: "blocked-" + id, objectID: id, generation: "g", action: .createDirectory, parentID: "root", name: name)
            do { _ = try await reopened.enqueue(work, requestAlias: work.id); XCTFail("guard bypassed") }
            catch { XCTAssertEqual(error as? KernelError, .inFlight) }
        }
        let admitted = try await reopened.enqueue(fresh, requestAlias: "callback"); XCTAssertEqual(admitted, "new")
        let lease = try await reopened.claim(owner: "worker"); XCTAssertEqual(lease?.operation.id, "new")
        // Held old obligations stay durable and are not turned into fake NAS
        // success/native acknowledgements when unrelated work is admitted.
        let preserved = try await reopened.legacyObligation(second.key); XCTAssertEqual(preserved, second)
        let oldState = try await reopened.objectState("old"); XCTAssertNil(oldState)
    }
    func testOriginalEvidenceCannotChangeAndNamespaceFenceCoversBothDirections() async throws {
        let (store, _) = try fixture(); let original = obligation(path: "Folder/child")
        try await store.beginLegacyMigration(migration([original]))
        try await store.stageLegacyObligations([original], migrationID: "cutover")
        let changed = KernelLegacyObligation(key: original.key, source: original.source, reason: original.reason,
            originalPayload: Data("different".utf8), objectIDs: original.objectIDs, paths: original.paths)
        do { try await store.stageLegacyObligations([changed], migrationID: "cutover"); XCTFail("evidence replaced") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        try await store.sealLegacyMigration(migrationID: "cutover")
        for path in ["folder", "Folder/child", "folder/child/grandchild"] {
            do { try await store.requireLegacyAccess(objectID: "another", paths: [path], includeDescendants: true); XCTFail("overlap allowed") }
            catch { XCTAssertEqual(error as? KernelError, .inFlight) }
        }
        try await store.requireLegacyAccess(objectID: "parent", paths: ["folder"], includeDescendants: false)
        try await store.requireLegacyAccess(objectID: "sibling", paths: ["folder/sibling"], includeDescendants: true)
        do { try await store.stageLegacyObligations([obligation("new-key")], migrationID: "cutover"); XCTFail("sealed membership changed") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
    }
    func testSchemaEightExplicitMigrationPreservesBaseline() async throws {
        let (store, url) = try fixture(); try await root(store)
        let baseline = try await store.importedBaseline(objectID: "root")
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "DROP INDEX object_version_deleted_paths; DROP INDEX object_version_live_parent; DROP TRIGGER provisional_retired_protected_capture; DROP TRIGGER provisional_retired_operation; DROP TRIGGER provisional_retired_native_change; DROP TRIGGER provisional_retired_payload_attach; DROP TRIGGER provisional_retired_payload_insert; DROP TRIGGER provisional_retired_baseline; DROP TABLE provisional_local_creations; DROP TABLE provisional_capture_retirements; DROP TABLE provisional_capture_slots; DROP TABLE provisional_presentations; DROP TABLE provisional_object_bindings; DROP TABLE provisional_identity_conflicts; DROP TABLE provisional_replay_conflicts; DROP TABLE provisional_reservations; DROP TABLE provisional_contexts; DROP TABLE discovery_imports; DROP TABLE discovery_resolutions; DROP TABLE discovery_inbox; DROP TABLE discovery_cursors; DROP TABLE native_identity_bindings; DROP TABLE legacy_obligation_objects; DROP TABLE legacy_obligation_paths; DROP TABLE legacy_obligations; DROP TABLE legacy_migration; PRAGMA user_version=8;", nil, nil, nil), SQLITE_OK)
        try restoreLegacyOperationsSchema(db)
        sqlite3_close(db)
        XCTAssertThrowsError(try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain"))
        let migrated = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", migrateV8: true)
        let preserved = try await migrated.importedBaseline(objectID: "root"); XCTAssertEqual(preserved, baseline)
        let migration = try await migrated.legacyMigration(); XCTAssertNil(migration)
    }
}
