import XCTest
import BinDriveCore
import BinDriveSyncKernel
@testable import BinDriveAuth

private actor ScheduledEndpoint: NASKernelTransport {
    var writable = false
    var creates = [String](), queries = [String]()
    var blockedRemoteStart: (@Sendable () -> Void)?
    func enable() { writable = true }
    func blockRemote(onStart: @escaping @Sendable () -> Void) { blockedRemoteStart = onStart }
    func counts() -> ([String], [String]) { (creates, queries) }
    func objectChanges(scope: String, client: String, after: Int64, limit: Int) async throws -> NASObjectChangePage {
        if let blockedRemoteStart {
            blockedRemoteStart()
            try await Task.sleep(for: .seconds(30))
        }
        throw KernelError.notReady
    }
    func health(scopeID: String, clientID: String, expectedServiceID: String) -> NASServiceHealth {
        .init(protocolVersion: 1, serviceID: expectedServiceID, scope: scopeID, writeEnabled: writable, capabilities: ["create-file", "create-directory", "operation-status", "versioned-content"])
    }
    func createDirectory(_ request: NASDirectoryRequest) throws -> NASDirectoryReceipt {
        creates.append(request.operation)
        if request.operation == "lost" { throw URLError(.networkConnectionLost) }
        return try JSONDecoder().decode(NASDirectoryReceipt.self, from: JSONSerialization.data(withJSONObject: [
            "operation": request.operation, "request_digest": try request.requestDigest(), "object_id": request.remoteObjectID,
            "revision": String(repeating: "a", count: 64), "kind": "directory", "device": 1, "inode": 2]))
    }
    func directoryStatus(_ request: NASDirectoryRequest) throws -> NASDirectoryReceipt {
        queries.append(request.operation); throw NASServiceError.unknown
    }
    func createFile(_ request: NASFileRequest, snapshot: NASFileSnapshot) throws -> NASFileReceipt { throw NASServiceError.retry }
    func fileStatus(_ request: NASFileRequest) throws -> NASFileReceipt { throw NASServiceError.unknown }
    func downloadFile(_ request: NASFileRequest, revision: String, to destination: URL) throws -> NASFileReceipt { throw NASServiceError.retry }
}

private actor LaneAttemptCounter {
    private var value = 0
    func next() -> Int { value += 1; return value }
}

final class NASKernelSessionTests: XCTestCase {
    func testTransientCancellationDoesNotPermanentlyStopLane() async throws {
        let supervisor = KernelLaneSupervisor()
        let attempts = LaneAttemptCounter()
        let recovered = expectation(description: "lane retried after temporary cancellation")
        recovered.assertForOverFulfill = false
        await supervisor.start(lanes: [{
            if await attempts.next() == 1 { throw CancellationError() }
            recovered.fulfill()
        }], interval: .milliseconds(10), failed: { _ in })
        await fulfillment(of: [recovered], timeout: 3)
        await supervisor.stop()
    }

    func testBlockedLaneDoesNotPreventIndependentLaneAndStopCancelsIt() async throws {
        let supervisor = KernelLaneSupervisor()
        let blockedStarted = expectation(description: "blocked lane started")
        let independentRan = expectation(description: "independent lane ran")
        let blockedCancelled = expectation(description: "blocked lane cancelled")
        await supervisor.start(lanes: [
            {
                blockedStarted.fulfill()
                do { try await Task.sleep(for: .seconds(30)) }
                catch { blockedCancelled.fulfill(); throw error }
            },
            { independentRan.fulfill() }
        ], interval: .seconds(60), failed: { _ in })
        await fulfillment(of: [blockedStarted, independentRan], timeout: 3)
        await supervisor.stop()
        await fulfillment(of: [blockedCancelled], timeout: 3)
    }

    func testLaneHealthNamesTheFailingLaneAndClearsOnRecovery() async throws {
        let supervisor = KernelLaneSupervisor()
        let attempts = LaneAttemptCounter()
        let named = expectation(description: "health names the failing lane")
        named.assertForOverFulfill = false
        let cleared = expectation(description: "health clears after recovery")
        cleared.assertForOverFulfill = false
        await supervisor.start(labeledLanes: [("dispatch", {
            if await attempts.next() == 1 { throw KernelError.conflict }
        })], interval: .milliseconds(10), failed: { _ in }, recovered: { _ in },
           health: { lanes in
               if lanes["dispatch"] == "本地与远端版本冲突" { named.fulfill() }
               if lanes.isEmpty { cleared.fulfill() }
           })
        await fulfillment(of: [named, cleared], timeout: 3)
        await supervisor.stop()
    }

