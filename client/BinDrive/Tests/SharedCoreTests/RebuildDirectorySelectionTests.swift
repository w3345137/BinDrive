import Foundation
import XCTest
@testable import BinDriveCore

final class RebuildDirectorySelectionTests: XCTestCase {
    func testPreparedNativeResponseDoesNotClaimUntilMatchingSystemObservation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("catalog.sqlite"), store = try MetadataStore(databaseURL: url)
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true, isRoot: true,
            isDeleted: false, size: 0, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil)
        let item = RemoteDriveItem(id: "file", parentID: "root", name: "file", relativePath: "file", isFolder: false, isRoot: false,
            isDeleted: false, size: 4, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, item])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-rebuild://test")!, rootID: root.id)
        let context = RebuildCatalogContext(epoch: "epoch", sourceSHA256: String(repeating: "a", count: 64))
        try await store.prepareRebuildImport(context, items: [.init(id: item.id, path: item.relativePath)])
        let fence = SyncWriterFence(directory: directory)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel), owner = KernelCatalogOwner(scopeID: "scope", domainID: "domain", ledgerID: UUID().uuidString)
        try await store.activateKernelCatalog(owner, permit: permit)
        try await store.reserveRebuildNativeClaim(item, context: context, owner: owner, permit: permit,
            requestID: "request", rootIdentity: "root-inode", localIdentity: "file-inode")
        let ready = PreparedRebuildNativeResponse(itemID: item.id, requestID: "request", rootIdentity: "root-inode",
            localIdentity: "file-inode", localPath: "file", generation: "generation", isFolder: false, resident: true,
            remoteRevision: String(repeating: "a", count: 64), contentSHA256: String(repeating: "b", count: 64))
        try await store.prepareRebuildNativeResponse(ready, item: item, context: context, owner: owner, permit: permit)
        let stillHidden = try await store.unclaimedRebuildItemIDs([item.id]); XCTAssertEqual(stillHidden, Set([item.id]))
        let reopened = try MetadataStore(databaseURL: url)
        let persisted = try await reopened.preparedRebuildNativeResponse(itemID: item.id, context: context, owner: owner)
        XCTAssertEqual(persisted, ready)
        // Retried callbacks can repeat the same reply, but a different
        // generation must not overwrite evidence already sent to the system.
        try await reopened.prepareRebuildNativeResponse(ready, item: item, context: context, owner: owner, permit: permit)
        let changed = PreparedRebuildNativeResponse(itemID: item.id, requestID: "request", rootIdentity: "root-inode",
            localIdentity: "file-inode", localPath: "file", generation: "new-generation", isFolder: false, resident: true,
            remoteRevision: String(repeating: "a", count: 64), contentSHA256: String(repeating: "b", count: 64))
        do {
            try await reopened.prepareRebuildNativeResponse(changed, item: item, context: context, owner: owner, permit: permit)
            XCTFail("an in-flight callback must not replace persisted evidence")
        } catch {}
        let afterRetry = try await reopened.preparedRebuildNativeResponse(itemID: item.id, context: context, owner: owner)
        XCTAssertEqual(afterRetry, ready)
        do {
            try await reopened.completeRebuildNativeResponse(ready, item: item, context: context, owner: owner, permit: permit,
                observedNativeID: item.id, observedRootIdentity: "root-inode", observedLocalIdentity: "file-inode", observedGeneration: "generation")
            XCTFail("a prepared response alone is not a delivered callback")
        } catch {}
        do {
            try await reopened.markRebuildNativeResponseDelivered(itemID: item.id, requestID: "another-request", context: context, owner: owner, permit: permit)
            XCTFail("a different callback cannot mark this response delivered")
        } catch {}
        try await reopened.markRebuildNativeResponseDelivered(itemID: item.id, requestID: "request", context: context, owner: owner, permit: permit)
        let delivered = try await reopened.deliveredRebuildNativeResponse(itemID: item.id, context: context, owner: owner)
        XCTAssertEqual(delivered, ready)
        do {
            try await reopened.completeRebuildNativeResponse(ready, item: item, context: context, owner: owner, permit: permit,
                observedNativeID: "wrong", observedRootIdentity: "root-inode", observedLocalIdentity: "file-inode", observedGeneration: "generation")
            XCTFail("a different system ID cannot claim the item")
        } catch {}
        do {
            try await reopened.completeRebuildNativeResponse(ready, item: item, context: context, owner: owner, permit: permit,
                observedNativeID: item.id, observedRootIdentity: "root-inode", observedLocalIdentity: "file-inode", observedGeneration: "new-generation")
            XCTFail("a changed generation cannot claim the item")
        } catch {}
        let afterFailures = try await reopened.unclaimedRebuildItemIDs([item.id]); XCTAssertEqual(afterFailures, Set([item.id]))
        try await reopened.completeRebuildNativeResponse(ready, item: item, context: context, owner: owner, permit: permit,
            observedNativeID: item.id, observedRootIdentity: "root-inode", observedLocalIdentity: "file-inode", observedGeneration: "generation")
        let claimed = try await reopened.unclaimedRebuildItemIDs([item.id]); XCTAssertTrue(claimed.isEmpty)
        let removed = try await reopened.preparedRebuildNativeResponse(itemID: item.id, context: context, owner: owner); XCTAssertNil(removed)
    }

    func testLocalCandidateCursorSurvivesReopenAndRejectsStaleWorkers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("catalog.sqlite"), store = try MetadataStore(databaseURL: url)
        let context = RebuildCatalogContext(epoch: "epoch", sourceSHA256: String(repeating: "a", count: 64))
        try await store.prepareRebuildImport(context, items: [])
        let fence = SyncWriterFence(directory: directory)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel), owner = KernelCatalogOwner(scopeID: "scope", domainID: "domain", ledgerID: UUID().uuidString)
        try await store.activateKernelCatalog(owner, permit: permit)
        let initial = try await store.rebuildLocalCandidateCursor(context: context, owner: owner, permit: permit)
        XCTAssertEqual(initial, "")
        let advanced = try await store.checkpointRebuildLocalCandidateCursor(context: context, owner: owner, permit: permit, expected: "", next: "folder/file")
        XCTAssertTrue(advanced)
        let reopened = try MetadataStore(databaseURL: url)
        let saved = try await reopened.rebuildLocalCandidateCursor(context: context, owner: owner, permit: permit)
        XCTAssertEqual(saved, "folder/file")
        let stale = try await reopened.checkpointRebuildLocalCandidateCursor(context: context, owner: owner, permit: permit, expected: "", next: "later")
        XCTAssertFalse(stale)
        let stillSaved = try await store.rebuildLocalCandidateCursor(context: context, owner: owner, permit: permit)
        XCTAssertEqual(stillSaved, "folder/file")
        do {
            _ = try await reopened.checkpointRebuildLocalCandidateCursor(context: context, owner: owner, permit: permit, expected: "folder/file", next: "../bad")
            XCTFail("invalid cursor path")
        } catch {}
        do {
            _ = try await reopened.rebuildLocalCandidateCursor(context: .init(epoch: "other", sourceSHA256: context.sourceSHA256), owner: owner, permit: permit)
            XCTFail("wrong rebuild epoch")
        } catch {}
        let wrapped = try await reopened.checkpointRebuildLocalCandidateCursor(context: context, owner: owner, permit: permit, expected: "folder/file", next: "")
        XCTAssertTrue(wrapped)
        let normalized = try await reopened.checkpointRebuildLocalCandidateCursor(context: context, owner: owner, permit: permit,
            expected: "", next: "folder/é")
        XCTAssertTrue(normalized)
        let otherBytes = try await store.checkpointRebuildLocalCandidateCursor(context: context, owner: owner, permit: permit,
            expected: "folder/e\u{301}", next: "after")
        XCTAssertFalse(otherBytes, "the frozen plan orders paths by original UTF-8 bytes")
    }

    func testOnlyClaimedParentsWithUnclaimedDirectChildrenAreSelectedAndPaged() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("catalog.sqlite"))
        func item(_ id: String, parent: String?, path: String, folder: Bool) -> RemoteDriveItem {
            .init(id: id, parentID: parent, name: id, relativePath: path, isFolder: folder, isRoot: parent == nil,
                  isDeleted: false, size: 0, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil)
        }
        let root = item("root", parent: nil, path: "", folder: true)
        let a = item("a", parent: "root", path: "a", folder: true)
        let b = item("b", parent: "root", path: "b", folder: true)
        let c = item("c", parent: "root", path: "c", folder: true)
        let childA = item("child-a", parent: "a", path: "a/child-a", folder: false)
        let childB = item("child-b", parent: "b", path: "b/child-b", folder: false)
        let childC = item("child-c", parent: "c", path: "c/child-c", folder: false)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, a, b, c, childA, childB, childC])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-rebuild://test")!, rootID: root.id)
        let context = RebuildCatalogContext(epoch: "epoch", sourceSHA256: String(repeating: "a", count: 64))
        try await store.prepareRebuildImport(context, items: [a, b, c, childA, childB, childC].map { .init(id: $0.id, path: $0.relativePath) })
        let fence = SyncWriterFence(directory: directory)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        let owner = KernelCatalogOwner(scopeID: "scope", domainID: "domain", ledgerID: UUID().uuidString)
        try await store.activateKernelCatalog(owner, permit: permit)
        try await store.claimRebuildItem(a, context: context, owner: owner, permit: permit)
        try await store.claimRebuildItem(c, context: context, owner: owner, permit: permit)
        for child in [childA, childB, childC] {
            try await store.reserveRebuildNativeClaim(child, context: context, owner: owner, permit: permit,
                requestID: "request-" + child.id, rootIdentity: "root-inode", localIdentity: "inode-" + child.id)
        }
        try await store.claimRebuildItem(childC, context: context, owner: owner, permit: permit)
        let first = try await store.rebuildDirectoriesNeedingImport(context: context, limit: 1)
        let second = try await store.rebuildDirectoriesNeedingImport(context: context, afterID: first[0].id, limit: 1)
        XCTAssertEqual(first.map(\.id), ["a"])
        XCTAssertEqual(second.map(\.id), ["root"], "root has the still-unclaimed b; unclaimed b cannot itself be a parent candidate")
        let last = try await store.rebuildDirectoriesNeedingImport(context: context, afterID: "root")
        XCTAssertTrue(last.isEmpty)
        let reserved = try await store.reservedRebuildItemsNeedingBaseline(context: context)
        XCTAssertEqual(reserved.map(\.id), ["child-a"], "claimed children and children of an unclaimed parent are not eligible")
        try await store.claimRebuildItem(b, context: context, owner: owner, permit: permit)
        let paged = try await store.reservedRebuildItemsNeedingBaseline(context: context, afterID: "child-a", limit: 1)
        XCTAssertEqual(paged.map(\.id), ["child-b"])
        do {
            _ = try await store.rebuildDirectoriesNeedingImport(context: .init(epoch: "other", sourceSHA256: context.sourceSHA256))
            XCTFail("The wrong rebuild epoch cannot drive the scheduler")
        } catch {}
        do {
            _ = try await store.reservedRebuildItemsNeedingBaseline(context: .init(epoch: "other", sourceSHA256: context.sourceSHA256))
            XCTFail("The wrong rebuild epoch cannot prepare a baseline")
        } catch {}
    }
}
