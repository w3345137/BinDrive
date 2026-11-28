import XCTest
import SQLite3
@testable import BinDriveSyncKernel

final class NativeIngressTests: XCTestCase, @unchecked Sendable {
    var root: URL!
    let sha = String(repeating: "a", count: 64), md5 = String(repeating: "b", count: 32)
    var url: URL { root.appendingPathComponent("kernel.sqlite") }
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    func store(create: Bool = true, migrate: Bool = false) throws -> SyncKernelStore {
        try .init(url: url, scopeID: "scope", domainID: "native-domain", create: create, migrateV2: migrate)
    }
    func payload(_ id: String = "capture1", origin: KernelPayloadOrigin = .nativeCallback) -> KernelNativePayload {
        .init(id: id, requestID: "native-request", captureID: id + ".body", sha256: sha, md5: md5, byteCount: 4, origin: origin)
    }
    func op(_ id: String = "op1", capture: String = "capture1") -> KernelOperation {
        .init(id: id, objectID: "native-id", generation: "g1", action: .uploadNew, parentID: "native-root", name: "file", contentSHA256: sha, captureID: capture + ".body")
    }
    var context: KernelPublicationContext { .init(relativePath: "file", byteCount: 4, md5: md5) }
    func committed(_ db: SyncKernelStore) async throws -> KernelPublication {
        try await db.retainNativePayload(payload())
        try await db.admitNativeFile(op(), payloadID: "capture1", context: context, expectedCurrentOperationID: nil)
        try await db.registerConfirmedParent(objectID: "native-root", revision: "root-r1")
        let candidate = try await db.claim(owner: "owner1"), lease = try XCTUnwrap(candidate)
        try await db.markSent(lease)
        try await db.confirmRemote(lease, evidence: .init(operationID: "op1", requestDigest: db.requestDigest(lease.operation),
            remoteID: "service-object", revision: String(repeating: "c", count: 64), contentSHA256: sha))
        let result = try await db.publication(operationID: "op1")
        return try XCTUnwrap(result)
    }
    func testTargetedDispatchAndPersistentRetryDoNotStarveAnotherObject() async throws {
        let db = try store()
        try await db.registerConfirmedParent(objectID: "native-root", revision: "root-r1")
        try await db.enqueue(op(), requestAlias: "first")
        let other = KernelOperation(id: "other", objectID: "other-id", generation: "g1", action: .createDirectory, parentID: "native-root", name: "other")
        try await db.enqueue(other, requestAlias: "second")
        let noMatch = try await db.claim(owner: "owner", operationID: "missing"); XCTAssertNil(noMatch)
        let first = try await db.claim(owner: "owner", operationID: "op1")
        let lease = try XCTUnwrap(first)
        try await db.markSent(lease); try await db.requestFailed(lease)
        let now = Date(timeIntervalSince1970: 1_000)
        try await db.deferRetry(operationID: "op1", now: now)
        let reopened = try store(create: false)
        let early = try await reopened.claimUncertain(owner: "owner2", now: now); XCTAssertNil(early)
        let independent = try await reopened.claim(owner: "owner2", now: now); XCTAssertEqual(independent?.operation.id, "other")
        let due = try await reopened.claimUncertain(owner: "owner2", now: now.addingTimeInterval(3)); XCTAssertEqual(due?.operation.id, "op1")
        let state = try await reopened.operationState("op1"); XCTAssertEqual(state, "checking")
    }

