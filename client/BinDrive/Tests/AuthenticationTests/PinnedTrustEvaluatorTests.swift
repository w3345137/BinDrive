import CryptoKit
import Foundation
import Security
import XCTest
@testable import BinDriveAuth

/// Regression coverage for the NAS TLS trust decision. The pinned leaf
/// fingerprint must be enforced in every configuration, including the
/// default one where `trustedServerName` is set (Build 415 and earlier
/// skipped the pin check on that path).
final class PinnedTrustEvaluatorTests: XCTestCase {
    private final class SavedPin: @unchecked Sendable {
        let lock = NSLock()
        private var value: String?
        func load() -> String? { lock.withLock { value } }
        func save(_ pin: String?) { lock.withLock { value = pin } }
    }

    func testLiveDelegateAcceptsOnlyExplicitlySavedRotationWithoutRestart() throws {
        let saved = SavedPin()
        let delegate = SynologyPinnedTrustDelegate(pinnedSHA256: Self.mismatchedSHA256,
            trustedServerName: "bindrive-test.local", pinProvider: { saved.load() })
        let trust = try makeServerTrust(hostname: "bindrive-test.local")
        XCTAssertFalse(delegate.acceptsServerTrust(trust))
        saved.save(Self.pinnedSHA256)
        XCTAssertTrue(delegate.acceptsServerTrust(trust))
        saved.save(nil)
        XCTAssertFalse(delegate.acceptsServerTrust(trust))
    }

    func testPinRefreshCannotCrossAccountShareOrServerIdentity() {
        let original = SynologyNASConfiguration(localBaseURL: URL(string: "https://nas.test")!,
            remoteBaseURL: URL(string: "https://remote.test")!, sharePath: "/share",
            account: "fixture", pinnedCertificateSHA256: "old", trustedServerName: "nas.test")
        XCTAssertTrue(original.permitsPinRefresh(from: original.withPin("explicitly-saved-new-pin")))
        for field in ["account", "share", "local", "remote", "serverName"] {
            let changed = SynologyNASConfiguration(
                localBaseURL: URL(string: field == "local" ? "https://other.test" : "https://nas.test")!,
                remoteBaseURL: URL(string: field == "remote" ? "https://other.test" : "https://remote.test")!,
                sharePath: field == "share" ? "/other" : "/share",
                account: field == "account" ? "other" : "fixture",
                pinnedCertificateSHA256: "new", trustedServerName: field == "serverName" ? "other.test" : "nas.test")
            XCTAssertFalse(original.permitsPinRefresh(from: changed), field)
        }
    }
    // Self-signed RSA-2048 certificate for CN=bindrive-test.local with a
    // subjectAltName DNS entry (required by modern SecTrust SSL policy,
    // CN alone is no longer consulted), generated 2026-09-16, valid 10
    // years, embedded so tests stay offline.
    // DER SHA-256 fingerprint: 04b0b6b8884dd1e35653297c503ca0b61aa0d2d0bc87052742330f38189db35f
    private static let certificateDERBase64 = """
    MIIDATCCAemgAwIBAgIJAI9W1X6I+uP+MA0GCSqGSIb3DQEBCwUAMB4xHDAaBgNVBAMME2JpbmRyaXZlLXRlc3QubG9jYWwwHhcNMjYwOTE2MTM0MTI2WhcNMjcwOTE2MTM0MTI2WjAeMRwwGgYDVQQDDBNiaW5kcml2ZS10ZXN0LmxvY2FsMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAme45Qe5syvx6bS4nqqJmN4++RYPHDFa12b1q6ETYaxEEWQC0gyPb4p1uJ2Ip3HzsvC0BJauTpMEM6TyyGtcRq8ljma+d/N50j+szCw28F5irETWGBjlxRzgu7LtaTNczW9na3wOV9gzqw1HFWs3HpOmSsMKHAvCV+ULzW5r4jAujYPulzZiXNEXX1lVRJMHAL3C5XCt5byXKzfbS2uvA/Cvvgv6mNPY7y50mId5233UU/QJI0SmiZY0nn+o9uv0AoMbDJx55xQ+MBi1JZSelxg5JM6mLlKCUnCTHz8AVrIPaGHobz2crzP2afTtoEd+bpJdOljFOXUisuGk85rKX5wIDAQABo0IwQDAeBgNVHREEFzAVghNiaW5kcml2ZS10ZXN0LmxvY2FsMBMGA1UdJQQMMAoGCCsGAQUFBwMBMAkGA1UdEwQCMAAwDQYJKoZIhvcNAQELBQADggEBAEC7mApGj+q8UFHLeS/ugOX9nqSeDyX/n8+ZmUK/cFtjKTmAeHeCqPWJJCwfDuJO3/4Hs2aJWnYiepQ5lSveiz1VHdO2OdlCVUU/xA2/ZB3JqL/W9CUmNFYkGnV3Ahf8lrgkRpB+xtWsKJ6zCqUEcQofJAB7TIdDqBTm3iRKNFynJFj8mu9GUp8xSokquYWn7LaOXtOpftN6ZQ7VnHW0ezj0T65Ea8oIUrFdKGgRFhmIOolGF9qMhp2lJw4PKVIhoYn5SGeUusK+8X+ABph2kxt3tA+3sgYvMQ5lgSeuh8Mi3wGYu+MZVn9Lu2aGcplRJnXU3smm1iuhGPI2FwSXQ3o=
    """

