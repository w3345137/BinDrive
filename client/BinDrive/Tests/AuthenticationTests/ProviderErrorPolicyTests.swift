import XCTest
import FileProvider
import BinDriveCore
import BinDriveSyncKernel
import CryptoKit
import Security
@testable import BinDriveAuth

final class ProviderErrorPolicyTests: XCTestCase {
    struct EpochFixture: Decodable {
        let pairingJSON, identityPKCS12: Data
        let identityPassphrase: String
        let localPort: Int
        let observationPath, expectedSHA256: String?
    }
    func testExplicitConfinedEpochTransport() async throws {
        guard let path = ProcessInfo.processInfo.environment["BINDRIVE_EPOCH_FIXTURE"] else { throw XCTSkip("explicit isolated epoch fixture required") }
        let fixture = try JSONDecoder().decode(EpochFixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let profile = try JSONDecoder().decode(NASServicePairingProfile.self, from: fixture.pairingJSON)
        let material = NASServicePairingMaterial(profile: profile, identityPKCS12: fixture.identityPKCS12, identityPassphrase: fixture.identityPassphrase)
        let identity = try material.identity(expectedScope: profile.scope)
        guard let anchor = SecCertificateCreateWithData(nil, profile.serverCertificate as CFData), let epoch = profile.stateEpoch else { throw NASServiceError.invalidConfiguration }
        let base = URL(string: "https://127.0.0.1:\(fixture.localPort)")!
        func makeClient(_ epoch: String?) throws -> NASServiceClient {
            try NASServiceClient(base: base, identity: identity, anchor: anchor,
                serverDigest: Data(SHA256.hash(data: profile.serverCertificate)), serverName: profile.serverName, stateEpoch: epoch)
        }
        let client = try makeClient(epoch)
        let health = try await client.health(scopeID: profile.scope, clientID: profile.clientID, expectedServiceID: profile.serviceID)
        XCTAssertEqual(health.scope, profile.scope)
        let observation = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: fixture.observationPath ?? "file.txt")
        let expected = fixture.expectedSHA256 ?? SHA256.hash(data: Data("bounded-service-test".utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(observation.sha256, expected)
        let wrong = String(repeating: epoch == String(repeating: "f", count: 64) ? "a" : "f", count: 64)
        do {
            _ = try await makeClient(wrong).health(scopeID: profile.scope, clientID: profile.clientID, expectedServiceID: profile.serviceID)
            XCTFail("changed state epoch was accepted")
        } catch { XCTAssertEqual(error as? NASServiceError, .scope) }
        do {
            _ = try await makeClient(nil).health(scopeID: profile.scope, clientID: profile.clientID, expectedServiceID: profile.serviceID)
            XCTFail("missing state epoch was accepted")
        } catch { XCTAssertEqual(error as? NASServiceError, .conflict) }
    }
    func testStateEpochIsBoundToRequestsAndEveryResponse() throws {
        let epoch = String(repeating: "a", count: 64)
        XCTAssertTrue(NASServiceEpochBinding.valid(nil))
        XCTAssertTrue(NASServiceEpochBinding.valid(epoch))
        for invalid in ["", String(repeating: "A", count: 64), String(repeating: "g", count: 64), String(repeating: "a", count: 63)] {
            XCTAssertFalse(NASServiceEpochBinding.valid(invalid))
        }
        let url = URL(string: "https://127.0.0.1:9443/v2/apply")!
        let request = NASServiceEpochBinding.request(URLRequest(url: url), epoch: epoch)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Bindrive-Epoch"), epoch)
        let matching = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["X-Bindrive-Epoch": epoch])!
        let missing = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:])!
        let different = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["X-Bindrive-Epoch": String(repeating: "b", count: 64)])!
        XCTAssertNoThrow(try NASServiceEpochBinding.validate(matching, epoch: epoch))
        for response in [missing, different] {
            XCTAssertThrowsError(try NASServiceEpochBinding.validate(response, epoch: epoch)) { XCTAssertEqual($0 as? NASServiceError, .scope) }
        }
        XCTAssertNoThrow(try NASServiceEpochBinding.validate(missing, epoch: nil))
        let mapped = NASProviderErrorPolicy.map(NASServiceError.scope) as NSError
        XCTAssertEqual(mapped.code, NSFileProviderError.cannotSynchronize.rawValue)
        XCTAssertTrue(mapped.localizedDescription.contains("身份已变化"))
    }
    struct LANFixture: Decodable {
        let scope, clientID, serviceID, host, expiresAt, clientCertificateSHA256, identityPassphrase: String
        let port: Int
        let serverCertificate, wrongServerCertificate, identityPKCS12, pairingJSON: Data
        let rootEntry, observationPath, expectedSHA256: String?
    }
    /// Opt-in only against a deliberately provisioned, write-disabled fixture.
    func testExplicitPairedLANReadAndWrongPinRejection() async throws {
        guard let path=ProcessInfo.processInfo.environment["BINDRIVE_LAN_FIXTURE"] else { throw XCTSkip("explicit isolated fixture required") }
        let data=try Data(contentsOf:URL(fileURLWithPath:path))
        guard data.count < 128_000 else { throw NASServiceError.invalidConfiguration }
        let f=try JSONDecoder().decode(LANFixture.self,from:data)
        func profile(_ certificate:Data,transport:String?)->NASServicePairingProfile {
            .init(schema:1,scope:f.scope,clientID:f.clientID,serviceID:f.serviceID,host:f.host,serverName:f.host,port:f.port,
                  serverCertificate:certificate,clientCertificateSHA256:f.clientCertificateSHA256,expiresAt:f.expiresAt,transport:transport)
        }
        let paired=try JSONDecoder().decode(NASServicePairingProfile.self,from:f.pairingJSON)
        XCTAssertEqual(paired,profile(f.serverCertificate,transport:"lan"))
        let material=NASServicePairingMaterial(profile:paired,identityPKCS12:f.identityPKCS12,identityPassphrase:f.identityPassphrase)
        let client=try material.routedClient(runtime:nil,expectedScope:f.scope)
        let health=try await client.health(scopeID:f.scope,clientID:f.clientID,expectedServiceID:f.serviceID)
        XCTAssertFalse(health.writeEnabled)
        let page=try await client.inventoryDirectory(scope:f.scope,client:f.clientID,path:"",snapshot:"",offset:0,limit:64)
        XCTAssertTrue(page.entries.contains(where:{$0.name == (f.rootEntry ?? "synthetic.txt")}))
        let observation=try await client.observeObject(scope:f.scope,client:f.clientID,path:f.observationPath ?? "synthetic.txt")
        let expected=f.expectedSHA256 ?? SHA256.hash(data:Data("bindrive-lan-synthetic".utf8)).map{String(format:"%02x",$0)}.joined()
        XCTAssertEqual(observation.sha256,expected)
        let wrong=NASServicePairingMaterial(profile:profile(f.wrongServerCertificate,transport:"lan"),identityPKCS12:f.identityPKCS12,identityPassphrase:f.identityPassphrase)
        do { _ = try await wrong.routedClient(runtime:nil,expectedScope:f.scope).health(scopeID:f.scope,clientID:f.clientID,expectedServiceID:f.serviceID);XCTFail("wrong server pin accepted") }
        catch { }
        let legacy=NASServicePairingMaterial(profile:profile(f.serverCertificate,transport:nil),identityPKCS12:f.identityPKCS12,identityPassphrase:f.identityPassphrase)
        XCTAssertThrowsError(try legacy.routedClient(runtime:nil,expectedScope:f.scope)) { XCTAssertEqual($0 as? NASServiceError,.retry) }
    }
    func testReadFailureRemainsAnErrorDuringCreation() {
        let original = NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                               userInfo: [NSLocalizedDescriptionKey: "source unavailable"])
        let mapped = NASProviderErrorPolicy.map(original) as NSError
        XCTAssertEqual(mapped.domain, NSCocoaErrorDomain)
        XCTAssertEqual(mapped.code, NSFileReadUnknownError)
        XCTAssertNotEqual(mapped.code, NSUserCancelledError)
    }
    func testMissingCatalogRowDuringRebuildIsNotADeletion() {
        let rebuilding = NASProviderErrorPolicy.missingCatalogItem(rebuildActive: true) as NSError
        XCTAssertEqual(rebuilding.domain, NSCocoaErrorDomain)
        XCTAssertNotEqual(rebuilding.code, NSUserCancelledError)
        let deleted = NASProviderErrorPolicy.missingCatalogItem(rebuildActive: true, hasVerifiedTombstone: true) as NSError
        XCTAssertEqual(deleted.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(deleted.code, NSFileProviderError.noSuchItem.rawValue)
        let ordinary = NASProviderErrorPolicy.missingCatalogItem(rebuildActive: false) as NSError
        XCTAssertEqual(ordinary.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(ordinary.code, NSFileProviderError.noSuchItem.rawValue)
    }
    func testKernelTransportWaitsRetryButQuarantineAndConflictsRemainHeld() {
        for error: Error in [NASServiceError.pending, KernelError.busy, KernelError.notReady, SyncWriterFenceError.busy] {
            let mapped = NASProviderErrorPolicy.map(error) as NSError
            XCTAssertEqual(mapped.domain, NSCocoaErrorDomain)
            XCTAssertEqual(mapped.code, NSFileWriteUnknownError)
        }
        XCTAssertEqual((NASProviderErrorPolicy.map(NASServiceError.retry) as NSError).code, NSFileProviderError.serverUnreachable.rawValue)
        XCTAssertEqual((NASProviderErrorPolicy.map(NASServiceError.unauthorized) as NSError).code, NSFileProviderError.notAuthenticated.rawValue)
        for error: Error in [KernelError.inFlight, KernelError.conflict, KernelError.schemaMismatch, SyncWriterFenceError.wrongOwner,
                             NASServiceError.review, NASServiceError.conflict, NASServiceError.invalidReceipt] {
            XCTAssertEqual((NASProviderErrorPolicy.map(error) as NSError).code, NSFileProviderError.cannotSynchronize.rawValue)
        }
    }
    func testMissingStartupRuntimeIsRetryableRatherThanWrongOwner() {
        XCTAssertThrowsError(try NASKernelSession.requireStartupRuntime(nil)) { error in
            XCTAssertEqual(error as? NASServiceError, .retry)
            let mapped = NASProviderErrorPolicy.map(error) as NSError
            XCTAssertEqual(mapped.domain, NSFileProviderErrorDomain)
            XCTAssertEqual(mapped.code, NSFileProviderError.serverUnreachable.rawValue)
        }
    }
    func testExplicitDirectRouteRequiresExactPrivateIPv4Identity() throws {
        for host in ["10.0.0.1", "100.64.1.1", "100.127.255.254", "172.16.1.9", "172.31.200.2", "192.168.1.10"] {
            let url = try NASServiceDirectRoute.endpoint(host:host,serverName:host,port:9443)
            XCTAssertEqual(url.scheme,"https");XCTAssertEqual(url.host,host);XCTAssertEqual(url.port,9443)
        }
        for host in ["127.0.0.1","169.254.1.1","100.63.1.1","100.128.1.1","172.15.1.2","172.32.1.2","8.8.8.8",
                     "192.168.1.0","192.168.1.255","192.168.01.2","192.168.1.2:9443","nas.local","::1","192.168.1.2\0evil"] {
            XCTAssertThrowsError(try NASServiceDirectRoute.endpoint(host:host,serverName:host,port:9443),host)
        }
        XCTAssertThrowsError(try NASServiceDirectRoute.endpoint(host:"192.168.1.10",serverName:"192.168.1.11",port:9443))
        XCTAssertThrowsError(try NASServiceDirectRoute.endpoint(host:"192.168.1.10",serverName:"192.168.1.10",port:0))
    }
    func testOldPairingWithoutTransportStillDecodesAsTunnel() throws {
        let old:[String:Any] = ["schema":1,"scope":"scope","clientID":"client","serviceID":"service","host":"100.1.2.3",
            "serverName":"100.1.2.3","port":9443,"serverCertificate":"","clientCertificateSHA256":String(repeating:"a",count:64),"expiresAt":"2099-01-01T00:00:00Z"]
        let profile=try JSONDecoder().decode(NASServicePairingProfile.self,from:JSONSerialization.data(withJSONObject:old))
        XCTAssertNil(profile.transport)
    }
    func testRelayNotReadyRetriesButChangedTargetAndNonLoopbackStayRejected() throws {
        func runtime(status: String, path: String, updated: Date = Date()) throws -> BinDriveTunnelRuntime {
            let format = ISO8601DateFormatter()
            let fields: [String: Any] = ["schema": 4, "status": status, "target": "100.1.2.3:5001",
                "updated_at": format.string(from: updated), "path_checked_at": format.string(from: Date()), "data_path": path]
            return try JSONDecoder().decode(BinDriveTunnelRuntime.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        func assertRetry(_ value: BinDriveTunnelRuntime, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try NASServiceRelayRoute.endpoint(runtime: value, pairedNASHost: "100.1.2.3", servicePort: 9443), file: file, line: line) {
                XCTAssertEqual($0 as? NASServiceError, .retry, file: file, line: line)
            }
        }
        assertRetry(try runtime(status: "starting", path: "direct_ipv4"))
        assertRetry(try runtime(status: "ready", path: "unreachable"))
        assertRetry(try runtime(status: "ready", path: "direct_ipv4", updated: Date().addingTimeInterval(-60)))
        var ready = try runtime(status: "ready", path: "direct_ipv4")
        assertRetry(ready) // The relay listener has not been published yet.
        ready.syncListen = "127.0.0.1:55447"; ready.syncTarget = "100.1.2.3:9443"
        XCTAssertEqual(try NASServiceRelayRoute.endpoint(runtime: ready, pairedNASHost: "100.1.2.3", servicePort: 9443).host, "127.0.0.1")
        ready.syncTarget = "100.1.2.4:9443"
        XCTAssertThrowsError(try NASServiceRelayRoute.endpoint(runtime: ready, pairedNASHost: "100.1.2.3", servicePort: 9443)) {
            XCTAssertEqual($0 as? NASServiceError, .invalidConfiguration)
        }
        ready.syncTarget = "100.1.2.3:9443"; ready.syncListen = "192.168.1.2:55447"
        XCTAssertThrowsError(try NASServiceRelayRoute.endpoint(runtime: ready, pairedNASHost: "100.1.2.3", servicePort: 9443)) {
            XCTAssertEqual($0 as? NASServiceError, .invalidConfiguration)
        }
        XCTAssertTrue(NASServiceError.retry.localizedDescription.contains("NAS 链路短暂波动"))
        XCTAssertFalse(NASServiceError.retry.localizedDescription.contains("错误7"))
    }
    func testUnavailableNativeIdentityRetriesButObservedMismatchRemainsConflict() throws {
        for status in ["identityUnassignedOrUnavailable", "identityOrGenerationChanged", "absent", "ancestorPlaceholder"] {
            XCTAssertThrowsError(try KernelNativeIdentityCheck.requireMatch(status: status, actual: nil,
                expected: "parent", mismatch: KernelCatalogError.parentChanged)) {
                XCTAssertEqual($0 as? KernelError, .notReady)
                let mapped = NASProviderErrorPolicy.map($0) as NSError
                XCTAssertEqual(mapped.domain, NSCocoaErrorDomain)
                XCTAssertEqual(mapped.code, NSFileWriteUnknownError)
            }
        }
        XCTAssertNoThrow(try KernelNativeIdentityCheck.requireMatch(status: "nativeIdentityObserved", actual: "parent",
            expected: "parent", mismatch: KernelCatalogError.parentChanged))
        XCTAssertThrowsError(try KernelNativeIdentityCheck.requireMatch(status: "nativeIdentityObserved", actual: "other",
            expected: "parent", mismatch: KernelCatalogError.parentChanged)) { error in
            guard let value = error as? KernelCatalogError, case .parentChanged = value else {
                return XCTFail("observed mismatch must remain held")
            }
            XCTAssertEqual((NASProviderErrorPolicy.map(error) as NSError).code, NSFileProviderError.cannotSynchronize.rawValue)
        }
        XCTAssertThrowsError(try KernelNativeIdentityCheck.requireMatch(status: "nativeIdentityObserved", actual: "other",
            expected: "file", mismatch: KernelError.conflict)) { XCTAssertEqual($0 as? KernelError, .conflict) }
    }
    func testDatabaseContentionRemainsRetryableAndCorruptionDoesNot() {
        for error in [MetadataStoreError.sqlite("database is locked"),
                      .sqlite("database table is locked"), .sqlite("database schema is locked"), .operationBusy] {
            let mapped = NASProviderErrorPolicy.map(error) as NSError
            XCTAssertEqual(mapped.domain, NSCocoaErrorDomain)
            XCTAssertEqual(mapped.code, NSFileWriteUnknownError)
            XCTAssertEqual(mapped.localizedDescription, error.localizedDescription)
        }
        let corrupt = NASProviderErrorPolicy.map(MetadataStoreError.sqlite("database disk image is malformed")) as NSError
        XCTAssertEqual(corrupt.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(corrupt.code, NSFileProviderError.cannotSynchronize.rawValue)
    }
    func testMutationVersionConflictIsNotReportedAsMissingDownloadVersion() {
        let mapped = NASProviderErrorPolicy.map(SynologyNASError.versionConflict("private-path")) as NSError
        XCTAssertEqual(mapped.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(mapped.code, NSFileProviderError.cannotSynchronize.rawValue)
    }
    func testTransportTLSResetIsRetryableButTrustFailureIsNot() {
        let reset = NSError(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed,
                            userInfo: ["_kCFStreamErrorCodeKey": -9816])
        XCTAssertEqual((NASProviderErrorPolicy.map(reset) as NSError).code, NSFileProviderError.serverUnreachable.rawValue)
        XCTAssertEqual((NASProviderErrorPolicy.map(URLError(.serverCertificateUntrusted)) as NSError).code, NSFileProviderError.cannotSynchronize.rawValue)
        XCTAssertEqual((NASProviderErrorPolicy.map(URLError(.secureConnectionFailed)) as NSError).code, NSFileProviderError.cannotSynchronize.rawValue)
    }
    func testTunnelRestartIsRetryableRatherThanItemFailure() {
        let mapped = NASProviderErrorPolicy.map(SynologyNASError.tunnelRestarting) as NSError
        XCTAssertEqual(mapped.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(mapped.code, NSFileProviderError.serverUnreachable.rawValue)
    }

    func testItemErrorsDoNotDeclareServerUnreachable() {
        let missing = NASProviderErrorPolicy.map(SynologyNASError.remoteItemMissing) as NSError
        XCTAssertEqual(missing.code, NSFileProviderError.noSuchItem.rawValue)
        XCTAssertEqual(missing.localizedDescription, "NAS 原路径未找到该文件，等待核对")
        for code in [400,403,404,405,407,409,411,412,413,418,419,420] {
            let error = NASProviderErrorPolicy.map(SynologyNASError.api(code)) as NSError
            XCTAssertEqual(error.domain, NSFileProviderErrorDomain)
            XCTAssertEqual(error.code, NSFileProviderError.cannotSynchronize.rawValue)
        }
        XCTAssertEqual((NASProviderErrorPolicy.map(SynologyNASError.api(415)) as NSError).code,
                       NSFileProviderError.insufficientQuota.rawValue)
        XCTAssertEqual((NASProviderErrorPolicy.map(SynologyNASError.api(408)) as NSError).code,
                       NSFileProviderError.noSuchItem.rawValue)
        for code in [1100, 1101, 1201] {
            XCTAssertEqual((NASProviderErrorPolicy.map(SynologyNASError.api(code)) as NSError).code,
                           NSFileProviderError.cannotSynchronize.rawValue)
        }
    }
    func testCancellationAuthenticationAndNetworkRemainDistinct() {
        XCTAssertEqual((NASProviderErrorPolicy.map(CancellationError()) as NSError).code, NSUserCancelledError)
        XCTAssertEqual((NASProviderErrorPolicy.map(URLError(.cancelled)) as NSError).code, NSUserCancelledError)
        XCTAssertEqual((NASProviderErrorPolicy.map(URLError(.timedOut)) as NSError).code, NSFileProviderError.serverUnreachable.rawValue)
        XCTAssertEqual((NASProviderErrorPolicy.map(SynologyNASError.api(106)) as NSError).code, NSFileProviderError.notAuthenticated.rawValue)
    }

    func testMissingParentDoesNotThrottleWholeServerOrReportDeletion() {
        let error = NASProviderErrorPolicy.map(LocalUploadExecutionIssue.remoteParentMissing) as NSError
        XCTAssertEqual(error.domain, NSCocoaErrorDomain)
        XCTAssertEqual(error.code, NSFileWriteUnknownError)
        XCTAssertTrue(error.localizedDescription.contains("父目录"))
    }

    func testPausedSyncUsesRecoverableThrottleWithAccurateMessage() {
        let paused = NSError(
            domain: "com.workbuddy.bindrive.FileProvider",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "同步已暂停，请先在菜单栏继续同步"]
        )
        let mapped = NASProviderErrorPolicy.map(paused) as NSError
        XCTAssertEqual(mapped.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(mapped.code, NSFileProviderError.serverUnreachable.rawValue)
        XCTAssertEqual(mapped.localizedDescription, "同步已暂停，请先在菜单栏继续同步")
    }
}
