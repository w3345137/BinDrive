import XCTest
@testable import BinDrive

@MainActor
final class SigningEnvironmentTests: XCTestCase {
    func testHelperDoesNotInheritProxyEvenWhenSystemProxyIsEnabled() {
        let env = AppModel.tailscaleHelperEnvironment(base: ["HTTPS_PROXY": "http://stale:123", "ALL_PROXY": "socks5://stale:123"],
            systemProxySettings: ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7897])
        XCTAssertNil(env["HTTPS_PROXY"])
        XCTAssertNil(env["ALL_PROXY"])
        XCTAssertEqual(env["NO_PROXY"], "*")
        let direct = AppModel.tailscaleHelperEnvironment(base: ["HTTPS_PROXY": "http://stale:123"], systemProxySettings: [:])
        XCTAssertNil(direct["HTTPS_PROXY"])
        XCTAssertEqual(direct["NO_PROXY"], "*")
    }

    func testHelperProxyArgumentOnlyFromExplicitSystemProxy() {
        XCTAssertNil(AppModel.tailscaleHelperProxyArgument(systemProxySettings: [:]))
        XCTAssertNil(AppModel.tailscaleHelperProxyArgument(
            systemProxySettings: ["HTTPSEnable": 0, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7897]))
        XCTAssertNil(AppModel.tailscaleHelperProxyArgument(
            systemProxySettings: ["HTTPSEnable": 1, "HTTPSProxy": "", "HTTPSPort": 7897]))
        XCTAssertNil(AppModel.tailscaleHelperProxyArgument(
            systemProxySettings: ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 0]))
        XCTAssertEqual(AppModel.tailscaleHelperProxyArgument(
            systemProxySettings: ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7897]),
            "http://127.0.0.1:7897")
        XCTAssertEqual(AppModel.tailscaleHelperProxyArgument(
            systemProxySettings: ["HTTPEnable": 1, "HTTPProxy": "192.168.1.5", "HTTPPort": 8080]),
            "http://192.168.1.5:8080")
    }

    func testResolveTailscaleHelperProxyPrefersDirectAndFallsBackToSystemProxy() {
        XCTAssertNil(AppModel.resolveTailscaleHelperProxy(
            systemProxy: "http://127.0.0.1:7897",
            directControlReachable: true
        ))
        XCTAssertEqual(
            AppModel.resolveTailscaleHelperProxy(
                systemProxy: "http://127.0.0.1:7897",
                directControlReachable: false
            ),
            "http://127.0.0.1:7897"
        )
        XCTAssertNil(AppModel.resolveTailscaleHelperProxy(
            systemProxy: nil,
            directControlReachable: false
        ))
    }

    func testPersonalProfileNeverCountsAsDistributionAndExpiryIsChecked() {
        let future = Date().addingTimeInterval(86400)
        XCTAssertFalse(AppModel.isDistributionProfile(["ExpirationDate": future, "LocalProvision": true, "ProvisionsAllDevices": true]))
        XCTAssertFalse(AppModel.isDistributionProfile(["ExpirationDate": Date.distantPast, "ProvisionsAllDevices": true]))
        XCTAssertFalse(AppModel.isDistributionProfile(["ExpirationDate": future, "ProvisionsAllDevices": true, "Entitlements": ["get-task-allow": true]]))
        XCTAssertTrue(AppModel.isDistributionProfile(["ExpirationDate": future, "ProvisionsAllDevices": true]))
    }

    func testCLIRejectsUnknownAndMalformedArgumentsBeforeRuntimeStarts() {
        XCTAssertTrue(AppCLI.isValid([]))
        XCTAssertTrue(AppCLI.isValid(["--validate-nas-download-progress", "test.txt"]))
        XCTAssertTrue(AppCLI.isValid(["--set-nas-availability-for-validation", "test.txt", "cloud_only"]))
        XCTAssertTrue(AppCLI.isValid(["--menu-bar-smoke-test", "com.example.app"]))
        XCTAssertTrue(AppCLI.isValid(["--validate-menu-move-transaction"]))
        XCTAssertTrue(AppCLI.isValid(["--inspect-nas-history-review"]))
        XCTAssertFalse(AppCLI.isValid(["--inspect-nas-history-review", "unexpected"]))
        XCTAssertFalse(AppCLI.isValid(["--validate-menu-move-transaction", "com.other.app"]))
        XCTAssertFalse(AppCLI.isValid(["--unknown"]))
        XCTAssertFalse(AppCLI.isValid(["--menu-bar-smoke-test"]))
        XCTAssertFalse(AppCLI.isValid(["--agent-set-feature", "nas"]))
        XCTAssertFalse(AppCLI.isValid(["--validate-nas-download-progress"]))
        XCTAssertFalse(AppCLI.isValid(["--disconnect-for-update", "unexpected"]))
    }

    func testReceiptBackfillSelectionCannotFallBackToIssuingNewRevision() throws {
        let revision = String(repeating: "a", count: 64)
        let encode = JSONEncoder()
        XCTAssertEqual(try AppCLI.decodeBaselineSelection(encode.encode(["nas-id"])).first?.revision, nil)
        XCTAssertEqual(try AppCLI.decodeBaselineSelection(encode.encode([["id": "nas-id", "revision": revision]])).first?.revision, revision)
        for invalid in [[["id": "nas-id"]], [["id": "nas-id", "revision": "bogus"]],
                        [["id": "nas-id", "revision": revision], ["id": "nas-id", "revision": revision]]] {
            XCTAssertThrowsError(try AppCLI.decodeBaselineSelection(encode.encode(invalid)))
        }
    }

    func testSignedBaselineObservationsAreAcceptedOnlyByTheBoundedBatchPath() throws {
        let row: [String: Any] = ["id": "nas-id", "observation": ["path": "file", "seal": "test"]]
        let data = try JSONSerialization.data(withJSONObject: [row])
        XCTAssertEqual(try AppCLI.decodeBaselineSelection(data, allowMixedBatch: true).first?.observation?.seal, "test")
        XCTAssertThrowsError(try AppCLI.decodeBaselineSelection(data))
        let multiple = try JSONSerialization.data(withJSONObject: [row, ["id": "another-id"]])
        let selection = try AppCLI.decodeBaselineSelection(multiple, allowMixedBatch: true)
        XCTAssertEqual(selection.count, 2)
        XCTAssertEqual(selection[0].observation?.seal, "test")
        XCTAssertNil(selection[1].observation)
        let oversized = try JSONEncoder().encode((0...64).map { "nas-\($0)" })
        XCTAssertThrowsError(try AppCLI.decodeBaselineSelection(oversized, allowMixedBatch: true))
    }

    func testDirectoryEnumerationRejectsUnscopedOrTrashPaths() {
        XCTAssertTrue(AppCLI.isValidDirectoryEnumerationPath("work/项目"))
        for path in ["", "/absolute", "work/", "work//child", "work/../child", ".Trash/item", "work/./file", "work/\0item"] {
            XCTAssertFalse(AppCLI.isValidDirectoryEnumerationPath(path))
        }
    }

}
