import Foundation
import SQLite3
import XCTest
@testable import BinDriveCore

final class PresentationGenerationTests: XCTestCase, @unchecked Sendable {
    private func fixture() async throws -> (URL, MetadataStore, MetadataStore, RemoteDriveItem) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let writer = try MetadataStore(databaseURL: folder.appendingPathComponent("test.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        let file = RemoteDriveItem(id: "a", parentID: "root", name: "a", relativePath: "a", isFolder: false, isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        try await writer.beginRefresh(copyCurrentSnapshot: false)
        try await writer.ingestIntoStaging([root, file])
        _ = try await writer.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        return (folder, writer, try MetadataStore(databaseURL: folder.appendingPathComponent("test.sqlite"), readOnly: true), file)
    }

    func testWarmActivityIndexFollowsCrossConnectionRenameAndDeletion() async throws {
        let (folder, writer, reader, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = try await writer.startTransfer(direction: .upload, relativePath: "a", totalBytes: 12)
        try await writer.failTransfer(id: id, error: "synthetic failure")
        let cache = BadgeStateCache()
        let before = try await reader.transferActivityRevision()
        let warm = try await cache.activity(store: reader, revision: before)
        XCTAssertEqual(warm.index.resolve(relativePath: "a", isFolder: false), .uploadFailed("synthetic failure"))
        let renamed = RemoteDriveItem(id: file.id, parentID: file.parentID, name: "renamed", relativePath: "renamed", isFolder: false, isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        try await writer.applyRemoteMutation(renamed, replacing: file)
        let after = try await reader.transferActivityRevision()
        XCTAssertNotEqual(before, after)
        let refreshed = try await cache.activity(store: reader, revision: after)
        XCTAssertEqual(refreshed.index.resolve(relativePath: "renamed", isFolder: false), .uploadFailed("synthetic failure"))
        XCTAssertEqual(refreshed.index.resolve(relativePath: "a", isFolder: false), .idle)
        try await writer.applyRemoteDeletion(of: renamed)
        let deletedRevision = try await reader.transferActivityRevision()
        XCTAssertNotEqual(after, deletedRevision)
        let deleted = try await cache.activity(store: reader, revision: deletedRevision)
        XCTAssertEqual(deleted.index.resolve(relativePath: "renamed", isFolder: false), .idle)
    }

    func testByteProgressDoesNotInvalidateSemanticIndexButTerminalDoes() async throws {
        let (folder, writer, reader, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = try await writer.startTransfer(direction: .download, relativePath: "a", totalBytes: 12)
        let started = try await reader.transferActivityRevision()
        try await writer.updateTransfer(id: id, transferredBytes: 3)
        let progressed = try await reader.transferActivityRevision()
        XCTAssertEqual(started, progressed)
        try await writer.completeTransfer(id: id, transferredBytes: 12)
        let completed = try await reader.transferActivityRevision()
        XCTAssertNotEqual(started, completed)
        let snapshot = try await reader.transferActivitySnapshot()
        XCTAssertEqual(snapshot.revision, completed)
        XCTAssertEqual(snapshot.records.first?.status, .completed)
    }

    func testVerifiedBodyCannotRepublishAfterReleaseOrSameSizeReplacement() async throws {
        let (folder, writer, reader, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await writer.setUserAvailabilityPolicy(itemIDs: [file.id], policy: .keepDownloaded)
        let oldTokenValue = try await writer.availabilityActionToken(itemID: file.id, kind: "keep")
        let oldToken = try XCTUnwrap(oldTokenValue)
        try await writer.setUserAvailabilityPolicy(itemIDs: [file.id], policy: .cloudOnly)
        let released = try await writer.recordVerifiedLocalFileIfCurrent(file, keepActionToken: oldToken)
        XCTAssertFalse(released)
        try await writer.setUserAvailabilityPolicy(itemIDs: [file.id], policy: .keepDownloaded)
        let nextTokenValue = try await writer.availabilityActionToken(itemID: file.id, kind: "keep")
        let nextToken = try XCTUnwrap(nextTokenValue)
        let replacement = RemoteDriveItem(id: file.id, parentID: file.parentID, name: file.name, relativePath: file.relativePath, isFolder: false, isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v2", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        try await writer.applyRemoteMutation(replacement, replacing: file)
        let stale = try await writer.recordVerifiedLocalFileIfCurrent(file, keepActionToken: nextToken)
        XCTAssertFalse(stale)
        let current = try await writer.recordVerifiedLocalFileIfCurrent(replacement, keepActionToken: nextToken)
        XCTAssertTrue(current)
        let local = try await reader.locallyCompleteItemIDs(itemIDs: [file.id])
        XCTAssertEqual(local, [file.id])
    }

    func testVerifiedBodyCannotAcknowledgeReplacedKeepAction() async throws {
        let (folder, writer, _, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await writer.setUserAvailabilityPolicy(itemIDs: [file.id], policy: .keepDownloaded)
        let capturedToken = try await writer.availabilityActionToken(itemID: file.id, kind: "keep")
        let token = try XCTUnwrap(capturedToken)
        try await writer.setUserAvailabilityPolicy(itemIDs: [file.id], policy: .cloudOnly)
        try await writer.setUserAvailabilityPolicy(itemIDs: [file.id], policy: .keepDownloaded)
        let stale = try await writer.recordVerifiedLocalFileIfCurrent(file, keepActionToken: token)
        XCTAssertFalse(stale)
        let nextToken = try await writer.availabilityActionToken(itemID: file.id, kind: "keep")
        let next = try XCTUnwrap(nextToken)
        let current = try await writer.recordVerifiedLocalFileIfCurrent(file, keepActionToken: next)
        XCTAssertTrue(current)
        let remaining = try await writer.availabilityActionToken(itemID: file.id, kind: "keep")
        XCTAssertNil(remaining)
    }
    func testEvictionRetryRejectsOldReleaseAndStillAcceptsNextWork() async throws {
        let (folder, writer, _, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await writer.setUserAvailabilityPolicy(itemIDs: [file.id], policy: .cloudOnly)
        let firstToken = try await writer.availabilityActionToken(itemID: file.id, kind: "release")
        let first = try XCTUnwrap(firstToken)
        let initial = try await writer.availabilityWorkIsCurrent(file, actionID: file.id, kind: "release", token: first)
        XCTAssertTrue(initial)
        try await writer.setUserAvailabilityPolicy(itemIDs: [file.id], policy: .keepDownloaded)
        try await writer.setUserAvailabilityPolicy(itemIDs: [file.id], policy: .cloudOnly)
        let stale = try await writer.availabilityWorkIsCurrent(file, actionID: file.id, kind: "release", token: first)
        XCTAssertFalse(stale)
        let nextToken = try await writer.availabilityActionToken(itemID: file.id, kind: "release")
        let next = try XCTUnwrap(nextToken)
        let current = try await writer.availabilityWorkIsCurrent(file, actionID: file.id, kind: "release", token: next)
        XCTAssertTrue(current, "A stale item must not terminate the long-lived worker")
        let changed = RemoteDriveItem(id: file.id, parentID: file.parentID, name: file.name, relativePath: file.relativePath, isFolder: false, isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v2", cTag: nil, quickXorHash: nil, availabilityPolicy: .cloudOnly)
        try await writer.applyRemoteMutation(changed, replacing: file)
        let oldVersion = try await writer.availabilityWorkIsCurrent(file, actionID: file.id, kind: "release", token: next)
        XCTAssertFalse(oldVersion)
    }

}
