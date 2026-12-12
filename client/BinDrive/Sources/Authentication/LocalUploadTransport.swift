import Foundation
import BinDriveCore
import Security
import Darwin
import CryptoKit
#if canImport(BinDriveSyncKernel)
import BinDriveSyncKernel
#endif

public struct LocalUploadConnectionWait: LocalizedError, Sendable {
    public let retryAt: Date
    public var errorDescription: String? { "等待 NAS 连接恢复，文件和上传进度已保留" }
}

/// One transport outage is one backoff, not one failed network attempt per
/// queued file. After backoff only one request probes the connection. Late
/// successes from the previous generation cannot reopen a newer outage.
public actor LocalUploadTransport {
    public struct Permit: Sendable { fileprivate let generation: UInt64 }
    private var generation: UInt64 = 0
    private var failures = 0
    private var retryAt: Date?
    private var probing = false

    public init() {}

    public func mayStartNetworkWork(now: Date = Date()) -> Bool {
        !probing && (retryAt == nil || retryAt! <= now)
    }

    public func nextRequestDate(now: Date = Date()) -> Date? {
        if probing { return now.addingTimeInterval(15) }
        return retryAt
    }

    public func begin(now: Date = Date()) throws -> Permit {
        guard !probing, retryAt == nil || retryAt! <= now else {
            throw LocalUploadConnectionWait(retryAt: probing ? now.addingTimeInterval(15) : retryAt!)
        }
        if retryAt != nil { probing = true }
        return Permit(generation: generation)
    }

    public func succeeded(_ permit: Permit) {
        guard permit.generation == generation else { return }
        retryAt = nil; probing = false; failures = 0
    }

    public func cancelled(_ permit: Permit) {
        guard permit.generation == generation else { return }
        probing = false
    }

    public func failed(_ permit: Permit, error: Error, now: Date = Date()) {
        guard permit.generation == generation else { return }
        guard Self.isConnectionFailure(error) else { succeeded(permit); return }
        failures = min(failures + 1, 5)
        generation &+= 1
        retryAt = now.addingTimeInterval(min(60, 5 * pow(2, Double(failures - 1))))
        probing = false
    }

    /// Called only after an authenticated lookup of this configured NAS share.
    public func authenticatedRecovery() {
        generation &+= 1
        failures = 0; retryAt = nil; probing = false
    }

    public nonisolated static func isConnectionFailure(_ error: Error) -> Bool {
        if error is LocalUploadConnectionWait { return true }
        if let issue = error as? NASServiceError, case .retry = issue { return true }
        if let issue = error as? SynologyNASError {
            switch issue {
            case .tunnelRestarting, .noReachableEndpoint, .missingCredential, .otpRequired: return true
            case let .http(code): return code == 429 || code >= 500
            default: return false
            }
        }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
            NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet,
            NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
            NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
            NSURLErrorServerCertificateNotYetValid].contains(ns.code)
    }
}

struct LocalUploadGatedBackend: NASNewFileBackend {
    let base: any NASNewFileBackend
    let transport: LocalUploadTransport
    var newFileScopeID: String { get async { await base.newFileScopeID } }
    func replaceFileGeneration(of item: RemoteDriveItem, with contents: URL, store: MetadataStore,
                               progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> RemoteDriveItem {
        try await perform { try await base.replaceFileGeneration(of: item, with: contents, store: store, progress: progress) }
    }
    private func perform<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        let permit = try await transport.begin()
        do {
            let result = try await operation()
            await transport.succeeded(permit)
            return result
        } catch {
            let ns = error as NSError
            if error is CancellationError || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) {
                await transport.cancelled(permit)
            } else if ns.domain == NSURLErrorDomain && LocalUploadTransport.isConnectionFailure(error) {
                // One failed body/socket is not proof every file has lost its
                // connection. An independent read may still be healthy. Keep
                // this item's failure while allowing unrelated work through.
                // No mutation is retried by this diagnostic lookup.
                do {
                    try Task.checkCancellation()
                    _ = try await base.itemAtExactPath(relativePath: "")
                    await transport.succeeded(permit)
                } catch {
                    if Task.isCancelled { await transport.cancelled(permit) }
                    else { await transport.failed(permit, error: error) }
                }
            } else { await transport.failed(permit, error: error) }
            throw error
        }
    }
    func itemAtExactPath(relativePath: String) async throws -> RemoteDriveItem? {
        try await perform { try await base.itemAtExactPath(relativePath: relativePath) }
    }
    func serverMD5(item: RemoteDriveItem) async throws -> String {
        try await perform { try await base.serverMD5(item: item) }
    }
    func createNewDirectory(in parent: RemoteDriveItem?, name: String) async throws -> RemoteDriveItem {
        try await perform { try await base.createNewDirectory(in: parent, name: name) }
    }
    func moveDirectory(_ item: RemoteDriveItem, to parent: RemoteDriveItem?, name: String,
                       store: MetadataStore, rootID: String) async throws -> RemoteDriveItem {
        try await perform { try await base.moveDirectory(item, to: parent, name: name, store: store, rootID: rootID) }
    }
    func ensureDirectoryPath(relativePath: String) async throws -> RemoteDriveItem {
        try await perform { try await base.ensureDirectoryPath(relativePath: relativePath) }
    }
    func uploadNewFile(in parent: RemoteDriveItem?, name: String, contents: URL,
                       progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> RemoteDriveItem {
        try await perform { try await base.uploadNewFile(in: parent, name: name, contents: contents, progress: progress) }
    }
}


// Transport only. The caller must durably persist the same complete request and
// protect the immutable upload snapshot before invoking either operation.
struct NASServiceRequest: Codable, Equatable {
    let scope: String
    let client: String
    let operation: String
    let parent: String
    let name: String
    let source_identity: String
    let generation: String
    let content_sha256: String
}
struct NASServiceReceipt: Decodable {
    let operation: String
    let sha256: String
    let size: Int64
}
public enum NASServiceError: Error, Equatable, LocalizedError {
    case invalidConfiguration, unauthorized, scope, pending, unknown, review, conflict, retry, invalidReceipt

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "NAS 同步服务配置无效"
        case .unauthorized: "NAS 同步服务认证失败，请重新配对"
        case .scope: "NAS 同步范围不匹配"
        case .pending: "NAS 正在处理该请求，请稍候"
        case .unknown: "NAS 上未找到对应记录"
        case .review: "文件存在冲突，需人工确认"
        case .conflict: "文件版本已变化，需重新同步"
        case .retry: "NAS 链路短暂波动，请稍后重试"
        case .invalidReceipt: "NAS 同步回执校验失败"
        }
    }
}

