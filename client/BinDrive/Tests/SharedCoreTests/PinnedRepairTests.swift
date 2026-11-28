import XCTest
@testable import BinDriveCore
final class PinnedRepairTests: XCTestCase {
    func testConcurrentConnectionsDoNotReserveTheSamePinOrExceedAdmissionLimit() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("test.sqlite")
        let first = try MetadataStore(databaseURL: url)
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true, isRoot: true,
            isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        let files = (0..<12).map { index in
            let id = "file-\(index)"
            return RemoteDriveItem(id: id, parentID: "root", name: id, relativePath: id, isFolder: false, isRoot: false,
                isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        }
        try await first.beginRefresh(copyCurrentSnapshot: false)
        try await first.ingestIntoStaging([root] + files)
        _ = try await first.commitRefresh(deltaLink: URL(string: "https://example.com/delta")!, rootID: "root")
        let second = try MetadataStore(databaseURL: url)
        async let left = first.reserveMissingPinnedFiles(limit: DownloadAdmissionController.maximumConcurrentDownloads)
        async let right = second.reserveMissingPinnedFiles(limit: DownloadAdmissionController.maximumConcurrentDownloads)
        let reservations = try await left + right
        let ids = reservations.map(\.remoteID)
        XCTAssertEqual(ids.count, Set(ids).count, "independent processes must not reserve the same item")
        XCTAssertEqual(ids.count, DownloadAdmissionController.maximumConcurrentDownloads)
        let again = try await second.reserveMissingPinnedFiles(limit: 1)
        XCTAssertTrue(again.isEmpty)
    }

