import XCTest
import SQLite3
@testable import BinDriveCore

final class NASOnlyTests: XCTestCase {
    func testClientIndexQueueDiscoversChildrenPersistsProgressAndResetsWithRoot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveClientIndex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "NAS", relativePath: "",
                                   isFolder: true, isRoot: true, isDeleted: false, size: 0,
                                   modifiedAt: nil, eTag: "1", cTag: "1", quickXorHash: nil)
        let folder = RemoteDriveItem(id: "folder", parentID: "root", name: "Work", relativePath: "Work",
                                     isFolder: true, isRoot: false, isDeleted: false, size: 0,
                                     modifiedAt: nil, eTag: "1", cTag: "1", quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive://client-index")!, rootID: "root")
        try await store.seedClientIndexQueue()
        let first = try await store.reserveClientIndexCandidate()
        XCTAssertEqual(first?.remoteID, "root")
        try await store.deferClientIndexCandidate(remoteID: "root", now: Date(timeIntervalSince1970: 1_000))
        let deferred = try await store.reserveClientIndexCandidate(now: Date(timeIntervalSince1970: 1_010))
        XCTAssertEqual(deferred?.remoteID, "folder")
        try await store.finishClientIndexCandidate(remoteID: "folder")
        let retried = try await store.reserveClientIndexCandidate(now: Date(timeIntervalSince1970: 1_061))
        XCTAssertEqual(retried?.remoteID, "root")
        try await store.finishClientIndexCandidate(remoteID: "root")
        let second = try await store.reserveClientIndexCandidate()
        XCTAssertNil(second)
        let progress = try await store.clientIndexProgress()
        XCTAssertEqual(progress.completed, 2)
        XCTAssertEqual(progress.total, 2)
        let next = try await store.reserveClientIndexCandidate()
        XCTAssertNil(next)
        let deletedFolder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Work", relativePath: "Work",
            isFolder: true, isRoot: false, isDeleted: true, size: 0,
            modifiedAt: nil, eTag: "1", cTag: "1", quickXorHash: nil
        )
        _ = try await store.commitIncrementalRefresh(
            deltaLink: URL(string: "bindrive://client-index-deleted")!,
            rootID: nil, changedItems: [deletedFolder]
        )
        try await store.pruneClientIndexQueue()
        let pruned = try await store.clientIndexProgress()
        XCTAssertEqual(pruned.total, 1)
        try await store.resetForSyncRootChange()
        let cleared = try await store.clientIndexProgress()
        XCTAssertEqual(cleared.total, 0)
    }

    func testRemoteNameSearchRanksNamePrefixAndEscapesWildcards() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveSearch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let items = [
            RemoteDriveItem(id: "root", parentID: nil, name: "NAS", relativePath: "", isFolder: true, isRoot: true,
                            isDeleted: false, size: 0, modifiedAt: nil, eTag: "1", cTag: "1", quickXorHash: nil),
            RemoteDriveItem(id: "a", parentID: "root", name: "会议资料", relativePath: "3-Work/会议资料", isFolder: true,
                            isRoot: false, isDeleted: false, size: 0, modifiedAt: nil, eTag: "1", cTag: "1", quickXorHash: nil),
            RemoteDriveItem(id: "b", parentID: "root", name: "预算_100%.xlsx", relativePath: "财务/预算_100%.xlsx", isFolder: false,
                            isRoot: false, isDeleted: false, size: 3, modifiedAt: nil, eTag: "1", cTag: "1", quickXorHash: nil)
        ]
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging(items)
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive://test")!, rootID: "root")
        let meetingResults = try await store.searchRemoteNames("会议")
        let wildcardResults = try await store.searchRemoteNames("_100%")
        XCTAssertEqual(meetingResults.map(\.id), ["a"])
        XCTAssertEqual(wildcardResults.map(\.id), ["b"])
    }

    func testRecentTransfersReturnsOnlyLatestAttemptForSamePath() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveTransfers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let old = try await store.startTransfer(direction: .upload, relativePath: "Work/报告.pptx", totalBytes: 10,
                                                now: Date(timeIntervalSince1970: 10))
        try await store.failTransfer(id: old, error: "失败", now: Date(timeIntervalSince1970: 11))
        let latest = try await store.startTransfer(direction: .upload, relativePath: "Work/报告.pptx", totalBytes: 10,
                                                   now: Date(timeIntervalSince1970: 12))
        try await store.failTransfer(id: latest, error: "再次失败", now: Date(timeIntervalSince1970: 13))
        let records = try await store.recentTransfers(direction: .upload, limit: 10)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.id, latest)
    }

    func testNASRemoteItemsDefaultToCloudOnlyWhenSpecifiedByBackend() {
        let item = RemoteDriveItem(
            id: "nas-file", parentID: "nas-root", name: "report.ofd",
            relativePath: "report.ofd", isFolder: false, isRoot: false,
            isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1",
            cTag: "v1", quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        XCTAssertEqual(item.availabilityPolicy, .cloudOnly)
        XCTAssertTrue(item.availabilityPolicy.requiresInitialEviction)
    }

    func testResetForSyncRootChangeClearsItemsButKeepsTransferHistory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveSyncRootReset-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let items = [
            RemoteDriveItem(id: "root", parentID: nil, name: "NAS", relativePath: "", isFolder: true, isRoot: true,
                            isDeleted: false, size: 0, modifiedAt: nil, eTag: "1", cTag: "1", quickXorHash: nil),
            RemoteDriveItem(id: "a", parentID: "root", name: "a.txt", relativePath: "a.txt", isFolder: false,
                            isRoot: false, isDeleted: false, size: 3, modifiedAt: nil, eTag: "1", cTag: "1", quickXorHash: nil)
        ]
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging(items)
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive://test")!, rootID: "root")
        let transfer = try await store.startTransfer(direction: .download, relativePath: "a.txt", totalBytes: 3,
                                                     now: Date(timeIntervalSince1970: 10))
        try await store.completeTransfer(id: transfer, transferredBytes: 3, now: Date(timeIntervalSince1970: 11))
        let rootBeforeReset = try await store.rootID()
        XCTAssertNotNil(rootBeforeReset)

        try await store.resetForSyncRootChange()

        let rootAfterReset = try await store.rootID()
        XCTAssertNil(rootAfterReset)
        let remaining = try await store.searchRemoteNames("a.txt")
        XCTAssertTrue(remaining.isEmpty)
        let history = try await store.recentTransfers(direction: .download, limit: 10)
        XCTAssertEqual(history.count, 1)
    }

    func testCloudOnlyBaselineClearsPinsAndPendingActions() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveNASBaseline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "nas-root", parentID: nil, name: "NAS", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "root", cTag: "root", quickXorHash: nil,
            availabilityPolicy: .cloudOnly
        )
        let folder = RemoteDriveItem(
            id: "folder", parentID: "nas-root", name: "Work", relativePath: "Work",
            isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "folder", cTag: "folder", quickXorHash: nil,
            availabilityPolicy: .cloudOnly
        )
        let file = RemoteDriveItem(
            id: "file", parentID: "folder", name: "a.txt", relativePath: "Work/a.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 1,
            modifiedAt: nil, eTag: "file", cTag: "file", quickXorHash: nil,
            availabilityPolicy: .cloudOnly
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, file])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "bindrive-nas://test")!, rootID: "nas-root"
        )
        try await store.setUserAvailabilityPolicy(itemIDs: ["folder"], policy: .keepDownloaded)
        let pendingBeforeReset = try await store.pendingKeepDownloadedActionIDs()
        XCTAssertEqual(pendingBeforeReset, ["folder"])

        let resetCount = try await store.resetAllAvailabilityToCloudOnly()
        XCTAssertEqual(resetCount, 2)
        let resetFolder = try await store.item(id: "folder")
        let resetFile = try await store.item(id: "file")
        let pending = try await store.pendingKeepDownloadedActionIDs()
        let overrides = try await store.userAvailabilityOverrideIDs(policy: .keepDownloaded)
        XCTAssertEqual(resetFolder?.availabilityPolicy, .cloudOnly)
        XCTAssertEqual(resetFile?.availabilityPolicy, .cloudOnly)
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(overrides.isEmpty)
    }

    func testFileProviderPolicyMappingSupportsCloudAndPinnedStates() {
        XCTAssertEqual(AvailabilityPolicy.cloudOnly.contentPolicyRawValue, 2)
        XCTAssertEqual(AvailabilityPolicy.keepDownloaded.contentPolicyRawValue, 3)
    }

    func testFileProviderPresentationRevisionAdvancesCatalogOnce() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDrivePresentationRevision-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let before = try await store.changeRevision()

        let firstAdvance = try await store.ensureFileProviderPresentationRevision(1)
        let firstRevision = try await store.changeRevision()
        let duplicateAdvance = try await store.ensureFileProviderPresentationRevision(1)
        let duplicateRevision = try await store.changeRevision()
        let secondAdvance = try await store.ensureFileProviderPresentationRevision(2)
        let secondRevision = try await store.changeRevision()
        XCTAssertTrue(firstAdvance)
        XCTAssertEqual(firstRevision, before + 1)
        XCTAssertFalse(duplicateAdvance)
        XCTAssertEqual(duplicateRevision, before + 1)
        XCTAssertTrue(secondAdvance)
        XCTAssertEqual(secondRevision, before + 2)
    }

    func testNewItemsInheritRecursiveKeepDownloadedPolicy() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveRecursivePin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "NAS", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil,
            availabilityPolicy: .cloudOnly
        )
        let pinned = RemoteDriveItem(
            id: "pinned", parentID: "root", name: "Pinned", relativePath: "Pinned",
            isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil,
            availabilityPolicy: .cloudOnly
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, pinned])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "bindrive-nas://recursive-pin")!, rootID: "root"
        )
        try await store.setUserAvailabilityPolicy(
            itemIDs: ["pinned"], policy: .keepDownloaded
        )

        let newFolder = RemoteDriveItem(
            id: "new-folder", parentID: "pinned", name: "New", relativePath: "Pinned/New",
            isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil,
            availabilityPolicy: .cloudOnly
        )
        try await store.applyRemoteCreation(newFolder)
        let newFile = RemoteDriveItem(
            id: "new-file", parentID: "elsewhere", name: "invoice.ofd",
            relativePath: "Pinned/New/invoice.ofd", isFolder: false, isRoot: false,
            isDeleted: false, size: 42, modifiedAt: nil, eTag: "v1", cTag: "v1",
            quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        _ = try await store.mergeRemoteChildrenForDiscovery(
            [newFile], parentID: "new-folder"
        )

        let storedFolder = try await store.item(id: "new-folder")
        let storedFile = try await store.item(id: "new-file")
        let overrides = try await store.userAvailabilityOverrideIDs(
            policy: .keepDownloaded
        )
        XCTAssertEqual(storedFolder?.availabilityPolicy, .keepDownloaded)
        XCTAssertEqual(storedFile?.availabilityPolicy, .keepDownloaded)
        XCTAssertEqual(overrides, ["pinned"])
        let remainingRepairs = try await store.reconcileRecursiveAvailabilityPolicies()
        XCTAssertTrue(remainingRepairs.isEmpty)
    }

    func testLocalCompletionRequiresMaterializedFilesAndPropagatesToAncestors() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveLocalCompletion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "BinDrive", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: nil, quickXorHash: nil
        )
        let folder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Folder", relativePath: "Folder", isFolder: true,
            isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: "folder-v1", quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        let nested = RemoteDriveItem(
            id: "nested", parentID: "folder", name: "Nested", relativePath: "Folder/Nested", isFolder: true,
            isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: "nested-v1", quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        let first = RemoteDriveItem(
            id: "first", parentID: "nested", name: "first.txt", relativePath: "Folder/Nested/first.txt", isFolder: false,
            isRoot: false, isDeleted: false, size: 10, modifiedAt: nil,
            eTag: "first-v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        let second = RemoteDriveItem(
            id: "second", parentID: "folder", name: "second.txt", relativePath: "Folder/second.txt", isFolder: false,
            isRoot: false, isDeleted: false, size: 20, modifiedAt: nil,
            eTag: "second-v1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, nested, first, second])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "bindrive-nas://local-completion")!, rootID: "root"
        )

        let initialChanges = try await store.replaceLocalMaterializedSet(
            fileIDs: ["first"], directoryIDs: ["folder", "nested"]
        )
        XCTAssertEqual(Set(initialChanges), ["first", "nested", "folder", "root"])
        let partial = try await store.locallyCompleteItemIDs(
            itemIDs: ["folder", "nested", "first", "second"]
        )
        XCTAssertEqual(partial, ["nested", "first"])

        let completedChanges = try await store.replaceLocalMaterializedSet(
            fileIDs: ["first", "second"], directoryIDs: ["folder", "nested"]
        )
        XCTAssertEqual(Set(completedChanges), ["second", "folder", "root"])
        let complete = try await store.locallyCompleteItemIDs(
            itemIDs: ["folder", "nested", "first", "second"]
        )
        XCTAssertEqual(complete, ["folder", "nested", "first", "second"])

        _ = try await store.replaceLocalMaterializedSet(
            fileIDs: ["second"], directoryIDs: ["folder", "nested"]
        )
        let afterEviction = try await store.locallyCompleteItemIDs(
            itemIDs: ["folder", "nested", "first", "second"]
        )
        XCTAssertEqual(afterEviction, ["second"])
    }

    func testVerifiedLocalFileRepairsBadgeAndRemainsReversibleBySystemSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveVerifiedLocal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "NAS", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: nil, quickXorHash: nil
        )
        let file = RemoteDriveItem(
            id: "file", parentID: "root", name: "video.mp4", relativePath: "video.mp4",
            isFolder: false, isRoot: false, isDeleted: false, size: 10,
            modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil,
            availabilityPolicy: .keepDownloaded
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, file])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "bindrive-nas://verified-local")!, rootID: "root"
        )
        let initialCandidates = try await store.localStatusVerificationCandidates()
        XCTAssertEqual(initialCandidates, ["file"])
        let changed = try await store.recordVerifiedLocalFiles(["file"])
        XCTAssertEqual(Set(changed), ["file", "root"])
        let complete = try await store.locallyCompleteItemIDs(itemIDs: ["file"])
        XCTAssertEqual(complete, ["file"])
        let remainingCandidates = try await store.localStatusVerificationCandidates()
        XCTAssertTrue(remainingCandidates.isEmpty)
        let repeatedChanges = try await store.recordVerifiedLocalFiles(["file"])
        XCTAssertTrue(repeatedChanges.isEmpty)
        _ = try await store.replaceLocalMaterializedSet(fileIDs: [], directoryIDs: [])
        let afterEviction = try await store.localStatusVerificationCandidates()
        XCTAssertEqual(afterEviction, ["file"])
    }

    func testRecentUploadAndMoveNominateBadgeVerificationWithoutClaimingLocalBody() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveRecentPresence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "NAS", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: nil, quickXorHash: nil)
        let files = ["uploaded", "moved", "still-uploading", "unrelated"].map {
            RemoteDriveItem(id: $0, parentID: "root", name: $0, relativePath: $0,
                isFolder: false, isRoot: false, isDeleted: false, size: 10, modifiedAt: nil,
                eTag: "v1", cTag: "v1", quickXorHash: nil, availabilityPolicy: .cloudOnly)
        }
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root] + files)
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://recent-presence")!, rootID: "root")

        let uploaded = try await store.startTransfer(direction: .upload, relativePath: "uploaded", totalBytes: 10)
        try await store.completeTransfer(id: uploaded, transferredBytes: 10)
        _ = try await store.startTransfer(direction: .upload, relativePath: "still-uploading", totalBytes: 10)
        let move = try await store.startNamespaceActivity(kind: .move, relativePath: "moved", previousPath: "old-name")
        try await store.completeNamespaceActivity(id: move)

        let candidates = try await store.localStatusVerificationCandidates(recentOnly: true)
        XCTAssertEqual(candidates, ["moved", "uploaded"])
        let initiallyLocal = try await store.locallyCompleteItemIDs(itemIDs: candidates)
        XCTAssertTrue(initiallyLocal.isEmpty, "remote activity must never publish a local badge")
        let revision = try await store.localObservationRevision()
        _ = try await store.recordVerifiedLocalFilesIfCurrent([files[1]], observationRevision: revision)
        let remaining = try await store.localStatusVerificationCandidates(recentOnly: true)
        XCTAssertEqual(remaining, ["uploaded"])
    }

    func testLocalMaterializedSummaryCountsOnlyKnownFiles() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveMaterializedSummary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "NAS", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        let folder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Work", relativePath: "Work", isFolder: true,
            isRoot: false, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        let first = RemoteDriveItem(
            id: "first", parentID: "folder", name: "a.dat", relativePath: "Work/a.dat",
            isFolder: false, isRoot: false, isDeleted: false, size: 12,
            modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil,
            availabilityPolicy: .cloudOnly
        )
        let second = RemoteDriveItem(
            id: "second", parentID: "folder", name: "b.dat", relativePath: "Work/b.dat",
            isFolder: false, isRoot: false, isDeleted: false, size: 30,
            modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil,
            availabilityPolicy: .cloudOnly
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, first, second])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "bindrive-nas://materialized-test")!, rootID: "root"
        )

        let summary = try await store.localMaterializedSummary(
            remoteIDs: ["folder", "first", "first", "missing"]
        )
        XCTAssertEqual(summary, LocalMaterializedSummary(fileCount: 1, totalBytes: 12))
    }

    func testDiscoveryMergeAddsRemoteChildrenAndPreservesPendingLocalChild() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveDiscoveryMerge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "NAS", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        let folder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Work", relativePath: "Work", isFolder: true,
            isRoot: false, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        let pending = RemoteDriveItem(
            id: "pending", parentID: "folder", name: "uploading.txt",
            relativePath: "Work/uploading.txt", isFolder: false, isRoot: false,
            isDeleted: false, size: 12, modifiedAt: nil, eTag: nil, cTag: nil,
            quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, pending])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "bindrive-nas://merge-test")!, rootID: "root"
        )

        let remoteFile = RemoteDriveItem(
            id: "remote-file", parentID: "different-parent", name: "report.pdf",
            relativePath: "Work/report.pdf", isFolder: false, isRoot: false,
            isDeleted: false, size: 42, modifiedAt: nil, eTag: "v1", cTag: "v1",
            quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        let nested = RemoteDriveItem(
            id: "nested", parentID: "different-parent", name: "Reports",
            relativePath: "Work/Reports", isFolder: true, isRoot: false,
            isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil,
            quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        let changed = try await store.mergeRemoteChildrenForDiscovery(
            [remoteFile, nested], parentID: "folder"
        )

        XCTAssertEqual(changed, 2)
        let pendingAfterMerge = try await store.item(id: "pending")
        let remoteFileAfterMerge = try await store.item(id: "remote-file")
        let nestedAfterMerge = try await store.item(id: "nested")
        let childCount = try await store.childCount(parentID: "folder")
        XCTAssertNotNil(pendingAfterMerge)
        XCTAssertEqual(remoteFileAfterMerge?.parentID, "folder")
        XCTAssertEqual(nestedAfterMerge?.parentID, "folder")
        XCTAssertEqual(childCount, 3)

    }

    func testNASManifestImportReplacesNamespaceAndPreservesAvailability() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveNASManifest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "nas-root", parentID: nil, name: "NAS", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: "root",
            cTag: "root", quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        let folder = RemoteDriveItem(
            id: "folder", parentID: "nas-root", name: "Work", relativePath: "Work",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "folder", cTag: "folder", quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        let stale = RemoteDriveItem(
            id: "stale", parentID: "folder", name: "old.txt", relativePath: "Work/old.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 1, modifiedAt: nil,
            eTag: "old", cTag: "old", quickXorHash: nil, availabilityPolicy: .cloudOnly
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, stale])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "bindrive-nas://before-manifest")!, rootID: "nas-root"
        )
        try await store.setUserAvailabilityPolicy(itemIDs: ["folder"], policy: .keepDownloaded)

        let manifestURL = directory.appendingPathComponent("manifest.sqlite")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(manifestURL.path, &database), SQLITE_OK)
        guard let database else { return XCTFail("manifest database unavailable") }
        defer { sqlite3_close(database) }
        let sql = """
        CREATE TABLE metadata(key TEXT PRIMARY KEY NOT NULL,value TEXT NOT NULL);
        CREATE TABLE items(id TEXT PRIMARY KEY NOT NULL,parent_id TEXT,name TEXT NOT NULL,relative_path TEXT NOT NULL,is_folder INTEGER NOT NULL,is_root INTEGER NOT NULL,size INTEGER NOT NULL,modified_at REAL,etag TEXT,ctag TEXT);
        INSERT INTO metadata VALUES('schema_version','1'),('generation','g1'),('generated_at','1000'),('item_count','3');
        INSERT INTO items VALUES
          ('nas-root',NULL,'NAS','',1,1,0,NULL,'root','root'),
          ('folder','nas-root','Work','Work',1,0,0,NULL,'folder','folder'),
          ('new-file','folder','new.txt','Work/new.txt',0,0,42,1000,'nas-1000-42','nas-1000-42');
        """
        var errorMessage: UnsafeMutablePointer<CChar>?
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, &errorMessage), SQLITE_OK)
        if let errorMessage { sqlite3_free(errorMessage) }

        let beforeImport = try await store.changeRevision()
        let result = try await store.importNASManifest(at: manifestURL)
        let afterImport = try await store.changeRevision()
        let published = try await store.remoteChanges(after: beforeImport, through: afterImport, offset: 0, limit: 100)
        XCTAssertTrue(published.deletedIDs.contains("stale"))
        XCTAssertTrue(published.updated.contains { $0.id == "new-file" })
        XCTAssertEqual(result.state.generation, "g1")
        XCTAssertEqual(result.state.itemCount, 3)
        XCTAssertGreaterThan(result.changedParents, 0)
        let staleAfterImport = try await store.item(id: "stale")
        let newFileAfterImport = try await store.item(id: "new-file")
        let folderAfterImport = try await store.item(id: "folder")
        let stateAfterImport = try await store.nasManifestState()
        XCTAssertNil(staleAfterImport)
        XCTAssertEqual(newFileAfterImport?.size, 42)
        XCTAssertEqual(folderAfterImport?.availabilityPolicy, .keepDownloaded)
        XCTAssertEqual(stateAfterImport?.generation, "g1")

        let beforeMove = try await store.changeRevision()
        let movedManifestURL = directory.appendingPathComponent("moved-manifest.sqlite")
        try Self.createSQLite(at: movedManifestURL, sql: """
        CREATE TABLE metadata(key TEXT PRIMARY KEY NOT NULL,value TEXT NOT NULL);
        CREATE TABLE items(id TEXT PRIMARY KEY NOT NULL,parent_id TEXT,name TEXT NOT NULL,relative_path TEXT NOT NULL,is_folder INTEGER NOT NULL,is_root INTEGER NOT NULL,size INTEGER NOT NULL,modified_at REAL,etag TEXT,ctag TEXT);
        INSERT INTO metadata VALUES('schema_version','1'),('generation','g2'),('generated_at','2000'),('item_count','4');
        INSERT INTO items VALUES
          ('nas-root',NULL,'NAS','',1,1,0,NULL,'root','root'),
          ('folder','nas-root','Work','Work',1,0,0,NULL,'folder','folder'),
          ('target','nas-root','Target','Target',1,0,0,NULL,'target','target'),
          ('new-file','target','new.txt','Target/new.txt',0,0,42,1000,'nas-1000-42','nas-1000-42');
        """)
        _ = try await store.importNASManifest(at: movedManifestURL)
        let oldFolderChanged = try await store.containerHasRemoteChanges(containerID: "folder", after: beforeMove)
        let newFolderChanged = try await store.containerHasRemoteChanges(containerID: "target", after: beforeMove)
        XCTAssertTrue(oldFolderChanged)
        XCTAssertTrue(newFolderChanged)
    }

    func testDirectoryRefreshLeaseCoalescesFinderEnumerators() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveDirectoryLease-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let now = Date(timeIntervalSince1970: 10_000)

        let first = try await store.reserveDirectoryRefresh(
            parentID: "folder", minInterval: 3_600, now: now
        )
        let concurrent = try await store.reserveDirectoryRefresh(
            parentID: "folder", minInterval: 3_600, now: now.addingTimeInterval(1)
        )
        XCTAssertTrue(first)
        XCTAssertFalse(concurrent)
        try await store.finishDirectoryRefresh(parentID: "folder", now: now.addingTimeInterval(2))
        let fresh = try await store.reserveDirectoryRefresh(
            parentID: "folder", minInterval: 3_600, now: now.addingTimeInterval(120)
        )
        let stale = try await store.reserveDirectoryRefresh(
            parentID: "folder", minInterval: 3_600, now: now.addingTimeInterval(3_700)
        )
        XCTAssertFalse(fresh)
        XCTAssertTrue(stale)
    }

    func testFileProviderActivityResolverMatchesFolderAndRetrySemantics() {
        let now = Date(timeIntervalSince1970: 20_000)
        func transfer(
            _ id: String,
            _ direction: TransferDirection,
            _ path: String,
            _ status: TransferStatus,
            _ updatedOffset: TimeInterval,
            error: String? = nil
        ) -> TransferRecord {
            TransferRecord(
                id: id,
                direction: direction,
                relativePath: path,
                totalBytes: 10,
                transferredBytes: status == .completed ? 10 : 1,
                status: status,
                startedAt: now.addingTimeInterval(updatedOffset - 1),
                updatedAt: now.addingTimeInterval(updatedOffset),
                completedAt: status == .active ? nil : now.addingTimeInterval(updatedOffset),
                errorMessage: error
            )
        }
        let records = [
            transfer("old-failure", .download, "Work/a.txt", .failed, -30, error: "旧故障"),
            transfer("retry", .download, "Work/a.txt", .completed, -20),
            transfer("download", .download, "Work/b.txt", .active, -10),
            transfer("upload", .upload, "Work/c.txt", .active, -5)
        ]
        XCTAssertEqual(
            FileProviderActivityResolver.resolve(
                relativePath: "Work", isFolder: true, transfers: records, now: now
            ),
            .uploading
        )
        XCTAssertEqual(
            FileProviderActivityResolver.resolve(
                relativePath: "Work/a.txt", isFolder: false, transfers: records, now: now
            ),
            .idle
        )
        let failed = records + [
            transfer("new-failure", .upload, "Work/d.txt", .failed, -1, error: "NAS 暂不可用")
        ]
        XCTAssertEqual(
            FileProviderActivityResolver.resolve(
                relativePath: "Work", isFolder: true, transfers: failed, now: now
            ),
            .uploadFailed("NAS 暂不可用")
        )
    }

    func testNASDeltaImportAdvancesExactGeneration() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveNASDelta-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))

        let fullURL = directory.appendingPathComponent("full.sqlite")
        try Self.createSQLite(at: fullURL, sql: """
        CREATE TABLE metadata(key TEXT PRIMARY KEY NOT NULL,value TEXT NOT NULL);
        CREATE TABLE items(id TEXT PRIMARY KEY NOT NULL,parent_id TEXT,name TEXT NOT NULL,relative_path TEXT NOT NULL,is_folder INTEGER NOT NULL,is_root INTEGER NOT NULL,size INTEGER NOT NULL,modified_at REAL,etag TEXT,ctag TEXT);
        INSERT INTO metadata VALUES('schema_version','1'),('generation','g1'),('generated_at','1000'),('item_count','3');
        INSERT INTO items VALUES
          ('nas-root',NULL,'NAS','',1,1,0,NULL,'root','root'),
          ('folder','nas-root','Work','Work',1,0,0,NULL,'folder','folder'),
          ('stale','folder','old.txt','Work/old.txt',0,0,1,1000,'old','old');
        """)
        _ = try await store.importNASManifest(at: fullURL)

        let deltaURL = directory.appendingPathComponent("delta.sqlite")
        try Self.createSQLite(at: deltaURL, sql: """
        CREATE TABLE metadata(key TEXT PRIMARY KEY NOT NULL,value TEXT NOT NULL);
        CREATE TABLE changes(id TEXT PRIMARY KEY NOT NULL,parent_id TEXT,name TEXT NOT NULL,relative_path TEXT NOT NULL,is_folder INTEGER NOT NULL,is_root INTEGER NOT NULL,size INTEGER NOT NULL,modified_at REAL,etag TEXT,ctag TEXT,is_deleted INTEGER NOT NULL);
        INSERT INTO metadata VALUES('schema_version','1'),('base_generation','g1'),('generation','g2'),('generated_at','2000'),('item_count','3'),('change_count','2');
        INSERT INTO changes VALUES
          ('new','folder','new.txt','Work/new.txt',0,0,42,2000,'new','new',0),
          ('stale','folder','old.txt','Work/old.txt',0,0,1,1000,'old','old',1);
        """)
        let result = try await store.importNASDelta(at: deltaURL)
        XCTAssertEqual(result.state.generation, "g2")
        XCTAssertEqual(result.changedItemCount, 2)
        XCTAssertEqual(Set(result.changedParentIDs), ["folder"])
        let deleted = try await store.item(id: "stale")
        let added = try await store.item(id: "new")
        let state = try await store.nasManifestState()
        XCTAssertNil(deleted)
        XCTAssertEqual(added?.size, 42)
        XCTAssertEqual(state?.generation, "g2")
    }

    func testNASIdentitySurvivesRenameFullDeltaRestartAndVacatedPathReuse() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dbURL = directory.appendingPathComponent("local.sqlite")
        let store = try MetadataStore(databaseURL: dbURL)
        let first = directory.appendingPathComponent("first.sqlite")
        let schema = """
        CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT);
        CREATE TABLE items(id TEXT PRIMARY KEY,parent_id TEXT,name TEXT,relative_path TEXT,is_folder INTEGER,is_root INTEGER,size INTEGER,modified_at REAL,etag TEXT,ctag TEXT);
        """
        try Self.createSQLite(at: first, sql: schema + """
        INSERT INTO metadata VALUES('schema_version','1'),('generation','g1'),('generated_at','1000'),('item_count','3');
        INSERT INTO items VALUES
        ('nas-root',NULL,'NAS','',1,1,0,NULL,'root','root'),
        ('old-folder','nas-root','Untitled','Untitled',1,0,0,NULL,'f','f'),
        ('old-child','old-folder','a.pdf','Untitled/a.pdf',0,0,42,1000,'v1','v1');
        """)
        _ = try await store.importNASManifest(at: first)
        let beforeRenameResult = try await store.item(id: "old-folder")
        let beforeRename = try XCTUnwrap(beforeRenameResult)
        let renamed = RemoteDriveItem(id: beforeRename.id, parentID: "nas-root", name: "Invoices",
            relativePath: "Invoices", isFolder: true, isRoot: false, isDeleted: false,
            size: 0, modifiedAt: nil, eTag: "f2", cTag: "f2", quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        try await store.validateNASPublicationBeforeDownload(generatedAt: 1000)
        try await store.applyRemoteMutation(renamed, replacing: beforeRename)
        try await store.setUserAvailabilityPolicy(itemIDs: ["old-folder"], policy: .keepDownloaded)
        // A stale snapshot must not undo a rename performed after it was built.
        do {
            try await store.validateNASPublicationBeforeDownload(generatedAt: 1000)
            XCTFail("stale advertised publication should be rejected before download")
        } catch { }
        try await store.validateNASPublicationBeforeDownload(generatedAt: 4102444800)
        do { _ = try await store.importNASManifest(at: first); XCTFail("accepted stale snapshot") }
        catch { }
        let second = directory.appendingPathComponent("second.sqlite")
        try Self.createSQLite(at: second, sql: schema + """
        INSERT INTO metadata VALUES('schema_version','1'),('generation','g2'),('generated_at','4102444800'),('item_count','4');
        INSERT INTO items VALUES
        ('nas-root',NULL,'NAS','',1,1,0,NULL,'root','root'),
        ('new-folder','nas-root','Invoices','Invoices',1,0,0,NULL,'f2','f2'),
        ('new-child','new-folder','a.pdf','Invoices/a.pdf',0,0,42,1000,'v1','v1'),
        ('old-folder','nas-root','Untitled','Untitled',1,0,0,NULL,'f3','f3');
        """)
        _ = try await store.importNASManifest(at: second)
        let keptFolder = try await store.item(relativePath: "Invoices")
        let keptChild = try await store.item(relativePath: "Invoices/a.pdf")
        let recreated = try await store.item(relativePath: "Untitled")
        XCTAssertEqual(keptFolder?.id, "old-folder")
        XCTAssertEqual(keptChild?.id, "old-child")
        XCTAssertEqual(keptChild?.parentID, "old-folder")
        XCTAssertEqual(keptChild?.availabilityPolicy, .keepDownloaded)
        XCTAssertNotEqual(recreated?.id, "old-folder")
        let reopened = try MetadataStore(databaseURL: dbURL)
        _ = try await reopened.importNASManifest(at: second)
        let recreatedAfterRestart = try await reopened.item(relativePath: "Untitled")
        XCTAssertEqual(recreatedAfterRestart?.id, recreated?.id)
        let delta = directory.appendingPathComponent("delta.sqlite")
        try Self.createSQLite(at: delta, sql: """
        CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT);
        CREATE TABLE changes(id TEXT PRIMARY KEY,parent_id TEXT,name TEXT,relative_path TEXT,is_folder INTEGER,is_root INTEGER,size INTEGER,modified_at REAL,etag TEXT,ctag TEXT,is_deleted INTEGER);
        INSERT INTO metadata VALUES('schema_version','1'),('base_generation','g2'),('generation','g3'),('generated_at','4102444900'),('item_count','4'),('change_count','3');
        INSERT INTO changes VALUES
        ('old-folder','nas-root','Untitled','Untitled',1,0,0,NULL,'f3','f3',1),
        ('new-child','new-folder','a.pdf','Invoices/a.pdf',0,0,43,2000,'v2','v2',0),
        ('added','new-folder','b.pdf','Invoices/b.pdf',0,0,50,2000,'v1','v1',0);
        """)
        _ = try await reopened.importNASDelta(at: delta)
        let survivor = try await reopened.item(id: "old-folder")
        let updatedChild = try await reopened.item(id: "old-child")
        let added = try await reopened.item(id: "added")
        let removed = try await reopened.item(relativePath: "Untitled")
        XCTAssertEqual(survivor?.relativePath, "Invoices")
        XCTAssertEqual(updatedChild?.size, 43)
        XCTAssertEqual(added?.parentID, "old-folder")
        XCTAssertNil(removed)

        let destination = RemoteDriveItem(id: "destination", parentID: "nas-root", name: "Work",
            relativePath: "Work", isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "d", cTag: "d", quickXorHash: nil, availabilityPolicy: .cloudOnly)
        _ = try await reopened.applyNASCreation(destination)
        let moved = RemoteDriveItem(id: "old-folder", parentID: "destination", name: "Invoices",
            relativePath: "Work/Invoices", isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "m", cTag: "m", quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        try await reopened.applyRemoteMutation(moved, replacing: try XCTUnwrap(survivor))
        let movedManifest = directory.appendingPathComponent("moved.sqlite")
        try Self.createSQLite(at: movedManifest, sql: schema + """
        INSERT INTO metadata VALUES('schema_version','1'),('generation','g4'),('generated_at','4102445000'),('item_count','5');
        INSERT INTO items VALUES
        ('nas-root',NULL,'NAS','',1,1,0,NULL,'root','root'),
        ('destination','nas-root','Work','Work',1,0,0,NULL,'d','d'),
        ('moved-folder','destination','Invoices','Work/Invoices',1,0,0,NULL,'m','m'),
        ('moved-a','moved-folder','a.pdf','Work/Invoices/a.pdf',0,0,43,2000,'v2','v2'),
        ('moved-b','moved-folder','b.pdf','Work/Invoices/b.pdf',0,0,50,2000,'v1','v1');
        """)
        _ = try await reopened.importNASManifest(at: movedManifest)
        let movedAfterImport = try await reopened.item(relativePath: "Work/Invoices")
        let movedChild = try await reopened.item(relativePath: "Work/Invoices/a.pdf")
        XCTAssertEqual(movedAfterImport?.id, "old-folder")
        XCTAssertEqual(movedAfterImport?.parentID, "destination")
        XCTAssertEqual(movedChild?.id, "old-child")
        XCTAssertEqual(movedChild?.parentID, "old-folder")
    }

    func testExplicitIdentityRecoveryIsAtomicAndSurvivesFreshManifest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("local.sqlite"))
        let manifest = directory.appendingPathComponent("manifest.sqlite")
        try Self.createSQLite(at: manifest, sql: """
        CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT);
        CREATE TABLE items(id TEXT PRIMARY KEY,parent_id TEXT,name TEXT,relative_path TEXT,is_folder INTEGER,is_root INTEGER,size INTEGER,modified_at REAL,etag TEXT,ctag TEXT);
        INSERT INTO metadata VALUES('schema_version','1'),('generation','g1'),('generated_at','4102444800'),('item_count','3');
        INSERT INTO items VALUES
        ('nas-root',NULL,'NAS','',1,1,0,NULL,'root','root'),
        ('canonical','nas-root','Invoices','Invoices',1,0,0,NULL,'f','f'),
        ('child','canonical','a.pdf','Invoices/a.pdf',0,0,42,1000,'v','v');
        """)
        _ = try await store.importNASManifest(at: manifest)
        let pendingChildRecord = try await store.item(id: "child")
        let pendingChild = try XCTUnwrap(pendingChildRecord)
        var pendingMove = NASNamespaceOperation(original: pendingChild, desiredName: "later.pdf", desiredParentID: "canonical", baseVersion: Data())
        for blocked in [false, true] {
            pendingMove.recoveryBlockedReason = blocked ? "requires outcome reconciliation" : nil
            try await store.saveNamespaceOperation(pendingMove)
            do {
                try await store.restorePublishedNASIdentity(relativePath: "Invoices", expectedCurrentID: "canonical", publishedID: "published")
                XCTFail("identity used by unresolved operation must not be remapped")
            } catch { }
            let unchanged = try await store.item(id: "canonical")
            XCTAssertNotNil(unchanged)
            let preserved = try await store.namespaceOperation(itemID: "child")
            XCTAssertEqual(preserved?.desiredParentID, "canonical")
        }
        try await store.clearNamespaceOperation(itemID: "child")
        try await store.restorePublishedNASIdentity(relativePath: "Invoices", expectedCurrentID: "canonical", publishedID: "published")
        let recovered = try await store.item(id: "published")
        let child = try await store.item(id: "child")
        XCTAssertEqual(recovered?.relativePath, "Invoices")
        XCTAssertEqual(child?.parentID, "published")
        _ = try await store.importNASManifest(at: manifest)
        let stillRecovered = try await store.item(id: "published")
        XCTAssertNotNil(stillRecovered)
        do {
            try await store.restorePublishedNASIdentity(relativePath: "Invoices", expectedCurrentID: "published", publishedID: "child")
            XCTFail("must reject occupied identity")
        } catch { }
        let intact = try await store.item(id: "published")
        XCTAssertEqual(intact, stillRecovered)
        // Reusing a former path hash must allocate a different identity even
        // in ordinary directory refresh / create callbacks.
        let newItem = RemoteDriveItem(id: "published", parentID: "nas-root", name: "Untitled",
            relativePath: "Untitled", isFolder: true, isRoot: false, isDeleted: false,
            size: 0, modifiedAt: nil, eTag: "new", cTag: "new", quickXorHash: nil, availabilityPolicy: .cloudOnly)
        let created = try await store.applyNASCreation(newItem)
        XCTAssertNotEqual(created.id, "published")
        _ = try await store.reconcileRemoteChildrenSnapshot([newItem, stillRecovered!], parentID: "nas-root")
        let originalAfterListing = try await store.item(id: "published")
        let newAfterListing = try await store.item(relativePath: "Untitled")
        XCTAssertEqual(originalAfterListing?.relativePath, "Invoices")
        XCTAssertEqual(newAfterListing?.id, created.id)
    }

    func testStaleNASFullAndDeltaCannotResurrectDeletedSubtree() async throws {
        try await assertNASMutationProtected(delete: true)
    }

    func testStaleNASFullAndDeltaCannotOverwriteEditedContent() async throws {
        try await assertNASMutationProtected(delete: false)
    }

    private func assertNASMutationProtected(delete: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = directory.appendingPathComponent("local.sqlite")
        let full = directory.appendingPathComponent("full.sqlite")
        let rows = """
        ('nas-root',NULL,'NAS','',1,1,0,NULL,'r','r'),
        ('folder','nas-root','Folder','Folder',1,0,0,NULL,'f','f'),
        ('file','folder','a.txt','Folder/a.txt',0,0,10,1000,'v1','v1')
        """
        try Self.createSQLite(at: full, sql: """
        CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT);
        CREATE TABLE items(id TEXT PRIMARY KEY,parent_id TEXT,name TEXT,relative_path TEXT,is_folder INTEGER,is_root INTEGER,size INTEGER,modified_at REAL,etag TEXT,ctag TEXT);
        INSERT INTO metadata VALUES('schema_version','1'),('generation','g1'),('generated_at','1000'),('item_count','3');
        INSERT INTO items VALUES \(rows);
        """)
        let store = try MetadataStore(databaseURL: db)
        _ = try await store.importNASManifest(at: full)
        if delete {
            let folder = try await store.item(id: "folder")
            try await store.applyRemoteDeletion(of: XCTUnwrap(folder))
        } else {
            let original = try await store.item(id: "file")
            let edited = RemoteDriveItem(id: "file", parentID: "folder", name: "a.txt", relativePath: "Folder/a.txt",
                isFolder: false, isRoot: false, isDeleted: false, size: 25, modifiedAt: Date(),
                eTag: "v2", cTag: "v2", quickXorHash: nil)
            try await store.applyRemoteMutation(edited, replacing: XCTUnwrap(original))
        }
        // Guard persists across the provider process being restarted.
        let reopened = try MetadataStore(databaseURL: db)
        let delta = directory.appendingPathComponent("delta.sqlite")
        try Self.createSQLite(at: delta, sql: """
        CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT);
        CREATE TABLE changes(id TEXT PRIMARY KEY,parent_id TEXT,name TEXT,relative_path TEXT,is_folder INTEGER,is_root INTEGER,size INTEGER,modified_at REAL,etag TEXT,ctag TEXT,is_deleted INTEGER DEFAULT 0);
        INSERT INTO metadata VALUES('schema_version','1'),('base_generation','g1'),('generation','g2'),('generated_at','1001'),('item_count','3'),('change_count','3');
        INSERT INTO changes(id,parent_id,name,relative_path,is_folder,is_root,size,modified_at,etag,ctag) VALUES \(rows);
        """)
        do { _ = try await reopened.importNASManifest(at: full); XCTFail("stale full snapshot accepted") } catch {}
        do { _ = try await reopened.importNASDelta(at: delta); XCTFail("stale delta accepted") } catch {}
        let file = try await reopened.item(id: "file")
        let folder = try await reopened.item(id: "folder")
        let state = try await reopened.nasManifestState()
        XCTAssertEqual(state?.generation, "g1")
        if delete { XCTAssertNil(file); XCTAssertNil(folder) }
        else { XCTAssertEqual(file?.size, 25); XCTAssertEqual(file?.eTag, "v2") }
    }

    private static func createSQLite(at url: URL, sql: String) throws {
        var database: OpaquePointer?
        guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
            throw NSError(domain: "BinDriveTests", code: 1)
        }
        defer { sqlite3_close(database) }
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorMessage)
        defer { if let errorMessage { sqlite3_free(errorMessage) } }
        guard result == SQLITE_OK else {
            throw NSError(
                domain: "BinDriveTests",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: errorMessage.map { String(cString: $0) } ?? "sqlite"]
            )
        }
    }

    func testRequestGateClosesForRestartAndReopensOnReady() {
        let suite = "bindrive-gate-tests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("suite unavailable") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_000_000)

        XCTAssertFalse(NASRequestGate.isClosed(now: now, defaults: defaults))
        NASRequestGate.close(for: 30, now: now, defaults: defaults)
        XCTAssertTrue(NASRequestGate.isClosed(now: now, defaults: defaults))
        XCTAssertTrue(NASRequestGate.isClosed(now: now.addingTimeInterval(29), defaults: defaults))
        XCTAssertFalse(NASRequestGate.isClosed(now: now.addingTimeInterval(31), defaults: defaults),
                       "A restart that never finishes must not block NAS traffic forever")

        NASRequestGate.close(for: 30, now: now, defaults: defaults)
        NASRequestGate.open(defaults: defaults)
        XCTAssertFalse(NASRequestGate.isClosed(now: now, defaults: defaults))
    }
}
