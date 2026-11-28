import XCTest
@testable import BinDriveCore
final class NASContentCompatibilityTests: XCTestCase {
    func testAppendOnlyAndIdenticalReplay() {
        XCTAssertTrue(NASContentCompatibility.canRebase(local: Data("旧记录\n新增记录\n".utf8), remote: Data("旧记录\n".utf8), filename: "project-memory.md"))
        XCTAssertTrue(NASContentCompatibility.canRebase(local: Data([1,2]), remote: Data([1,2]), filename: "file.bin"))
    }
    func testDivergentEditsTruncationAndBinaryRemainConflicts() {
        for (local, remote, name) in [("修改\n新增", "原文\n", "a.md"), ("原文", "原文\n新增", "a.md"), ("abc", "ab", "a.zip"), ("abc", "", "a.md"), ("a\0b", "a", "a.md")] {
            XCTAssertFalse(NASContentCompatibility.canRebase(local: Data(local.utf8), remote: Data(remote.utf8), filename: name))
        }
    }
}
