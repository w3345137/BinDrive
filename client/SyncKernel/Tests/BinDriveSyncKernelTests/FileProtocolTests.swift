import XCTest
@testable import BinDriveSyncKernel

private actor FileEndpoint: NASFileTransport {
    var creates = 0, queries = 0
    var lose = false
    var invalid = false
    var saved: NASFileRequest?
    func configure(lose: Bool) { self.lose = lose }
    func invalidateReceipt() { invalid = true }
    func counts() -> [Int] { [creates, queries] }
    func receipt(_ r: NASFileRequest) throws -> NASFileReceipt {
        .init(operation: r.operation, requestDigest: try r.requestDigest(), objectID: r.remoteObjectID,
              revision: String(repeating: "a", count: 64), kind: "file", sha256: r.contentSHA256, device: 1, inode: 2, size: r.byteCount + (invalid ? 1 : 0))
    }
    func createFile(_ request: NASFileRequest, snapshot: NASFileSnapshot) throws -> NASFileReceipt {
        creates += 1; saved = request
        guard KernelEncoding.hash(try Data(contentsOf: snapshot.url)) == request.contentSHA256 else { throw KernelError.conflict }
        if lose { throw URLError(.networkConnectionLost) }
        return try receipt(request)
    }
    func fileStatus(_ request: NASFileRequest) throws -> NASFileReceipt {
        queries += 1
        guard saved == request else { throw KernelError.conflict }
        return try receipt(request)
    }
}

