import Foundation
import XCTest
@testable import BinDriveCore

final class LocalObservationCASTests: XCTestCase, @unchecked Sendable {
    private func fixture() async throws -> (URL, MetadataStore, RemoteDriveItem) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("test.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        let folder = RemoteDriveItem(id: "folder", parentID: "root", name: "folder", relativePath: "folder", isFolder: true,
            isRoot: false, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        let file = RemoteDriveItem(id: "file", parentID: "folder", name: "file", relativePath: "folder/file", isFolder: false,
            isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "e1", cTag: "c1", quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, file])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        let current = try await store.item(id: file.id)
        return (directory, store, try XCTUnwrap(current))
    }

    func testOldPhysicalObservationCannotUndoCompletedEviction() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let captured = try await store.localObservationRevision()
        _ = try await store.recordVerifiedEvictedFiles([file.id])
        let revision = try await store.changeRevision()
        let changed = try await store.recordVerifiedLocalFilesIfCurrent([file], observationRevision: captured)
        XCTAssertTrue(changed.isEmpty)
        let local = try await store.locallyCompleteItemIDs(itemIDs: [file.id])
        XCTAssertTrue(local.isEmpty)
        let after = try await store.changeRevision()
        XCTAssertEqual(revision, after, "Rejected evidence must not journal a false local badge")
    }

    func testSameSizeReplacementAndRenameRejectOldObservation() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let captured = try await store.localObservationRevision()
        let replacement = RemoteDriveItem(id: file.id, parentID: file.parentID, name: file.name, relativePath: file.relativePath,
            isFolder: false, isRoot: false, isDeleted: false, size: file.size, modifiedAt: nil,
            eTag: file.eTag, cTag: "c2", quickXorHash: nil, availabilityPolicy: file.availabilityPolicy)
        try await store.applyRemoteMutation(replacement, replacing: file)
        let staleReplacement = try await store.recordVerifiedLocalFilesIfCurrent([file], observationRevision: captured)
        XCTAssertTrue(staleReplacement.isEmpty, "cTag changes guard same-size, same-eTag replacement")
        let renamed = RemoteDriveItem(id: replacement.id, parentID: replacement.parentID, name: "renamed", relativePath: "folder/renamed",
            isFolder: false, isRoot: false, isDeleted: false, size: replacement.size, modifiedAt: nil,
            eTag: replacement.eTag, cTag: replacement.cTag, quickXorHash: nil, availabilityPolicy: replacement.availabilityPolicy)
        try await store.applyRemoteMutation(renamed, replacing: replacement)
        let staleRename = try await store.recordVerifiedLocalFilesIfCurrent([replacement], observationRevision: captured)
        XCTAssertTrue(staleRename.isEmpty)
    }

    func testFreshObservationAfterEvictionCanPublishAndJournalsAncestors() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await store.recordVerifiedEvictedFiles([file.id])
        let captured = try await store.localObservationRevision()
        let before = try await store.changeRevision()
        let changed = try await store.recordVerifiedLocalFilesIfCurrent([file], observationRevision: captured)
        XCTAssertEqual(Set(changed), ["file", "folder", "root"])
        let after = try await store.changeRevision()
        let delta = try await store.remoteChanges(after: before, through: after, offset: 0, limit: 100)
        XCTAssertEqual(Set(delta.updated.map(\.id)), ["file", "folder", "root"])
        let local = try await store.locallyCompleteItemIDs(itemIDs: [file.id])
        XCTAssertEqual(local, [file.id])
        let repeated = try await store.recordVerifiedLocalFilesIfCurrent([file], observationRevision: captured)
        XCTAssertTrue(repeated.isEmpty, "A newer observation also fences a repeated old verifier")
    }

    func testPendingAncestorReleaseAndPolicyChangeRejectObservation() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let captured = try await store.localObservationRevision()
        try await store.setUserAvailabilityPolicy(itemIDs: [file.id], policy: .keepDownloaded)
        let changedPolicy = try await store.recordVerifiedLocalFilesIfCurrent([file], observationRevision: captured)
        XCTAssertTrue(changedPolicy.isEmpty)
        try await store.setUserAvailabilityPolicy(itemIDs: ["folder"], policy: .cloudOnly)
        let currentValue = try await store.item(id: file.id)
        let current = try XCTUnwrap(currentValue)
        let fresh = try await store.localObservationRevision()
        let releasing = try await store.recordVerifiedLocalFilesIfCurrent([current], observationRevision: fresh)
        XCTAssertTrue(releasing.isEmpty, "A parent release is authoritative even if this file still has bytes")
    }

    func testCloudOnlyOnDemandBodyCanPublishAfterReleaseCompletes() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await store.setUserAvailabilityPolicy(itemIDs: [file.id], policy: .cloudOnly)
        _ = try await store.recordVerifiedEvictedFiles([file.id])
        try await store.completeReleaseSpaceAction(itemID: file.id)
        let currentValue = try await store.item(id: file.id)
        let current = try XCTUnwrap(currentValue)
        let captured = try await store.localObservationRevision()
        let changed = try await store.recordVerifiedLocalFilesIfCurrent([current], observationRevision: captured)
        XCTAssertFalse(changed.isEmpty)
        let local = try await store.locallyCompleteItemIDs(itemIDs: [file.id])
        XCTAssertEqual(local, [file.id], "Intent to permit eviction does not forbid a later on-demand local body")
    }
}