enum NASServiceEpochBinding {
    static func valid(_ epoch: String?) -> Bool {
        guard let epoch else { return true }
        return epoch.utf8.count == 64 && epoch.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func request(_ request: URLRequest, epoch: String?) -> URLRequest {
        var result = request
        if let epoch { result.setValue(epoch, forHTTPHeaderField: "X-Bindrive-Epoch") }
        return result
    }
    static func validate(_ response: URLResponse, epoch: String?) throws {
        guard let epoch else { return }
        guard let http = response as? HTTPURLResponse,
              http.value(forHTTPHeaderField: "X-Bindrive-Epoch") == epoch else { throw NASServiceError.scope }
    }
}

final class NASServiceTLSDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let identity: SecIdentity
    private let anchor: SecCertificate
    private let serverDigest: Data
    private let serverName: String
    init(identity: SecIdentity, anchor: SecCertificate, serverDigest: Data, serverName: String) throws {
        guard serverDigest.count == 32, !serverName.isEmpty else { throw NASServiceError.invalidConfiguration }
        self.identity = identity; self.anchor = anchor; self.serverDigest = serverDigest; self.serverName = serverName
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodClientCertificate:
            completionHandler(.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .none))
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust,
                  SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serverName as CFString)) == errSecSuccess,
                  SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
                  SecTrustEvaluateWithError(trust, nil),
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let leaf = chain.first else { completionHandler(.cancelAuthenticationChallenge, nil); return }
            let hash = Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))
            guard hash == serverDigest else { completionHandler(.cancelAuthenticationChallenge, nil); return }
            completionHandler(.useCredential, URLCredential(trust: trust))
        default: completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Observe the real task's byte progress. Async URLSession.download hides the
/// download delegate callbacks on supported macOS versions. The temporary URL
/// from the completion API is valid only until that callback returns, so move
/// it to our own private temporary before resuming the async caller.
final class NASServiceDownloadTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var observation: NSKeyValueObservation?
    private var cancelled = false
    private func install(_ task: URLSessionDownloadTask, observation: NSKeyValueObservation?) {
        let cancel = lock.withLock { self.task = task; self.observation = observation; return cancelled }
        if cancel { task.cancel() }
        task.resume()
    }
    private func cancel() {
        let task = lock.withLock { cancelled = true; return self.task }
        task?.cancel()
    }
    private func finish() {
        lock.withLock { observation = nil; task = nil }
    }
    static func download(session: URLSession, request: URLRequest,
                         progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> (URL, URLResponse) {
        let owner = NASServiceDownloadTask()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: request) { file, response, error in
                    owner.finish()
                    if let error { continuation.resume(throwing: error); return }
                    guard let file, let response else { continuation.resume(throwing: NASServiceError.invalidReceipt); return }
                    let retained = FileManager.default.temporaryDirectory.appendingPathComponent("bindrive-download-" + UUID().uuidString)
                    do {
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                        try FileManager.default.moveItem(at: file, to: retained)
                        continuation.resume(returning: (retained, response))
                    } catch { continuation.resume(throwing: error) }
                }
                let observation = progress.map { callback in
                    task.observe(\.countOfBytesReceived, options: [.new]) { task, _ in
                        guard (task.response as? HTTPURLResponse)?.statusCode == 200 else { return }
                        // Progress units may be percentages; counters are actual bytes.
                        callback(task.countOfBytesReceived, task.countOfBytesExpectedToReceive)
                    }
                }
                owner.install(task, observation: observation)
            }
        } onCancel: { owner.cancel() }
    }
}

private final class NASServiceUploadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var lastUpdate: UInt64 = 0
    private let report: @Sendable (Int64) -> Void

    init(report: @escaping @Sendable (Int64) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        let now = DispatchTime.now().uptimeNanoseconds
        let shouldReport = lock.withLock {
            guard now - lastUpdate >= 500_000_000 || totalBytesSent == totalBytesExpectedToSend else { return false }
            lastUpdate = now
            return true
        }
        if shouldReport { report(totalBytesSent) }
    }
}

/// Distinguish a helper that is still starting or offline from a live relay
/// whose loopback address or paired target is invalid. Neither case may send
/// traffic; only the former should be retried as a transient outage.
enum NASServiceRelayRoute {
    static func endpoint(runtime: BinDriveTunnelRuntime, pairedNASHost: String, servicePort: Int) throws -> URL {
        guard runtime.isReadyForTraffic, let listen = runtime.syncListen, !listen.isEmpty,
              let target = runtime.syncTarget, !target.isEmpty else { throw NASServiceError.retry }
        guard let endpoint = runtime.validatedSyncServiceRouteURL(expectedNASHost: pairedNASHost, port: servicePort) else {
            throw NASServiceError.invalidConfiguration
        }
        return endpoint
    }
}

/// Direct LAN is an explicit per-pairing route, never a fallback inferred from
/// DNS or from reachability. TLS still pins both the paired name and leaf.
enum NASServiceDirectRoute {
    static func endpoint(host: String, serverName: String, port: Int) throws -> URL {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host == serverName, parts.count == 4, (1...65535).contains(port) else { throw NASServiceError.invalidConfiguration }
        let octets = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
                  let value = Int(part), (0...255).contains(value), String(value) == part else { return nil }
            return value
        }
        // The self-hosted tsnet mesh uses the 100.64.0.0/10 CGNAT range. It is
        // a private, authenticated route on this Mac (the same class as RFC1918),
        // so a paired mesh address is a valid direct endpoint.
        let privateIPv4 = octets[0] == 10
            || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
            || (octets[0] == 100 && (64...127).contains(octets[1]))
        guard octets.count == 4, octets[3] != 0, octets[3] != 255, privateIPv4 else {
            throw NASServiceError.invalidConfiguration
        }
        var components = URLComponents(); components.scheme = "https"; components.host = host; components.port = port
        guard let url = components.url, url.host == host else { throw NASServiceError.invalidConfiguration }
        return url
    }
}

