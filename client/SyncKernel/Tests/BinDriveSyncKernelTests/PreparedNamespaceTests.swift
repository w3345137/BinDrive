import XCTest
import SQLite3
import CryptoKit
@testable import BinDriveSyncKernel

final class PreparedNamespaceTests: XCTestCase, @unchecked Sendable {
    func testCleanupHoldSnapshotFencesNewDescendantsAndRejectsTampering() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("plan.sqlite")
        FileManager.default.createFile(atPath:url.path,contents:Data(),attributes:[.posixPermissions:0o600])
        var handle: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        let holds: [[String: String]] = [
            ["path":"Dócs 2", "kind":"directory", "decision":"remove_confirmed_duplicate", "systemState":"not_requested"],
            ["path":"orphan.json", "kind":"file", "decision":"remove_missing_placeholder", "systemState":"system_outcome_unknown"],
            ["path":"Parent/Duplicate 2", "kind":"file", "decision":"remove_confirmed_duplicate", "systemState":"not_requested"],
            ["path":"Missing/Directory", "kind":"directory", "decision":"preserve_missing_directory", "systemState":"not_requested"],
            ["path":"work/.rsync-partial", "kind":"directory", "decision":"preserve_recovery_artifact", "systemState":"not_requested"]
        ]
        let payload = try JSONSerialization.data(withJSONObject: holds, options: [.sortedKeys])
        let digest = SHA256.hash(data: payload).map { String(format:"%02x", $0) }.joined()
        let manifest: [String: Any] = ["rootIdentity":"root", "NASScope":"scope", "preserveResidencyRequired":true,
            "executableOperations":0, "legacyJobsImported":0, "cleanupHoldCount":5, "cleanupHoldSHA256":digest]
        func quote(_ data: Data) -> String { "'" + String(decoding:data,as:UTF8.self).replacingOccurrences(of:"'",with:"''") + "'" }
        let orphan: [String:Any] = ["path":"orphan.json","status":"present","rootIdentity":"root","kind":"file",
            "presence":"placeholder","size":3,"identity":"inode","generation":"generation"]
        let sql = """
            CREATE TABLE manifest(slot INTEGER,payload TEXT);
            INSERT INTO manifest VALUES(1,\(quote(try JSONSerialization.data(withJSONObject:manifest))));
            CREATE TABLE cleanup_hold_snapshot(slot INTEGER,payload TEXT);
            INSERT INTO cleanup_hold_snapshot VALUES(1,\(quote(payload)));
            CREATE TABLE plan(path TEXT,action TEXT,policy TEXT,residency TEXT,local TEXT,nas TEXT,catalog TEXT);
            INSERT INTO plan VALUES('Dócs 2','holdUserCleanup','cloud_only','materialized',NULL,NULL,'[]');
            INSERT INTO plan VALUES('orphan.json','recoverLocalPlaceholderWithoutNAS','cloud_only','placeholder',\(quote(try JSONSerialization.data(withJSONObject:orphan))),NULL,'[]');
            INSERT INTO plan VALUES('ordinary','createLocalDirectoryCandidate','keep_downloaded','materialized',NULL,NULL,'[]');
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK); sqlite3_close(db)
        let store = try RebuildImportPlan(url:url,scope:"scope",rootIdentity:"root",sourceSHA256:String(repeating:"a",count:64))
        XCTAssertTrue(store.hasCleanupHolds)
        XCTAssertNoThrow(try store.requireCleanupSnapshot())
        let exact = try await store.isCleanupHeld(path:"DÓCS 2")
        let descendant = try await store.isCleanupHeld(path:"Do\u{301}cs 2/new/file.txt")
        let unrelated = try await store.isCleanupHeld(path:"Dócs 20/new")
        let ancestor = try await store.overlapsCleanupHold(path:"parent")
        let sibling = try await store.overlapsCleanupHold(path:"parent/ordinary")
        let preserved = try await store.isCleanupHeld(path:"missing/directory/new")
        let preservedParent = try await store.overlapsCleanupHold(path:"missing")
        let artifact = try await store.isCleanupHeld(path:"work/.rsync-partial/piece")
        let artifactSibling = try await store.isCleanupHeld(path:"work/ordinary")
        let heldEntry = try await store.entry(path:"orphan.json")
        let candidates = try await store.localCreationCandidates(afterPath:"",limit:8)
        let recoveries = try await store.recoveryCandidates(parentPath:"")
        XCTAssertTrue(exact); XCTAssertTrue(descendant); XCTAssertFalse(unrelated)
        XCTAssertTrue(ancestor); XCTAssertFalse(sibling)
        XCTAssertTrue(preserved); XCTAssertTrue(preservedParent); XCTAssertTrue(artifact); XCTAssertFalse(artifactSibling)
        XCTAssertEqual(heldEntry?.action,"holdUserCleanup")
        XCTAssertEqual(candidates.map(\.path),["ordinary"])
        XCTAssertTrue(recoveries.isEmpty)
        var invalidHolds = holds
        invalidHolds[4]["systemState"] = "verified_in_trash"
        let invalidPayload = try JSONSerialization.data(withJSONObject: invalidHolds, options: [.sortedKeys])
        var invalidManifest = manifest
        invalidManifest["cleanupHoldSHA256"] = SHA256.hash(data: invalidPayload).map { String(format:"%02x", $0) }.joined()
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let invalidDB = try XCTUnwrap(handle)
        let invalidSQL = "UPDATE cleanup_hold_snapshot SET payload=\(quote(invalidPayload)); UPDATE manifest SET payload=\(quote(try JSONSerialization.data(withJSONObject:invalidManifest)));"
        XCTAssertEqual(sqlite3_exec(invalidDB,invalidSQL,nil,nil,nil),SQLITE_OK);sqlite3_close(invalidDB)
        XCTAssertThrowsError(try RebuildImportPlan(url:url,scope:"scope",rootIdentity:"root",sourceSHA256:String(repeating:"a",count:64)))
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let mutate = try XCTUnwrap(handle)
        let tamper = "UPDATE manifest SET payload=\(quote(try JSONSerialization.data(withJSONObject:manifest))); UPDATE cleanup_hold_snapshot SET payload='[]';"
        XCTAssertEqual(sqlite3_exec(mutate,tamper,nil,nil,nil),SQLITE_OK)
        sqlite3_close(mutate)
        XCTAssertThrowsError(try RebuildImportPlan(url:url,scope:"scope",rootIdentity:"root",sourceSHA256:String(repeating:"a",count:64)))
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let broken = try XCTUnwrap(handle)
        var partial = manifest; partial.removeValue(forKey:"cleanupHoldSHA256")
        let reset = "UPDATE cleanup_hold_snapshot SET payload=\(quote(payload)); UPDATE manifest SET payload=\(quote(try JSONSerialization.data(withJSONObject:partial)));"
        XCTAssertEqual(sqlite3_exec(broken,reset,nil,nil,nil),SQLITE_OK);sqlite3_close(broken)
        XCTAssertThrowsError(try RebuildImportPlan(url:url,scope:"scope",rootIdentity:"root",sourceSHA256:String(repeating:"a",count:64)))
    }
    func testHistoricalIdentityHoldsDifferentBirthForSameDeviceAndInode() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("review.json"), plan = String(repeating: "a", count: 64), archive = String(repeating: "b", count: 64)
        let document: [String: Any] = ["schema": 1, "scope": "scope", "domain": "domain", "epoch": "epoch",
            "rootIdentity": "root", "planSHA256": plan, "archiveManifestSHA256": archive,
            "entries": [["kind": "file", "localIdentity": "dev=12;ino=34;birth=1700000000.1", "oldPath": "old-file"]]]
        let data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let review = try RebuildHistoricalIdentityReview.load(url: url,
            descriptor: .init(sha256: sha, archiveManifestSHA256: archive, count: 1),
            scope: "scope", domain: "domain", epoch: "epoch", rootIdentity: "root", planSHA256: plan)
        XCTAssertThrowsError(try review.requireUnambiguous(kind: .file, rootIdentity: "root", localIdentity: "dev=12;ino=34;birth=0.0", relativePath: "new-file"))
        XCTAssertThrowsError(try review.requireUnambiguous(kind: .file, rootIdentity: "root", localIdentity: "dev=12;ino=34;birth=1700000001.1", relativePath: "new-file"))
        XCTAssertNoThrow(try review.requireUnambiguous(kind: .file, rootIdentity: "root", localIdentity: "dev=12;ino=34;birth=0.0", relativePath: "old-file"))
        XCTAssertNoThrow(try review.requireUnambiguous(kind: .file, rootIdentity: "root", localIdentity: "dev=12;ino=35;birth=0.0", relativePath: "new-file"))
        XCTAssertNoThrow(try review.requireUnambiguous(kind: .directory, rootIdentity: "root", localIdentity: "dev=12;ino=34;birth=0.0", relativePath: "new-file"))
    }
    func testHistoricalIdentityReviewIsBoundAndFailsClosedOnTampering() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("review.json"), plan = String(repeating: "a", count: 64), archive = String(repeating: "b", count: 64)
        let document: [String: Any] = ["schema": 1, "scope": "scope", "domain": "domain", "epoch": "epoch",
            "rootIdentity": "root", "planSHA256": plan, "archiveManifestSHA256": archive,
            "entries": [["kind": "directory", "localIdentity": "inode-old", "oldPath": "old-dir"],
                        ["kind": "file", "localIdentity": "inode-file", "oldPath": "old-file"]]]
        let data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let descriptor = RebuildHistoricalIdentityReviewDescriptor(sha256: sha, archiveManifestSHA256: archive, count: 2)
        func load(_ scope: String = "scope") throws -> RebuildHistoricalIdentityReview {
            try .load(url: url, descriptor: descriptor, scope: scope, domain: "domain", epoch: "epoch", rootIdentity: "root", planSHA256: plan)
        }
        let review = try load()
        XCTAssertThrowsError(try review.requireUnambiguous(kind: .directory, rootIdentity: "root", localIdentity: "inode-old", relativePath: "new-dir"))
        XCTAssertThrowsError(try review.requireUnambiguous(kind: .file, rootIdentity: "root", localIdentity: "inode-file", relativePath: "new-file"))
        XCTAssertThrowsError(try review.requireUnambiguous(kind: .file, rootIdentity: "other-root", localIdentity: "new-inode", relativePath: "new-file"))
        XCTAssertNoThrow(try review.requireUnambiguous(kind: .directory, rootIdentity: "root", localIdentity: "inode-old", relativePath: "old-dir"))
        XCTAssertNoThrow(try review.requireUnambiguous(kind: .file, rootIdentity: "root", localIdentity: "inode-old", relativePath: "new-file"))
        XCTAssertNoThrow(try review.requireUnambiguous(kind: .directory, rootIdentity: "root", localIdentity: "new-inode", relativePath: "new-dir"))
        XCTAssertThrowsError(try load("other-scope"))
        try Data("tampered".utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertThrowsError(try load(), "a cached review must not survive a changed file")
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try load(), "a missing required guard must fail closed")
    }
    func testPreparedStoreRequiresSameHistoricalReviewInSourceAndEpoch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plan = String(repeating: "a", count: 64), archive = String(repeating: "b", count: 64)
        let document: [String: Any] = ["schema": 1, "scope": "scope", "domain": "domain", "epoch": "epoch", "rootIdentity": "root-inode",
            "planSHA256": plan, "archiveManifestSHA256": archive,
            "entries": [["kind": "directory", "localIdentity": "inode-old", "oldPath": "old-dir"]]]
        let data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        let index = dir.appendingPathComponent("historical-identity-review.json")
        FileManager.default.createFile(atPath: index.path, contents: data, attributes: [.posixPermissions: 0o600])
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let source: [String: Any] = ["scope": "scope", "domain": "domain", "epoch": "epoch", "rootID": "root",
            "sourceNamespaceSHA256": String(repeating: "c", count: 64), "sourceReconciliationSHA256": plan,
            "rootIdentity": "root-inode", "preserveResidencyRequired": true,
            "historicalIdentityReview": ["sha256": sha, "archiveManifestSHA256": archive, "count": 1]]
        try JSONSerialization.data(withJSONObject: source).write(to: dir.appendingPathComponent("rebuild-source.json"))
        var marker = RebuildImportEpoch(epoch: "epoch", scope: "scope", domain: "domain", rootIdentity: "root-inode",
            namespaceSHA256: String(repeating: "c", count: 64), reconciliationSHA256: plan,
            previousBackingStoreIdentity: Data("old".utf8).base64EncodedString(), phase: "importing")
        marker.historicalIdentityReviewSHA256 = sha
        let markerURL = dir.appendingPathComponent("reimport-epoch.json")
        try JSONEncoder().encode(marker).write(to: markerURL)
        let observation = NASObjectObservation(path: "", kind: "directory", device: 1, inode: 2, size: 0,
            mtime_ns: 3, ctime_ns: 4, sha256: "", md5: "")
        let root = NASObjectRecord(id: NASObjectWire.remoteID(scope: "scope", client: "client", nativeID: "root"),
            client: "client", native_id: "root", parent: "", revision: String(repeating: "d", count: 64), observation: observation, deleted: false)
        func quote(_ data: Data) -> String { "'" + String(decoding: data, as: UTF8.self).replacingOccurrences(of: "'", with: "''") + "'" }
        func makeDB(_ name: String, sql: String) throws {
            let url = dir.appendingPathComponent(name)
            FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
            var handle: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
            let db = try XCTUnwrap(handle); defer { sqlite3_close(db) }; XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        try makeDB("namespace.sqlite", sql: "CREATE TABLE identity(slot INTEGER,epoch TEXT,scope TEXT); INSERT INTO identity VALUES(1,'epoch','scope'); CREATE TABLE namespace(path TEXT,native_id TEXT,parent_path TEXT,kind TEXT,observation TEXT,version_hint TEXT,nas_reference TEXT); INSERT INTO namespace VALUES('','root',NULL,'directory',\(quote(try JSONEncoder().encode(observation))),'hint',\(quote(try JSONEncoder().encode(root))));")
        let manifest: [String: Any] = ["rootIdentity": "root-inode", "NASScope": "scope", "preserveResidencyRequired": true, "executableOperations": 0, "legacyJobsImported": 0]
        try makeDB("reconciliation.sqlite", sql: "CREATE TABLE manifest(slot INTEGER,payload TEXT); INSERT INTO manifest VALUES(1,\(quote(try JSONSerialization.data(withJSONObject: manifest))));")
        let store = try PreparedNamespaceStore(directory: dir, scope: "scope", domain: "domain", client: "client")
        XCTAssertNotNil(store.historicalIdentityReview)
        marker.historicalIdentityReviewSHA256 = String(repeating: "f", count: 64)
        try JSONEncoder().encode(marker).write(to: markerURL, options: .atomic)
        XCTAssertThrowsError(try PreparedNamespaceStore(directory: dir, scope: "scope", domain: "domain", client: "client"))
        marker.historicalIdentityReviewSHA256 = sha
        try JSONEncoder().encode(marker).write(to: markerURL, options: .atomic)
        try FileManager.default.removeItem(at: index)
        XCTAssertThrowsError(try PreparedNamespaceStore(directory: dir, scope: "scope", domain: "domain", client: "client"))
    }
    func testPhysicalCandidateIndexIsCompleteAndBoundToFrozenSource() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("冻结快照 " + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("namespace.sqlite"), output = dir.appendingPathComponent("index.sqlite")
        let writer = dir.appendingPathComponent("writer.sqlite")
        FileManager.default.createFile(atPath: writer.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(writer.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil), SQLITE_OK)
        let sql = #"""
        CREATE TABLE identity(slot INTEGER,epoch TEXT,scope TEXT);
        INSERT INTO identity VALUES(1,'epoch','scope');
        CREATE TABLE namespace(native_id TEXT,path TEXT,kind TEXT,observation TEXT);
        INSERT INTO namespace VALUES('root','','directory','{"device":1,"inode":1}');
        INSERT INTO namespace VALUES('one','file','file','{"device":1,"inode":2}');
        INSERT INTO namespace VALUES('two','old/file','file','{"device":1,"inode":2}');
        """#
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        try FileManager.default.copyItem(at: writer, to: source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path + "-shm"))
        let digest = SHA256.hash(data: try Data(contentsOf: source)).map { String(format: "%02x", $0) }.joined()
        XCTAssertThrowsError(try PreparedNamespaceIdentityIndex.build(source: source, destination: output,
            sourceSHA256: String(repeating: "a", count: 64), scope: "scope", epoch: "epoch"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        try PreparedNamespaceIdentityIndex.build(source: source, destination: output, sourceSHA256: digest, scope: "scope", epoch: "epoch")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path + "-shm"))
        XCTAssertThrowsError(try PreparedNamespaceIdentityIndex(url: output, sourceSHA256: digest, scope: "other", epoch: "epoch"))
        let index = try PreparedNamespaceIdentityIndex(url: output, sourceSHA256: digest, scope: "scope", epoch: "epoch")
        let count = await index.count, candidates = try await index.candidates(device: 1, inode: 2)
        XCTAssertEqual(count, 3); XCTAssertEqual(candidates.map(\.nativeID), ["one", "two"])
        let none = try await index.candidates(device: 1, inode: 9)
        XCTAssertTrue(none.isEmpty)
        func remote(_ path: String, _ inode: UInt64, physical: String? = String(repeating: "d", count: 64)) -> NASObjectObservation {
            .init(path: path, kind: "file", device: 1, inode: inode, size: 3, mtime_ns: 4, ctime_ns: 5,
                  sha256: String(repeating: "a", count: 64), md5: String(repeating: "b", count: 32), physical_id: physical)
        }
        try await index.requireNoPreparedOwner(remote("new", 9))
        for value in [remote("old-name-moved", 2), remote("file", 9), remote("new", 9, physical: nil)] {
            do { try await index.requireNoPreparedOwner(value); XCTFail("unsafe remote candidate") } catch {}
        }
    }
    func testReimportEpochRejectsOldOrUnknownBackingStoreAndWrongPlan() throws {
        let old = Data("old-backing-store".utf8), new = Data("new-backing-store".utf8)
        let marker = RebuildImportEpoch(epoch:"epoch",scope:"scope",domain:"domain",rootIdentity:"root",namespaceSHA256:"namespace",
            reconciliationSHA256:"plan",previousBackingStoreIdentity:old.base64EncodedString(),phase:"reimportRequested")
        func check(_ backing:Data?, _ epoch:String = "epoch") throws {
            try marker.validate(epoch:epoch,scope:"scope",domain:"domain",rootIdentity:"root",namespaceSHA256:"namespace",reconciliationSHA256:"plan",backingStoreIdentity:backing)
        }
        try check(new)
        XCTAssertThrowsError(try check(old));XCTAssertThrowsError(try check(nil));XCTAssertThrowsError(try check(Data()))
        XCTAssertThrowsError(try check(new,"stale-epoch"))
        let completed = try marker.markingImportFinished(backingStoreIdentity:new)
        try completed.validate(epoch:"epoch",scope:"scope",domain:"domain",rootIdentity:"root",namespaceSHA256:"namespace",reconciliationSHA256:"plan",backingStoreIdentity:new)
        XCTAssertThrowsError(try completed.validate(epoch:"epoch",scope:"scope",domain:"domain",rootIdentity:"root",namespaceSHA256:"namespace",reconciliationSHA256:"plan",backingStoreIdentity:Data("another-store".utf8)))
        var guarded = marker
        guarded.historicalIdentityReviewSHA256 = String(repeating: "f", count: 64)
        XCTAssertEqual(try guarded.markingImportFinished(backingStoreIdentity: new).historicalIdentityReviewSHA256, guarded.historicalIdentityReviewSHA256)
    }

    func testRebuildImportPlanPreservesResidencyPolicyAndHoldsUnknownBodies() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:dir) }
        let url = dir.appendingPathComponent("reconciliation.sqlite")
        FileManager.default.createFile(atPath:url.path,contents:Data(),attributes:[.posixPermissions:0o600])
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path,&handle),SQLITE_OK)
        let raw = try XCTUnwrap(handle)
        func quote(_ data:Data) -> String { "'" + String(decoding:data,as:UTF8.self).replacingOccurrences(of:"'",with:"''") + "'" }
        let manifest:[String:Any] = ["rootIdentity":"mac-root","NASScope":"scope","preserveResidencyRequired":true,"executableOperations":0,"legacyJobsImported":0]
        let local:[String:Any] = ["path":"retained","status":"present","rootIdentity":"mac-root","kind":"file","presence":"materialized","size":3,"identity":"inode","generation":"generation"]
        let existingChild:[String:Any] = ["path":"parent/existing","status":"present","rootIdentity":"mac-root","kind":"file","presence":"materialized","size":3,"identity":"inode","generation":"generation"]
        let localChild:[String:Any] = ["path":"parent/local-only","status":"present","rootIdentity":"mac-root","kind":"file","presence":"materialized","size":3,"identity":"inode2","generation":"generation2"]
        func orphan(_ path: String, kind: String = "file", presence: String = "placeholder") throws -> String {
            let value: [String: Any] = ["path":path,"status":"present","rootIdentity":"mac-root","kind":kind,"presence":presence,"size":3,"identity":"inode","generation":"generation"]
            return "INSERT INTO plan VALUES('\(path)','recoverLocalPlaceholderWithoutNAS','cloud_only','placeholder',\(quote(try JSONSerialization.data(withJSONObject:value))),NULL);"
        }
        let sql = """
            CREATE TABLE manifest(slot INTEGER,payload TEXT);
            INSERT INTO manifest VALUES(1,\(quote(try JSONSerialization.data(withJSONObject:manifest))));
            CREATE TABLE plan(path TEXT,action TEXT,policy TEXT,residency TEXT,local TEXT,nas TEXT);
            INSERT INTO plan VALUES('retained','preserveBoth','keep_downloaded','materialized',\(quote(try JSONSerialization.data(withJSONObject:local))),'{}');
            INSERT INTO plan VALUES('released','preserveBoth','cloud_only','placeholder',NULL,'{}');
            INSERT INTO plan VALUES('missing','recoverLocalPlaceholderWithoutNAS','cloud_only','placeholder',NULL,NULL);
            INSERT INTO plan VALUES('unseen','preserveNASLocalPresenceUnknown','cloud_only','unknown',NULL,'{}');
            INSERT INTO plan VALUES('local-dir','createLocalDirectoryCandidate','cloud_only','materialized',NULL,NULL);
            INSERT INTO plan VALUES('local-dir/file','uploadLocalOnlyCandidate','keep_downloaded','materialized',NULL,NULL);
            \(try orphan("local-dir/ghost"))
            INSERT INTO plan VALUES('nested-only','createLocalDirectoryCandidate','cloud_only','materialized',NULL,NULL);
            \(try orphan("nested-only/sub/ghost"))
            \(try orphan("parent/direct"))
            \(try orphan("parent/nested/child"))
            \(try orphan("parent/directory", kind: "directory"))
            \(try orphan("parent/resident", presence: "materialized"))
            \(try orphan("parent-other/another"))
            INSERT INTO plan VALUES('parent/existing','preserveBoth','keep_downloaded','materialized',\(quote(try JSONSerialization.data(withJSONObject:existingChild))),NULL);
            INSERT INTO plan VALUES('parent/local-only','uploadLocalOnlyCandidate','keep_downloaded','materialized',\(quote(try JSONSerialization.data(withJSONObject:localChild))),NULL);
            CREATE TABLE policy_rules(path TEXT,kind TEXT,policy TEXT,recursive INTEGER,updated_at REAL,mapping TEXT,source_remote_id TEXT);
            INSERT INTO policy_rules VALUES('retained','file','keep_downloaded',0,12.25,'exactPathPolicyIntent','old-id');
            INSERT INTO policy_rules VALUES(NULL,NULL,'cloud_only',0,1,'retainUnmappedRule','orphan');
            """
        XCTAssertEqual(sqlite3_exec(raw,sql,nil,nil,nil),SQLITE_OK);sqlite3_close(raw)
        let store = try RebuildImportPlan(url:url,scope:"scope",rootIdentity:"mac-root",sourceSHA256:String(repeating:"a",count:64))
        XCTAssertThrowsError(try store.requireCleanupSnapshot())
        let orphans = try await store.recoveryCandidates(parentPath: "parent")
        XCTAssertEqual(orphans.map(\.path), ["parent/direct"])
        let reviewedOrphans = try await store.reviewedFileCandidates(parentPath:"parent",includeExisting:false)
        let reviewedBoth = try await store.reviewedFileCandidates(parentPath:"parent",includeExisting:true)
        XCTAssertEqual(reviewedOrphans.map(\.path), ["parent/direct"])
        XCTAssertEqual(reviewedBoth.map(\.path), ["parent/direct", "parent/existing", "parent/local-only"])
        let firstPage = try await store.localCreationCandidates(afterPath: "", limit: 1)
        XCTAssertEqual(firstPage.map(\.path), ["local-dir"])
        let secondPage = try await store.localCreationCandidates(afterPath: "local-dir", limit: 1)
        XCTAssertEqual(secondPage.map(\.path), ["local-dir/file"])
        let lastPage = try await store.localCreationCandidates(afterPath: "local-dir/file", limit: 1)
        XCTAssertEqual(lastPage.map(\.path), ["nested-only"])
        let orphanParents = try await store.orphanParentCandidates(afterPath: "", limit: 1)
        XCTAssertEqual(orphanParents.map(\.path), ["local-dir"])
        let noMoreOrphanParents = try await store.orphanParentCandidates(afterPath: "local-dir", limit: 1)
        XCTAssertTrue(noMoreOrphanParents.isEmpty, "a nested-only orphan is not a direct child")
        let retained = try await store.entry(path:"retained"), released = try await store.entry(path:"released"), missing = try await store.entry(path:"missing")
        XCTAssertEqual(retained?.residency,"materialized");XCTAssertEqual(retained?.policy,"keep_downloaded")
        XCTAssertTrue(retained?.mayMatchExisting == true);XCTAssertFalse(retained?.mayCreateLocalOnly == true)
        XCTAssertEqual(released?.residency,"placeholder");XCTAssertEqual(released?.policy,"cloud_only")
        XCTAssertFalse(missing?.mayMatchExisting == true);XCTAssertFalse(missing?.mayCreateLocalOnly == true)
        let paths = try await store.cachedLocalPaths(), unseen = try await store.entry(path:"unseen")
        XCTAssertEqual(paths,["retained"]);XCTAssertTrue(unseen?.mayMatchExisting == true)
        let rules = try await store.availabilityRules()
        XCTAssertEqual(rules.count,1);XCTAssertEqual(rules[0].updatedAt,12.25)
        XCTAssertThrowsError(try RebuildImportPlan(url:url,scope:"other",rootIdentity:"mac-root",sourceSHA256:String(repeating:"a",count:64)))
        XCTAssertThrowsError(try RebuildImportPlan(url:url,scope:"scope",rootIdentity:"replacement",sourceSHA256:String(repeating:"a",count:64)))
    }

    func testMetadataMatchRequiresSameObjectAndFileGeneration() {
        let metadata = PreparedNamespaceEntry.Metadata(kind: "file", device: 1, inode: 2, size: 3, mtime_ns: 4, ctime_ns: 5)
        let entry = PreparedNamespaceEntry(path: "file", nativeID: "new-id", kind: "file", versionHint: "hint", parentPath: "", metadata: metadata, nasReference: nil)
        func observation(_ inode: UInt64 = 2, _ time: Int64 = 4) -> NASObjectObservation {
            .init(path: "file", kind: "file", device: 1, inode: inode, size: 3, mtime_ns: time, ctime_ns: 5,
                  sha256: String(repeating: "a", count: 64), md5: String(repeating: "b", count: 32))
        }
        XCTAssertTrue(entry.matches(observation()))
        XCTAssertFalse(entry.matches(observation(9)))
        XCTAssertFalse(entry.matches(observation(2, 99)))
    }

    func testPreparedStoreBindsEpochScopeClientAndPreservesReference() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let obs = NASObjectObservation(path: "", kind: "directory", device: 1, inode: 2, size: 0, mtime_ns: 3, ctime_ns: 4, sha256: "", md5: "")
        let record = NASObjectRecord(id: NASObjectWire.remoteID(scope: "scope", client: "client", nativeID: "root"), client: "client", native_id: "root", parent: "",
            revision: String(repeating: "a", count: 64), observation: obs, deleted: false)
        let manifest = ["scope": "scope", "domain": "domain", "epoch": "epoch", "rootID": "root", "sourceNamespaceSHA256": String(repeating: "b", count: 64)]
        try JSONEncoder().encode(manifest).write(to: dir.appendingPathComponent("rebuild-source.json"))
        let url = dir.appendingPathComponent("namespace.sqlite")
        FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let raw = try XCTUnwrap(handle)
        func quote(_ bytes: Data) -> String { "'" + String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "'", with: "''") + "'" }
        let sql = "CREATE TABLE identity(slot INTEGER,epoch TEXT,scope TEXT); INSERT INTO identity VALUES(1,'epoch','scope'); CREATE TABLE namespace(path TEXT,native_id TEXT,parent_path TEXT,kind TEXT,observation TEXT,version_hint TEXT,nas_reference TEXT); INSERT INTO namespace VALUES('','root',NULL,'directory',\(quote(try JSONEncoder().encode(obs))),'hint',\(quote(try JSONEncoder().encode(record))));"
        XCTAssertEqual(sqlite3_exec(raw, sql, nil, nil, nil), SQLITE_OK); sqlite3_close(raw)
        let store = try PreparedNamespaceStore(directory: dir, scope: "scope", domain: "domain", client: "client")
        let entry = try await store.entry(nativeID: "root")
        XCTAssertEqual(entry?.nasReference, record)
        XCTAssertEqual(store.epoch, "epoch")
        XCTAssertFalse(store.isFreshRemoteNamespace)
        var fresh: [String: Any] = manifest
        fresh["freshRemoteNamespace"] = true
        fresh["preserveResidencyRequired"] = false
        fresh["legacyJobsImported"] = 0
        let sourceURL = dir.appendingPathComponent("rebuild-source.json")
        try JSONSerialization.data(withJSONObject: fresh).write(to: sourceURL)
        let freshStore = try PreparedNamespaceStore(directory: dir, scope: "scope", domain: "domain", client: "client")
        XCTAssertTrue(freshStore.isFreshRemoteNamespace)
        XCTAssertNil(freshStore.importPlan)
        fresh["legacyJobsImported"] = 1
        try JSONSerialization.data(withJSONObject: fresh).write(to: sourceURL)
        XCTAssertThrowsError(try PreparedNamespaceStore(directory: dir, scope: "scope", domain: "domain", client: "client"))
        fresh["legacyJobsImported"] = 0
        try JSONSerialization.data(withJSONObject: fresh).write(to: sourceURL)
        try Data().write(to: dir.appendingPathComponent("reconciliation.sqlite"))
        XCTAssertThrowsError(try PreparedNamespaceStore(directory: dir, scope: "scope", domain: "domain", client: "client"))

        XCTAssertThrowsError(try PreparedNamespaceStore(directory: dir, scope: "wrong", domain: "domain", client: "client"))
        XCTAssertThrowsError(try PreparedNamespaceStore(directory: dir, scope: "scope", domain: "wrong", client: "client"))
        XCTAssertThrowsError(try PreparedNamespaceStore(directory: dir, scope: "scope", domain: "domain", client: "other-client"))
    }
}
