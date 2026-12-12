import XCTest
@testable import BinDriveMobile

final class DirectoryVisibilityTests: XCTestCase {
    func testNamesAndHiddenAncestors() {
        for path in ["/.DS_Store", "/.hidden/file", "/a/@eaDir/b", "/#recycle", "/#snapshot/file",
                     "/a/file.bindrive-partial-001"] {
            XCTAssertFalse(DirectoryVisibility.isVisible(path), path)
        }
        for path in ["/", "/notes.v2.txt", "/@项目/资料", "/#计划"] {
            XCTAssertTrue(DirectoryVisibility.isVisible(path), path)
        }
    }

    func testWholeHiddenPageAndMixedPagesKeepRawCursor() async throws {
        let names = (0..<200).map { ".hidden-\($0)" } + (0..<450).map { "file-\($0)" }
        var calls: [Int] = []
        func fetch(_ cursor: DirectoryCursor) async throws -> Listing.Payload {
            XCTAssertEqual(cursor.snapshot, cursor.offset == 0 ? nil : "snapshot")
            calls.append(cursor.offset)
            let end = min(cursor.offset + 200, names.count)
            let files = names[cursor.offset..<end].map { NASFile(name: $0, path: "/" + $0, isdir: false) }
            return Listing.Payload(files: files, total: names.count, snapshot: "snapshot")
        }
        var files: [NASFile] = []
        var cursor: DirectoryCursor? = DirectoryCursor()
        while let start = cursor {
            let page = try await VisibleDirectoryPage.load(from: start, fetch: fetch)
            files += page.files
            cursor = page.next
        }
        XCTAssertEqual(calls, [0, 200, 400, 600])
        XCTAssertEqual(files.map(\.name), (0..<450).map { "file-\($0)" })
    }

    func testOnlyHiddenEntriesEndAtAnEmptyVisiblePage() async throws {
        let page = try await VisibleDirectoryPage.load(from: DirectoryCursor()) { _ in
            Listing.Payload(files: [NASFile(name: ".dir", path: "/.dir", isdir: true)], total: 1)
        }
        XCTAssertTrue(page.files.isEmpty)
        XCTAssertNil(page.next)
    }
}
