import XCTest
@testable import BinDrive

@MainActor
final class NASOnboardingModelTests: XCTestCase {
    func testNormalizeAddressDefaultsToHTTPSPort5001() {
        XCTAssertEqual(
            NASOnboardingModel.normalizeAddress("192.168.1.5")?.absoluteString,
            "https://192.168.1.5:5001"
        )
        XCTAssertEqual(
            NASOnboardingModel.normalizeAddress("  nas.local  ")?.absoluteString,
            "https://nas.local:5001"
        )
    }

    func testNormalizeAddressKeepsExplicitPortAndDropsPath() {
        XCTAssertEqual(
            NASOnboardingModel.normalizeAddress("nas.local:5000")?.absoluteString,
            "https://nas.local:5000"
        )
        XCTAssertEqual(
            NASOnboardingModel.normalizeAddress("https://nas.example.com:5001/webman/index.cgi")?.absoluteString,
            "https://nas.example.com:5001"
        )
        XCTAssertEqual(
            NASOnboardingModel.normalizeAddress("http://192.168.1.5:5000")?.absoluteString,
            "https://192.168.1.5:5000"
        )
    }

    func testNormalizeAddressRejectsGarbage() {
        XCTAssertNil(NASOnboardingModel.normalizeAddress(""))
        XCTAssertNil(NASOnboardingModel.normalizeAddress("   "))
        XCTAssertNil(NASOnboardingModel.normalizeAddress("https://"))
    }

    func testDisplayAddressHidesDefaultPort() {
        XCTAssertEqual(
            NASOnboardingModel.displayAddress(for: URL(string: "https://192.168.1.5:5001")!),
            "192.168.1.5"
        )
        XCTAssertEqual(
            NASOnboardingModel.displayAddress(for: URL(string: "https://nas.local:5000")!),
            "nas.local:5000"
        )
    }

    func testFormattedFingerprintGroupsEightByFour() {
        let hex = String(repeating: "ab", count: 32)
        let formatted = NASOnboardingModel.formattedFingerprint(hex)
        let lines = formatted.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0], "ABABABAB ABABABAB ABABABAB ABABABAB")
        XCTAssertEqual(lines[1], "ABABABAB ABABABAB ABABABAB ABABABAB")
    }

    func testCanTestRequiresAllFields() {
        let model = NASOnboardingModel()
        XCTAssertFalse(model.canTest)
        model.address = "192.168.1.5"
        model.account = "bin"
        XCTAssertFalse(model.canTest)
        model.password = "secret"
        XCTAssertTrue(model.canTest)
    }

    func testRemoteAccessSectionValidation() {
        let model = NASOnboardingModel()
        XCTAssertTrue(model.remoteAccessSectionIsValid)
        model.remoteAccessEnabled = true
        XCTAssertTrue(model.remoteAccessSectionIsValid)
        model.tailscaleTarget = "100.64.0.1:5001"
        XCTAssertTrue(model.remoteAccessSectionIsValid)
        model.tailscaleTarget = "not-a-target"
        XCTAssertFalse(model.remoteAccessSectionIsValid)
        model.remoteAccessEnabled = false
        XCTAssertTrue(model.remoteAccessSectionIsValid)
    }

    func testSplitSharePath() {
        XCTAssertEqual(NASOnboardingModel.splitSharePath("/share").share, "share")
        XCTAssertEqual(NASOnboardingModel.splitSharePath("/share").subfolder, "")
        let nested = NASOnboardingModel.splitSharePath("/share/3-Work/项目")
        XCTAssertEqual(nested.share, "share")
        XCTAssertEqual(nested.subfolder, "3-Work/项目")
        let empty = NASOnboardingModel.splitSharePath("/")
        XCTAssertEqual(empty.share, "")
        XCTAssertEqual(empty.subfolder, "")
    }
}
