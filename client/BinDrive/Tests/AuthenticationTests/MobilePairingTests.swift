import Foundation
import XCTest
@testable import BinDriveAuth

/// 二维码载荷的字段名是 iOS/Android 端解析依赖的契约，改动必须同步两端。
final class MobilePairingTests: XCTestCase {
    func testPayloadFieldNamesMatchMobileContract() throws {
        let payload = MobilePairing(
            bindrivePair: 1,
            peer: "100.64.0.5:5001",
            serverName: "nas.example.com",
            root: "/share",
            account: "share",
            password: "secret"
        )
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any]
        )
        XCTAssertEqual(object["bindrivePair"] as? Int, 1)
        XCTAssertEqual(object["peer"] as? String, "100.64.0.5:5001")
        XCTAssertEqual(object["serverName"] as? String, "nas.example.com")
        XCTAssertEqual(object["root"] as? String, "/share")
        XCTAssertEqual(object["account"] as? String, "share")
        XCTAssertEqual(object["password"] as? String, "secret")
        XCTAssertNil(object["authKey"])
        XCTAssertNil(object["entitlementToken"])
        XCTAssertNil(object["trialStartedAt"])
    }

    func testPayloadCarriesAuthKeyWhenSet() throws {
        let payload = MobilePairing(
            bindrivePair: 1, peer: "100.64.0.5:5001", serverName: "nas.example.com",
            root: "/share", account: "share", password: "secret", authKey: "tskey-auth-abc"
        )
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any]
        )
        XCTAssertEqual(object["authKey"] as? String, "tskey-auth-abc")
    }
}
