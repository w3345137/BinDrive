import XCTest
@testable import BinDriveCore
final class ConnectionHealthTests: XCTestCase {
    private func runtime(updated: Date, checked: Date, path: String = "direct_ipv6", control: String = "connected") throws -> BinDriveTailscaleRuntime {
        let formatter = ISO8601DateFormatter()
        let object: [String: Any] = ["schema": 4, "status": "ready", "listen": "127.0.0.1:55446", "target": "100.1.2.3:5001", "updated_at": formatter.string(from: updated), "path_checked_at": formatter.string(from: checked), "data_path": path, "control_status": control]
        return try JSONDecoder().decode(BinDriveTailscaleRuntime.self, from: JSONSerialization.data(withJSONObject: object))
    }
    func testStaleRuntimeCannotExposeDeadLoopback() throws {
        let value = try runtime(updated: Date().addingTimeInterval(-60), checked: Date())
        XCTAssertNil(value.remoteBaseURL)
        XCTAssertTrue(value.connectionSummary.contains("无响应"))
    }
    func testControlFailureDoesNotHideVerifiedDataPath() throws {
        let value = try runtime(updated: Date(), checked: Date(), control: "unavailable")
        XCTAssertNotNil(value.remoteBaseURL)
        XCTAssertTrue(value.connectionSummary.contains("IPv6 直连"))
        XCTAssertTrue(value.connectionSummary.contains("控制服务暂不可达"))
    }
    func testStaleDirectProbeIsNotPresentedAsCurrent() throws {
        let value = try runtime(updated: Date(), checked: Date().addingTimeInterval(-90))
        XCTAssertFalse(value.connectionSummary.contains("IPv6 直连"))
        XCTAssertFalse(value.isReadyForTraffic)
    }
    func testProbeWithinGraceWindowRemainsReady() throws {
        let value = try runtime(updated: Date(), checked: Date().addingTimeInterval(-45))
        XCTAssertTrue(value.isReadyForTraffic)
        XCTAssertTrue(value.connectionSummary.contains("IPv6 直连"))
    }
    func testUnreachablePeerCanRetryThroughRunningHelper() throws {
        let value = try runtime(updated: Date(), checked: Date(), path: "unreachable")
        XCTAssertNotNil(value.remoteBaseURL)
        XCTAssertTrue(value.connectionSummary.contains("任务等待恢复"))
    }
    func testSyncRelayRequiresCurrentLoopbackAndPairedTarget() throws {
        var value = try runtime(updated: Date(), checked: Date())
        value.syncListen = "127.0.0.1:55447"; value.syncTarget = "100.1.2.3:9443"
        XCTAssertEqual(value.syncServiceURL(expectedNASHost: "100.1.2.3")?.absoluteString, "https://127.0.0.1:55447")
        XCTAssertNil(value.syncServiceURL(expectedNASHost: "100.1.2.4"))
        value.syncListen = "192.168.1.2:55447"
        XCTAssertNil(value.syncServiceURL(expectedNASHost: "100.1.2.3"))
        value.syncListen = "127.0.0.1:55447/redirect"
        XCTAssertNil(value.syncServiceURL(expectedNASHost: "100.1.2.3"))
        value = try runtime(updated: Date().addingTimeInterval(-60), checked: Date())
        value.syncListen = "127.0.0.1:55447"; value.syncTarget = "100.1.2.3:9443"
        XCTAssertNil(value.syncServiceURL(expectedNASHost: "100.1.2.3"))
        XCTAssertNotNil(value.validatedSyncServiceRouteURL(expectedNASHost: "100.1.2.3"), "route validation and liveness are separate facts")
    }
}
