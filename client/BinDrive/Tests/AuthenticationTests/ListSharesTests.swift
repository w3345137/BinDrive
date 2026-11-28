import Foundation
import XCTest
@testable import BinDriveAuth

private final class ListShareURLProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var lastListBody = ""
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let isAuth = request.url!.path.contains("auth.cgi")
        var body = "{\"success\":true,\"data\":{\"sid\":\"s\"}}"
        if !isAuth {
            var bytes = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    bytes.append(contentsOf: buffer[0 ..< count])
                }
                stream.close()
            }
            Self.lock.withLock { Self.lastListBody = String(decoding: bytes, as: UTF8.self) }
            body = """
            {"success":true,"data":{"shares":[{"name":"photo"},{"name":"share","additional":{"volume_status":{"freespace":4000000000000,"totalspace":8000000000000}}},{"name":"homes"}]}}
            """
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class ListSharesTests: XCTestCase {
    private func service(sharePath: String = "/") -> SynologyNASService {
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [ListShareURLProtocol.self]
        return SynologyNASService(
            configuration: SynologyNASConfiguration(
                localBaseURL: URL(string: "https://127.0.0.1:5001")!,
                remoteBaseURL: nil,
                sharePath: sharePath,
                account: "test",
                pinnedCertificateSHA256: "test"
            ),
            password: "fixture",
            transportConfiguration: transport,
            localEligibilityOverride: true
        )
    }

    func testListSharesUsesListShareMethodAndSortsNames() async throws {
        let shares = try await service().listShares()
        XCTAssertEqual(shares, ["homes", "photo", "share"])
        let body = ListShareURLProtocol.lock.withLock { ListShareURLProtocol.lastListBody }
        XCTAssertTrue(body.contains("method=list_share"), "body was: \(body)")
        XCTAssertTrue(body.contains("api=SYNO.FileStation.List"), "body was: \(body)")
    }

    func testFetchConfiguredShareVolumeSpaceParsesVolumeStatus() async throws {
        let space = try await service(sharePath: "/share/BinDrive").fetchConfiguredShareVolumeSpace()
        let unwrapped = try XCTUnwrap(space)
        XCTAssertEqual(unwrapped.shareName, "share")
        XCTAssertEqual(unwrapped.totalBytes, 8_000_000_000_000)
        XCTAssertEqual(unwrapped.freeBytes, 4_000_000_000_000)
        XCTAssertEqual(unwrapped.usedBytes, 4_000_000_000_000)
        XCTAssertEqual(unwrapped.usedFraction, 0.5, accuracy: 0.0001)
    }
}