    func testLaneThatKeepsFailingStaysReportedUntilItProgresses() async throws {
        let supervisor = KernelLaneSupervisor()
        let attempts = LaneAttemptCounter()
        let stillFailing = expectation(description: "lane still reported failing after many retries")
        stillFailing.assertForOverFulfill = false
        let recovered = expectation(description: "lane reported recovered once it progresses")
        recovered.assertForOverFulfill = false
        await supervisor.start(labeledLanes: [("discovery", {
            if await attempts.next() <= 5 { throw KernelError.notReady }
        })], interval: .milliseconds(10), failed: { _ in }, recovered: { _ in },
           health: { lanes in
               if lanes["discovery"] != nil { stillFailing.fulfill() }
               if lanes.isEmpty { recovered.fulfill() }
           })
        await fulfillment(of: [stillFailing, recovered], timeout: 3)
        await supervisor.stop()
    }

    func testReadOnlyDoesNotClaimAndLostReplyDoesNotBlockIndependentDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try SyncKernelStore(url: root.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let catalog = try MetadataStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
        let item = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true, isRoot: true,
            isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        try await catalog.beginRefresh(copyCurrentSnapshot: false); try await catalog.ingestIntoStaging([item])
        _ = try await catalog.commitRefresh(deltaLink: URL(string: "https://example.test/")!, rootID: "root")
        let fence = SyncWriterFence(directory: root)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        try await catalog.activateKernelCatalog(.init(scopeID: "scope", domainID: "domain", ledgerID: ledger.ledgerID), permit: permit)
        try await ledger.registerConfirmedParent(objectID: "root", revision: "verified-root")
        for id in ["lost", "independent"] {
            let op = KernelOperation(id: id, objectID: id, generation: "g1", action: .createDirectory, parentID: "root", name: id)
            try await ledger.admitDirectory(op, requestAlias: id, context: .init(relativePath: id, byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
        }
        let endpoint = ScheduledEndpoint()
        let profile = NASServicePairingProfile(schema: 1, scope: "scope", clientID: "client", serviceID: "service", host: "127.0.0.1",
            serverName: "fixture", port: 9443, serverCertificate: Data(), clientCertificateSHA256: "unused", expiresAt: "unused")
        let session = try NASKernelSession(ledger: ledger, catalog: catalog, permit: permit, client: endpoint,
            profile: profile, captures: root, mayRun: { true })
        do { try await session.drain(committed: { _ in }); XCTFail("write-disabled endpoint") } catch {}
        let initial = await endpoint.counts(); XCTAssertTrue(initial.0.isEmpty)
        let ready = try await ledger.operationState("lost"); XCTAssertEqual(ready, "ready")
        await endpoint.enable()
        do { try await session.drain(committed: { _ in }); XCTFail("lost reply") } catch {}
        let counts = await endpoint.counts(); XCTAssertEqual(counts.0, ["lost", "independent"]); XCTAssertTrue(counts.1.isEmpty)
        let uncertain = try await ledger.operationState("lost"); XCTAssertEqual(uncertain, "uncertain")
        let committed = try await ledger.operationState("independent"); XCTAssertEqual(committed, "committed")
        let projected = try await catalog.item(id: "independent"); XCTAssertEqual(projected?.id, "independent")
        try await session.drain(committed: { _ in })
        let replay = await endpoint.counts(); XCTAssertEqual(replay.0, counts.0); XCTAssertTrue(replay.1.isEmpty)
        let staleParent = KernelOperation(id: "moved-parent", objectID: "later", generation: "g1", action: .createDirectory, parentID: "root", name: "later")
        try await ledger.admitDirectory(staleParent, requestAlias: "stale", context: .init(relativePath: "wrong-parent/later", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
        do { try await session.drain(committed: { _ in }); XCTFail("changed parent context") } catch {}
        let held = try await ledger.operationState("moved-parent"); XCTAssertEqual(held, "conflict")
        let afterHold = await endpoint.counts(); XCTAssertEqual(afterHold.0, counts.0)
        await session.stop()

        // Exercise the actual session scheduler: a remote change request that
        // remains in flight must not stop an unrelated ready directory upload.
        let remoteStarted = expectation(description: "remote lane is blocked")
        remoteStarted.assertForOverFulfill = false
        let dispatched = expectation(description: "independent operation committed")
        dispatched.assertForOverFulfill = false
        await endpoint.blockRemote { remoteStarted.fulfill() }
        let independent = KernelOperation(id: "lane-independent", objectID: "lane-independent", generation: "g1",
            action: .createDirectory, parentID: "root", name: "lane-independent")
        try await ledger.admitDirectory(independent, requestAlias: "lane-independent",
            context: .init(relativePath: "lane-independent", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
        let live = try NASKernelSession(ledger: ledger, catalog: catalog, permit: permit, client: endpoint,
            profile: profile, captures: root, root: root, mayRun: { true })
        await live.start(committed: { item in if item.id == "lane-independent" { dispatched.fulfill() } }, failed: { _ in })
        await fulfillment(of: [remoteStarted, dispatched], timeout: 5)
        await live.stop()
        let independentlyCommitted = try await ledger.operationState("lane-independent")
        XCTAssertEqual(independentlyCommitted, "committed")
    }
}
