import XCTest
@testable import BinDriveCore

final class HydrationQueueTests: XCTestCase {
    func testIndexedActivityClearsOldErrorsAndAggregatesWholeAncestorComponents() {
        func row(_ id: String, path: String, status: TransferStatus, direction: TransferDirection = .upload, time: Double) -> TransferRecord {
            TransferRecord(id: id, direction: direction, relativePath: path, totalBytes: 1, transferredBytes: 0,
                status: status, startedAt: Date(timeIntervalSince1970: time), updatedAt: Date(timeIntervalSince1970: time),
                completedAt: status == .active ? nil : Date(timeIntervalSince1970: time), errorMessage: "failure")
        }
        let records = [row("old", path: "a/b/file", status: .failed, time: 1),
            row("new", path: "a/b/file", status: .completed, time: 2),
            row("upload", path: "a/c/file", status: .active, time: 3),
            row("download", path: "a/b/file", status: .active, direction: .download, time: 4),
            row("prefix", path: "ab/other", status: .failed, time: 5)]
        let index = FileProviderActivityIndex(transfers: records)
        XCTAssertEqual(index.resolve(relativePath: "a/b/file", isFolder: false), .downloading)
        XCTAssertEqual(index.resolve(relativePath: "a", isFolder: true), .uploading)
        XCTAssertEqual(index.resolve(relativePath: "a/b", isFolder: true), .downloading)
        XCTAssertEqual(index.resolve(relativePath: "ab", isFolder: true), .uploadFailed("failure"))
        XCTAssertEqual(index.resolve(relativePath: "", isFolder: true), .uploadFailed("failure"))
        let allCompleted = FileProviderActivityIndex(transfers: (0..<14_000).map { row(String($0), path: "a/\($0)", status: .completed, time: Double($0)) })
        for n in 0..<5000 { XCTAssertEqual(allCompleted.resolve(relativePath: "a/\(n)", isFolder: false), .idle) }
    }

