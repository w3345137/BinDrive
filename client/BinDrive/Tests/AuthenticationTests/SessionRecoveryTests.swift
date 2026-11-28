import Foundation
import XCTest
import BinDriveCore
@testable import BinDriveAuth

private final class RecoveryURLProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var authCount = 0
    nonisolated(unsafe) static var requestCount = 0
    nonisolated(unsafe) static var createFolderCount = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let auth = request.url!.path.contains("auth.cgi")
        let requestBody: Data
        if let data = request.httpBody {
            requestBody = data
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            requestBody = data
        } else {
            requestBody = Data()
        }
        let isCreateFolder = String(decoding: requestBody, as: UTF8.self)
            .contains("SYNO.FileStation.CreateFolder")
        let count = Self.lock.withLock {
            if auth { Self.authCount += 1; return Self.authCount }
            Self.requestCount += 1; return Self.requestCount
        }
        if isCreateFolder { Self.lock.withLock { Self.createFolderCount += 1 } }
        if !auth && count == 1 {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let body = auth ? "{\"success\":true,\"data\":{\"sid\":\"session-\(count)\"}}"
            : "{\"success\":true,\"data\":{\"files\":[],\"total\":0}}"
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class RuntimeEndpointFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var endpoint: URL?
    func set(_ value: URL?) { lock.withLock { endpoint = value } }
    func get() -> URL? { lock.withLock { endpoint } }
}

private final class HangingMetadataURLProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{".utf8))
        // A partial response never completes; URLSession idle/resource budgets
        // must not keep the metadata deadline waiting.
    }
    override func stopLoading() { Self.lock.withLock { Self.stopped = true } }
}

final class SessionRecoveryTests: XCTestCase {
    private var testFence: SyncWriterFence!
    override func setUpWithError() throws {
        testFence = SyncWriterFence(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: testFence.url.deletingLastPathComponent().path) {
            try FileManager.default.removeItem(at: testFence.url.deletingLastPathComponent())
        }
        testFence = nil
    }

