import XCTest
@testable import BinDriveCore

final class TransferProgressTests: XCTestCase {
    func testRequestSourceSurvivesReopenAndHistoryPruning() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("metadata.sqlite")
        let store = try MetadataStore(databaseURL: url)
        let id = try await store.startTransfer(direction: .download, relativePath: "background.pdf", totalBytes: 10,
                                               requestSource: .system)
        let active = try await store.activeTransfers()
        XCTAssertEqual(active.first?.requestSource, .system)
        try await store.failTransfer(id: id, error: "远端哈希校验失败：超时")
        // Historical retention must not remove source from persistent current state.
        for n in 0..<205 {
            let other = try await store.startTransfer(direction: .upload, relativePath: "file-\(n)", totalBytes: 1)
            try await store.completeTransfer(id: other, transferredBytes: 1)
        }
        let reader = try MetadataStore(databaseURL: url, readOnly: true)
        let current = try await reader.transfersForFileProviderBadges(includeCompleted: false)
        let failure = try XCTUnwrap(current.first { $0.id == id })
        XCTAssertEqual(failure.requestSource, .system)
        XCTAssertFalse(failure.requiresAttention)
        XCTAssertTrue(failure.errorMessage?.contains("远端哈希校验") == true)
        let manual = try await store.startTransfer(direction: .download, relativePath: "manual.pdf", totalBytes: 1,
                                                   requestSource: .keepDownloaded)
        try await store.failTransfer(id: manual, error: "failed")
        let recent = try await reader.recentTransfers(direction: .download, limit: 10)
        XCTAssertTrue(try XCTUnwrap(recent.first { $0.id == manual }).requiresAttention)
    }

    func testFinishedOnDemandFailureLeavesGlobalWorkButStaysInHistory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MetadataStore(databaseURL: dir.appendingPathComponent("metadata.sqlite"))
        let id = try await store.startTransfer(direction: .download, relativePath: "old.rar",
                                                totalBytes: 20, requestSource: .fileViewer)
        try await store.failTransfer(id: id, error: "offline")
        let recent = try await store.transfersForFileProviderBadges(includeCompleted: false)
        XCTAssertEqual(recent.map(\.id), [id])
        let aged = try await store.transfersForFileProviderBadges(since: .distantFuture, includeCompleted: false)
        XCTAssertTrue(aged.isEmpty)
        let history = try await store.recentTransfers(direction: .download, limit: 1)
        XCTAssertEqual(history.first?.id, id)
        XCTAssertEqual(history.first?.status, .failed)
    }

    func testRequestClassificationDoesNotInventManualClicks() {
        XCTAssertEqual(DownloadRequestSource.classify(isSystem: true, isFileViewer: false, keepDownloaded: false), .system)
        XCTAssertEqual(DownloadRequestSource.classify(isSystem: true, isFileViewer: true, keepDownloaded: false), .fileViewer)
        XCTAssertEqual(DownloadRequestSource.classify(isSystem: false, isFileViewer: false, keepDownloaded: false), .application)
        XCTAssertEqual(DownloadRequestSource.classify(isSystem: true, isFileViewer: false, keepDownloaded: true), .keepDownloaded)
    }

    func testCloudOnlyMigrationExcludesActivePinnedAndNeverDownloadedItems() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        for (id, policy) in [("cloud", AvailabilityPolicy.cloudOnly), ("active", .cloudOnly),
                             ("pinned", .keepDownloaded), ("untouched", .cloudOnly)] {
            try await store.applyRemoteCreation(RemoteDriveItem(id: id, parentID: "root", name: id,
                relativePath: id, isFolder: false, isRoot: false, isDeleted: false, size: 10,
                modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil, availabilityPolicy: policy))
            if id != "untouched" {
                let transfer = try await store.startTransfer(direction: .download, relativePath: id, totalBytes: 10)
                if id != "active" { try await store.completeTransfer(id: transfer, transferredBytes: 10) }
            }
        }
        let ids = try await store.cloudOnlyDownloadPolicyMigrationCandidates()
        XCTAssertEqual(ids, ["cloud"])
    }

    func testProgressBurstIsBoundedBeforeSchedulingWork() {
        let gate = TransferProgressGate()
        var admitted = 0
        for n in 0...5_000 {
            if gate.shouldReport(bytes: Int64(n), total: 5_000, now: Double(n) / 1_000) { admitted += 1 }
        }
        XCTAssertLessThanOrEqual(admitted, 22)
        XCTAssertGreaterThanOrEqual(admitted, 20)
    }

    func testCompletionBypassesIntervalWithoutDuplicateOrRegressingBytes() {
        let gate = TransferProgressGate()
        XCTAssertTrue(gate.shouldReport(bytes: 0, total: 100, now: 0))
        XCTAssertFalse(gate.shouldReport(bytes: 10, total: 100, now: 0.01))
        XCTAssertTrue(gate.shouldReport(bytes: 100, total: 100, now: 0.02))
        XCTAssertFalse(gate.shouldReport(bytes: 100, total: 100, now: 1))
        XCTAssertFalse(gate.shouldReport(bytes: 99, total: 100, now: 2))
    }

    func testDeadOwnerRecoveryPreservesSlowLiveTransfersAndCompletedHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("metadata.sqlite")
        let store = try MetadataStore(databaseURL: url)
        let id = try await store.startTransfer(direction: .upload, relativePath: "large.bin", totalBytes: 100)
        try await store.updateTransfer(id: id, transferredBytes: 40)
        let completed = try await store.startTransfer(direction: .upload, relativePath: "done.bin", totalBytes: 1)
        try await store.completeTransfer(id: completed, transferredBytes: 1)
        let reopened = try MetadataStore(databaseURL: url)
        let liveCount = try await reopened.reconcileInterruptedTransfers(now: Date().addingTimeInterval(7200), processIsAlive: { _ in true })
        XCTAssertEqual(liveCount, 0)
        let deadCount = try await reopened.reconcileInterruptedTransfers(processIsAlive: { _ in false })
        XCTAssertEqual(deadCount, 1)
        let records = try await reopened.recentTransfers(direction: .upload, limit: 10)
        XCTAssertEqual(records.first(where: { $0.id == id })?.status, .failed)
        XCTAssertEqual(records.first(where: { $0.id == id })?.transferredBytes, 40)
        XCTAssertEqual(records.first(where: { $0.id == completed })?.status, .completed)
    }

    func testFileProviderDownloadProgressReportsBytesAndOperationKind() {
        let progress = Progress(totalUnitCount: 1)
        let fileURL = URL(fileURLWithPath: "/tmp/BinDrive-progress.bin")

        FileOperationProgress.configureDownload(
            progress,
            totalBytes: 512 * 1_024 * 1_024,
            fileURL: fileURL
        )
        XCTAssertEqual(progress.kind, .file)
        XCTAssertEqual(progress.fileOperationKind, .downloading)
        XCTAssertEqual(progress.fileTotalCount, 1)
        XCTAssertEqual(progress.fileCompletedCount, 0)
        XCTAssertEqual(progress.fileURL, fileURL)
        XCTAssertEqual(progress.totalUnitCount, 512 * 1_024 * 1_024)

        FileOperationProgress.updateDownload(
            progress,
            completedBytes: 128 * 1_024 * 1_024,
            totalBytes: 512 * 1_024 * 1_024
        )
        XCTAssertEqual(progress.completedUnitCount, 128 * 1_024 * 1_024)
        XCTAssertEqual(progress.fractionCompleted, 0.25, accuracy: 0.0001)

        FileOperationProgress.completeDownload(progress, totalBytes: 512 * 1_024 * 1_024)
        XCTAssertEqual(progress.completedUnitCount, progress.totalUnitCount)
        XCTAssertEqual(progress.fileCompletedCount, 1)
    }

    func testZeroByteFileProviderDownloadProgressCompletes() {
        let progress = Progress(totalUnitCount: 1)
        FileOperationProgress.configureDownload(progress, totalBytes: 0)
        FileOperationProgress.completeDownload(progress, totalBytes: 0)

        XCTAssertEqual(progress.totalUnitCount, 1)
        XCTAssertEqual(progress.completedUnitCount, 1)
        XCTAssertEqual(progress.fileCompletedCount, 1)
    }

    func testFileProviderUploadProgressReportsBytesAndOperationKind() {
        let progress = Progress(totalUnitCount: 1)
        let fileURL = URL(fileURLWithPath: "/tmp/BinDrive-upload.bin")

        FileOperationProgress.configureUpload(
            progress,
            totalBytes: 256 * 1_024 * 1_024,
            fileURL: fileURL
        )
        XCTAssertEqual(progress.kind, .file)
        XCTAssertEqual(progress.fileOperationKind, .uploading)
        XCTAssertEqual(progress.fileTotalCount, 1)
        XCTAssertEqual(progress.fileCompletedCount, 0)
        XCTAssertEqual(progress.fileURL, fileURL)
        XCTAssertEqual(progress.totalUnitCount, 256 * 1_024 * 1_024)

        FileOperationProgress.updateUpload(
            progress,
            completedBytes: 64 * 1_024 * 1_024,
            totalBytes: 256 * 1_024 * 1_024
        )
        XCTAssertEqual(progress.completedUnitCount, 64 * 1_024 * 1_024)
        XCTAssertEqual(progress.fractionCompleted, 0.25, accuracy: 0.0001)

        FileOperationProgress.completeUpload(progress, totalBytes: 256 * 1_024 * 1_024)
        XCTAssertEqual(progress.completedUnitCount, progress.totalUnitCount)
        XCTAssertEqual(progress.fileCompletedCount, 1)
    }

    func testZeroByteFileProviderUploadProgressCompletes() {
        let progress = Progress(totalUnitCount: 1)
        FileOperationProgress.configureUpload(progress, totalBytes: 0)
        FileOperationProgress.completeUpload(progress, totalBytes: 0)

        XCTAssertEqual(progress.totalUnitCount, 1)
        XCTAssertEqual(progress.completedUnitCount, 1)
        XCTAssertEqual(progress.fileCompletedCount, 1)
    }

    func testPendingUploadIsPromotedAtomicallyAndNeverBecomesARemoteRowFirst() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))

        try await store.createPendingUpload(
            id: "pending-1", parentID: "nas-root", name: "a.bin",
            relativePath: "a.bin", size: 100)
        let prematureRemote = try await store.item(id: "pending-1")
        XCTAssertNil(prematureRemote)
        var pending = try await store.pendingUpload(id: "pending-1")
        XCTAssertEqual(pending?.status, .active)
        XCTAssertEqual(pending?.transferredBytes, 0)

        try await store.updatePendingUpload(id: "pending-1", transferredBytes: 40, totalBytes: 100)
        pending = try await store.pendingUpload(id: "pending-1")
        XCTAssertEqual(pending?.transferredBytes, 40)
        XCTAssertEqual(pending?.fractionCompleted ?? 0, 0.4, accuracy: 0.0001)

        let remote = RemoteDriveItem(
            id: "remote-1", parentID: "nas-root", name: "a.bin", relativePath: "a.bin",
            isFolder: false, isRoot: false, isDeleted: false, size: 100,
            modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        _ = try await store.applyNASCreation(remote, pendingUploadID: "pending-1")
        let promoted = try await store.pendingUpload(id: "pending-1")
        let promotedRemote = try await store.item(id: "remote-1")
        XCTAssertNil(promoted)
        XCTAssertNotNil(promotedRemote)
    }

    func testPendingUploadFailureStaysVisibleAndTerminalRowsCanBePruned() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))

        try await store.createPendingUpload(
            id: "failed-pending", parentID: "nas-root", name: "b.bin",
            relativePath: "b.bin", size: 50)
        try await store.failPendingUpload(id: "failed-pending", error: "quota")
        let failed = try await store.pendingUpload(id: "failed-pending")
        XCTAssertEqual(failed?.status, .failed)
        XCTAssertEqual(failed?.errorMessage, "quota")

        try await store.createPendingUpload(
            id: "active-pending", parentID: "nas-root", name: "c.bin",
            relativePath: "c.bin", size: 50)
        try await store.createPendingUpload(
            id: "cancelled-pending", parentID: "nas-root", name: "d.bin",
            relativePath: "d.bin", size: 50)
        try await store.cancelPendingUpload(id: "cancelled-pending")
        let cancelled = try await store.pendingUpload(id: "cancelled-pending")
        XCTAssertEqual(cancelled?.status, .cancelled)

        let pruned = try await store.prunePendingUploads(olderThan: Date().addingTimeInterval(60))
        XCTAssertEqual(pruned, 2)
        let prunedFailed = try await store.pendingUpload(id: "failed-pending")
        let prunedCancelled = try await store.pendingUpload(id: "cancelled-pending")
        let survivingActive = try await store.pendingUpload(id: "active-pending")
        XCTAssertNil(prunedFailed)
        XCTAssertNil(prunedCancelled)
        XCTAssertEqual(survivingActive?.status, .active)
    }

    func testStaleActivePendingUploadIsReconciledAndCanBePruned() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))

        try await store.createPendingUpload(
            id: "stale-pending", parentID: "nas-root", name: "stale.bin",
            relativePath: "stale.bin", size: 10, now: Date(timeIntervalSince1970: 0))
        let reconciled = try await store.reconcileStalePendingUploads(
            olderThan: Date(timeIntervalSince1970: 1), now: Date(timeIntervalSince1970: 2))
        XCTAssertEqual(reconciled, 1)
        let stale = try await store.pendingUpload(id: "stale-pending")
        XCTAssertEqual(stale?.status, .failed)
        let pruned = try await store.prunePendingUploads(olderThan: Date(timeIntervalSince1970: 3))
        XCTAssertEqual(pruned, 1)
    }

    func testCreationDateSurvivesStagingRefreshAndBatchLookup() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let created = Date(timeIntervalSince1970: 1_700_000_321)
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "root", cTag: "root", quickXorHash: nil)
        let file = RemoteDriveItem(
            id: "file", parentID: "root", name: "a.bin", relativePath: "a.bin",
            isFolder: false, isRoot: false, isDeleted: false, size: 10,
            modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil,
            createdAt: created)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, file])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        let dates = try await store.creationDates(itemIDs: ["file", "missing"])
        XCTAssertEqual(dates["file"], created)
        XCTAssertNil(dates["missing"])
    }

    func testTransferHistoryPersistsProgressCompletionAndRecentOrder() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveTransferTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("metadata.sqlite")
        let base = Date().addingTimeInterval(-10)
        let store = try MetadataStore(databaseURL: databaseURL)
        let firstID = try await store.startTransfer(
            direction: .upload,
            relativePath: "Work/first.txt",
            totalBytes: 100,
            now: base
        )
        try await store.updateTransfer(
            id: firstID,
            transferredBytes: 40,
            now: base.addingTimeInterval(1)
        )
        try await store.completeTransfer(
            id: firstID,
            transferredBytes: 100,
            now: base.addingTimeInterval(2)
        )
        let secondID = try await store.startTransfer(
            direction: .upload,
            relativePath: "Work/second.txt",
            totalBytes: 200,
            now: base.addingTimeInterval(3)
        )

        let reopened = try MetadataStore(databaseURL: databaseURL)
        let records = try await reopened.recentTransfers(direction: .upload, limit: 5)
        XCTAssertEqual(records.map(\.id), [secondID, firstID])
        XCTAssertEqual(records[0].status, .active)
        XCTAssertEqual(records[1].status, .completed)
        XCTAssertEqual(records[1].transferredBytes, 100)
        XCTAssertEqual(records[1].relativePath, "Work/first.txt")
    }

    func testActiveTransfersAreReadWithoutMutatingHistory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveActiveTransferTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let activeID = try await store.startTransfer(
            direction: .download,
            relativePath: "Parent/Child/file.bin",
            totalBytes: 512
        )
        let completeID = try await store.startTransfer(
            direction: .upload,
            relativePath: "done.txt",
            totalBytes: 8
        )
        try await store.completeTransfer(id: completeID, transferredBytes: 8)

        let firstRead = try await store.activeTransfers(limit: 10)
        let secondRead = try await store.activeTransfers(limit: 10)
        XCTAssertEqual(firstRead.map(\.id), [activeID])
        XCTAssertEqual(secondRead, firstRead)
        XCTAssertEqual(firstRead.first?.relativePath, "Parent/Child/file.bin")

        let history = try await store.recentTransfers(direction: .download, limit: 10)
        XCTAssertEqual(history.first?.status, .active)
    }

    func testNamespaceActivityHistoryPersistsRenameDeleteAndLimit() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveNamespaceActivityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("metadata.sqlite")
        let base = Date().addingTimeInterval(-10)
        let store = try MetadataStore(databaseURL: databaseURL)

        let renameID = try await store.startNamespaceActivity(
            kind: .rename,
            relativePath: "Work/旧名称.txt",
            previousPath: "Work/旧名称.txt",
            now: base
        )
        try await store.completeNamespaceActivity(
            id: renameID,
            relativePath: "Work/新名称.txt",
            now: base.addingTimeInterval(1)
        )
        let deleteID = try await store.startNamespaceActivity(
            kind: .delete,
            relativePath: "Work/待删除.txt",
            now: base.addingTimeInterval(2)
        )
        try await store.failNamespaceActivity(
            id: deleteID,
            error: "没有权限",
            now: base.addingTimeInterval(3)
        )

        let reopened = try MetadataStore(databaseURL: databaseURL)
        let records = try await reopened.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(records.map(\.id), [deleteID, renameID])
        XCTAssertEqual(records[0].kind, .delete)
        XCTAssertEqual(records[0].status, .failed)
        XCTAssertEqual(records[0].errorMessage, "没有权限")
        XCTAssertEqual(records[1].kind, .rename)
        XCTAssertEqual(records[1].status, .completed)
        XCTAssertEqual(records[1].previousPath, "Work/旧名称.txt")
        XCTAssertEqual(records[1].relativePath, "Work/新名称.txt")
        let limitedRecords = try await reopened.recentNamespaceActivities(limit: 1)
        XCTAssertEqual(limitedRecords.map(\.id), [deleteID])
    }

    func testKernelActivityRetryRetainsOneRowAndCannotReopenConfirmedWork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let upload = try await store.startTransfer(direction: .upload, relativePath: "file", totalBytes: 8, operationID: "u1")
        try await store.failTransfer(id: upload, error: NASActivityMessage.waitingForRetry + " · 离线")
        let pending = try await store.recentTransfers(direction: .upload, limit: 10)
        XCTAssertTrue(pending[0].isWaitingForRetry)
        XCTAssertFalse(pending[0].requiresAttention)
        let uploadRetry = try await store.startTransfer(direction: .upload, relativePath: "file", totalBytes: 8, operationID: "u1")
        XCTAssertEqual(upload, uploadRetry)
        try await store.completeTransfer(id: upload, transferredBytes: 8)
        _ = try await store.startTransfer(direction: .upload, relativePath: "file", totalBytes: 8, operationID: "u1")
        let uploads = try await store.recentTransfers(direction: .upload, limit: 10)
        XCTAssertEqual(uploads.map(\.status), [.completed])
        XCTAssertEqual(uploads.first?.transferredBytes, 8)

        let rename = try await store.startNamespaceActivity(kind: .rename, relativePath: "new", previousPath: "old", operationID: "r1")
        try await store.failNamespaceActivity(id: rename, error: NASActivityMessage.waitingForRetry + " · 离线")
        _ = try await store.startNamespaceActivity(kind: .rename, relativePath: "new", previousPath: "old", operationID: "r1")
        try await store.completeNamespaceActivity(id: rename)
        _ = try await store.startNamespaceActivity(kind: .rename, relativePath: "new", previousPath: "old", operationID: "r1")
        let changes = try await store.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(changes.map(\.status), [.completed])
        XCTAssertEqual(changes.first?.previousPath, "old")
    }

    func testClearFinishedActivityHistoryKeepsActiveRows() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveClearActivityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))

        let completedID = try await store.startTransfer(direction: .download, relativePath: "done.txt", totalBytes: 8)
        try await store.completeTransfer(id: completedID, transferredBytes: 8)
        let failedID = try await store.startTransfer(direction: .upload, relativePath: "failed.txt", totalBytes: 8)
        try await store.failTransfer(id: failedID, error: "网络中断")
        let activeID = try await store.startTransfer(direction: .download, relativePath: "active.bin", totalBytes: 100)
        let activityID = try await store.startNamespaceActivity(kind: .delete, relativePath: "Work/旧文件.txt")
        try await store.completeNamespaceActivity(id: activityID)
        let activeActivityID = try await store.startNamespaceActivity(kind: .rename, relativePath: "Work/进行中.txt")

        let removed = try await store.clearFinishedActivityHistory()
        XCTAssertEqual(removed, 3)
        let removedAgain = try await store.clearFinishedActivityHistory()
        XCTAssertEqual(removedAgain, 0)

        let downloads = try await store.recentTransfers(direction: .download, limit: 10)
        XCTAssertEqual(downloads.map(\.id), [activeID])
        XCTAssertEqual(downloads.first?.status, .active)
        let uploads = try await store.recentTransfers(direction: .upload, limit: 10)
        XCTAssertTrue(uploads.isEmpty)
        let activities = try await store.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(activities.map(\.id), [activeActivityID])
        XCTAssertEqual(activities.first?.status, .active)
    }

    func testDeadNamespaceActivityIsRecoveredWithoutChangingCompletedRows() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveNamespaceRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let completedID = try await store.startNamespaceActivity(
            kind: .delete,
            relativePath: "Work/完成.txt"
        )
        try await store.completeNamespaceActivity(id: completedID)
        let interruptedID = try await store.startNamespaceActivity(
            kind: .rename,
            relativePath: "Work/中断.txt"
        )

        let recovered = try await store.reconcileInterruptedNamespaceActivities(processIsAlive: { _ in false })
        XCTAssertEqual(recovered, 1)
        let records = try await store.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(records.first(where: { $0.id == completedID })?.status, .completed)
        XCTAssertEqual(records.first(where: { $0.id == interruptedID })?.status, .failed)
    }
}