public final class NASServiceClient: NASServiceUploadTransport, NASServiceEquivalenceTransport, @unchecked Sendable {
    private let base: URL
    private let stateEpoch: String?
    private let session: URLSession
    private let directorySession: URLSession
    private let inventorySession: URLSession
    private let downloadSession: URLSession
    private let delegate: NASServiceTLSDelegate
    private let metadataRequests = NASServiceRequestLane()
    private let inventoryRequests = NASServiceRequestLane()
    private let bodyRequests = NASServiceRequestLane()
    /// Bind the helper's local relay to the independently paired NAS target.
    /// A reachable TCP socket is not authentication; the TLS delegate still
    /// validates the paired server name, anchor and exact certificate digest.
    public convenience init(tsnetRuntime: BinDriveTunnelRuntime, pairedNASHost: String,
                            servicePort: Int = 9443, identity: SecIdentity,
                            anchor: SecCertificate, serverDigest: Data, serverName: String, stateEpoch: String? = nil) throws {
        let endpoint = try NASServiceRelayRoute.endpoint(runtime: tsnetRuntime, pairedNASHost: pairedNASHost, servicePort: servicePort)
        try self.init(base: endpoint, identity: identity, anchor: anchor, serverDigest: serverDigest, serverName: serverName, stateEpoch: stateEpoch)
    }
    public init(base: URL, identity: SecIdentity, anchor: SecCertificate, serverDigest: Data, serverName: String, stateEpoch: String? = nil) throws {
        guard base.scheme == "https", base.host != nil, base.user == nil, base.password == nil,
              base.query == nil, base.fragment == nil, base.path.isEmpty || base.path == "/",
              NASServiceEpochBinding.valid(stateEpoch) else { throw NASServiceError.invalidConfiguration }
        self.base = base; self.stateEpoch = stateEpoch
        let d = try NASServiceTLSDelegate(identity: identity, anchor: anchor, serverDigest: serverDigest, serverName: serverName)
        delegate = d
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil; configuration.httpCookieStorage = nil
        configuration.httpMaximumConnectionsPerHost = 1
        // This client is for the explicitly configured NAS endpoint/tsnet relay;
        // do not route its private-address TLS and client identity via a
        // system HTTP proxy. Other app networking retains its own policy.
        configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                                                     "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        configuration.timeoutIntervalForRequest = 60; configuration.timeoutIntervalForResource = 1800
        session = URLSession(configuration: configuration, delegate: d, delegateQueue: nil)
        // File Provider controls demand; process-wide content admission below
        // mirrors the NAS small/bulk slots before starting an HTTP request.
        // Uploads and long mutations retain a separate connection pool.
        configuration.httpMaximumConnectionsPerHost = DownloadAdmissionController.maximumConcurrentDownloads
        downloadSession = URLSession(configuration: configuration, delegate: d, delegateQueue: nil)
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        directorySession = URLSession(configuration: configuration, delegate: d, delegateQueue: nil)
        inventorySession = URLSession(configuration: configuration, delegate: d, delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel(); directorySession.invalidateAndCancel(); downloadSession.invalidateAndCancel(); inventorySession.invalidateAndCancel() }
    private func metadataData(for request: URLRequest) async throws -> (Data, URLResponse) {
        let request = NASServiceEpochBinding.request(request, epoch: stateEpoch)
        // Directory scans have their own bounded lane and connection. A scan
        // waiting on the NAS catalog must not head-of-line block health/status.
        let inventory = request.url?.lastPathComponent == "inventory"
        let lane = inventory ? inventoryRequests : metadataRequests
        let pool = inventory ? inventorySession : directorySession
        let result = try await lane.perform { try await pool.data(for: request) }
        try NASServiceEpochBinding.validate(result.1, epoch: stateEpoch); return result
    }
    private func bodyData(for request: URLRequest) async throws -> (Data, URLResponse) {
        let request = NASServiceEpochBinding.request(request, epoch: stateEpoch)
        let result = try await bodyRequests.perform { [self] in try await session.data(for: request) }
        try NASServiceEpochBinding.validate(result.1, epoch: stateEpoch); return result
    }
    private func bodyUpload(for request: URLRequest, fromFile file: URL,
                            progress: (@Sendable (Int64) -> Void)? = nil) async throws -> (Data, URLResponse) {
        let request = NASServiceEpochBinding.request(request, epoch: stateEpoch)
        let observer = progress.map { NASServiceUploadProgress(report: $0) }
        let result = try await bodyRequests.perform { [self] in
            try await session.upload(for: request, fromFile: file, delegate: observer)
        }
        try NASServiceEpochBinding.validate(result.1, epoch: stateEpoch); return result
    }
    private func bodyDownload(for request: URLRequest, progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> (URL, URLResponse) {
        let request = NASServiceEpochBinding.request(request, epoch: stateEpoch)
        let result = try await NASServiceDownloadTask.download(session: downloadSession, request: request, progress: progress)
        do { try NASServiceEpochBinding.validate(result.1, epoch: stateEpoch) }
        catch { try? FileManager.default.removeItem(at: result.0); throw error }
        return result
    }
    public func health(scopeID: String, clientID: String, expectedServiceID: String) async throws -> NASServiceHealth {
        guard [scopeID, clientID, expectedServiceID].allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 && !$0.contains(where: { $0.isNewline || $0 == "\0" }) }) else {
            throw NASServiceError.invalidConfiguration
        }
        var request = URLRequest(url: base.appendingPathComponent("v1/health"))
        request.httpMethod = "GET"
        request.setValue(scopeID, forHTTPHeaderField: "X-Bindrive-Scope")
        request.setValue(clientID, forHTTPHeaderField: "X-Bindrive-Client")
        let (data, response) = try await metadataData(for: request)
        try requireSuccess(data, response)
        let health = try JSONDecoder().decode(NASServiceHealth.self, from: data)
        guard health.protocolVersion == 1, health.scope == scopeID, health.serviceID == expectedServiceID else {
            throw NASServiceError.invalidReceipt
        }
        return health
    }
    private func makeRequest(_ operation: NASServiceRequest, path: String) throws -> URLRequest {
        let metadata = try JSONEncoder().encode(operation).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        guard metadata.utf8.count <= 8192 else { throw NASServiceError.invalidConfiguration }
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"; request.setValue(metadata, forHTTPHeaderField: "X-Bindrive-Request")
        return request
    }
    private func requireSuccess(_ data: Data, _ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw NASServiceError.invalidReceipt }
        if http.statusCode != 200 {
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: String])?["code"]
            switch (http.statusCode, code) {
            case (401, _): throw NASServiceError.unauthorized
            case (403, _): throw NASServiceError.scope
            case (404, _): throw NASServiceError.unknown
            case (_, "pending"): throw NASServiceError.pending
            case (_, "review"): throw NASServiceError.review
            case (503, _): throw NASServiceError.retry
            default: throw NASServiceError.conflict
            }
        }
    }
    private func parse(_ data: Data, _ response: URLResponse, expected: NASServiceRequest) throws -> NASServiceReceipt {
        try requireSuccess(data, response)
        guard data.count <= 4096, let receipt = try? JSONDecoder().decode(NASServiceReceipt.self, from: data),
              receipt.operation == expected.operation, receipt.sha256 == expected.content_sha256, receipt.size >= 0 else {
            throw NASServiceError.invalidReceipt
        }
        return receipt
    }
    func status(_ operation: NASServiceRequest) async throws -> NASServiceReceipt {
        let (data, response) = try await bodyData(for: makeRequest(operation, path: "v1/status"))
        return try parse(data, response, expected: operation)
    }
    func create(_ operation: NASServiceRequest, snapshot: URL) async throws -> NASServiceReceipt {
        guard snapshot.isFileURL else { throw NASServiceError.invalidConfiguration }
        let (data, response) = try await bodyUpload(for: makeRequest(operation, path: "v1/create"), fromFile: snapshot)
        return try parse(data, response, expected: operation)
    }
    // Read-only equality observation, not evidence of a service-owned
    // commit and never authorization to replace this existing object.
    func equivalent(_ operation: NASServiceRequest) async throws -> NASServiceReceipt {
        let (data, response) = try await bodyData(for: makeRequest(operation, path: "v1/equivalent"))
        return try parse(data, response, expected: operation)
    }
}

