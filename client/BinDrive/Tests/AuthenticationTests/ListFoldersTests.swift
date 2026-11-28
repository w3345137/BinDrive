import Foundation
import XCTest
@testable import BinDriveAuth

private final class ListFoldersURLProtocol: URLProtocol, @unchecked Sendable {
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
            {"success":true,"data":{"total":6,"files":[\
            {"path":"/share/3-Work","name":"3-Work","isdir":true},\
            {"path":"/share/#recycle","name":"#recycle","isdir":true},\
            {"path":"/share/.bindrive-system","name":".bindrive-system","isdir":true},\
            {"path":"/share/@eaDir","name":"@eaDir","isdir":true},\
            {"path":"/share/说明.pdf","name":"说明.pdf","isdir":false},\
            {"path":"/share/照片","name":"照片","isdir":true}\
            ]}}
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

final class ListFoldersTests: XCTestCase {
    private func service() -> SynologyNASService {
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [ListFoldersURLProtocol.self]
        return SynologyNASService(
            configuration: SynologyNASConfiguration(
                localBaseURL: URL(string: "https://127.0.0.1:5001")!,
                remoteBaseURL: nil,
                sharePath: "/share",
                account: "test",
                pinnedCertificateSHA256: "test"
            ),
            password: "fixture",
            transportConfiguration: transport,
            localEligibilityOverride: true
        )
    }

    func testListFoldersKeepsOnlyUserFoldersAndSorts() async throws {
        let folders = try await service().listFolders(inShare: "share")
        XCTAssertEqual(folders, ["3-Work", "照片"])
        let body = ListFoldersURLProtocol.lock.withLock { ListFoldersURLProtocol.lastListBody }
        XCTAssertTrue(body.contains("method=list"), "body was: \(body)")
        let parameters = URLComponents(string: "?" + body)?.queryItems ?? []
        XCTAssertEqual(parameters.first(where: { $0.name == "folder_path" })?.value, "/share")
    }
}
