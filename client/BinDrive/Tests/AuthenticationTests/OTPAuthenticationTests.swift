import Foundation
import XCTest
@testable import BinDriveAuth

private final class OTPProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var bodies: [[String: String]] = []
    nonisolated(unsafe) static var errorCode: Int?
    nonisolated(unsafe) static var returnDeviceID = true
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map { stream -> Data in
            stream.open(); defer { stream.close() }
            var data = Data(); var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
            return data
        } ?? Data()
        var values: [String: String] = [:]
        for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 { values[String(parts[0]).removingPercentEncoding!] = String(parts[1]).removingPercentEncoding! }
        }
        let payload = Self.lock.withLock { () -> String in
            Self.bodies.append(values)
            if let code = Self.errorCode { return "{\"success\":false,\"error\":{\"code\":\(code)}}" }
            let did = Self.returnDeviceID ? ",\"did\":\"fixture-device\"" : ""
            return "{\"success\":true,\"data\":{\"sid\":\"fixture-session\"\(did)}}"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class OTPAuthenticationTests: XCTestCase {
    override func setUp() {
        OTPProtocol.lock.withLock { OTPProtocol.bodies = []; OTPProtocol.errorCode = nil; OTPProtocol.returnDeviceID = true }
    }
    private func service(otp: String? = nil, did: String? = nil, remember: Bool = false) -> SynologyNASService {
        let transport = URLSessionConfiguration.ephemeral; transport.protocolClasses = [OTPProtocol.self]
        return SynologyNASService(configuration: SynologyNASConfiguration(
            localBaseURL: URL(string: "https://127.0.0.1:5001")!, remoteBaseURL: URL(string: "https://127.0.0.2:5001")!,
            sharePath: "/fixture", account: "fixture", pinnedCertificateSHA256: "fixture"),
            password: "fixture", oneTimeCode: otp, deviceAuthorization: did, rememberDevice: remember,
            transportConfiguration: transport, localEligibilityOverride: true)
    }
    func testOTPEnrollmentThenReauthenticationUsesDeviceIDWithoutReplayingCode() async throws {
        let s = service(otp: "012345", remember: true)
        _ = try await s.verifyConnection(); _ = try await s.verifyConnection()
        let token = await s.trustedDeviceAuthorization
        XCTAssertEqual(token, "fixture-device")
        let bodies = OTPProtocol.lock.withLock { OTPProtocol.bodies }
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies[0]["otp_code"], "012345")
        XCTAssertEqual(bodies[0]["enable_device_token"], "yes")
        XCTAssertNil(bodies[1]["otp_code"])
        XCTAssertEqual(bodies[1]["device_id"], "fixture-device")
    }
    func testOTPChallengeAndInvalidCodeStopBeforeOtherEndpointRetries() async {
        for code in [403, 404, 406] {
            OTPProtocol.lock.withLock { OTPProtocol.errorCode = code; OTPProtocol.bodies = [] }
            do { _ = try await service(otp: "012345", remember: true).verifyConnection(); XCTFail("must challenge") }
            catch SynologyNASError.otpRequired(let invalid) { XCTAssertEqual(invalid, code == 404) }
            catch { XCTFail("unexpected \(error)") }
            XCTAssertEqual(OTPProtocol.lock.withLock { OTPProtocol.bodies.count }, 1)
        }
    }
    func testRevokedDevicePromptsAgainInsteadOfPasswordOrNetworkError() async {
        OTPProtocol.lock.withLock { OTPProtocol.errorCode = 403 }
        do { _ = try await service(did: "revoked").verifyConnection(); XCTFail("must challenge") }
        catch SynologyNASError.otpRequired(let invalid) { XCTAssertFalse(invalid) }
        catch { XCTFail("unexpected \(error)") }
    }
    func testMissingDeviceGrantDoesNotClaimBackgroundAuthorization() async {
        OTPProtocol.lock.withLock { OTPProtocol.returnDeviceID = false }
        do { _ = try await service(otp: "012345", remember: true).verifyConnection(); XCTFail("must reject unsupported grant") }
        catch SynologyNASError.deviceAuthorizationUnavailable {}
        catch { XCTFail("unexpected \(error)") }
    }
    func testNoOTPAccountStillUsesPasswordWithoutRequestingDeviceEnrollment() async throws {
        _ = try await service().verifyConnection()
        let body = OTPProtocol.lock.withLock { OTPProtocol.bodies[0] }
        XCTAssertNil(body["otp_code"]); XCTAssertNil(body["enable_device_token"])
    }
    func testDeviceCredentialScopeSeparatesNASAndAccountButNotRoutingAddress() {
        func config(_ pin: String, _ account: String, _ host: String) -> SynologyNASConfiguration {
            .init(localBaseURL: URL(string: "https://\(host):5001")!, remoteBaseURL: nil, sharePath: "/fixture", account: account, pinnedCertificateSHA256: pin)
        }
        let a = SharedNASConfigurationStore.deviceAuthorizationKey(for: config("a", "x", "192.168.1.2"))
        XCTAssertEqual(a, SharedNASConfigurationStore.deviceAuthorizationKey(for: config("a", "x", "127.0.0.1")))
        XCTAssertNotEqual(a, SharedNASConfigurationStore.deviceAuthorizationKey(for: config("b", "x", "192.168.1.2")))
        XCTAssertNotEqual(a, SharedNASConfigurationStore.deviceAuthorizationKey(for: config("a", "y", "192.168.1.2")))
    }
}
