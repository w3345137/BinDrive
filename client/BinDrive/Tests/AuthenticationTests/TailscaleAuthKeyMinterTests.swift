import Foundation
import XCTest
@testable import BinDriveAuth

private final class TailscaleAPIStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requests: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        let url = request.url!.absoluteString
        let status: Int
        let body: String
        if url.contains("/oauth/token") {
            status = 200
            body = #"{"access_token":"ts-api-token","expires_in":3600}"#
        } else if url.contains("/tailnet/-/keys") {
            let authorized = request.value(forHTTPHeaderField: "Authorization") == "Bearer ts-api-token"
            status = authorized ? 200 : 401
            body = authorized ? #"{"key":"tskey-auth-minted"}"# : #"{"message":"unauthorized"}"#
        } else {
            status = 404
            body = "{}"
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class TailscaleAuthKeyMinterTests: XCTestCase {
    private func makeMinter() -> TailscaleAuthKeyMinter {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TailscaleAPIStub.self]
        return TailscaleAuthKeyMinter(session: URLSession(configuration: config))
    }

    override func setUp() {
        TailscaleAPIStub.requests = []
    }

    func testMintsPersistentPreauthorizedKey() async throws {
        let key = try await makeMinter().mintKey(clientID: "id", clientSecret: "secret")
        XCTAssertEqual(key, "tskey-auth-minted")
        XCTAssertEqual(TailscaleAPIStub.requests.count, 2)
        let tokenRequest = TailscaleAPIStub.requests[0]
        XCTAssertTrue(tokenRequest.value(forHTTPHeaderField: "Authorization")!.hasPrefix("Basic "))
        let mintRequest = TailscaleAPIStub.requests[1]
        var bytes = mintRequest.httpBody ?? Data()
        if let stream = mintRequest.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                bytes.append(contentsOf: buffer[..<count])
            }
            stream.close()
        }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let create = (json["capabilities"] as? [String: Any])?["devices"] as? [String: Any]
        let configuration = create?["create"] as? [String: Any]
        XCTAssertEqual(configuration?["ephemeral"] as? Bool, false)
        XCTAssertEqual(configuration?["preauthorized"] as? Bool, true)
        XCTAssertEqual(configuration?["reusable"] as? Bool, false)
        XCTAssertEqual(configuration?["tags"] as? [String], ["tag:bindrive-mobile"])
        XCTAssertEqual(json["expirySeconds"] as? Int, 600)
    }

    func testChangingOAuthCredentialsFetchesFreshToken() async throws {
        let minter = makeMinter()
        _ = try await minter.mintKey(clientID: "id", clientSecret: "old")
        _ = try await minter.mintKey(clientID: "id", clientSecret: "new")
        XCTAssertEqual(TailscaleAPIStub.requests.filter { $0.url?.path == "/api/v2/oauth/token" }.count, 2)
    }
}