    func testRebuildDoesNotHydrateUnclaimedCachedFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("test.sqlite")
        let store = try MetadataStore(databaseURL: url)
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: "root", cTag: "root", quickXorHash: nil)
        let cached = RemoteDriveItem(id: "cached", parentID: "root", name: "cached", relativePath: "cached", isFolder: false, isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        let fresh = RemoteDriveItem(id: "fresh", parentID: "root", name: "fresh", relativePath: "fresh", isFolder: false, isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        try await store.beginRefresh(copyCurrentSnapshot: false); try await store.ingestIntoStaging([root, cached, fresh])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-rebuild://test")!, rootID: "root")
        let context = RebuildCatalogContext(epoch: "epoch", sourceSHA256: String(repeating: "a", count: 64))
        try await store.prepareRebuildImport(context, items: [.init(id: cached.id, path: cached.relativePath)])
        let reopened = try MetadataStore(databaseURL: url)
        let reserved = try await reopened.reserveMissingPinnedFiles(limit: 6)
        XCTAssertEqual(reserved.map(\.remoteID), [fresh.id])
        let fence = SyncWriterFence(directory: folder)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        let owner = KernelCatalogOwner(scopeID: "scope", domainID: "domain", ledgerID: UUID().uuidString)
        try await reopened.activateKernelCatalog(owner, permit: permit)
        try await reopened.claimRebuildItem(cached, context: context, owner: owner, permit: permit, resident: true)
        let afterClaim = try await reopened.reserveMissingPinnedFiles(limit: 6)
        XCTAssertTrue(afterClaim.isEmpty, "resident cache recognition must not initiate another download")
        try await reopened.claimRebuildItem(cached, context: context, owner: owner, permit: permit, resident: false)
        let missingClaimed = try await reopened.reserveMissingPinnedFiles(limit: 6)
        XCTAssertEqual(missingClaimed.map(\.remoteID), [cached.id])
    }
    func testFailedPinIsRevalidatedEvenWhenMaterializedSnapshotContainsIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try MetadataStore(databaseURL: folder.appendingPathComponent("test.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        let file = RemoteDriveItem(id: "failed", parentID: "root", name: "failed", relativePath: "failed", isFolder: false, isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, file])
        _ = try await store.commitRefresh(deltaLink: URL(string: "https://example.com/delta")!, rootID: "root")
        _ = try await store.prepareHydrationQueue()
        _ = try await store.replaceLocalMaterializedSet(fileIDs: [file.id], directoryIDs: [])
        let now = Date()
        try await store.markHydrationFailed(remoteID: file.id, error: "timed out", now: now)
        let early = try await store.reserveMissingPinnedFiles(limit: 1, now: now)
        XCTAssertTrue(early.isEmpty)
        let retry = try await store.reserveMissingPinnedFiles(limit: 1, now: now.addingTimeInterval(200))
        XCTAssertEqual(retry.map(\.remoteID), [file.id])
        // Reservation alone is not completion. Only the caller's successful
        // physical-file validation may acknowledge the recovered pin.
        try await store.markHydrationCompleted(attempt: XCTUnwrap(retry.first?.attempt), bytes: 12, now: now.addingTimeInterval(201))
        let completed = try await store.reserveMissingPinnedFiles(limit: 1, now: now.addingTimeInterval(400))
        XCTAssertTrue(completed.isEmpty)
    }

    func testPersistentPinsRepairFalseCompletionWithoutRedownloadingLocalOrReleasedFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try MetadataStore(databaseURL: folder.appendingPathComponent("test.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        func item(_ id: String, pinned: Bool = true) -> RemoteDriveItem {
            RemoteDriveItem(id: id, parentID: "root", name: id, relativePath: id, isFolder: false, isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil, availabilityPolicy: pinned ? .keepDownloaded : .cloudOnly)
        }
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, item("missing"), item("local"), item("cloud", pinned: false)])
        _ = try await store.commitRefresh(deltaLink: URL(string: "https://example.com/delta")!, rootID: "root")
        _ = try await store.prepareHydrationQueue()
        let now = Date()
        try await store.markHydrationCompleted(remoteID: "missing", bytes: 12, now: now.addingTimeInterval(-100))
        _ = try await store.replaceLocalMaterializedSet(fileIDs: ["local"], directoryIDs: [])
        let progress = try await store.pinnedDownloadProgress()
        XCTAssertEqual(progress.totalFiles, 2)
        XCTAssertEqual(progress.localFiles, 1)
        XCTAssertEqual(progress.remainingFiles, 1)
        XCTAssertEqual(progress.totalBytes, 24)
        XCTAssertEqual(progress.localBytes, 12)
        XCTAssertEqual(progress.fractionCompleted, 0.5)
        let first = try await store.reserveMissingPinnedFiles(limit: 2, now: now)
        XCTAssertEqual(first.map(\.remoteID), ["missing"])
        let concurrent = try await store.reserveMissingPinnedFiles(limit: 2, now: now)
        XCTAssertTrue(concurrent.isEmpty)
        let stillRunning = try await store.reserveMissingPinnedFiles(limit: 2, now: now.addingTimeInterval(61))
        XCTAssertTrue(stillRunning.isEmpty, "a coordinated read may still be running after one minute")
        let recovered = try await store.reserveMissingPinnedFiles(limit: 2, now: now.addingTimeInterval(901))
        XCTAssertEqual(recovered.map(\.remoteID), ["missing"])
        try await store.markHydrationCompleted(attempt: XCTUnwrap(recovered.first?.attempt), bytes: 12, now: now.addingTimeInterval(902))
        let grace = try await store.reserveMissingPinnedFiles(limit: 2, now: now.addingTimeInterval(905))
        XCTAssertTrue(grace.isEmpty)
    }
    func testRepairCapsInFlightRequestsAndPrioritizesRecentExplicitPin() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try MetadataStore(databaseURL: folder.appendingPathComponent("test.sqlite"))
        let emptyProgress = try await store.pinnedDownloadProgress()
        XCTAssertEqual(emptyProgress.totalFiles, 0)
        XCTAssertEqual(emptyProgress.fractionCompleted, 0)
        let files = ["a", "b", "c", "d", "e", "f", "g", "z"].map { id in
            RemoteDriveItem(id: id, parentID: "root", name: id, relativePath: id, isFolder: false, isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        }
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root] + files)
        _ = try await store.commitRefresh(deltaLink: URL(string: "https://example.com/delta")!, rootID: "root")
        try await store.setUserAvailabilityPolicy(itemIDs: ["z"], policy: .keepDownloaded)
        let reserved = try await store.reserveMissingPinnedFiles(limit: 10)
        XCTAssertEqual(reserved.count, DownloadAdmissionController.maximumConcurrentDownloads)
        XCTAssertEqual(reserved.first?.remoteID, "z")
        let second = try await store.reserveMissingPinnedFiles(limit: 10)
        XCTAssertTrue(second.isEmpty)
    }

}

