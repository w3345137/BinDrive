import XCTest
import SQLite3
@testable import BinDriveSyncKernel

private actor DirectoryEndpoint: NASDirectoryTransport {
    var createCalls = 0, statusCalls = 0
    var loseReply = false, invalidReply = false
    var saved: NASDirectoryRequest?
    func configure(lose: Bool = false, invalid: Bool = false) { loseReply = lose; invalidReply = invalid }
    func counts() -> [Int] { [createCalls, statusCalls] }
    func receipt(_ r: NASDirectoryRequest) throws -> NASDirectoryReceipt {
        .init(operation: r.operation, requestDigest: try r.requestDigest(), objectID: r.remoteObjectID,
              revision: String(repeating: "a", count: 64), kind: invalidReply ? "file" : "directory", device: 1, inode: 2)
    }
    func createDirectory(_ request: NASDirectoryRequest) throws -> NASDirectoryReceipt {
        createCalls += 1; saved = request
        if loseReply { throw URLError(.networkConnectionLost) }
        return try receipt(request)
    }
    func directoryStatus(_ request: NASDirectoryRequest) throws -> NASDirectoryReceipt {
        statusCalls += 1
        guard saved == request else { throw KernelError.conflict }
        return try receipt(request)
    }
}

final class DirectoryProtocolTests: XCTestCase, @unchecked Sendable {
    var root: URL!
    var url: URL { root.appendingPathComponent("kernel.sqlite") }
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    func store(create: Bool = true, migrate: Bool = false) throws -> SyncKernelStore {
        try .init(url: url, scopeID: "scope", domainID: "existing-domain", create: create, migrateV1: migrate)
    }
    func op(name: String = "folder") -> KernelOperation {
        .init(id: "dir1", objectID: "fp-folder", generation: "g1", action: .createDirectory, parentID: "fp-root", name: name)
    }
    func lease(_ db: SyncKernelStore) async throws -> KernelLease {
        try await db.registerConfirmedParent(objectID: "fp-root", revision: "root-r1")
        try await db.enqueue(op(), requestAlias: "native-dir1")
        let value = try await db.claim(owner: "instance1")
        return try XCTUnwrap(value)
    }
    func testDirectoryWireDigestMatchesGoAndPreservesUnicodeName() throws {
        let request = try NASDirectoryRequest(operation: op(name: "目录<&>\u{2028}é"), scope: "scope", clientID: "mac", remoteParentID: "root")
        XCTAssertEqual(try request.requestDigest(), "d28f2e945c64ea38bdfa7facc4796fd5e6515ae664c6980f4b053d5870bdfbd9")
        XCTAssertEqual(request.remoteObjectID, "object-1e53b0caff0d577ffa8c31fb3240abdaa1832af51511fe0948bc4e83fbb48417")
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: request.wireData()) as? [String: String])
        XCTAssertEqual(wire["name"], "目录<&>\u{2028}é"); XCTAssertEqual(wire["kind"], "directory")
    }
    func testLostReplyUsesPersistedBindingAfterReopenThenUnblocksChild() async throws {
        let db = try store(), first = try await lease(db), transport = DirectoryEndpoint()
        await transport.configure(lose: true)
        do {
            try await NASDirectoryExecution.run(first, store: db, clientID: "mac", remoteParentID: "remote-root", transport: transport, checkWriterFence: {})
            XCTFail("lost reply")
        } catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        let reopened = try store(create: false)
        let state = try await reopened.operationState("dir1"); XCTAssertEqual(state, "uncertain")
        try await reopened.enqueue(.init(id: "file1", objectID: "fp-file", generation: "g1", action: .uploadNew,
            parentID: "fp-folder", name: "file", contentSHA256: String(repeating: "b", count: 64), captureID: "protected1"), requestAlias: "scan-file1")
        let blocked = try await reopened.claim(owner: "instance2"); XCTAssertNil(blocked)
        let query = try await reopened.claimUncertain(owner: "instance2")
        try await NASDirectoryExecution.recover(XCTUnwrap(query), store: reopened, transport: transport)
        let ready = try await reopened.claim(owner: "instance2"); XCTAssertEqual(ready?.operation.id, "file1")
        let counts = await transport.counts(); XCTAssertEqual(counts, [1,1])
        let object = try await reopened.objectState("fp-folder")
        XCTAssertEqual(object?.remoteConfirmed, true); XCTAssertEqual(object?.systemConfirmed, false)
    }
    func testWriterFenceFailureMakesNoNetworkRequest() async throws {
        let db = try store(), first = try await lease(db), transport = DirectoryEndpoint()
        do {
            try await NASDirectoryExecution.run(first, store: db, clientID: "mac", remoteParentID: "root", transport: transport,
                checkWriterFence: { throw KernelError.inFlight })
            XCTFail("missing writer fence")
        } catch { XCTAssertEqual(error as? KernelError, .inFlight) }
        let counts = await transport.counts(); XCTAssertEqual(counts, [0,0])
        let state = try await db.operationState("dir1"); XCTAssertEqual(state, "ready")
    }
    func testChangedClientOrParentCannotRebindLeasedOperation() async throws {
        let db = try store(), first = try await lease(db)
        _ = try await db.bindDirectoryRequest(first, clientID: "mac", remoteParentID: "root")
        for (client, parent) in [("other", "root"), ("mac", "other-root")] {
            do { _ = try await db.bindDirectoryRequest(first, clientID: client, remoteParentID: parent); XCTFail("rebound") }
            catch { XCTAssertEqual(error as? KernelError, .conflict) }
        }
    }
    func testMismatchedReceiptRemainsUncertainAndDoesNotPublishParent() async throws {
        let db = try store(), first = try await lease(db), transport = DirectoryEndpoint()
        await transport.configure(invalid: true)
        do {
            try await NASDirectoryExecution.run(first, store: db, clientID: "mac", remoteParentID: "root", transport: transport, checkWriterFence: {})
            XCTFail("invalid receipt")
        } catch { XCTAssertEqual(error as? KernelError, .unverifiedReceipt) }
        let state = try await db.operationState("dir1"); XCTAssertEqual(state, "uncertain")
        let messages = try await db.pendingProjections(); XCTAssertTrue(messages.isEmpty)
    }
    func testExplicitV1MigrationPreservesOperationAndRejectsImplicitUpgrade() async throws {
        var db: SyncKernelStore? = try store()
        try await db?.enqueue(op(), requestAlias: "native1")
        db = nil
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "DROP INDEX object_version_live_parent; DROP TRIGGER provisional_retired_protected_capture; DROP TRIGGER provisional_retired_operation; DROP TRIGGER provisional_retired_native_change; DROP TRIGGER provisional_retired_payload_attach; DROP TRIGGER provisional_retired_payload_insert; DROP TRIGGER provisional_retired_baseline; DROP TABLE provisional_local_creations; DROP TABLE provisional_capture_retirements; DROP TABLE provisional_capture_slots; DROP TABLE provisional_presentations; DROP TABLE provisional_object_bindings; DROP TABLE provisional_identity_conflicts; DROP TABLE provisional_replay_conflicts; DROP TABLE provisional_reservations; DROP TABLE provisional_contexts; DROP TABLE discovery_imports; DROP TABLE discovery_resolutions; DROP TABLE discovery_inbox; DROP TABLE discovery_cursors; DROP TABLE native_identity_bindings; DROP TABLE legacy_obligation_objects; DROP TABLE legacy_obligation_paths; DROP TABLE legacy_obligations; DROP TABLE legacy_migration; DROP TABLE remote_publications; DROP TABLE remote_inbox; DROP TABLE remote_cursors; DROP TABLE native_changes; DROP TABLE object_receipts; DROP TABLE object_versions; DROP TABLE baseline_intents; DROP TABLE imported_baselines; DROP TABLE dispatch_schedule; DROP TABLE native_payloads; DROP TABLE publication_contexts; DROP TABLE adapter_identity; DROP TABLE transport_bindings; PRAGMA user_version=1;", nil, nil, nil), SQLITE_OK)
        try restoreLegacyOperationsSchema(raw)
        sqlite3_close(raw)
        XCTAssertThrowsError(try store(create: false))
        let upgraded = try store(create: false, migrate: true)
        let state = try await upgraded.operationState("dir1"); XCTAssertEqual(state, "ready")
        let opened = try store(create: false)
        let object = try await opened.objectState("fp-folder"); XCTAssertEqual(object?.currentOperation, "dir1")
    }
}
