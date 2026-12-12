import XCTest
import BinDriveCore
@testable import BinDrive

final class RemoteTunnelRecoveryPolicyTests: XCTestCase {
    private func runtime(_ path: String = "unreachable", probe: Int = 0, control: String = "connected", peerOnline: Bool? = nil) throws -> BinDriveTunnelRuntime {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let now = f.string(from: Date())
        let checked = f.string(from: Date().addingTimeInterval(Double(probe) / 1000))
        var object: [String: Any] = ["schema": 4, "status": "ready", "target": "nas:5001", "backend_state": "Running", "control_status": control, "data_path": path, "updated_at": now, "path_checked_at": checked]
        if let peerOnline { object["target_peer_online"] = peerOnline }
        return try JSONDecoder().decode(BinDriveTunnelRuntime.self, from: JSONSerialization.data(withJSONObject: object))
    }
    func testSustainedFailureRequiresMultipleProbes() throws {
        var p = RemoteTunnelRecoveryPolicy()
        let sample = try runtime()
        XCTAssertNil(p.observe(sample, now: 0))
        XCTAssertNil(p.observe(sample, now: 90))
        XCTAssertNil(p.observe(try runtime(probe: 1), now: 91))
        XCTAssertNotNil(p.observe(try runtime(probe: 2), now: 92))
    }
    func testConfirmedOfflineNASDoesNotRestartOurHealthyNode() throws {
        var policy = RemoteTunnelRecoveryPolicy()
        for time in stride(from: 0, through: 900, by: 20) {
            XCTAssertNil(policy.observe(try runtime(probe: time, peerOnline: false), now: Double(time)))
        }
        let snapshot = try runtime(peerOnline: false)
        XCTAssertEqual(snapshot.connectionSummary, "NAS 组网节点离线 · 文件等待连接")
        XCTAssertNil(policy.observe(try runtime(probe: 1, peerOnline: true), now: 1000))
        XCTAssertNil(policy.observe(try runtime(probe: 2, peerOnline: true), now: 1030))
        XCTAssertNotNil(policy.observe(try runtime(probe: 3, peerOnline: true), now: 1061))
    }
    func testActualDataPathOutranksStalePeerOfflineReport() throws {
        var policy = RemoteTunnelRecoveryPolicy()
        XCTAssertNil(policy.observe(try runtime("direct_ipv6", peerOnline: false), now: 0))
        XCTAssertNil(policy.observe(try runtime("direct_ipv6", peerOnline: false), now: 121))
        XCTAssertEqual(policy.attempt, 0)
    }
    func testShortFailureAndSuccessfulRelayResetObservation() throws {
        var p = RemoteTunnelRecoveryPolicy()
        XCTAssertNil(p.observe(try runtime(), now: 0))
        XCTAssertNil(p.observe(try runtime(probe: 1), now: 20))
        XCTAssertNil(p.observe(try runtime("derp"), now: 30))
        XCTAssertNil(p.observe(try runtime(probe: 2), now: 80))
    }
    func testReadyAloneDoesNotResetBackoff() throws {
        var p = RemoteTunnelRecoveryPolicy()
        XCTAssertEqual(p.reserveRestart(now: 0), 5)
        XCTAssertNil(p.observe(try runtime(), now: 10))
        XCTAssertEqual(p.reserveRestart(now: 80), 10)
        XCTAssertEqual(p.reserveRestart(now: 160), 20)
        XCTAssertNil(p.reserveRestart(now: 240))
        XCTAssertEqual(p.reserveRestart(now: 901), 40)
    }
    func testOnlySustainedHealthyDataResetsBackoff() throws {
        var p = RemoteTunnelRecoveryPolicy()
        _ = p.reserveRestart(now: 0)
        XCTAssertNil(p.observe(try runtime("direct_ipv6"), now: 10))
        XCTAssertEqual(p.attempt, 1)
        XCTAssertNil(p.observe(try runtime("direct_ipv6"), now: 131))
        XCTAssertEqual(p.attempt, 0)
    }
    func testMissingRuntimeRecoversButLoginDoesNotLoop() throws {
        var p = RemoteTunnelRecoveryPolicy()
        XCTAssertNil(p.observe(nil, now: 0))
        XCTAssertNotNil(p.observe(nil, now: 31))
        p.helperStarted()
        XCTAssertNil(p.observe(try runtime(control: "connecting"), now: 60))
        XCTAssertNil(p.observe(try runtime(control: "connecting"), now: 300))
    }
}
