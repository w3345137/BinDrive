import Foundation
import XCTest
import BinDriveCore
@testable import BinDriveAuth

private final class NamespaceProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var paths: Set<String> = []
    nonisolated(unsafe) static var failAPI = ""
    nonisolated(unsafe) static var hashes: [String: String] = [:]
    nonisolated(unsafe) static var itemErrorCode: Int?
    nonisolated(unsafe) static var requestCount = 0
    nonisolated(unsafe) static var retainDeletedPath = false
    nonisolated(unsafe) static var deleteRecursive: String?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.lock.withLock { Self.requestCount += 1 }
        var bytes = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                bytes.append(buffer, count: count)
            }
        }
        let pairs = String(decoding: bytes, as: UTF8.self).split(separator: "&").map { $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false) }
        let form = Dictionary(uniqueKeysWithValues: pairs.filter { $0.count == 2 }.map {
            (String($0[0]).removingPercentEncoding!, String($0[1]).removingPercentEncoding!)
        })
        func array(_ key: String) -> String {
            guard let value = form[key], let list = try? JSONDecoder().decode([String].self, from: Data(value.utf8)) else { return "" }
            return list.first ?? ""
        }
        func file(_ path: String) -> [String: Any] {
            ["path": path, "name": (path as NSString).lastPathComponent, "isdir": Self.hashes[path] == nil,
             "additional": ["size": Self.hashes[path] == nil ? 0 : 4, "time": ["mtime": 1000]]]
        }
        let result: (Bool, [String: Any]) = Self.lock.withLock {
            let api = form["api"] ?? ""
            var data: [String: Any] = [:]
            if api == "SYNO.API.Auth" { data = ["sid": "fixture"] }
            else if api == "SYNO.FileStation.List" {
                if form["method"] == "getinfo" {
                    let path = array("path")
                    if let code = Self.itemErrorCode {
                        data = ["files": [["path": path, "code": code]]]
                    } else {
                        data = ["files": [Self.paths.contains(path) ? file(path) : ["path": path, "code": 408]]]
                    }
                } else {
                    let parent = form["folder_path"] ?? ""
                    let files = Self.paths.filter { ($0 as NSString).deletingLastPathComponent == parent }.map(file)
                    data = ["files": files, "total": files.count]
                }
            } else if api == "SYNO.FileStation.Rename" {
                let from = array("path"), to = (array("path") as NSString).deletingLastPathComponent + "/" + array("name")
                Self.paths.remove(from); Self.paths.insert(to)
                Self.hashes[to] = Self.hashes.removeValue(forKey: from)
                data = ["files": [file(to)]]
            } else if api == "SYNO.FileStation.CopyMove" {
                if form["method"] == "start" {
                    let from = array("path"), to = (form["dest_folder_path"] ?? "") + "/" + (array("path") as NSString).lastPathComponent
                    if Self.paths.contains(to) { return (false, ["success": false, "error": ["code": 1003]]) }
                    Self.paths.remove(from); Self.paths.insert(to)
                    Self.hashes[to] = Self.hashes.removeValue(forKey: from)
                    data = ["taskid": "move"]
                } else { data = ["finished": true] }
            } else if api == "SYNO.FileStation.Delete" {
                let path = array("path")
                Self.deleteRecursive = form["recursive"]
                if !Self.retainDeletedPath {
                    Self.paths.remove(path)
                    Self.hashes.removeValue(forKey: path)
                }
            } else if api == "SYNO.FileStation.CreateFolder" {
                let path = array("folder_path") + "/" + array("name")
                if Self.paths.contains(path) {
                    return (false, ["success": false, "error": ["code": 1100]])
                }
                Self.paths.insert(path)
                data = ["folders": [file(path)]]
            }
            if api == "SYNO.FileStation.MD5" {
                if form["method"] == "start" { data = ["taskid": form["file_path"] ?? ""] }
                else if form["method"] == "status" { data = ["finished": true, "md5": Self.hashes[form["taskid"] ?? ""] ?? ""] }
            }
            let fail = api == Self.failAPI
            if fail { Self.failAPI = "" }
            return (fail, ["success": true, "data": data])
        }
        if result.0 { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
        let data = try! JSONSerialization.data(withJSONObject: result.1)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class NamespaceRecoveryTests: XCTestCase {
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

    func testExactLookupErrorsCannotAcknowledgeDeletion() async throws {
        NamespaceProtocol.lock.withLock {
            NamespaceProtocol.paths = ["/test/keep"]
            NamespaceProtocol.hashes = [:]
            NamespaceProtocol.failAPI = ""
            NamespaceProtocol.itemErrorCode = nil
        }
        defer { NamespaceProtocol.lock.withLock { NamespaceProtocol.itemErrorCode = nil } }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [NamespaceProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(
            localBaseURL: URL(string: "https://127.0.0.1")!, remoteBaseURL: nil,
            sharePath: "/test", account: "fixture", pinnedCertificateSHA256: "fixture"
        ), password: "fixture", transportConfiguration: transport, localEligibilityOverride: true, writerFence: testFence)
        let children = try await service.listChildren(of: nil)
        let item = try XCTUnwrap(children.first)
        for code in [402, 407, 421, 599] {
            NamespaceProtocol.lock.withLock { NamespaceProtocol.itemErrorCode = code }
            do {
                try await service.delete(item: item)
                XCTFail("Lookup error \(code) must not acknowledge a deletion")
            } catch SynologyNASError.api(let actual) {
                XCTAssertEqual(actual, code)
            }
            XCTAssertTrue(NamespaceProtocol.lock.withLock { NamespaceProtocol.paths.contains("/test/keep") })
        }
        NamespaceProtocol.lock.withLock { NamespaceProtocol.itemErrorCode = 408 }
        let absent = try await service.itemAtExactPath(relativePath: "keep")
        XCTAssertNil(absent)
    }

    func testLostRenameResponseRecoversAcrossStoreRestart() async throws { try await recover(failing: "SYNO.FileStation.Rename") }
    func testLostMoveResponseRecoversAcrossStoreRestart() async throws { try await recover(failing: "SYNO.FileStation.CopyMove") }

    func testPausedNamespaceRecoveryDoesNotMutateOrDiscardIntent() async throws {
        let (dir, store, service, source) = try await fileRenameFixture(sourcePresent: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let operation = NASNamespaceOperation(original: source, desiredName: "target.bin",
            desiredParentID: "nas-root", baseVersion: Data())
        try await store.saveNamespaceOperation(operation)
        let pathsBefore = NamespaceProtocol.lock.withLock { NamespaceProtocol.paths }
        do {
            _ = try await service.executeNamespaceOperation(operation, recoveryStore: store,
                rootID: "nas-root", shouldStartOperation: { false })
            XCTFail("Paused recovery must not start")
        } catch NASRecoveryControlError.paused { }
        let saved = try await store.namespaceOperation(itemID: source.id)
        XCTAssertNotNil(saved)
        XCTAssertEqual(NamespaceProtocol.lock.withLock { NamespaceProtocol.paths }, pathsBefore)
    }

    func testOccupiedRenameDestinationRetiresJournalWithoutChangingEitherFile() async throws {
        for prepared in [false, true] {
            let (dir, store, service, source) = try await fileRenameFixture(sourcePresent: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            var op = NASNamespaceOperation(original: source, desiredName: "target.bin", desiredParentID: "nas-root", baseVersion: Data())
            if prepared { op.stepTargetPath = "target.bin"; op.stepParentID = "nas-root" }
            try await store.saveNamespaceOperation(op)
            do { _ = try await service.executeNamespaceOperation(op, recoveryStore: store, rootID: "nas-root"); XCTFail() }
            catch SynologyNASError.api(414) { }
            let pending = try await store.namespaceOperation(itemID: source.id)
            XCTAssertNil(pending)
            let state = NamespaceProtocol.lock.withLock { NamespaceProtocol.hashes }
            XCTAssertEqual(state["/test/source.bin"], "original")
            XCTAssertEqual(state["/test/target.bin"], "other")
        }
    }

    func testAmbiguousLegacyRenameWithoutFingerprintStopsBackgroundReplay() async throws {
        let (dir, store, service, source) = try await fileRenameFixture(sourcePresent: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        var op = NASNamespaceOperation(original: source, desiredName: "target.bin", desiredParentID: "nas-root", baseVersion: Data())
        op.stepTargetPath = "target.bin"; op.stepParentID = "nas-root"
        try await store.saveNamespaceOperation(op)
        do { _ = try await service.executeNamespaceOperation(op, recoveryStore: store, rootID: "nas-root"); XCTFail() }
        catch SynologyNASError.versionConflict { }
        let blocked = try await store.namespaceOperation(itemID: source.id)
        XCTAssertNotNil(blocked?.recoveryBlockedReason)
        let runnable = try await store.pendingNamespaceOperations()
        XCTAssertTrue(runnable.isEmpty)
        XCTAssertEqual(NamespaceProtocol.lock.withLock { NamespaceProtocol.hashes["/test/target.bin"] }, "other")
    }

    func testRecoveredActivityNeedsRemoteContentConfirmationAndNoPendingIntent() async throws {
        let (dir, store, service, source) = try await fileRenameFixture(sourcePresent: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let activity = try await store.startNamespaceActivity(kind: .rename, relativePath: source.relativePath,
            previousPath: source.relativePath, itemID: source.id)
        try await store.failNamespaceActivity(id: activity, error: "owner interrupted")
        let unchanged = try await store.namespaceActivitiesAwaitingConfirmation()
        XCTAssertTrue(unchanged.isEmpty)
        let foundTarget = try await service.itemAtExactPath(relativePath: "target.bin")
        let target = try XCTUnwrap(foundTarget)
        let changed = target.rebased(id: source.id, parentID: source.parentID, fingerprint: "original")
        try await store.applyRemoteMutation(changed, replacing: source)
        try await service.confirmRecoveredNamespaceActivities(store: store)
        let mismatch = try await store.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(mismatch.first?.status, .failed)
        let pending = NASNamespaceOperation(original: changed, desiredName: "next.bin", desiredParentID: "nas-root", baseVersion: Data())
        try await store.saveNamespaceOperation(pending)
        NamespaceProtocol.lock.withLock { NamespaceProtocol.hashes["/test/target.bin"] = "original" }
        try await service.confirmRecoveredNamespaceActivities(store: store)
        let stillPending = try await store.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(stillPending.first?.status, .failed)
        try await store.clearNamespaceOperation(itemID: source.id)
        try await service.confirmRecoveredNamespaceActivities(store: store)
        let confirmed = try await store.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(confirmed.first?.status, .completed)
        XCTAssertEqual(confirmed.first?.relativePath, "target.bin")
        XCTAssertNil(confirmed.first?.errorMessage)
    }

    private func fileRenameFixture(sourcePresent: Bool) async throws -> (URL, MetadataStore, SynologyNASService, RemoteDriveItem) {
        NamespaceProtocol.lock.withLock {
            NamespaceProtocol.paths = ["/test/source.bin", "/test/target.bin"]
            NamespaceProtocol.hashes = ["/test/source.bin": "original", "/test/target.bin": "other"]
            NamespaceProtocol.failAPI = ""; NamespaceProtocol.itemErrorCode = nil
        }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [NamespaceProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(localBaseURL: URL(string: "https://127.0.0.1")!, remoteBaseURL: nil,
            sharePath: "/test", account: "fixture", pinnedCertificateSHA256: "fixture"), password: "fixture", transportConfiguration: transport,
            localEligibilityOverride: true, writerFence: testFence)
        let children = try await service.listChildren(of: nil)
        let source = try XCTUnwrap(children.first { $0.name == "source.bin" })
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging(children)
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "nas-root")
        if !sourcePresent { NamespaceProtocol.lock.withLock { _ = NamespaceProtocol.paths.remove("/test/source.bin") } }
        return (dir, store, service, source)
    }

    func testDeleteAlreadyAbsentAndLostResponseConverge() async throws {
        NamespaceProtocol.lock.withLock {
            NamespaceProtocol.paths = ["/test/gone", "/test/lost"]
            NamespaceProtocol.hashes = [:]
            NamespaceProtocol.failAPI = ""
        }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [NamespaceProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(
            localBaseURL: URL(string: "https://127.0.0.1")!, remoteBaseURL: nil,
            sharePath: "/test", account: "fixture", pinnedCertificateSHA256: "fixture"
        ), password: "fixture", transportConfiguration: transport, localEligibilityOverride: true, writerFence: testFence)
        let children = try await service.listChildren(of: nil)
        let gone = try XCTUnwrap(children.first { $0.name == "gone" })
        let lost = try XCTUnwrap(children.first { $0.name == "lost" })
        NamespaceProtocol.lock.withLock {
            NamespaceProtocol.paths.remove("/test/gone")
            NamespaceProtocol.failAPI = "SYNO.FileStation.Delete"
        }
        try await service.delete(item: gone)
        try await service.delete(item: lost)
        XCTAssertFalse(NamespaceProtocol.lock.withLock { NamespaceProtocol.paths.contains("/test/lost") })
    }

    func testDeleteChangedRemoteVersionPreservesFile() async throws {
        NamespaceProtocol.lock.withLock {
            NamespaceProtocol.paths = ["/test/keep"]
            NamespaceProtocol.hashes = [:]
            NamespaceProtocol.failAPI = ""
        }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [NamespaceProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(
            localBaseURL: URL(string: "https://127.0.0.1")!, remoteBaseURL: nil,
            sharePath: "/test", account: "fixture", pinnedCertificateSHA256: "fixture"
        ), password: "fixture", transportConfiguration: transport, localEligibilityOverride: true, writerFence: testFence)
        let currentChildren = try await service.listChildren(of: nil)
        let current = try XCTUnwrap(currentChildren.first { $0.name == "keep" })
        let stale = RemoteDriveItem(id: current.id, parentID: current.parentID, name: current.name,
            relativePath: current.relativePath, isFolder: true, isRoot: false, isDeleted: false,
            size: 0, modifiedAt: current.modifiedAt, eTag: "older-version", cTag: current.cTag,
            quickXorHash: nil)
        do { try await service.delete(item: stale); XCTFail("Must preserve changed remote item") }
        catch SynologyNASError.versionConflict { }
        XCTAssertTrue(NamespaceProtocol.lock.withLock { NamespaceProtocol.paths.contains("/test/keep") })
    }

    func testDeleteSuccessResponseRequiresConfirmedAbsenceAndHonorsNonRecursiveOption() async throws {
        NamespaceProtocol.lock.withLock {
            NamespaceProtocol.paths = ["/test/keep"]
            NamespaceProtocol.hashes = [:]
            NamespaceProtocol.itemErrorCode = nil
            NamespaceProtocol.failAPI = ""
            NamespaceProtocol.retainDeletedPath = true
            NamespaceProtocol.deleteRecursive = nil
        }
        defer { NamespaceProtocol.lock.withLock { NamespaceProtocol.retainDeletedPath = false } }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [NamespaceProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(
            localBaseURL: URL(string: "https://127.0.0.1")!, remoteBaseURL: nil,
            sharePath: "/test", account: "fixture", pinnedCertificateSHA256: "fixture"
        ), password: "fixture", transportConfiguration: transport, localEligibilityOverride: true, writerFence: testFence)
        let children = try await service.listChildren(of: nil)
        let item = try XCTUnwrap(children.first)
        do {
            try await service.delete(item: item, recursive: false)
            XCTFail("An accepted request is not proof of a completed deletion")
        } catch {
            XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
            XCTAssertEqual((error as NSError).code, NSFileWriteUnknownError)
        }
        XCTAssertTrue(NamespaceProtocol.lock.withLock { NamespaceProtocol.paths.contains("/test/keep") })
        XCTAssertEqual(NamespaceProtocol.lock.withLock { NamespaceProtocol.deleteRecursive }, "false")
        NamespaceProtocol.lock.withLock { NamespaceProtocol.retainDeletedPath = false }
        try await service.delete(item: item, recursive: false)
        XCTAssertFalse(NamespaceProtocol.lock.withLock { NamespaceProtocol.paths.contains("/test/keep") })
    }

    func testCreateFolderAlreadyOnNASReportsCollision() async throws {
        NamespaceProtocol.lock.withLock {
            NamespaceProtocol.paths = ["/test/existing"]
            NamespaceProtocol.hashes = [:]
            NamespaceProtocol.failAPI = ""
        }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [NamespaceProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(
            localBaseURL: URL(string: "https://127.0.0.1")!, remoteBaseURL: nil,
            sharePath: "/test", account: "fixture", pinnedCertificateSHA256: "fixture"
        ), password: "fixture", transportConfiguration: transport, localEligibilityOverride: true, writerFence: testFence)
        do { _ = try await service.createFolder(in: nil, name: "existing"); XCTFail("Must reject sibling collision") }
        catch SynologyNASError.api(414) { }
        XCTAssertTrue(NamespaceProtocol.lock.withLock { NamespaceProtocol.paths.contains("/test/existing") })
    }

    func testStagedReplacementCommitsAndRetainsPreviousBytes() async throws {
        try await replacementScenario(failMove: false, concurrentWriter: false, restoreOnly: false)
    }
    func testLostContentCommitResponseResumesWithoutUploadingAgain() async throws {
        try await replacementScenario(failMove: true, concurrentWriter: false, restoreOnly: false)
    }
    func testConcurrentContentWriterIsPreserved() async throws {
        try await replacementScenario(failMove: false, concurrentWriter: true, restoreOnly: false)
    }
    func testAbandonedReplacementRestoresOriginalPath() async throws {
        try await replacementScenario(failMove: false, concurrentWriter: false, restoreOnly: true)
    }
    func testPausedRecoveryRetainsPendingReplacementUntilResumed() async throws {
        try await replacementScenario(failMove: false, concurrentWriter: false, restoreOnly: true, pauseFirst: true)
    }

    private func replacementScenario(failMove: Bool, concurrentWriter: Bool, restoreOnly: Bool, pauseFirst: Bool = false) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = dir.appendingPathComponent("new.bin")
        try Data("new!".utf8).write(to: bytes)
        let hash = try SynologyNASService.fileMD5(bytes)
        let item = RemoteDriveItem(id: "stable", parentID: "nas-root", name: "file.bin", relativePath: "file.bin",
            isFolder: false, isRoot: false, isDeleted: false, size: 4, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        let operation = NASContentReplacement(itemID: item.id, sourcePath: item.relativePath, originalHash: "old", newHash: hash)
        let backup = "/test/" + operation.backupName
        let stage = backup + ".work"
        NamespaceProtocol.lock.withLock {
            NamespaceProtocol.failAPI = failMove ? "SYNO.FileStation.CopyMove" : ""
            NamespaceProtocol.paths = [stage, stage + "/file.bin", restoreOnly ? backup : "/test/file.bin"]
            NamespaceProtocol.hashes = [stage + "/file.bin": hash, restoreOnly ? backup : "/test/file.bin": concurrentWriter ? "other" : "old"]
        }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [NamespaceProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(localBaseURL: URL(string: "https://127.0.0.1")!, remoteBaseURL: nil,
            sharePath: "/test", account: "fixture", pinnedCertificateSHA256: "fixture"), password: "fixture", transportConfiguration: transport,
            localEligibilityOverride: true, writerFence: testFence)
        let db = dir.appendingPathComponent("db.sqlite")
        let store = try MetadataStore(databaseURL: db)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([item])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "nas-root")
        try await store.saveContentReplacement(operation)
        if pauseFirst {
            let pathsBefore = NamespaceProtocol.lock.withLock { NamespaceProtocol.paths }
            try await service.recoverContentReplacements(store: store, shouldStartOperation: { false })
            let stillPending = try await store.contentReplacement(itemID: item.id)
            XCTAssertNotNil(stillPending)
            XCTAssertEqual(NamespaceProtocol.lock.withLock { NamespaceProtocol.paths }, pathsBefore)
        }
        if restoreOnly { try await service.recoverContentReplacements(store: store) }
        else if concurrentWriter {
            do { _ = try await service.replaceContents(of: item, with: bytes, recoveryStore: store); XCTFail("Must reject competing write") }
            catch SynologyNASError.versionConflict { }
        } else {
            if failMove {
                do { _ = try await service.replaceContents(of: item, with: bytes, recoveryStore: store); XCTFail("Expected lost response") }
                catch { XCTAssertEqual((error as NSError).code, NSURLErrorNetworkConnectionLost) }
            }
            let reopened = try MetadataStore(databaseURL: db)
            _ = try await service.replaceContents(of: item, with: bytes, recoveryStore: reopened)
        }
        let state = NamespaceProtocol.lock.withLock { NamespaceProtocol.hashes }
        XCTAssertEqual(state["/test/file.bin"], restoreOnly ? "old" : concurrentWriter ? "other" : hash)
        if !restoreOnly && !concurrentWriter { XCTAssertEqual(state[backup], "old") }
        let pending = try await store.contentReplacement(itemID: item.id)
        XCTAssertNil(pending)
    }

    private func recover(failing api: String) async throws {
        NamespaceProtocol.lock.withLock { NamespaceProtocol.hashes = [:]; NamespaceProtocol.paths = ["/test/Source", "/test/Destination"]; NamespaceProtocol.failAPI = api }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [NamespaceProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(localBaseURL: URL(string: "https://127.0.0.1")!, remoteBaseURL: nil,
            sharePath: "/test", account: "fixture", pinnedCertificateSHA256: "fixture"), password: "fixture", transportConfiguration: transport,
            localEligibilityOverride: true, writerFence: testFence)
        let children = try await service.listChildren(of: nil)
        let source = try XCTUnwrap(children.first { $0.name == "Source" })
        let destination = try XCTUnwrap(children.first { $0.name == "Destination" })
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let databaseURL = dir.appendingPathComponent("db.sqlite")
        let store = try MetadataStore(databaseURL: databaseURL)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging(children)
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "nas-root")
        let operation = NASNamespaceOperation(original: source, desiredName: "Renamed", desiredParentID: destination.id, baseVersion: Data("base".utf8))
        try await store.saveNamespaceOperation(operation)
        let activity = try await store.startNamespaceActivity(kind: .rename, relativePath: source.relativePath,
            previousPath: source.relativePath, itemID: source.id)
        do { _ = try await service.executeNamespaceOperation(operation, recoveryStore: store, rootID: "nas-root"); XCTFail("Expected lost response") }
        catch { XCTAssertEqual((error as NSError).code, NSURLErrorNetworkConnectionLost) }
        try await store.failNamespaceActivity(id: activity, error: "lost response")
        let reopened = try MetadataStore(databaseURL: databaseURL)
        let loaded = try await reopened.namespaceOperation(itemID: source.id)
        let resumed = try await service.executeNamespaceOperation(XCTUnwrap(loaded), recoveryStore: reopened, rootID: "nas-root")
        XCTAssertEqual(resumed.id, source.id)
        XCTAssertEqual(resumed.relativePath, "Destination/Renamed")
        let pending = try await reopened.namespaceOperation(itemID: source.id)
        XCTAssertNil(pending)
        let persisted = try await reopened.item(id: source.id)
        XCTAssertEqual(persisted?.relativePath, "Destination/Renamed")
        let activities = try await reopened.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(activities.first?.status, .completed)
    }

    /// A stamp that can never match must retire the operation instead of
    /// replaying the same failing request on every recovery tick.
    func testVersionPreflightMismatchRetiresOperationWithoutRetrying() async throws {
        let (dir, store, service, source) = try await fileRenameFixture(sourcePresent: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let staleIndex = RemoteDriveItem(
            id: source.id, parentID: source.parentID, name: source.name,
            relativePath: source.relativePath, isFolder: source.isFolder,
            isRoot: source.isRoot, isDeleted: false, size: source.size,
            modifiedAt: source.modifiedAt, eTag: "nas-999-4", cTag: "nas-999-4",
            quickXorHash: nil)
        XCTAssertNotEqual(staleIndex.eTag, source.eTag)
        try await store.saveNamespaceOperation(NASNamespaceOperation(
            original: staleIndex, desiredName: "renamed.bin", desiredParentID: "nas-root",
            baseVersion: Data()))

        do {
            _ = try await service.executeNamespaceOperation(
                NASNamespaceOperation(original: staleIndex, desiredName: "renamed.bin",
                    desiredParentID: "nas-root", baseVersion: Data()),
                recoveryStore: store, rootID: "nas-root")
            XCTFail("A mismatched remote version must not commit the rename")
        } catch SynologyNASError.versionConflict { }

        let retired = try await store.namespaceOperation(itemID: source.id)
        let replayable = try await store.pendingNamespaceOperations()
        XCTAssertNotNil(retired?.recoveryBlockedReason)
        XCTAssertTrue(replayable.isEmpty)
        XCTAssertTrue(NamespaceProtocol.lock.withLock { NamespaceProtocol.paths.contains("/test/source.bin") })
        XCTAssertFalse(NamespaceProtocol.lock.withLock { NamespaceProtocol.paths.contains("/test/renamed.bin") })
    }

    /// A closed gate must fail fast. Dialing during the helper restart is what
    /// turned a rebuild window into a permanent per-item failure before.
    func testClosedRequestGateFailsFastWithoutDialing() async throws {
        let (dir, _, _, _) = try await fileRenameFixture(sourcePresent: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        NamespaceProtocol.lock.withLock { NamespaceProtocol.requestCount = 0 }
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [NamespaceProtocol.self]
        let service = SynologyNASService(configuration: SynologyNASConfiguration(
            localBaseURL: URL(string: "https://127.0.0.1")!, remoteBaseURL: nil,
            sharePath: "/test", account: "fixture", pinnedCertificateSHA256: "fixture"
        ), password: "fixture", transportConfiguration: transport,
            localEligibilityOverride: true, writerFence: testFence, requestGateClosed: { true })
        do {
            _ = try await service.listChildren(of: nil)
            XCTFail("A closed gate must not reach the network")
        } catch SynologyNASError.tunnelRestarting { }
        XCTAssertEqual(NamespaceProtocol.lock.withLock { NamespaceProtocol.requestCount }, 0)
    }
}
