import XCTest
import SQLite3
@testable import BinDriveCore

final class KernelCatalogProjectionTests: XCTestCase {
    var root: URL!
    let owner = KernelCatalogOwner(scopeID: "scope", domainID: "domain", ledgerID: UUID().uuidString)
    var url: URL { root.appendingPathComponent("catalog.sqlite") }
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    func setup() async throws -> (MetadataStore, SyncWriterPermit) {
        let db = try MetadataStore(databaseURL: url)
        let record = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true, isRoot: true,
            isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        try await db.beginRefresh(copyCurrentSnapshot: false)
        try await db.ingestIntoStaging([record])
        _ = try await db.commitRefresh(deltaLink: URL(string: "https://example.test/initial")!, rootID: "root")
        let fence = SyncWriterFence(directory: root)
        let drained = try fence.transition(from: fence.state(), to: .quiescing)
        _ = try fence.transition(from: drained, to: .kernel)
        let permit = try fence.acquire(.kernel)
        try await db.activateKernelCatalog(owner, permit: permit)
        return (db, permit)
    }
    func testLegacyFactsPreserveBytesAndRejectLeaseAfterCutover() async throws {
        let store = try MetadataStore(databaseURL: url)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO metadata(key,value) VALUES('namespace-operation:held','original bytes'); INSERT INTO nas_operation_locks VALUES('opaque-lease','owner',42);", nil, nil, nil), SQLITE_OK)
        var generation = NASFileGenerationRecord(scopeID: "scope", relativePath: "pending", rootIdentity: "root", localIdentity: "native")
        generation.projectionPending = true
        try await store.saveFileGenerationRecord(generation)
        let facts = try await store.kernelCatalogLegacyFacts()
        XCTAssertEqual(facts.metadata.count, 2)
        XCTAssertEqual(facts.metadata["namespace-operation:held"], Data("original bytes".utf8))
        XCTAssertEqual(facts.locks, [.init(itemID: "opaque-lease", owner: "owner", ownerPID: 42)])
        let before = try await store.kernelCatalogLegacyFacts(); XCTAssertEqual(before, facts)
    }
    func testLegacyLeaseCannotMutateCatalogAfterKernelActivation() async throws {
        let (store, permit) = try await setup()
        defer { withExtendedLifetime(permit) {} }
        do { _ = try await store.withOperationLease(itemID: "late-legacy") { true }; XCTFail("late lease accepted") }
        catch { XCTAssertTrue(error is KernelCatalogError) }
        let facts = try await store.kernelCatalogLegacyFacts(); XCTAssertTrue(facts.locks.isEmpty)
    }
    func testQuarantinedHandoffIsAtomicPreservesHistoryAndReplaysAfterRestart() async throws {
        let store = try MetadataStore(databaseURL: url)
        var db: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO metadata(key,value) VALUES('namespace-operation:held','original'); INSERT INTO nas_operation_locks VALUES('opaque','old',42);", nil, nil, nil), SQLITE_OK)
        let facts = try await store.kernelCatalogLegacyFacts()
        let fence = SyncWriterFence(directory: root)
        let stopped = try fence.transition(from: fence.state(), to: .quiescing)
        _ = try fence.transition(from: stopped, to: .kernel)
        let permit = try fence.acquire(.kernel)
        let proof = try KernelCatalogHandoff(owner: owner, migrationID: "migration", backupManifestSHA256: String(repeating: "a", count: 64), obligationsSHA256: String(repeating: "b", count: 64), facts: facts, permit: permit)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE metadata SET value='new' WHERE key='namespace-operation:held';", nil, nil, nil), SQLITE_OK)
        do { try await store.activateQuarantinedKernelCatalog(proof, facts: facts, permit: permit); XCTFail("changed intention") } catch { }
        let absent = try await store.kernelCatalogOwner(); XCTAssertNil(absent)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE metadata SET value='original' WHERE key='namespace-operation:held';", nil, nil, nil), SQLITE_OK)
        try await store.activateQuarantinedKernelCatalog(proof, facts: facts, permit: permit)
        let reopened = try MetadataStore(databaseURL: url)
        try await reopened.activateQuarantinedKernelCatalog(proof, facts: facts, permit: permit)
        let retained = try await reopened.kernelCatalogLegacyFacts(); XCTAssertEqual(retained, facts)
        let installed = try await reopened.kernelCatalogOwner(); XCTAssertEqual(installed, owner)
        let other = try KernelCatalogHandoff(owner: owner, migrationID: "different", backupManifestSHA256: String(repeating: "a", count: 64), obligationsSHA256: String(repeating: "b", count: 64), facts: facts, permit: permit)
        do { try await reopened.activateQuarantinedKernelCatalog(other, facts: facts, permit: permit); XCTFail("replaced handoff") } catch { }
    }
    func pair(sequence: Int64 = 1, id: String = "published-id", remoteID: String = "remote-id",
              path: String = "file", owner: KernelCatalogOwner? = nil) -> (RemoteDriveItem, KernelCatalogProjection) {
        let revision = String(repeating: sequence == 1 ? "a" : "b", count: 64)
        let md5 = String(repeating: "c", count: 32)
        return (.init(id: id, parentID: "root", name: "file", relativePath: path, isFolder: false, isRoot: false,
            isDeleted: false, size: 4, modifiedAt: nil, eTag: revision, cTag: revision, quickXorHash: nil, contentFingerprint: md5),
            .init(owner: owner ?? self.owner, sequence: sequence, operationID: "op-\(sequence)", generation: "g-\(sequence)",
                publishedID: id, parentID: "root", remoteID: remoteID, revision: revision, relativePath: path,
                sha256: String(repeating: "d", count: 64), md5: md5, byteCount: 4, isFolder: false))
    }
    func testProjectionReplaysAfterReopenWithoutChangingPublishedIdentity() async throws {
        let (db, permit) = try await setup(), (item, proof) = pair()
        let first = try await db.applyKernelCreation(item, projection: proof, permit: permit)
        let before = try await db.changeRevision()
        let reopened = try MetadataStore(databaseURL: url)
        let replay = try await reopened.applyKernelCreation(item, projection: proof, permit: permit)
        let after = try await reopened.changeRevision()
        XCTAssertEqual(first.id, "published-id"); XCTAssertEqual(replay, first); XCTAssertEqual(before, after)
        let saved = try await reopened.kernelCatalogProjection(itemID: first.id); XCTAssertEqual(saved, proof)
        let pending = try await reopened.needsNativeContentConfirmation(scopeID: "scope", item: replay)
        XCTAssertTrue(pending, "projection alone must not permit release")
        do {
            try await reopened.recordNativeContentResponse(itemID: replay.id, fact: .init(scopeID: "scope", sourceGeneration: proof.generation,
                md5: proof.md5!, remote: replay, contentsDeferred: false))
            XCTFail("legacy callback must not clear kernel native confirmation")
        } catch { XCTAssertTrue(error is KernelCatalogError) }
    }
    func testDeliveredResponseOnlyClearsExactCurrentProjection() async throws {
        let (db, permit) = try await setup(), (item, proof) = pair(), (newItem, newProof) = pair(sequence: 2)
        _ = try await db.applyKernelCreation(item, projection: proof, permit: permit)
        try await db.recordKernelContentResponse(projection: proof, permit: permit)
        let cleared = try await db.needsNativeContentConfirmation(scopeID: "scope", item: item); XCTAssertFalse(cleared)
        _ = try await db.applyKernelCreation(newItem, projection: newProof, permit: permit)
        do { try await db.recordKernelContentResponse(projection: proof, permit: permit); XCTFail("old callback cleared newer generation") }
        catch { XCTAssertTrue(error is KernelCatalogError) }
        let pending = try await db.needsNativeContentConfirmation(scopeID: "scope", item: newItem); XCTAssertTrue(pending)
    }