    func testMetadataDeadlineCancelsAnIncompleteResponse() async throws {
        HangingMetadataURLProtocol.lock.withLock { HangingMetadataURLProtocol.stopped = false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingMetadataURLProtocol.self]
        configuration.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://example.invalid/webapi/entry.cgi")!)
        request.timeoutInterval = 0.1
        let start = ContinuousClock.now
        do {
            _ = try await SynologyNASService.dataWithDeadline(session: session, request: request)
            XCTFail("Incomplete metadata response must time out")
        } catch {
            XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
            XCTAssertEqual((error as NSError).code, NSURLErrorTimedOut)
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
        // URLSession may deliver stopLoading just after its cancelled task
        // resumes the awaiting caller. Wait for that callback under load.
        let cancellationDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !HangingMetadataURLProtocol.lock.withLock({ HangingMetadataURLProtocol.stopped }),
              ContinuousClock.now < cancellationDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(HangingMetadataURLProtocol.lock.withLock { HangingMetadataURLProtocol.stopped })
    }

    private func service() -> SynologyNASService {
        RecoveryURLProtocol.lock.withLock {
            RecoveryURLProtocol.authCount = 0
            RecoveryURLProtocol.requestCount = 0
            RecoveryURLProtocol.createFolderCount = 0
        }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [RecoveryURLProtocol.self]
        return SynologyNASService(configuration: SynologyNASConfiguration(
            localBaseURL: URL(string: "https://127.0.0.1:5001")!, remoteBaseURL: nil,
            sharePath: "/test", account: "test", pinnedCertificateSHA256: "test"),
            password: "fixture", transportConfiguration: transport,
            localEligibilityOverride: true, writerFence: testFence)
    }

    func testReadReauthenticatesAndRetriesAfterTransportFailure() async throws {
        let items = try await service().listChildren(of: nil)
        XCTAssertEqual(items.count, 0)
        let counts = RecoveryURLProtocol.lock.withLock { (RecoveryURLProtocol.authCount, RecoveryURLProtocol.requestCount) }
        XCTAssertEqual(counts.0, 2)
        XCTAssertEqual(counts.1, 2)
    }

    func testFileProviderCreatedBeforeHelperCanAuthenticateAfterHelperStarts() async throws {
        let runtime = RuntimeEndpointFixture()
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [RecoveryURLProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(
            localBaseURL: URL(string: "https://192.168.1.10:5001")!, remoteBaseURL: nil,
            sharePath: "/test", account: "test", pinnedCertificateSHA256: "test"),
            password: "fixture", transportConfiguration: transport,
            localEligibilityOverride: false, writerFence: testFence,
            remoteEndpointProvider: { runtime.get() })
        do { _ = try await service.verifyConnection(); XCTFail("Expected no route") }
        catch SynologyNASError.noReachableEndpoint { }
        runtime.set(URL(string: "https://127.0.0.1:55446")!)
        let endpoint = try await service.verifyConnection()
        XCTAssertEqual(endpoint.absoluteString, "https://127.0.0.1:55446")
    }

    func testMutationIsNotBlindlyReplayedAfterAmbiguousTransportFailure() async throws {
        do { _ = try await service().createFolder(in: nil, name: "test"); XCTFail("Expected lost connection") }
        catch { XCTAssertEqual((error as NSError).code, NSURLErrorNetworkConnectionLost) }
        let counts = RecoveryURLProtocol.lock.withLock {
            (RecoveryURLProtocol.requestCount, RecoveryURLProtocol.createFolderCount)
        }
        XCTAssertEqual(counts.0, 2, "One failed create and one safe existence read are expected")
        XCTAssertEqual(counts.1, 1, "The ambiguous create must never be replayed")
    }

    func testCancellationAndTrustFailureDoNotTriggerSessionRetry() {
        XCTAssertFalse(SynologyNASService.isSessionFailure(CancellationError()))
        XCTAssertFalse(SynologyNASService.isSessionFailure(URLError(.cancelled)))
        XCTAssertFalse(SynologyNASService.isSessionFailure(URLError(.serverCertificateUntrusted)))
        XCTAssertFalse(SynologyNASService.isSessionFailure(URLError(.secureConnectionFailed)))
        XCTAssertTrue(SynologyNASService.isSessionFailure(SynologyNASError.api(106)))
    }

    func testTLSClosureFromResetTunnelTriggersSessionRetry() {
        let stream = NSError(
            domain: kCFErrorDomainCFNetwork as String,
            code: NSURLErrorSecureConnectionFailed,
            userInfo: ["_kCFStreamErrorCodeKey": Int(errSSLClosedNoNotify)]
        )
        let error = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorSecureConnectionFailed,
            userInfo: [NSUnderlyingErrorKey: stream]
        )
        XCTAssertTrue(SynologyNASService.isSessionFailure(error))
    }
}