    private static let pinnedSHA256 =
        "04b0b6b8884dd1e35653297c503ca0b61aa0d2d0bc87052742330f38189db35f"
    private static let mismatchedSHA256 = String(repeating: "0", count: 64)

    private func makeServerTrust(hostname: String) throws -> SecTrust {
        let der = try XCTUnwrap(Data(base64Encoded: Self.certificateDERBase64))
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        let policy = SecPolicyCreateSSL(true, hostname as CFString)
        var trust: SecTrust?
        let status = SecTrustCreateWithCertificates(
            [certificate] as CFArray, policy, &trust
        )
        guard status == errSecSuccess, let trust else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        // Anchor to the embedded certificate itself so evaluation succeeds
        // offline for the matching-hostname cases.
        SecTrustSetAnchorCertificates(trust, [certificate] as CFArray)
        return trust
    }

    func testAcceptsMatchingPinAndServerName() throws {
        let trust = try makeServerTrust(hostname: "bindrive-test.local")
        XCTAssertTrue(PinnedTrustEvaluator.accepts(
            serverTrust: trust,
            pinnedSHA256: Self.pinnedSHA256,
            trustedServerName: "bindrive-test.local"
        ))
    }

    func testRejectsMismatchedPinEvenWhenServerNameIsTrusted() throws {
        // P1-1 regression: the trustedServerName path must not skip the pin.
        let trust = try makeServerTrust(hostname: "bindrive-test.local")
        XCTAssertFalse(PinnedTrustEvaluator.accepts(
            serverTrust: trust,
            pinnedSHA256: Self.mismatchedSHA256,
            trustedServerName: "bindrive-test.local"
        ))
    }

    func testRejectsUntrustedServerNameEvenWithMatchingPin() throws {
        let trust = try makeServerTrust(hostname: "wrong.example.com")
        XCTAssertFalse(PinnedTrustEvaluator.accepts(
            serverTrust: trust,
            pinnedSHA256: Self.pinnedSHA256,
            trustedServerName: "wrong.example.com"
        ))
    }

    func testAcceptsMatchingPinWithoutServerName() throws {
        let trust = try makeServerTrust(hostname: "bindrive-test.local")
        XCTAssertTrue(PinnedTrustEvaluator.accepts(
            serverTrust: trust,
            pinnedSHA256: Self.pinnedSHA256,
            trustedServerName: nil
        ))
    }

    func testRejectsMismatchedPinWithoutServerName() throws {
        let trust = try makeServerTrust(hostname: "bindrive-test.local")
        XCTAssertFalse(PinnedTrustEvaluator.accepts(
            serverTrust: trust,
            pinnedSHA256: Self.mismatchedSHA256,
            trustedServerName: nil
        ))
    }

    func testPinComparisonIsCaseInsensitive() throws {
        let trust = try makeServerTrust(hostname: "bindrive-test.local")
        XCTAssertTrue(PinnedTrustEvaluator.accepts(
            serverTrust: trust,
            pinnedSHA256: Self.pinnedSHA256.uppercased(),
            trustedServerName: nil
        ))
    }

    func testLeafFingerprintMatchesEmbeddedCertificate() throws {
        let der = try XCTUnwrap(Data(base64Encoded: Self.certificateDERBase64))
        let expected = SHA256.hash(data: der)
            .map { String(format: "%02x", $0) }
            .joined()
        XCTAssertEqual(expected, Self.pinnedSHA256)
        let trust = try makeServerTrust(hostname: "bindrive-test.local")
        XCTAssertEqual(
            PinnedTrustEvaluator.leafFingerprintSHA256(trust: trust),
            Self.pinnedSHA256
        )
    }

    /// TOFU re-trust persists only the rotated pin; every other field of the
    /// saved configuration is preserved.
    func testWithPinPreservesConfiguration() {
        let original = SynologyNASConfiguration(
            localBaseURL: URL(string: "https://192.168.1.10:5001")!,
            remoteBaseURL: URL(string: "https://127.0.0.1:55446"),
            sharePath: "/share",
            account: "share",
            pinnedCertificateSHA256: String(repeating: "a", count: 64),
            trustedServerName: "nas.example.com"
        )
        let rotated = original.withPin(String(repeating: "b", count: 64))
        XCTAssertEqual(rotated.pinnedCertificateSHA256, String(repeating: "b", count: 64))
        XCTAssertEqual(rotated.localBaseURL, original.localBaseURL)
        XCTAssertEqual(rotated.remoteBaseURL, original.remoteBaseURL)
        XCTAssertEqual(rotated.sharePath, original.sharePath)
        XCTAssertEqual(rotated.account, original.account)
        XCTAssertEqual(rotated.trustedServerName, original.trustedServerName)
    }
}
