@preconcurrency import FileProvider
import XCTest
@testable import BinDriveCore

final class CreationConflictResolutionTests: XCTestCase {
    func testFolderCopyNamesAreReplayStableBoundedAndSeparateRequests() {
        let name = CreationConflictResolution.folderCopyName("logging", requestID: "request-a")
        XCTAssertEqual(name, CreationConflictResolution.folderCopyName("logging", requestID: "request-a"))
        XCTAssertNotEqual(name, CreationConflictResolution.folderCopyName("logging", requestID: "request-b"))
        XCTAssertNotEqual(name, CreationConflictResolution.folderCopyName("logging", requestID: "request-a", attempt: 1))
        XCTAssertLessThanOrEqual(CreationConflictResolution.folderCopyName(String(repeating: "测", count: 200),
            requestID: "long").utf8.count, 240)
    }

    func testImportWithDifferentOrUnverifiedContentIsNeverAcknowledged() {
        XCTAssertFalse(CreationConflictResolution.canReuseExisting(sameKind: true,
            mayAlreadyExist: true, hasContents: true, completedRequest: true, verifiedIdenticalContents: false))
        XCTAssertFalse(CreationConflictResolution.canReuseExisting(sameKind: true,
            mayAlreadyExist: false, hasContents: true, completedRequest: false, verifiedIdenticalContents: true))
        XCTAssertTrue(CreationConflictResolution.canReuseExisting(sameKind: true,
            mayAlreadyExist: false, hasContents: true, completedRequest: true, verifiedIdenticalContents: true))
    }

    func testMetadataImportsAndRecordedFolderReplayHaveSeparateEvidence() {
        XCTAssertFalse(CreationConflictResolution.canReuseExisting(sameKind: true,
            mayAlreadyExist: true, hasContents: false, completedRequest: false, verifiedIdenticalContents: false))
        XCTAssertTrue(CreationConflictResolution.canReuseExisting(sameKind: true,
            mayAlreadyExist: false, hasContents: false, completedRequest: true, verifiedIdenticalContents: false))
        XCTAssertFalse(CreationConflictResolution.canReuseExisting(sameKind: true,
            mayAlreadyExist: false, hasContents: false, completedRequest: false, verifiedIdenticalContents: false))
        XCTAssertFalse(CreationConflictResolution.canReuseExisting(sameKind: false,
            mayAlreadyExist: true, hasContents: false, completedRequest: true, verifiedIdenticalContents: true))
    }

    func testUnprovenOwnershipIsItemHoldNotAutomaticCollision() {
        let error=CreationConflictResolution.ownershipHold()
        XCTAssertEqual(error.domain,NSFileProviderErrorDomain)
        XCTAssertEqual(error.code,NSFileProviderError.cannotSynchronize.rawValue)
        XCTAssertNil(error.userInfo[NSFileProviderErrorItemKey])
    }

    func testCollisionContainsTheActualItemAndPreservesUnderlyingFailure() {
        let item = FileProviderItem(identifier: .init("incumbent"), parentIdentifier: .rootContainer,
            filename: "fixture.txt", contentType: .plainText, version: "v1", policy: .cloudOnly)
        let underlying = NSError(domain: "fixture", code: 414)
        let error = CreationConflictResolution.collision(with: item, underlying: underlying)
        XCTAssertEqual(error.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(error.code, NSFileProviderError.Code.filenameCollision.rawValue)
        let native = NSError.fileProviderErrorForCollision(with: item)
        XCTAssertFalse(native.userInfo.isEmpty)
        for (key, value) in native.userInfo {
            XCTAssertEqual(String(describing: error.userInfo[key]!), String(describing: value))
        }
        XCTAssertEqual((error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, 414)
    }

    func testCreationReceiptCommitsWithNamespaceSurvivesRestartAndResetsWithRoot() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("db.sqlite")
        let store = try MetadataStore(databaseURL: url)
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: nil, quickXorHash: nil)
        let child = RemoteDriveItem(id: "child", parentID: "root", name: "folder", relativePath: "folder",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: nil, quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        try await store.applyRemoteCreation(child, creationRequestID: "apple-temporary-id")
        let reader = try MetadataStore(databaseURL: url, readOnly: true)
        let receipt = try await reader.creationReceipt(requestID: "apple-temporary-id")
        XCTAssertEqual(receipt, "child")
        let unknown = try await reader.creationReceipt(requestID: "unrelated-request")
        XCTAssertNil(unknown)
        let invalid = child.rebased(id: "root")
        do { try await store.applyRemoteCreation(invalid, creationRequestID: "failed-request"); XCTFail() } catch { }
        let failedReceipt = try await reader.creationReceipt(requestID: "failed-request")
        XCTAssertNil(failedReceipt)
        try await store.resetForSyncRootChange()
        let cleared = try await reader.creationReceipt(requestID: "apple-temporary-id")
        XCTAssertNil(cleared)
    }

    func testRenameActivityRetriesCoalesceAndOnlyAcknowledgedConflictRetiresFailures() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "root", cTag: nil, quickXorHash: nil)
        let source = RemoteDriveItem(id: "source", parentID: "root", name: "copy 2.txt", relativePath: "copy 2.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 4, modifiedAt: nil,
            eTag: "v1", cTag: nil, quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, source])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        let legacy = try await store.startNamespaceActivity(kind: .rename, relativePath: source.relativePath,
            previousPath: source.relativePath)
        try await store.failNamespaceActivity(id: legacy, error: "old attempt")
        let current = try await store.startNamespaceActivity(kind: .rename, relativePath: source.relativePath,
            previousPath: source.relativePath, itemID: source.id)
        try await store.failNamespaceActivity(id: current, error: "conflict")
        let before = try await store.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(before.count, 1); XCTAssertEqual(before.first?.status, .failed)
        try await store.acknowledgeNamespaceCollision(itemID: source.id, confirmedPath: source.relativePath)
        let unproven = try await store.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(unproven.first?.status, .failed)
        var op = NASNamespaceOperation(original: source, desiredName: "copy.txt", desiredParentID: "root", baseVersion: Data())
        op.stepTargetPath = "copy.txt"; op.stepParentID = "root"
        try await store.saveNamespaceOperation(op)
        try await store.recordNamespaceCollision(op)
        let pending = try await store.namespaceOperation(itemID: source.id)
        XCTAssertNil(pending)
        try await store.acknowledgeNamespaceCollision(itemID: source.id, confirmedPath: "wrong-path")
        let wrong = try await store.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(wrong.first?.status, .failed)
        try await store.acknowledgeNamespaceCollision(itemID: source.id, confirmedPath: source.relativePath)
        let acknowledged = try await store.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(acknowledged.first?.status, .cancelled)
        XCTAssertEqual(acknowledged.first?.errorMessage, "同名冲突已处理，已保留副本")
        let retried = try await store.startNamespaceActivity(kind: .rename, relativePath: source.relativePath,
            previousPath: source.relativePath, itemID: source.id)
        XCTAssertEqual(retried, current)
    }
}