    func testLateProjectionCannotRegressNewerRevisionAndCannotRebindNASIdentity() async throws {
        let (db, permit) = try await setup(), (item, proof) = pair(), (newItem, newProof) = pair(sequence: 2)
        _ = try await db.applyKernelCreation(item, projection: proof, permit: permit)
        _ = try await db.applyKernelCreation(newItem, projection: newProof, permit: permit)
        let oldReplay = try await db.applyKernelCreation(item, projection: proof, permit: permit)
        XCTAssertEqual(oldReplay.eTag, newItem.eTag)
        let (wrongItem, wrongProof) = pair(sequence: 3, remoteID: "unrelated-remote")
        do { _ = try await db.applyKernelCreation(wrongItem, projection: wrongProof, permit: permit); XCTFail("remote identity rebound") }
        catch { XCTAssertTrue(error is KernelCatalogError) }
    }
    func testOldCatalogWritersAreRejectedAcrossConnections() async throws {
        let (_, permit) = try await setup(), (item, proof) = pair()
        let oldConnection = try MetadataStore(databaseURL: url)
        do { try await oldConnection.beginRefresh(copyCurrentSnapshot: false); XCTFail("old refresh") }
        catch { XCTAssertTrue(error is KernelCatalogError) }
        do { try await oldConnection.ingestIntoStaging([item]); XCTFail("old staging") }
        catch { XCTAssertTrue(error is KernelCatalogError) }
        do { try await oldConnection.applyRemoteCreation(item); XCTFail("old creation") }
        catch { XCTAssertTrue(error is KernelCatalogError) }
        do { _ = try await oldConnection.mergeRemoteChildrenForDiscovery([item], parentID: "root"); XCTFail("old discovery") }
        catch { XCTAssertTrue(error is KernelCatalogError) }
        do { try await oldConnection.applyRemoteDeletion(of: item); XCTFail("old deletion") }
        catch { XCTAssertTrue(error is KernelCatalogError) }
        _ = try await oldConnection.applyKernelCreation(item, projection: proof, permit: permit)
    }
    func testCollisionParentMismatchAndDifferentLedgerAreNotAdopted() async throws {
        let (db, permit) = try await setup(), (item, proof) = pair()
        _ = try await db.applyKernelCreation(item, projection: proof, permit: permit)
        let variants = [pair(id: "unrelated-native"), pair(sequence: 2, path: "missing/file"),
                        pair(sequence: 2, owner: .init(scopeID: "scope", domainID: "domain", ledgerID: UUID().uuidString))]
        for (candidate, evidence) in variants {
            do { _ = try await db.applyKernelCreation(candidate, projection: evidence, permit: permit); XCTFail("invalid adoption") }
            catch { XCTAssertTrue(error is KernelCatalogError) }
        }
        let current = try await db.item(id: item.id); XCTAssertEqual(current?.eTag, item.eTag)
    }
}