#if canImport(BinDriveSyncKernel)
extension NASServiceClient: NASFileContentTransport {
    public func downloadFile(_ operation: NASFileRequest, revision: String, to destination: URL) async throws -> NASFileReceipt {
        try await downloadFile(operation, revision: revision, to: destination, progress: nil)
    }
    public func downloadFile(_ operation: NASFileRequest, revision: String, to destination: URL, progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> NASFileReceipt {
        guard destination.isFileURL, revision.utf8.count == 64 else { throw NASServiceError.invalidConfiguration }
        var request = try fileRequest(operation, path: "v1/content")
        request.setValue(revision, forHTTPHeaderField: "X-Bindrive-Revision")
        let (temporary, response) = try await bodyDownload(for: request, progress: progress)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse else { throw NASServiceError.invalidReceipt }
        if http.statusCode != 200 {
            let file = try FileHandle(forReadingFrom: temporary); defer { try? file.close() }
            try requireSuccess(try file.read(upToCount: 4096) ?? Data(), response)
        }
        guard let header = http.value(forHTTPHeaderField: "X-Bindrive-Receipt"), header.utf8.count <= 8192 else { throw NASServiceError.invalidReceipt }
        var encoded = header.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded), data.count <= 4096 else { throw NASServiceError.invalidReceipt }
        let receipt = try JSONDecoder().decode(NASFileReceipt.self, from: data)
        try await LocalFileWork.run { try NASFileContentVerification.verify(temporary, request: operation, receipt: receipt, revision: revision) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        try FileManager.default.moveItem(at: temporary, to: destination)
        return receipt
    }
}

extension NASServiceClient: NASFileTransport {
    private func acquireKernelPermit(_ lease: KernelLease, store: SyncKernelStore) async throws -> SyncWriterPermit {
        do { return try SyncWriterFence.production().acquire(.kernel) }
        catch {
            try? await store.requestFailed(lease)
            throw error
        }
    }
    /// Production entry point retains the common permit across transport AND
    /// durable receipt persistence. Kernel primitives alone do not own a fence.
    public func executeKernelFile(_ lease: KernelLease, store: SyncKernelStore, clientID: String,
                                  remoteParentID: String, captureID: String, protectedBody: URL) async throws {
        let permit = try await acquireKernelPermit(lease, store: store)
        defer { withExtendedLifetime(permit) {} }
        try await NASFileExecution.run(lease, store: store, clientID: clientID, remoteParentID: remoteParentID,
            captureID: captureID, protectedBody: protectedBody, transport: self, checkWriterFence: {})
    }
    public func recoverKernelFile(_ lease: KernelLease, store: SyncKernelStore) async throws {
        let permit = try await acquireKernelPermit(lease, store: store)
        defer { withExtendedLifetime(permit) {} }
        try await NASFileExecution.recover(lease, store: store, transport: self)
    }
    public func createFile(_ operation: NASFileRequest, snapshot: NASFileSnapshot) async throws -> NASFileReceipt {
        guard snapshot.byteCount == operation.byteCount else { throw NASServiceError.invalidConfiguration }
        let (data, response) = try await bodyUpload(for: fileRequest(operation, path: "v1/create"), fromFile: snapshot.url)
        return try fileReceipt(data, response, operation: operation)
    }
    public func fileStatus(_ operation: NASFileRequest) async throws -> NASFileReceipt {
        let (data, response) = try await bodyData(for: fileRequest(operation, path: "v1/status"))
        return try fileReceipt(data, response, operation: operation)
    }
    private func fileRequest(_ operation: NASFileRequest, path: String) throws -> URLRequest {
        let metadata = try operation.wireData().base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        guard metadata.utf8.count <= 8192 else { throw NASServiceError.invalidConfiguration }
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"; request.setValue(metadata, forHTTPHeaderField: "X-Bindrive-Request")
        return request
    }
    private func fileReceipt(_ data: Data, _ response: URLResponse, operation: NASFileRequest) throws -> NASFileReceipt {
        try requireSuccess(data, response)
        guard data.count <= 4096 else { throw NASServiceError.invalidReceipt }
        let receipt = try JSONDecoder().decode(NASFileReceipt.self, from: data)
        try receipt.validate(for: operation)
        return receipt
    }
}

extension NASServiceClient: NASDirectoryTransport {
    public func executeKernelDirectory(_ lease: KernelLease, store: SyncKernelStore, clientID: String, remoteParentID: String) async throws {
        let permit = try await acquireKernelPermit(lease, store: store)
        defer { withExtendedLifetime(permit) {} }
        try await NASDirectoryExecution.run(lease, store: store, clientID: clientID, remoteParentID: remoteParentID,
            transport: self, checkWriterFence: {})
    }
    public func recoverKernelDirectory(_ lease: KernelLease, store: SyncKernelStore) async throws {
        let permit = try await acquireKernelPermit(lease, store: store)
        defer { withExtendedLifetime(permit) {} }
        try await NASDirectoryExecution.recover(lease, store: store, transport: self)
    }
    public func createDirectory(_ operation: NASDirectoryRequest) async throws -> NASDirectoryReceipt {
        try await directoryRequest(operation, path: "v1/directory")
    }
    public func directoryStatus(_ operation: NASDirectoryRequest) async throws -> NASDirectoryReceipt {
        try await directoryRequest(operation, path: "v1/status")
    }
    private func directoryRequest(_ operation: NASDirectoryRequest, path: String) async throws -> NASDirectoryReceipt {
        let metadata = try operation.wireData().base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        guard metadata.utf8.count <= 8192 else { throw NASServiceError.invalidConfiguration }
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"; request.timeoutInterval = 15
        request.setValue(metadata, forHTTPHeaderField: "X-Bindrive-Request")
        let (data, response) = try await metadataData(for: request)
        try requireSuccess(data, response)
        guard data.count <= 4096 else { throw NASServiceError.invalidReceipt }
        let receipt = try JSONDecoder().decode(NASDirectoryReceipt.self, from: data)
        try receipt.validate(for: operation)
        return receipt
    }
}
#endif


extension NASServiceClient {
    private func serviceRequest(_ binding: NASServiceUploadBinding) -> NASServiceRequest {
        NASServiceRequest(scope:binding.scope,client:binding.client,operation:binding.operation,parent:binding.parent,
            name:binding.name,source_identity:binding.sourceIdentity,generation:binding.generation,content_sha256:binding.contentSHA256)
    }
    public func status(_ binding: NASServiceUploadBinding) async throws -> NASServiceTransferReceipt {
        do { let value=try await status(serviceRequest(binding)); return NASServiceTransferReceipt(operation:value.operation,sha256:value.sha256,byteCount:value.size) }
        catch NASServiceError.unknown { throw NASServiceTransferIssue.unknown }
        catch NASServiceError.pending { throw NASServiceTransferIssue.pending }
        catch NASServiceError.review { throw NASServiceTransferIssue.review }
    }
    public func create(_ binding: NASServiceUploadBinding,snapshot:URL) async throws -> NASServiceTransferReceipt {
        do { let value=try await create(serviceRequest(binding),snapshot:snapshot); return NASServiceTransferReceipt(operation:value.operation,sha256:value.sha256,byteCount:value.size) }
        catch NASServiceError.review { throw NASServiceTransferIssue.review }
    }
    public func observeEquivalent(_ binding: NASServiceUploadBinding) async throws -> NASServiceEquivalenceEvidence {
        let value=try await equivalent(serviceRequest(binding))
        return NASServiceEquivalenceEvidence(operation:value.operation,sha256:value.sha256,byteCount:value.size)
    }
}

#if canImport(BinDriveSyncKernel)
private struct NASObjectEnvelope: Encodable {
    let scope, client: String
    var path: String? = nil
    var object: String? = nil
    var revision: String? = nil
    var baseline: NASBaselineImport? = nil
    var mutation: NASObjectMutation? = nil
    var refresh: NASObjectRefresh? = nil
    var feed: ObjectFeedRequest? = nil
    var after: Int64? = nil
    var snapshot: String? = nil
    var offset: Int? = nil
    var limit: Int? = nil
    enum CodingKeys: String, CodingKey { case scope, client, path, object, revision, baseline = "import", mutation, snapshot, offset, limit, refresh, after, feed }
}
extension NASServiceClient: ObjectFeedTransport, NASObjectTransport, NASObjectContentTransport, NASDirectoryInventoryTransport, NASObjectRefreshTransport, NASDirectoryDiscoveryTransport {
    public func feedHead(scope: String, client: String) async throws -> ObjectFeedPage {
        try await fetchFeed(.init(scope: scope, client: client), path: "v2/object-feed/head")
    }
    public func feedPage(scope: String, client: String, request: ObjectFeedRequest, snapshot: Bool) async throws -> ObjectFeedPage {
        try await fetchFeed(.init(scope: scope, client: client, feed: request), path: snapshot ? "v2/object-feed/snapshot" : "v2/object-feed/delta")
    }
    private func fetchFeed(_ envelope: NASObjectEnvelope, path: String) async throws -> ObjectFeedPage {
        let request = try objectRequest(envelope, path: path)
        let (data, response) = try await metadataData(for: request)
        try requireSuccess(data, response)
        guard data.count <= 8 * 1_048_576 else { throw NASServiceError.invalidReceipt }
        return try JSONDecoder().decode(ObjectFeedPage.self, from: data)
    }
    public func objectRecord(scope: String, client: String, objectID: String) async throws -> NASObjectRecord {
        let request = try objectRequest(.init(scope: scope, client: client, object: objectID), path: "v2/object")
        let (data, response) = try await metadataData(for: request); try requireSuccess(data, response)
        guard data.count <= 16_384 else { throw NASServiceError.invalidReceipt }
        let record = try JSONDecoder().decode(NASObjectRecord.self, from: data)
        try record.validateReference(scope: scope, client: client, objectID: objectID)
        return record
    }
    private func objectRequest(_ envelope: NASObjectEnvelope, path: String) throws -> URLRequest {
        let bytes = try JSONEncoder().encode(envelope)
        let header = bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        guard header.utf8.count <= 8192 else { throw NASServiceError.invalidConfiguration }
        var request = URLRequest(url: base.appendingPathComponent(path)); request.httpMethod = "POST"
        request.setValue(header, forHTTPHeaderField: "X-Bindrive-Request"); return request
    }
    public func downloadObject(_ expected: NASObjectRecord, scope: String, client: String, to destination: URL) async throws -> NASObjectRecord {
        try await downloadObject(expected, scope: scope, client: client, to: destination, progress: nil)
    }
    public func downloadObject(_ expected: NASObjectRecord, scope: String, client: String, to destination: URL, progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> NASObjectRecord {
        guard destination.isFileURL, expected.client == client, !expected.deleted, expected.observation.kind == "file" else { throw NASServiceError.invalidConfiguration }
        if expected.observation.size > 0 {
            let cache = try BinDrivePaths.localUploadDirectoryURL().deletingLastPathComponent().appendingPathComponent("VerifiedDownloadPrefixes", isDirectory: true)
            let key = [scope, client, expected.id, expected.observation.sha256, String(expected.observation.size)].joined(separator: "\u{0}")
            let foreground = NASContentDownloadAdmission.foreground
            try await NASContentDownloadAdmission.performChunked {
            try await NASChunkDownloadCache.download(key: key, total: expected.observation.size, sha256: expected.observation.sha256,
                root: cache, destination: destination, progress: progress) { [self] offset, count in
                var request = try objectRequest(.init(scope: scope, client: client, object: expected.id, revision: expected.revision), path: "v2/content")
                request.setValue("bytes=\(offset)-\(offset+count-1)", forHTTPHeaderField: "Range")
                request.setValue(foreground ? "foreground" : "background", forHTTPHeaderField: "X-Bindrive-Priority")
                var waits = 0
                while true {
                    try Task.checkCancellation()
                    let (temporary, response) = try await bodyDownload(for: request, progress: { bytes, _ in
                        progress?(offset + min(max(0, bytes), count), expected.observation.size)
                    })
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    guard let http = response as? HTTPURLResponse else { throw NASServiceError.invalidReceipt }
                    if http.statusCode == 503 && waits < 120 {
                        waits += 1
                        let seconds = min(5, max(1, Int(http.value(forHTTPHeaderField: "Retry-After") ?? "1") ?? 1))
                        try await Task.sleep(for: .seconds(seconds)); continue
                    }
                    guard http.statusCode == 206,
                          http.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(offset+count-1)/\(expected.observation.size)",
                          let header = http.value(forHTTPHeaderField: "X-Bindrive-Object"), header.utf8.count <= 16384 else {
                        if http.statusCode != 206 {
                            let errorFile = try FileHandle(forReadingFrom: temporary)
                            defer { try? errorFile.close() }
                            try requireSuccess(try errorFile.read(upToCount: 4096) ?? Data(), response)
                            throw NASServiceError.invalidReceipt
                        }
                        throw NASServiceError.invalidReceipt
                    }
                    var encoded = header.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                    encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
                    guard let data = Data(base64Encoded: encoded), data.count <= 8192,
                          try JSONDecoder().decode(NASObjectRecord.self, from: data) == expected else { throw NASServiceError.invalidReceipt }
                    let values = try temporary.resourceValues(forKeys: [.fileSizeKey])
                    guard values.fileSize == Int(count) else { throw NASServiceError.invalidReceipt }
                    let bytes = try Data(contentsOf: temporary)
                    guard NASChunkDownloadCache.digest(bytes) == http.value(forHTTPHeaderField: "X-Bindrive-Chunk-SHA256") else { throw NASServiceError.invalidReceipt }
                    return bytes
                }
            }
            }
            return expected
        }
        let request = try objectRequest(.init(scope: scope, client: client, object: expected.id, revision: expected.revision), path: "v2/content")
        // Match the NAS's actual content lanes before creating an HTTP task.
        // Use the authenticated version's size, not Finder's possibly stale size.
        let (temporary, response) = try await NASContentDownloadAdmission.perform(size: expected.observation.size) { [self] in
            try await bodyDownload(for: request, progress: progress)
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse else { throw NASServiceError.invalidReceipt }
        if http.statusCode != 200 {
            let file = try FileHandle(forReadingFrom: temporary); defer { try? file.close() }
            try requireSuccess(try file.read(upToCount: 4096) ?? Data(), response)
        }
        guard let header = http.value(forHTTPHeaderField: "X-Bindrive-Object"), header.utf8.count <= 16384 else { throw NASServiceError.invalidReceipt }
        var encoded = header.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded), data.count <= 8192 else { throw NASServiceError.invalidReceipt }
        let record = try JSONDecoder().decode(NASObjectRecord.self, from: data)
        guard record == expected else { throw NASServiceError.invalidReceipt }
        try await LocalFileWork.run { try NASFileContentVerification.verifyBytes(temporary, sha256: record.observation.sha256, byteCount: record.observation.size) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        try FileManager.default.moveItem(at: temporary, to: destination)
        return record
    }
    public func refreshObject(_ operation: NASObjectRefresh) async throws -> NASObjectRefreshReceipt {
        _ = try operation.wireData()
        let request = try objectRequest(.init(scope: operation.scope, client: operation.client, refresh: operation), path: "v2/refresh")
        let (data, response) = try await bodyData(for: request); try requireSuccess(data, response)
        guard data.count <= 32 * 1_048_576 else { throw NASServiceError.invalidReceipt }
        let receipt = try JSONDecoder().decode(NASObjectRefreshReceipt.self, from: data)
        guard receipt.request == operation else { throw NASServiceError.invalidReceipt }
        try receipt.validate(); return receipt
    }
    public func objectChanges(scope: String, client: String, after: Int64, limit: Int) async throws -> NASObjectChangePage {
        let request = try objectRequest(.init(scope: scope, client: client, after: after, limit: limit), path: "v2/changes")
        let (data, response) = try await metadataData(for: request); try requireSuccess(data, response)
        guard data.count <= 32 * 1_048_576 else { throw NASServiceError.invalidReceipt }
        let page = try JSONDecoder().decode(NASObjectChangePage.self, from: data)
        try page.validate(scope: scope, client: client, after: after, limit: limit); return page
    }
    public func discoveryChanges(scope: String, client: String, after: Int64, limit: Int) async throws -> NASDirectoryDiscoveryPage {
        guard after >= 0, (1...512).contains(limit) else { throw NASServiceError.invalidConfiguration }
        let request = try objectRequest(.init(scope: scope, client: client, after: after, limit: limit), path: "v2/discovery-changes")
        let (data, response) = try await metadataData(for: request); try requireSuccess(data, response)
        guard data.count <= 8 * 1_048_576 else { throw NASServiceError.invalidReceipt }
        let page = try JSONDecoder().decode(NASDirectoryDiscoveryPage.self, from: data)
        try page.validate(after: after, limit: limit); return page
    }
    public func observeObject(scope: String, client: String, path: String) async throws -> NASObjectObservation {
        // This observation includes a full file hash, not just directory
        // metadata. It belongs to the bounded content transport lifetime.
        var request = try objectRequest(.init(scope: scope, client: client, path: path), path: "v2/observe")
        request.timeoutInterval = 1800
        let (data, response) = try await bodyData(for: request); try requireSuccess(data, response)
        guard data.count <= 8192 else { throw NASServiceError.invalidReceipt }
        let observation = try JSONDecoder().decode(NASObjectObservation.self, from: data)
        guard observation.path == path else { throw NASServiceError.invalidReceipt }; return observation
    }
    public func inventoryDirectory(scope: String, client: String, path: String, snapshot: String, offset: Int, limit: Int) async throws -> NASDirectoryInventoryPage {
        let request = try objectRequest(.init(scope: scope, client: client, path: path, snapshot: snapshot, offset: offset, limit: limit), path: "v2/inventory")
        let (data, response) = try await metadataData(for: request); try requireSuccess(data, response)
        guard data.count <= 1_048_576 else { throw NASServiceError.invalidReceipt }
        let page = try JSONDecoder().decode(NASDirectoryInventoryPage.self, from: data)
        try page.validate(path: path, snapshot: snapshot, offset: offset, limit: limit)
        return page
    }
    public func importBaseline(_ operation: NASBaselineImport) async throws -> NASBaselineReceipt {
        _ = try operation.wireData()
        // Import rehashes the NAS body. A metadata deadline can cancel it
        // repeatedly before completion, despite a healthy connection.
        var request = try objectRequest(.init(scope: operation.scope, client: operation.client, baseline: operation), path: "v2/import")
        request.timeoutInterval = 1800
        let (data, response) = try await bodyData(for: request); try requireSuccess(data, response)
        guard data.count <= 8192 else { throw NASServiceError.invalidReceipt }
        let receipt = try JSONDecoder().decode(NASBaselineReceipt.self, from: data); try receipt.validate(for: operation); return receipt
    }
    public func observeBaselineBatch(scope: String, client: String, requests: [NASBaselineObservationRequest]) async throws -> [NASBaselineObservationResult] {
        let results: [NASBaselineObservationResult] = try await baselineBatch(scope: scope, client: client, path: "observe", entries: requests)
        for (result, request) in zip(results, requests) { try result.validate(for: request, scope: scope, client: client) }
        return results
    }
    public func importBaselineBatch(scope: String, client: String, submissions: [NASBaselineSubmission]) async throws -> [NASBaselineBatchResult] {
        let results: [NASBaselineBatchResult] = try await baselineBatch(scope: scope, client: client, path: "import", entries: submissions)
        for (result, submission) in zip(results, submissions) { try result.validate(for: submission) }
        return results
    }
    private func baselineBatch<Entry: Encodable, Result: Decodable>(scope: String, client: String, path: String,
                                                                  entries: [Entry]) async throws -> [Result] {
        guard (1...64).contains(entries.count) else { throw NASServiceError.invalidConfiguration }
        let body = try JSONEncoder().encode(entries)
        guard body.count <= 512 * 1024 else { throw NASServiceError.invalidConfiguration }
        var request = try objectRequest(.init(scope: scope, client: client), path: "v2/baselines/" + path)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        request.timeoutInterval = 1800
        let (data, response) = try await bodyData(for: request)
        try requireSuccess(data, response)
        guard data.count <= 2 * 1024 * 1024 else { throw NASServiceError.invalidReceipt }
        let results = try JSONDecoder().decode([Result].self, from: data)
        guard results.count == entries.count else { throw NASServiceError.invalidReceipt }
        return results
    }
    public func applyObjectMutation(_ operation: NASObjectMutation, snapshot: NASFileSnapshot?) async throws -> NASObjectMutationReceipt {
        try await applyObjectMutation(operation, snapshot: snapshot, progress: nil)
    }
    public func applyObjectMutation(_ operation: NASObjectMutation, snapshot: NASFileSnapshot?,
                                    progress: (@Sendable (Int64) -> Void)?) async throws -> NASObjectMutationReceipt {
        _ = try operation.wireData()
        if let snapshot { guard snapshot.byteCount == operation.size, snapshot.sha256 == operation.sha256 else { throw NASServiceError.invalidConfiguration } }
        var request = try objectRequest(.init(scope: operation.scope, client: operation.client, mutation: operation), path: "v2/apply")
        request.timeoutInterval = 1800
        let result: (Data, URLResponse)
        if let snapshot { result = try await bodyUpload(for: request, fromFile: snapshot.url, progress: progress) }
        else { result = try await bodyData(for: request) }
        try requireSuccess(result.0, result.1)
        guard result.0.count <= 8192 else { throw NASServiceError.invalidReceipt }
        let receipt = try JSONDecoder().decode(NASObjectMutationReceipt.self, from: result.0); try receipt.validate(for: operation); return receipt
    }
    public func objectMutationStatus(_ operation: NASObjectMutation) async throws -> NASObjectMutationStatus {
        _ = try operation.wireData()
        let request = try objectRequest(.init(scope: operation.scope, client: operation.client, mutation: operation), path: "v2/status")
        let (data, response) = try await metadataData(for: request)
        // Only the authenticated, explicit unknown-operation response is an
        // absence witness. A missing route or transport error is not one.
        if let http = response as? HTTPURLResponse, http.statusCode == 404,
           data.count <= 8192,
           let error = try? JSONSerialization.jsonObject(with: data) as? [String:String],
           error["code"] == "unknown" { return .absent }
        try requireSuccess(data, response)
        guard data.count <= 8192 else { throw NASServiceError.invalidReceipt }
        let status = try JSONDecoder().decode(NASObjectMutationStatus.self, from: data)
        guard ["prepared", "committed", "review", "cancelled"].contains(status.state), (status.state == "committed") == (status.receipt != nil) else { throw NASServiceError.invalidReceipt }
        if let receipt = status.receipt { try receipt.validate(for: operation) }; return status
    }
}
#endif


/// A cancellable FIFO lane. This is transport admission, not another sync
/// ledger: it allocates no operation IDs and never decides to resend a write.
actor NASServiceRequestLane {
    private struct Waiter { let id: UUID; let foreground: Bool; let continuation: CheckedContinuation<Void,Error> }
    private var busy = false
    private var waiters: [Waiter] = []
    private func acquire(foreground: Bool) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                if !busy { busy = true; continuation.resume() }
                else { waiters.append(.init(id:id,foreground:foreground,continuation:continuation)) }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at:index).continuation.resume(throwing:CancellationError())
    }
    private func release() {
        if waiters.isEmpty { busy = false }
        else {
            let index = waiters.firstIndex(where: \.foreground) ?? 0
            waiters.remove(at: index).continuation.resume()
        }
    }
    func performIfIdle<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard !busy else { throw NASBackgroundDownloadDeferred() }
        busy = true
        do { let value = try await operation(); release(); return value }
        catch { release(); throw error }
    }
    func perform<Value: Sendable>(foreground: Bool = false, _ operation: @Sendable () async throws -> Value) async throws -> Value {
        try await acquire(foreground: foreground)
        do {
            try Task.checkCancellation()
            let value = try await operation()
            release();return value
        } catch { release();throw error }
    }
}

