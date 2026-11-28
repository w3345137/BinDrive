import Foundation
import SQLite3
import XCTest
@testable import BinDriveCore

final class IncrementalPolicyScopeTests: XCTestCase {
    private func item(_ id: String, parent: String?, path: String, folder: Bool = false) -> RemoteDriveItem {
        RemoteDriveItem(id: id, parentID: parent, name: path.split(separator: "/").last.map(String.init) ?? "root",
            relativePath: path, isFolder: folder, isRoot: parent == nil, isDeleted: false,
            size: folder ? 0 : 10, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil)
    }

    func testSmallIncrementalRefreshDoesNotRewriteUnrelatedPolicyRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("db.sqlite")
        let store = try MetadataStore(databaseURL: url)
        let root = item("root", parent: nil, path: "", folder: true)
        let scope = item("scope", parent: "root", path: "scope", folder: true)
        let folder = item("folder", parent: "scope", path: "scope/folder", folder: true)
        let unrelated = item("other", parent: "scope", path: "scope/other")
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, scope, folder, unrelated])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        try await store.setUserAvailabilityPolicy(itemIDs: ["scope"], policy: .cloudOnly)
        try await store.setUserAvailabilityPolicy(itemIDs: ["folder"], policy: .keepDownloaded)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE write_probe(id TEXT); CREATE TRIGGER unrelated_write AFTER UPDATE ON remote_items WHEN new.id='other' BEGIN INSERT INTO write_probe VALUES(new.id); END;", nil, nil, nil), SQLITE_OK)
        let file = item("new", parent: "folder", path: "scope/folder/new")
        _ = try await store.commitIncrementalRefresh(deltaLink: URL(string: "bindrive-nas://delta")!, rootID: nil, changedItems: [file])
        let policy = try await store.item(id: "new")?.availabilityPolicy
        XCTAssertEqual(policy, .keepDownloaded, "Most specific recursive rule must win")
        var query: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*) FROM write_probe", -1, &query, nil), SQLITE_OK)
        defer { sqlite3_finalize(query) }
        XCTAssertEqual(sqlite3_step(query), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(query, 0), 0, "Unrelated files must not be rewritten by a one-item refresh")
    }

    func testMovedFolderReevaluatesDescendantInheritance() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("db.sqlite"))
        let records = [item("root", parent: nil, path: "", folder: true),
                       item("scope", parent: "root", path: "scope", folder: true),
                       item("kept", parent: "scope", path: "scope/kept", folder: true),
                       item("moved", parent: "scope", path: "scope/moved", folder: true),
                       item("child", parent: "moved", path: "scope/moved/child")]
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging(records)
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        try await store.setUserAvailabilityPolicy(itemIDs: ["scope"], policy: .cloudOnly)
        try await store.setUserAvailabilityPolicy(itemIDs: ["kept"], policy: .keepDownloaded)
        _ = try await store.commitIncrementalRefresh(deltaLink: URL(string: "bindrive-nas://delta")!, rootID: nil,
            changedItems: [item("moved", parent: "kept", path: "scope/kept/moved", folder: true)])
        let child = try await store.item(id: "child")
        XCTAssertEqual(child?.relativePath, "scope/kept/moved/child")
        XCTAssertEqual(child?.availabilityPolicy, .keepDownloaded)
    }
}
