import Foundation
import XCTest
@testable import BinDriveCore

final class MetadataConcurrencyTests: XCTestCase {
    func testPublishingChangesWhileAnotherConnectionWrites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("metadata.sqlite")
        let publisher = try MetadataStore(databaseURL: url)
        var records = [RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: nil, quickXorHash: nil)]
        let ids = (0..<512).map { "file-\($0)" }
        records += ids.map { RemoteDriveItem(id: $0, parentID: "root", name: $0,
            relativePath: $0, isFolder: false, isRoot: false, isDeleted: false,
            size: 1, modifiedAt: nil, eTag: "v1", cTag: nil, quickXorHash: nil) }
        try await publisher.beginRefresh(copyCurrentSnapshot: false)
        try await publisher.ingestIntoStaging(records)
        _ = try await publisher.commitRefresh(deltaLink: URL(string: "https://example.test/delta")!, rootID: "root")
        let writer = try MetadataStore(databaseURL: url)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for _ in 0..<24 {
                    let count = try await publisher.recordRemoteChangeIDs(ids + [ids[0], "missing"])
                    XCTAssertEqual(count, ids.count)
                    await Task.yield()
                }
            }
            group.addTask {
                for n in 0..<300 {
                    try await writer.markKeepDownloadedBadgesFinalized(fingerprint: "\(n)")
                    await Task.yield()
                }
            }
            try await group.waitForAll()
        }
        let item = try await publisher.item(id: ids[0])
        XCTAssertEqual(item?.eTag, "v1")
    }
}
