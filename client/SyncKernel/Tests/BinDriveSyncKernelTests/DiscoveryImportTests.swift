import XCTest
import CryptoKit
import SQLite3
@testable import BinDriveSyncKernel

final class DiscoveryImportTests: XCTestCase, @unchecked Sendable {
    func testRemoteAdditionIntentAndProjectionSurviveRestartWithoutNativeAcknowledgement() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let rootURL = dir.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("namespace.sqlite"), indexURL = dir.appendingPathComponent("index.sqlite")
        FileManager.default.createFile(atPath: source.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(source.path, &raw), SQLITE_OK)
        let connection = try XCTUnwrap(raw)
        let sql = #"""
        CREATE TABLE identity(slot INTEGER,epoch TEXT,scope TEXT); INSERT INTO identity VALUES(1,'epoch','scope');
        CREATE TABLE namespace(native_id TEXT,path TEXT,kind TEXT,observation TEXT);
        INSERT INTO namespace VALUES('root','','directory','{"device":1,"inode":1}');
        INSERT INTO namespace VALUES('old','old','file','{"device":1,"inode":2}');
        """#
        XCTAssertEqual(sqlite3_exec(connection, sql, nil, nil, nil), SQLITE_OK); sqlite3_close(connection)
        let sourceSHA = SHA256.hash(data: try Data(contentsOf: source)).map { String(format: "%02x", $0) }.joined()
        try PreparedNamespaceIdentityIndex.build(source: source, destination: indexURL, sourceSHA256: sourceSHA, scope: "scope", epoch: "epoch")
        let index = try PreparedNamespaceIdentityIndex(url: indexURL, sourceSHA256: sourceSHA, scope: "scope", epoch: "epoch")
        let local = LocalInventory.inspect(root: rootURL, relativePath: "new")
        let rootIdentity = try XCTUnwrap(local.rootIdentity)
        let dbURL = dir.appendingPathComponent("kernel.sqlite")
        let store = try SyncKernelStore(url: dbURL, scopeID: "scope", domainID: "domain", create: true)
        let base = KernelNamespaceBaselineProof(epoch: "epoch", sourceSHA256: sourceSHA, versionHint: "root-hint")
        let localRoot = KernelBaselineObservation(domainID: "domain", rootIdentity: rootIdentity, parentID: nil,
            local: .init(objectID: "root", path: "", kind: .directory, presence: .materialized, generation: rootIdentity), namespaceBase: base)
        let rootObservation = NASObjectObservation(path: "", kind: "directory", device: 1, inode: 1, size: 0, mtime_ns: 1, ctime_ns: 2, sha256: "", md5: "")
        let rootRequest = NASBaselineImport(scope: "scope", client: "mac", decision: "root", nativeID: "root", parent: "",
            localGeneration: rootIdentity, localPresence: "materialized", localSHA256: "", evidenceDigest: try localRoot.evidenceDigest(), expected: rootObservation)
        let rootReceipt = NASBaselineReceipt(decision: "root", request_digest: try rootRequest.requestDigest(),
            object: .init(id: rootRequest.remoteID, client: "mac", native_id: "root", parent: "", revision: try rootRequest.requestDigest(), observation: rootObservation, deleted: false))
        try await store.prepareBaselineImport(.init(observation: localRoot, request: rootRequest))
        try await store.importBaseline(.init(observation: localRoot, request: rootRequest, receipt: rootReceipt))
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 10, sourceDigest: String(repeating: "f", count: 64))
        let entry = NASInventoryEntry(name: "new", kind: "file", device: 1, inode: 3, size: 3, mtime_ns: 3, ctime_ns: 4, links: 1)
        let event = NASDirectoryDiscoveryEvent(sequence: 11, directory: "", name: "new", kind: "appeared", before: nil, after: entry)
        try await store.receiveDiscoveryChanges(.init(after: 10, next: 11, events: [event]), clientID: "mac", limit: 1)
        let remote = NASObjectObservation(path: "new", kind: "file", device: 1, inode: 3, size: 3, mtime_ns: 3, ctime_ns: 4,
            sha256: String(repeating: "a", count: 64), md5: String(repeating: "b", count: 32), physical_id: String(repeating: "c", count: 64))
        let evidence = KernelDiscoveryImportEvidence(domainID: "domain", rootIdentity: rootIdentity, parentID: "root", parentLocalIdentity: rootIdentity,
            namespaceSHA256: sourceSHA, namespaceEpoch: "epoch", path: "new", eventSequence: 11)
        let request = NASBaselineImport(scope: "scope", client: "mac", decision: "new-import", nativeID: "new-id", parent: rootReceipt.object.id,
            localGeneration: "absence:" + (try evidence.digest()), localPresence: "absent", localSHA256: "", evidenceDigest: try evidence.digest(), expected: remote)
        let intent = KernelDiscoveryImportIntent(evidence: evidence, request: request)
        let replaced = NASObjectObservation(path: "new", kind: "file", device: 1, inode: 9, size: 3, mtime_ns: 3, ctime_ns: 4,
            sha256: remote.sha256, md5: remote.md5, physical_id: remote.physical_id)
        let changedRequest = NASBaselineImport(scope: "scope", client: "mac", decision: "new-import", nativeID: "new-id", parent: rootReceipt.object.id,
            localGeneration: "absence:" + (try evidence.digest()), localPresence: "absent", localSHA256: "", evidenceDigest: try evidence.digest(), expected: replaced)
        do { try await store.prepareDiscoveryImport(.init(evidence: evidence, request: changedRequest), local: local, index: index); XCTFail("replaced event assigned identity") } catch {}
        try await store.prepareDiscoveryImport(intent, local: local, index: index)
        let reopened = try SyncKernelStore(url: dbURL, scopeID: "scope", domainID: "domain")
        let retained = try await reopened.discoveryImport(clientID: "mac", sequence: 11)
        XCTAssertEqual(retained, intent)
        let waiting = try await reopened.pendingDiscoveryImports(clientID: "mac")
        XCTAssertEqual(waiting, [intent])
        // A durable remote-discovery intent owns its destination before its
        // NAS receipt arrives. An independent local creation must not race it.
        let collidingCreate = KernelOperation(id: "local-create", objectID: "local-id", generation: "g1",
            action: .uploadNew, parentID: "root", name: "new", contentSHA256: remote.sha256, captureID: "capture")
        do {
            try await reopened.requireObjectNamespaceOrder(collidingCreate, source: nil, destination: "new")
            XCTFail("local creation crossed a pending remote-discovery reservation")
        } catch let error as KernelError { XCTAssertEqual(error, .inFlight) }
        do {
            try await reopened.requireObjectNamespaceOrder(collidingCreate, source: nil, destination: "new/child")
            XCTFail("child creation crossed a pending remote-discovery reservation")
        } catch let error as KernelError { XCTAssertEqual(error, .inFlight) }
        try await reopened.requireObjectNamespaceOrder(collidingCreate, source: nil, destination: "unrelated")
        let directoryCreate = KernelOperation(id: "local-directory", objectID: "local-directory", generation: "g1",
            action: .createDirectory, parentID: "root", name: "new")
        do {
            _ = try await reopened.admitObjectMutation(directoryCreate, clientID: "mac", requestAlias: "local-directory",
                context: .init(relativePath: "new", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
            XCTFail("same-path local mutation bypassed pending discovery")
        } catch let error as KernelError { XCTAssertEqual(error, .inFlight) }
        let unexpectedOperation = try await reopened.operation("local-directory")
        XCTAssertNil(unexpectedOperation)
        let undispatched = try await reopened.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertTrue(undispatched.isEmpty)
        let receipt = NASBaselineReceipt(decision: request.decision, request_digest: try request.requestDigest(),
            object: .init(id: request.remoteID, client: "mac", native_id: "new-id", parent: request.parent,
                          revision: try request.requestDigest(), observation: remote, deleted: false))
        try Data("local collision".utf8).write(to: rootURL.appendingPathComponent("new"))
        let collision = LocalInventory.inspect(root: rootURL, relativePath: "new")
        do { _ = try await reopened.confirmDiscoveryImport(intent, receipt: receipt, local: collision, parentLocalIdentity: rootIdentity, currentRemote: remote); XCTFail("local data overwritten") } catch {}
        let pending = try await reopened.pendingProjections(); XCTAssertTrue(pending.isEmpty)
        try FileManager.default.removeItem(at: rootURL.appendingPathComponent("new"))
        let absent = LocalInventory.inspect(root: rootURL, relativePath: "new")
        let operation = try await reopened.confirmDiscoveryImport(intent, receipt: receipt, local: absent, parentLocalIdentity: rootIdentity, currentRemote: remote)
        let again = try await reopened.confirmDiscoveryImport(intent, receipt: receipt, local: absent, parentLocalIdentity: rootIdentity, currentRemote: remote)
        XCTAssertEqual(operation, again)
        let publications = try await reopened.pendingProjections()
        XCTAssertEqual(publications.count, 1); XCTAssertEqual(publications.first?.operation.action, .publishPlaceholder)
        let state = try await reopened.objectState("new-id")
        XCTAssertTrue(state!.pendingProjection); XCTAssertFalse(state!.systemConfirmed)
        let publication = try await reopened.discoveryPublication(operationID: operation)
        XCTAssertEqual(publication?.receipt, receipt)
        let noWaiting = try await reopened.pendingDiscoveryImports(clientID: "mac")
        XCTAssertTrue(noWaiting.isEmpty)
        let sender = try await reopened.claim(owner: "sender"); XCTAssertNil(sender)
        // The path remains reserved through catalog publication. Once the
        // outbox is delivered, the confirmed version itself owns the path.
        do {
            try await reopened.requireObjectNamespaceOrder(collidingCreate, source: nil, destination: "new")
            XCTFail("unpublished discovery lost its path reservation")
        } catch let error as KernelError { XCTAssertEqual(error, .inFlight) }
        do {
            _ = try await reopened.admitObjectMutation(directoryCreate, clientID: "mac", requestAlias: "local-directory",
                context: .init(relativePath: "new", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
            XCTFail("creation crossed an unpublished discovery")
        } catch let error as KernelError { XCTAssertEqual(error, .conflict) }
        let sequence = try XCTUnwrap(publications.first?.sequence)
        try await reopened.acknowledgeProjection(sequence: sequence, operationID: operation)
        do {
            _ = try await reopened.admitObjectMutation(directoryCreate, clientID: "mac", requestAlias: "local-directory",
                context: .init(relativePath: "new", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
            XCTFail("creation crossed a confirmed live path")
        } catch let error as KernelError { XCTAssertEqual(error, .conflict) }
    }
}
