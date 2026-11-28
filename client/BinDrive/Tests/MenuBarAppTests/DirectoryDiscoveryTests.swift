import Foundation
import XCTest
@testable import BinDrive

final class DirectoryDiscoveryTests: XCTestCase {
    func testFinderMetadataDoesNotBlockDiscovery() throws {
        try withDirectory(names: ["report.pdf", ".DS_Store", "pending-upload.txt"]) { url in
            XCTAssertEqual(try AppModel.visibleExpectedChildCount(at: url, expectedNames: ["report.pdf"]), 1)
        }
    }

    func testExtraEntryCannotStandInForMissingRemoteChild() throws {
        try withDirectory(names: ["report.pdf", ".DS_Store"]) { url in
            XCTAssertEqual(try AppModel.visibleExpectedChildCount(
                at: url, expectedNames: ["report.pdf", "missing.pdf"]
            ), 1)
        }
    }

    private func withDirectory(names: [String], body: (URL) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        for name in names { try Data().write(to: url.appendingPathComponent(name)) }
        try body(url)
    }
}
