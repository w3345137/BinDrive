import XCTest
@testable import BinDriveSyncKernel

final class DirectoryInventoryTests: XCTestCase, @unchecked Sendable {
    struct Fixture: NASDirectoryInventoryTransport {
        let manifest: NASDirectoryManifest
        var corrupt = false
        func inventoryDirectory(scope: String, client: String, path: String, snapshot: String, offset: Int, limit: Int) async throws -> NASDirectoryInventoryPage {
            let count = min(limit, manifest.entries.count - offset), end = offset + count
            return .init(path: path, directory: manifest.directory, snapshot: corrupt && offset > 0 ? String(repeating: "f", count: 64) : manifest.snapshot,
                         offset: offset, total: manifest.entries.count, entries: Array(manifest.entries[offset..<end]), next: end == manifest.entries.count ? -1 : end)
        }
    }
    func fixture(empty: Bool = false) throws -> NASDirectoryManifest {
        let directory = NASObjectObservation(path: "", kind: "directory", device: 1, inode: 2, size: 0, mtime_ns: 3, ctime_ns: 4, sha256: "", md5: "")
        let entries = empty ? [] : ["a<&", "目录"].map { NASInventoryEntry(name: $0, kind: "file", device: 1, inode: 5, size: 6, mtime_ns: 7, ctime_ns: 8, links: 1) }
        let raw = NASDirectoryManifest(path: "", directory: directory, entries: entries, snapshot: "")
        return .init(path: "", directory: directory, entries: entries, snapshot: try raw.digest())
    }
    func testCompleteManifestAndEmptyDirectory() async throws {
        for empty in [false, true] {
            let expected = try fixture(empty: empty)
            let actual = try await NASDirectoryManifest.read(scope: "scope", client: "mac", path: "", limit: 1, transport: Fixture(manifest: expected))
            XCTAssertEqual(actual, expected)
        }
    }
    func testMixedPagesAndTamperedDigestNeverProduceCompleteManifest() async throws {
        let original = try fixture()
        let corrupted = NASDirectoryManifest(path: original.path, directory: original.directory, entries: original.entries, snapshot: String(repeating: "0", count: 64))
        for transport in [Fixture(manifest: original, corrupt: true), Fixture(manifest: corrupted)] {
            do { _ = try await NASDirectoryManifest.read(scope: "scope", client: "mac", path: "", limit: 1, transport: transport); XCTFail("unverified manifest") }
            catch { XCTAssertEqual(error as? KernelError, .unverifiedReceipt) }
        }
    }
    func testTruncatedPageDoesNotProveDirectoryAbsence() throws {
        let expected = try fixture()
        let page = NASDirectoryInventoryPage(path: "", directory: expected.directory, snapshot: expected.snapshot, offset: 0, total: 2, entries: [], next: -1)
        XCTAssertThrowsError(try page.validate(path: "", snapshot: "", offset: 0, limit: 512))
    }

    func testMissingAncestorProofRequiresCompleteListingAndBoundDirectory() throws {
        let manifest = try fixture()
        let proof = try XCTUnwrap(manifest.missingDescendantProof(path: "missing/child/file", expectedAncestor: manifest.directory))
        XCTAssertEqual(proof.missingComponent, "missing")
        XCTAssertEqual(proof.targetPath, "missing/child/file")
        XCTAssertEqual(proof.snapshot, manifest.snapshot)
        XCTAssertNil(try manifest.missingDescendantProof(path: "目录/child", expectedAncestor: manifest.directory))
        XCTAssertNil(try manifest.missingDescendantProof(path: "A<&/child", expectedAncestor: manifest.directory))

        let wrongAncestor = NASObjectObservation(path: "", kind: "directory", device: 1, inode: 99, size: 0,
                                                 mtime_ns: 3, ctime_ns: 4, sha256: "", md5: "")
        XCTAssertThrowsError(try manifest.missingDescendantProof(path: "missing/child", expectedAncestor: wrongAncestor))
        let staleAncestor = NASObjectObservation(path: "", kind: "directory", device: 1, inode: 2, size: 0,
                                                 mtime_ns: 2, ctime_ns: 4, sha256: "", md5: "")
        XCTAssertThrowsError(try manifest.missingDescendantProof(path: "missing/child", expectedAncestor: staleAncestor))
        let tampered = NASDirectoryManifest(path: manifest.path, directory: manifest.directory, entries: [], snapshot: manifest.snapshot)
        XCTAssertThrowsError(try tampered.missingDescendantProof(path: "missing/child", expectedAncestor: manifest.directory))
        XCTAssertThrowsError(try manifest.missingDescendantProof(path: "../missing", expectedAncestor: manifest.directory))
    }

    func testMissingAncestorProofRejectsOtherPrefixesAndPresentationCollisions() throws {
        let directory = NASObjectObservation(path: "parent", kind: "directory", device: 1, inode: 2, size: 0,
                                             mtime_ns: 3, ctime_ns: 4, sha256: "", md5: "")
        let entry = NASInventoryEntry(name: "é", kind: "symlink", device: 1, inode: 5, size: 6, mtime_ns: 7, ctime_ns: 8, links: 1)
        let raw = NASDirectoryManifest(path: "parent", directory: directory, entries: [entry], snapshot: "")
        let manifest = NASDirectoryManifest(path: raw.path, directory: raw.directory, entries: raw.entries, snapshot: try raw.digest())
        XCTAssertNil(try manifest.missingDescendantProof(path: "parent/e\u{301}/file", expectedAncestor: directory))
        XCTAssertThrowsError(try manifest.missingDescendantProof(path: "parents/missing/file", expectedAncestor: directory))
        XCTAssertThrowsError(try manifest.missingDescendantProof(path: "parent", expectedAncestor: directory))
        XCTAssertEqual(try manifest.missingDescendantProof(path: "parent/missing/file", expectedAncestor: directory)?.missingComponent, "missing")
    }

    func testMissingAncestorProofReadsAndVerifiesTheWholeRemoteManifest() async throws {
        let manifest = try fixture()
        let proof = try await NASDirectoryManifest.readMissingDescendantProof(scope: "scope", client: "mac", ancestorPath: "",
            targetPath: "missing/child", expectedAncestor: manifest.directory, transport: Fixture(manifest: manifest))
        XCTAssertEqual(proof?.missingComponent, "missing")
        let invalid = NASDirectoryManifest(path: manifest.path, directory: manifest.directory, entries: manifest.entries,
                                           snapshot: String(repeating: "0", count: 64))
        do {
            _ = try await NASDirectoryManifest.readMissingDescendantProof(scope: "scope", client: "mac", ancestorPath: "",
                targetPath: "missing/child", expectedAncestor: manifest.directory, transport: Fixture(manifest: invalid))
            XCTFail("an invalid listing must not prove absence")
        } catch { XCTAssertEqual(error as? KernelError, .unverifiedReceipt) }
    }
}