private final class HashCleanupProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var stops = 0
    nonisolated(unsafe) static var statusReached: (@Sendable () -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }; body.append(contentsOf: buffer.prefix(n))
            }
        }
        let form = String(decoding: body, as: UTF8.self)
        let data: [String: Any]
        if request.url!.path.contains("auth.cgi") { data = ["sid": "fixture"] }
        else if form.contains("SYNO.FileStation.List") {
            data = ["files": [["path": "/test/file", "name": "file", "isdir": false,
                "additional": ["size": 4, "time": ["mtime": 1000]]]]]
        } else if form.contains("method=start") { data = ["taskid": "test-task"] }
        else if form.contains("method=status") {
            Self.lock.withLock { Self.statusReached }?()
            return // Wait for URLSession cancellation; no real server is contacted.
        } else {
            Self.lock.withLock { Self.stops += 1 }
            data = [:]
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: ["success": true, "data": data]))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension SessionRecoveryTests {
    func testCancellingHashRequestStillStopsRemoteWorker() async throws {
        let reached = expectation(description: "Hash worker started")
        HashCleanupProtocol.lock.withLock {
            HashCleanupProtocol.stops = 0
            HashCleanupProtocol.statusReached = { reached.fulfill() }
        }
        defer { HashCleanupProtocol.lock.withLock { HashCleanupProtocol.statusReached = nil } }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [HashCleanupProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(
            localBaseURL: URL(string: "https://127.0.0.1:5001")!, remoteBaseURL: nil,
            sharePath: "/test", account: "test", pinnedCertificateSHA256: "test"),
            password: "fixture", transportConfiguration: transport, localEligibilityOverride: true, writerFence: testFence)
        let value = try await service.itemAtExactPath(relativePath: "file")
        let item = try XCTUnwrap(value)
        let operation = Task { try await service.serverMD5(item: item) }
        await fulfillment(of: [reached], timeout: 3)
        operation.cancel()
        do { _ = try await operation.value; XCTFail("Cancelled hash must not succeed") } catch { }
        for _ in 0..<100 {
            if HashCleanupProtocol.lock.withLock({ HashCleanupProtocol.stops }) > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(HashCleanupProtocol.lock.withLock { HashCleanupProtocol.stops }, 1)
    }
}

extension SessionRecoveryTests {
    func testPooledAuthenticationRetainsTotalDeadline() async throws {
        HashCleanupProtocol.lock.withLock { HashCleanupProtocol.statusReached = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HashCleanupProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://127.0.0.1/entry.cgi")!)
        request.httpBody = Data("method=status".utf8)
        request.httpMethod = "POST"
        request.timeoutInterval = 0.05
        let start = Date()
        do {
            _ = try await SynologyNASService.dataWithDeadline(session: session, request: request)
            XCTFail("A hanging login must reach its deadline")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }
}

private final class PooledDownloadProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var onSlow: (@Sendable () -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var bytes = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }; bytes.append(contentsOf: buffer.prefix(n))
            }
        }
        let auth = request.url!.path.contains("auth.cgi")
        let body = String(decoding: bytes, as: UTF8.self).removingPercentEncoding ?? ""
        if !auth && body.contains("/slow") {
            Self.lock.withLock { Self.onSlow }?()
            return
        }
        let payload = auth ? Data("{\"success\":true,\"data\":{\"sid\":\"fixture\"}}".utf8)
            : Data((body.contains("/first") ? "AAAA" : "BBBB").utf8)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": auth ? "application/json" : "application/octet-stream", "Content-Length": "\(payload.count)"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension SessionRecoveryTests {
    func testPooledDownloadsKeepConcurrentDestinationsSeparate() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PooledDownloadProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(
            localBaseURL: URL(string: "https://127.0.0.1:5001")!, remoteBaseURL: nil,
            sharePath: "/test", account: "test", pinnedCertificateSHA256: "test"),
            password: "fixture", transportConfiguration: config, localEligibilityOverride: true, writerFence: testFence)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("first")
        let second = folder.appendingPathComponent("second")
        func item(_ path: String) -> BinDriveCore.RemoteDriveItem {
            .init(id: path, parentID: "root", name: path, relativePath: path, isFolder: false,
                  isRoot: false, isDeleted: false, size: 4, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        }
        async let a: Void = service.download(item: item("first"), to: first)
        async let b: Void = service.download(item: item("second"), to: second)
        _ = try await (a, b)
        XCTAssertEqual(try Data(contentsOf: first), Data("AAAA".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("BBBB".utf8))
        // Reusing the pool after both completion callbacks must remain usable.
        try await service.download(item: item("first"), to: first)
        XCTAssertEqual(try Data(contentsOf: first), Data("AAAA".utf8))
    }
}


