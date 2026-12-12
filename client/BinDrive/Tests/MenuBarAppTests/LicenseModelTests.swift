import XCTest
import BinDriveCore
@testable import BinDrive

@MainActor
final class LicenseModelTests: XCTestCase {
    func testActivationLinkAcceptsOnlyExactBinDriveRoute() throws {
        let token = "payload.signature+with/slashes"
        var components = URLComponents()
        components.scheme = "bindrive"
        components.host = "activate"
        components.queryItems = [URLQueryItem(name: "token", value: token)]
        let url = try XCTUnwrap(components.url)

        XCTAssertEqual(LicenseModel.activationToken(from: url), token)
        XCTAssertNil(LicenseModel.activationToken(from: URL(string: "https://github.com/w3345137/BinDrive/?token=x")!))
        XCTAssertNil(LicenseModel.activationToken(from: URL(string: "bindrive://other?token=x")!))
        XCTAssertNil(LicenseModel.activationToken(from: URL(string: "bindrive://activate")!))
    }

    func testLicenseRefreshTracksExpiryWithoutPollingExpiredState() {
        let now = Date(timeIntervalSince1970: 100_000)
        let trial = LicenseAccessStatus(
            kind: .trial, expiresAt: now.addingTimeInterval(90), installationID: "test", reason: nil
        )
        let distant = LicenseAccessStatus(
            kind: .licensed, expiresAt: now.addingTimeInterval(86_400), installationID: "test", reason: nil
        )
        let expired = LicenseAccessStatus(
            kind: .expired, expiresAt: now.addingTimeInterval(-60), installationID: "test", reason: nil
        )
        XCTAssertEqual(LicenseModel.nextRefreshInterval(for: trial, now: now), 90.5)
        XCTAssertEqual(LicenseModel.nextRefreshInterval(for: distant, now: now), 3_600)
        XCTAssertEqual(LicenseModel.nextRefreshInterval(for: expired, now: now), 3_600)
    }
}