extension TransferProgressTests {
    func testCurrentStateSurvivesHistoryPruningClearingAndRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("state.sqlite")
        let store = try MetadataStore(databaseURL: url)
        let failed = try await store.startTransfer(direction: .download, relativePath: "unresolved", totalBytes: 10, now: Date(timeIntervalSince1970: 1))
        try await store.failTransfer(id: failed, error: "offline", now: Date(timeIntervalSince1970: 2))
        let active = try await store.startTransfer(direction: .upload, relativePath: "still-running", totalBytes: 10)
        for i in 0..<220 {
            let id = try await store.startTransfer(direction: .download, relativePath: "done-\(i)", totalBytes: 1)
            try await store.completeTransfer(id: id, transferredBytes: 1)
        }
        _ = try await store.clearFinishedActivityHistory()
        let reopened = try MetadataStore(databaseURL: url)
        let current = try await reopened.transfersForFileProviderBadges()
        XCTAssertEqual(current.first { $0.id == failed }?.status, .failed)
        XCTAssertEqual(current.first { $0.id == active }?.status, .active)
        XCTAssertEqual(FileProviderActivityResolver.resolve(relativePath: "unresolved", isFolder: false, transfers: current), .downloadFailed("offline"))
    }

    func testLateOldCompletionCannotClearNewFailureOrOppositeDirection() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MetadataStore(databaseURL: dir.appendingPathComponent("state.sqlite"))
        let old = try await store.startTransfer(direction: .download, relativePath: "same", totalBytes: 1)
        let new = try await store.startTransfer(direction: .download, relativePath: "same", totalBytes: 1)
        try await store.failTransfer(id: new, error: "new failure")
        _ = try await store.startTransfer(direction: .upload, relativePath: "same", totalBytes: 1)
        try await store.completeTransfer(id: old, transferredBytes: 1)
        let current = try await store.transfersForFileProviderBadges()
        XCTAssertEqual(current.count, 2)
        XCTAssertEqual(FileProviderActivityResolver.resolve(relativePath: "same", isFolder: false, transfers: current), .downloadFailed("new failure"))
        let retry = try await store.startTransfer(direction: .download, relativePath: "same", totalBytes: 1)
        try await store.completeTransfer(id: retry, transferredBytes: 1)
        let resolved = try await store.transfersForFileProviderBadges()
        XCTAssertEqual(FileProviderActivityResolver.resolve(relativePath: "same", isFolder: false, transfers: resolved), .uploading)
    }

    func testCurrentStateIsNotTruncatedAt512Records() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MetadataStore(databaseURL: dir.appendingPathComponent("state.sqlite"))
        for i in 0..<520 {
            _ = try await store.startTransfer(direction: .download, relativePath: "file-\(i)", totalBytes: 1)
        }
        let current = try await store.transfersForFileProviderBadges()
        XCTAssertEqual(current.filter { $0.status == .active }.count, 520)
    }
}

extension TransferProgressTests {
    func testDownloadCancellationIsNotFailureButUploadCancellationRemainsVisible() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MetadataStore(databaseURL: dir.appendingPathComponent("state.sqlite"))
        let download = try await store.startTransfer(direction: .download, relativePath: "download", totalBytes: 1)
        let upload = try await store.startTransfer(direction: .upload, relativePath: "upload", totalBytes: 1)
        try await store.failTransfer(id: download, error: CancellationError())
        try await store.failTransfer(id: upload, error: URLError(.cancelled))
        let current = try await store.transfersForFileProviderBadges()
        XCTAssertEqual(current.first { $0.id == download }?.status, .cancelled)
        XCTAssertEqual(current.first { $0.id == upload }?.status, .failed)
        XCTAssertEqual(FileProviderActivityResolver.resolve(relativePath: "download", isFolder: false, transfers: current), .idle)
    }
}
