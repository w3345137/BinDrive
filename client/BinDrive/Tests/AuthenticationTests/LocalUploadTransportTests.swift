import XCTest
import Foundation
import BinDriveCore
@testable import BinDriveAuth

private actor OfflineUploadBackend: NASNewFileBackend {
    nonisolated let newFileScopeID = "fixture-nas"
    var lookups = 0
    func itemAtExactPath(relativePath: String) throws -> RemoteDriveItem? {
        lookups += 1; throw URLError(.cannotConnectToHost)
    }
    func serverMD5(item: RemoteDriveItem) throws -> String { throw URLError(.cannotConnectToHost) }
    func uploadNewFile(in parent: RemoteDriveItem?, name: String, contents: URL,
                       progress: (@Sendable (Int64, Int64) -> Void)?) throws -> RemoteDriveItem {
        XCTFail("Offline discovery must never authorize a body write")
        throw URLError(.cannotConnectToHost)
    }
}

private final class DownloadProgressSamples: @unchecked Sendable {
    let lock = NSLock()
    var bytes: [Int64] = []
    func append(_ value: Int64) { lock.withLock { bytes.append(value) } }
    func snapshot() -> [Int64] { lock.withLock { bytes } }
}

final class LocalUploadTransportTests: XCTestCase {
    func testDownloadTaskProgressArrivesBeforeCompletionAndRejectsErrorBody() async throws {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", "-c", """
        from http.server import HTTPServer, BaseHTTPRequestHandler
        import time
        class H(BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def do_GET(self):
                self.send_response(503 if self.path == '/busy' else 200)
                self.send_header('Content-Length', str(1024*1024))
                self.end_headers()
                for i in range(32):
                    self.wfile.write(b'x'*32768); self.wfile.flush(); time.sleep(.025)
        server=HTTPServer(('127.0.0.1',0),H)
        print(server.server_port,flush=True)
        server.serve_forever()
        """]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        let port = try XCTUnwrap(String(data: output.fileHandleForReading.availableData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        for path in ["/ok", "/busy"] {
            let samples = DownloadProgressSamples()
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let (file, response) = try await NASServiceDownloadTask.download(session: session, request: URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!), progress: { count, _ in samples.append(count) })
            defer { try? FileManager.default.removeItem(at: file) }
            XCTAssertEqual(try Data(contentsOf: file).count, 1024*1024)
            let values = samples.snapshot()
            if path == "/ok" {
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
                XCTAssertTrue(values.contains { $0 > 0 && $0 < 1024*1024 }, "real intermediate bytes must arrive before complete body")
                XCTAssertEqual(values.last, 1024*1024)
                XCTAssertEqual(values, values.sorted())
            } else { XCTAssertTrue(values.isEmpty, "503 body is not file progress") }
        }
        let cancellableSession = URLSession(configuration: configuration)
        defer { cancellableSession.invalidateAndCancel() }
        let download = Task {
            try await NASServiceDownloadTask.download(session: cancellableSession,
                request: URLRequest(url: URL(string: "http://127.0.0.1:\(port)/cancel")!), progress: nil)
        }
        try await Task.sleep(for: .milliseconds(100))
        download.cancel()
        do {
            let (file, _) = try await download.value
            try? FileManager.default.removeItem(at: file)
            XCTFail("cancelled task returned a body")
        } catch {
            XCTAssertTrue(error is CancellationError || (error as NSError).code == NSURLErrorCancelled)
        }
    }

    func testOneOutageDoesNotIssueOneNetworkRequestPerFile() async throws {
        let base = OfflineUploadBackend()
        let transport = LocalUploadTransport()
        let backend = LocalUploadGatedBackend(base: base, transport: transport)
        for index in 0..<100 {
            do { _ = try await backend.itemAtExactPath(relativePath: "file-\(index)"); XCTFail("offline") }
            catch { XCTAssertTrue(LocalUploadTransport.isConnectionFailure(error)) }
        }
        let attempts = await base.lookups
        XCTAssertEqual(attempts, 2, "One operation plus one independent read confirm the outage; later files issue no requests")
        let eligible = await transport.mayStartNetworkWork()
        XCTAssertFalse(eligible)
    }

    func testSingleRecoveryProbeBacksOffAndLateCallbacksCannotReopenIt() async throws {
        let transport = LocalUploadTransport()
        let base = Date(timeIntervalSince1970: 100)
        let a = try await transport.begin(now: base)
        let late = try await transport.begin(now: base)
        await transport.failed(a, error: URLError(.networkConnectionLost), now: base)
        await transport.succeeded(late)
        let waiting = await transport.mayStartNetworkWork(now: base.addingTimeInterval(4))
        XCTAssertFalse(waiting)
        let probe = try await transport.begin(now: base.addingTimeInterval(5))
        do { _ = try await transport.begin(now: base.addingTimeInterval(5)); XCTFail("Only one probe") }
        catch { XCTAssertTrue(error is LocalUploadConnectionWait) }
        await transport.failed(probe, error: SynologyNASError.tunnelRestarting, now: base.addingTimeInterval(5))
        let next = await transport.nextRequestDate(now: base.addingTimeInterval(5))
        XCTAssertEqual(next, base.addingTimeInterval(15))
        await transport.authenticatedRecovery()
        await transport.failed(late, error: URLError(.timedOut), now: base.addingTimeInterval(20))
        let recovered = await transport.mayStartNetworkWork(now: base.addingTimeInterval(20))
        XCTAssertTrue(recovered)
    }

    func testItemConflictDoesNotBlockUnrelatedNetworkWork() async throws {
        let transport = LocalUploadTransport()
        let permit = try await transport.begin()
        await transport.failed(permit, error: SynologyNASError.api(414))
        let ready = await transport.mayStartNetworkWork()
        XCTAssertTrue(ready)
        XCTAssertFalse(LocalUploadTransport.isConnectionFailure(CancellationError()))
    }

    func testOfflineDirectoryChildrenAreCapturedBeforeParentNASConfirmation() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let root = temporary.appendingPathComponent("root")
        let folder = root.appendingPathComponent("new-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let captures = temporary.appendingPathComponent("captures")
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        try Data("offline contents".utf8).write(to: folder.appendingPathComponent("child.txt"))
        let store = try await MetadataStore.open(databaseURL: temporary.appendingPathComponent("catalog.sqlite"))
        let rootItem = RemoteDriveItem(id: "nas-root", parentID: nil, name: "root", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([rootItem])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "nas-root")
        let journal = try LocalUploadIntentJournal(databaseURL: temporary.appendingPathComponent("uploads.sqlite"), scopeID: "fixture-nas")
        let key = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        try await journal.recordFileEvents([.init(relativePath: "new-folder", eventID: 1, flags: 0x20000)], rootKey: key, through: 1)
        let offline = OfflineUploadBackend()
        let initial = try await journal.nextFileObservation(rootKey: key)
        let discovery = LocalUploadDiscovery(store: store, journal: journal, scopeID: "fixture-nas", root: root, rootKey: key, captures: captures)
        guard case .directoryQueued = try await discovery.runOne() else { return XCTFail("Parent needs connection") }
        guard case let .captured(intent) = try await discovery.runOne() else { return XCTFail("Child must be captured while NAS is offline") }
        XCTAssertEqual(intent.relativePath, "new-folder/child.txt")
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(intent.snapshotName)), Data("offline contents".utf8))
        let recorded = try await journal.directoryChildrenRecorded(XCTUnwrap(initial), rootKey: key)
        let lookups = await offline.lookups
        XCTAssertEqual(lookups, 0, "Directory discovery itself must make no network calls")
        XCTAssertTrue(recorded)
        try await journal.recordFileEvents([.init(relativePath: "new-folder", eventID: 2, flags: 0x20000)], rootKey: key, through: 2)
        let updated = try await journal.nextFileObservation(rootKey: key)
        let stale = try await journal.directoryChildrenRecorded(XCTUnwrap(updated), rootKey: key)
        XCTAssertFalse(stale, "A new directory event must invalidate the scan receipt")
    }

    func testOfflineBootstrapRequiresPriorPairedScopeAndSameCatalogShare() throws {
        let state = try JSONSerialization.data(withJSONObject: ["schema": 1,"build": "608","scope": "fixture","phase": "stopped"])
        func allowed(_ data: Data? = nil, scope: String = "fixture", root: String? = "nas-root", share: String? = "/fixture") -> Bool {
            LocalUploadBootstrapIdentity.permitsOfflineStart(state: data ?? state, scopeID: scope,
                catalogRootID: root, catalogShare: share, configuredShare: "/fixture/")
        }
        XCTAssertTrue(allowed())
        XCTAssertFalse(allowed(scope: "another-account"))
        XCTAssertFalse(allowed(root: nil))
        XCTAssertFalse(allowed(share: "/other-share"))
        XCTAssertFalse(allowed(Data("{}".utf8)))
        XCTAssertFalse(LocalUploadBootstrapIdentity.permitsOfflineStart(state: nil, scopeID: "fixture", catalogRootID: "nas-root", catalogShare: "/fixture", configuredShare: "/fixture"))
    }
}

extension LocalUploadTransportTests {
    private actor LaneProbe {
        var active = 0, maximum = 0, completed = 0
        func enter() { active += 1; maximum = max(maximum,active) }
        func leave() { active -= 1; completed += 1 }
        func result() -> (Int,Int) { (maximum,completed) }
    }
    func testFormalNASRequestLaneBoundsMultiplexedRequestsAndReleasesFailures() async throws {
        let lane = NASServiceRequestLane(), probe = LaneProbe()
        try await withThrowingTaskGroup(of:Int.self) { group in
            for i in 0..<20 {
                group.addTask {
                    try await lane.perform {
                        await probe.enter()
                        try await Task.sleep(for:.milliseconds(1))
                        await probe.leave();return i
                    }
                }
            }
            var result = Set<Int>()
            for try await value in group { result.insert(value) }
            XCTAssertEqual(result.count,20)
        }
        let state = await probe.result()
        XCTAssertEqual(state.0,1);XCTAssertEqual(state.1,20)
        do { let _:Int = try await lane.perform { throw URLError(.networkConnectionLost) };XCTFail() } catch {}
        let next = try await lane.perform { 42 };XCTAssertEqual(next,42)
    }
    func testFormalNASRequestLaneCancellationNeverSendsOrLeaksTheBudget() async throws {
        let lane = NASServiceRequestLane()
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let first = Task {
            try await lane.perform {
                entered.continuation.yield(())
                for await _ in release.stream { break }
                return 1
            }
        }
        var iterator = entered.stream.makeAsyncIterator();_ = await iterator.next()
        let canceled = Task {
            try await lane.perform { XCTFail("canceled request reached the network");return 2 }
        }
        // Leave the first operation suspended while the second enters the lane.
        for _ in 0..<20 { await Task.yield() }
        canceled.cancel()
        do { _ = try await canceled.value;XCTFail() } catch { XCTAssertTrue(error is CancellationError) }
        release.continuation.yield(())
        let result = try await first.value;XCTAssertEqual(result,1)
        let next = try await lane.perform { 3 };XCTAssertEqual(next,3)
    }
}

extension LocalUploadTransportTests {
    func testBulkQueueDoesNotBlockSmallContentAndCancelledWaiterNeverStarts() async throws {
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let first = Task {
            try await NASContentDownloadAdmission.perform(size: 2_000_000) {
                entered.continuation.yield(())
                for await _ in release.stream { break }
                return 1
            }
        }
        var iterator = entered.stream.makeAsyncIterator(); _ = await iterator.next()
        let blocked = Task {
            try await NASContentDownloadAdmission.perform(size: 3_000_000) {
                XCTFail("Second bulk request must not start HTTP while first is streaming")
                return 2
            }
        }
        for _ in 0..<20 { await Task.yield() }
        let small = try await NASContentDownloadAdmission.perform(size: 1_048_576) { 3 }
        XCTAssertEqual(small, 3)
        blocked.cancel()
        do { _ = try await blocked.value; XCTFail("Cancellation lost") } catch is CancellationError {}
        release.continuation.yield(())
        _ = try await first.value
        let next = try await NASContentDownloadAdmission.perform(size: 1_048_577) { 4 }
        XCTAssertEqual(next, 4)
    }

    func testContentAdmissionBoundsBulkAcrossManyClientCallbacks() async throws {
        let probe = LaneProbe()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try await NASContentDownloadAdmission.perform(size: 10_000_000) {
                        await probe.enter()
                        try await Task.sleep(for: .milliseconds(5))
                        await probe.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        let result = await probe.result()
        XCTAssertEqual(result.0, 1)
        XCTAssertEqual(result.1, 12)
    }
}

extension LocalUploadTransportTests {
    func testQueuedContentDoesNotSpendHTTPResourceTimeoutBeforeAdmission() async throws {
        let server = Process(), output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        from http.server import HTTPServer, BaseHTTPRequestHandler
        class H(BaseHTTPRequestHandler):
            def log_message(self,*args): pass
            def do_GET(self):
                self.send_response(200); self.send_header('Content-Length','1'); self.end_headers(); self.wfile.write(b'x')
        s=HTTPServer(('127.0.0.1',0),H)
        print(s.server_port,flush=True)
        s.serve_forever()
        """]
        server.standardOutput = output; server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let port = try XCTUnwrap(String(data: output.fileHandleForReading.availableData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        configuration.timeoutIntervalForResource = 1
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let first = Task {
            try await NASContentDownloadAdmission.perform(size: 2_000_000) {
                entered.continuation.yield(())
                for await _ in release.stream { break }
            }
        }
        var iterator = entered.stream.makeAsyncIterator(); _ = await iterator.next()
        let queued = Task {
            try await NASContentDownloadAdmission.perform(size: 2_000_000) {
                try await NASServiceDownloadTask.download(session: session,
                    request: URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!), progress: nil)
            }
        }
        try await Task.sleep(for: .milliseconds(1500))
        release.continuation.yield(())
        try await first.value
        let (file, _) = try await queued.value
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(try Data(contentsOf: file), Data("x".utf8))
    }
}

extension LocalUploadTransportTests {
    func testBusyBackgroundYieldsSystemJobWithoutSendingHTTPAndCanRetry() async throws {
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let first = Task {
            try await NASContentDownloadAdmission.perform(size: 2_000_000) {
                entered.continuation.yield(())
                for await _ in release.stream { break }
            }
        }
        var iterator = entered.stream.makeAsyncIterator(); _ = await iterator.next()
        do {
            try await NASContentDownloadAdmission.$deferBackgroundWhenBusy.withValue(true) {
                try await NASContentDownloadAdmission.perform(size: 2_000_000) {
                    XCTFail("busy background must not send HTTP")
                }
            }
            XCTFail("must defer without waiting for streaming body")
        } catch is NASBackgroundDownloadDeferred {}
        let small = try await NASContentDownloadAdmission.perform(size: 43) { 43 }
        XCTAssertEqual(small, 43)
        release.continuation.yield(())
        try await first.value
        let retry = try await NASContentDownloadAdmission.$deferBackgroundWhenBusy.withValue(true) {
            try await NASContentDownloadAdmission.perform(size: 2_000_000) { 7 }
        }
        XCTAssertEqual(retry, 7)
    }
}

private actor ChunkFetchTrace {
    var offsets: [Int64] = []
    func add(_ offset: Int64) { offsets.append(offset) }
    func values() -> [Int64] { offsets }
}
extension LocalUploadTransportTests {
    func testVerifiedChunkPrefixResumesAfterInterruptionWithoutPublishingPartialFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = Data(repeating: 73, count: Int(NASChunkDownloadCache.chunkSize * 2 + 17))
        let cache = dir.appendingPathComponent("cache"), destination = dir.appendingPathComponent("result")
        let trace = ChunkFetchTrace()
        do {
            try await NASChunkDownloadCache.download(key: "scope/object/hash", total: Int64(body.count), sha256: NASChunkDownloadCache.digest(body), root: cache, destination: destination, progress: nil) { offset, count in
                await trace.add(offset)
                if offset >= NASChunkDownloadCache.chunkSize * 2 { throw URLError(.networkConnectionLost) }
                return body.subdata(in: Int(offset)..<Int(offset+count))
            }
            XCTFail("interruption expected")
        } catch { XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path)) }
        let resumed = ChunkFetchTrace()
        try await NASChunkDownloadCache.download(key: "scope/object/hash", total: Int64(body.count), sha256: NASChunkDownloadCache.digest(body), root: cache, destination: destination, progress: nil) { offset, count in
            await resumed.add(offset); return body.subdata(in: Int(offset)..<Int(offset+count))
        }
        let offsets = await resumed.values()
        XCTAssertEqual(offsets, [NASChunkDownloadCache.chunkSize * 2])
        XCTAssertEqual(try Data(contentsOf: destination), body)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), [])
        // An occupied destination is never overwritten, even after verification.
        do {
            try await NASChunkDownloadCache.download(key: "scope/object/newhash", total: 3, sha256: NASChunkDownloadCache.digest(Data([1,2,3])), root: cache, destination: destination, progress: nil) { _,_ in Data([1,2,3]) }
            XCTFail("occupied destination")
        } catch { XCTAssertEqual(try Data(contentsOf: destination), body) }
    }
    func testChunkCacheRejectsWrongWholeContentHash() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = dir.appendingPathComponent("output")
        do {
            try await NASChunkDownloadCache.download(key: "wrong", total: 3, sha256: NASChunkDownloadCache.digest(Data([1,2,3])), root: dir.appendingPathComponent("cache"), destination: destination, progress: nil) { _,_ in Data([9,9,9]) }
            XCTFail("must reject wrong content")
        } catch { XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path)) }
    }
}

extension LocalUploadTransportTests {
    func testChunkedBackgroundCannotOccupyAllNativeCallbacksAndForegroundBypassesIt() async throws {
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let first = Task {
            try await NASContentDownloadAdmission.performChunked {
                entered.continuation.yield(())
                for await _ in release.stream { break }
            }
        }
        defer { release.continuation.yield(()) }
        var iterator = entered.stream.makeAsyncIterator(); _ = await iterator.next()
        let foreground = try await NASContentDownloadAdmission.$foreground.withValue(true) {
            try await NASContentDownloadAdmission.performChunked { 43 }
        }
        XCTAssertEqual(foreground, 43)
        let start = Date()
        do {
            try await NASContentDownloadAdmission.performChunked { XCTFail("busy background entered") }
            XCTFail("must yield callback")
        } catch is NASBackgroundDownloadDeferred {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        release.continuation.yield(())
        try await first.value
        let retried = try await NASContentDownloadAdmission.performChunked { 7 }
        XCTAssertEqual(retried, 7)
    }
}