/// Process-wide: sessions are opened per callback, so per-client gates do not
/// bound concurrency. No HTTP timeout or socket exists while awaiting admission.
public struct NASBackgroundDownloadDeferred: Error, Sendable { public init() {} }

public enum NASContentDownloadAdmission {
    @TaskLocal public static var foreground = false
    @TaskLocal public static var deferBackgroundWhenBusy = false
    private static let small = NASServiceRequestLane()
    private static let bulk = NASServiceRequestLane()
    private static let nativeBackground = NASServiceRequestLane()
    /// File Provider has its own small callback pool. Reserving HTTP slots alone
    /// cannot help a foreground open whose callback has not been delivered yet.
    /// Keep only one long-lived background callback; foreground ranges bypass it.
    static func performChunked<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async throws -> Value {
        if foreground { return try await operation() }
        do { return try await nativeBackground.performIfIdle(operation) }
        catch is NASBackgroundDownloadDeferred {
            // Bound retry churn without retaining a system callback for a body.
            try await Task.sleep(for: .milliseconds(250))
            throw NASBackgroundDownloadDeferred()
        }
    }
    static func perform<Value: Sendable>(size: Int64, _ operation: @Sendable () async throws -> Value) async throws -> Value {
        let lane = size >= 0 && size <= 1_048_576 ? small : bulk
        let started = Date()
        if deferBackgroundWhenBusy && !foreground {
            return try await lane.performIfIdle {
                NSLog("BinDrive content lane admitted background bytes=%lld", size)
                return try await operation()
            }
        }
        return try await lane.perform(foreground: foreground) {
            NSLog("BinDrive content lane admitted bytes=%lld wait=%.3f", size, Date().timeIntervalSince(started))
            return try await operation()
        }
    }
}