    func testSchemaThreeRequiresExplicitMigrationAndKeepsLedgerIdentity() async throws {
        let db = try store(), identity = await db.ledgerID
        var handle: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let raw = try XCTUnwrap(handle); defer { sqlite3_close(raw) }
        XCTAssertEqual(sqlite3_exec(raw, "DROP INDEX object_version_live_parent; DROP TRIGGER provisional_retired_protected_capture; DROP TRIGGER provisional_retired_operation; DROP TRIGGER provisional_retired_native_change; DROP TRIGGER provisional_retired_payload_attach; DROP TRIGGER provisional_retired_payload_insert; DROP TRIGGER provisional_retired_baseline; DROP TABLE provisional_local_creations; DROP TABLE provisional_capture_retirements; DROP TABLE provisional_capture_slots; DROP TABLE provisional_presentations; DROP TABLE provisional_object_bindings; DROP TABLE provisional_identity_conflicts; DROP TABLE provisional_replay_conflicts; DROP TABLE provisional_reservations; DROP TABLE provisional_contexts; DROP TABLE discovery_imports; DROP TABLE discovery_resolutions; DROP TABLE discovery_inbox; DROP TABLE discovery_cursors; DROP TABLE native_identity_bindings; DROP TABLE legacy_obligation_objects; DROP TABLE legacy_obligation_paths; DROP TABLE legacy_obligations; DROP TABLE legacy_migration; DROP TABLE remote_publications; DROP TABLE remote_inbox; DROP TABLE remote_cursors; DROP TABLE native_changes; DROP TABLE object_receipts; DROP TABLE object_versions; DROP TABLE baseline_intents; DROP TABLE imported_baselines; DROP TABLE dispatch_schedule; PRAGMA user_version=3;", nil, nil, nil), SQLITE_OK)
        try restoreLegacyOperationsSchema(raw)
        XCTAssertThrowsError(try store(create: false))
        let upgraded = try SyncKernelStore(url: url, scopeID: "scope", domainID: "native-domain", migrateV3: true)
        let after = await upgraded.ledgerID; XCTAssertEqual(after, identity)
        let reopened = try store(create: false); let final = await reopened.ledgerID; XCTAssertEqual(final, identity)
    }

