import XCTest
import SQLite3
@testable import BinDriveSyncKernel

final class RebuildRecoveryTests: XCTestCase, @unchecked Sendable {
    func testSystemTrashNeverReceivesAnOrphanRemovalDisposition() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = String(repeating: "a", count: 64)
        func local(_ path: String) -> LocalInventoryResult {
            .init(path: path, status: "present", rootIdentity: "root", identity: "inode", generation: "g1",
                  kind: .file, presence: .placeholder, size: 100)
        }
        XCTAssertTrue(RebuildSourceIdentity.isSystemTrashPath(".Trash/file"))
        XCTAssertTrue(RebuildSourceIdentity.isSystemTrashPath(".trash/file"))
        XCTAssertFalse(RebuildSourceIdentity.isSystemTrashPath("folder/.Trash/file"))
        XCTAssertFalse(RebuildSourceIdentity.isSystemTrashPath(".Trash-other/file"))
        let trash = try RebuildDatalessDisposition(requestID: "trash", local: local(".Trash/file"), nasDirectorySnapshot: hash)
        let nested = try RebuildDatalessDisposition(requestID: "nested", local: local("folder/.Trash/file"), nasDirectorySnapshot: hash)
        let store = try RebuildRecoveryStore(url: directory.appendingPathComponent("recovery.sqlite"), scope: "scope", domain: "domain",
            epoch: "epoch", rootIdentity: "root", sourceSHA256: hash, reviewSHA256: hash, archiveSHA256: hash, create: true)
        try await store.seedApprovedPaths([local(".Trash/file"), local("folder/.Trash/file")])
        do { try await store.record(trash); XCTFail("system trash must not be removed as an orphan") } catch {}
        try await store.record(nested)
        var decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(nested)) as? [String: Any])
        decoded["path"] = ".Trash/file"
        let historical = try JSONDecoder().decode(RebuildDatalessDisposition.self, from: JSONSerialization.data(withJSONObject: decoded))
        do { try await store.record(historical); XCTFail("decoded legacy input must not bypass the trash boundary") } catch {}
        let saved = try await store.disposition(requestID: "nested")
        XCTAssertEqual(saved, nested)
    }

    func testAncestorEvidenceIsBoundToApprovedPlaceholderAndSurvivesReopen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("recovery.sqlite"), hash = String(repeating: "a", count: 64)
        func open(_ create: Bool = false) throws -> RebuildRecoveryStore {
            try .init(url: url, scope: "scope", domain: "domain", epoch: "epoch", rootIdentity: "root",
                      sourceSHA256: hash, reviewSHA256: hash, archiveSHA256: hash, create: create)
        }
        let local = LocalInventoryResult(path: "parent/missing/file", status: "present", rootIdentity: "root",
            identity: "inode", generation: "generation", kind: .file, presence: .placeholder, size: 10)
        let ancestor = NASObjectObservation(path: "parent", kind: "directory", device: 1, inode: 2, size: 0,
                                            mtime_ns: 3, ctime_ns: 4, sha256: "", md5: "")
        let initial = NASDirectoryManifest(path: "parent", directory: ancestor, entries: [], snapshot: "")
        let manifest = NASDirectoryManifest(path: "parent", directory: ancestor, entries: [], snapshot: try initial.digest())
        let proof = try XCTUnwrap(manifest.missingDescendantProof(path: local.path, expectedAncestor: ancestor))
        let recovery = try open(true)
        try await recovery.seedApprovedPaths([local])
        let disposition = try RebuildDatalessDisposition(requestID: "native-request", local: local,
            nasDirectorySnapshot: proof.snapshot, ancestorProof: proof)
        try await recovery.record(disposition)
        let reopened = try open()
        let saved = try await reopened.disposition(requestID: "native-request")
        XCTAssertEqual(saved, disposition)
        XCTAssertEqual(saved?.ancestorProof, proof)
        XCTAssertThrowsError(try RebuildDatalessDisposition(requestID: "mismatch", local: local,
            nasDirectorySnapshot: hash, ancestorProof: proof))
        let wrong = NASMissingDescendantProof(targetPath: "parent/other/file", ancestorPath: "parent",
            ancestorDevice: 1, ancestorInode: 2, missingComponent: "other", snapshot: proof.snapshot)
        XCTAssertThrowsError(try RebuildDatalessDisposition(requestID: "wrong", local: local,
            nasDirectorySnapshot: proof.snapshot, ancestorProof: wrong))
        let legacy = try RebuildDatalessDisposition(requestID: "legacy", local: local, nasDirectorySnapshot: hash)
        var encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        encoded.removeValue(forKey: "ancestorProof")
        let decoded = try JSONDecoder().decode(RebuildDatalessDisposition.self, from: JSONSerialization.data(withJSONObject: encoded))
        XCTAssertNil(decoded.ancestorProof)
    }

    func testOnlyApprovedDatalessFilesCanBeRecordedAndHistorySurvivesReopen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:directory) }
        let url=directory.appendingPathComponent("recovery.sqlite"),hash=String(repeating:"a",count:64)
        func open(_ root:String = "root",create:Bool = false) throws -> RebuildRecoveryStore {
            try .init(url:url,scope:"scope",domain:"domain",epoch:"epoch",rootIdentity:root,sourceSHA256:hash,reviewSHA256:hash,archiveSHA256:hash,create:create)
        }
        func local(_ path:String = "ghost",presence:LocalPresence = .placeholder,kind:ObjectKind = .file,identity:String = "inode",generation:String = "g1") -> LocalInventoryResult {
            .init(path:path,status:"present",rootIdentity:"root",identity:identity,generation:generation,kind:kind,presence:presence,size:100)
        }
        let archive=try open(create:true)
        try await archive.seedApprovedPaths([local()])
        let proof=try RebuildDatalessDisposition(requestID:"request",local:local(),nasDirectorySnapshot:hash,tagData:Data("tags".utf8))
        try await archive.record(proof);try await archive.record(proof)
        let reopened=try open()
        let saved=try await reopened.disposition(requestID:"request");XCTAssertEqual(saved,proof)
        let fresh=try RebuildDatalessDisposition(requestID:"request",local:local(generation:"g2"),nasDirectorySnapshot:String(repeating:"b",count:64),tagData:Data("new-tags".utf8))
        try await reopened.record(fresh)
        let latest=try await reopened.disposition(requestID:"request");XCTAssertEqual(latest,fresh)
        var handle:OpaquePointer?;XCTAssertEqual(sqlite3_open_v2(url.path,&handle,SQLITE_OPEN_READONLY,nil),SQLITE_OK)
        defer { sqlite3_close(handle) }
        var statement:OpaquePointer?;XCTAssertEqual(sqlite3_prepare_v2(handle,"SELECT count(*) FROM history",-1,&statement,nil),SQLITE_OK)
        defer { sqlite3_finalize(statement) };XCTAssertEqual(sqlite3_step(statement),SQLITE_ROW);XCTAssertEqual(sqlite3_column_int(statement,0),2)
        XCTAssertThrowsError(try open("different-root"))
        do { try await reopened.record(RebuildDatalessDisposition(requestID:"other",local:local("unapproved"),nasDirectorySnapshot:hash));XCTFail("unapproved path") } catch {}
        do { try await reopened.record(RebuildDatalessDisposition(requestID:"request",local:local(identity:"new-inode"),nasDirectorySnapshot:hash));XCTFail("replaced local file") } catch {}
        XCTAssertThrowsError(try RebuildDatalessDisposition(requestID:"resident",local:local(presence:.materialized),nasDirectorySnapshot:hash))
        XCTAssertThrowsError(try RebuildDatalessDisposition(requestID:"directory",local:local(kind:.directory),nasDirectorySnapshot:hash))
    }
}
