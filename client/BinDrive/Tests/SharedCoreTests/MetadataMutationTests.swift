import XCTest
@testable import BinDriveCore

final class MetadataMutationTests: XCTestCase {
    func testFinderCreateFailureRemainsVisibleUntilSameRequestCompletes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let id = try await store.startTransfer(direction: .upload, relativePath: "folder/file", totalBytes: 3,
            operationID: "finder-create:request")
        try await store.failTransfer(id: id, error: "Finder 创建受阻 · 内容版本不同")
        try await store.resolveFinderCreationFailure(requestID: "other")
        let before = try await store.pendingTransferSummary()
        let rows = try await store.transfersForFileProviderBadges(includeCompleted: false)
        XCTAssertEqual(before.failedFiles, 1)
        XCTAssertEqual(rows.first?.errorMessage, "Finder 创建受阻 · 内容版本不同")
        try await store.resolveFinderCreationFailure(requestID: "request")
        let after = try await store.pendingTransferSummary()
        XCTAssertEqual(after.failedFiles, 0)
        let reopened = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"), readOnly: true)
        let history = try await reopened.recentTransfers(direction: .upload, limit: 10)
        XCTAssertEqual(history.first?.status, .failed)
        XCTAssertEqual(history.first?.errorMessage, "Finder 创建受阻 · 内容版本不同")
        let recovered = try await reopened.pendingTransferSummary()
        XCTAssertEqual(recovered.failedFiles, 0)
    }

    func testFolderRenameKeepsTransferFailuresAttachedToRetryPath() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: nil, quickXorHash: nil)
        let old = RemoteDriveItem(id: "folder", parentID: "root", name: "old", relativePath: "old",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: nil, quickXorHash: nil)
        let renamed = RemoteDriveItem(id: "folder", parentID: "root", name: "new", relativePath: "new",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: nil, quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, old])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        let active = try await store.startTransfer(direction: .upload, relativePath: "old/a.txt", totalBytes: 3)
        let unrelated = try await store.startTransfer(direction: .upload, relativePath: "older/a.txt", totalBytes: 3)
        try await store.applyRemoteMutation(renamed, replacing: old)
        // The in-flight old-path request can fail after the rename commits.
        try await store.failTransfer(id: active, error: "408")
        let renamedRecords = try await store.transfersForFileProviderBadges()
        XCTAssertEqual(renamedRecords.first(where: { $0.id == active })?.relativePath, "new/a.txt")
        let retry = try await store.startTransfer(direction: .upload, relativePath: "new/a.txt", totalBytes: 3)
        try await store.completeTransfer(id: retry, transferredBytes: 3)
        let records = try await store.recentTransfers(direction: .upload, limit: 10)
        XCTAssertEqual(records.first(where: { $0.id == unrelated })?.relativePath, "older/a.txt")
        XCTAssertEqual(FileProviderActivityResolver.resolve(relativePath: "new", isFolder: true, transfers: records), .idle)
    }

    func testRemoteChangeJournalReportsNestedUpdatesAndDeletes() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveChangeJournalTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let nested = RemoteDriveItem(
            id: "nested", parentID: "folder", name: "invoice.pdf",
            relativePath: "Folder/invoice.pdf", isFolder: false, isRoot: false,
            isDeleted: false, size: 42, modifiedAt: nil, eTag: "v1", cTag: nil,
            quickXorHash: nil
        )
        let folder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Folder", relativePath: "Folder",
            isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "folder-v1", cTag: nil, quickXorHash: nil
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, nested])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/change-1")!,
            rootID: "root",
            changedItems: [nested]
        )
        let firstRevision = try await store.changeRevision()
        let firstBatch = try await store.remoteChanges(
            after: 0, through: firstRevision, offset: 0, limit: 500
        )
        XCTAssertEqual(Set(firstBatch.updated.map(\.id)), Set(["root", "folder", "nested"]))
        XCTAssertTrue(firstBatch.deletedIDs.isEmpty)

        let deleted = RemoteDriveItem(
            id: "nested", parentID: "folder", name: "invoice.pdf",
            relativePath: "Folder/invoice.pdf", isFolder: false, isRoot: false,
            isDeleted: true, size: 0, modifiedAt: nil, eTag: nil, cTag: nil,
            quickXorHash: nil
        )
        try await store.beginRefresh(copyCurrentSnapshot: true)
        try await store.ingestIntoStaging([deleted])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/change-2")!,
            rootID: nil,
            changedItems: [deleted]
        )
        let secondRevision = try await store.changeRevision()
        let secondBatch = try await store.remoteChanges(
            after: firstRevision, through: secondRevision, offset: 0, limit: 500
        )
        XCTAssertEqual(Set(secondBatch.updated.map(\.id)), Set(["root", "folder"]))
        XCTAssertEqual(secondBatch.deletedIDs, ["nested"])
    }

    func testRemoteFolderRenameUpdatesDescendantPathsAndJournal() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveRenameTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let folder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "旧目录", relativePath: "旧目录",
            isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "folder-v1", cTag: nil, quickXorHash: nil,
            availabilityPolicy: .keepDownloaded
        )
        let child = RemoteDriveItem(
            id: "child", parentID: "folder", name: "报告.pdf", relativePath: "旧目录/报告.pdf",
            isFolder: false, isRoot: false, isDeleted: false, size: 12,
            modifiedAt: nil, eTag: "child-v1", cTag: nil, quickXorHash: nil,
            availabilityPolicy: .keepDownloaded
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, child])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/rename")!,
            rootID: "root"
        )

        let renamed = RemoteDriveItem(
            id: "folder", parentID: "root", name: "新目录", relativePath: "新目录",
            isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "folder-v2", cTag: nil, quickXorHash: nil
        )
        try await store.applyRemoteRename(renamed, replacing: folder)

        let oldChild = try await store.item(relativePath: "旧目录/报告.pdf")
        let newChild = try await store.item(relativePath: "新目录/报告.pdf")
        let updatedFolder = try await store.item(id: "folder")
        XCTAssertNil(oldChild)
        XCTAssertEqual(newChild?.id, "child")
        XCTAssertEqual(updatedFolder?.availabilityPolicy, .keepDownloaded)
        let revision = try await store.changeRevision()
        let changes = try await store.remoteChanges(
            after: 0, through: revision, offset: 0, limit: 20
        )
        XCTAssertTrue(changes.updated.contains { $0.id == "folder" && $0.name == "新目录" })
    }

    func testRemoteFolderDeletionRemovesSubtreeAndReportsDeletedRoot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveDeleteTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let folder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "待删除", relativePath: "待删除",
            isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "folder-v1", cTag: nil, quickXorHash: nil
        )
        let child = RemoteDriveItem(
            id: "child", parentID: "folder", name: "文件.txt", relativePath: "待删除/文件.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 4,
            modifiedAt: nil, eTag: "child-v1", cTag: nil, quickXorHash: nil
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, child])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/delete")!,
            rootID: "root"
        )

        try await store.applyRemoteDeletion(of: folder)

        let deletedFolder = try await store.item(id: "folder")
        let deletedChild = try await store.item(id: "child")
        XCTAssertNil(deletedFolder)
        XCTAssertNil(deletedChild)
        let revision = try await store.changeRevision()
        let changes = try await store.remoteChanges(
            after: 0, through: revision, offset: 0, limit: 20
        )
        XCTAssertTrue(changes.deletedIDs.contains("folder"))
        XCTAssertTrue(changes.updated.contains { $0.id == "root" })
    }

    func testRemoteCreationAndMoveArePersistedAndJournaled() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveCreateMoveTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let source = RemoteDriveItem(
            id: "source", parentID: "root", name: "Source", relativePath: "Source",
            isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "source-v1", cTag: nil, quickXorHash: nil
        )
        let destination = RemoteDriveItem(
            id: "destination", parentID: "root", name: "Destination", relativePath: "Destination",
            isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: nil, eTag: "destination-v1", cTag: nil, quickXorHash: nil
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, source, destination])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/create-move")!,
            rootID: "root"
        )

        let created = RemoteDriveItem(
            id: "created", parentID: "source", name: "new.txt", relativePath: "Source/new.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 3,
            modifiedAt: nil, eTag: "created-v1", cTag: nil, quickXorHash: nil
        )
        try await store.applyRemoteCreation(created)
        let createdRecord = try await store.item(id: "created")
        XCTAssertEqual(createdRecord?.relativePath, "Source/new.txt")
        let beforeMove = try await store.changeRevision()

        let moved = RemoteDriveItem(
            id: "created", parentID: "destination", name: "new.txt",
            relativePath: "Destination/new.txt", isFolder: false, isRoot: false,
            isDeleted: false, size: 3, modifiedAt: nil, eTag: "created-v2",
            cTag: nil, quickXorHash: nil
        )
        try await store.applyRemoteMutation(moved, replacing: created)
        let oldPathRecord = try await store.item(relativePath: "Source/new.txt")
        let movedRecord = try await store.item(id: "created")
        XCTAssertNil(oldPathRecord)
        XCTAssertEqual(movedRecord?.relativePath, "Destination/new.txt")
        let sourceChanged = try await store.containerHasRemoteChanges(containerID: "source", after: beforeMove)
        let destinationChanged = try await store.containerHasRemoteChanges(containerID: "destination", after: beforeMove)
        XCTAssertTrue(sourceChanged)
        XCTAssertTrue(destinationChanged)
        let revision = try await store.changeRevision()
        let changes = try await store.remoteChanges(
            after: 0, through: revision, offset: 0, limit: 50
        )
        XCTAssertTrue(changes.updated.contains { $0.id == "created" && $0.parentID == "destination" })
    }

    func testIncrementalRefreshAppliesRenameCreateAndDeleteWithoutSnapshotReplacement() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveIncrementalRefreshTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let folder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Folder", relativePath: "Folder",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "folder-v1", cTag: nil, quickXorHash: nil
        )
        let oldFile = RemoteDriveItem(
            id: "old", parentID: "folder", name: "old.txt", relativePath: "Folder/old.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 10, modifiedAt: nil,
            eTag: "old-v1", cTag: nil, quickXorHash: nil
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, oldFile])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/incremental-1")!,
            rootID: "root"
        )

        let renamedFolder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Renamed", relativePath: "Renamed",
            isFolder: true, isRoot: false, isDeleted: false, size: 20, modifiedAt: nil,
            eTag: "folder-v2", cTag: nil, quickXorHash: nil
        )
        let deletedOldFile = RemoteDriveItem(
            id: "old", parentID: "folder", name: "old.txt", relativePath: "Renamed/old.txt",
            isFolder: false, isRoot: false, isDeleted: true, size: 10, modifiedAt: nil,
            eTag: "old-v1", cTag: nil, quickXorHash: nil
        )
        let newFile = RemoteDriveItem(
            id: "new", parentID: "folder", name: "new.txt", relativePath: "Renamed/new.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 20, modifiedAt: nil,
            eTag: "new-v1", cTag: nil, quickXorHash: nil
        )
        let count = try await store.commitIncrementalRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/incremental-2")!,
            rootID: nil,
            changedItems: [renamedFolder, deletedOldFile, newFile]
        )
        XCTAssertEqual(count, 3)
        let removedItem = try await store.item(id: "old")
        let currentFolder = try await store.item(id: "folder")
        let currentNewFile = try await store.item(id: "new")
        let currentDeltaLink = try await store.deltaLink()
        XCTAssertNil(removedItem)
        XCTAssertEqual(currentFolder?.relativePath, "Renamed")
        XCTAssertEqual(currentNewFile?.relativePath, "Renamed/new.txt")
        XCTAssertEqual(currentDeltaLink?.absoluteString, "https://microsoftgraph.chinacloudapi.cn/delta/incremental-2")
    }

    func testFolderMoveRemovesConcurrentPathDerivedDuplicates() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveMoveRaceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: "root-v1",
            cTag: "root-v1", quickXorHash: nil
        )
        let destination = RemoteDriveItem(
            id: "destination", parentID: "root", name: "Destination",
            relativePath: "Destination", isFolder: true, isRoot: false, isDeleted: false,
            size: 0, modifiedAt: nil, eTag: "destination-v1", cTag: "destination-v1",
            quickXorHash: nil
        )
        let stableFolder = RemoteDriveItem(
            id: "stable-folder", parentID: "root", name: "Folder", relativePath: "Folder",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "folder-old", cTag: "folder-old", quickXorHash: nil
        )
        let stableChild = RemoteDriveItem(
            id: "stable-child", parentID: "stable-folder", name: "payload.txt",
            relativePath: "Folder/payload.txt", isFolder: false, isRoot: false,
            isDeleted: false, size: 7, modifiedAt: nil, eTag: "file-v1", cTag: "file-v1",
            quickXorHash: nil
        )
        let duplicateFolder = RemoteDriveItem(
            id: "path-derived-folder", parentID: "destination", name: "Folder",
            relativePath: "Destination/Folder", isFolder: true, isRoot: false,
            isDeleted: false, size: 0, modifiedAt: nil, eTag: "folder-new",
            cTag: "folder-new", quickXorHash: nil
        )
        let duplicateChild = RemoteDriveItem(
            id: "path-derived-child", parentID: "path-derived-folder", name: "payload.txt",
            relativePath: "Destination/Folder/payload.txt", isFolder: false, isRoot: false,
            isDeleted: false, size: 7, modifiedAt: nil, eTag: "file-v1", cTag: "file-v1",
            quickXorHash: nil
        )

        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([
            root, destination, stableFolder, stableChild, duplicateFolder, duplicateChild
        ])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "bindrive-nas://move-race")!,
            rootID: root.id
        )

        let moved = RemoteDriveItem(
            id: stableFolder.id, parentID: destination.id, name: stableFolder.name,
            relativePath: "Destination/Folder", isFolder: true, isRoot: false,
            isDeleted: false, size: 0, modifiedAt: nil, eTag: "folder-new",
            cTag: "folder-new", quickXorHash: nil
        )
        try await store.applyRemoteMutation(moved, replacing: stableFolder)

        let persistedFolder = try await store.item(id: stableFolder.id)
        let persistedChild = try await store.item(id: stableChild.id)
        let staleFolder = try await store.item(id: duplicateFolder.id)
        let staleChild = try await store.item(id: duplicateChild.id)
        XCTAssertEqual(persistedFolder?.relativePath, "Destination/Folder")
        XCTAssertEqual(persistedChild?.relativePath, "Destination/Folder/payload.txt")
        XCTAssertNil(staleFolder)
        XCTAssertNil(staleChild)
    }

    func testRecentFolderPollingCandidatesPreferActiveParents() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveNASPollingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: "root-v1",
            cTag: "root-v1", quickXorHash: nil
        )
        let oldFolder = RemoteDriveItem(
            id: "old-folder", parentID: "root", name: "Old", relativePath: "Old",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "old-v1", cTag: "old-v1", quickXorHash: nil
        )
        let activeFolder = RemoteDriveItem(
            id: "active-folder", parentID: "root", name: "Active", relativePath: "Active",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "active-v1", cTag: "active-v1", quickXorHash: nil
        )
        let activeFile = RemoteDriveItem(
            id: "active-file", parentID: "active-folder", name: "work.txt",
            relativePath: "Active/work.txt", isFolder: false, isRoot: false,
            isDeleted: false, size: 4, modifiedAt: nil, eTag: "file-v1", cTag: "file-v1",
            quickXorHash: nil
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, oldFolder, activeFolder, activeFile])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "bindrive-nas://snapshot/test")!, rootID: "root"
        )
        _ = try await store.recordRemoteChangeIDs(["active-file"])

        let candidates = try await store.recentFolderPollingCandidates(limit: 1)

        XCTAssertEqual(candidates.map(\.id), ["active-folder"])
    }

    // A folder's remote version is its canonical path, so moving a subtree must
    // refresh the stamps of the folders inside it. Leaving them stale makes any
    // later rename/move/delete of those folders fail its optimistic preflight.
    func testSubtreeRenameRefreshesDescendantFolderVersionStamps() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveFolderVersionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        try await store.setRemoteRootPath("/share")

        let root = Self.nasItem(id: "root", parent: nil, path: "", isFolder: true, isRoot: true)
        let folder = Self.nasFolder(id: "folder", parent: "root", path: "Old")
        let child = Self.nasFolder(id: "child", parent: "folder", path: "Old/Child")
        let file = Self.nasItem(id: "file", parent: "child", path: "Old/Child/a.txt", isFolder: false)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, child, file])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")

        let renamed = Self.nasFolder(id: "folder", parent: "root", path: "New")
        try await store.applyRemoteMutation(renamed, replacing: folder)

        let movedChild = try await store.item(id: "child")
        let movedFile = try await store.item(id: "file")
        XCTAssertEqual(movedChild?.relativePath, "New/Child")
        XCTAssertEqual(movedChild?.eTag, Self.folderVersion("New/Child"))
        XCTAssertEqual(movedChild?.cTag, Self.folderVersion("New/Child"))
        // File versions are mtime+size, not path hashes, so they must not move.
        XCTAssertEqual(movedFile?.eTag, "nas-100-4")
    }

    func testIncrementalSubtreeMoveRefreshesDescendantFolderVersionStamps() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveFolderVersionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        try await store.setRemoteRootPath("/share")

        let root = Self.nasItem(id: "root", parent: nil, path: "", isFolder: true, isRoot: true)
        let folder = Self.nasFolder(id: "folder", parent: "root", path: "Old")
        let child = Self.nasFolder(id: "child", parent: "folder", path: "Old/Child")
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, child])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")

        // Discovery reports the folder at a new path, as another client would.
        let moved = Self.nasFolder(id: "folder", parent: "root", path: "Moved")
        _ = try await store.commitIncrementalRefresh(
            deltaLink: URL(string: "bindrive-nas://delta/\(UUID().uuidString)")!,
            rootID: "root",
            changedItems: [moved]
        )

        let movedChild = try await store.item(id: "child")
        XCTAssertEqual(movedChild?.relativePath, "Moved/Child")
        XCTAssertEqual(movedChild?.eTag, Self.folderVersion("Moved/Child"))
    }

    func testFolderVersionRepairCorrectsStaleStampsOnce() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveFolderVersionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        try await store.setRemoteRootPath("/share")

        let root = Self.nasItem(id: "root", parent: nil, path: "", isFolder: true, isRoot: true)
        let staleFolder = Self.nasFolder(
            id: "stale", parent: "root", path: "Current", version: Self.folderVersion("Former"))
        let healthy = Self.nasFolder(id: "healthy", parent: "root", path: "Healthy")
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, staleFolder, healthy])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")

        // A queued operation carries its own snapshot of the target folder.
        try await store.saveNamespaceOperation(NASNamespaceOperation(
            original: staleFolder, desiredName: "Former", desiredParentID: "root",
            baseVersion: Data("base".utf8)))
        let pending = try await store.repairFolderVersionStamps()
        let repairedStale = try await store.item(id: "stale")
        let repairedHealthy = try await store.item(id: "healthy")
        let restampedOperations = try await store.pendingNamespaceOperations()
        let secondPass = try await store.repairFolderVersionStamps()

        XCTAssertEqual(pending, ["stale"])
        XCTAssertEqual(repairedStale?.eTag, Self.folderVersion("Current"))
        XCTAssertEqual(repairedHealthy?.eTag, Self.folderVersion("Healthy"))
        XCTAssertEqual(restampedOperations.first?.current.eTag, Self.folderVersion("Current"))
        XCTAssertEqual(secondPass, [])
    }

    private static func folderVersion(_ relativePath: String) -> String {
        NASRemoteVersion.make(remotePath: "/share/" + relativePath, isFolder: true,
            modifiedTime: nil, size: 0)
    }

    private static func nasFolder(
        id: String, parent: String?, path: String, version: String? = nil
    ) -> RemoteDriveItem {
        nasItem(id: id, parent: parent, path: path, isFolder: true,
            version: version ?? folderVersion(path))
    }

    private static func nasItem(
        id: String, parent: String?, path: String, isFolder: Bool, isRoot: Bool = false,
        version: String? = nil
    ) -> RemoteDriveItem {
        RemoteDriveItem(
            id: id, parentID: parent,
            name: isRoot ? "NAS" : (path as NSString).lastPathComponent,
            relativePath: path, isFolder: isFolder, isRoot: isRoot, isDeleted: false,
            size: isFolder ? 0 : 4, modifiedAt: nil,
            eTag: isFolder ? version : "nas-100-4", cTag: nil, quickXorHash: nil
        )
    }
}