extension PinnedRepairTests {
    func testDeferredHydrationKeepsIntentAndRejectsLateCallbacksUntilCooldown() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MetadataStore(databaseURL: dir.appendingPathComponent("test.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true, isRoot: true,
            isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        let file = RemoteDriveItem(id: "file", parentID: "root", name: "file", relativePath: "file", isFolder: false, isRoot: false,
            isDeleted: false, size: 2_000_000, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, file])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        let now = Date()
        let reserved = try await store.reserveMissingPinnedFiles(limit: 1, now: now)
        let attempt = try XCTUnwrap(reserved.first?.attempt)
        let deferred = try await store.deferHydrationAttempt(attempt, now: now)
        XCTAssertTrue(deferred)
        let late = try await store.markHydrationFailed(attempt: attempt, error: "late cancellation", now: now)
        XCTAssertFalse(late)
        let early = try await store.reserveMissingPinnedFiles(limit: 1, now: now.addingTimeInterval(10))
        XCTAssertTrue(early.isEmpty)
        let next = try await store.reserveMissingPinnedFiles(limit: 1, now: now.addingTimeInterval(16))
        XCTAssertEqual(next.map(\.remoteID), [file.id])
        XCTAssertNotEqual(next.first?.attempt?.token, attempt.token)
        let stale = try await store.markHydrationCompleted(attempt: attempt, bytes: file.size)
        XCTAssertFalse(stale)
    }
}


extension PinnedRepairTests {
    func testBusyBulkLaneDoesNotChurnPinsAndSmallLaneRemainsAvailable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MetadataStore(databaseURL: dir.appendingPathComponent("test.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true, isRoot: true,
            isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        let files = [("a-bulk", Int64(2_000_000)), ("z-small", Int64(43))].map { id, size in
            RemoteDriveItem(id: id, parentID: "root", name: id, relativePath: id, isFolder: false, isRoot: false,
                isDeleted: false, size: size, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        }
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root] + files)
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        let now = Date()
        let transfer = try await store.startTransfer(direction: .download, relativePath: "another-bulk", totalBytes: 3_000_000, now: now)
        let small = try await store.reserveMissingPinnedFiles(limit: 2, now: now)
        XCTAssertEqual(small.map(\.remoteID), ["z-small"])
        let blocked = try await store.reserveMissingPinnedFiles(limit: 2, now: now.addingTimeInterval(30))
        XCTAssertTrue(blocked.isEmpty)
        try await store.completeTransfer(id: transfer, transferredBytes: 3_000_000, now: now.addingTimeInterval(31))
        let bulk = try await store.reserveMissingPinnedFiles(limit: 2, now: now.addingTimeInterval(32))
        XCTAssertEqual(bulk.map(\.remoteID), ["a-bulk"])
        // A crashed process must not block future repairs indefinitely.
        _ = try await store.deferHydrationAttempt(XCTUnwrap(bulk.first?.attempt), now: now.addingTimeInterval(33))
        _ = try await store.startTransfer(direction: .download, relativePath: "stale-bulk", totalBytes: 3_000_000, now: now)
        let recovered = try await store.reserveMissingPinnedFiles(limit: 2, now: now.addingTimeInterval(121))
        XCTAssertEqual(recovered.map(\.remoteID), ["a-bulk"])
    }
}
