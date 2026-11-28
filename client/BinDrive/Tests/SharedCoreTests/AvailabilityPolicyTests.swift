import XCTest
import SQLite3
@testable import BinDriveCore

final class AvailabilityPolicyTests: XCTestCase {
    func testReconcileOverlappingRulesWritesOnlyFinalDifferences() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("metadata.sqlite")
        let store = try MetadataStore(databaseURL: url)
        func item(_ id: String, _ parent: String?, _ path: String, folder: Bool, root: Bool = false) -> RemoteDriveItem {
            RemoteDriveItem(id: id, parentID: parent, name: id, relativePath: path,
                isFolder: folder, isRoot: root, isDeleted: false, size: 0,
                modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil,
                availabilityPolicy: .cloudOnly)
        }
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([
            item("root", nil, "", folder: true, root: true),
            item("parent", "root", "parent", folder: true),
            item("child", "parent", "parent/child", folder: true),
            item("leaf", "child", "parent/child/leaf", folder: false),
            item("sibling", "parent", "parent/sibling", folder: false)
        ])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        let db = try XCTUnwrap(connection)
        defer { sqlite3_close(db) }
        let sql = """
            INSERT INTO availability_overrides(remote_id,policy,recursive,updated_at) VALUES
                ('parent','keep_downloaded',1,1),('child','cloud_only',1,2),('leaf','keep_downloaded',0,3);
            UPDATE remote_items SET availability_policy='keep_downloaded' WHERE id='child';
            CREATE TABLE policy_write_audit(id TEXT);
            CREATE TRIGGER audit_policy AFTER UPDATE OF availability_policy ON remote_items
                BEGIN INSERT INTO policy_write_audit VALUES(new.id); END;
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let changed = try await store.reconcileRecursiveAvailabilityPolicies()
        XCTAssertEqual(Set(changed), Set(["parent", "child", "leaf", "sibling"]))
        let expected: [(String, AvailabilityPolicy)] = [("parent", .keepDownloaded), ("child", .cloudOnly),
            ("leaf", .keepDownloaded), ("sibling", .keepDownloaded)]
        for (id, policy) in expected {
            let actual = try await store.item(id: id)
            XCTAssertEqual(actual?.availabilityPolicy, policy)
        }
        let again = try await store.reconcileRecursiveAvailabilityPolicies()
        XCTAssertTrue(again.isEmpty)
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT COUNT(*), COUNT(DISTINCT id) FROM policy_write_audit", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 4)
        XCTAssertEqual(sqlite3_column_int(statement, 1), 4)
    }
    func testFileProviderPolicyMapping() {
        XCTAssertEqual(AvailabilityPolicy.cloudOnly.contentPolicyRawValue, 2)
        XCTAssertEqual(AvailabilityPolicy.availableEvictable.contentPolicyRawValue, 1)
        XCTAssertEqual(AvailabilityPolicy.keepDownloaded.contentPolicyRawValue, 3)
        XCTAssertTrue(AvailabilityPolicy.cloudOnly.requiresInitialEviction)
        XCTAssertFalse(AvailabilityPolicy.keepDownloaded.requiresInitialEviction)
    }

    func testKeepDownloadedFoldersAreReturnedDeepestFirst() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveBadgeOrderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let pinned = RemoteDriveItem(
            id: "pinned", parentID: "root", name: "Pinned", relativePath: "Pinned",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "p1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        let nested = RemoteDriveItem(
            id: "nested", parentID: "pinned", name: "Nested", relativePath: "Pinned/Nested",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "n1", cTag: nil, quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        let cloud = RemoteDriveItem(
            id: "cloud", parentID: "root", name: "Cloud", relativePath: "Cloud",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "c1", cTag: nil, quickXorHash: nil, availabilityPolicy: .availableEvictable
        )
        let nestedFile = RemoteDriveItem(
            id: "nested-file", parentID: "nested", name: "nested.txt",
            relativePath: "Pinned/Nested/nested.txt", isFolder: false, isRoot: false,
            isDeleted: false, size: 12, modifiedAt: nil, eTag: "nf1", cTag: nil,
            quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        let pinnedFile = RemoteDriveItem(
            id: "pinned-file", parentID: "pinned", name: "pinned.txt",
            relativePath: "Pinned/pinned.txt", isFolder: false, isRoot: false,
            isDeleted: false, size: 10, modifiedAt: nil, eTag: "pf1", cTag: nil,
            quickXorHash: nil, availabilityPolicy: .keepDownloaded
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, pinned, nested, cloud, nestedFile, pinnedFile])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/badge-order")!,
            rootID: "root"
        )

        let identifiers = try await store.keepDownloadedFolderIdentifiers(offset: 0, limit: 10)
        XCTAssertEqual(identifiers, ["nested", "pinned"])
        let subtreeIdentifiers = try await store.folderIdentifiers(inSubtrees: ["pinned"])
        XCTAssertEqual(subtreeIdentifiers, ["nested", "pinned"])
        let subtreeItems = try await store.itemIdentifiers(inSubtrees: ["pinned"])
        XCTAssertEqual(subtreeItems, ["nested-file", "nested", "pinned-file", "pinned"])
        let subtreeFiles = try await store.fileIdentifiers(inSubtrees: ["pinned"])
        XCTAssertEqual(subtreeFiles, ["nested-file", "pinned-file"])
    }

    func testMigrationSummaryDecoding() throws {
        let data = Data(#"{"generatedAt":"now","remoteItems":10,"matchedItems":9,"remoteOnlyItems":1,"localProtectedFiles":2,"localProtectedBytes":3,"availableEvictableFolders":4,"cloudOnlyFolders":5,"keepDownloadedFolders":6}"#.utf8)
        let summary = try JSONDecoder().decode(MigrationSummary.self, from: data)
        XCTAssertEqual(summary.localProtectedFiles, 2)
        XCTAssertEqual(summary.keepDownloadedFolders, 6)
    }

    func testMigrationPolicyInheritance() {
        let document = MigrationPolicyDocument(folders: [
            FolderPolicyRecord(
                path: "Projects",
                pathKey: "projects",
                desiredAvailability: .keepDownloaded
            ),
            FolderPolicyRecord(
                path: "Archive",
                pathKey: "archive",
                desiredAvailability: .cloudOnly
            )
        ])
        let store = MigrationPolicyStore(document: document)

        XCTAssertEqual(store.policy(forRelativePath: "Projects/2026/report.docx"), .keepDownloaded)
        XCTAssertEqual(store.policy(forRelativePath: "/ARCHIVE/old.zip"), .cloudOnly)
        XCTAssertEqual(store.policy(forRelativePath: "Other/file.txt"), .availableEvictable)
    }

    func testMigrationPolicyPrefersRemoteIDAndExactFileException() {
        let document = MigrationPolicyDocument(folders: [
            FolderPolicyRecord(
                path: "Projects",
                pathKey: "projects",
                desiredAvailability: .cloudOnly,
                remoteID: "folder-1"
            )
        ])
        let fileException = FolderPolicyRecord(
            path: "Projects/pinned.docx",
            pathKey: "projects/pinned.docx",
            desiredAvailability: .keepDownloaded,
            remoteID: "file-1"
        )
        let store = MigrationPolicyStore(document: document, fileExceptions: [fileException])

        XCTAssertEqual(
            store.policy(forRelativePath: "Renamed/pinned.docx", remoteID: "folder-1"),
            .cloudOnly
        )
        XCTAssertEqual(store.policy(forRelativePath: "Projects/pinned.docx"), .keepDownloaded)
        XCTAssertEqual(
            store.policy(forRelativePath: "Renamed/pinned.docx", remoteID: "file-1"),
            .keepDownloaded
        )
    }

    func testMetadataRefreshIsAtomic() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveTests-\(UUID().uuidString)", isDirectory: true)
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
            eTag: "one", cTag: nil, quickXorHash: nil
        )

        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, first])
        let firstCount = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/one")!,
            rootID: "root"
        )
        XCTAssertEqual(firstCount, 2)

        let deleted = RemoteDriveItem(
            id: "first", parentID: nil, name: "", relativePath: "", isFolder: false,
            isRoot: false, isDeleted: true, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let second = RemoteDriveItem(
            id: "second", parentID: "root", name: "second.txt", relativePath: "second.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 20, modifiedAt: nil,
            eTag: "two", cTag: nil, quickXorHash: nil
        )
        try await store.beginRefresh(copyCurrentSnapshot: true)
        try await store.ingestIntoStaging([deleted, second])

        let beforeCommit = try await store.currentSnapshot()
        XCTAssertEqual(beforeCommit.items, 2)
        let secondCount = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/two")!,
            rootID: nil
        )
        XCTAssertEqual(secondCount, 2)
    }

    func testMetadataPoliciesCanBeReappliedWithoutDeltaChanges() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDrivePolicyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let child = RemoteDriveItem(
            id: "child", parentID: "root", name: "report.docx",
            relativePath: "Projects/report.docx", isFolder: false, isRoot: false,
            isDeleted: false, size: 10, modifiedAt: nil, eTag: nil, cTag: nil,
            quickXorHash: nil, availabilityPolicy: .availableEvictable
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, child])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/policy")!,
            rootID: "root"
        )

        let document = MigrationPolicyDocument(folders: [
            FolderPolicyRecord(
                path: "Projects",
                pathKey: "projects",
                desiredAvailability: .keepDownloaded
            )
        ])
        let count = try await store.reapplyAvailabilityPolicies(
            using: MigrationPolicyStore(document: document)
        )

        XCTAssertEqual(count, 1)
        let updated = try await store.item(id: "child")
        XCTAssertEqual(updated?.availabilityPolicy, .keepDownloaded)
    }

    func testMetadataPolicyFingerprintSkipsUnchangedFullScan() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDrivePolicyFingerprintTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let child = RemoteDriveItem(
            id: "child", parentID: "root", name: "report.docx",
            relativePath: "Projects/report.docx", isFolder: false, isRoot: false,
            isDeleted: false, size: 10, modifiedAt: nil, eTag: nil, cTag: nil,
            quickXorHash: nil, availabilityPolicy: .availableEvictable
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, child])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/fingerprint")!,
            rootID: "root"
        )
        let policies = MigrationPolicyStore(document: MigrationPolicyDocument(folders: [
            FolderPolicyRecord(
                path: "Projects", pathKey: "projects", desiredAvailability: .keepDownloaded
            )
        ]))

        let first = try await store.reapplyAvailabilityPoliciesIfNeeded(
            using: policies,
            fingerprint: "policy-v1"
        )
        let second = try await store.reapplyAvailabilityPoliciesIfNeeded(
            using: policies,
            fingerprint: "policy-v1"
        )
        let changedFingerprint = try await store.reapplyAvailabilityPoliciesIfNeeded(
            using: policies,
            fingerprint: "policy-v2"
        )

        XCTAssertEqual(first, 1)
        XCTAssertNil(second)
        XCTAssertEqual(changedFingerprint, 0)
    }

    func testUserFolderPolicyIsRecursiveAndSurvivesRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveUserPolicyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil
        )
        let folder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Projects", relativePath: "Projects",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "folder-v1", cTag: nil, quickXorHash: nil,
            availabilityPolicy: .availableEvictable
        )
        let child = RemoteDriveItem(
            id: "child", parentID: "folder", name: "report.docx",
            relativePath: "Projects/report.docx", isFolder: false, isRoot: false,
            isDeleted: false, size: 10, modifiedAt: nil, eTag: "v1", cTag: nil,
            quickXorHash: nil, availabilityPolicy: .availableEvictable
        )
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, child])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/user-policy-1")!,
            rootID: "root"
        )

        try await store.setUserAvailabilityPolicy(itemIDs: ["folder"], policy: .keepDownloaded)
        let pendingKeepActions = try await store.pendingKeepDownloadedActionIDs()
        XCTAssertEqual(pendingKeepActions, ["folder"])
        let pinnedFolder = try await store.item(id: "folder")
        let pinnedChild = try await store.item(id: "child")
        XCTAssertEqual(pinnedFolder?.availabilityPolicy, .keepDownloaded)
        XCTAssertEqual(pinnedChild?.availabilityPolicy, .keepDownloaded)

        let refreshedFolder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Projects", relativePath: "Projects",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "folder-v2", cTag: nil, quickXorHash: nil,
            availabilityPolicy: .availableEvictable
        )
        let refreshedChild = RemoteDriveItem(
            id: "child", parentID: "folder", name: "report.docx",
            relativePath: "Projects/report.docx", isFolder: false, isRoot: false,
            isDeleted: false, size: 10, modifiedAt: nil, eTag: "v2", cTag: nil,
            quickXorHash: nil, availabilityPolicy: .availableEvictable
        )
        try await store.beginRefresh(copyCurrentSnapshot: true)
        try await store.ingestIntoStaging([refreshedFolder, refreshedChild])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "https://microsoftgraph.chinacloudapi.cn/delta/user-policy-2")!,
            rootID: nil
        )

        let refreshedPinnedFolder = try await store.item(id: "folder")
        let refreshedPinnedChild = try await store.item(id: "child")
        XCTAssertEqual(refreshedPinnedFolder?.availabilityPolicy, .keepDownloaded)
        XCTAssertEqual(refreshedPinnedChild?.availabilityPolicy, .keepDownloaded)

        try await store.completeKeepDownloadedAction(itemID: "folder")
        let completedKeepActions = try await store.pendingKeepDownloadedActionIDs()
        XCTAssertTrue(completedKeepActions.isEmpty)

        try await store.setUserAvailabilityPolicy(itemIDs: ["folder"], policy: .keepDownloaded)
        let resetCount = try await store.resetAllAvailabilityToCloudOnly()
        let resetFolder = try await store.item(id: "folder")
        let resetChild = try await store.item(id: "child")
        let pendingAfterReset = try await store.pendingKeepDownloadedActionIDs()
        let overridesAfterReset = try await store.userAvailabilityOverrideIDs(policy: .keepDownloaded)
        XCTAssertEqual(resetCount, 2)
        XCTAssertEqual(resetFolder?.availabilityPolicy, .cloudOnly)
        XCTAssertEqual(resetChild?.availabilityPolicy, .cloudOnly)
        XCTAssertTrue(pendingAfterReset.isEmpty)
        XCTAssertTrue(overridesAfterReset.isEmpty)
    }

    func testMetadataLockErrorsAreClassifiedAsTransient() {
        XCTAssertTrue(MetadataStoreError.sqlite("database is locked").isTransientContention)
        XCTAssertTrue(MetadataStoreError.sqlite("database table is locked").isTransientContention)
        XCTAssertFalse(MetadataStoreError.sqlite("disk I/O error").isTransientContention)
    }
    func testSingleFilePinAndReleaseDoNotRewriteUnrelatedOverrides() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("test.sqlite")
        let store = try MetadataStore(databaseURL: url)
        func record(_ id: String, root: Bool = false) -> RemoteDriveItem {
            RemoteDriveItem(id: id, parentID: root ? nil : "root", name: id,
                relativePath: root ? "" : id, isFolder: root, isRoot: root,
                isDeleted: false, size: root ? 0 : 12, modifiedAt: nil,
                eTag: "v1", cTag: "v1", quickXorHash: nil)
        }
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([record("root", root: true), record("selected"), record("unrelated")])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://audit")!, rootID: "root")
        try await store.setUserAvailabilityPolicy(itemIDs: ["unrelated"], policy: .keepDownloaded)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        let db = try XCTUnwrap(connection)
        defer { sqlite3_close(db) }
        let auditSQL = """
            CREATE TABLE unrelated_policy_writes(count INTEGER NOT NULL);
            INSERT INTO unrelated_policy_writes VALUES(0);
            CREATE TRIGGER unrelated_policy_write AFTER UPDATE OF availability_policy ON remote_items
            WHEN new.id='unrelated' BEGIN UPDATE unrelated_policy_writes SET count=count+1; END;
            """
        XCTAssertEqual(sqlite3_exec(db, auditSQL, nil, nil, nil), SQLITE_OK)
        try await store.setUserAvailabilityPolicy(itemIDs: ["selected"], policy: .keepDownloaded)
        try await store.setUserAvailabilityPolicy(itemIDs: ["selected"], policy: .cloudOnly)
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count FROM unrelated_policy_writes", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 0, "A single-file action must not write another pinned tree")
        let other = try await store.item(id: "unrelated")
        XCTAssertEqual(other?.availabilityPolicy, .keepDownloaded)
        let selected = try await store.item(id: "selected")
        XCTAssertEqual(selected?.availabilityPolicy, .cloudOnly)
    }

    func testQueuedReleaseAfterUploadAppliesWhenItemAppears() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveQueuedReleaseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil)
        let folder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Folder", relativePath: "Folder",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "f1", cTag: "f1", quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "bindrive-nas://queued-release")!, rootID: "root")

        let token = try await store.queueReleaseAfterUpload(
            itemID: "nas-queued", relativePath: "Folder/file.txt",
            now: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(token, 100, accuracy: 0.0001)
        let queuedToken = try await store.availabilityActionToken(itemID: "nas-queued", kind: "release")
        XCTAssertEqual(try XCTUnwrap(queuedToken), 100, accuracy: 0.0001)
        let before = try await store.item(id: "nas-queued")
        XCTAssertNil(before)
        let emptyBatch = try await store.releaseSpaceBatch(itemID: "nas-queued")
        XCTAssertEqual(emptyBatch?.token, 100)
        XCTAssertEqual(emptyBatch?.ids, [])
        let prematurelyComplete = try await store.releaseSpaceIsComplete(
            itemID: "nas-queued", token: token)
        XCTAssertFalse(prematurelyComplete)

        let file = RemoteDriveItem(
            id: "nas-queued", parentID: "folder", name: "file.txt",
            relativePath: "Folder/file.txt", isFolder: false, isRoot: false,
            isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: "v1",
            quickXorHash: nil, availabilityPolicy: .availableEvictable)
        try await store.applyRemoteCreation(file)
        let stored = try await store.item(id: "nas-queued")
        XCTAssertEqual(stored?.availabilityPolicy, .cloudOnly)
        let batch = try await store.releaseSpaceBatch(itemID: "nas-queued")
        XCTAssertEqual(batch?.token, 100)
        XCTAssertEqual(batch?.ids, ["nas-queued"])
    }

    func testQueuedReleaseAfterUploadOverridesExistingKeepPolicy() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveQueuedReleaseExisting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil)
        let file = RemoteDriveItem(
            id: "nas-existing", parentID: "root", name: "existing.txt",
            relativePath: "existing.txt", isFolder: false, isRoot: false,
            isDeleted: false, size: 9, modifiedAt: nil, eTag: "v1", cTag: "v1",
            quickXorHash: nil, availabilityPolicy: .keepDownloaded)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, file])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "bindrive-nas://queued-existing")!, rootID: "root")
        let token = try await store.queueReleaseAfterUpload(
            itemID: "nas-existing", relativePath: "existing.txt",
            now: Date(timeIntervalSince1970: 200))
        let updated = try await store.item(id: "nas-existing")
        XCTAssertEqual(updated?.availabilityPolicy, .cloudOnly)
        let queuedToken = try await store.availabilityActionToken(itemID: "nas-existing", kind: "release")
        XCTAssertEqual(try XCTUnwrap(queuedToken), token, accuracy: 0.0001)
    }

    func testReleaseIntentQueueRoundTripsAndReportsMalformedFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveReleaseIntentQueue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let createdAt = Date(timeIntervalSince1970: 300)
        let intent = PendingReleaseIntent(
            itemID: "nas-intent", relativePath: "Folder/file.txt", createdAt: createdAt)
        let url = try ReleaseIntentQueue.enqueue(intent, directory: directory)
        let first = try ReleaseIntentQueue.pending(directory: directory)
        XCTAssertEqual(first.intents.count, 1)
        XCTAssertEqual(first.intents.first?.intent.itemID, "nas-intent")
        XCTAssertEqual(first.intents.first?.intent.relativePath, "Folder/file.txt")
        XCTAssertEqual(
            try XCTUnwrap(first.intents.first?.intent.createdAt.timeIntervalSince1970),
            300,
            accuracy: 0.001
        )
        XCTAssertTrue(first.malformed.isEmpty)

        let poison = directory.appendingPathComponent("poison.json")
        try Data("not json".utf8).write(to: poison)
        let second = try ReleaseIntentQueue.pending(directory: directory)
        XCTAssertEqual(second.intents.count, 1)
        XCTAssertEqual(second.malformed.map(\.lastPathComponent), ["poison.json"])

        ReleaseIntentQueue.remove(url)
        ReleaseIntentQueue.remove(poison)
        let empty = try ReleaseIntentQueue.pending(directory: directory)
        XCTAssertTrue(empty.intents.isEmpty)
        XCTAssertTrue(empty.malformed.isEmpty)
    }

    func testNASItemPermissionsPersistAndAreRemovedWithDeletion() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDrivePermissions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("metadata.sqlite"))
        let root = RemoteDriveItem(
            id: "root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil,
            cTag: nil, quickXorHash: nil)
        let folder = RemoteDriveItem(
            id: "folder", parentID: "root", name: "Folder", relativePath: "Folder",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "f1", cTag: "f1", quickXorHash: nil)
        let permissions = NASItemPermissions(
            canRead: true, canWrite: false, canDelete: false,
            canAppend: false, canExecute: false)
        let file = RemoteDriveItem(
            id: "file", parentID: "folder", name: "file.txt", relativePath: "Folder/file.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 5,
            modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil,
            permissions: permissions)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, folder, file])
        _ = try await store.commitRefresh(
            deltaLink: URL(string: "bindrive-nas://permissions")!, rootID: "root")
        let stored = try await store.itemPermissions(itemIDs: [file.id])
        XCTAssertEqual(stored[file.id], permissions)
        try await store.applyRemoteDeletion(of: file)
        let after = try await store.itemPermissions(itemIDs: [file.id])
        XCTAssertTrue(after.isEmpty)
    }
}
