import Foundation
import SQLite3
import XCTest
@testable import BinDriveCore

final class ManifestActivityRetirementTests: XCTestCase, @unchecked Sendable {
    private func record(_ id: String, folder: Bool = false, deleted: Bool = false) -> RemoteDriveItem {
        let parent: String? = id == "nas-root" ? nil : id == "outer" ? "nas-root" : id == "inner" ? "outer" : "inner"
        let path = id == "nas-root" ? "" : id == "outer" ? "outer" : id == "inner" ? "outer/inner" : "outer/inner/" + id
        return RemoteDriveItem(id: id, parentID: parent, name: id, relativePath: path, isFolder: folder,
            isRoot: id == "nas-root", isDeleted: deleted, size: folder ? 0 : 12, modifiedAt: nil,
            eTag: "e1", cTag: "c1", quickXorHash: nil)
    }

    private func fixture() async throws -> (URL, MetadataStore) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("local.sqlite"))
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([record("nas-root", folder: true), record("outer", folder: true), record("inner", folder: true)]
            + ["failed", "active", "uploadFailed", "uploadActive", "replacement"].map { record($0) })
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "nas-root")
        return (directory, store)
    }

    private func importFinalNamespace(_ store: MetadataStore, directory: URL, full: Bool) async throws {
        if !full {
            _ = try await store.commitIncrementalRefresh(deltaLink: URL(string: "bindrive-nas://delta")!, rootID: "nas-root",
                changedItems: ["failed", "active", "uploadFailed", "uploadActive"].map { record($0, deleted: true) })
            return
        }
        let manifest = directory.appendingPathComponent("manifest.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(manifest.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT);
            CREATE TABLE items(id TEXT PRIMARY KEY,parent_id TEXT,name TEXT,relative_path TEXT,is_folder INTEGER,is_root INTEGER,size INTEGER,modified_at REAL,etag TEXT,ctag TEXT);
            INSERT INTO metadata VALUES('schema_version','1'),('generation','g2'),('generated_at','4102444800'),('item_count','4');
            INSERT INTO items VALUES
            ('nas-root',NULL,'nas-root','',1,1,0,NULL,'e1','c1'),
            ('outer','nas-root','outer','outer',1,0,0,NULL,'e1','c1'),
            ('inner','outer','inner','outer/inner',1,0,0,NULL,'e1','c1'),
            ('new-source-id','inner','replacement','outer/inner/replacement',0,0,12,NULL,'e2','c2');
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        _ = try await store.importNASManifest(at: manifest)
    }

    private func checkProtection(full: Bool) async throws {
        let (directory, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var retained = Set<String>()
        let failed = try await store.startTransfer(direction: .download, relativePath: "outer/inner/failed", totalBytes: 12)
        try await store.failTransfer(id: failed, error: "obsolete download")
        let active = try await store.startTransfer(direction: .download, relativePath: "outer/inner/active", totalBytes: 12)
        retained.insert(active)
        let uploadFailed = try await store.startTransfer(direction: .upload, relativePath: "outer/inner/uploadFailed", totalBytes: 12)
        try await store.failTransfer(id: uploadFailed, error: "unsent payload must remain visible")
        retained.insert(uploadFailed)
        retained.insert(try await store.startTransfer(direction: .upload, relativePath: "outer/inner/uploadActive", totalBytes: 12))
        for path in ["outer/inner/replacement", "local-only-never-canonical"] {
            let id = try await store.startTransfer(direction: .download, relativePath: path, totalBytes: 12)
            try await store.failTransfer(id: id, error: "retain this evidence")
            retained.insert(id)
        }
        try await importFinalNamespace(store, directory: directory, full: full)
        let current = try await store.transfersForFileProviderBadges()
        XCTAssertEqual(Set(current.map(\.id)), retained)
        let history = try await store.recentTransfers(direction: .download, limit: 20)
        XCTAssertTrue(history.contains { $0.id == failed && $0.status == .failed }, "Retiring a stale projection must preserve diagnostic history")
    }

    func testFullManifestRetiresOnlyDeletedCanonicalFailedDownloads() async throws {
        try await checkProtection(full: true)
    }

    func testIncrementalManifestRetiresOnlyDeletedCanonicalFailedDownloads() async throws {
        try await checkProtection(full: false)
    }

    private func checkAncestors(full: Bool) async throws {
        let (directory, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = try await store.startTransfer(direction: .download, relativePath: "outer/inner/failed", totalBytes: 12)
        try await store.failTransfer(id: id, error: "obsolete download")
        let before = try await store.changeRevision()
        try await importFinalNamespace(store, directory: directory, full: full)
        let after = try await store.changeRevision()
        let delta = try await store.remoteChanges(after: before, through: after, offset: 0, limit: 100)
        for identifier in ["inner", "outer", "nas-root"] {
            XCTAssertTrue(delta.updated.contains { $0.id == identifier }, "Deep deletion must invalidate every surviving cached ancestor")
        }
        let current = try await store.transfersForFileProviderBadges()
        XCTAssertEqual(FileProviderActivityIndex(transfers: current).resolve(relativePath: "outer", isFolder: true), .idle)
    }

    func testFullManifestClearsEveryAncestorOfDeletedFailure() async throws {
        try await checkAncestors(full: true)
    }

    func testIncrementalManifestClearsEveryAncestorOfDeletedFailure() async throws {
        try await checkAncestors(full: false)
    }
}
