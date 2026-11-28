import XCTest
import SQLite3
@testable import BinDriveSyncKernel

final class RebuildPresentationAliasTests: XCTestCase {
    func testPackageCallbackProofUsesActualPresentedPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let presented = root.appendingPathComponent("archive.pkgf.tar")
        try Data("fixture".utf8).write(to: presented)
        let local = LocalInventory.inspect(root: root, relativePath: "archive.pkgf.tar")
        let proof = try XCTUnwrap(RebuildResolvedSource(requestID: "request", parentID: "root", root: root,
                                                        parentRelativePath: "", sourceURL: presented))
        XCTAssertTrue(proof.matches(requestID: "request", parentID: "root", root: root, relativePath: "archive.pkgf.tar", current: local))
        XCTAssertFalse(proof.matches(requestID: "request", parentID: "root", root: root, relativePath: "archive.pkgf", current: local),
                       "the remote archive name must not be mistaken for the local Finder path")
    }

    func testFreshRemoteNamesMustRemainUniqueAndMatchBytes() {
        func entry(_ name: String, kind: String = "file") -> NASInventoryEntry {
            .init(name: name, kind: kind, device: 1, inode: 2, size: 10, mtime_ns: 3, ctime_ns: 4, links: 1)
        }
        let composed = "caf\u{e9}.txt", decomposed = "cafe\u{301}.txt"
        XCTAssertNotNil(RebuildPresentationAlias.uniqueRemoteEntry([entry(composed)], remoteName: composed))
        XCTAssertNil(RebuildPresentationAlias.uniqueRemoteEntry([entry(decomposed)], remoteName: composed), "the NAS spelling must match the frozen object bytes")
        XCTAssertNil(RebuildPresentationAlias.uniqueRemoteEntry([entry(composed), entry(decomposed)], remoteName: composed))
        XCTAssertNil(RebuildPresentationAlias.uniqueRemoteEntry([entry(composed), entry("CAFÉ.txt")], remoteName: composed))
        XCTAssertNil(RebuildPresentationAlias.uniqueRemoteEntry([entry("archive.pkgf"), entry("archive.pkgf.tar")], remoteName: "archive.pkgf.tar"))
    }

    func testOnlyUniqueEqualPolicyPlaceholderNormalizationPairIsEligible() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("plan.sqlite")
        FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        let db = try XCTUnwrap(connection)
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }
        func json(_ value: Any) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self) }
        let manifest: [String:Any] = ["rootIdentity":"root", "NASScope":"scope", "preserveResidencyRequired":true,
                                      "executableOperations":0, "legacyJobsImported":0]
        var sql = "CREATE TABLE manifest(slot INTEGER,payload TEXT); INSERT INTO manifest VALUES(1,\(quoted(try json(manifest)))); "
        sql += "CREATE TABLE plan(path TEXT,action TEXT,policy TEXT,residency TEXT,local TEXT,nas TEXT,catalog TEXT); "
        func appendPair(_ parent: String, _ localName: String, _ remoteName: String, presence: String = "placeholder", localKind: String = "file",
                        localPolicy: String = "cloud_only", remotePolicy: String = "cloud_only", remoteSize: Int = 10) throws {
            let lp = parent + "/" + localName, rp = parent + "/" + remoteName
            let local: [String:Any] = ["path":lp,"status":"present","rootIdentity":"root","identity":"inode",
                                       "generation":"generation","kind":localKind,"presence":presence,"size":10]
            let nas: [String:Any] = ["kind":"file", "size":remoteSize]
            sql += "INSERT INTO plan VALUES(\(quoted(lp)),'holdNameOrPresentationCollision',\(quoted(localPolicy)),\(quoted(presence)),\(quoted(try json(local))),NULL,'[]'); "
            sql += "INSERT INTO plan VALUES(\(quoted(rp)),'holdNameOrPresentationCollision',\(quoted(remotePolicy)),'absent',NULL,\(quoted(try json(nas))),\(quoted(try json([["id":"old"]])))); "
        }
        let decomposed = "cafe\u{301}.txt", composed = "caf\u{e9}.txt"
        try appendPair("good", decomposed, composed)
        try appendPair("resident", decomposed, composed, presence: "materialized")
        try appendPair("size", decomposed, composed, remoteSize: 11)
        try appendPair("policy", decomposed, composed, localPolicy: "keep_downloaded")
        try appendPair("case", "CAFE\u{301}.txt", composed)
        try appendPair("package", "archive.pkgf.tar", "archive.pkgf")
        try appendPair("package-size", "archive.pkgf.tar", "archive.pkgf", remoteSize: 11)
        try appendPair("package-directory", "archive.pkgf.tar", "archive.pkgf", localKind: "directory")
        try appendPair("package-ambiguous", "archive.pkgf.tar", "archive.pkgf")
        sql += "UPDATE plan SET nas='{\"kind\":\"file\",\"size\":10}' WHERE path='package-ambiguous/archive.pkgf.tar'; "
        try appendPair("ambiguous", decomposed, composed)
        sql += "INSERT INTO plan VALUES('ambiguous/CAFÉ.txt','retainCatalogRecoveryMapping','cloud_only','unknown',NULL,NULL,'[]'); "
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let plan = try RebuildImportPlan(url: url, scope: "scope", rootIdentity: "root", sourceSHA256: String(repeating: "a", count: 64))
        let good = try await plan.placeholderPresentationAlias(parentPath: "good", sourceName: decomposed)
        XCTAssertNotNil(good)
        XCTAssertEqual(Array(try XCTUnwrap(good).remoteEntry.path.utf8), Array(("good/" + composed).utf8))
        XCTAssertEqual(good?.remoteEntry.local?.presence, .placeholder)
        XCTAssertTrue(good?.remoteEntry.mayMatchExisting == true)
        let reviewedGood = try await plan.reviewedFileCandidates(parentPath: "good", includeExisting: true)
        let unreviewedGood = try await plan.reviewedFileCandidates(parentPath: "good", includeExisting: false)
        XCTAssertEqual(reviewedGood.count, 1)
        XCTAssertEqual(Array(try XCTUnwrap(reviewedGood.first?.local?.path).utf8), Array(("good/" + decomposed).utf8))
        XCTAssertTrue(unreviewedGood.isEmpty, "an uncorroborated document ID cannot select an existing alias")
        for parent in ["resident", "size", "policy", "case", "ambiguous"] {
            let found = try await plan.placeholderPresentationAlias(parentPath: parent, sourceName: parent == "case" ? "CAFE\u{301}.txt" : decomposed)
            XCTAssertNil(found, "\(parent) must remain held")
        }
        let package = try await plan.placeholderPresentationAlias(parentPath: "package", sourceName: "archive.pkgf.tar")
        XCTAssertEqual(package?.remoteEntry.path, "package/archive.pkgf")
        let reviewedPackage = try await plan.reviewedFileCandidates(parentPath: "package", includeExisting: true)
        XCTAssertEqual(reviewedPackage.first?.local?.path, "package/archive.pkgf.tar")
        for parent in ["package-size", "package-directory", "package-ambiguous"] {
            let held = try await plan.placeholderPresentationAlias(parentPath: parent, sourceName: "archive.pkgf.tar")
            XCTAssertNil(held, "\(parent) must stay held")
        }
    }
}
