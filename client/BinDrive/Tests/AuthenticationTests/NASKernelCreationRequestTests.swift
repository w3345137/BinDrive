import XCTest
import BinDriveCore
@testable import BinDriveSyncKernel
@testable import BinDriveAuth

final class NASKernelCreationRequestTests: XCTestCase {
    func testUnpublishedCreationUsesRequestIdentityAndSurvivesReplayWithoutNativeLookup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("kernel.sqlite")
        let ledger = try SyncKernelStore(url: ledgerURL, scopeID: "scope", domainID: "domain", create: true)
        let catalog = try MetadataStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
        var baselines = [KernelImportedBaseline](), rows = [RemoteDriveItem]()
        for (id, path) in [("root", ""), ("file", "old")] {
            let folder = path.isEmpty
            let observation = NASObjectObservation(path: path, kind: folder ? "directory" : "file", device: 1, inode: folder ? 1 : 2,
                size: folder ? 0 : 3, mtime_ns: 1, ctime_ns: 2, sha256: folder ? "" : String(repeating: "a", count: 64), md5: folder ? "" : String(repeating: "b", count: 32))
            let local = KernelBaselineObservation(domainID: "domain", rootIdentity: "root-inode", parentID: folder ? nil : "root",
                local: .init(objectID: id, path: path, kind: folder ? .directory : .file, presence: folder ? .materialized : .placeholder, generation: "g1"))
            let request = NASBaselineImport(scope: "scope", client: "client", decision: "import-" + id, nativeID: id, parent: baselines.first?.receipt.object.id ?? "",
                localGeneration: "g1", localPresence: folder ? "materialized" : "placeholder", localSHA256: "", evidenceDigest: try local.evidenceDigest(), expected: observation)
            let record = NASObjectRecord(id: request.remoteID, client: "client", native_id: id, parent: request.parent,
                revision: try request.requestDigest(), observation: observation, deleted: false)
            let baseline = KernelImportedBaseline(observation: local, request: request,
                receipt: .init(decision: request.decision, request_digest: try request.requestDigest(), object: record))
            try await ledger.prepareBaselineImport(.init(observation: local, request: request)); try await ledger.importBaseline(baseline); baselines.append(baseline)
            rows.append(.init(id: id, parentID: folder ? nil : "root", name: folder ? "NAS" : path, relativePath: path, isFolder: folder,
                isRoot: folder, isDeleted: false, size: observation.size, modifiedAt: nil, eTag: "legacy", cTag: "legacy", quickXorHash: nil))
        }
        try await catalog.beginRefresh(copyCurrentSnapshot: false); try await catalog.ingestIntoStaging(rows)
        _ = try await catalog.commitRefresh(deltaLink: URL(string: "https://example.test/")!, rootID: "root")
        let fence = SyncWriterFence(directory: root)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        try await catalog.activateKernelCatalog(.init(scopeID: "scope", domainID: "domain", ledgerID: ledger.ledgerID), permit: permit)
        for row in rows where row.isRoot { _ = try await NASKernelObjectAdapter.publishBaseline(nativeID: row.id, expected: row, ledger: ledger, catalog: catalog, permit: permit) }

        let obligation = KernelLegacyObligation(key: "held", source: "namespace-operation", reason: "pending", originalPayload: Data("original".utf8), objectIDs: ["held-id"], paths: ["held"])
        try await ledger.beginLegacyMigration(.init(id: "migration", scope: "scope", domain: "domain", rootIdentity: "root-inode", backupManifestSHA256: String(repeating: "a", count: 64), obligationsSHA256: try KernelLegacyObligation.collectionDigest([obligation]), count: 1))
        try await ledger.stageLegacyObligations([obligation], migrationID: "migration")
        try await ledger.sealLegacyMigration(migrationID: "migration")
        do { try await NASKernelNativeAdapter.preflightCreationRequest(requestID: "new-held", parentID: "root", name: "held", ledger: ledger, catalog: catalog); XCTFail("held path admitted") }
        catch { XCTAssertEqual(error as? KernelError, .inFlight) }
        do { try await NASKernelNativeAdapter.preflightCreationRequest(requestID: "file", parentID: "root", name: "elsewhere", ledger: ledger, catalog: catalog); XCTFail("old identity admitted") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        try await NASKernelNativeAdapter.preflightCreationRequest(requestID: "system-request", parentID: "root", name: "new-file", ledger: ledger, catalog: catalog)
        let absentIntent = try await NASKernelNativeAdapter.hasCreationIntent(requestID: "system-request", parentID: "root", name: "new-file", isFolder: false, ledger: ledger, catalog: catalog)
        XCTAssertFalse(absentIntent)
        let payload = KernelNativePayload(id: "capture1", requestID: "system-request", captureID: "capture1", sha256: String(repeating: "a", count: 64), md5: String(repeating: "b", count: 32), byteCount: 4)
        try await ledger.retainNativePayload(payload)
        let first = try await NASKernelNativeAdapter.admitCreationRequest(requestID: payload.requestID, parentID: "root", name: "new-file", isFolder: false, payload: payload, clientID: "client", ledger: ledger, catalog: catalog)
        XCTAssertNotEqual(first.objectID, payload.requestID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("new-file").path))
        let retry = KernelNativePayload(id: "capture2", requestID: payload.requestID, captureID: "capture2", sha256: payload.sha256, md5: payload.md5, byteCount: payload.byteCount)
        let reopened = try SyncKernelStore(url: ledgerURL, scopeID: "scope", domainID: "domain")
        try await reopened.retainNativePayload(retry)
        let replay = try await NASKernelNativeAdapter.admitCreationRequest(requestID: retry.requestID, parentID: "root", name: "new-file", isFolder: false, payload: retry, clientID: "client", ledger: reopened, catalog: catalog)
        XCTAssertEqual(first.id, replay.id); XCTAssertEqual(first.objectID, replay.objectID)
        let sameIntent = try await NASKernelNativeAdapter.hasCreationIntent(requestID: retry.requestID, parentID: "root", name: "new-file", isFolder: false, ledger: reopened, catalog: catalog)
        XCTAssertTrue(sameIntent)
        let otherRequest = try await NASKernelNativeAdapter.hasCreationIntent(requestID: "another-request", parentID: "root", name: "elsewhere", isFolder: false, ledger: reopened, catalog: catalog)
        XCTAssertFalse(otherRequest)
        do { _ = try await NASKernelNativeAdapter.hasCreationIntent(requestID: retry.requestID, parentID: "root", name: "new-file", isFolder: true, ledger: reopened, catalog: catalog); XCTFail("file intent rebound as directory") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        do { _ = try await NASKernelNativeAdapter.admitCreationRequest(requestID: "file", parentID: "root", name: "reimport", isFolder: true, payload: nil, clientID: "client", ledger: reopened, catalog: catalog); XCTFail("old published identity recreated") } catch { }
        do { _ = try await NASKernelNativeAdapter.admitCreationRequest(requestID: retry.requestID, parentID: "root", name: "different", isFolder: false, payload: retry, clientID: "client", ledger: reopened, catalog: catalog); XCTFail("request rebound") } catch { }
        let directory = try await NASKernelNativeAdapter.admitCreationRequest(requestID: "directory-request", parentID: "root", name: "new-directory", isFolder: true, payload: nil, clientID: "client", ledger: reopened, catalog: catalog)
        let repeated = try await NASKernelNativeAdapter.admitCreationRequest(requestID: "directory-request", parentID: "root", name: "new-directory", isFolder: true, payload: nil, clientID: "client", ledger: reopened, catalog: catalog)
        XCTAssertEqual(directory.id, repeated.id)
    }
}
