import XCTest
import SQLite3
@testable import BinDriveSyncKernel

/// Migration fixtures start with current data, then restore the older schema
/// before asserting that the production migrator preserves that data.
func restoreLegacyOperationsSchema(_ db: OpaquePointer?) throws {
    let operationTable = try XCTUnwrap(SyncKernelStore.schemaV1.split(separator: "\n")
        .first(where: { $0.contains("CREATE TABLE operations(") }))
    let sql = """
        PRAGMA foreign_keys=OFF;
        BEGIN IMMEDIATE;
        CREATE TEMP TABLE migration_operations AS SELECT * FROM operations;
        DROP TABLE operations;
        \(operationTable)
        INSERT INTO operations SELECT * FROM migration_operations;
        DROP TABLE migration_operations;
        CREATE INDEX operations_ready ON operations(state,sequence);
        CREATE INDEX operations_object_order ON operations(object_id,sequence,state);
        COMMIT;
        """
    XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
}

final class StoreTests: XCTestCase, @unchecked Sendable {
    var directory: URL!
    var url: URL { directory.appendingPathComponent("kernel.sqlite") }
    let contentHash = String(repeating: "a", count: 64)
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }
    func unwrap<T>(_ value: T?) throws -> T { try XCTUnwrap(value) }
    func store() throws -> SyncKernelStore { try .init(url: url, scopeID: "nas-scope", domainID: "same-fp-domain", create: true) }
    func reopen() throws -> SyncKernelStore { try .init(url: url, scopeID: "nas-scope", domainID: "same-fp-domain") }
    func operation(_ id: String = "op1", object: String = "fp1", generation: String = "g1", capture: String = "capture1") -> KernelOperation {
        .init(id: id, objectID: object, generation: generation, action: .uploadNew, parentID: "root", name: object,
              contentSHA256: contentHash, captureID: capture)
    }
    func receipt(_ lease: KernelLease, store: SyncKernelStore) async throws -> RemoteCommitEvidence {
        .init(operationID: lease.operation.id, requestDigest: try await store.requestDigest(lease.operation),
              remoteID: "nas-" + lease.operation.objectID, revision: "r-" + lease.operation.generation, contentSHA256: contentHash)
    }
    func assertError<T>(_ expected: KernelError, _ body: () async throws -> T) async {
        do { _ = try await body(); XCTFail("expected \(expected)") }
        catch { XCTAssertEqual(error as? KernelError, expected) }
    }

    func testScopeMismatchDoesNotResetExistingDatabase() async throws {
        let db = try store(); try await db.enqueue(operation(), requestAlias: "native1")
        XCTAssertThrowsError(try SyncKernelStore(url: url, scopeID: "other", domainID: "same-fp-domain"))
        let opened = try reopen(); let state = try await opened.operationState("op1")
        XCTAssertEqual(state, "ready")
    }
    func testCreationRefusesOverwriteAndSymlink() throws {
        _ = try store()
        XCTAssertThrowsError(try store())
        let link = directory.appendingPathComponent("link.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertThrowsError(try SyncKernelStore(url: link, scopeID: "nas-scope", domainID: "same-fp-domain"))
    }
    func testCrossConnectionOnlyOneLease() async throws {
        let first = try store(), second = try reopen()
        try await first.registerConfirmedParent(objectID: "root", revision: "root-r1")
        try await first.enqueue(operation(), requestAlias: "native1")
        async let a = first.claim(owner: "process1:start1")
        async let b = second.claim(owner: "process2:start2")
        let claims = try await [a, b].compactMap { $0 }
        XCTAssertEqual(claims.count, 1)
    }
    func testTwoIngressesCoalesceAndKeepBothCaptureReferences() async throws {
        let db = try store()
        let a = try await db.enqueue(operation(), requestAlias: "native1")
        let b = try await db.enqueue(operation("other-request", capture: "capture2"), requestAlias: "scan1")
        XCTAssertEqual(a, b)
        let captures = try await db.protectedCaptureCount(); XCTAssertEqual(captures, 2)
        await assertError(.conflict) { try await db.enqueue(self.operation("op2", generation: "g2"), requestAlias: "native1") }
    }
    func testMissingParentDoesNotOccupyWorker() async throws {
        let db = try store(); try await db.enqueue(operation(), requestAlias: "native1")
        let unavailable = try await db.claim(owner: "process:start"); XCTAssertNil(unavailable)
        try await db.registerConfirmedParent(objectID: "root", revision: "root-r1")
        let available = try await db.claim(owner: "process:start"); XCTAssertNotNil(available)
    }
    func testDelayedUnseenScanCannotReplaceNewerNativeGeneration() async throws {
        let db = try store()
        try await db.enqueue(operation(), requestAlias: "native1")
        try await db.enqueue(operation("op2", generation: "g2"), requestAlias: "native2", expectedCurrentOperationID: "op1")
        await assertError(.conflict) {
            try await db.enqueue(self.operation("delayed", generation: "old-scan"), requestAlias: "scan-old", expectedCurrentOperationID: "op1")
        }
        let state = try await db.objectState("fp1")
        XCTAssertEqual(state?.currentOperation, "op2")
        let missing = try await db.operationState("delayed"); XCTAssertNil(missing)
        let captures = try await db.protectedCaptureCount(); XCTAssertEqual(captures, 2)
    }
    func testCompetingNewGenerationsHaveOneAdmittedSuccessor() async throws {
        let first = try store(), second = try reopen()
        try await first.enqueue(operation(), requestAlias: "native1")
        async let a: String? = try? first.enqueue(operation("op2", generation: "g2"), requestAlias: "native2", expectedCurrentOperationID: "op1")
        async let b: String? = try? second.enqueue(operation("op3", generation: "g3"), requestAlias: "scan3", expectedCurrentOperationID: "op1")
        let admitted = await [a, b].compactMap { $0 }
        XCTAssertEqual(admitted.count, 1)
        let state = try await first.objectState("fp1")
        XCTAssertEqual(state?.currentOperation, admitted.first)
    }
    func testLostReplyRemainsUncertainAcrossRestartAndOtherObjectProgresses() async throws {
        let db = try store(); try await db.registerConfirmedParent(objectID: "root", revision: "root-r1")
        try await db.enqueue(operation(), requestAlias: "native1")
        let first = try unwrap(try await db.claim(owner: "process:start"))
        try await db.markSent(first); try await db.requestFailed(first)
        let reopened = try reopen()
        try await reopened.enqueue(operation("op2", object: "fp2"), requestAlias: "native2")
        let next = try await reopened.claim(owner: "process2:start")
        XCTAssertEqual(next?.operation.id, "op2")
        let recovery = try await reopened.claimUncertain(owner: "process2:start")
        XCTAssertEqual(recovery?.operation.id, "op1")
        await assertError(.staleLease) { try await reopened.markSent(try XCTUnwrap(recovery)) }
    }
    func testDeadOwnerRecoveryFencesLateReceipt() async throws {
        let db = try store(); try await db.registerConfirmedParent(objectID: "root", revision: "root-r1")
        try await db.enqueue(operation(), requestAlias: "native1")
        let old = try unwrap(try await db.claim(owner: "exited:start")); try await db.markSent(old)
        let evidence = try await receipt(old, store: db)
        try await db.recoverExitedOwner(VerifiedOwnerExit(owner: "exited:start"))
        await assertError(.staleLease) { try await db.confirmRemote(old, evidence: evidence) }
        let fresh = try unwrap(try await db.claimUncertain(owner: "new:start"))
        try await db.confirmRemote(fresh, evidence: evidence)
    }
    func testReceiptAndOutboxSurviveReopen() async throws {
        let db = try store(); try await db.registerConfirmedParent(objectID: "root", revision: "root-r1")
        try await db.enqueue(operation(), requestAlias: "native1")
        let lease = try unwrap(try await db.claim(owner: "process:start")); try await db.markSent(lease)
        try await db.confirmRemote(lease, evidence: receipt(lease, store: db))
        let reopened = try reopen(); let messages = try await reopened.pendingProjections()
        XCTAssertEqual(messages.count, 1)
        let state = try await reopened.objectState("fp1")
        XCTAssertEqual(state?.remoteConfirmed, true); XCTAssertEqual(state?.confirmationComplete, false)
        await assertError(.unverifiedReceipt) { try await reopened.acknowledgeNative(operationID: "op1", objectID: "fp1", generation: "g1", remoteRevision: "r-g1") }
        try await reopened.acknowledgeProjection(sequence: messages[0].sequence, operationID: "op1")
        try await reopened.acknowledgeNative(operationID: "op1", objectID: "fp1", generation: "g1", remoteRevision: "r-g1")
        let finished = try await reopened.objectState("fp1"); XCTAssertEqual(finished?.confirmationComplete, true)
    }
    func testOldAcknowledgementCannotConfirmNewEditOrReviveOldGeneration() async throws {
        let db = try store(); try await db.registerConfirmedParent(objectID: "root", revision: "root-r1")
        try await db.enqueue(operation(), requestAlias: "native1")
        let lease = try unwrap(try await db.claim(owner: "process:start")); try await db.markSent(lease)
        try await db.enqueue(operation("op2", generation: "g2"), requestAlias: "native2", expectedCurrentOperationID: "op1")
        let blocked = try await db.claim(owner: "other:start"); XCTAssertNil(blocked)
        try await db.confirmRemote(lease, evidence: receipt(lease, store: db))
        let message = try unwrap(try await db.pendingProjections().first)
        try await db.acknowledgeProjection(sequence: message.sequence, operationID: "op1")
        try await db.acknowledgeNative(operationID: "op1", objectID: "fp1", generation: "g1", remoteRevision: "r-g1")
        try await db.enqueue(operation(), requestAlias: "native1-replay")
        let state = try await db.objectState("fp1")
        XCTAssertEqual(state?.currentOperation, "op2"); XCTAssertEqual(state?.confirmationComplete, false)
        let next = try await db.claim(owner: "process:start"); XCTAssertEqual(next?.operation.id, "op2")
    }
    func testEpochRetirementPreservesBodiesAndRejectsUnknownRemoteResults() async throws {
        let db = try store(); try await db.registerConfirmedParent(objectID: "root", revision: "root-r1")
        try await db.enqueue(operation(), requestAlias: "native1")
        let lease = try unwrap(try await db.claim(owner: "process:start")); try await db.markSent(lease)
        try await db.requestFailed(lease)
        await assertError(.inFlight) { try await db.retireSchedulingEpoch() }
        let recovered = try unwrap(try await db.claimUncertain(owner: "process:start"))
        await assertError(.staleLease) { try await db.holdConflict(recovered, reason: "unproven rejection") }
        try await db.confirmRemote(recovered, evidence: receipt(recovered, store: db))
        try await db.enqueue(operation("op2", object: "fp2"), requestAlias: "native2")
        let epoch = try await db.retireSchedulingEpoch(); XCTAssertEqual(epoch, 2)
        let count = try await db.protectedCaptureCount(); XCTAssertEqual(count, 2)
        try await db.enqueue(operation(), requestAlias: "native1-replay")
        let state = try await db.operationState("op2"); XCTAssertEqual(state, "archived")
    }
    func testScanResumeIsIdempotentAndCannotMutatePriorEvidence() async throws {
        let db = try store(); try await db.beginScan(id: "scan1", sourceDigest: contentHash, expectedCount: 1)
        let input = ReconciliationInput(key: "item", local: nil, remote: nil)
        try await db.recordPlan(scanID: "scan1", input: input)
        let reopened = try reopen(); try await reopened.recordPlan(scanID: "scan1", input: input)
        try await reopened.finishScan(id: "scan1")
        var changed = input; changed.localAbsenceVerified = true
        await assertError(.conflict) { try await reopened.recordPlan(scanID: "scan1", input: changed) }
        let summary = try await reopened.planSummary(scanID: "scan1"); XCTAssertEqual(summary, ["review": 1])
    }

    func testFilterReclaimableCommittedCapturesEnforcesAllSafetyInvariants() async throws {
        let db = try store()
        try await db.registerConfirmedParent(objectID: "root", revision: "root-r1")
        // 1. Committed + receipt + delivered outbox -> reclaimable
        let opSafe = operation("op-safe", object: "obj-safe", generation: "g1", capture: "cap-safe")
        try await db.enqueue(opSafe, requestAlias: "req-safe")
        let leaseSafe = try unwrap(try await db.claim(owner: "w1", operationID: opSafe.id))
        try await db.markSent(leaseSafe)
        try await db.confirmRemote(leaseSafe, evidence: try await receipt(leaseSafe, store: db))
        let pendingSafe = try await db.pendingProjections()
        let outboxSafe = try unwrap(pendingSafe.first(where: { $0.operation.id == opSafe.id }))
        try await db.acknowledgeProjection(sequence: outboxSafe.sequence, operationID: opSafe.id)

        // 2. Committed + receipt, but outbox NOT yet delivered -> unsafe
        let opUndelivered = operation("op-undelivered", object: "obj-undelivered", generation: "g1", capture: "cap-undelivered")
        try await db.enqueue(opUndelivered, requestAlias: "req-undelivered")
        let leaseUndelivered = try unwrap(try await db.claim(owner: "w1", operationID: opUndelivered.id))
        try await db.markSent(leaseUndelivered)
        try await db.confirmRemote(leaseUndelivered, evidence: try await receipt(leaseUndelivered, store: db))

        // 3. Ready (not committed) -> unsafe
        let opReady = operation("op-ready", object: "obj-ready", generation: "g1", capture: "cap-ready")
        try await db.enqueue(opReady, requestAlias: "req-ready")

        // 4. Archived (uncommitted, retired epoch) -> unsafe (must preserve local body)
        let opArchived = operation("op-archived", object: "obj-archived", generation: "g1", capture: "cap-archived")
        try await db.enqueue(opArchived, requestAlias: "req-archived")
        _ = try await db.retireSchedulingEpoch()
        let archivedState = try await db.operationState(opArchived.id)
        XCTAssertEqual(archivedState, "archived")

        // 5. Committed + delivered, but also referenced by an unbound native_payload -> unsafe
        let opShared = operation("op-shared", object: "obj-shared", generation: "g1", capture: "cap-shared")
        try await db.enqueue(opShared, requestAlias: "req-shared")
        let leaseShared = try unwrap(try await db.claim(owner: "w1", operationID: opShared.id))
        try await db.markSent(leaseShared)
        try await db.confirmRemote(leaseShared, evidence: try await receipt(leaseShared, store: db))
        let pendingShared = try await db.pendingProjections()
        let outboxShared = try unwrap(pendingShared.first(where: { $0.operation.id == opShared.id }))
        try await db.acknowledgeProjection(sequence: outboxShared.sequence, operationID: opShared.id)
        try await db.retainNativePayload(KernelNativePayload(
            id: "unbound-payload", requestID: "req-unbound", captureID: "cap-shared",
            sha256: contentHash, md5: String(repeating: "b", count: 32), byteCount: 10
        ))

        let result = try await db.filterReclaimableCommittedCaptureIDs([
            "cap-safe", "cap-undelivered", "cap-ready", "cap-archived", "cap-shared", "cap-orphan", "../escape"
        ])
        XCTAssertEqual(result, Set(["cap-safe"]))
        let safeCheck = try await db.isCaptureSafeToReclaim("cap-safe")
        let unsafeCheck = try await db.isCaptureSafeToReclaim("cap-undelivered")
        let archivedCheck = try await db.isCaptureSafeToReclaim("cap-archived")
        XCTAssertTrue(safeCheck)
        XCTAssertFalse(unsafeCheck)
        XCTAssertFalse(archivedCheck)
    }
}
