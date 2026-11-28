import XCTest
import SQLite3
@testable import BinDriveCore

final class PersistentInheritanceTests: XCTestCase {
    func testReimportNativeRequestOwnsOnlyOneCatalogItemAcrossRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("catalog.sqlite")
        let store = try MetadataStore(databaseURL: url)
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: "root", cTag: "root", quickXorHash: nil)
        func item(_ name: String) -> RemoteDriveItem {
            RemoteDriveItem(id: name, parentID: "root", name: name, relativePath: name, isFolder: false, isRoot: false, isDeleted: false, size: 32, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        }
        let first = item("first"), second = item("second"), legacy = item("legacy")
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, first, second, legacy])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-rebuild://test")!, rootID: "root")
        let context = RebuildCatalogContext(epoch: "epoch", sourceSHA256: String(repeating: "a", count: 64))
        try await store.prepareRebuildImport(context, items: [first, second, legacy].map { .init(id: $0.id, path: $0.relativePath) })
        let fence = SyncWriterFence(directory: directory)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel), owner = KernelCatalogOwner(scopeID: "scope", domainID: "domain", ledgerID: UUID().uuidString)
        try await store.activateKernelCatalog(owner, permit: permit)
        try await store.reserveRebuildNativeClaim(first, context: context, owner: owner, permit: permit, requestID: "request-1", rootIdentity: "root-inode", localIdentity: "inode-1")
        try await store.claimRebuildItem(first, context: context, owner: owner, permit: permit)
        let reopened = try MetadataStore(databaseURL: url)
        try await reopened.reserveRebuildNativeClaim(first, context: context, owner: owner, permit: permit, requestID: "request-1", rootIdentity: "root-inode", localIdentity: "inode-1")
        do { try await reopened.reserveRebuildNativeClaim(first, context: context, owner: owner, permit: permit, requestID: "request-2", rootIdentity: "root-inode", localIdentity: "inode-2"); XCTFail("different source reused an existing remote identity") } catch {}
        do { try await reopened.reserveRebuildNativeClaim(second, context: context, owner: owner, permit: permit, requestID: "request-1", rootIdentity: "root-inode", localIdentity: "inode-1"); XCTFail("one request claimed two remote identities") } catch {}
        do { try await reopened.reserveRebuildNativeClaim(first, context: context, owner: owner, permit: permit, requestID: "request-1", rootIdentity: "root-inode", localIdentity: "changed-inode"); XCTFail("replay changed the source") } catch {}
        try await reopened.claimRebuildItem(legacy, context: context, owner: owner, permit: permit)
        do { try await reopened.reserveRebuildNativeClaim(legacy, context: context, owner: owner, permit: permit, requestID: "unproven-legacy", rootIdentity: "root-inode", localIdentity: "inode-3"); XCTFail("legacy claim was silently adopted") } catch {}
        try await reopened.reserveRebuildNativeClaim(legacy, context: context, owner: owner, permit: permit, requestID: "verified-legacy", rootIdentity: "root-inode", localIdentity: "inode-3", verifiedLegacyAdoption: true)
        do { try await reopened.reserveRebuildNativeClaim(legacy, context: context, owner: owner, permit: permit, requestID: "different-legacy", rootIdentity: "root-inode", localIdentity: "inode-4", verifiedLegacyAdoption: true); XCTFail("proof must not replace a durable claim") } catch {}
        let hidden = try await reopened.unclaimedRebuildItemIDs([second.id]); XCTAssertEqual(hidden, [second.id])
    }
    func testRebuildVisibilitySurvivesRestartAndClaimsPublishMetadataWithoutContentAck() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:directory) }
        let url = directory.appendingPathComponent("catalog.sqlite")
        let store = try MetadataStore(databaseURL:url)
        let root = RemoteDriveItem(id:"root",parentID:nil,name:"root",relativePath:"",isFolder:true,isRoot:true,isDeleted:false,size:0,modifiedAt:nil,eTag:"root",cTag:"root",quickXorHash:nil)
        let cached = RemoteDriveItem(id:"cached",parentID:"root",name:"cached",relativePath:"cached",isFolder:false,isRoot:false,isDeleted:false,size:10,modifiedAt:nil,eTag:"metadata-only",cTag:"metadata-only",quickXorHash:nil)
        let remote = RemoteDriveItem(id:"remote",parentID:"root",name:"remote",relativePath:"remote",isFolder:false,isRoot:false,isDeleted:false,size:10,modifiedAt:nil,eTag:"remote",cTag:"remote",quickXorHash:nil)
        try await store.beginRefresh(copyCurrentSnapshot:false);try await store.ingestIntoStaging([root,cached,remote])
        _ = try await store.commitRefresh(deltaLink:URL(string:"bindrive-rebuild://test")!,rootID:"root")
        let context = RebuildCatalogContext(epoch:"epoch",sourceSHA256:String(repeating:"a",count:64))
        do { try await store.prepareRebuildImport(context,items:[.init(id:"missing",path:"missing")]);XCTFail("invalid prepared mapping") } catch {}
        let absent = try await store.rebuildCatalogContext();XCTAssertNil(absent)
        try await store.prepareRebuildImport(context,items:[.init(id:"cached",path:"cached")])
        let reopened = try MetadataStore(databaseURL:url)
        let before = try await reopened.unclaimedRebuildItemIDs(["cached","remote"])
        XCTAssertEqual(before,["cached"])
        let beforeClaim = try await reopened.isClaimedRebuildItem(id:"cached",epoch:"epoch",path:"cached")
        let missingClaim = try await reopened.isClaimedRebuildItem(id:"remote",epoch:"epoch",path:"remote")
        XCTAssertFalse(beforeClaim); XCTAssertFalse(missingClaim)
        let fence = SyncWriterFence(directory:directory)
        _ = try fence.transition(from:fence.transition(from:fence.state(),to:.quiescing),to:.kernel)
        let permit = try fence.acquire(.kernel)
        let owner = KernelCatalogOwner(scopeID:"scope",domainID:"domain",ledgerID:UUID().uuidString)
        try await reopened.activateKernelCatalog(owner,permit:permit)
        let revision = try await reopened.changeRevision()
        do { try await reopened.claimRebuildItem(cached,context:.init(epoch:"other",sourceSHA256:context.sourceSHA256),owner:owner,permit:permit);XCTFail("wrong epoch") } catch {}
        try await reopened.claimRebuildItem(cached,context:context,owner:owner,permit:permit)
        let claimed = try await reopened.isClaimedRebuildItem(id:"cached",epoch:"epoch",path:"cached")
        let wrongEpoch = try await reopened.isClaimedRebuildItem(id:"cached",epoch:"other",path:"cached")
        let wrongPath = try await reopened.isClaimedRebuildItem(id:"cached",epoch:"epoch",path:"other")
        XCTAssertTrue(claimed); XCTAssertFalse(wrongEpoch); XCTAssertFalse(wrongPath)
        let after = try await reopened.unclaimedRebuildItemIDs(["cached"])
        let next = try await reopened.changeRevision(), object = try await reopened.kernelObject(itemID:"cached")
        XCTAssertTrue(after.isEmpty);XCTAssertGreaterThan(next,revision);XCTAssertNil(object,"a metadata claim does not invent a content baseline")
        try await reopened.claimRebuildItem(cached,context:context,owner:owner,permit:permit)
        let replay = try await reopened.changeRevision();XCTAssertEqual(replay,next)
        let scanRevision = try await reopened.localObservationRevision()
        try await reopened.claimRebuildItem(cached,context:context,owner:owner,permit:permit,resident:true)
        _ = try await reopened.replaceLocalMaterializedSet(fileIDs:[],directoryIDs:[],observationRevision:scanRevision)
        let complete = try await reopened.locallyCompleteItemIDs(itemIDs:[cached.id])
        XCTAssertEqual(complete,[cached.id],"a pre-claim native scan cannot unpin the newly recognized local body")
        let keep = try await reopened.pendingKeepDownloadedActionIDs(), release = try await reopened.pendingReleaseSpaceActionIDs()
        XCTAssertTrue(keep.isEmpty);XCTAssertTrue(release.isEmpty)
    }

    func testRebuildRestoresRulesWithoutReplayingEvictionOrDownloadAndNewChildrenInherit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("metadata.sqlite")
        let store = try MetadataStore(databaseURL: url)
        func item(_ id: String, _ parent: String?, _ path: String, folder: Bool = false, policy: AvailabilityPolicy = .cloudOnly) -> RemoteDriveItem {
            .init(id: id, parentID: parent, name: id, relativePath: path, isFolder: folder, isRoot: parent == nil,
                  isDeleted: false, size: folder ? 0 : 10, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil, availabilityPolicy: policy)
        }
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([item("root",nil,"",folder:true),item("new-pinned","root","Pinned",folder:true,policy:.keepDownloaded),
            item("new-released","new-pinned","Pinned/Released",folder:true)])
        _ = try await store.commitRefresh(deltaLink: URL(string:"bindrive-rebuild://test")!, rootID:"root")
        try await store.restorePreparedAvailabilityRules([
            .init(remoteID:"new-pinned",expectedPath:"Pinned",policy:.keepDownloaded,recursive:true,updatedAt:1),
            .init(remoteID:"new-released",expectedPath:"Pinned/Released",policy:.cloudOnly,recursive:true,updatedAt:2)])
        let keep = try await store.pendingKeepDownloadedActionIDs(), release = try await store.pendingReleaseSpaceActionIDs()
        XCTAssertTrue(keep.isEmpty);XCTAssertTrue(release.isEmpty)
        let reopened = try MetadataStore(databaseURL:url)
        let pinned = try await reopened.applyNASCreation(item("child","new-pinned","Pinned/child"))
        let released = try await reopened.applyNASCreation(item("exception","new-released","Pinned/Released/child"))
        XCTAssertEqual(pinned.availabilityPolicy,.keepDownloaded)
        XCTAssertEqual(released.availabilityPolicy,.cloudOnly)
        do {
            try await reopened.restorePreparedAvailabilityRules([.init(remoteID:"new-pinned",expectedPath:"Wrong",policy:.cloudOnly,recursive:true,updatedAt:3)])
            XCTFail("active rules cannot be reset by preparation")
        } catch {}
    }

    func testCorrectedFolderParentRefreshesCachedDescendantPolicies() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        func item(_ id: String, _ parent: String?, _ path: String, folder: Bool = false) -> RemoteDriveItem {
            RemoteDriveItem(id: id, parentID: parent, name: id, relativePath: path,
                isFolder: folder, isRoot: parent == nil, isDeleted: false, size: folder ? 0 : 10,
                modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil)
        }
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([
            item("root", nil, "", folder: true), item("pinned", "root", "Pinned", folder: true),
            // Discovery repairs a stale parent link while retaining the path's
            // published identity; its already-cached children must inherit too.
            item("moved", "root", "Pinned/Moved", folder: true), item("child", "moved", "Pinned/Moved/child")
        ])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        try await store.setUserAvailabilityPolicy(itemIDs: ["pinned"], policy: .keepDownloaded)
        _ = try await store.mergeRemoteChildrenForDiscovery([
            item("moved", "pinned", "Pinned/Moved", folder: true)
        ], parentID: "pinned")
        let child = try await store.item(id: "child")
        XCTAssertEqual(child?.availabilityPolicy, .keepDownloaded)
    }

    func testCreatingOneFileDoesNotRewriteExistingPinnedItems() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("metadata.sqlite")
        let store = try MetadataStore(databaseURL: url)
        func item(_ id: String, parent: String?, folder: Bool = false) -> RemoteDriveItem {
            RemoteDriveItem(id: id, parentID: parent, name: id,
                relativePath: parent == nil ? "" : parent == "root" ? id : "pinned/\(id)",
                isFolder: folder, isRoot: parent == nil, isDeleted: false,
                size: folder ? 0 : 10, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil)
        }
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([item("root", parent: nil, folder: true),
            item("pinned", parent: "root", folder: true)] +
            (0..<3_000).map { item("existing-\($0)", parent: "pinned") })
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        try await store.setUserAvailabilityPolicy(itemIDs: ["pinned"], policy: .keepDownloaded)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        for table in ["remote_items", "remote_items_staging"] {
            XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER reject_unrelated_\(table) BEFORE UPDATE OF availability_policy ON \(table) WHEN new.id NOT IN ('created','discovered') BEGIN SELECT RAISE(ABORT,'unrelated policy write'); END", nil, nil, nil), SQLITE_OK)
        }
        let transfer = try await store.startTransfer(direction: .upload, relativePath: "pinned/created", totalBytes: 10)
        let created = try await store.applyNASCreation(item("created", parent: "pinned"), completingTransferID: transfer)
        XCTAssertEqual(created.availabilityPolicy, .keepDownloaded)
        let transfers = try await store.transfersForFileProviderBadges()
        XCTAssertEqual(transfers.first { $0.id == transfer }?.status, .completed)
        let count = try await store.childCount(parentID: "pinned")
        XCTAssertEqual(count, 3_001)
        _ = try await store.mergeRemoteChildrenForDiscovery([item("discovered", parent: "pinned")], parentID: "pinned")
        let discovered = try await store.item(id: "discovered")
        XCTAssertEqual(discovered?.availabilityPolicy, .keepDownloaded)
    }

    func testNewDescendantsInheritAndSpecificExceptionsSurviveRefreshAndRestart() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let database = url.appendingPathComponent("metadata.sqlite")
        let store = try MetadataStore(databaseURL: database)
        func item(_ id: String, _ parent: String?, _ path: String, folder: Bool = false) -> RemoteDriveItem {
            RemoteDriveItem(id: id, parentID: parent, name: id, relativePath: path,
                isFolder: folder, isRoot: parent == nil, isDeleted: false, size: folder ? 0 : 10,
                modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .cloudOnly)
        }
        let root = item("root", nil, "", folder: true)
        let pinned = item("pinned", "root", "Pinned", folder: true)
        let nested = item("nested", "pinned", "Pinned/Nested", folder: true)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, pinned, nested])
        _ = try await store.commitRefresh(deltaLink: URL(string: "https://example.com/delta")!, rootID: "root")
        try await store.setUserAvailabilityPolicy(itemIDs: ["pinned"], policy: .keepDownloaded)
        let createdFolder = try await store.applyNASCreation(item("newfolder", "nested", "Pinned/Nested/New", folder: true))
        XCTAssertEqual(createdFolder.availabilityPolicy, .keepDownloaded)
        let created = try await store.applyNASCreation(item("local", "newfolder", "Pinned/Nested/New/local"))
        XCTAssertEqual(created.availabilityPolicy, .keepDownloaded)
        try await store.setUserAvailabilityPolicy(itemIDs: ["nested"], policy: .cloudOnly)
        try await store.setUserAvailabilityPolicy(itemIDs: ["pinned"], policy: .keepDownloaded)
        let released = try await store.applyNASCreation(item("released", "newfolder", "Pinned/Nested/New/released"))
        XCTAssertEqual(released.availabilityPolicy, .cloudOnly)
        let pendingRelease = try await store.pendingReleaseSpaceActionIDs()
        XCTAssertTrue(pendingRelease.contains("nested"))
        // Authoritative NAS discovery and full snapshots must use the same rules.
        let remote = item("remote", "pinned", "Pinned/remote")
        _ = try await store.mergeRemoteChildrenForDiscovery([remote], parentID: "pinned")
        let discovered = try await store.item(id: "remote")
        XCTAssertEqual(discovered?.availabilityPolicy, .keepDownloaded)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, pinned, nested, item("newfolder", "nested", "Pinned/Nested/New", folder: true), remote, item("released", "newfolder", "Pinned/Nested/New/released")])
        _ = try await store.commitRefresh(deltaLink: URL(string: "https://example.com/next")!, rootID: "root")
        let reopened = try MetadataStore(databaseURL: database)
        let retained = try await reopened.item(id: "remote")
        let exception = try await reopened.item(id: "released")
        XCTAssertEqual(retained?.availabilityPolicy, .keepDownloaded)
        XCTAssertEqual(exception?.availabilityPolicy, .cloudOnly)
        let repair = try await reopened.reserveMissingPinnedFiles(limit: 6)
        XCTAssertFalse(repair.contains { $0.remoteID == "released" })
        // The reverse exception also survives an ancestor's release action.
        try await reopened.setUserAvailabilityPolicy(itemIDs: ["nested"], policy: .keepDownloaded)
        try await reopened.setUserAvailabilityPolicy(itemIDs: ["pinned"], policy: .cloudOnly)
        let kept = try await reopened.applyNASCreation(item("kept", "newfolder", "Pinned/Nested/New/kept"))
        XCTAssertEqual(kept.availabilityPolicy, .keepDownloaded)
    }
}