/// A private, remote-only cache. A journaled prefix is reused only after every
/// retained chunk is rehashed. The key binds scope/client/object/content digest,
/// not pathname; rename of identical content does not invalidate the bytes.
/// Nothing here edits a visible file, upload capsule, or synchronization ledger.
enum NASChunkDownloadCache {
    static let chunkSize: Int64 = 2 * 1_048_576
    struct Journal: Codable { var key: String; var total: Int64; var hashes: [String] }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func download(key: String, total: Int64, sha256: String, root: URL, destination: URL,
        progress: (@Sendable (Int64, Int64) -> Void)?,
        fetch: @Sendable (Int64, Int64) async throws -> Data) async throws {
        guard total > 0, total <= Int64.max - chunkSize else { throw NASServiceError.invalidConfiguration }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = digest(Data(key.utf8)), directory = root.appendingPathComponent(name, isDirectory: true)
        func lock(_ fd: Int32) async throws {
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK || errno == EINTR else { throw POSIXError(.EIO) }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw NASServiceError.invalidConfiguration }
        // Waiters may have opened a directory that another download just retired.
        // Revalidate its inode while holding the lock before touching any child.
        func acquireDirectory() async throws -> Int32 {
            while true {
                try Task.checkCancellation()
                if mkdir(directory.path, 0o700) != 0 && errno != EEXIST { throw POSIXError(.EIO) }
                let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if fd < 0 && errno == ENOENT { continue }
                guard fd >= 0 else { throw POSIXError(.EIO) }
                do { try await lock(fd) } catch { Darwin.close(fd); throw error }
                var opened = stat(), current = stat()
                if fstat(fd, &opened) == 0, lstat(directory.path, &current) == 0,
                   opened.st_dev == current.st_dev, opened.st_ino == current.st_ino { return fd }
                Darwin.close(fd)
            }
        }
        let directoryFD = try await acquireDirectory()
        defer { Darwin.close(directoryFD) }
        // Also honor the previous build's mutex when adopting an old prefix.
        let legacyFD = Darwin.open(directory.appendingPathComponent("lock").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard legacyFD >= 0 || errno == ENOENT else { throw POSIXError(.EIO) }
        defer { if legacyFD >= 0 { Darwin.close(legacyFD) } }
        if legacyFD >= 0 { try await lock(legacyFD) }
        try Task.checkCancellation()
        let part = directory.appendingPathComponent("body.part"), manifest = directory.appendingPathComponent("prefix.json")
        // A previous exclusive rename may have published the verified body
        // immediately before process exit, leaving only its private journal.
        var bodyInfo = stat()
        if lstat(part.path, &bodyInfo) != 0 && errno == ENOENT {
            if unlink(manifest.path) != 0 && errno != ENOENT { throw POSIXError(.EIO) }
        }
        let fd = Darwin.open(part.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var journal = Journal(key: key, total: total, hashes: [])
        if FileManager.default.fileExists(atPath: manifest.path) {
            let bytes = try Data(contentsOf: manifest)
            guard bytes.count <= 8 * 1_048_576 else { throw NASServiceError.invalidReceipt }
            journal = try JSONDecoder().decode(Journal.self, from: bytes)
            guard journal.key == key, journal.total == total,
                  journal.hashes.count <= Int((total + chunkSize - 1) / chunkSize) else { throw NASServiceError.invalidReceipt }
        }
        var offset: Int64 = 0
        var wholeDigest = SHA256()
        for hash in journal.hashes {
            try Task.checkCancellation()
            let count = min(chunkSize, total - offset)
            guard let bytes = try file.read(upToCount: Int(count)), bytes.count == Int(count), digest(bytes) == hash else {
                throw NASServiceError.invalidReceipt // retain corrupt evidence; never publish it
            }
            wholeDigest.update(data: bytes)
            offset += count
        }
        // Discard only a private unjournaled tail left between body fsync and
        // journal replacement. No verified chunk or user file is truncated.
        try file.truncate(atOffset: UInt64(offset)); try file.seek(toOffset: UInt64(offset))
        if offset > 0 { NSLog("BinDrive verified download prefix reused bytes=%lld", offset) }
        progress?(offset, total)
        var savedCount = journal.hashes.count
        func checkpoint() throws {
            guard savedCount != journal.hashes.count else { return }
            try file.synchronize()
            try JSONEncoder().encode(journal).write(to: manifest, options: .atomic)
            savedCount = journal.hashes.count
        }
        do {
            while offset < total {
                try Task.checkCancellation()
                let count = min(chunkSize, total - offset)
                let bytes = try await fetch(offset, count)
                guard bytes.count == Int(count) else { throw NASServiceError.invalidReceipt }
                try Task.checkCancellation()
                try file.write(contentsOf: bytes)
                wholeDigest.update(data: bytes)
                journal.hashes.append(digest(bytes))
                offset += count
                if journal.hashes.count - savedCount >= 8 { try checkpoint() }
                progress?(offset, total)
            }
        } catch {
            try checkpoint()
            throw error
        }
        try checkpoint()
        guard wholeDigest.finalize().map({ String(format: "%02x", $0) }).joined() == sha256,
              try file.seekToEnd() == UInt64(total) else { throw NASServiceError.invalidReceipt }
        try Task.checkCancellation()
        if renamex_np(part.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            let failure = errno
            guard failure == EXDEV else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure)) }
            try FileManager.default.copyItem(at: part, to: destination)
            try FileManager.default.removeItem(at: part)
        }
        try FileManager.default.removeItem(at: manifest)
        // rmdir only removes an empty cache directory. A legacy lock stays
        // addressable for the full lifetime of clients using the old protocol.
        if legacyFD < 0 { _ = rmdir(directory.path) }

    }
}
