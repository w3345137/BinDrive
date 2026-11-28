import Foundation
import SQLite3
import XCTest
@testable import BinDriveCore

final class ContentFingerprintTests: XCTestCase {
    private func item(eTag: String? = "etag", cTag: String? = "content-v1", size: Int64 = 12,
                      path: String = "file", hash: String? = nil) -> RemoteDriveItem {
        RemoteDriveItem(id: "file", parentID: "root", name: path, relativePath: path,
            isFolder: false, isRoot: false, isDeleted: false, size: size, modifiedAt: nil,
            eTag: eTag, cTag: cTag, quickXorHash: nil, contentFingerprint: hash)
    }

    private func fixture(_ file: RemoteDriveItem) async throws -> (URL, MetadataStore) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Fingerprint-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("synthetic.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "root", cTag: nil, quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, file])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://fingerprint-test")!, rootID: root.id)
        return (directory, store)
    }

    func testCTagOnlyChangeDoesNotInheritOldHashWithSameOrMissingETag() async throws {
        for eTag in ["same-etag" as String?, nil] {
            let old = item(eTag: eTag)
            let (directory, store) = try await fixture(old)
            defer { try? FileManager.default.removeItem(at: directory) }
            try await store.recordContentFingerprint(for: old, hash: "old-body-md5")
            let previousValue = try await store.item(id: old.id)
            let previous = try XCTUnwrap(previousValue)
            XCTAssertEqual(previous.contentFingerprint, "old-body-md5")
            // A mutation may carry an inherited property. It must not register
            // that old hash as integrity evidence for the new content version.
            let changed = item(eTag: eTag, cTag: "content-v2", hash: previous.contentFingerprint)
            try await store.applyRemoteMutation(changed, replacing: previous)
            let current = try await store.item(id: old.id)
            XCTAssertNil(current?.contentFingerprint)
            do {
                try await store.recordContentFingerprint(for: old, hash: "late-old-body")
                XCTFail("A stale cTag snapshot cannot register a hash for the new body")
            } catch MetadataStoreError.staleDirectorySnapshot {}
            try await store.recordContentFingerprint(for: changed, hash: "correct-new-body")
            let reopened = try MetadataStore(databaseURL: directory.appendingPathComponent("synthetic.sqlite"))
            let verified = try await reopened.item(id: old.id)
            XCTAssertEqual(verified?.contentFingerprint, "correct-new-body")
        }
    }

    func testSizeAndPathArePartOfFingerprintWriteCAS() async throws {
        let original = item()
        let (directory, store) = try await fixture(original)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await store.recordContentFingerprint(for: original, hash: "verified-v1")
        let changed = item(size: 24)
        try await store.applyRemoteMutation(changed, replacing: original)
        let resized = try await store.item(id: original.id)
        XCTAssertNil(resized?.contentFingerprint)
        do {
            try await store.recordContentFingerprint(for: original, hash: "wrong-size")
            XCTFail("Same tags do not authorize a different sized body")
        } catch MetadataStoreError.staleDirectorySnapshot {}
        try await store.recordContentFingerprint(for: changed, hash: "verified-v2")
        let withHash = try await store.item(id: original.id)
        let moved = item(size: 24, path: "moved", hash: withHash?.contentFingerprint)
        try await store.applyRemoteMutation(moved, replacing: changed)
        let renamed = try await store.item(id: original.id)
        XCTAssertEqual(renamed?.contentFingerprint, "verified-v2", "A namespace-only move preserves the proven body")
        do {
            try await store.recordContentFingerprint(for: changed, hash: "late-at-old-path")
            XCTFail("A stale namespace snapshot cannot publish integrity evidence")
        } catch MetadataStoreError.staleDirectorySnapshot {}
    }

    func testLegacyETagOnlyEvidenceIsIgnoredUntilReverified() async throws {
        let original = item()
        let (directory, store) = try await fixture(original)
        defer { try? FileManager.default.removeItem(at: directory) }
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("synthetic.sqlite").path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database,
            "INSERT INTO metadata(key,value) VALUES('content-fingerprint:file','etag|unversioned-old-hash')",
            nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)
        let legacy = try await store.item(id: original.id)
        XCTAssertNil(legacy?.contentFingerprint)
        try await store.recordContentFingerprint(for: original, hash: "freshly-verified")
        let verified = try await store.item(id: original.id)
        XCTAssertEqual(verified?.contentFingerprint, "freshly-verified")
    }

    func testDiscoveryDoesNotCarryOldHashAcrossCTagOnlyChange() async throws {
        let original = item()
        let (directory, store) = try await fixture(original)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await store.recordContentFingerprint(for: original, hash: "old-body")
        let count = try await store.mergeRemoteChildrenForDiscovery([item(cTag: "content-v2")], parentID: "root")
        XCTAssertEqual(count, 1)
        let updated = try await store.item(id: original.id)
        XCTAssertEqual(updated?.cTag, "content-v2")
        XCTAssertNil(updated?.contentFingerprint)
    }
}