final class FileProtocolTests: XCTestCase, @unchecked Sendable {
    var root: URL!
    var body: URL { root.appendingPathComponent("capture") }
    let bodyHash = KernelEncoding.hash(Data("body".utf8))
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("body".utf8).write(to: body)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    func store(create: Bool = true) throws -> SyncKernelStore {
        try .init(url: root.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: create)
    }
    func op(name: String = "target", action: ReconciliationAction = .uploadNew) -> KernelOperation {
        .init(id: "op", objectID: "src", generation: "1", action: action, parentID: "logical-root", name: name,
              expectedRemoteRevision: action == .uploadChange ? "old" : nil, contentSHA256: bodyHash, captureID: "protected")
    }
    func lease(_ db: SyncKernelStore) async throws -> KernelLease {
        try await db.registerConfirmedParent(objectID: "logical-root", revision: "confirmed")
        try await db.enqueue(op(), requestAlias: "native-1")
        let lease = try await db.claim(owner: "process-1")
        return try XCTUnwrap(lease)
    }
    func testDownloadedContentRejectsWrongVersionCorruptionTruncationAndSymlink() throws {
        let request = try NASFileRequest(operation: op(), scope: "scope", clientID: "mac", remoteParentID: "root", byteCount: 4)
        let revision = String(repeating: "a", count: 64)
        let receipt = NASFileReceipt(operation: request.operation, requestDigest: try request.requestDigest(), objectID: request.remoteObjectID,
            revision: revision, kind: "file", sha256: bodyHash, device: 1, inode: 2, size: 4)
        try NASFileContentVerification.verify(body, request: request, receipt: receipt, revision: revision)
        XCTAssertThrowsError(try NASFileContentVerification.verify(body, request: request, receipt: receipt, revision: String(repeating: "b", count: 64)))
        try Data("else".utf8).write(to: body)
        XCTAssertThrowsError(try NASFileContentVerification.verify(body, request: request, receipt: receipt, revision: revision))
        try Data("bod".utf8).write(to: body)
        XCTAssertThrowsError(try NASFileContentVerification.verify(body, request: request, receipt: receipt, revision: revision))
        let link = root.appendingPathComponent("link"); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: body)
        XCTAssertThrowsError(try NASFileContentVerification.verify(link, request: request, receipt: receipt, revision: revision))
    }

    func testWirePreservesExistingGoFileFormatAndRejectsUpdate() throws {
        let request = try NASFileRequest(operation: op(name: "目录<&>\u{2028}é"), scope: "scope", clientID: "mac", remoteParentID: "root", byteCount: 4)
        let wire = String(decoding: try request.wireData(), as: UTF8.self)
        XCTAssertEqual(wire, "{\"scope\":\"scope\",\"client\":\"mac\",\"operation\":\"op\",\"parent\":\"root\",\"name\":\"目录\\u003c\\u0026\\u003e\\u2028é\",\"source_identity\":\"src\",\"generation\":\"1\",\"content_sha256\":\"\(bodyHash)\"}")
        XCTAssertThrowsError(try NASFileRequest(operation: op(action: .uploadChange), scope: "scope", clientID: "mac", remoteParentID: "root", byteCount: 4))
    }
    func testLostReplyReopensAndQueriesOriginalBindingWithoutUploadOrCapture() async throws {
        let db = try store(), lease = try await lease(db), transport = FileEndpoint()
        await transport.configure(lose: true)
        do {
            try await NASFileExecution.run(lease, store: db, clientID: "mac", remoteParentID: "remote-root", captureID: "protected", protectedBody: body, transport: transport, checkWriterFence: {})
            XCTFail("reply should be lost")
        } catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        // Recovery does not need to reopen/reupload the captured body.
        try FileManager.default.removeItem(at: body)
        let reopened = try store(create: false)
        let query = try await reopened.claimUncertain(owner: "process-2")
        try await NASFileExecution.recover(XCTUnwrap(query), store: reopened, transport: transport)
        let counts = await transport.counts(); XCTAssertEqual(counts, [1,1])
        let state = try await reopened.objectState("src")
        XCTAssertEqual(state?.remoteConfirmed, true); XCTAssertEqual(state?.systemConfirmed, false)
        let projections = try await reopened.pendingProjections(); XCTAssertEqual(projections.count, 1)
    }
    func testBadCaptureAndWriterFenceNeverSend() async throws {
        let db = try store(), transport = FileEndpoint()
        var first = try await lease(db)
        try Data("changed".utf8).write(to: body)
        do {
            try await NASFileExecution.run(first, store: db, clientID: "mac", remoteParentID: "root", captureID: "protected", protectedBody: body, transport: transport, checkWriterFence: {})
            XCTFail("changed body")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        try Data("body".utf8).write(to: body)
        let second = try await db.claim(owner: "process-1"); first = try XCTUnwrap(second)
        do {
            try await NASFileExecution.run(first, store: db, clientID: "mac", remoteParentID: "root", captureID: "protected", protectedBody: body, transport: transport, checkWriterFence: { throw KernelError.inFlight })
            XCTFail("no writer")
        } catch { XCTAssertEqual(error as? KernelError, .inFlight) }
        let counts = await transport.counts(); XCTAssertEqual(counts, [0,0])
        let state = try await db.operationState("op"); XCTAssertEqual(state, "ready")
    }
    func testBindingRejectsChangedSizeClientOrParent() async throws {
        let db = try store(), lease = try await lease(db)
        _ = try await db.bindFileRequest(lease, clientID: "mac", remoteParentID: "root", byteCount: 4)
        for (client, parent, size) in [("other", "root", Int64(4)), ("mac", "other", 4), ("mac", "root", 5)] {
            do { _ = try await db.bindFileRequest(lease, clientID: client, remoteParentID: parent, byteCount: size); XCTFail("rebound") }
            catch { XCTAssertEqual(error as? KernelError, .conflict) }
        }
    }
    func testMismatchedReceiptLeavesFileUncertainWithoutProjection() async throws {
        let db = try store(), first = try await lease(db), transport = FileEndpoint()
        await transport.invalidateReceipt()
        do {
            try await NASFileExecution.run(first, store: db, clientID: "mac", remoteParentID: "root", captureID: "protected", protectedBody: body, transport: transport, checkWriterFence: {})
            XCTFail("invalid receipt")
        } catch { XCTAssertEqual(error as? KernelError, .unverifiedReceipt) }
        let state = try await db.operationState("op"); XCTAssertEqual(state, "uncertain")
        let projections = try await db.pendingProjections(); XCTAssertTrue(projections.isEmpty)
    }
    func testReceiptCannotUseEqualityOnlyOrWrongRequestIdentityOrSize() throws {
        let request = try NASFileRequest(operation: op(), scope: "scope", clientID: "mac", remoteParentID: "root", byteCount: 4)
        var receipt: [String: Any] = ["operation": "op", "request_digest": try request.requestDigest(), "object_id": request.remoteObjectID,
            "revision": String(repeating: "a", count: 64), "kind": "file", "sha256": bodyHash, "device": 1, "inode": 2, "size": 4]
        func decode(_ value: [String: Any]) throws -> NASFileReceipt { try JSONDecoder().decode(NASFileReceipt.self, from: JSONSerialization.data(withJSONObject: value)) }
        try decode(receipt).validate(for: request)
        for (key, wrong) in [("operation", "other"), ("request_digest", String(repeating: "b", count: 64)), ("object_id", "other"), ("kind", "directory"), ("sha256", String(repeating: "c", count: 64))] {
            var changed = receipt; changed[key] = wrong
            XCTAssertThrowsError(try decode(changed).validate(for: request))
        }
        receipt["size"] = 5; XCTAssertThrowsError(try decode(receipt).validate(for: request))
        XCTAssertThrowsError(try decode(["operation": "op", "sha256": bodyHash, "size": 4]))
    }
    func testSnapshotPinsBytesAndRejectsSymlink() throws {
        var snapshot: NASFileSnapshot? = try .init(protectedBody: body, expectedSHA256: bodyHash)
        let copy = try XCTUnwrap(snapshot?.url)
        try Data("replacement".utf8).write(to: body)
        XCTAssertEqual(try Data(contentsOf: copy), Data("body".utf8))
        snapshot = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: body)
        XCTAssertThrowsError(try NASFileSnapshot(protectedBody: link, expectedSHA256: bodyHash))
    }
}
