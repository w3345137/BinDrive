import XCTest
import BinDriveCore
import BinDriveSyncKernel
@testable import BinDriveAuth

final class NASKernelBaselineImporterTests: XCTestCase {
    func testFreshPlaceholderRequiresExistingRevision() throws {
        XCTAssertThrowsError(try NASKernelBaselineImporter.requireNewBaselineEvidence(kind: .file, presence: .placeholder, hasRebind: false)) {
            XCTAssertEqual($0 as? KernelError, .conflict)
        }
        XCTAssertNoThrow(try NASKernelBaselineImporter.requireNewBaselineEvidence(kind: .file, presence: .placeholder, hasRebind: true))
        XCTAssertNoThrow(try NASKernelBaselineImporter.requireNewBaselineEvidence(kind: .file, presence: .materialized, hasRebind: false))
        XCTAssertNoThrow(try NASKernelBaselineImporter.requireNewBaselineEvidence(kind: .directory, presence: .materialized, hasRebind: false))
    }
    func testNativeFileBaseRequiresExactPublishedVersionAndRealCallbackBody() throws {
        let expected = RemoteDriveItem(id: "file", parentID: "parent", name: "file", relativePath: "parent/file",
            isFolder: false, isRoot: false, isDeleted: false, size: 10, modifiedAt: nil,
            eTag: "nas-1-10", cTag: "nas-1-10", quickXorHash: nil, contentFingerprint: String(repeating: "a", count: 32))
        let token = Data("nas-1-10".utf8).base64EncodedString()
        let callback = KernelNativePayload(id: "native", requestID: "file", captureID: "native", sha256: String(repeating: "b", count: 64), md5: String(repeating: "c", count: 32), byteCount: 12)
        let proof = try NASKernelNativeFileBase(expected: expected, token: token, callback: callback).legacyProof(scope: "scope")
        XCTAssertEqual(proof.md5, expected.contentFingerprint)
        XCTAssertTrue(proof.generation.hasPrefix("native-base:"))
        XCTAssertEqual(proof.size, expected.size)
        XCTAssertThrowsError(try NASKernelNativeFileBase(expected: expected, token: "wrong-base", callback: callback))
        let local = KernelNativePayload(id: "local", requestID: "file", captureID: "local", sha256: callback.sha256, md5: callback.md5, byteCount: callback.byteCount, origin: .localObservation)
        XCTAssertThrowsError(try NASKernelNativeFileBase(expected: expected, token: token, callback: local))
        let unrelated = KernelNativePayload(id: "other", requestID: "other-file", captureID: "other", sha256: callback.sha256, md5: callback.md5, byteCount: callback.byteCount)
        XCTAssertThrowsError(try NASKernelNativeFileBase(expected: expected, token: token, callback: unrelated))
    }
    private func item(_ id: String, parent: String?, name: String, path: String, folder: Bool = true, root: Bool = false, deleted: Bool = false) -> RemoteDriveItem {
        RemoteDriveItem(id: id, parentID: parent, name: name, relativePath: path, isFolder: folder, isRoot: root,
            isDeleted: deleted, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
    }
    func testAncestorPlanPreservesPublishedIDsAndOrdersRootBeforeExistingParents() async throws {
        let rows = [item("root", parent: nil, name: "root", path: "", root: true),
                    item("existing", parent: "root", name: "父目录", path: "父目录"),
                    item("file", parent: "existing", name: "正文", path: "父目录/正文", folder: false)]
        let plan = try await NASKernelBaselineImporter.ancestorPlan(nativeID: "file") { id in rows.first { $0.id == id } }
        XCTAssertEqual(plan.map(\.id), ["root", "existing", "file"])
    }
    func testAncestorPlanRejectsMissingDeletedCyclicAndMismatchedParents() async throws {
        let root = item("root", parent: nil, name: "root", path: "", root: true)
        let file = item("file", parent: "parent", name: "body", path: "parent/body", folder: false)
        let cases = [
            [root, file],
            [root, file, item("parent", parent: "root", name: "parent", path: "parent", deleted: true)],
            [root, file, item("parent", parent: "root", name: "parent", path: "parent", folder: false)],
            [root, file, item("parent", parent: "root", name: "other", path: "other")],
            [file, item("parent", parent: "file", name: "parent", path: "parent")],
            [file, item("parent", parent: nil, name: "parent", path: "parent", root: true)]
        ]
        for rows in cases {
            do {
                _ = try await NASKernelBaselineImporter.ancestorPlan(nativeID: "file") { id in rows.first { $0.id == id } }
                XCTFail("unverified lineage admitted")
            } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        }
    }
}
