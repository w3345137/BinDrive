import XCTest
@testable import BinDriveCore

final class ZombieCloneRepairTests: XCTestCase {
    func testDirectoryPlaceholderForRemoteFilePurges() {
        XCTAssertTrue(
            ZombieCloneRepair.shouldPurgePlaceholder(remoteIsFolder: false, localIsDirectory: true)
        )
    }

    func testFilePlaceholderForRemoteFileIsHealthy() {
        XCTAssertFalse(
            ZombieCloneRepair.shouldPurgePlaceholder(remoteIsFolder: false, localIsDirectory: false)
        )
    }

    func testMissingPlaceholderIsHealthy() {
        XCTAssertFalse(
            ZombieCloneRepair.shouldPurgePlaceholder(remoteIsFolder: false, localIsDirectory: nil)
        )
    }

    func testRemoteFolderNeverPurges() {
        XCTAssertFalse(
            ZombieCloneRepair.shouldPurgePlaceholder(remoteIsFolder: true, localIsDirectory: true)
        )
        XCTAssertFalse(
            ZombieCloneRepair.shouldPurgePlaceholder(remoteIsFolder: true, localIsDirectory: false)
        )
    }

    func testLocalIsDirectoryReadsRealFilesystem() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zombie-clone-repair-\(UUID().uuidString)")
        let directory = root.appendingPathComponent("clone.pkgf.tar")
        let file = root.appendingPathComponent("plain.pkgf.tar")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertEqual(ZombieCloneRepair.localIsDirectory(directory), true)
        XCTAssertEqual(ZombieCloneRepair.localIsDirectory(file), false)
        XCTAssertNil(ZombieCloneRepair.localIsDirectory(root.appendingPathComponent("missing")))
    }
}