extension SessionRecoveryTests {
    func testCancellingOnePooledDownloadDoesNotCancelOtherFiles() async throws {
        let started = expectation(description: "Slow transfer began")
        PooledDownloadProtocol.lock.withLock { PooledDownloadProtocol.onSlow = { started.fulfill() } }
        defer { PooledDownloadProtocol.lock.withLock { PooledDownloadProtocol.onSlow = nil } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PooledDownloadProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(
            localBaseURL: URL(string: "https://127.0.0.1:5001")!, remoteBaseURL: nil,
            sharePath: "/test", account: "test", pinnedCertificateSHA256: "test"),
            password: "fixture", transportConfiguration: config, localEligibilityOverride: true, writerFence: testFence)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func item(_ path: String) -> RemoteDriveItem {
            .init(id: path, parentID: "root", name: path, relativePath: path, isFolder: false,
                  isRoot: false, isDeleted: false, size: 4, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        }
        let slow = Task { try await service.download(item: item("slow"), to: folder.appendingPathComponent("slow")) }
        await fulfillment(of: [started], timeout: 3)
        let good = Task { try await service.download(item: item("first"), to: folder.appendingPathComponent("first")) }
        slow.cancel()
        do { try await slow.value; XCTFail("Cancelled download must fail") } catch { }
        try await good.value
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("first")), Data("AAAA".utf8))
    }

    /// A session opened on the public path must be retired when the Mac joins
    /// the NAS subnet, and a local session must be retired when it leaves.
    func testRouteFollowsTheActiveSubnet() {
        let local = URL(string: "https://192.168.1.10:5001")!
        let remote = URL(string: "https://127.0.0.1:55446")!
        func needs(_ active: URL?, _ eligible: Bool, remoteOnly: Bool = false) -> Bool {
            SynologyNASService.routeNeedsReauthentication(
                activeEndpoint: active, local: local,
                localIsEligible: eligible, remoteOnly: remoteOnly)
        }

        XCTAssertTrue(needs(remote, true), "回到局域网后应重新走直连")
        XCTAssertFalse(needs(remote, false))
        XCTAssertTrue(needs(local, false), "离开局域网后本地会话应失效")
        XCTAssertFalse(needs(local, true))
        XCTAssertFalse(needs(remote, true, remoteOnly: true), "用户指定公网时不抢回直连")
        XCTAssertFalse(needs(nil, true))
    }
}