    func testUnboundPayloadSurvivesRestartAndCannotChange() async throws {
        let db = try store(); try await db.retainNativePayload(payload())
        let reopened = try store(create: false)
        let saved = try await reopened.nativePayload("capture1"); XCTAssertEqual(saved, payload())
        let retained = try await reopened.retainedCaptureIDs(); XCTAssertEqual(retained, ["capture1.body"])
        let none = try await reopened.claim(owner: "owner1"); XCTAssertNil(none)
        do {
            try await reopened.retainNativePayload(.init(id: "capture1", requestID: "different", captureID: "capture1.body", sha256: sha, md5: md5, byteCount: 4))
            XCTFail("body reference rebound")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
    }
    func testRepeatedNativeAndObservationIngressCoalesceAndKeepBodies() async throws {
        let db = try store()
        try await db.retainNativePayload(payload()); try await db.retainNativePayload(payload("capture2", origin: .localObservation))
        let first = try await db.admitNativeFile(op(), payloadID: "capture1", context: context, expectedCurrentOperationID: nil)
        let second = try await db.admitNativeFile(op("op2", capture: "capture2"), payloadID: "capture2", context: context, expectedCurrentOperationID: nil)
        XCTAssertEqual(first, second)
        let count = try await db.protectedCaptureCount(); XCTAssertEqual(count, 2)
        do {
            _ = try await db.admitNativeFile(op("op3", capture: "capture2"), payloadID: "capture2",
                context: .init(relativePath: "other/file", byteCount: 4, md5: md5), expectedCurrentOperationID: nil)
            XCTFail("changed publication context")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
    }
    func testPreparedResponseDoesNotClaimSystemAcceptanceAndRejectsChangedGeneration() async throws {
        let db = try store(), publication = try await committed(db)
        do { _ = try await db.prepareNativeResponse(payloadID: "capture1", objectID: "native-id", observedGeneration: "g1"); XCTFail("projection missing") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
        try await db.acknowledgeProjection(sequence: publication.projection.sequence, operationID: "op1")
        do { _ = try await db.prepareNativeResponse(payloadID: "capture1", objectID: "native-id", observedGeneration: "g2"); XCTFail("changed generation") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let result = try await db.prepareNativeResponse(payloadID: "capture1", objectID: "native-id", observedGeneration: "g1")
        XCTAssertEqual(result.operationID, "op1")
        let state = try await db.objectState("native-id"); XCTAssertEqual(state?.systemConfirmed, false)
        try await db.enqueue(.init(id: "new-edit", objectID: "native-id", generation: "g2", action: .uploadChange,
            parentID: "native-root", name: "file", expectedRemoteRevision: publication.projection.evidence.revision,
            contentSHA256: sha, captureID: "new.body"), requestAlias: "later-edit", expectedCurrentOperationID: "op1")
        do { _ = try await db.prepareNativeResponse(payloadID: "capture1", objectID: "native-id", observedGeneration: "g1"); XCTFail("stale native response") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
    }
    func testSchemaTwoUpgradeIsExplicitAndPreservesPendingWork() async throws {
        var db: SyncKernelStore? = try store()
        try await db?.enqueue(op(), requestAlias: "existing")
        db = nil
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "DROP INDEX object_version_live_parent; DROP TRIGGER provisional_retired_protected_capture; DROP TRIGGER provisional_retired_operation; DROP TRIGGER provisional_retired_native_change; DROP TRIGGER provisional_retired_payload_attach; DROP TRIGGER provisional_retired_payload_insert; DROP TRIGGER provisional_retired_baseline; DROP TABLE provisional_local_creations; DROP TABLE provisional_capture_retirements; DROP TABLE provisional_capture_slots; DROP TABLE provisional_presentations; DROP TABLE provisional_object_bindings; DROP TABLE provisional_identity_conflicts; DROP TABLE provisional_replay_conflicts; DROP TABLE provisional_reservations; DROP TABLE provisional_contexts; DROP TABLE discovery_imports; DROP TABLE discovery_resolutions; DROP TABLE discovery_inbox; DROP TABLE discovery_cursors; DROP TABLE native_identity_bindings; DROP TABLE legacy_obligation_objects; DROP TABLE legacy_obligation_paths; DROP TABLE legacy_obligations; DROP TABLE legacy_migration; DROP TABLE remote_publications; DROP TABLE remote_inbox; DROP TABLE remote_cursors; DROP TABLE native_changes; DROP TABLE object_receipts; DROP TABLE object_versions; DROP TABLE baseline_intents; DROP TABLE imported_baselines; DROP TABLE dispatch_schedule; DROP TABLE native_payloads; DROP TABLE publication_contexts; DROP TABLE adapter_identity; PRAGMA user_version=2;", nil, nil, nil), SQLITE_OK)
        try restoreLegacyOperationsSchema(raw)
        sqlite3_close(raw)
        XCTAssertThrowsError(try store(create: false))
        let migrated = try store(create: false, migrate: true), id = await migrated.ledgerID
        let state = try await migrated.operationState("op1"); XCTAssertEqual(state, "ready")
        let reopened = try store(create: false), sameID = await reopened.ledgerID
        XCTAssertEqual(id, sameID)
    }
    func testLaterBodyCannotBeAdmittedAsAnotherCreateAndObservationCannotAnswerNative() async throws {
        let db = try store(), publication = try await committed(db)
        try await db.retainNativePayload(payload("observation", origin: .localObservation))
        _ = try await db.admitNativeFile(op("op-observed", capture: "observation"), payloadID: "observation",
            context: context, expectedCurrentOperationID: "op1")
        try await db.acknowledgeProjection(sequence: publication.projection.sequence, operationID: "op1")
        do { _ = try await db.prepareNativeResponse(payloadID: "observation", objectID: "native-id", observedGeneration: "g1"); XCTFail("observation is not native request") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        try await db.retainNativePayload(payload("new"))
        let later = KernelOperation(id: "op-new", objectID: "native-id", generation: "g2", action: .uploadNew,
            parentID: "native-root", name: "file", contentSHA256: sha, captureID: "new.body")
        do { _ = try await db.admitNativeFile(later, payloadID: "new", context: context, expectedCurrentOperationID: "op1"); XCTFail("edit disguised as create") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let retained = try await db.nativePayload("new"); XCTAssertNotNil(retained)
        let noOperation = try await db.operation("op-new"); XCTAssertNil(noOperation)
    }
}
