import SQLite3
import XCTest
@testable import BinDriveCore

final class KernelObjectProjectionTests: XCTestCase {
    func testRebuildConflictHandoffIsAtomicAndReplayable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("catalog.sqlite"), db = try MetadataStore(databaseURL: url)
        let oldRoot = item(id: "root", parent: nil, path: "", folder: true, root: true)
        let oldFile = item(id: "original", parent: "root", path: "file.txt", folder: false)
        try await db.beginRefresh(copyCurrentSnapshot: false); try await db.ingestIntoStaging([oldRoot, oldFile])
        _ = try await db.commitRefresh(deltaLink: URL(string: "bindrive-rebuild://test")!, rootID: "root")
        let context = RebuildCatalogContext(epoch: "epoch", sourceSHA256: String(repeating: "a", count: 64))
        try await db.prepareRebuildImport(context, items: [.init(id: oldFile.id, path: oldFile.relativePath)])
        let fence = SyncWriterFence(directory: dir)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel); try await db.activateKernelCatalog(owner, permit: permit)
        let root = item(id: "root", parent: nil, path: "", folder: true, root: true, revision: String(repeating: "a", count: 64))
        let original = item(id: "original", parent: "root", path: "file.txt", folder: false, revision: String(repeating: "a", count: 64))
        _ = try await db.installKernelBaseline(state(root), expected: oldRoot, permit: permit)
        let originalItem = try await db.installKernelBaseline(state(original), expected: oldFile, permit: permit)
        try await db.reserveRebuildNativeClaim(originalItem, context: context, owner: owner, permit: permit,
            requestID: "request", rootIdentity: "root-inode", localIdentity: "file-inode")
        let newItem = RemoteDriveItem(id: "conflict", parentID: "root", name: "file（本机冲突）.txt", relativePath: "file（本机冲突）.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 6, modifiedAt: nil, eTag: String(repeating: "b", count: 64),
            cTag: String(repeating: "e", count: 64), quickXorHash: nil, availabilityPolicy: .keepDownloaded,
            contentFingerprint: String(repeating: "d", count: 32))
        let newState = KernelCatalogObject(owner: owner, sequence: 1, operationID: "conflict-operation", generation: "g1",
            remoteID: "remote-conflict", sha256: String(repeating: "e", count: 64), item: newItem)
        _ = try await db.applyKernelObject(newState, expectedRevision: nil, permit: permit, rebuildHidden: context)
        let originalValue = try await db.kernelObject(itemID: "original")
        let conflictValue = try await db.kernelObject(itemID: "conflict")
        let originalState = try XCTUnwrap(originalValue), conflictState = try XCTUnwrap(conflictValue)
        do {
            try await db.completeRebuildConflictHandoff(original: originalState, conflict: conflictState, context: context, owner: owner,
                permit: permit, requestID: "wrong", rootIdentity: "root-inode", localIdentity: "file-inode")
            XCTFail("wrong reservation accepted")
        } catch { }
        let before = try await db.unclaimedRebuildItemIDs(["original", "conflict"])
        XCTAssertEqual(before, Set(["original", "conflict"]))
        try await db.completeRebuildConflictHandoff(original: originalState, conflict: conflictState, context: context, owner: owner,
            permit: permit, requestID: "request", rootIdentity: "root-inode", localIdentity: "file-inode")
        let revision = try await db.changeRevision()
        let reopened = try MetadataStore(databaseURL: url)
        try await reopened.completeRebuildConflictHandoff(original: originalState, conflict: conflictState, context: context, owner: owner,
            permit: permit, requestID: "request", rootIdentity: "root-inode", localIdentity: "file-inode")
        let after = try await reopened.unclaimedRebuildItemIDs(["original", "conflict"])
        let replayRevision = try await reopened.changeRevision()
        XCTAssertTrue(after.isEmpty); XCTAssertEqual(replayRevision, revision)
        try await reopened.reserveRebuildNativeClaim(conflictState.item, context: context, owner: owner, permit: permit,
            requestID: "request", rootIdentity: "root-inode", localIdentity: "file-inode")
    }
    func testHiddenRebuildTombstoneRequiresExplicitReleaseAndReissuesChange() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try MetadataStore(databaseURL: dir.appendingPathComponent("catalog.sqlite"))
        let oldRoot = item(id: "root", parent: nil, path: "", folder: true, root: true)
        try await db.beginRefresh(copyCurrentSnapshot: false); try await db.ingestIntoStaging([oldRoot])
        _ = try await db.commitRefresh(deltaLink: URL(string: "bindrive-rebuild://test")!, rootID: "root")
        let context = RebuildCatalogContext(epoch: "rebuild", sourceSHA256: String(repeating: "a", count: 64))
        try await db.prepareRebuildImport(context, items: [])
        let fence = SyncWriterFence(directory: dir)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel); try await db.activateKernelCatalog(owner, permit: permit)
        let root = item(id: "root", parent: nil, path: "", folder: true, root: true, revision: String(repeating: "a", count: 64))
        _ = try await db.installKernelBaseline(state(root), expected: oldRoot, permit: permit)
        let file = item(id: "hidden", parent: "root", path: "file", folder: false, revision: String(repeating: "b", count: 64))
        _ = try await db.applyKernelObject(state(file, sequence: 1), expectedRevision: nil, permit: permit, rebuildHidden: context)
        let initiallyHidden = try await db.unclaimedRebuildItemIDs([file.id])
        XCTAssertEqual(initiallyHidden, [file.id])
        let deleted = item(id: file.id, parent: "root", path: "file", folder: false, revision: String(repeating: "e", count: 64), deleted: true)
        _ = try await db.applyKernelObject(state(deleted, sequence: 2), expectedRevision: file.eTag, deletedIDs: [file.id], permit: permit)
        let fetchedTombstone = try await db.kernelObject(itemID: file.id)
        let tombstone = try XCTUnwrap(fetchedTombstone)
        let beforeRelease = try await db.releasedHiddenRebuildDeletionIDs([file.id])
        XCTAssertTrue(beforeRelease.isEmpty)
        let before = try await db.changeRevision()
        do {
            try await db.releaseVerifiedHiddenRebuildDeletion(tombstone, context: .init(epoch: "wrong", sourceSHA256: context.sourceSHA256), owner: owner, permit: permit)
            XCTFail("wrong epoch")
        } catch { }
        try await db.releaseVerifiedHiddenRebuildDeletion(tombstone, context: context, owner: owner, permit: permit)
        let released = try await db.releasedHiddenRebuildDeletionIDs([file.id])
        let stillHidden = try await db.unclaimedRebuildItemIDs([file.id])
        XCTAssertEqual(released, [file.id]); XCTAssertEqual(stillHidden, [file.id])
        let after = try await db.changeRevision()
        XCTAssertGreaterThan(after, before)
        let changes = try await db.remoteChanges(after: before, through: after, offset: 0, limit: 100)
        XCTAssertTrue(changes.deletedIDs.contains(file.id))
        try await db.releaseVerifiedHiddenRebuildDeletion(tombstone, context: context, owner: owner, permit: permit)
        let replayRevision = try await db.changeRevision()
        XCTAssertEqual(replayRevision, after)
    }
    func testLocalOnlyRebuildRestoresExactRuleWithoutActionsAndDoesNotOverwriteLaterUserPolicy() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:dir) }
        let db = try MetadataStore(databaseURL:dir.appendingPathComponent("catalog.sqlite"))
        let oldRoot = item(id:"root",parent:nil,path:"",folder:true,root:true)
        try await db.beginRefresh(copyCurrentSnapshot:false);try await db.ingestIntoStaging([oldRoot])
        _ = try await db.commitRefresh(deltaLink:URL(string:"bindrive-rebuild://test")!,rootID:"root")
        let context = RebuildCatalogContext(epoch:"rebuild",sourceSHA256:String(repeating:"a",count:64))
        try await db.prepareRebuildImport(context,items:[])
        let fence = SyncWriterFence(directory:dir)
        _ = try fence.transition(from:fence.transition(from:fence.state(),to:.quiescing),to:.kernel)
        let permit = try fence.acquire(.kernel);try await db.activateKernelCatalog(owner,permit:permit)
        let root = item(id:"root",parent:nil,path:"",folder:true,root:true,revision:String(repeating:"a",count:64))
        _ = try await db.installKernelBaseline(state(root),expected:oldRoot,permit:permit)
        let folder = item(id:"local-folder",parent:"root",path:"Local",folder:true,revision:String(repeating:"b",count:64)).applying(policy:.cloudOnly)
        let created = try await db.applyKernelObject(state(folder,sequence:1),expectedRevision:nil,permit:permit)
        let rule = PreparedAvailabilityRule(remoteID:created.id,expectedPath:"Local",policy:.keepDownloaded,recursive:true,updatedAt:10)
        let restored = try await db.restoreRebuildCreatedPolicy(created,policy:.keepDownloaded,rule:rule,context:context,owner:owner,permit:permit)
        let replay = try await db.restoreRebuildCreatedPolicy(restored,policy:.keepDownloaded,rule:rule,context:context,owner:owner,permit:permit)
        XCTAssertEqual(replay.availabilityPolicy,.keepDownloaded)
        let keep = try await db.pendingKeepDownloadedActionIDs(), release = try await db.pendingReleaseSpaceActionIDs()
        XCTAssertTrue(keep.isEmpty);XCTAssertTrue(release.isEmpty)
        let child = item(id:"new-child",parent:created.id,path:"Local/file",folder:false,revision:String(repeating:"e",count:64)).applying(policy:.cloudOnly)
        let inherited = try await db.applyKernelObject(state(child,sequence:2),expectedRevision:nil,permit:permit)
        XCTAssertEqual(inherited.availabilityPolicy,.keepDownloaded)
        try await db.setUserAvailabilityPolicy(itemIDs:[created.id],policy:.cloudOnly,updatedAt:Date(timeIntervalSince1970:20))
        do { _ = try await db.restoreRebuildCreatedPolicy(restored,policy:.keepDownloaded,rule:rule,context:context,owner:owner,permit:permit);XCTFail("late migration replaced user intent") } catch {}
        let final = try await db.item(id:created.id);XCTAssertEqual(final?.availabilityPolicy,.cloudOnly)
    }

    let owner = KernelCatalogOwner(scopeID: "scope", domainID: "domain", ledgerID: UUID().uuidString)
    func item(id: String, parent: String?, path: String, folder: Bool, root: Bool = false, revision: String = "legacy", deleted: Bool = false) -> RemoteDriveItem {
        .init(id: id, parentID: parent, name: root ? "NAS" : (path as NSString).lastPathComponent, relativePath: path,
            isFolder: folder, isRoot: root, isDeleted: deleted, size: folder ? 0 : 6, modifiedAt: nil, eTag: revision, cTag: folder || revision == "legacy" ? revision : String(repeating: "c", count: 64),
            quickXorHash: nil, availabilityPolicy: .keepDownloaded,
            contentFingerprint: folder || revision == "legacy" ? nil : String(repeating: "d", count: 32))
    }
    func state(_ item: RemoteDriveItem, sequence: Int64 = 0) -> KernelCatalogObject {
        .init(owner: owner, sequence: sequence, operationID: sequence == 0 ? nil : "operation-\(sequence)", generation: "g\(sequence)",
            remoteID: "remote-" + item.id, sha256: item.isFolder ? nil : String(repeating: "c", count: 64), item: item)
    }
    func setup(cloudNamespace: Bool = false, shaOnly: Bool = false, rootOnly: Bool = false) async throws -> (MetadataStore, SyncWriterPermit, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("catalog.sqlite")
        let db = try MetadataStore(databaseURL: url)
        let rows = [item(id: "root", parent: nil, path: "", folder: true, root: true),
                    item(id: "dir", parent: "root", path: "dir", folder: true),
                    item(id: "file", parent: "dir", path: "dir/file", folder: false)]
        try await db.beginRefresh(copyCurrentSnapshot: false); try await db.ingestIntoStaging(rows)
        _ = try await db.commitRefresh(deltaLink: URL(string: "https://example.test/")!, rootID: "root")
        let fence = SyncWriterFence(directory: root)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        try await db.activateKernelCatalog(owner, permit: permit)
        for old in rows where !rootOnly || old.isRoot {
            let baseline = item(id: old.id, parent: old.parentID, path: old.relativePath, folder: old.isFolder, root: old.isRoot, revision: String(repeating: "a", count: 64))
            if cloudNamespace, !old.isFolder {
                let tag = "nas-observed-" + String(repeating: "e", count: 64)
                let cloud = RemoteDriveItem(id: old.id, parentID: old.parentID, name: old.name, relativePath: old.relativePath,
                    isFolder: false, isRoot: false, isDeleted: false, size: old.size, modifiedAt: nil,
                    eTag: baseline.eTag, cTag: tag, quickXorHash: nil, contentFingerprint: shaOnly ? nil : baseline.contentFingerprint)
                let imported = KernelCatalogObject(owner: owner, sequence: 0, operationID: nil, generation: "namespace:" + tag,
                    remoteID: "remote-" + old.id, sha256: state(baseline).sha256, item: cloud, contentVersionScheme: 3, digestVersion: shaOnly ? 2 : nil)
                _ = try await db.installKernelBaseline(imported, expected: old, permit: permit)
            } else {
                _ = try await db.installKernelBaseline(state(baseline), expected: old, permit: permit)
            }
        }
        return (db, permit, url)
    }
    func testCreateProjectionResolvesOnlyItsCurrentWarningBeforeFinderReply() async throws {
        let (db, permit, url) = try await setup()
        let id = try await db.startTransfer(direction: .upload, relativePath: "new", totalBytes: 0,
            operationID: "finder-create:retry")
        try await db.failTransfer(id: id, error: "previous failure")
        let new = item(id: "new", parent: "root", path: "new", folder: true, revision: String(repeating: "b", count: 64))
        let projected = state(new, sequence: 1)
        do {
            _ = try await db.applyKernelObject(projected, expectedRevision: "wrong", permit: permit, finderCreationRequestID: "retry")
            XCTFail("Failed projection should roll back its warning update")
        } catch {}
        let before = try await db.pendingTransferSummary()
        XCTAssertEqual(before.failedFiles, 1)
        _ = try await db.applyKernelObject(projected, expectedRevision: nil, permit: permit, finderCreationRequestID: "retry")
        // Read the committed state from a new connection before any callback acknowledgement.
        let reader = try MetadataStore(databaseURL: url, readOnly: true)
        let after = try await reader.pendingTransferSummary()
        let history = try await reader.recentTransfers(direction: .upload, limit: 5)
        XCTAssertEqual(after.failedFiles, 0)
        XCTAssertEqual(history.first?.errorMessage, "previous failure")
        XCTAssertEqual(history.first?.status, .failed)
    }

    func testSHAOnlyCloudBaselineCanProjectAndConfirm() async throws {
        let (db, permit, _) = try await setup(cloudNamespace: true, shaOnly: true)
        let value = try await db.kernelObject(itemID: "file")
        let baseline = try XCTUnwrap(value)
        XCTAssertEqual(baseline.digestVersion, 2)
        XCTAssertNil(baseline.item.contentFingerprint)
        XCTAssertEqual(baseline.sha256, String(repeating: "c", count: 64))
        try await db.recordKernelObjectResponse(baseline, permit: permit)
    }
    func testCloudBaselineDoesNotPublishDeferredUploadAndKeepsLaterEditPending() async throws {
        let (db, permit, url) = try await setup(cloudNamespace: true)
        let row = try await db.kernelObject(itemID: "file")
        let baseline = try XCTUnwrap(row)
        let initial = try await db.needsNativeContentConfirmation(scopeID: owner.scopeID, item: baseline.item)
        XCTAssertFalse(initial)
        try await db.recordKernelObjectResponse(baseline, permit: permit)

        // Simulate a catalog produced by an older build, preserving its exact fact.
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let oldFact = NativeContentConfirmation(scopeID: owner.scopeID, sourceGeneration: baseline.generation,
            md5: try XCTUnwrap(baseline.item.contentFingerprint), remote: baseline.item, contentsDeferred: true)
        let encoded = String(decoding: try JSONEncoder().encode(oldFact), as: UTF8.self)
        let key = NativeContentConfirmation.storageKey(scopeID: owner.scopeID, itemID: baseline.item.id)
        XCTAssertEqual(sqlite3_exec(connection, "INSERT INTO metadata(key,value) VALUES ('\(key)','\(encoded)')", nil, nil, nil), SQLITE_OK)
        let legacy = try await db.needsNativeContentConfirmation(scopeID: owner.scopeID, item: baseline.item)
        XCTAssertFalse(legacy)
        let beforeRefresh = try await db.changeRevision()
        let parents = try await db.republishCloudBaselinePresentation(scopeID: owner.scopeID, itemIDs: [baseline.item.id])
        let afterRefresh = try await db.changeRevision()
        XCTAssertEqual(parents, ["dir"])
        XCTAssertGreaterThan(afterRefresh, beforeRefresh)
        let wrongGeneration = encoded.replacingOccurrences(of: baseline.generation, with: "real-local-edit")
        XCTAssertEqual(sqlite3_exec(connection, "UPDATE metadata SET value='\(wrongGeneration)' WHERE key='\(key)'",
            nil, nil, nil), SQLITE_OK)
        let unrelated = try await db.needsNativeContentConfirmation(scopeID: owner.scopeID, item: baseline.item)
        XCTAssertTrue(unrelated)
        let skipped = try await db.republishCloudBaselinePresentation(scopeID: owner.scopeID, itemIDs: [baseline.item.id])
        XCTAssertTrue(skipped.isEmpty)

        let updated = item(id: "file", parent: "dir", path: "dir/file", folder: false, revision: String(repeating: "b", count: 64))
        let live = try await db.applyKernelObject(state(updated, sequence: 1), expectedRevision: baseline.item.eTag, permit: permit)
        let pending = try await db.needsNativeContentConfirmation(scopeID: owner.scopeID, item: live)
        XCTAssertTrue(pending)
    }
    func testConditionalProjectionPreservesIdentityPolicyAndMovesDescendantPaths() async throws {
        let (db, permit, _) = try await setup()
        let base = String(repeating: "a", count: 64), next = String(repeating: "b", count: 64)
        let file = item(id: "file", parent: "dir", path: "dir/file", folder: false, revision: next)
        let effective = try await db.applyKernelObject(state(file, sequence: 1), expectedRevision: base, permit: permit)
        XCTAssertEqual(effective.availabilityPolicy, .keepDownloaded)
        try await db.recordKernelObjectResponse(state(file, sequence: 1), permit: permit)
        let before = try await db.changeRevision()
        _ = try await db.applyKernelObject(state(file, sequence: 1), expectedRevision: base, permit: permit)
        let after = try await db.changeRevision(); XCTAssertEqual(before, after)
        let stale = item(id: "file", parent: "dir", path: "dir/file", folder: false, revision: String(repeating: "e", count: 64))
        do { _ = try await db.applyKernelObject(state(stale, sequence: 2), expectedRevision: base, permit: permit); XCTFail("stale revision") } catch { }
        let moved = item(id: "dir", parent: "root", path: "renamed", folder: true, revision: next)
        _ = try await db.applyKernelObject(state(moved, sequence: 2), expectedRevision: base, permit: permit)
        let child = try await db.item(id: "file"), version = try await db.kernelObject(itemID: "file")
        XCTAssertEqual(child?.relativePath, "renamed/file"); XCTAssertEqual(version?.item.relativePath, "renamed/file")
        XCTAssertEqual(child?.eTag, next); XCTAssertEqual(version?.remoteID, "remote-file")
        XCTAssertEqual(child?.cTag, String(repeating: "c", count: 64))
    }
    func testFileContentVersionIsIndependentOfCASAndLegacyStatesStayReadable() throws {
        let file = item(id: "file", parent: "root", path: "file", folder: false, revision: String(repeating: "a", count: 64))
        let current = state(file)
        try current.validate()
        XCTAssertNotEqual(file.eTag, file.cTag)
        let legacyFile = RemoteDriveItem(id: file.id, parentID: file.parentID, name: file.name, relativePath: file.relativePath,
            isFolder: false, isRoot: false, isDeleted: false, size: file.size, modifiedAt: nil, eTag: file.eTag, cTag: file.eTag,
            quickXorHash: nil, contentFingerprint: file.contentFingerprint)
        let legacy = KernelCatalogObject(owner: owner, sequence: 0, operationID: nil, generation: "g0", remoteID: current.remoteID,
            sha256: current.sha256, item: legacyFile, contentVersionScheme: nil)
        let restored = try JSONDecoder().decode(KernelCatalogObject.self, from: JSONEncoder().encode(legacy))
        try restored.validate(); try restored.replacing(item: legacyFile).validate()
        XCTAssertThrowsError(try state(legacyFile).validate())
    }
    func testDeleteRequiresCompleteCatalogClosureAndOldReceiptsCannotResurrect() async throws {
        let (db, permit, _) = try await setup()
        let base = String(repeating: "a", count: 64), next = String(repeating: "b", count: 64)
        let removed = item(id: "dir", parent: "root", path: "dir", folder: true, revision: next, deleted: true)
        let matching = try await db.kernelDeletionBaselineCandidates(itemID: "dir", revisions: ["file": base])
        let missing = try await db.kernelDeletionBaselineCandidates(itemID: "dir", revisions: ["file": next])
        XCTAssertTrue(matching.isEmpty)
        XCTAssertEqual(missing, ["file"])
        do { _ = try await db.applyKernelObject(state(removed, sequence: 2), expectedRevision: base, deletedIDs: ["dir"], permit: permit); XCTFail("omitted child") } catch { }
        let intact = try await db.item(id: "file"); XCTAssertNotNil(intact)
        _ = try await db.applyKernelObject(state(removed, sequence: 2), expectedRevision: base, deletedIDs: ["dir", "file"], permit: permit)
        let absent = try await db.item(id: "file"); XCTAssertNil(absent)
        let tombstone = try await db.kernelObject(itemID: "file"); XCTAssertTrue(tombstone!.item.isDeleted)
        let late = item(id: "file", parent: "dir", path: "dir/file", folder: false, revision: next)
        let result = try await db.applyKernelObject(state(late, sequence: 1), expectedRevision: base, permit: permit)
        XCTAssertTrue(result.isDeleted)
        let stillAbsent = try await db.item(id: "file"); XCTAssertNil(stillAbsent)
    }
    func testReleaseAfterDeletionRequiresCommittedIdentityAndPreservesHistory() async throws {
        let (db, permit, _) = try await setup()
        try await db.execute("INSERT INTO pending_release_space_actions(remote_id,updated_at) VALUES('file',42),('unknown',42)")
        let existing = try await db.finishReleaseSpaceAction(itemID: "file", token: 42, failureCount: 0, onlyIfDeleted: true)
        let unknown = try await db.finishReleaseSpaceAction(itemID: "unknown", token: 42, failureCount: 0, onlyIfDeleted: true)
        XCTAssertFalse(existing); XCTAssertFalse(unknown)
        let removed = item(id: "file", parent: "dir", path: "dir/file", folder: false,
                           revision: String(repeating: "b", count: 64), deleted: true)
        _ = try await db.applyKernelObject(state(removed, sequence: 2), expectedRevision: String(repeating: "a", count: 64),
                                           deletedIDs: ["file"], permit: permit)
        let stale = try await db.finishReleaseSpaceAction(itemID: "file", token: 41, failureCount: 0, onlyIfDeleted: true)
        XCTAssertFalse(stale)
        let finished = try await db.finishReleaseSpaceAction(itemID: "file", token: 42, failureCount: 0, onlyIfDeleted: true)
        XCTAssertTrue(finished)
        let records = try await db.recentNamespaceActivities(limit: 5)
        XCTAssertTrue(records.contains { $0.relativePath == "dir/file" && $0.kind == .releaseSpace && $0.status == .completed })
    }

    func testVerifiedDeletionInstallsMissingHeadsAtomically() async throws {
        let (db, permit, _) = try await setup(rootOnly: true)
        let base = String(repeating: "a", count: 64)
        let dir = item(id: "dir", parent: "root", path: "dir", folder: true)
        let file = item(id: "file", parent: "dir", path: "dir/file", folder: false)
        let directoryHead = state(item(id: dir.id, parent: dir.parentID, path: dir.relativePath, folder: true, revision: base))
        let fileHead = state(item(id: file.id, parent: file.parentID, path: file.relativePath, folder: false, revision: base))
        let deletion = state(item(id: dir.id, parent: dir.parentID, path: dir.relativePath, folder: true,
                                  revision: String(repeating: "b", count: 64), deleted: true), sequence: 1)
        let actualDir = try await db.item(id: dir.id), actualFile = try await db.item(id: file.id)
        let rootProof = (directoryHead, try XCTUnwrap(actualDir))
        do {
            _ = try await db.applyKernelObject(deletion, expectedRevision: base, deletedIDs: [dir.id],
                                               deletionBaselines: [rootProof], permit: permit)
            XCTFail("accepted a partial subtree")
        } catch KernelCatalogError.conflictingProjection { }
        let rolledBack = try await db.kernelObject(itemID: dir.id)
        XCTAssertNil(rolledBack)
        let proof = [rootProof, (fileHead, try XCTUnwrap(actualFile))]
        try await db.createPendingUpload(id: "upload", parentID: dir.id, name: "new", relativePath: "dir/new", size: 8)
        do {
            _ = try await db.applyKernelObject(deletion, expectedRevision: base, deletedIDs: [dir.id, file.id],
                                               deletionBaselines: proof, permit: permit)
            XCTFail("removed a directory with a pending upload")
        } catch KernelCatalogError.conflictingProjection { }
        try await db.cancelPendingUpload(id: "upload")
        for _ in 0..<2 {
            _ = try await db.applyKernelObject(deletion, expectedRevision: base, deletedIDs: [dir.id, file.id],
                                               deletionBaselines: proof, permit: permit)
        }
        let child = try await db.kernelObject(itemID: file.id)
        XCTAssertEqual(child?.item.eTag, deletion.item.eTag)
        XCTAssertEqual(child?.item.isDeleted, true)
    }

    func testOccupiedNamespaceCannotBeRemovedByProjection() async throws {
        let (db, permit, _) = try await setup()
        let candidate = item(id: "other", parent: "root", path: "dir", folder: true, revision: String(repeating: "b", count: 64))
        do { _ = try await db.applyKernelObject(state(candidate, sequence: 1), expectedRevision: nil, permit: permit); XCTFail("occupied path") } catch { }
        let original = try await db.item(id: "dir"), child = try await db.item(id: "file")
        XCTAssertNotNil(original); XCTAssertNotNil(child)
    }
}