private final class StreamRecoveryProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var mode = "absent"
    nonisolated(unsafe) static var uploads = 0
    nonisolated(unsafe) static var trace: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let mode = Self.lock.withLock { Self.mode }
        if request.url!.path.contains("auth.cgi") { reply(["sid": "fixture"]); return }
        if request.value(forHTTPHeaderField: "Content-Type")?.contains("multipart/form-data") == true {
            let n = Self.lock.withLock { Self.uploads += 1; Self.trace.append("upload"); return Self.uploads }
            if mode == "absent", n == 2 { reply([:]); return }
            let error = mode == "trust" ? URLError(.serverCertificateUntrusted) as NSError
                : NSError(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed, userInfo: ["_kCFStreamErrorCodeKey": -9816])
            client?.urlProtocol(self, didFailWithError: error); return
        }
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(contentsOf: buffer.prefix(n)) }
        }
        let form = String(decoding: body, as: UTF8.self)
        if form.contains("SYNO.FileStation.MD5") {
            if form.contains("method=start") { reply(["taskid": "fixture-hash"]) }
            else if form.contains("method=status") { reply(["finished": true, "md5": mode == "committed" ? "098f6bcd4621d373cade4e832627b4f6" : String(repeating: "f", count: 32)]) }
            else { reply([:]) }; return
        }
        let uploads = Self.lock.withLock { Self.uploads }
        if mode == "unknown" {
            Self.lock.withLock { Self.trace.append("unknown") }
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return
        }
        let exists = mode == "occupied" || mode == "committed" || (mode == "absent" && uploads > 1)
        Self.lock.withLock { Self.trace.append(exists ? "occupied" : "absent") }
        let file: [String: Any] = exists ? ["path": "/test/retry.txt", "name": "retry.txt", "isdir": false, "additional": ["size": 4, "time": ["mtime": 1000]]] : ["path": "/test/retry.txt", "code": 408]
        reply(["files": [file]])
    }
    private func reply(_ data: [String: Any]) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: ["success": true, "data": data])); client?.urlProtocolDidFinishLoading(self)
    }
}
extension SessionRecoveryTests {
    private func exerciseStreamingRecovery(_ mode: String, overwrite: Bool = false, allowReconciledReadback: Bool = true) async throws -> (Bool, Int, [String]) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("test".utf8).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        StreamRecoveryProtocol.lock.withLock { StreamRecoveryProtocol.mode = mode; StreamRecoveryProtocol.uploads = 0; StreamRecoveryProtocol.trace = [] }
        let transport = URLSessionConfiguration.ephemeral; transport.protocolClasses = [StreamRecoveryProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(localBaseURL: URL(string: "https://127.0.0.1:5001")!, remoteBaseURL: nil, sharePath: "/test", account: "fixture", pinnedCertificateSHA256: "fixture"), password: "fixture", transportConfiguration: transport, localEligibilityOverride: true, writerFence: testFence, requestGateClosed: { false })
        var succeeded = false
        do { _ = try await service.uploadStreaming(in: nil, name: "retry.txt", contents: file, overwrite: overwrite, allowReconciledReadback: allowReconciledReadback); succeeded = true }
        catch { XCTAssertTrue([NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted].contains((error as NSError).code)) }
        return StreamRecoveryProtocol.lock.withLock { (succeeded, StreamRecoveryProtocol.uploads, StreamRecoveryProtocol.trace) }
    }
    func testStreamingTransportRetriesOnceOnlyAfterSuccessfulExactAbsenceRead() async throws {
        let result = try await exerciseStreamingRecovery("absent"); XCTAssertTrue(result.0); XCTAssertEqual(result.1, 2)
        XCTAssertEqual(Array(result.2.prefix(3)), ["upload", "absent", "upload"])
    }
    func testStreamingTransportDoesNotReplayUnknownOccupiedOverwriteOrTrustFailure() async throws {
        for mode in ["unknown", "occupied", "trust"] { let result = try await exerciseStreamingRecovery(mode); XCTAssertFalse(result.0); XCTAssertEqual(result.1, 1, mode) }
        let result = try await exerciseStreamingRecovery("absent", overwrite: true); XCTAssertFalse(result.0); XCTAssertEqual(result.1, 1)
    }
    func testStreamingLostCommitUsesHashWithoutRepeatingWriteAndSecondFailureIsBounded() async throws {
        let committed = try await exerciseStreamingRecovery("committed"); XCTAssertTrue(committed.0); XCTAssertEqual(committed.1, 1)
        let repeated = try await exerciseStreamingRecovery("repeated"); XCTAssertFalse(repeated.0); XCTAssertEqual(repeated.1, 2)
    }
    func testUnacknowledgedCreateReadbackIsNotReportedAsSuccessfulWrite() async throws {
        let result = try await exerciseStreamingRecovery("committed", allowReconciledReadback: false)
        XCTAssertFalse(result.0)
        XCTAssertEqual(result.1, 1, "An uncertain write must not be repeated")
        XCTAssertEqual(Array(result.2.prefix(2)), ["upload", "occupied"])
    }
    func testUnacknowledgedCreateIsNotRepeatedAfterAnAbsenceRead() async throws {
        let result = try await exerciseStreamingRecovery("absent", allowReconciledReadback: false)
        XCTAssertFalse(result.0)
        XCTAssertEqual(result.1, 1, "The first request may still be completing on the NAS")
        XCTAssertEqual(Array(result.2.prefix(2)), ["upload", "absent"])
    }
    func testCreateRequestOmitsSkipFlagAndRequestsCollisionError() {
        let fields = SynologyNASService.streamingUploadFields(parentPath: "/fixture", sid: "fixture",
            overwrite: false, requireCollisionError: true)
        XCTAssertNil(fields.first { $0.0 == "overwrite" })
        XCTAssertEqual(fields.first { $0.0 == "version" }?.1, "2")
        let overwrite = SynologyNASService.streamingUploadFields(parentPath: "/fixture", sid: "fixture",
            overwrite: true, requireCollisionError: false)
        XCTAssertEqual(overwrite.first { $0.0 == "overwrite" }?.1, "true")
    }
}
