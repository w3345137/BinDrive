import Foundation
import XCTest
@testable import BinDriveCore

final class PendingTransferSummaryTests: XCTestCase {
    private func fixture() throws -> (URL, MetadataStore) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (folder, try MetadataStore(databaseURL: folder.appendingPathComponent("metadata.sqlite")))
    }

    func testPinnedFinderMetadataIsNeitherReservedNorCountedAndKeepsHistory() async throws {
        let (folder, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        let files = [".DS_Store", ".DS_Store 143", ".DS_Store 143.pdf"].map { name in
            RemoteDriveItem(id: name, parentID: "root", name: name, relativePath: name, isFolder: false,
                isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "1", cTag: nil,
                quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        }
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root] + files)
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://cache")!, rootID: "root")
        // Simulate work queued by a build that did not apply the exclusion.
        try await store.execute("""
            INSERT OR REPLACE INTO hydration_queue(remote_id,relative_path,expected_size,status)
            VALUES ('.DS_Store 143','.DS_Store 143',12,'failed')
            """)
        let retries = try await store.reserveHydrationCandidates(limit: 10)
        XCTAssertFalse(retries.contains { $0.relativePath == ".DS_Store 143" })
        let transfer = try await store.startTransfer(direction: .download, relativePath: ".DS_Store 143", totalBytes: 12)
        try await store.failTransfer(id: transfer, error: "offline")
        let pending = try await store.pendingTransferSummary()
        XCTAssertEqual(pending.downloadFiles, 1)
        XCTAssertEqual(pending.failedFiles, 0)
        let batch = try await store.reserveMissingPinnedFiles(limit: 3)
        XCTAssertEqual(batch.map(\.relativePath), [".DS_Store 143.pdf"])
        let history = try await store.recentTransfers(direction: .download, limit: 5)
        XCTAssertEqual(history.first?.id, transfer)
        XCTAssertFalse(NASUploadPolicy.keepsLocalOnly(name: ".DS_Store 143", isFolder: true))
    }

    func testCachedReaderTracksCrossConnectionProgressPolicyAndPresence() async throws {
        let (folder, writer) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        let file = RemoteDriveItem(id: "file", parentID: "root", name: "file", relativePath: "file",
            isFolder: false, isRoot: false, isDeleted: false, size: 100, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        try await writer.beginRefresh(copyCurrentSnapshot: false)
        try await writer.ingestIntoStaging([root,file])
        _ = try await writer.commitRefresh(deltaLink: URL(string: "bindrive-nas://cache")!, rootID: "root")
        let reader = try MetadataStore(databaseURL: folder.appendingPathComponent("metadata.sqlite"), readOnly: true)
        var summary = try await reader.pendingTransferSummary()
        XCTAssertEqual(summary.totalFiles, 0)
        let upload = try await writer.startTransfer(direction: .upload, relativePath: "upload", totalBytes: 200)
        summary = try await reader.pendingTransferSummary()
        XCTAssertEqual(summary.uploadBytes, 200)
        try await writer.updateTransfer(id: upload, transferredBytes: 75)
        summary = try await reader.pendingTransferSummary()
        XCTAssertEqual(summary.uploadBytes, 125)
        try await writer.completeTransfer(id: upload, transferredBytes: 200)
        try await writer.setUserAvailabilityPolicy(itemIDs: ["file"], policy: .keepDownloaded)
        summary = try await reader.pendingTransferSummary()
        XCTAssertEqual(summary.downloadBytes, 100)
        var pinned = try await reader.pinnedDownloadProgress()
        XCTAssertEqual(pinned.remainingFiles, 1)
        _ = try await writer.recordVerifiedLocalFiles(["file"])
        summary = try await reader.pendingTransferSummary()
        pinned = try await reader.pinnedDownloadProgress()
        XCTAssertEqual(summary.totalFiles, 0)
        XCTAssertEqual(pinned.remainingFiles, 0)
        _ = try await writer.recordVerifiedEvictedFiles(["file"])
        summary = try await reader.pendingTransferSummary()
        XCTAssertEqual(summary.downloadBytes, 100)
        try await writer.setUserAvailabilityPolicy(itemIDs: ["file"], policy: .cloudOnly)
        summary = try await reader.pendingTransferSummary()
        pinned = try await reader.pinnedDownloadProgress()
        XCTAssertEqual(summary.totalFiles, 0)
        XCTAssertEqual(pinned.totalFiles, 0)
    }

    func testMixedDirectionsDeduplicatePinnedDownloadsAndKeepFailedWritesPending() async throws {
        let (folder, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        func item(_ id: String, size: Int64) -> RemoteDriveItem {
            RemoteDriveItem(id: id, parentID: "root", name: id, relativePath: id,
                isFolder: false, isRoot: false, isDeleted: false, size: size,
                modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil,
                availabilityPolicy: .keepDownloaded)
        }
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([item("pinned", size: 100), item("zero", size: 0)])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        let pinned = try await store.startTransfer(direction: .download, relativePath: "pinned", totalBytes: 100)
        try await store.updateTransfer(id: pinned, transferredBytes: 40)
        let preview = try await store.startTransfer(direction: .download, relativePath: "preview", totalBytes: 200)
        try await store.updateTransfer(id: preview, transferredBytes: 50)
        let failedDownload = try await store.startTransfer(direction: .download, relativePath: "failed-download", totalBytes: 300)
        try await store.updateTransfer(id: failedDownload, transferredBytes: 280)
        try await store.failTransfer(id: failedDownload, error: "timeout")
        let upload = try await store.startTransfer(direction: .upload, relativePath: "upload", totalBytes: 500)
        try await store.updateTransfer(id: upload, transferredBytes: 120)
        let failedUpload = try await store.startTransfer(direction: .upload, relativePath: "failed-upload", totalBytes: 10_000)
        try await store.updateTransfer(id: failedUpload, transferredBytes: 10_000)
        try await store.failTransfer(id: failedUpload, error: "server commit not confirmed")
        let complete = try await store.startTransfer(direction: .upload, relativePath: "done", totalBytes: 900)
        try await store.completeTransfer(id: complete, transferredBytes: 900)
        let cancelled = try await store.startTransfer(direction: .download, relativePath: "cancelled", totalBytes: 800)
        try await store.failTransfer(id: cancelled, error: CancellationError())

        let reader = try await MetadataStore.open(databaseURL: folder.appendingPathComponent("metadata.sqlite"), readOnly: true)
        let summary = try await reader.pendingTransferSummary()
        XCTAssertEqual(summary.downloadFiles, 4, "In-flight retained-local file is not counted twice; zero-byte file still counts")
        XCTAssertEqual(summary.downloadBytes, 510)
        XCTAssertEqual(summary.uploadFiles, 2)
        XCTAssertEqual(summary.uploadBytes, 10_380, "Failed upload bytes sent are not a confirmed remote commit")
        XCTAssertEqual(summary.failedFiles, 2)
        XCTAssertEqual(summary.totalFiles, 6)
        _ = try await store.recordVerifiedLocalFiles(["zero"])
        let afterMaterialization = try await reader.pendingTransferSummary()
        XCTAssertEqual(afterMaterialization.downloadFiles, 3)
    }

    func testPrunedFailureRemainsPendingUntilNewerAttemptCompletes() async throws {
        let (folder, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let base = Date()
        let failed = try await store.startTransfer(direction: .upload, relativePath: "old.bin", totalBytes: 100, now: base)
        try await store.failTransfer(id: failed, error: "SSL", now: base)
        for index in 0..<220 {
            let now = base.addingTimeInterval(Double(index + 1))
            let id = try await store.startTransfer(direction: .upload, relativePath: "done-\(index)", totalBytes: 10, now: now)
            try await store.completeTransfer(id: id, transferredBytes: 10, now: now)
        }
        let before = try await store.pendingTransferSummary()
        XCTAssertEqual(before.uploadFiles, 1)
        XCTAssertEqual(before.uploadBytes, 100)
        let retry = try await store.startTransfer(direction: .upload, relativePath: "OLD.bin", totalBytes: 100, now: base.addingTimeInterval(300))
        try await store.completeTransfer(id: retry, transferredBytes: 100, now: base.addingTimeInterval(301))
        let after = try await store.pendingTransferSummary()
        XCTAssertEqual(after.totalFiles, 0, "A newer success, including a path-case alias, supersedes stale failure")
        XCTAssertEqual(after.totalBytes, 0)
        XCTAssertEqual(after.failedFiles, 0)
    }

    func testFailedForegroundReadStaysInActivityWithoutQueuingAnotherDownload() async throws {
        let (folder, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = try await store.startTransfer(direction: .download, relativePath: "preview.rar",
                                               totalBytes: 128, requestSource: .fileViewer)
        let active = try await store.pendingTransferSummary()
        XCTAssertEqual(active.downloadBytes, 128)
        try await store.failTransfer(id: id, error: "proxy connection failed")
        let pending = try await store.pendingTransferSummary()
        let history = try await store.recentTransfers(direction: .download, limit: 2)
        XCTAssertEqual(pending.totalFiles, 0)
        XCTAssertEqual(history.first?.id, id)
        XCTAssertEqual(history.first?.status, .failed)
    }

    func testZeroRemainingBytesDoNotHideAnUncommittedActiveUpload() async throws {
        let (folder, store) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let upload = try await store.startTransfer(direction: .upload, relativePath: "upload", totalBytes: 10)
        try await store.updateTransfer(id: upload, transferredBytes: 50)
        let summary = try await store.pendingTransferSummary()
        XCTAssertEqual(summary.uploadFiles, 1)
        XCTAssertEqual(summary.uploadBytes, 0)
    }
}