    func testHydrationQueuePersistsProgressAndRequeuesChangedRemoteVersion() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveHydrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let pinned = RemoteDriveItem(
            id: "pinned", parentID: "root", name: "pinned.docx", relativePath: "Work/pinned.docx",
            isFolder: false, isRoot: false, isDeleted: false, size: 12, modifiedAt: nil,
            eTag: "v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, pinned])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/hydration-1")!,
            rootID: "root"
        )

        var progress = try await store.prepareHydrationQueue()
        XCTAssertEqual(progress.totalFiles, 1)
        XCTAssertEqual(progress.queuedFiles, 1)
        let candidates = try await store.reserveHydrationCandidates(limit: 1)
        XCTAssertEqual(candidates.map(\.remoteID), ["pinned"])
        let attempt = try XCTUnwrap(candidates.first?.attempt)
        try await store.markHydrationProgress(attempt: attempt, bytes: 7)
        progress = try await store.hydrationProgress()
        XCTAssertEqual(progress.transferredBytes, 7)
        let active = try await store.activeHydrationCandidates(limit: 1)
        XCTAssertEqual(active.first?.downloadedBytes, 7)
        XCTAssertEqual(active.first?.isDownloading, true)
        try await store.markHydrationCompleted(attempt: attempt, bytes: 12)
        progress = try await store.hydrationProgress()
        XCTAssertEqual(progress.completedFiles, 1)
        XCTAssertEqual(progress.completedBytes, 12)

        let changed = RemoteDriveItem(
            id: "pinned", parentID: "root", name: "pinned.docx", relativePath: "Work/pinned.docx",
            isFolder: false, isRoot: false, isDeleted: false, size: 20, modifiedAt: nil,
            eTag: "v2", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        try await store.beginRefresh(copyCurrentSnapshot: true)
        try await store.ingestIntoStaging([changed])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/hydration-2")!,
            rootID: nil
        )
        progress = try await store.prepareHydrationQueue()
        XCTAssertEqual(progress.queuedFiles, 1)
        XCTAssertEqual(progress.completedFiles, 0)
        XCTAssertEqual(progress.totalBytes, 20)
    }

    func testNonThrottleFailureDoesNotPauseUnrelatedHydration() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveThrottleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let first = RemoteDriveItem(
            id: "first", parentID: "root", name: "first.txt", relativePath: "first.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 1, modifiedAt: nil,
            eTag: "first-v1", cTag: nil, quickXorHash: nil,
            availabilityPolicy: .keepDownloaded
        )
        let second = RemoteDriveItem(
            id: "second", parentID: "root", name: "second.txt", relativePath: "second.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 2, modifiedAt: nil,
            eTag: "second-v1", cTag: nil, quickXorHash: nil,
            availabilityPolicy: .keepDownloaded
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, first, second])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/throttle")!,
            rootID: "root"
        )
        _ = try await store.prepareHydrationQueue()
        let now = Date()
        let reservedFirst = try await store.reserveHydrationCandidates(limit: 1, now: now)
        XCTAssertEqual(reservedFirst.map(\.remoteID), ["first"])
        let failed = try await store.markHydrationFailed(
            attempt: XCTUnwrap(reservedFirst.first?.attempt),
            error: "The file couldn’t be opened.",
            now: now
        )
        XCTAssertTrue(failed)
        let reservedSecond = try await store.reserveHydrationCandidates(limit: 1, now: now)
        XCTAssertEqual(reservedSecond.map(\.remoteID), ["second"])
    }

    func testUserPinQueuesAndPrioritizesOnlySelectedSubtree() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveUserPinTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let items = [
            RemoteDriveItem(
                id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
                isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
                cTag: nil, quickXorHash: nil
            ),
            RemoteDriveItem(
                id: "folder", parentID: "root", name: "Folder", relativePath: "Folder", isFolder: true,
                isRoot: false, isDeleted: false, size: 0, modifiedAt: nil, eTag: "folder-v1",
                cTag: nil, quickXorHash: nil
            ),
            RemoteDriveItem(
                id: "selected", parentID: "folder", name: "selected.txt", relativePath: "Folder/selected.txt",
                isFolder: false, isRoot: false, isDeleted: false, size: 10, modifiedAt: nil,
                eTag: "selected-v1", cTag: nil, quickXorHash: nil
            ),
            RemoteDriveItem(
                id: "outside", parentID: "root", name: "outside.txt", relativePath: "outside.txt",
                isFolder: false, isRoot: false, isDeleted: false, size: 20, modifiedAt: nil,
                eTag: "outside-v1", cTag: nil, quickXorHash: nil
            )
        ]
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging(items)
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/user-pin")!,
            rootID: "root"
        )

        try await store.setUserAvailabilityPolicy(itemIDs: ["folder"], policy: .keepDownloaded)
        let progress = try await store.hydrationProgress()
        XCTAssertEqual(progress.totalFiles, 1)
        XCTAssertEqual(progress.queuedFiles, 1)
        let prioritized = try await store.reserveUserRequestedHydrationCandidates(
            inSubtrees: ["folder"],
            limit: 20
        )
        XCTAssertEqual(prioritized.map(\.remoteID), ["selected"])
        let resumableRequest = try await store.reserveUserRequestedHydrationCandidates(
            inSubtrees: ["folder"],
            limit: 20
        )
        XCTAssertTrue(resumableRequest.isEmpty)
        let outside = try await store.item(id: "outside")
        XCTAssertEqual(outside?.availabilityPolicy, .availableEvictable)
    }

    func testMaterializedSetRequeuesCompletedFilesThatWereEvicted() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveMaterializedReconcileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let first = RemoteDriveItem(
            id: "first", parentID: "root", name: "first.txt", relativePath: "first.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 10, modifiedAt: nil,
            eTag: "first-v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        let second = RemoteDriveItem(
            id: "second", parentID: "root", name: "second.txt", relativePath: "second.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 20, modifiedAt: nil,
            eTag: "second-v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, first, second])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/materialized")!,
            rootID: "root"
        )
        _ = try await store.prepareHydrationQueue()
        try await store.markHydrationCompleted(remoteID: "first", bytes: 10)
        try await store.markHydrationCompleted(remoteID: "second", bytes: 20)

        let result = try await store.reconcileHydrationMaterializedSet(remoteIDs: ["first"])
        XCTAssertEqual(result.completed, 0)
        XCTAssertEqual(result.requeued, 1)
        let progress = try await store.hydrationProgress()
        XCTAssertEqual(progress.completedFiles, 1)
        XCTAssertEqual(progress.queuedFiles, 1)
    }

    func testDirectoryDiscoveryQueueRespectsParentOrder() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveDiscoveryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let folder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Work", relativePath: "Work", isFolder: true,
            isRoot: false, isDeleted: false, size: 0, modifiedAt: nil, eTag: "folder-v1",
            cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        let file = RemoteDriveItem(
            id: "file", parentID: "folder", name: "report.docx", relativePath: "Work/report.docx",
            isFolder: false, isRoot: false, isDeleted: false, size: 50, modifiedAt: nil,
            eTag: "file-v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, file])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/discovery")!,
            rootID: "root"
        )

        var progress = try await store.prepareDirectoryDiscoveryQueue()
        XCTAssertEqual(progress.total, 1)
        XCTAssertFalse(progress.isComplete)
        let candidates = try await store.reserveDirectoryDiscoveryCandidates(limit: 2)
        XCTAssertEqual(candidates.map(\.remoteID), ["folder"])
        try await store.markDirectoryDiscoveryCompleted(remoteID: "folder")
        progress = try await store.directoryDiscoveryProgress()
        XCTAssertEqual(progress.completed, 1)
        XCTAssertTrue(progress.isComplete)
    }

    func testDirectoryDiscoveryQueueDropsFoldersReleasedToCloudOnly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveDiscoveryReleaseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let folder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Work", relativePath: "Work", isFolder: true,
            isRoot: false, isDeleted: false, size: 0, modifiedAt: nil, eTag: "folder-v1",
            cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        let file = RemoteDriveItem(
            id: "file", parentID: "folder", name: "report.docx", relativePath: "Work/report.docx",
            isFolder: false, isRoot: false, isDeleted: false, size: 50, modifiedAt: nil,
            eTag: "file-v1", cTag: nil, quickXorHash: nil,
            availabilityPolicy: .keepDownloaded
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, file])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/release")!,
            rootID: "root"
        )

        var progress = try await store.prepareDirectoryDiscoveryQueue()
        XCTAssertEqual(progress.total, 1)

        try await store.setUserAvailabilityPolicy(itemIDs: ["folder"], policy: .cloudOnly)
        progress = try await store.directoryDiscoveryProgress()
        XCTAssertEqual(progress.total, 0)
        XCTAssertTrue(progress.isComplete)
    }

    func testSchedulingAcknowledgementCannotCompleteFencedZeroByteHydration() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveZeroByteTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let emptyFile = RemoteDriveItem(
            id: "empty", parentID: "root", name: "empty.txt", relativePath: "empty.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "empty-v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, emptyFile])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/empty")!,
            rootID: "root"
        )
        _ = try await store.prepareHydrationQueue()
        let reserved = try await store.reserveHydrationCandidates(limit: 1)
        let completed = try await store.markAcknowledgedZeroByteHydrationsCompleted()
        XCTAssertEqual(completed, 0, "A scheduling acknowledgement cannot bypass a fenced fetch")
        let attempt = try XCTUnwrap(reserved.first?.attempt)
        try await store.markHydrationCompleted(attempt: attempt, bytes: 0)
        let progress = try await store.hydrationProgress()
        XCTAssertEqual(progress.completedFiles, 1)
        XCTAssertEqual(progress.completedBytes, 0)
    }
}
