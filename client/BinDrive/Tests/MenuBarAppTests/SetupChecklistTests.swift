import XCTest
@testable import BinDrive

final class SetupChecklistTests: XCTestCase {
    // MARK: - ⌘Space 冲突探测

    private func makeDefaults(domain: [String: Any]) -> UserDefaults {
        let suite = "SetupChecklistTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.setPersistentDomain(domain, forName: "com.apple.symbolichotkeys")
        return defaults
    }

    private let cmdSpaceEntry: [String: Any] = [
        "enabled": true,
        "value": ["parameters": [32, 49, 1_048_576], "type": "standard"],
    ]

    func testSpotlightProbeDetectsEnabledCmdSpace() {
        let defaults = makeDefaults(domain: ["AppleSymbolicHotKeys": ["64": cmdSpaceEntry]])
        XCTAssertTrue(SetupChecklistModel.probeSpotlightCmdSpace(defaults: defaults))
    }

    func testSpotlightProbeIgnoresDisabledEntry() {
        var entry = cmdSpaceEntry
        entry["enabled"] = false
        let defaults = makeDefaults(domain: ["AppleSymbolicHotKeys": ["64": entry]])
        XCTAssertFalse(SetupChecklistModel.probeSpotlightCmdSpace(defaults: defaults))
    }

    func testSpotlightProbeIgnoresRemappedShortcut() {
        // 用户把聚焦改成 ⌥Space（modifiers 不同）后，⌘Space 不再冲突
        let entry: [String: Any] = [
            "enabled": true,
            "value": ["parameters": [32, 49, 524_288], "type": "standard"],
        ]
        let defaults = makeDefaults(domain: ["AppleSymbolicHotKeys": ["64": entry]])
        XCTAssertFalse(SetupChecklistModel.probeSpotlightCmdSpace(defaults: defaults))
    }

    func testSpotlightProbeIgnoresMissingDomain() {
        let defaults = makeDefaults(domain: [:])
        XCTAssertFalse(SetupChecklistModel.probeSpotlightCmdSpace(defaults: defaults))
    }

    // MARK: - 完全磁盘访问探测

    func testFullDiskProbeTrueWhenProtectedFileReadable() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("SetupChecklistTests.\(UUID().uuidString)")
        let safari = home.appendingPathComponent("Library/Safari", isDirectory: true)
        try FileManager.default.createDirectory(at: safari, withIntermediateDirectories: true)
        try Data("sample".utf8).write(to: safari.appendingPathComponent("History.db"))
        defer { try? FileManager.default.removeItem(at: home) }

        XCTAssertTrue(SetupChecklistModel.probeFullDiskAccess(home: home.path))
    }

    func testFullDiskProbeDoesNotTrustReadableDirectoryAlone() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("SetupChecklistTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("Library/Safari"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        XCTAssertFalse(SetupChecklistModel.probeFullDiskAccess(home: home.path))
    }

    func testFullDiskProbeFalseWhenNoProtectedDirExists() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("SetupChecklistTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        XCTAssertFalse(SetupChecklistModel.probeFullDiskAccess(home: home.path))
    }
}
