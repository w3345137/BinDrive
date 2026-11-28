import XCTest
@testable import BinDriveCore

final class RemoteIdentityTests: XCTestCase {
    func testRemoteItemRebasePreservesStableIdentityAndRequestedPolicy() {
        let discovered = RemoteDriveItem(
            id: "path-derived-id", parentID: "remote-parent", name: "Renamed.ofd",
            relativePath: "Destination/Renamed.ofd", isFolder: false, isRoot: false,
            isDeleted: false, size: 128, modifiedAt: Date(timeIntervalSince1970: 1_000),
            eTag: "remote-etag", cTag: nil, quickXorHash: nil,
            availabilityPolicy: .cloudOnly
        )

        let rebased = discovered.rebased(
            id: "stable-file-provider-id",
            parentID: "stable-parent-id",
            policy: .keepDownloaded
        )

        XCTAssertEqual(rebased.id, "stable-file-provider-id")
        XCTAssertEqual(rebased.parentID, "stable-parent-id")
        XCTAssertEqual(rebased.relativePath, "Destination/Renamed.ofd")
        XCTAssertEqual(rebased.eTag, "remote-etag")
        XCTAssertEqual(rebased.availabilityPolicy, .keepDownloaded)
    }

    func testRemoteVersionComparisonRequiresMatchingETag() {
        let original = RemoteDriveItem(
            id: "item", parentID: "root", name: "report.docx", relativePath: "report.docx",
            isFolder: false, isRoot: false, isDeleted: false, size: 10,
            modifiedAt: nil, eTag: "nas-100-10", cTag: "nas-100-10", quickXorHash: nil
        )
        let same = RemoteDriveItem(
            id: "item", parentID: "root", name: "report.docx", relativePath: "report.docx",
            isFolder: false, isRoot: false, isDeleted: false, size: 10,
            modifiedAt: nil, eTag: "nas-100-10", cTag: "nas-100-10", quickXorHash: nil
        )
        let changed = RemoteDriveItem(
            id: "item", parentID: "root", name: "report.docx", relativePath: "report.docx",
            isFolder: false, isRoot: false, isDeleted: false, size: 11,
            modifiedAt: nil, eTag: "nas-101-11", cTag: "nas-101-11", quickXorHash: nil
        )
        let missingVersion = RemoteDriveItem(
            id: "item", parentID: "root", name: "report.docx", relativePath: "report.docx",
            isFolder: false, isRoot: false, isDeleted: false, size: 10,
            modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil
        )

        XCTAssertTrue(original.hasSameRemoteVersion(as: same))
        XCTAssertFalse(original.hasSameRemoteVersion(as: changed))
        XCTAssertFalse(original.hasSameRemoteVersion(as: missingVersion))
    }

    func testNASFolderVersionIgnoresChildMutationTime() {
        let before = NASRemoteVersion.make(
            remotePath: "/share/Projects",
            isFolder: true,
            modifiedTime: 100,
            size: 0
        )
        let afterChildMutation = NASRemoteVersion.make(
            remotePath: "/share/Projects",
            isFolder: true,
            modifiedTime: 200,
            size: 4096
        )
        let renamed = NASRemoteVersion.make(
            remotePath: "/share/Projects-Renamed",
            isFolder: true,
            modifiedTime: 200,
            size: 4096
        )

        XCTAssertEqual(before, afterChildMutation)
        XCTAssertNotEqual(before, renamed)
    }

    func testNASFileVersionTracksContentMutation() {
        let original = NASRemoteVersion.make(
            remotePath: "/share/report.ofd",
            isFolder: false,
            modifiedTime: 100,
            size: 1024
        )
        let changedTime = NASRemoteVersion.make(
            remotePath: "/share/report.ofd",
            isFolder: false,
            modifiedTime: 101,
            size: 1024
        )
        let changedSize = NASRemoteVersion.make(
            remotePath: "/share/report.ofd",
            isFolder: false,
            modifiedTime: 100,
            size: 2048
        )

        XCTAssertNotEqual(original, changedTime)
        XCTAssertNotEqual(original, changedSize)
    }
}
