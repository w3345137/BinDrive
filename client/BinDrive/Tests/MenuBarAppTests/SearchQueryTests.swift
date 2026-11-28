import XCTest
import AppKit
@testable import BinDrive

final class SearchQueryTests: XCTestCase {
    func testPlainTextSearchesNames() {
        XCTAssertEqual(LauncherQuery(rawValue: " 会议资料 "), .name("会议资料"))
    }

    func testInCommandSearchesContentsCaseInsensitively() {
        XCTAssertEqual(LauncherQuery(rawValue: "IN  合同条款 "), .contents("合同条款"))
    }

    func testSpotlightOutputBeyondPipeCapacityReturnsBoundedResults() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", "import sys; sys.stdout.buffer.write(b'/tmp/example\\0' * 20000)"]

        let paths = try SearchService.collectPaths(from: process, limit: 60)
        XCTAssertEqual(paths.count, 60)
        XCTAssertTrue(paths.allSatisfy { $0 == "/tmp/example" })
        XCTAssertFalse(process.isRunning)
    }

    func testCancelledMetadataQueryStopsRunningProcess() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["10"]
        let cancellation = MetadataQueryCancellation()
        let task = Task.detached {
            try SearchService.collectPaths(from: process, limit: 60, cancellation: cancellation)
        }
        for _ in 0..<100 where !process.isRunning {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(process.isRunning)
        cancellation.cancel()
        let paths = try await task.value
        XCTAssertTrue(paths.isEmpty)
        XCTAssertFalse(process.isRunning)
    }

    @MainActor
    func testSearchPanelCentersInsideVisibleScreenFrame() {
        let origin = SearchPanelController.centeredOrigin(
            windowSize: NSSize(width: 720, height: 500),
            visibleFrame: NSRect(x: 1440, y: 25, width: 1920, height: 1055)
        )
        XCTAssertEqual(origin, NSPoint(x: 2040, y: 302.5))
    }

    func testLocalFileProviderAndNASPathsUseTheSameCanonicalKey() {
        let local = LauncherResult(
            id: "local", title: "会议资料", subtitle: "local", kind: .localFile,
            url: URL(fileURLWithPath: "/Users/demo/Library/CloudStorage/BinDrive-BinDrive/3-Work/会议资料"),
            remotePath: nil
        )
        let remote = LauncherResult(
            id: "remote", title: "会议资料", subtitle: "remote", kind: .nasFile,
            url: nil, remotePath: "/3-Work//会议资料/"
        )
        XCTAssertEqual(SearchService.canonicalKey(for: local), SearchService.canonicalKey(for: remote))
    }
}
