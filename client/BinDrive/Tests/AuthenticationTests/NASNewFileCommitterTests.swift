import XCTest
import Foundation
import BinDriveCore
@testable import BinDriveAuth

private actor ServicePreparationBackend: NASNewFileBackend {
    nonisolated let newFileScopeID = "fixture-nas"
    var rootAvailable = true
    func hideRoot(){rootAvailable=false}
    func itemAtExactPath(relativePath:String) -> RemoteDriveItem? {
        guard rootAvailable,relativePath.isEmpty else{return nil}
        return RemoteDriveItem(id:"nas-root",parentID:nil,name:"root",relativePath:"",isFolder:true,isRoot:true,isDeleted:false,size:0,modifiedAt:nil,eTag:nil,cTag:nil,quickXorHash:nil)
    }
    func serverMD5(item:RemoteDriveItem) throws -> String { throw CocoaError(.featureUnsupported) }
    func uploadNewFile(in parent:RemoteDriveItem?,name:String,contents:URL,progress:(@Sendable (Int64,Int64)->Void)?) throws -> RemoteDriveItem {
        XCTFail("preparation must not upload");throw CocoaError(.featureUnsupported)
    }
}

private actor ServiceRetryTransport: NASServiceUploadTransport {
    var receipt:NASServiceTransferReceipt?
    var writes=0
    var forceReview=false
    func requireReview(){forceReview=true}
    func writeCount()->Int{writes}
    func status(_ binding:NASServiceUploadBinding) throws -> NASServiceTransferReceipt {
        if forceReview {throw NASServiceTransferIssue.review}
        guard let receipt else{throw NASServiceTransferIssue.unknown};return receipt
    }
    func create(_ binding:NASServiceUploadBinding,snapshot:URL) throws -> NASServiceTransferReceipt {
        writes += 1
        let data=try Data(contentsOf:snapshot)
        let value=NASServiceTransferReceipt(operation:binding.operation,sha256:binding.contentSHA256,byteCount:Int64(data.count))
        receipt=value
        throw URLError(.networkConnectionLost) // commit succeeded; response was lost
    }
}

private actor ServiceImmediateTransport: NASServiceUploadTransport {
    func status(_ binding:NASServiceUploadBinding) throws -> NASServiceTransferReceipt {throw NASServiceTransferIssue.unknown}
    func create(_ binding:NASServiceUploadBinding,snapshot:URL) throws -> NASServiceTransferReceipt {
        NASServiceTransferReceipt(operation:binding.operation,sha256:binding.contentSHA256,byteCount:Int64(try Data(contentsOf:snapshot).count))
    }
}

private actor NativeReceiptTransport: NASServiceUploadTransport {
    var receipt:NASServiceTransferReceipt?
    var changeAfterStatus:URL?
    func changeFileAfterStatus(_ url:URL){changeAfterStatus=url}
    func status(_ binding:NASServiceUploadBinding)throws->NASServiceTransferReceipt {
        guard let receipt else{throw NASServiceTransferIssue.unknown}
        if let changeAfterStatus {try Data("changed".utf8).write(to:changeAfterStatus)}
        return receipt
    }
    func create(_ binding:NASServiceUploadBinding,snapshot:URL)throws->NASServiceTransferReceipt {
        let result=NASServiceTransferReceipt(operation:binding.operation,sha256:binding.contentSHA256,byteCount:Int64(try Data(contentsOf:snapshot).count))
        receipt=result;return result
    }
}
private actor NativeReceiptBackend: NASNewFileBackend {
    nonisolated let newFileScopeID="fixture-nas"
    var remoteLookups=0
    var drift=false
    func setDrift(_ enabled:Bool){remoteLookups=0;drift=enabled}
    func itemAtExactPath(relativePath:String)->RemoteDriveItem? {
        if relativePath.isEmpty {return RemoteDriveItem(id:"nas-root",parentID:nil,name:"root",relativePath:"",isFolder:true,isRoot:true,isDeleted:false,size:0,modifiedAt:nil,eTag:nil,cTag:nil,quickXorHash:nil)}
        if relativePath == "new.txt" {
            remoteLookups += 1;let version = drift && remoteLookups > 1 ? "v2" : "v1"
            return RemoteDriveItem(id:"remote-file",parentID:"nas-root",name:"new.txt",relativePath:relativePath,isFolder:false,isRoot:false,isDeleted:false,size:4,modifiedAt:nil,eTag:version,cTag:version,quickXorHash:nil)
        }
        return nil
    }
    func serverMD5(item:RemoteDriveItem)->String {"8d777f385d3dfec8815d20f7496026dc"}
    func uploadNewFile(in parent:RemoteDriveItem?,name:String,contents:URL,progress:(@Sendable(Int64,Int64)->Void)?)throws->RemoteDriveItem{XCTFail("native verifier wrote");throw CocoaError(.featureUnsupported)}
}
private actor NativeResponseProbe {
    var received:[String]=[]
    func record(_ item:RemoteDriveItem){received.append(item.id)}
    func values()->[String]{received}
}

private actor ServiceOfflineTransport: NASServiceUploadTransport {
    var attempts=0
    func count()->Int { attempts }
    func status(_ binding:NASServiceUploadBinding) throws -> NASServiceTransferReceipt {
        attempts += 1
        throw URLError(.cannotConnectToHost)
    }
    func create(_ binding:NASServiceUploadBinding,snapshot:URL) throws -> NASServiceTransferReceipt {
        XCTFail("offline status must not create");throw CocoaError(.featureUnsupported)
    }
}

private actor LegacyObservationBackend: NASNewFileBackend {
    nonisolated let newFileScopeID="fixture-nas"
    let parent:RemoteDriveItem
    init(_ parent:RemoteDriveItem){self.parent=parent}
    func itemAtExactPath(relativePath:String)->RemoteDriveItem?{relativePath==parent.relativePath ? parent : nil}
    func serverMD5(item:RemoteDriveItem)throws->String{throw CocoaError(.featureUnsupported)}
    func uploadNewFile(in parent:RemoteDriveItem?,name:String,contents:URL,progress:(@Sendable(Int64,Int64)->Void)?)throws->RemoteDriveItem{XCTFail("read-only observation wrote");throw CocoaError(.featureUnsupported)}
}
private actor LegacyObservationTransport: NASServiceEquivalenceTransport {
    var change:URL?
    func changeAfterResponse(_ url:URL){change=url}
    func observeEquivalent(_ binding:NASServiceUploadBinding)throws->NASServiceEquivalenceEvidence{
        if let change {try Data("changed".utf8).write(to:change)}
        return NASServiceEquivalenceEvidence(operation:binding.operation,sha256:binding.contentSHA256,byteCount:4)
    }
}
private actor ForbiddenLegacyUploadTransport: NASServiceUploadTransport {
    func status(_ binding:NASServiceUploadBinding)throws->NASServiceTransferReceipt{XCTFail("legacy observation used upload status");throw CocoaError(.featureUnsupported)}
    func create(_ binding:NASServiceUploadBinding,snapshot:URL)throws->NASServiceTransferReceipt{XCTFail("legacy observation attempted upload");throw CocoaError(.featureUnsupported)}
}

private actor CreationBackend: NASNewFileBackend {
    nonisolated let newFileScopeID = "fixture-nas"
    var current: RemoteDriveItem?
    var md5 = "8d777f385d3dfec8815d20f7496026dc"
    var uploads = 0, lookups = 0
    var lostReply = false, cancelWrite = false, failLookup = false, changeDuringHash = false
    var failPath = false
    func failWithMissingPath() { failPath = true }
    func configure(existing: Bool = false, different: Bool = false, lost: Bool = false,
                   cancel: Bool = false, lookupError: Bool = false, changing: Bool = false) {
        current = existing ? record() : nil
        if different { md5 = String(repeating: "b", count: 32) }
        lostReply = lost; cancelWrite = cancel; failLookup = lookupError; changeDuringHash = changing
    }
    func record(version: String = "v1") -> RemoteDriveItem {
        RemoteDriveItem(id: "nas-file", parentID: "nas-root", name: "new.txt", relativePath: "new.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 4, modifiedAt: nil,
            eTag: version, cTag: version, quickXorHash: nil)
    }
    func itemAtExactPath(relativePath: String) throws -> RemoteDriveItem? {
        lookups += 1
        if failLookup { throw URLError(.cannotConnectToHost) }
        return current
    }
    func serverMD5(item: RemoteDriveItem) throws -> String {
        if changeDuringHash { current = record(version: "v2") }
        return md5
    }
    func uploadNewFile(in parent: RemoteDriveItem?, name: String, contents: URL,
                       progress: (@Sendable (Int64, Int64) -> Void)?) throws -> RemoteDriveItem {
        uploads += 1
        if failPath { throw SynologyNASError.api(408) }
        if cancelWrite { throw URLError(.cancelled) }
        current = record()
        if lostReply { throw URLError(.networkConnectionLost) }
        return current!
    }
}

private final class PauseAfterClaim: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    func mayRun() -> Bool { lock.withLock { reads += 1; return reads == 1 } }
}

private actor EngineBackend: NASNewFileBackend {
    nonisolated let newFileScopeID = "fixture-nas"
    var items: [String: RemoteDriveItem] = [:]
    var attempts: [String: Int] = [:]
    var directoryAttempts: [String: Int] = [:]
    var lostDirectoryReply = false
    var loseBeforeCreating = false
    var directoryGateClosed = false
    var lostMoveReply = false
    let began: @Sendable (String) -> Void
    init(began: @escaping @Sendable (String) -> Void) { self.began = began }
    func itemAtExactPath(relativePath: String) -> RemoteDriveItem? { items[relativePath] }
    func serverMD5(item: RemoteDriveItem) -> String { "8d777f385d3dfec8815d20f7496026dc" }
    func loseDirectoryReply() { lostDirectoryReply = true }
    func loseMoveDirectoryReply() { lostMoveReply = true }
    func configureDirectoryFault(uncertain: Bool = false, gateClosed: Bool = false) {
        loseBeforeCreating = uncertain; directoryGateClosed = gateClosed
    }
    func seedDirectory(_ path: String, birth: Date? = Date(timeIntervalSince1970: 100), version: String = "folder-v1") -> RemoteDriveItem {
        let item = RemoteDriveItem(id: "nas-" + path, parentID: "nas-root", name: (path as NSString).lastPathComponent,
            relativePath: path, isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: version, cTag: version, quickXorHash: nil, createdAt: birth)
        items[path] = item; return item
    }
    func createNewDirectory(in parent: RemoteDriveItem?, name: String) async throws -> RemoteDriveItem {
        let path = [parent?.relativePath ?? "", name].filter { !$0.isEmpty }.joined(separator: "/")
        directoryAttempts[path, default: 0] += 1
        if directoryGateClosed { throw LocalUploadConnectionWait(retryAt: Date().addingTimeInterval(15)) }
        if loseBeforeCreating { throw URLError(.networkConnectionLost) }
        if name == "slow-directory" { began(name); try await Task.sleep(for: .seconds(90)) }
        guard items[path] == nil else { throw SynologyNASError.api(414) }
        let created = seedDirectory(path)
        if lostDirectoryReply { throw URLError(.networkConnectionLost) }
        return created
    }
    func moveDirectory(_ item: RemoteDriveItem, to parent: RemoteDriveItem?, name: String,
                       store: MetadataStore, rootID: String) async throws -> RemoteDriveItem {
        let path = [parent?.relativePath ?? "", name].filter { !$0.isEmpty }.joined(separator: "/")
        guard items[path] == nil, let source = items.removeValue(forKey: item.relativePath) else {
            throw SynologyNASError.api(414)
        }
        let moved = RemoteDriveItem(id: source.id, parentID: parent?.id ?? rootID, name: name,
            relativePath: path, isFolder: true, isRoot: false, isDeleted: false, size: 0,
            modifiedAt: source.modifiedAt, eTag: source.eTag, cTag: source.cTag,
            quickXorHash: nil, createdAt: source.createdAt)
        items[path] = moved
        try await store.applyRemoteMutation(moved, replacing: item)
        if lostMoveReply { throw SynologyNASError.api(414) }
        return moved
    }
    func uploadNewFile(in parent: RemoteDriveItem?, name: String, contents: URL,
                       progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> RemoteDriveItem {
        attempts[name, default: 0] += 1; began(name)
        if name == "stuck.txt" { throw URLError(.cannotConnectToHost) }
        if name == "slow.txt" || name == "slow-2.txt" { try await Task.sleep(for: .seconds(2.5)) }
        let path = [parent?.relativePath ?? "", name].filter { !$0.isEmpty }.joined(separator: "/")
        guard items[path] == nil else { throw SynologyNASError.api(414) }
        let item = RemoteDriveItem(id: "nas-" + path, parentID: parent?.id ?? "nas-root", name: name, relativePath: path,
            isFolder: false, isRoot: false, isDeleted: false, size: 4, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        items[path] = item
        return item
    }
}

private actor GenerationCommitBackend: NASNewFileBackend {
    nonisolated let newFileScopeID = "fixture-nas"
    var items: [String: RemoteDriveItem] = [:]
    var hashes: [String: String] = [:]
    var bodies: [String: Data] = [:]
    var gate: CheckedContinuation<Void, Never>?
    var released = false
    var preserved: [Data] = []
    var replacements = 0
    var uploads = 0
    var loseCreateReply = false
    func loseNextCreateReply() { loseCreateReply = true }
    var loseReplacementReply = false
    var failReplacementBeforeWrite = false
    func externalEdit(_ body: Data) throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try body.write(to: temp)
        hashes["new.txt"] = try SynologyNASService.fileMD5(temp); bodies["new.txt"] = body
        if let old = items["new.txt"] { items["new.txt"] = RemoteDriveItem(id: old.id, parentID: old.parentID, name: old.name, relativePath: old.relativePath, isFolder: false, isRoot: false, isDeleted: false, size: Int64(body.count), modifiedAt: nil, eTag: "external", cTag: "external", quickXorHash: nil) }
    }
    func loseNextReplacementReply() { loseReplacementReply = true }
    func stopNextReplacementBeforeWrite() { failReplacementBeforeWrite = true }
    let began: @Sendable () -> Void
    init(began: @escaping @Sendable () -> Void) { self.began = began }
    func itemAtExactPath(relativePath: String) -> RemoteDriveItem? { items[relativePath] }
    func serverMD5(item: RemoteDriveItem) -> String { hashes[item.relativePath] ?? "" }
    func release() { released = true; gate?.resume(); gate = nil }
    func uploadNewFile(in parent: RemoteDriveItem?, name: String, contents: URL,
                       progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> RemoteDriveItem {
        let body = try Data(contentsOf: contents)
        let hash = try SynologyNASService.fileMD5(contents)
        if name == "new.txt", !released {
            await withCheckedContinuation { continuation in gate = continuation; began() }
        }
        let path = [parent?.relativePath ?? "", name].filter { !$0.isEmpty }.joined(separator: "/")
        guard items[path] == nil else { throw SynologyNASError.api(414) }
        let item = RemoteDriveItem(id: "audit-" + path, parentID: "nas-root", name: name,
            relativePath: path, isFolder: false, isRoot: false, isDeleted: false,
            size: Int64(body.count), modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        items[path] = item; hashes[path] = hash; bodies[path] = body; uploads += 1
        if loseCreateReply { loseCreateReply = false; throw URLError(.networkConnectionLost) }
        return item
    }
    func replaceFileGeneration(of item: RemoteDriveItem, with contents: URL, store: MetadataStore,
                               progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> RemoteDriveItem {
        replacements += 1
        if failReplacementBeforeWrite { failReplacementBeforeWrite = false; throw URLError(.networkConnectionLost) }
        guard let current = items[item.relativePath], current.eTag == item.eTag, current.cTag == item.cTag,
              item.contentFingerprint == hashes[item.relativePath] else {
            throw SynologyNASError.versionConflict(item.relativePath)
        }
        let body = try Data(contentsOf: contents)
        if let old = bodies[item.relativePath] { preserved.append(old) }
        let version = "v" + String(replacements + 1)
        let result = RemoteDriveItem(id: item.id, parentID: item.parentID, name: item.name,
            relativePath: item.relativePath, isFolder: false, isRoot: false, isDeleted: false,
            size: Int64(body.count), modifiedAt: nil, eTag: version, cTag: version, quickXorHash: nil)
        items[item.relativePath] = result; bodies[item.relativePath] = body
        hashes[item.relativePath] = try SynologyNASService.fileMD5(contents)
        if loseReplacementReply { loseReplacementReply = false; throw URLError(.networkConnectionLost) }
        return result
    }

}


final class NASNewFileCommitterTests: XCTestCase {
    func testServiceNativeResponseFailureReplaysWithoutReuploadOrFalseAck() async throws {
        let (dir,root,captures,store,journal)=try await engineFixture();defer{try? FileManager.default.removeItem(at:dir)}
        let item=try await enqueue(path:"new.txt",root:root,captures:captures,journal:journal)
        try await journal.activateNASServiceAfterExternalQuiescence()
        let backend=NativeReceiptBackend(),transport=NativeReceiptTransport()
        _ = try await NASServiceUploadWorker.runOne(clientID:"mac",root:root,captures:captures,backend:backend,store:store,journal:journal,transport:transport,mayRun:{true})
        let system=dir.appendingPathComponent("system-staging"),native=dir.appendingPathComponent("NativeCaptures")
        try Data("data".utf8).write(to:system)
        let body=try LocalUploadSnapshotter.captureSystemStaging(scopeID:"fixture-nas",contents:system,userRoot:root,storage:native)
        let rootInfo=try LocalUploadSnapshotter.metadata(root:root,relativePath:""),file=try LocalUploadSnapshotter.metadata(root:root,relativePath:"new.txt")
        let payload=try await journal.retainNativePayload(NativeFilePayloadReceipt(scopeID:"fixture-nas",requestID:"native-create-1",relativePath:"new.txt",rootIdentity:rootInfo.identity,localIdentity:file.identity,body:body))
        do {_ = try await NASServiceNativeCreateResponse.deliver(payload:payload,parentID:"nas-root",root:root,captures:captures,nativeCaptures:native,backend:backend,store:store,journal:journal,transport:transport,respond:{_ in throw CocoaError(.userCancelled)});XCTFail("failed response reported success")}
        catch { }
        let failed=try await journal.nativePayloadResponseState(id:payload.id);XCTAssertEqual(failed,"responseRetry")
        let itemAfter=try await store.item(relativePath:"new.txt");let projected=try XCTUnwrap(itemAfter)
        let pending=try await store.needsNativeContentConfirmation(scopeID:"fixture-nas",item:projected);XCTAssertTrue(pending)
        let probe=NativeResponseProbe()
        let sent=try await NASServiceNativeCreateResponse.deliver(payload:payload,parentID:"nas-root",root:root,captures:captures,nativeCaptures:native,backend:backend,store:store,journal:journal,transport:transport,respond:{await probe.record($0)})
        XCTAssertTrue(sent)
        let values=await probe.values();XCTAssertEqual(values,[projected.id])
        let state=try await journal.state(of:item.id);XCTAssertEqual(state,"awaitingNativeReceipt")
        let response=try await journal.nativePayloadResponseState(id:payload.id);XCTAssertEqual(response,"responseReady")
        let remainsPending=try await store.needsNativeContentConfirmation(scopeID:"fixture-nas",item:projected);XCTAssertTrue(remainsPending)
        XCTAssertTrue(FileManager.default.fileExists(atPath:captures.appendingPathComponent(item.snapshotName).path))
    }
    func testServiceWorkerRespectsSharedNamespaceLeaseAndRetries() async throws {
        let (dir,root,captures,store,journal)=try await engineFixture();defer{try? FileManager.default.removeItem(at:dir)}
        let item=try await enqueue(path:"new.txt",root:root,captures:captures,journal:journal)
        try await journal.activateNASServiceAfterExternalQuiescence()
        let transport=NativeReceiptTransport(),backend=NativeReceiptBackend()
        let key=NASNewFileCommitter.creationLeaseKey(scopeID:"fixture-nas",relativePath:"new.txt")
        try await store.withOperationLease(itemID:key) {
            do {_ = try await NASServiceUploadWorker.runOne(clientID:"mac",root:root,captures:captures,backend:backend,store:store,journal:journal,transport:transport,mayRun:{true});XCTFail("namespace lease bypassed")}
            catch MetadataStoreError.operationBusy { }
        }
        let held=try await journal.state(of:item.id);XCTAssertEqual(held,"retry")
        XCTAssertTrue(FileManager.default.fileExists(atPath:captures.appendingPathComponent(item.snapshotName).path))
        try await Task.sleep(for:.milliseconds(2200))
        let ran=try await NASServiceUploadWorker.runOne(clientID:"mac",root:root,captures:captures,backend:backend,store:store,journal:journal,transport:transport,mayRun:{true})
        XCTAssertTrue(ran)
        let state=try await journal.state(of:item.id);XCTAssertEqual(state,"awaitingNativeReceipt")
    }
    func testNativeServiceReceiptRequiresExactSystemBytesAndPreservesQueue() async throws {
        let (dir,root,captures,store,journal)=try await engineFixture();defer{try? FileManager.default.removeItem(at:dir)}
        let item=try await enqueue(path:"new.txt",root:root,captures:captures,journal:journal)
        try await journal.activateNASServiceAfterExternalQuiescence()
        let backend=NativeReceiptBackend(),transport=NativeReceiptTransport()
        let progressed=try await NASServiceUploadWorker.runOne(clientID:"mac",root:root,captures:captures,backend:backend,store:store,journal:journal,transport:transport,mayRun:{true})
        XCTAssertTrue(progressed)
        let system=dir.appendingPathComponent("system-staging"),native=dir.appendingPathComponent("NativeCaptures")
        try Data("data".utf8).write(to:system)
        let payload=try LocalUploadSnapshotter.captureSystemStaging(scopeID:"fixture-nas",contents:system,userRoot:root,storage:native)
        let candidate=try await NASServiceNativeReceiptVerifier.inspect(relativePath:"new.txt",parentID:"nas-root",root:root,captures:captures,nativeCaptures:native,nativeBody:payload,backend:backend,store:store,journal:journal,transport:transport)
        XCTAssertEqual(candidate?.candidate.intent,item)
        let state=try await journal.state(of:item.id);XCTAssertEqual(state,"awaitingNativeReceipt")
        try Data("diff".utf8).write(to:system)
        let wrong=try LocalUploadSnapshotter.captureSystemStaging(scopeID:"fixture-nas",contents:system,userRoot:root,storage:native)
        do {_ = try await NASServiceNativeReceiptVerifier.inspect(relativePath:"new.txt",parentID:"nas-root",root:root,captures:captures,nativeCaptures:native,nativeBody:wrong,backend:backend,store:store,journal:journal,transport:transport);XCTFail("different callback bytes accepted")}
        catch LocalUploadJournalError.unverifiedCommit { }
        let still=try await journal.state(of:item.id);XCTAssertEqual(still,"awaitingNativeReceipt")
        XCTAssertTrue(FileManager.default.fileExists(atPath:captures.appendingPathComponent(item.snapshotName).path))
        await backend.setDrift(true)
        do {_ = try await NASServiceNativeReceiptVerifier.inspect(relativePath:"new.txt",parentID:"nas-root",root:root,captures:captures,nativeCaptures:native,nativeBody:payload,backend:backend,store:store,journal:journal,transport:transport);XCTFail("remote changed during verification")}
        catch LocalUploadJournalError.unverifiedCommit { }
        await backend.setDrift(false)
        await transport.changeFileAfterStatus(root.appendingPathComponent("new.txt"))
        do {_ = try await NASServiceNativeReceiptVerifier.inspect(relativePath:"new.txt",parentID:"nas-root",root:root,captures:captures,nativeCaptures:native,nativeBody:payload,backend:backend,store:store,journal:journal,transport:transport);XCTFail("source changed during verification")}
        catch LocalUploadExecutionIssue.sourceChanged { }
        let retained=try await journal.state(of:item.id);XCTAssertEqual(retained,"awaitingNativeReceipt")
    }
    func testServiceCoordinatorBacksOffOfflineWithoutDrainingQueue() async throws {
        let (dir,root,_,store,_)=try await engineFixture();defer{try? FileManager.default.removeItem(at:dir)}
        let storage=dir.appendingPathComponent("coordinator-engine"),captures=storage.appendingPathComponent("Captures")
        try FileManager.default.createDirectory(at:storage,withIntermediateDirectories:true)
        let journal=try LocalUploadIntentJournal(databaseURL:storage.appendingPathComponent("uploads.sqlite"),scopeID:"fixture-nas")
        var items:[LocalUploadIntent]=[]
        for index in 0..<16 {items.append(try await enqueue(path:"offline-\(index).txt",root:root,captures:captures,journal:journal))}
        try await journal.activateNASServiceAfterExternalQuiescence()
        let fence = SyncWriterFence(directory: storage)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let offline=ServiceOfflineTransport()
        let configuration=LocalUploadCoordinator.ServiceConfiguration(clientID:"mac",upload:offline)
        let coordinator=try await LocalUploadCoordinator(backend:ServicePreparationBackend(),store:store,root:root,storage:storage,service:configuration,mayRun:{true})
        try await coordinator.start()
        try await Task.sleep(for:.seconds(2))
        await coordinator.stop()
        let attempts=await offline.count()
        XCTAssertGreaterThan(attempts,0)
        XCTAssertLessThanOrEqual(attempts,LocalUploadCoordinator.uploadLaneCount)
        for item in items {
            let state=try await journal.state(of:item.id)
            XCTAssertTrue(state == "queued" || state == "retry", "unexpected state: \(String(describing:state))")
            XCTAssertTrue(FileManager.default.fileExists(atPath:captures.appendingPathComponent(item.snapshotName).path))
        }
    }
    func testCoordinatorRejectsWrongEngineBeforeStartingAnyWorkers() async throws {
        let (dir,root,_,store,_)=try await engineFixture();defer{try? FileManager.default.removeItem(at:dir)}
        let storage=dir.appendingPathComponent("coordinator-engine")
        try FileManager.default.createDirectory(at:storage,withIntermediateDirectories:true)
        let journal=try LocalUploadIntentJournal(databaseURL:storage.appendingPathComponent("uploads.sqlite"),scopeID:"fixture-nas")
        let configuration=LocalUploadCoordinator.ServiceConfiguration(clientID:"mac",upload:ServiceImmediateTransport())
        do {
            _ = try await LocalUploadCoordinator(backend:ServicePreparationBackend(),store:store,root:root,storage:storage,service:configuration,mayRun:{true})
            XCTFail("service initialized with legacy writer ownership")
        } catch SyncWriterFenceError.wrongOwner { }
        let fence = SyncWriterFence(directory: storage)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let service=try await LocalUploadCoordinator(backend:ServicePreparationBackend(),store:store,root:root,storage:storage,service:configuration,mayRun:{true})
        do {try await service.start();XCTFail("service started on legacy journal")} catch LocalUploadJournalError.engineMismatch { }
        try await journal.activateNASServiceAfterExternalQuiescence()
        do {
            _ = try await LocalUploadCoordinator(backend:ServicePreparationBackend(),store:store,root:root,storage:storage,mayRun:{true})
            XCTFail("legacy initialized with kernel writer ownership")
        } catch SyncWriterFenceError.wrongOwner { }
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .legacy)
        let legacy=try await LocalUploadCoordinator(backend:ServicePreparationBackend(),store:store,root:root,storage:storage,mayRun:{true})
        do {try await legacy.start();XCTFail("legacy started on service journal")} catch LocalUploadJournalError.engineMismatch { }
        await legacy.stop();await service.stop()
    }
    func testServiceCoordinatorProcessesQueueWithoutAcknowledgingFinder() async throws {
        let (dir,root,_,store,_)=try await engineFixture();defer{try? FileManager.default.removeItem(at:dir)}
        let storage=dir.appendingPathComponent("coordinator-engine"),captures=storage.appendingPathComponent("Captures")
        try FileManager.default.createDirectory(at:storage,withIntermediateDirectories:true)
        let journal=try LocalUploadIntentJournal(databaseURL:storage.appendingPathComponent("uploads.sqlite"),scopeID:"fixture-nas")
        let item=try await enqueue(path:"new.txt",root:root,captures:captures,journal:journal)
        try await journal.activateNASServiceAfterExternalQuiescence()
        let fence = SyncWriterFence(directory: storage)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let configuration=LocalUploadCoordinator.ServiceConfiguration(clientID:"mac",upload:ServiceImmediateTransport())
        let coordinator=try await LocalUploadCoordinator(backend:ServicePreparationBackend(),store:store,root:root,storage:storage,service:configuration,mayRun:{true})
        try await coordinator.start()
        var state:String?
        for _ in 0..<100 {
            state=try await journal.state(of:item.id)
            if state == "awaitingNativeReceipt" {break}
            try await Task.sleep(for:.milliseconds(50))
        }
        await coordinator.stop()
        XCTAssertEqual(state,"awaitingNativeReceipt")
        XCTAssertTrue(FileManager.default.fileExists(atPath:captures.appendingPathComponent(item.snapshotName).path))
        XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("new.txt")),Data("data".utf8))
    }
    func testLegacyWorkerHoldsEquivalentFileWithoutUploadingOrRetiringCapture() async throws {
        let (dir,root,captures,store,journal)=try await engineFixture();defer{try? FileManager.default.removeItem(at:dir)}
        let item=try await enqueue(path:"folder 2/new.txt",root:root,captures:captures,journal:journal)
        let rootID=try LocalUploadSnapshotter.metadata(root:root,relativePath:"").identity
        let parentID=try LocalUploadSnapshotter.metadata(root:root,relativePath:"folder 2").identity
        let remote=RemoteDriveItem(id:"remote-folder",parentID:"nas-root",name:"folder",relativePath:"folder",isFolder:true,isRoot:false,isDeleted:false,size:0,modifiedAt:nil,eTag:"v1",cTag:"v1",quickXorHash:nil,createdAt:Date(timeIntervalSince1970:100))
        try await store.applyRemoteCreation(remote)
        let planned=try await journal.planDirectoryCreation(rootKey:rootID,relativePath:"folder",localIdentity:parentID);XCTAssertTrue(planned)
        try await journal.confirmDirectoryCreation(rootKey:rootID,relativePath:"folder",localIdentity:parentID,remote:remote)
        let job=LocalDirectoryIntent(scopeID:"fixture-nas",rootKey:rootID,relativePath:"folder 2",localIdentity:parentID)
        try await journal.enqueueDirectory(job)
        let chosen=try await journal.claimDirectory(rootKey:rootID);try await journal.finishDirectory(XCTUnwrap(chosen),detail:"hold",blocked:true)
        try await journal.activateNASServiceAfterExternalQuiescence()
        let ran=try await NASServiceUploadWorker.runOne(clientID:"mac",root:root,captures:captures,backend:LegacyObservationBackend(remote),store:store,journal:journal,transport:ForbiddenLegacyUploadTransport(),legacyTransport:LegacyObservationTransport(),mayRun:{true})
        XCTAssertTrue(ran)
        let state=try await journal.state(of:item.id);XCTAssertEqual(state,"awaitingLegacyNativeIdentity")
        let retirable=try await journal.retirableCaptures(olderThan:0);XCTAssertTrue(retirable.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath:captures.appendingPathComponent(item.snapshotName).path))
    }
    func testLegacyObservationDoesNotAcknowledgeAndRejectsChangedSource() async throws {
        let (dir,root,captures,store,journal)=try await engineFixture();defer{try? FileManager.default.removeItem(at:dir)}
        let item=try await enqueue(path:"folder 2/new.txt",root:root,captures:captures,journal:journal)
        let rootID=try LocalUploadSnapshotter.metadata(root:root,relativePath:"").identity
        let parentID=try LocalUploadSnapshotter.metadata(root:root,relativePath:"folder 2").identity
        let remote=RemoteDriveItem(id:"remote-folder",parentID:"nas-root",name:"folder",relativePath:"folder",isFolder:true,isRoot:false,isDeleted:false,size:0,modifiedAt:nil,eTag:"v1",cTag:"v1",quickXorHash:nil,createdAt:Date(timeIntervalSince1970:100))
        try await store.applyRemoteCreation(remote)
        let planned=try await journal.planDirectoryCreation(rootKey:rootID,relativePath:"folder",localIdentity:parentID);XCTAssertTrue(planned)
        try await journal.confirmDirectoryCreation(rootKey:rootID,relativePath:"folder",localIdentity:parentID,remote:remote)
        let job=LocalDirectoryIntent(scopeID:"fixture-nas",rootKey:rootID,relativePath:"folder 2",localIdentity:parentID)
        try await journal.enqueueDirectory(job)
        let selectedDir=try await journal.claimDirectory(rootKey:rootID);let dirLease=try XCTUnwrap(selectedDir)
        try await journal.finishDirectory(dirLease,detail:"hold",blocked:true)
        let selectedFile=try await journal.claimNext();let lease=try XCTUnwrap(selectedFile)
        let backend=LegacyObservationBackend(remote),transport=LegacyObservationTransport()
        let result=try await NASLegacyEquivalenceObservation.inspect(lease:lease,clientID:"mac",root:root,captures:captures,backend:backend,store:store,journal:journal,transport:transport)
        XCTAssertEqual(result?.evidence.operation,"legacy-equivalence:"+item.id)
        let state=try await journal.state(of:item.id);XCTAssertEqual(state,"leased")
        await transport.changeAfterResponse(root.appendingPathComponent("folder 2/new.txt"))
        do {_ = try await NASLegacyEquivalenceObservation.inspect(lease:lease,clientID:"mac",root:root,captures:captures,backend:backend,store:store,journal:journal,transport:transport);XCTFail("changed source accepted")}
        catch LocalUploadExecutionIssue.sourceChanged { }
    }
    func testServiceWorkerKeepsCaptureWhileAwaitingNativeReceipt() async throws {
        let (dir,root,captures,store,journal)=try await engineFixture();defer{try? FileManager.default.removeItem(at:dir)}
        let item=try await enqueue(path:"new.txt",root:root,captures:captures,journal:journal)
        try await journal.activateNASServiceAfterExternalQuiescence()
        let progressed=try await NASServiceUploadWorker.runOne(clientID:"mac",root:root,captures:captures,
            backend:ServicePreparationBackend(),store:store,journal:journal,transport:ServiceImmediateTransport(),mayRun:{true})
        XCTAssertTrue(progressed)
        let state=try await journal.state(of:item.id);XCTAssertEqual(state,"awaitingNativeReceipt")
        let candidates=try await journal.retirableCaptures(olderThan:0);XCTAssertTrue(candidates.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath:captures.appendingPathComponent(item.snapshotName).path))
        let again=try await NASServiceUploadWorker.runOne(clientID:"mac",root:root,captures:captures,
            backend:ServicePreparationBackend(),store:store,journal:journal,transport:ServiceImmediateTransport(),mayRun:{true})
        XCTAssertFalse(again)
    }
    func testServiceExecutionRecoversLostReplyWithoutSecondWriteOrNativeSuccess() async throws {
        let (dir,root,captures,store,journal)=try await engineFixture();defer{try? FileManager.default.removeItem(at:dir)}
        let item=try await enqueue(path:"new.txt",root:root,captures:captures,journal:journal)
        try await journal.activateNASServiceAfterExternalQuiescence()
        let selected=try await journal.claimNext(engine:.nasService);let lease=try XCTUnwrap(selected)
        let backend=ServicePreparationBackend(),transport=ServiceRetryTransport()
        do {_ = try await NASServiceUploadExecution.run(lease:lease,clientID:"mac",root:root,captures:captures,backend:backend,store:store,journal:journal,transport:transport,mayRun:{true});XCTFail("lost reply must remain uncertain")}
        catch let e as URLError {XCTAssertEqual(e.code,.networkConnectionLost)}
        let receipt=try await NASServiceUploadExecution.run(lease:lease,clientID:"mac",root:root,captures:captures,backend:backend,store:store,journal:journal,transport:transport,mayRun:{true})
        XCTAssertEqual(receipt.operation,"local-engine:"+item.id)
        let writes=await transport.writeCount();XCTAssertEqual(writes,1)
        let state=try await journal.state(of:item.id);XCTAssertEqual(state,"leased")
        await transport.requireReview()
        do {_ = try await NASServiceUploadExecution.run(lease:lease,clientID:"mac",root:root,captures:captures,backend:backend,store:store,journal:journal,transport:transport,mayRun:{true});XCTFail("review must not replay")}
        catch NASServiceTransferIssue.review { }
        let finalWrites=await transport.writeCount();XCTAssertEqual(finalWrites,1)
    }
    func testServicePreparationChecksParentAndSnapshotWithoutCompletingIntent() async throws {
        let (dir,root,captures,store,journal)=try await engineFixture();defer{try? FileManager.default.removeItem(at:dir)}
        let item=try await enqueue(path:"new.txt",root:root,captures:captures,journal:journal)
        let selected=try await journal.claimNext();let lease=try XCTUnwrap(selected)
        let backend=ServicePreparationBackend()
        let binding=try await NASServiceUploadPreparation.prepare(lease:lease,clientID:"mac",root:root,captures:captures,backend:backend,store:store,journal:journal)
        XCTAssertEqual(binding.parent,"nas-root");XCTAssertEqual(binding.operation,"local-engine:"+item.id)
        let state=try await journal.state(of:item.id);XCTAssertEqual(state,"leased")
        await backend.hideRoot()
        do {_ = try await NASServiceUploadPreparation.prepare(lease:lease,clientID:"mac",root:root,captures:captures,backend:backend,store:store,journal:journal);XCTFail("missing parent accepted")}
        catch LocalUploadExecutionIssue.parentNotReady { }
    }
    func testSnapshotFeedbackReusesOwnedGenerationButActualEditCapturesNewBody() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let oldEpoch = try await journal.beginPriorityEpoch()
        let original = try await enqueue(path: "file.txt", root: root, captures: captures, journal: journal)
        let current = try await journal.beginPriorityEpoch()
        XCTAssertGreaterThan(current, oldEpoch)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let before = try FileManager.default.contentsOfDirectory(atPath: captures.path)
        let discovery = LocalUploadDiscovery(store: store, journal: journal, scopeID: "fixture-nas", root: root, rootKey: rootKey, captures: captures)
        try await journal.recordFileEvents([.init(relativePath: "file.txt", eventID: 100, flags: 0x411100)], rootKey: rootKey, through: 100)
        let discoveryOutcome = try await discovery.runOne(eventFence: 50, priorityEpoch: current)
        // 复用已拥有的捕获时，discovery 直接返回既有意图（不重新克隆）；
        // 完全无需处理的观察才返回 .handled。两种都不产生新副本。
        switch discoveryOutcome {
        case .handled:
            break
        case let .captured(reused) where reused.id == original.id:
            break
        default:
            return XCTFail("An already owned generation must not be cloned/hashed again, got \(discoveryOutcome)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: captures.path), before)
        let falselyPromoted = try await journal.claimNext(priorityEpoch: current, realtimeOnly: true)
        XCTAssertNil(falselyPromoted, "Our clone's source notification cannot promote recovery into the live slot")

        try Data("changed".utf8).write(to: root.appendingPathComponent("file.txt"))
        try await journal.recordFileEvents([.init(relativePath: "file.txt", eventID: 101, flags: 0x11000)], rootKey: rootKey, through: 101)
        guard case let .captured(changed) = try await discovery.runOne(eventFence: 50, priorityEpoch: current) else {
            return XCTFail("A real new local generation must remain discoverable")
        }
        XCTAssertNotEqual(changed.id, original.id)
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(original.snapshotName)), Data("data".utf8))
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(changed.snapshotName)), Data("changed".utf8))
    }

    func testTwoHistoricalBodiesCannotOccupyEverySlotBeforeFreshCreation() async throws {
        let (dir, root, _, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        // FSEvents may assign an ID after the write returns. Observe both old
        // writes before starting the coordinator, so the fixture represents
        // genuine history rather than delayed current-session notifications.
        let firstOldEvent = expectation(description: "first historical creation reaches FSEvents")
        let secondOldEvent = expectation(description: "second historical creation reaches FSEvents")
        firstOldEvent.assertForOverFulfill = false; secondOldEvent.assertForOverFulfill = false
        let history = try LocalFileEventWatcher(root: root, since: nil) { events, _, _ in
            if events.contains(where: { $0.relativePath == "slow.txt" }) { firstOldEvent.fulfill() }
            if events.contains(where: { $0.relativePath == "slow-2.txt" }) { secondOldEvent.fulfill() }
        }
        for name in ["slow.txt", "slow-2.txt"] {
            try Data("data".utf8).write(to: root.appendingPathComponent(name))
        }
        await fulfillment(of: [firstOldEvent, secondOldEvent], timeout: 5)
        defer { history.stop() }
        let slow = expectation(description: "recovery body holds its general slot")
        let fresh = expectation(description: "fresh body uses reserved admission")
        slow.assertForOverFulfill = false; fresh.assertForOverFulfill = false
        let backend = EngineBackend { name in if name.hasPrefix("slow") { slow.fulfill() } }
        let coordinator = try await LocalUploadCoordinator(backend: backend, store: store, root: root,
            storage: dir.appendingPathComponent("engine"), mayRun: { true }, committed: { item in
                if item.name == "fresh.txt" { fresh.fulfill() }
            })
        try await coordinator.start()
        await fulfillment(of: [slow], timeout: 5)
        try Data("data".utf8).write(to: root.appendingPathComponent("fresh.txt"))
        await fulfillment(of: [fresh], timeout: 1.8)
        let attempts = await backend.attempts
        let historicalAttempts = (attempts["slow.txt"] ?? 0) + (attempts["slow-2.txt"] ?? 0)
        // Historical recovery may use every general lane, but the reserved
        // current-session lane must stay free: the `fresh` expectation above
        // already proves it did, and this bounds how much history ran first.
        XCTAssertLessThan(historicalAttempts, LocalUploadCoordinator.uploadLaneCount,
            "Historical bodies must leave current-session capacity available")
        await coordinator.stop()
        for name in ["slow.txt", "slow-2.txt", "fresh.txt"] {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), Data("data".utf8))
        }
    }

    func testOldWaitingDirectoryDoesNotBlockFreshNestedDirectoryAndBody() async throws {
        let (dir, root, _, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Before the coordinator's event fence: this belongs only to recovery.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("slow-directory"), withIntermediateDirectories: true)
        let slow = expectation(description: "old directory request is waiting")
        let done = expectation(description: "fresh nested namespace and body commit independently")
        slow.assertForOverFulfill = false; done.assertForOverFulfill = false
        let backend = EngineBackend { name in if name == "slow-directory" { slow.fulfill() } }
        let coordinator = try await LocalUploadCoordinator(backend: backend, store: store, root: root,
            storage: dir.appendingPathComponent("engine"), mayRun: { true }, committed: { item in
                if item.relativePath == "new-parent/child/data.txt" { done.fulfill() }
            })
        try await coordinator.start()
        await fulfillment(of: [slow], timeout: 5)
        let folder = root.appendingPathComponent("new-parent/child")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("data".utf8).write(to: folder.appendingPathComponent("data.txt"))
        await fulfillment(of: [done], timeout: 3)
        await coordinator.stop()
        let attempts = await backend.directoryAttempts
        XCTAssertEqual(attempts["slow-directory"], 1)
        XCTAssertEqual(attempts["new-parent"], 1)
        XCTAssertEqual(attempts["new-parent/child"], 1)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("data.txt")), Data("data".utf8))
    }

    func testUnsentDirectoryPlanCanRetryButAmbiguousMissingResultCannotRepeatWrite() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = root.appendingPathComponent("new-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let local = try LocalUploadSnapshotter.metadata(root: root, relativePath: "new-folder")
        let context = LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "new-folder", localIdentity: local.identity)
        let backend = EngineBackend { _ in }
        await backend.configureDirectoryFault(gateClosed: true)
        do {
            _ = try await NASDirectoryCommitter.commit(backend: backend, store: store, journal: journal, parent: nil, name: "new-folder", context: context)
            XCTFail("Gate closed")
        } catch { XCTAssertTrue(error is LocalUploadConnectionWait) }
        let prepared = try await journal.directoryCreation(rootKey: rootKey, relativePath: "new-folder", localIdentity: local.identity)
        XCTAssertNil(prepared, "A positively unsent call must not leave an ambiguous write receipt")
        await backend.configureDirectoryFault(uncertain: true)
        do {
            _ = try await NASDirectoryCommitter.commit(backend: backend, store: store, journal: journal, parent: nil, name: "new-folder", context: context)
            XCTFail("Ambiguous response")
        } catch { XCTAssertEqual((error as NSError).code, NSURLErrorNetworkConnectionLost) }
        do {
            _ = try await NASDirectoryCommitter.commit(backend: backend, store: store, journal: journal, parent: nil, name: "new-folder", context: context)
            XCTFail("A missing lookup does not prove an old write cannot still commit")
        } catch { XCTAssertEqual(error as? NASDirectoryCommitError, .ownershipUncertain) }
        let attempts = await backend.directoryAttempts
        XCTAssertEqual(attempts["new-folder"], 2, "No third write after the ambiguous request")
    }

    private func fixture() throws -> (URL, MetadataStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body = dir.appendingPathComponent("captured.body")
        try Data("data".utf8).write(to: body)
        return (dir, try MetadataStore(databaseURL: dir.appendingPathComponent("catalog.sqlite")), body)
    }

    func testReplayAcrossConnectionsDoesNotRepeatNetworkWrite() async throws {
        let (dir, store, body) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let backend = CreationBackend()
        let first = try await NASNewFileCommitter.commit(backend: backend, store: store, parent: nil, name: "new.txt", contents: body)
        let secondStore = try MetadataStore(databaseURL: dir.appendingPathComponent("catalog.sqlite"))
        let replay = try await NASNewFileCommitter.commit(backend: backend, store: secondStore, parent: nil, name: "new.txt", contents: body)
        XCTAssertEqual(first.origin, .uploaded)
        XCTAssertEqual(replay.origin, .reused)
        let writes = await backend.uploads
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(replay.md5, "8d777f385d3dfec8815d20f7496026dc")
    }

    func testLostReplyIsReconciledWithoutRepeatingWrite() async throws {
        let (dir, store, body) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let backend = CreationBackend(); await backend.configure(lost: true)
        let result = try await NASNewFileCommitter.commit(backend: backend, store: store, parent: nil, name: "new.txt", contents: body)
        XCTAssertEqual(result.origin, .reconciledAfterWriteError)
        let writes = await backend.uploads
        XCTAssertEqual(writes, 1)
    }

    func testDifferentIncumbentIsNeverOverwritten() async throws {
        let (dir, store, body) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let backend = CreationBackend(); await backend.configure(existing: true, different: true)
        do {
            _ = try await NASNewFileCommitter.commit(backend: backend, store: store, parent: nil, name: "new.txt", contents: body)
            XCTFail("Do not replace existing NAS content")
        } catch SynologyNASError.api(414) { }
        let writes = await backend.uploads
        XCTAssertEqual(writes, 0)
    }

    func testUnknownPresenceAndWrongSnapshotHashAuthorizeNoWrite() async throws {
        let (dir, store, body) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let backend = CreationBackend(); await backend.configure(lookupError: true)
        do {
            _ = try await NASNewFileCommitter.commit(backend: backend, store: store, parent: nil, name: "new.txt", contents: body)
            XCTFail("Lookup failure is not proof of absence")
        } catch { }
        await backend.configure()
        do {
            _ = try await NASNewFileCommitter.commit(backend: backend, store: store, parent: nil, name: "new.txt", contents: body, expectedMD5: String(repeating: "b", count: 32))
            XCTFail("A changed captured payload cannot upload")
        } catch { XCTAssertEqual(error as? NASNewFileCommitError, .capturedBodyChanged) }
        let writes = await backend.uploads
        XCTAssertEqual(writes, 0)
    }

    func testCancellationStopsWithoutFollowupRequest() async throws {
        let (dir, store, body) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let backend = CreationBackend(); await backend.configure(cancel: true)
        do {
            _ = try await NASNewFileCommitter.commit(backend: backend, store: store, parent: nil, name: "new.txt", contents: body)
            XCTFail("Cancellation must stop the operation")
        } catch { XCTAssertEqual((error as NSError).code, NSURLErrorCancelled) }
        let reads = await backend.lookups
        XCTAssertEqual(reads, 1)
    }

    func testVersionChangeDuringRemoteHashDoesNotBecomeSuccess() async throws {
        let (dir, store, body) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let backend = CreationBackend(); await backend.configure(existing: true, changing: true)
        do {
            _ = try await NASNewFileCommitter.commit(backend: backend, store: store, parent: nil, name: "new.txt", contents: body)
            XCTFail("Hash evidence must refer to the same remote version")
        } catch { XCTAssertEqual(error as? NASNewFileCommitError, .remoteChangedDuringVerification) }
    }

    private func engineFixture() async throws -> (URL, URL, URL, MetadataStore, LocalUploadIntentJournal) {
        let (dir, store, _) = try fixture()
        let root = dir.appendingPathComponent("root"), captures = dir.appendingPathComponent("Captures")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let remoteRoot = RemoteDriveItem(id: "nas-root", parentID: nil, name: "root", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: nil, quickXorHash: nil)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([remoteRoot])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://fixture")!, rootID: "nas-root")
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "fixture-nas")
        return (dir, root, captures, store, journal)
    }

    private func enqueue(path: String, root: URL, captures: URL, journal: LocalUploadIntentJournal,
                         now: Date = Date()) async throws -> LocalUploadIntent {
        let source = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("data".utf8).write(to: source)
        let intent = try LocalUploadSnapshotter.capture(scopeID: "fixture-nas", root: root, relativePath: path, storage: captures)
        return try await journal.enqueue(intent, now: now)
    }

    func testExecutorDefersUnknownParentWithoutBlockingIndependentRootCreation() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = try await enqueue(path: "missing-parent/child.txt", root: root, captures: captures,
                                    journal: journal, now: Date().addingTimeInterval(-5))
        let fresh = try await enqueue(path: "new.txt", root: root, captures: captures, journal: journal)
        let backend = CreationBackend()
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        let outcomeB = try await executor.runOne()
        // 父目录不在 catalog：先请求一次目录观察再重试，文件内容保留。
        guard case .reobserve = outcomeB else { return XCTFail("Parent dependency must be retained, got \(outcomeB)") }
        guard case .remoteCommitted = try await executor.runOne() else { return XCTFail("Unrelated root creation must progress") }
        let oldState = try await journal.state(of: old.id), freshState = try await journal.state(of: fresh.id)
        XCTAssertEqual(oldState, "retry")
        XCTAssertEqual(freshState, "remoteCommitted", "NAS confirmation is not native acknowledgement")
        let writes = await backend.uploads
        XCTAssertEqual(writes, 1)
        let indexed = try await store.item(relativePath: "new.txt")
        XCTAssertEqual(indexed?.id, "nas-file")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("data".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: captures.appendingPathComponent(fresh.snapshotName).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("missing-parent/child.txt").path))
    }

    func testUnreadyParentBacksOffAndParentEventWakesUpload() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let item = try await enqueue(path: "missing-parent/child.txt", root: root, captures: captures, journal: journal)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let backend = CreationBackend()
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        for attempt in 0..<3 {
            guard case .reobserve = try await executor.runOne() else { return XCTFail("Expected parent wait") }
            if attempt < 2 { try await journal.parentDirectoryAvailable(rootKey: rootKey, relativePath: "missing-parent") }
        }
        let nextAttempt = try await journal.nextUploadAttemptDate()
        let next = try XCTUnwrap(nextAttempt)
        XCTAssertGreaterThan(next.timeIntervalSinceNow, 50)
        try await journal.parentDirectoryAvailable(rootKey: rootKey, relativePath: "missing-parent")
        let awakened = try await journal.claimNext()
        XCTAssertEqual(awakened?.intent.id, item.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: captures.appendingPathComponent(item.snapshotName).path))
    }

    func testMissingRemoteParentDoesNotRecreateOrLoseCapturedFile() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let parent = RemoteDriveItem(id: "known-parent", parentID: "nas-root", name: "Existing",
            relativePath: "Existing", isFolder: true, isRoot: false, isDeleted: false,
            size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        _ = try await store.applyNASCreation(parent, creationRequestID: "fixture-existing")
        let intent = try await enqueue(path: "Existing/child.txt", root: root, captures: captures, journal: journal)
        let backend = EngineBackend { _ in }
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        guard case .deferred = try await executor.runOne() else { return XCTFail("Missing remote parent must wait") }
        let attempts = await backend.directoryAttempts
        let uploads = await backend.attempts
        let state = try await journal.state(of: intent.id)
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertTrue(uploads.isEmpty)
        XCTAssertEqual(state, "retry")
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(intent.snapshotName)), Data("data".utf8))
        let indexedParent = try await store.item(relativePath: "Existing")
        XCTAssertNotNil(indexedParent)
    }

    func testUnownedCreationWaitsForRemoteParentBeforeSendingBody() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let parent = RemoteDriveItem(id: "nas-Existing", parentID: "nas-root", name: "Existing",
            relativePath: "Existing", isFolder: true, isRoot: false, isDeleted: false,
            size: 0, modifiedAt: nil, eTag: "folder-v1", cTag: "folder-v1", quickXorHash: nil,
            createdAt: Date(timeIntervalSince1970: 100))
        _ = try await store.applyNASCreation(parent, creationRequestID: "fixture-existing")
        let intent = try await enqueue(path: "Existing/child.txt", root: root, captures: captures, journal: journal)
        let body = captures.appendingPathComponent(intent.snapshotName)
        let backend = EngineBackend { _ in }
        do {
            _ = try await NASNewFileCommitter.commit(backend: backend, store: store,
                parent: parent, name: "child.txt", contents: body)
            XCTFail("A missing remote parent cannot accept a new body")
        } catch { XCTAssertEqual(error as? LocalUploadExecutionIssue, .remoteParentMissing) }
        let before = await backend.attempts
        XCTAssertTrue(before.isEmpty)
        _ = await backend.seedDirectory("Existing")
        let result = try await NASNewFileCommitter.commit(backend: backend, store: store,
            parent: parent, name: "child.txt", contents: body)
        XCTAssertEqual(result.item.relativePath, "Existing/child.txt")
        let after = await backend.attempts
        XCTAssertEqual(after["child.txt"], 1)
        XCTAssertEqual(try Data(contentsOf: body), Data("data".utf8))
    }

    func testNASPathFailureRetainsCaptureAndSchedulesRetry() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let intent = try await enqueue(path: "new.txt", root: root, captures: captures, journal: journal)
        let backend = CreationBackend()
        await backend.failWithMissingPath()
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        guard case .deferred = try await executor.runOne() else { return XCTFail("NAS path failure must wait") }
        let state = try await journal.state(of: intent.id)
        let next = try await journal.nextUploadAttemptDate()
        XCTAssertEqual(state, "retry")
        XCTAssertNotNil(next)
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(intent.snapshotName)), Data("data".utf8))
    }

    func testDirectoryExecutorDoesNotRecreateMissingRemoteParent() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let parent = RemoteDriveItem(id: "known-parent", parentID: "nas-root", name: "Existing",
            relativePath: "Existing", isFolder: true, isRoot: false, isDeleted: false,
            size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        _ = try await store.applyNASCreation(parent, creationRequestID: "fixture-existing")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Existing/child"), withIntermediateDirectories: true)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let child = try LocalUploadSnapshotter.metadata(root: root, relativePath: "Existing/child")
        try await journal.parentDirectoryAvailable(rootKey: rootKey, relativePath: "Existing")
        try await journal.enqueueDirectory(LocalDirectoryIntent(scopeID: "fixture-nas", rootKey: rootKey,
            relativePath: "Existing/child", localIdentity: child.identity))
        let backend = EngineBackend { _ in }
        let executor = LocalDirectoryExecutor(backend: backend, store: store, journal: journal,
            root: root, rootKey: rootKey, scope: "fixture-nas")
        guard case .deferred = try await executor.runOne() else { return XCTFail("Missing parent must wait") }
        let attempts = await backend.directoryAttempts
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Existing/child").path))
        let indexedParent = try await store.item(relativePath: "Existing")
        XCTAssertNotNil(indexedParent)
    }

    func testNewDirectoryBelowCatalogParentPublishesSchedulingDependency() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let parent = RemoteDriveItem(id: "known-parent", parentID: "nas-root", name: "Existing",
            relativePath: "Existing", isFolder: true, isRoot: false, isDeleted: false,
            size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        _ = try await store.applyNASCreation(parent, creationRequestID: "fixture-existing")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Existing/new-child"), withIntermediateDirectories: true)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        try await journal.recordFileEvents([.init(relativePath: "Existing/new-child", eventID: 1, flags: 0x20000)], rootKey: rootKey, through: 1)
        let discovery = LocalUploadDiscovery(store: store, journal: journal, scopeID: "fixture-nas", root: root, rootKey: rootKey, captures: captures)
        guard case .directoryQueued = try await discovery.runOne() else { return XCTFail("Expected a durable child intent") }
        let revision = try await journal.parentAvailabilityRevision(relativePath: "Existing")
        XCTAssertGreaterThan(revision, 0, "Existing catalog parents do not have a new-directory completion to publish their dependency")
        let runnable = try await journal.claimDirectory(rootKey: rootKey)
        XCTAssertEqual(runnable?.intent.relativePath, "Existing/new-child")
        let notYetRemote = try await store.item(relativePath: "Existing/new-child")
        XCTAssertNil(notYetRemote, "Scheduling eligibility must not pretend the remote directory was created")
    }

    func testExecutorDoesNotUploadAnObsoleteCaptureOrDifferentNASScope() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let item = try await enqueue(path: "new.txt", root: root, captures: captures, journal: journal)
        try Data("edited after capture".utf8).write(to: root.appendingPathComponent("new.txt"))
        let backend = CreationBackend()
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        let outcomeA = try await executor.runOne()
        // 捕获之后文件又被改动：当前实现把旧代标记为 superseded 并重新观察本地，
        // 不会把过期字节上传上去。
        if case .reobserve = outcomeA {} else { return XCTFail("Changed generation must reobserve, got \(outcomeA)") }
        let state = try await journal.state(of: item.id)
        XCTAssertEqual(state, "superseded")
        let other = try await enqueue(path: "other.txt", root: root, captures: captures, journal: journal)
        let wrongScope = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "different-nas", root: root, captures: captures)
        guard case .deferred = try await wrongScope.runOne() else { return XCTFail("A different scope cannot receive captured bytes") }
        let otherState = try await journal.state(of: other.id)
        XCTAssertEqual(otherState, "blocked", "不同 scope 不得消费捕获的字节")
        let writes = await backend.uploads
        XCTAssertEqual(writes, 0)
    }

    func testPauseAfterLeaseDoesNotPermanentlyBlockCapturedUpload() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let item = try await enqueue(path: "new.txt", root: root, captures: captures, journal: journal)
        let backend = CreationBackend(), pause = PauseAfterClaim()
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures, mayRun: { pause.mayRun() })
        guard case .deferred = try await executor.runOne() else { return XCTFail("Pause should retain captured work") }
        let state = try await journal.state(of: item.id)
        XCTAssertEqual(state, "retry", "Pause is not a permanent configuration mismatch")
        let writes = await backend.uploads
        XCTAssertEqual(writes, 0)
    }

    func testNormalFilesystemWritePersistsDiscoveryAndCommitsThroughSharedExecutor() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let observed = expectation(description: "normal write persisted by real filesystem watcher")
        observed.assertForOverFulfill = false
        let watcher = try LocalFileEventWatcher(root: root, since: nil) { events, through, rescan in
            let fixtureEvents = events.filter { $0.relativePath == "new.txt" }
            guard !fixtureEvents.isEmpty else { return }
            Task {
                do {
                    try await journal.recordFileEvents(fixtureEvents, rootKey: rootKey, through: through, requiresRescan: rescan)
                    observed.fulfill()
                } catch { XCTFail("Persist delivered events before advancing history: \(error)") }
            }
        }
        defer { watcher.stop() }
        try Data("data".utf8).write(to: root.appendingPathComponent("new.txt"))
        await fulfillment(of: [observed], timeout: 8)
        watcher.stop()
        // Reopen instead of carrying any in-memory candidate into the worker.
        let reopened = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "fixture-nas")
        let discovery = LocalUploadDiscovery(store: store, journal: reopened, scopeID: "fixture-nas",
            root: root, rootKey: rootKey, captures: captures)
        guard case let .captured(intent) = try await discovery.runOne() else { return XCTFail("A normal unindexed local file must become owned work") }
        let backend = CreationBackend()
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: reopened,
            scopeID: "fixture-nas", root: root, captures: captures)
        guard case .remoteCommitted = try await executor.runOne() else { return XCTFail("Discovered creation must reach verified NAS commit") }
        let state = try await reopened.state(of: intent.id)
        let writes = await backend.uploads
        XCTAssertEqual(state, "remoteCommitted"); XCTAssertEqual(writes, 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("data".utf8))
    }

    func testKnownRemoteHydrationEventDoesNotCloneOrScheduleAnotherUpload() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("data".utf8).write(to: root.appendingPathComponent("new.txt"))
        let backend = CreationBackend()
        let known = await backend.record()
        try await store.applyRemoteCreation(known)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        try await journal.recordFileEvents([.init(relativePath: "new.txt", eventID: 1, flags: 0x11500)], rootKey: rootKey, through: 1)
        let discovery = LocalUploadDiscovery(store: store, journal: journal, scopeID: "fixture-nas",
            root: root, rootKey: rootKey, captures: captures)
        guard case .handled = try await discovery.runOne() else { return XCTFail("Known remote identity belongs to native lane") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: captures.path), "A hydration event must not read/clone known remote content")
        let intent = try await journal.claimNext()
        XCTAssertNil(intent)
    }

    func testUnindexedDirectoryKeepsDependencyAndDurablyDiscoversChildrenWithoutNASMerge() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = root.appendingPathComponent("local-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("data".utf8).write(to: folder.appendingPathComponent("child.txt"))
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        try await journal.recordFileEvents([.init(relativePath: "local-folder", eventID: 1, flags: 0x21500)], rootKey: rootKey, through: 1)
        let discovery = LocalUploadDiscovery(store: store, journal: journal, scopeID: "fixture-nas",
            root: root, rootKey: rootKey, captures: captures)
        guard case .directoryQueued = try await discovery.runOne() else { return XCTFail("Unknown directory must retain an ownership dependency") }
        guard case let .captured(child) = try await discovery.runOne() else { return XCTFail("Parent wait must not erase child discovery") }
        XCTAssertEqual(child.relativePath, "local-folder/child.txt")
        let indexedParent = try await store.item(relativePath: "local-folder")
        XCTAssertNil(indexedParent, "Discovery cannot merge/create a remote directory without ownership evidence")
    }

    func testCoordinatorAutomaticallyWakesIndependentLanesAndRecoversWritesMadeWhileStopped() async throws {
        let (dir, root, _, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stuckBegan = expectation(description: "failed task is attempted")
        let slowBegan = expectation(description: "slow task holds one upload lane")
        let fastDone = expectation(description: "fresh file commits while slow/failed work remains")
        let slowDone = expectation(description: "slow file eventually commits")
        let resumedDone = expectation(description: "offline creation is found after restart")
        for expected in [stuckBegan, slowBegan, fastDone, slowDone, resumedDone] { expected.assertForOverFulfill = false }
        let backend = EngineBackend { name in
            if name == "stuck.txt" { stuckBegan.fulfill() }
            if name == "slow.txt" { slowBegan.fulfill() }
        }
        let coordinator = try await LocalUploadCoordinator(backend: backend, store: store, root: root,
            storage: dir.appendingPathComponent("engine"), mayRun: { true }, committed: { item in
                if item.name == "fast.txt" { fastDone.fulfill() }
                if item.name == "slow.txt" { slowDone.fulfill() }
                if item.name == "after-restart.txt" { resumedDone.fulfill() }
            })
        async let firstStart: Void = coordinator.start()
        async let duplicateStart: Void = coordinator.start()
        _ = try await (firstStart, duplicateStart)
        try Data("data".utf8).write(to: root.appendingPathComponent("stuck.txt"))
        await fulfillment(of: [stuckBegan], timeout: 5)
        try Data("data".utf8).write(to: root.appendingPathComponent("slow.txt"))
        await fulfillment(of: [slowBegan], timeout: 5)
        try Data("data".utf8).write(to: root.appendingPathComponent("fast.txt"))
        await fulfillment(of: [fastDone], timeout: 1.8)
        await fulfillment(of: [slowDone], timeout: 5)
        async let firstStop: Void = coordinator.stop()
        async let duplicateStop: Void = coordinator.stop()
        _ = await (firstStop, duplicateStop)
        try Data("data".utf8).write(to: root.appendingPathComponent("after-restart.txt"))
        try await coordinator.start()
        await fulfillment(of: [resumedDone], timeout: 5)
        await coordinator.stop()
        let attempts = await backend.attempts
        XCTAssertEqual(attempts["fast.txt"], 1)
        XCTAssertEqual(attempts["after-restart.txt"], 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("stuck.txt")), Data("data".utf8))
    }

    func testEventChannelOverflowRetainsOnlyDurablePrefixForReplay() async {
        let channel = LocalFileEventChannel(capacity: 2)
        for id: UInt64 in 1...5 { channel.send([.init(relativePath: "\(id).txt", eventID: id, flags: 0)], through: id, rescan: false) }
        var accepted: [UInt64] = []
        for await batch in channel.stream { accepted.append(batch.through) }
        XCTAssertEqual(accepted, [1, 2], "Overflow cannot advance a cursor over discarded earlier events")
    }

    func testMetadataBackfillPrunesKnownFilesButKeepsDirectoriesAndUnknownChildren() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("data".utf8).write(to: root.appendingPathComponent("aaa-known.txt"))
        let known = RemoteDriveItem(id: "known", parentID: "nas-root", name: "aaa-known.txt", relativePath: "aaa-known.txt",
            isFolder: false, isRoot: false, isDeleted: false, size: 4, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        try await store.applyRemoteCreation(known)
        let folder = root.appendingPathComponent("local-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("data".utf8).write(to: folder.appendingPathComponent("child.txt"))
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        try await journal.recordFileEvents([.init(relativePath: "", eventID: 1, flags: 0x20000)], rootKey: rootKey, through: 1)
        let discovery = LocalUploadDiscovery(store: store, journal: journal, scopeID: "fixture-nas", root: root, rootKey: rootKey, captures: captures)
        guard case .handled = try await discovery.runOne() else { return XCTFail("Root backfill must persist children") }
        let next = try await journal.nextFileObservation(rootKey: rootKey)
        XCTAssertEqual(next?.relativePath, "local-folder", "Known file must be pruned before it becomes a redundant observation")
        guard case .directoryQueued = try await discovery.runOne() else { return XCTFail("Directory ownership remains pending") }
        guard case let .captured(child) = try await discovery.runOne() else { return XCTFail("Unknown child must remain discoverable") }
        XCTAssertEqual(child.relativePath, "local-folder/child.txt")
    }

    func testLocalDirectoryRenameMovesOwnedRemoteDirectoryInsteadOfCreatingDuplicate() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let originalURL = root.appendingPathComponent("before")
        try FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: true)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let identity = try LocalUploadSnapshotter.metadata(root: root, relativePath: "before").identity
        let backend = EngineBackend { _ in }
        let original = try await NASDirectoryCommitter.commit(backend: backend, store: store,
            journal: journal, parent: nil, name: "before",
            context: LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "before", localIdentity: identity))
        _ = try await store.applyNASCreation(original)
        try FileManager.default.moveItem(at: originalURL, to: root.appendingPathComponent("after"))

        let moved = try await NASDirectoryCommitter.commit(backend: backend, store: store,
            journal: journal, parent: nil, name: "after",
            context: LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "after", localIdentity: identity))

        XCTAssertEqual(moved.id, original.id)
        XCTAssertEqual(moved.relativePath, "after")
        XCTAssertEqual(moved.createdAt, original.createdAt)
        let attempts = await backend.directoryAttempts
        XCTAssertEqual(attempts, ["before": 1])
        let oldRemote = await backend.itemAtExactPath(relativePath: "before")
        let newRemote = await backend.itemAtExactPath(relativePath: "after")
        let oldReceipt = try await journal.directoryCreation(rootKey: rootKey, relativePath: "before", localIdentity: identity)
        let newReceipt = try await journal.directoryCreation(rootKey: rootKey, relativePath: "after", localIdentity: identity)
        let catalogPath = try await store.item(id: original.id)?.relativePath
        XCTAssertNil(oldRemote)
        XCTAssertNotNil(newRemote)
        XCTAssertNil(oldReceipt)
        XCTAssertEqual(newReceipt?.remote?.relativePath, "after")
        XCTAssertEqual(catalogPath, "after")
    }

    func testLocalDirectoryRenameAllowsDifferentDirectoryToReappearAtOldPath() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let originalURL = root.appendingPathComponent("before")
        try FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: true)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let identity = try LocalUploadSnapshotter.metadata(root: root, relativePath: "before").identity
        let backend = EngineBackend { _ in }
        let original = try await NASDirectoryCommitter.commit(backend: backend, store: store,
            journal: journal, parent: nil, name: "before",
            context: LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "before", localIdentity: identity))
        _ = try await store.applyNASCreation(original)
        try FileManager.default.moveItem(at: originalURL, to: root.appendingPathComponent("after"))
        try FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: true)
        let replacementIdentity = try LocalUploadSnapshotter.metadata(root: root, relativePath: "before").identity
        XCTAssertNotEqual(replacementIdentity, identity)

        let moved = try await NASDirectoryCommitter.commit(backend: backend, store: store,
            journal: journal, parent: nil, name: "after",
            context: LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "after", localIdentity: identity))

        XCTAssertEqual(moved.id, original.id)
        XCTAssertEqual(moved.relativePath, "after")
        XCTAssertEqual(moved.createdAt, original.createdAt)
        let remote = await backend.itemAtExactPath(relativePath: "after")
        let receipt = try await journal.directoryCreation(rootKey: rootKey, relativePath: "after", localIdentity: identity)
        XCTAssertNotNil(remote)
        XCTAssertEqual(receipt?.remote?.relativePath, "after")
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))
        XCTAssertEqual(try LocalUploadSnapshotter.metadata(root: root, relativePath: "before").identity, replacementIdentity)
    }

    func testDirectoryMoveErrorAfterRemoteWriteRecoversReceiptWithoutRepeatingMove() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let originalURL = root.appendingPathComponent("before")
        try FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: true)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let identity = try LocalUploadSnapshotter.metadata(root: root, relativePath: "before").identity
        let backend = EngineBackend { _ in }
        let original = try await NASDirectoryCommitter.commit(backend: backend, store: store,
            journal: journal, parent: nil, name: "before",
            context: LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "before", localIdentity: identity))
        _ = try await store.applyNASCreation(original)
        try FileManager.default.moveItem(at: originalURL, to: root.appendingPathComponent("after"))
        await backend.loseMoveDirectoryReply()

        let moved = try await NASDirectoryCommitter.commit(backend: backend, store: store,
            journal: journal, parent: nil, name: "after",
            context: LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "after", localIdentity: identity))

        XCTAssertEqual(moved.id, original.id)
        XCTAssertEqual(moved.relativePath, "after")
        let oldRemote = await backend.itemAtExactPath(relativePath: "before")
        let newRemote = await backend.itemAtExactPath(relativePath: "after")
        let oldReceipt = try await journal.directoryCreation(rootKey: rootKey, relativePath: "before", localIdentity: identity)
        let newReceipt = try await journal.directoryCreation(rootKey: rootKey, relativePath: "after", localIdentity: identity)
        XCTAssertNil(oldRemote)
        XCTAssertNotNil(newRemote)
        XCTAssertNil(oldReceipt)
        XCTAssertEqual(newReceipt?.remote?.relativePath, "after")
    }

    func testDirectoryMoveReceiptRecoveryDoesNotRepeatMoveOrCreation() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let originalURL = root.appendingPathComponent("before")
        try FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: true)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let identity = try LocalUploadSnapshotter.metadata(root: root, relativePath: "before").identity
        let backend = EngineBackend { _ in }
        let original = try await NASDirectoryCommitter.commit(backend: backend, store: store,
            journal: journal, parent: nil, name: "before",
            context: LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "before", localIdentity: identity))
        _ = try await store.applyNASCreation(original)
        try FileManager.default.moveItem(at: originalURL, to: root.appendingPathComponent("after"))
        _ = try await backend.moveDirectory(original, to: nil, name: "after", store: store, rootID: "nas-root")

        let recovered = try await NASDirectoryCommitter.commit(backend: backend, store: store,
            journal: journal, parent: nil, name: "after",
            context: LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "after", localIdentity: identity))

        XCTAssertEqual(recovered.id, original.id)
        let attempts = await backend.directoryAttempts
        let oldRemote = await backend.itemAtExactPath(relativePath: "before")
        let newRemote = await backend.itemAtExactPath(relativePath: "after")
        let oldReceipt = try await journal.directoryCreation(rootKey: rootKey, relativePath: "before", localIdentity: identity)
        let newReceipt = try await journal.directoryCreation(rootKey: rootKey, relativePath: "after", localIdentity: identity)
        XCTAssertEqual(attempts, ["before": 1])
        XCTAssertNil(oldRemote)
        XCTAssertNotNil(newRemote)
        XCTAssertNil(oldReceipt)
        XCTAssertEqual(newReceipt?.remote?.relativePath, "after")
    }

    func testDirectoryRenameCollisionPreservesBothDirectories() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let originalURL = root.appendingPathComponent("before")
        try FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: true)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let identity = try LocalUploadSnapshotter.metadata(root: root, relativePath: "before").identity
        let backend = EngineBackend { _ in }
        _ = try await NASDirectoryCommitter.commit(backend: backend, store: store,
            journal: journal, parent: nil, name: "before",
            context: LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "before", localIdentity: identity))
        try FileManager.default.moveItem(at: originalURL, to: root.appendingPathComponent("after"))
        _ = await backend.seedDirectory("after", birth: Date(timeIntervalSince1970: 200))

        do {
            _ = try await NASDirectoryCommitter.commit(backend: backend, store: store,
                journal: journal, parent: nil, name: "after",
                context: LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "after", localIdentity: identity))
            XCTFail("A different destination must not be overwritten or adopted")
        } catch {
            XCTAssertEqual(error as? NASDirectoryCommitError, .ownershipUncertain)
        }
        let oldRemote = await backend.itemAtExactPath(relativePath: "before")
        let newRemote = await backend.itemAtExactPath(relativePath: "after")
        XCTAssertNotNil(oldRemote)
        XCTAssertEqual(newRemote?.createdAt, Date(timeIntervalSince1970: 200))
    }

    func testDirectoryReceiptReusesOnlySameLocalIdentityAndServerBirthAfterChildChanges() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = root.appendingPathComponent("owned")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let local = try LocalUploadSnapshotter.metadata(root: root, relativePath: "owned")
        let context = LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "owned", localIdentity: local.identity)
        let backend = EngineBackend { _ in }
        _ = try await NASDirectoryCommitter.commit(backend: backend, store: store, journal: journal, parent: nil, name: "owned", context: context)
        _ = await backend.seedDirectory("owned", version: "folder-changed-by-children")
        _ = try await NASDirectoryCommitter.commit(backend: backend, store: store, journal: journal, parent: nil, name: "owned", context: context)
        let attempts = await backend.directoryAttempts
        XCTAssertEqual(attempts["owned"], 1)
        _ = await backend.seedDirectory("owned", birth: Date(timeIntervalSince1970: 101))
        do {
            _ = try await NASDirectoryCommitter.commit(backend: backend, store: store, journal: journal, parent: nil, name: "owned", context: context)
            XCTFail("A replacement NAS directory is not the owned creation")
        } catch { XCTAssertEqual(error as? NASDirectoryCommitError, .ownershipUncertain) }
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("original-preserved"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let replacement = try LocalUploadSnapshotter.metadata(root: root, relativePath: "owned")
        let replacementContext = LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "owned", localIdentity: replacement.identity)
        do {
            _ = try await NASDirectoryCommitter.commit(backend: backend, store: store, journal: journal, parent: nil, name: "owned", context: replacementContext)
            XCTFail("A new local directory at the old pathname cannot inherit its receipt")
        } catch SynologyNASError.api(414) { }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("original-preserved").path))
    }

    func testLostDirectoryCreateReplyCannotFabricateOwnershipOrRepeatCreation() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("uncertain"), withIntermediateDirectories: true)
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let local = try LocalUploadSnapshotter.metadata(root: root, relativePath: "uncertain")
        let context = LocalDirectoryContext(root: root, rootKey: rootKey, relativePath: "uncertain", localIdentity: local.identity)
        let backend = EngineBackend { _ in }; await backend.loseDirectoryReply()
        do {
            _ = try await NASDirectoryCommitter.commit(backend: backend, store: store, journal: journal, parent: nil, name: "uncertain", context: context)
            XCTFail("A lost create reply is not positive ownership evidence")
        } catch { XCTAssertEqual((error as NSError).code, NSURLErrorNetworkConnectionLost) }
        do {
            _ = try await NASDirectoryCommitter.commit(backend: backend, store: store, journal: journal, parent: nil, name: "uncertain", context: context)
            XCTFail("Do not merge a directory after ambiguous creation")
        } catch { XCTAssertEqual(error as? NASDirectoryCommitError, .ownershipUncertain) }
        let attempts = await backend.directoryAttempts
        XCTAssertEqual(attempts["uncertain"], 1)
        let receipt = try await journal.directoryCreation(rootKey: rootKey, relativePath: "uncertain", localIdentity: local.identity)
        XCTAssertEqual(receipt?.state, "planned")
    }

    func testCoordinatorCreatesNewNestedDirectoriesAndUploadsChildWithoutManualQueueing() async throws {
        let (dir, root, _, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let complete = expectation(description: "new nested directory and body automatically committed")
        complete.assertForOverFulfill = false
        let backend = EngineBackend { _ in }
        let coordinator = try await LocalUploadCoordinator(backend: backend, store: store, root: root,
            storage: dir.appendingPathComponent("engine"), mayRun: { true }, committed: { item in
                if item.relativePath == "fresh/deep/data.txt" { complete.fulfill() }
            })
        try await coordinator.start()
        let nested = root.appendingPathComponent("fresh/deep")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("data".utf8).write(to: nested.appendingPathComponent("data.txt"))
        await fulfillment(of: [complete], timeout: 8)
        await coordinator.stop()
        let directoryAttempts = await backend.directoryAttempts
        XCTAssertEqual(directoryAttempts["fresh"], 1)
        XCTAssertEqual(directoryAttempts["fresh/deep"], 1)
        XCTAssertEqual(try Data(contentsOf: nested.appendingPathComponent("data.txt")), Data("data".utf8))
    }

    func testWaitingDirectoryNetworkRequestDoesNotBlockLiveRootFileDiscovery() async throws {
        let (dir, root, _, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let slowBegan = expectation(description: "directory network request is waiting")
        let fastDone = expectation(description: "reserved file discovery completes independently")
        slowBegan.assertForOverFulfill = false; fastDone.assertForOverFulfill = false
        let backend = EngineBackend { name in if name == "slow-directory" { slowBegan.fulfill() } }
        let coordinator = try await LocalUploadCoordinator(backend: backend, store: store, root: root,
            storage: dir.appendingPathComponent("engine"), mayRun: { true }, committed: { item in
                if item.relativePath == "fast.txt" { fastDone.fulfill() }
            })
        try await coordinator.start()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("slow-directory"), withIntermediateDirectories: true)
        await fulfillment(of: [slowBegan], timeout: 5)
        try Data("data".utf8).write(to: root.appendingPathComponent("fast.txt"))
        await fulfillment(of: [fastDone], timeout: 2)
        let pendingDirectory = await backend.items["slow-directory"]
        XCTAssertNil(pendingDirectory)
        await coordinator.stop()
        let attempts = await backend.attempts
        XCTAssertEqual(attempts["fast.txt"], 1)
    }
}

extension NASNewFileCommitterTests {
    func testGenerationC2CapturedDuringC1UploadAdvancesVerifiedBaseline() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c1 = try await enqueue(path: "new.txt", root: root, captures: captures, journal: journal)
        let started = expectation(description: "C1 body is already in flight")
        let backend = GenerationCommitBackend { started.fulfill() }
        let firstExecutor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        let first = Task { try await firstExecutor.runOne() }
        await fulfillment(of: [started], timeout: 4)
        let file = root.appendingPathComponent("new.txt")
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0); try handle.write(contentsOf: Data("EDIT".utf8)); try handle.close()
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let discovery = LocalUploadDiscovery(store: store, journal: journal, scopeID: "fixture-nas",
            root: root, rootKey: rootKey, captures: captures)
        try await journal.recordFileEvents([.init(relativePath: "new.txt", eventID: 100, flags: 0x11000)], rootKey: rootKey, through: 100)
        let outcome = try await discovery.runOne()
        await backend.release()
        let firstResult = try await first.value
        guard case .remoteCommitted = firstResult else { return XCTFail("C1 baseline must actually be verified") }
        guard case let .captured(c2) = outcome else { return XCTFail("C2 must be captured before the C1 catalog commit") }
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        let result = try await executor.runOne()
        guard case .remoteCommitted = result else { return XCTFail("C2 must advance the positively owned baseline") }
        let c1State = try await journal.state(of: c1.id), c2State = try await journal.state(of: c2.id)
        XCTAssertEqual(c1State, "remoteCommitted")
        XCTAssertEqual(c2State, "remoteCommitted")
        let remoteBefore = await backend.bodies["new.txt"]
        XCTAssertEqual(remoteBefore, Data("EDIT".utf8))
        let retained = await backend.preserved
        XCTAssertEqual(retained, [Data("data".utf8)], "C1 remains preserved by the safe replacement backend")
        XCTAssertEqual(try Data(contentsOf: file), Data("EDIT".utf8))
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(c1.snapshotName)), Data("data".utf8))
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(c2.snapshotName)), Data("EDIT".utf8))
        let unrelated = try await enqueue(path: "after.txt", root: root, captures: captures, journal: journal)
        let next = try await executor.runOne()
        guard case .remoteCommitted = next else { return XCTFail("The individual block must not block another object") }
        let unrelatedState = try await journal.state(of: unrelated.id)
        XCTAssertEqual(unrelatedState, "remoteCommitted")
    }

    func testGenerationC2AfterC1CommitRemainsOwnedAndUploads() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try await enqueue(path: "new.txt", root: root, captures: captures, journal: journal)
        let backend = GenerationCommitBackend { }
        await backend.release()
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        let first = try await executor.runOne()
        guard case .remoteCommitted = first else { return XCTFail("C1 must be confirmed first") }
        try Data("EDIT".utf8).write(to: root.appendingPathComponent("new.txt"))
        let generation = try LocalUploadSnapshotter.currentGeneration(root: root, relativePath: "new.txt")
        let rootKey = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        try await journal.recordFileEvents([.init(relativePath: "new.txt", eventID: 101, flags: 0x11000)], rootKey: rootKey, through: 101)
        let discovery = LocalUploadDiscovery(store: store, journal: journal, scopeID: "fixture-nas",
            root: root, rootKey: rootKey, captures: captures)
        let outcome = try await discovery.runOne()
        guard case .captured = outcome else { return XCTFail("An owned C2 must remain in the common generation lane") }
        let capture = try await journal.capturedIntent(relativePath: "new.txt", sourceGeneration: generation)
        XCTAssertNotNil(capture)
        let second = try await executor.runOne()
        guard case .remoteCommitted = second else { return XCTFail("C2 must upload after C1 is cataloged") }
        let remote = await backend.bodies["new.txt"]
        XCTAssertEqual(remote, Data("EDIT".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("EDIT".utf8))
    }
}

extension NASNewFileCommitterTests {
    private func capturedGeneration(_ body: String, root: URL, captures: URL) throws -> (LocalUploadIntent, NASFileGenerationContext) {
        try Data(body.utf8).write(to: root.appendingPathComponent("new.txt"))
        let intent = try LocalUploadSnapshotter.capture(scopeID: "fixture-nas", root: root, relativePath: "new.txt", storage: captures)
        let rootIdentity = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        return (intent, try NASFileGenerationContext(root: root, rootIdentity: rootIdentity,
            relativePath: "new.txt", sourceGeneration: intent.sourceGeneration))
    }
    private func commitGeneration(_ captured: (LocalUploadIntent, NASFileGenerationContext), captures: URL,
                                  store: MetadataStore, backend: any NASNewFileBackend) async throws -> VerifiedNASFileCommit {
        try await NASNewFileCommitter.commit(backend: backend, store: store, parent: nil, name: "new.txt",
            contents: captures.appendingPathComponent(captured.0.snapshotName), expectedMD5: captured.0.expectedMD5, context: captured.1)
    }

    func testExecutorDefersDifferentPendingGenerationBeforeStartingTransfer() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = try capturedGeneration("old", root: root, captures: captures)
        var record = NASFileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: old.1.rootIdentity, localIdentity: old.1.localIdentity)
        record.pending = NASPendingFileGeneration(sourceGeneration: old.0.sourceGeneration,
            md5: old.0.expectedMD5, base: nil)
        try await store.saveFileGenerationRecord(record)
        let newer = try await enqueue(path: "new.txt", root: root, captures: captures, journal: journal)
        let backend = CreationBackend()
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        guard case .deferred = try await executor.runOne() else { return XCTFail("Must retain the newer generation") }
        let transfers = try await store.recentTransfers(direction: .upload, limit: 10)
        let writes = await backend.uploads
        let state = try await journal.state(of: newer.id)
        XCTAssertTrue(transfers.isEmpty)
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(state, "retry")
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(old.0.snapshotName)), Data("old".utf8))
    }

    func testConfirmedMoveRebindsOnlyAfterOriginalPathDisappears() async throws {
        let (dir, root, captures, _, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = try capturedGeneration("one", root: root, captures: captures)
        _ = try await journal.planFileIdentity(rootKey: original.1.rootIdentity, relativePath: "new.txt", localIdentity: original.1.localIdentity)
        let old = RemoteDriveItem(id: "same", parentID: "nas-root", name: "new.txt", relativePath: "new.txt", isFolder: false, isRoot: false, isDeleted: false, size: 3, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        let moved = RemoteDriveItem(id: "same", parentID: "nas-root", name: "renamed.txt", relativePath: "renamed.txt", isFolder: false, isRoot: false, isDeleted: false, size: 3, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("renamed.txt"))
        let rebound = try await NASConfirmedFileMove.reconcile(root: root, journal: journal, from: old, to: moved)
        let newOwner = try await journal.planFileIdentity(rootKey: original.1.rootIdentity, relativePath: "renamed.txt", localIdentity: original.1.localIdentity)
        let oldOwner = try await journal.planFileIdentity(rootKey: original.1.rootIdentity, relativePath: "new.txt", localIdentity: original.1.localIdentity)
        XCTAssertTrue(rebound); XCTAssertTrue(newOwner); XCTAssertFalse(oldOwner)
    }

    func testConfirmedMoveDoesNotAdoptASeparateCopyWhileOldPathExists() async throws {
        let (dir, root, captures, _, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = try capturedGeneration("one", root: root, captures: captures)
        _ = try await journal.planFileIdentity(rootKey: original.1.rootIdentity, relativePath: "new.txt", localIdentity: original.1.localIdentity)
        let old = RemoteDriveItem(id: "same", parentID: "nas-root", name: "new.txt", relativePath: "new.txt", isFolder: false, isRoot: false, isDeleted: false, size: 3, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        let moved = RemoteDriveItem(id: "same", parentID: "nas-root", name: "renamed.txt", relativePath: "renamed.txt", isFolder: false, isRoot: false, isDeleted: false, size: 3, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        try FileManager.default.copyItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("renamed.txt"))
        let rebound = try await NASConfirmedFileMove.reconcile(root: root, journal: journal, from: old, to: moved)
        let oldOwner = try await journal.planFileIdentity(rootKey: original.1.rootIdentity, relativePath: "new.txt", localIdentity: original.1.localIdentity)
        XCTAssertFalse(rebound); XCTAssertTrue(oldOwner)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("renamed.txt")), Data("one".utf8))
    }

    func testConfirmedMoveKeepsHardLinkedIdentityClaimUnchanged() async throws {
        let (dir, root, captures, _, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = try capturedGeneration("one", root: root, captures: captures)
        _ = try await journal.planFileIdentity(rootKey: original.1.rootIdentity, relativePath: "new.txt", localIdentity: original.1.localIdentity)
        let old = RemoteDriveItem(id: "same", parentID: "nas-root", name: "new.txt", relativePath: "new.txt", isFolder: false, isRoot: false, isDeleted: false, size: 3, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        let moved = RemoteDriveItem(id: "same", parentID: "nas-root", name: "renamed.txt", relativePath: "renamed.txt", isFolder: false, isRoot: false, isDeleted: false, size: 3, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        try FileManager.default.linkItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("other-link.txt"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("renamed.txt"))
        let rebound = try await NASConfirmedFileMove.reconcile(root: root, journal: journal, from: old, to: moved)
        let oldOwner = try await journal.planFileIdentity(rootKey: original.1.rootIdentity, relativePath: "new.txt", localIdentity: original.1.localIdentity)
        XCTAssertFalse(rebound); XCTAssertTrue(oldOwner)
        let movedAttributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("renamed.txt").path)
        let linkAttributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("other-link.txt").path)
        XCTAssertEqual(movedAttributes[.systemFileNumber] as? NSNumber, linkAttributes[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("other-link.txt")), Data("one".utf8))
    }

    func testExecutorBlocksNumberedReplayOfConfirmedPhysicalFile() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let old = try capturedGeneration("one", root: root, captures: captures)
        _ = try await backend.uploadNewFile(in: nil, name: "new.txt",
            contents: captures.appendingPathComponent(old.0.snapshotName), progress: nil)
        _ = try await journal.enqueue(old.0)
        let claimed = try await journal.claimNext()
        let lease = try XCTUnwrap(claimed)
        try await journal.confirmRemoteCommit(lease, remoteID: "remote", remoteVersion: "v1", confirmedMD5: old.0.expectedMD5)
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("new 188.txt"))
        let replay = try LocalUploadSnapshotter.capture(scopeID: "fixture-nas", root: root,
            relativePath: "new 188.txt", storage: captures, expectedRootIdentity: old.1.rootIdentity)
        _ = try await journal.enqueue(replay)
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        guard case .deferred = try await executor.runOne() else { return XCTFail("Numbered replay must be held") }
        let state = try await journal.state(of: replay.id)
        let uploads = await backend.uploads
        XCTAssertEqual(state, "blocked"); XCTAssertEqual(uploads, 1)
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(replay.snapshotName)), Data("one".utf8))
    }

    func testExecutorReconcilesEquivalentPositiveReceiptWithoutFakingNativeConfirmation() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let old = try capturedGeneration("one", root: root, captures: captures)
        let remote = try await backend.uploadNewFile(in: nil, name: "new.txt",
            contents: captures.appendingPathComponent(old.0.snapshotName), progress: nil)
        var previous = NASFileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: old.1.rootIdentity, localIdentity: old.1.localIdentity)
        previous.pending = NASPendingFileGeneration(sourceGeneration: old.0.sourceGeneration,
            md5: old.0.expectedMD5, base: nil)
        previous.pending?.positiveCreateResponse = remote
        try await store.saveFileGenerationRecord(previous)
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("old.txt"))
        let current = try capturedGeneration("one", root: root, captures: captures)
        _ = try await journal.enqueue(current.0)
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        guard case let .remoteCommitted(item) = try await executor.runOne() else {
            return XCTFail("Verified equivalent generation should settle without a write")
        }
        let state = try await journal.state(of: current.0.id)
        let archived = try await store.archivedEquivalentGeneration(previous)
        let record = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        let nativePending = try await store.needsNativeContentConfirmation(scopeID: "fixture-nas", item: item)
        XCTAssertEqual(state, "remoteCommitted"); XCTAssertEqual(archived, previous)
        XCTAssertFalse(record?.baseline?.hasMutationAuthority ?? true)
        XCTAssertTrue(nativePending, "A background check cannot acknowledge the system callback")
        let uploads = await backend.uploads, replacements = await backend.replacements
        XCTAssertEqual(uploads, 1); XCTAssertEqual(replacements, 0)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("old.txt")), Data("one".utf8))
    }

    func testCoordinatorRearmsOnlyEligibleEquivalentRetryOnStart() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let old = try capturedGeneration("one", root: root, captures: captures)
        let remote = try await backend.uploadNewFile(in: nil, name: "new.txt",
            contents: captures.appendingPathComponent(old.0.snapshotName), progress: nil)
        var prior = NASFileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: old.1.rootIdentity, localIdentity: old.1.localIdentity)
        prior.pending = NASPendingFileGeneration(sourceGeneration: old.0.sourceGeneration,
            md5: old.0.expectedMD5, base: nil)
        prior.pending?.positiveCreateResponse = remote
        try await store.saveFileGenerationRecord(prior)
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("old.txt"))
        let current = try capturedGeneration("one", root: root, captures: captures)
        _ = try await journal.enqueue(current.0)
        let claimed = try await journal.claimNext()
        let lease = try XCTUnwrap(claimed)
        try await journal.deferUpload(lease, detail: NASNewFileCommitError.pendingOtherGeneration.localizedDescription,
            retryAt: Date().addingTimeInterval(900))
        let done = expectation(description: "eligible old generation is rearmed and verified")
        done.assertForOverFulfill = false
        let coordinator = try await LocalUploadCoordinator(backend: backend, store: store, root: root,
            storage: dir, mayRun: { true }, committed: { item in
                if item.relativePath == "new.txt" { done.fulfill() }
            })
        try await coordinator.start()
        await fulfillment(of: [done], timeout: 8)
        await coordinator.stop()
        let state = try await journal.state(of: current.0.id)
        let archived = try await store.archivedEquivalentGeneration(prior)
        let replacements = await backend.replacements
        XCTAssertEqual(state, "remoteCommitted"); XCTAssertEqual(archived, prior); XCTAssertEqual(replacements, 0)
    }

    func testCoordinatorRearmsVerifiedReadOnlyBaselineWithoutWriting() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let current = try capturedGeneration("one", root: root, captures: captures)
        let remote = try await backend.uploadNewFile(in: nil, name: "new.txt",
            contents: captures.appendingPathComponent(current.0.snapshotName), progress: nil)
        var record = NASFileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: current.1.rootIdentity, localIdentity: current.1.localIdentity)
        record.baseline = NASFileGenerationReceipt(sourceGeneration: current.0.sourceGeneration,
            md5: current.0.expectedMD5, remote: remote, mayAdvance: false)
        try await store.saveFileGenerationRecord(record)
        _ = try await journal.enqueue(current.0)
        let claimed = try await journal.claimNext()
        let lease = try XCTUnwrap(claimed)
        try await journal.deferUpload(lease, detail: NASNewFileCommitError.pendingOtherGeneration.localizedDescription,
            retryAt: Date().addingTimeInterval(900))
        let done = expectation(description: "verified read-only baseline is rearmed")
        done.assertForOverFulfill = false
        let coordinator = try await LocalUploadCoordinator(backend: backend, store: store, root: root,
            storage: dir, mayRun: { true }, committed: { item in
                if item.relativePath == "new.txt" { done.fulfill() }
            })
        try await coordinator.start()
        await fulfillment(of: [done], timeout: 8)
        await coordinator.stop()
        let state = try await journal.state(of: current.0.id)
        XCTAssertEqual(state, "remoteCommitted")
        let replacements = await backend.replacements
        let uploads = await backend.uploads
        XCTAssertEqual(replacements, 0); XCTAssertEqual(uploads, 1)
    }

    func testEquivalentPositiveReceiptCanReconcileChangedRootWithoutMutation() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let old = try capturedGeneration("one", root: root, captures: captures)
        let remote = try await backend.uploadNewFile(in: nil, name: "new.txt",
            contents: captures.appendingPathComponent(old.0.snapshotName), progress: nil)
        var prior = NASFileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: old.1.rootIdentity, localIdentity: old.1.localIdentity)
        prior.pending = NASPendingFileGeneration(sourceGeneration: old.0.sourceGeneration, md5: old.0.expectedMD5, base: nil)
        prior.pending?.positiveCreateResponse = remote
        try await store.saveFileGenerationRecord(prior)
        let preservedRoot = dir.appendingPathComponent("old-root")
        try FileManager.default.moveItem(at: root, to: preservedRoot)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let current = try capturedGeneration("one", root: root, captures: captures)
        XCTAssertNotEqual(current.1.rootIdentity, old.1.rootIdentity)
        _ = try await journal.enqueue(current.0)
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        guard case let .remoteCommitted(item) = try await executor.runOne() else { return XCTFail("Expected read-only reconciliation") }
        let archived = try await store.archivedEquivalentGeneration(prior)
        let updated = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        let pendingNative = try await store.needsNativeContentConfirmation(scopeID: "fixture-nas", item: item)
        XCTAssertEqual(archived, prior); XCTAssertEqual(updated?.rootIdentity, current.1.rootIdentity)
        XCTAssertFalse(updated?.baseline?.hasMutationAuthority ?? true); XCTAssertTrue(pendingNative)
        let uploads = await backend.uploads, replacements = await backend.replacements
        XCTAssertEqual(uploads, 1); XCTAssertEqual(replacements, 0)
        XCTAssertEqual(try Data(contentsOf: preservedRoot.appendingPathComponent("new.txt")), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("one".utf8))
    }

    func testSettleAcknowledgedCreationRequiresStableReceiptAndHashWithoutWriting() async throws {
        let (dir, root, captures, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let captured = try capturedGeneration("data", root: root, captures: captures)
        let backend = CreationBackend()
        await backend.configure(existing: true)
        var record = NASFileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: captured.1.rootIdentity, localIdentity: captured.1.localIdentity)
        record.pending = NASPendingFileGeneration(sourceGeneration: captured.0.sourceGeneration,
            md5: captured.0.expectedMD5, base: nil)
        try await store.saveFileGenerationRecord(record)
        let withoutReceipt = try await NASNewFileCommitter.settleAcknowledgedCreation(
            backend: backend, store: store, parent: nil, scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: captured.1.rootIdentity, localIdentity: captured.1.localIdentity)
        XCTAssertFalse(withoutReceipt)
        record.pending?.positiveCreateResponse = await backend.record()
        try await store.saveFileGenerationRecord(record)
        await backend.configure(existing: true, different: true)
        do {
            _ = try await NASNewFileCommitter.settleAcknowledgedCreation(
                backend: backend, store: store, parent: nil, scopeID: "fixture-nas", relativePath: "new.txt",
                rootIdentity: captured.1.rootIdentity, localIdentity: captured.1.localIdentity)
            XCTFail("A different remote hash cannot settle the pending generation")
        } catch { }
        let retained = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        XCTAssertNotNil(retained?.pending)
        let writes = await backend.uploads
        XCTAssertEqual(writes, 0)
        let matchingBackend = CreationBackend()
        await matchingBackend.configure(existing: true)
        let settled = try await NASNewFileCommitter.settleAcknowledgedCreation(
            backend: matchingBackend, store: store, parent: nil, scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: captured.1.rootIdentity, localIdentity: captured.1.localIdentity)
        XCTAssertTrue(settled)
        let settledRecord = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        XCTAssertNil(settledRecord?.pending)
        XCTAssertEqual(settledRecord?.baseline?.md5, captured.0.expectedMD5)
        let matchingWrites = await matchingBackend.uploads
        XCTAssertEqual(matchingWrites, 0)
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(captured.0.snapshotName)), Data("data".utf8))
    }

    func testGenerationPendingC2SettlesBeforeC3AcrossStoreReopen() async throws {
        let (dir, root, captures, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        _ = try await commitGeneration(c1, captures: captures, store: store, backend: backend)
        let c2 = try capturedGeneration("two", root: root, captures: captures)
        await backend.stopNextReplacementBeforeWrite()
        do { _ = try await commitGeneration(c2, captures: captures, store: store, backend: backend); XCTFail("Network result is uncertain") }
        catch { XCTAssertEqual((error as NSError).code, NSURLErrorNetworkConnectionLost) }
        let pending = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        XCTAssertEqual(pending?.pending?.sourceGeneration, c2.0.sourceGeneration)
        let c3 = try capturedGeneration("three", root: root, captures: captures)
        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("catalog.sqlite"))
        do { _ = try await commitGeneration(c3, captures: captures, store: reopened, backend: backend); XCTFail("C3 cannot borrow C2's uncertain request") }
        catch { XCTAssertEqual(error as? NASNewFileCommitError, .pendingOtherGeneration) }
        _ = try await commitGeneration(c2, captures: captures, store: reopened, backend: backend)
        _ = try await commitGeneration(c3, captures: captures, store: reopened, backend: backend)
        let final = await backend.bodies["new.txt"], retained = await backend.preserved
        XCTAssertEqual(final, Data("three".utf8)); XCTAssertEqual(retained, [Data("one".utf8), Data("two".utf8)])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("three".utf8))
        let record = try await reopened.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        XCTAssertEqual(record?.baseline?.sourceGeneration, c3.0.sourceGeneration)
        XCTAssertNil(record?.pending); XCTAssertEqual(record?.projectionPending, false)
    }

    func testGenerationLostReplacementReplyIsVerifiedWithoutSecondWrite() async throws {
        let (dir, root, captures, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        _ = try await commitGeneration(c1, captures: captures, store: store, backend: backend)
        let c2 = try capturedGeneration("two", root: root, captures: captures)
        await backend.loseNextReplacementReply()
        _ = try await commitGeneration(c2, captures: captures, store: store, backend: backend)
        _ = try await commitGeneration(c2, captures: captures, store: store, backend: backend)
        let count = await backend.replacements, retained = await backend.preserved
        XCTAssertEqual(count, 1); XCTAssertEqual(retained, [Data("one".utf8)])
    }

    func testGenerationExternalVersionChangeIsPreservedWithoutWrite() async throws {
        let (dir, root, captures, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        _ = try await commitGeneration(c1, captures: captures, store: store, backend: backend)
        try await backend.externalEdit(Data("remote stranger".utf8))
        let c2 = try capturedGeneration("local edit", root: root, captures: captures)
        do { _ = try await commitGeneration(c2, captures: captures, store: store, backend: backend); XCTFail("Must preserve external writer") }
        catch SynologyNASError.versionConflict { }
        let body = await backend.bodies["new.txt"], count = await backend.replacements
        XCTAssertEqual(body, Data("remote stranger".utf8)); XCTAssertEqual(count, 0)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("local edit".utf8))
    }

    func testGenerationLostCreateReplyDoesNotGrantFutureReplacementAuthority() async throws {
        let (dir, root, captures, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release(); await backend.loseNextCreateReply()
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        let result = try await commitGeneration(c1, captures: captures, store: store, backend: backend)
        XCTAssertEqual(result.origin, .reconciledAfterWriteError)
        let record = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        XCTAssertEqual(record?.baseline?.mayAdvance, false)
        let c2 = try capturedGeneration("two", root: root, captures: captures)
        do { _ = try await commitGeneration(c2, captures: captures, store: store, backend: backend); XCTFail("Lost response cannot become positive creation ownership") }
        catch { XCTAssertEqual(error as? NASNewFileCommitError, .ownershipUncertain) }
        let count = await backend.replacements
        XCTAssertEqual(count, 0)
    }

    func testGenerationUnknownIdenticalIncumbentDoesNotGrantFutureReplacementAuthority() async throws {
        let (dir, root, captures, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        _ = try await backend.uploadNewFile(in: nil, name: "new.txt", contents: captures.appendingPathComponent(c1.0.snapshotName), progress: nil)
        let result = try await commitGeneration(c1, captures: captures, store: store, backend: backend)
        XCTAssertEqual(result.origin, .reused)
        let c2 = try capturedGeneration("two", root: root, captures: captures)
        do { _ = try await commitGeneration(c2, captures: captures, store: store, backend: backend); XCTFail("Equal bytes are not ownership") }
        catch { XCTAssertEqual(error as? NASNewFileCommitError, .ownershipUncertain) }
        let count = await backend.replacements
        XCTAssertEqual(count, 0)
    }

    func testGenerationDifferentLocalInodeCannotBorrowPreviousPathOwnership() async throws {
        let (dir, root, captures, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        _ = try await commitGeneration(c1, captures: captures, store: store, backend: backend)
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("preserved.txt"))
        let c2 = try capturedGeneration("different file", root: root, captures: captures)
        do { _ = try await commitGeneration(c2, captures: captures, store: store, backend: backend); XCTFail("A path reuse cannot grant the new inode ownership") }
        catch { XCTAssertEqual(error as? NASNewFileCommitError, .localIdentityChanged) }
        let remote = await backend.bodies["new.txt"], count = await backend.replacements
        XCTAssertEqual(remote, Data("one".utf8)); XCTAssertEqual(count, 0)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("preserved.txt")), Data("one".utf8))
    }

    func testGenerationPositiveReceiptSurvivesCatalogProjectionFailure() async throws {
        let (dir, root, captures, _, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let empty = try MetadataStore(databaseURL: dir.appendingPathComponent("empty.sqlite"))
        let backend = GenerationCommitBackend { }; await backend.release()
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        do { _ = try await commitGeneration(c1, captures: captures, store: empty, backend: backend); XCTFail("No catalog root") }
        catch { XCTAssertEqual(error as? LocalUploadExecutionIssue, .parentNotReady) }
        let pendingProjection = try await empty.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        XCTAssertEqual(pendingProjection?.baseline?.mayAdvance, true)
        XCTAssertEqual(pendingProjection?.projectionPending, true)
        let remoteRoot = RemoteDriveItem(id: "nas-root", parentID: nil, name: "root", relativePath: "", isFolder: true,
            isRoot: true, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        try await empty.beginRefresh(copyCurrentSnapshot: false); try await empty.ingestIntoStaging([remoteRoot])
        _ = try await empty.commitRefresh(deltaLink: URL(string: "bindrive-nas://fixture")!, rootID: "nas-root")
        _ = try await commitGeneration(c1, captures: captures, store: empty, backend: backend)
        let published = try await empty.item(relativePath: "new.txt"), uploads = await backend.uploads
        let final = try await empty.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        XCTAssertNotNil(published); XCTAssertEqual(uploads, 1); XCTAssertEqual(final?.projectionPending, false)
    }

    func testGenerationCommonLeaseAcrossConnectionsPreventsDuplicateCreation() async throws {
        let (dir, root, captures, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        let began = expectation(description: "shared lease covers network and receipt")
        let backend = GenerationCommitBackend { began.fulfill() }
        let first = Task {
            try await NASNewFileCommitter.commit(backend: backend, store: store, parent: nil, name: "new.txt",
                contents: captures.appendingPathComponent(c1.0.snapshotName), expectedMD5: c1.0.expectedMD5, context: c1.1)
        }
        await fulfillment(of: [began], timeout: 4)
        let other = try MetadataStore(databaseURL: dir.appendingPathComponent("catalog.sqlite"))
        do { _ = try await commitGeneration(c1, captures: captures, store: other, backend: backend); XCTFail("Common lease must exclude another process connection") }
        catch MetadataStoreError.operationBusy { }
        await backend.release(); _ = try await first.value
        _ = try await commitGeneration(c1, captures: captures, store: other, backend: backend)
        let uploads = await backend.uploads
        XCTAssertEqual(uploads, 1)
    }

    func testGenerationReplacementPassesThroughConnectionGate() async throws {
        let (dir, root, captures, store, _) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let gated = LocalUploadGatedBackend(base: backend, transport: LocalUploadTransport())
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        _ = try await commitGeneration(c1, captures: captures, store: store, backend: gated)
        let c2 = try capturedGeneration("two", root: root, captures: captures)
        _ = try await commitGeneration(c2, captures: captures, store: store, backend: gated)
        let count = await backend.replacements, body = await backend.bodies["new.txt"]
        XCTAssertEqual(count, 1); XCTAssertEqual(body, Data("two".utf8))
    }
}

private actor NativeCallbackAudit {
    var checked = false
    func mark() { checked = true }
}

extension NASNewFileCommitterTests {
    private func nativeStage(_ text: String, dir: URL) throws -> URL {
        let folder = dir.appendingPathComponent("SystemStaging", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(UUID().uuidString + ".txt")
        try Data(text.utf8).write(to: file)
        return file
    }

    func testNativeEquivalentReplayHoldsChangedIdentityWithoutRemoteWrite() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let old = try capturedGeneration("one", root: root, captures: captures)
        let remote = try await backend.uploadNewFile(in: nil, name: "new.txt",
            contents: captures.appendingPathComponent(old.0.snapshotName), progress: nil)
        var record = NASFileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: old.1.rootIdentity, localIdentity: old.1.localIdentity)
        record.pending = NASPendingFileGeneration(sourceGeneration: old.0.sourceGeneration, md5: old.0.expectedMD5, base: nil)
        record.pending?.positiveCreateResponse = remote
        try await store.saveFileGenerationRecord(record)
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("old.txt"))
        try Data("one".utf8).write(to: root.appendingPathComponent("new.txt"))
        let current = try LocalUploadSnapshotter.metadata(root: root, relativePath: "new.txt")
        XCTAssertNotEqual(current.identity, old.1.localIdentity)
        let staged = try nativeStage("one", dir: dir)
        do {
            _ = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
                root: root, storage: dir, parent: nil, name: "new.txt", requestID: "native-replay", contents: staged)
            XCTFail("identical bytes must not rebind a different physical identity")
        } catch { XCTAssertEqual(error as? NASNewFileCommitError, .pendingOtherGeneration) }
        let archived = try await store.archivedEquivalentGeneration(record)
        let rebound = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        XCTAssertNil(archived)
        XCTAssertEqual(rebound,record)
        let uploads = await backend.uploads, replacements = await backend.replacements
        XCTAssertEqual(uploads, 1); XCTAssertEqual(replacements, 0)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("old.txt")), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("one".utf8))
    }

    func testNativeDifferentStagingWithoutPositiveReceiptStaysPending() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let old = try capturedGeneration("one", root: root, captures: captures)
        _ = try await backend.uploadNewFile(in: nil, name: "new.txt",
            contents: captures.appendingPathComponent(old.0.snapshotName), progress: nil)
        var record = NASFileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: old.1.rootIdentity, localIdentity: old.1.localIdentity)
        record.pending = NASPendingFileGeneration(sourceGeneration: old.0.sourceGeneration, md5: old.0.expectedMD5, base: nil)
        try await store.saveFileGenerationRecord(record)
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("old.txt"))
        try Data("one".utf8).write(to: root.appendingPathComponent("new.txt"))
        let staged = try nativeStage("different", dir: dir)
        do {
            _ = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
                root: root, storage: dir, parent: nil, name: "new.txt", requestID: "no-positive", contents: staged)
            XCTFail("A different native payload cannot settle an uncertain creation")
        } catch { XCTAssertEqual(error as? NASNewFileCommitError, .pendingOtherGeneration) }
        let retained = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        let archived = try await store.archivedEquivalentGeneration(record)
        XCTAssertEqual(retained, record); XCTAssertNil(archived)
        let writes = await backend.replacements
        XCTAssertEqual(writes, 0)
    }

    func testNativeIdenticalUnacknowledgedCreationIsHeldWithoutWrite() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let old = try capturedGeneration("one", root: root, captures: captures)
        _ = try await backend.uploadNewFile(in: nil, name: "new.txt",
            contents: captures.appendingPathComponent(old.0.snapshotName), progress: nil)
        var prior = NASFileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: old.1.rootIdentity, localIdentity: old.1.localIdentity)
        prior.pending = NASPendingFileGeneration(sourceGeneration: old.0.sourceGeneration, md5: old.0.expectedMD5, base: nil)
        try await store.saveFileGenerationRecord(prior)
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("old.txt"))
        try Data("one".utf8).write(to: root.appendingPathComponent("new.txt"))
        let staged = try nativeStage("one", dir: dir)
        do {
            _ = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
                root: root, storage: dir, parent: nil, name: "new.txt", requestID: "native-no-positive", contents: staged)
            XCTFail("unacknowledged identical content must stay pending")
        } catch { XCTAssertEqual(error as? NASNewFileCommitError, .pendingOtherGeneration) }
        let record = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        let archived = try await store.archivedEquivalentGeneration(prior)
        let uploads = await backend.uploads, replacements = await backend.replacements
        XCTAssertNil(archived); XCTAssertEqual(record,prior)
        XCTAssertEqual(uploads, 1); XCTAssertEqual(replacements, 0)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("old.txt")), Data("one".utf8))
    }

    func testNativeUnacknowledgedMissingRemoteNeverCreatesAFile() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let old = try capturedGeneration("one", root: root, captures: captures)
        var prior = NASFileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: old.1.rootIdentity, localIdentity: old.1.localIdentity)
        prior.pending = NASPendingFileGeneration(sourceGeneration: old.0.sourceGeneration, md5: old.0.expectedMD5, base: nil)
        try await store.saveFileGenerationRecord(prior)
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("old.txt"))
        try Data("one".utf8).write(to: root.appendingPathComponent("new.txt"))
        let staged = try nativeStage("one", dir: dir)
        do {
            _ = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
                root: root, storage: dir, parent: nil, name: "new.txt", requestID: "missing-remote", contents: staged)
            XCTFail("A missing original is not permission to create a new file")
        } catch { XCTAssertEqual(error as? NASNewFileCommitError, .pendingOtherGeneration) }
        let record = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        let uploads = await backend.uploads, replacements = await backend.replacements
        XCTAssertEqual(record, prior); XCTAssertEqual(uploads, 0); XCTAssertEqual(replacements, 0)
    }

    func testNativeEquivalentReplayRejectsChangedRemoteVersion() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let old = try capturedGeneration("one", root: root, captures: captures)
        let remote = try await backend.uploadNewFile(in: nil, name: "new.txt",
            contents: captures.appendingPathComponent(old.0.snapshotName), progress: nil)
        var record = NASFileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt",
            rootIdentity: old.1.rootIdentity, localIdentity: old.1.localIdentity)
        record.pending = NASPendingFileGeneration(sourceGeneration: old.0.sourceGeneration, md5: old.0.expectedMD5, base: nil)
        record.pending?.positiveCreateResponse = remote
        try await store.saveFileGenerationRecord(record)
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("old.txt"))
        try Data("one".utf8).write(to: root.appendingPathComponent("new.txt"))
        try await backend.externalEdit(Data("one".utf8))
        let staged = try nativeStage("one", dir: dir)
        do {
            _ = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
                root: root, storage: dir, parent: nil, name: "new.txt", requestID: "changed-remote", contents: staged)
            XCTFail("Equal bytes do not authorize a changed remote version")
        } catch { XCTAssertEqual(error as? NASNewFileCommitError, .pendingOtherGeneration) }
        let retained = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        let archived = try await store.archivedEquivalentGeneration(record)
        XCTAssertEqual(retained, record); XCTAssertNil(archived)
        let writes = await backend.replacements
        XCTAssertEqual(writes, 0)
    }

    func testNativeFirstCreationAndEngineReplayUseOneSharedPositiveReceipt() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("one".utf8).write(to: root.appendingPathComponent("new.txt"))
        let staged = try nativeStage("one", dir: dir)
        let backend = GenerationCommitBackend { }; await backend.release()
        let result = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
            root: root, storage: dir, parent: nil, name: "new.txt", requestID: "native-first", contents: staged)
        XCTAssertFalse(result.contentsDeferred)
        let receipt = try await journal.nativePayload(id: result.payloadReceiptID)
        let phase = try await journal.nativePayloadResponseState(id: result.payloadReceiptID)
        XCTAssertEqual(phase, "responseReady", "This is not an assertion that fileproviderd already applied the response")
        try FileManager.default.removeItem(at: staged) // Simulate system unlink after callback, only our fixture.
        let protected = try XCTUnwrap(receipt)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("NativeCaptures").appendingPathComponent(protected.body.snapshotName)), Data("one".utf8))
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        let replay = try await executor.runOne()
        guard case .remoteCommitted = replay else { return XCTFail("Engine must reconcile the native commit through the common receipt") }
        let count = await backend.uploads, state = try await journal.state(of: result.latestIntentID)
        XCTAssertEqual(count, 1); XCTAssertEqual(state, "remoteCommitted")
        let requestReceipt = try await store.creationReceipt(requestID: "native-first")
        XCTAssertEqual(requestReceipt, result.item.id)
    }

    func testNativeLateCreateC1AfterEngineC2DefersContentsWithoutRestoringC1() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let captures = dir.appendingPathComponent("Captures")
        let backend = GenerationCommitBackend { }; await backend.release()
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        _ = try await commitGeneration(c1, captures: captures, store: store, backend: backend)
        let c2 = try capturedGeneration("two", root: root, captures: captures)
        let latest = try await commitGeneration(c2, captures: captures, store: store, backend: backend)
        let staged = try nativeStage("one", dir: dir)
        let result = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
            root: root, storage: dir, parent: nil, name: "new.txt", requestID: "late-create", contents: staged)
        XCTAssertTrue(result.contentsDeferred); XCTAssertEqual(result.item.cTag, latest.item.cTag)
        let remote = await backend.bodies["new.txt"], count = await backend.replacements
        XCTAssertEqual(remote, Data("two".utf8)); XCTAssertEqual(count, 1)
        let phase = try await journal.nativePayloadResponseState(id: result.payloadReceiptID)
        XCTAssertEqual(phase, "contentsDeferred")
        let savedPayload = try await journal.nativePayload(id: result.payloadReceiptID)
        let payload = try XCTUnwrap(savedPayload)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("NativeCaptures").appendingPathComponent(payload.body.snapshotName)), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("two".utf8))
    }

    func testNativeOldStageBeforeFirstUploadProtectsBothVersionsThenAcknowledgesLatest() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("two".utf8).write(to: root.appendingPathComponent("new.txt"))
        let oldStage = try nativeStage("one", dir: dir)
        let backend = GenerationCommitBackend { }; await backend.release()
        let first = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
            root: root, storage: dir, parent: nil, name: "new.txt", requestID: "created-old-stage", contents: oldStage)
        XCTAssertTrue(first.contentsDeferred)
        let latestStage = try nativeStage("two", dir: dir)
        let authorization = NASNativeModificationAuthorization(item: first.item, baseVersionMatches: true, requestID: "modify-latest")
        let second = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
            root: root, storage: dir, parent: nil, name: "new.txt", requestID: authorization.requestID,
            contents: latestStage, modification: authorization)
        XCTAssertFalse(second.contentsDeferred); XCTAssertEqual(second.item.id, first.item.id)
        let remote = await backend.bodies["new.txt"], uploads = await backend.uploads, replacements = await backend.replacements
        XCTAssertEqual(remote, Data("two".utf8)); XCTAssertEqual(uploads, 1); XCTAssertEqual(replacements, 0)
        let protected = try await journal.nativePayload(id: first.payloadReceiptID)
        XCTAssertNotNil(protected)
    }

    func testNativeModifyOfUnownedRemoteRequiresAndPersistsValidatedNativeAuthority() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let old = try capturedGeneration("one", root: root, captures: captures)
        let remote = try await backend.uploadNewFile(in: nil, name: "new.txt", contents: captures.appendingPathComponent(old.0.snapshotName), progress: nil)
        let original = try await store.applyNASCreation(remote)
        try Data("two".utf8).write(to: root.appendingPathComponent("new.txt"))
        let staged = try nativeStage("two", dir: dir)
        let authorization = NASNativeModificationAuthorization(item: original, baseVersionMatches: true, requestID: "real-native-modify")
        let result = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
            root: root, storage: dir, parent: nil, name: "new.txt", requestID: authorization.requestID,
            contents: staged, modification: authorization)
        XCTAssertFalse(result.contentsDeferred); XCTAssertEqual(result.item.id, original.id)
        let record = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        XCTAssertEqual(record?.baseline?.authorityKind, "native-modify")
        XCTAssertEqual(record?.baseline?.authorityRequestID, authorization.requestID)
        let preserved = await backend.preserved
        XCTAssertEqual(preserved, [Data("one".utf8)])
    }

    func testNativeStaleUnownedModificationCannotGrantWriteAuthority() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let old = try capturedGeneration("one", root: root, captures: captures)
        let remote = try await backend.uploadNewFile(in: nil, name: "new.txt", contents: captures.appendingPathComponent(old.0.snapshotName), progress: nil)
        let original = try await store.applyNASCreation(remote)
        try Data("two".utf8).write(to: root.appendingPathComponent("new.txt"))
        let staged = try nativeStage("two", dir: dir)
        let authorization = NASNativeModificationAuthorization(item: original, baseVersionMatches: false, requestID: "stale-native-modify")
        do {
            _ = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
                root: root, storage: dir, parent: nil, name: "new.txt", requestID: authorization.requestID,
                contents: staged, modification: authorization)
            XCTFail("Stale system version without a common chain must preserve the remote")
        } catch SynologyNASError.versionConflict { }
        let remoteBody = await backend.bodies["new.txt"], writes = await backend.replacements
        XCTAssertEqual(remoteBody, Data("one".utf8)); XCTAssertEqual(writes, 0)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("two".utf8))
    }

    func testNativeAtomicSaveRebindsPhysicalIdentityOnlyWithStableModifyAuthority() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        let first = try await commitGeneration(c1, captures: captures, store: store, backend: backend)
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("before-atomic-save.txt"))
        try Data("two".utf8).write(to: root.appendingPathComponent("new.txt"))
        let staged = try nativeStage("two", dir: dir)
        let authorization = NASNativeModificationAuthorization(item: first.item, baseVersionMatches: true, requestID: "atomic-save")
        let result = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
            root: root, storage: dir, parent: nil, name: "new.txt", requestID: authorization.requestID,
            contents: staged, modification: authorization)
        XCTAssertEqual(result.item.id, first.item.id); XCTAssertFalse(result.contentsDeferred)
        let actual = try LocalUploadSnapshotter.metadata(root: root, relativePath: "new.txt")
        let record = try await store.fileGenerationRecord(scopeID: "fixture-nas", relativePath: "new.txt")
        XCTAssertEqual(record?.localIdentity, actual.identity)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("before-atomic-save.txt")), Data("one".utf8))
        let remote = await backend.bodies["new.txt"]
        XCTAssertEqual(remote, Data("two".utf8))
    }

    func testNativeCreateCannotBorrowOldInodeAuthorityAtReusedPath() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        _ = try await commitGeneration(c1, captures: captures, store: store, backend: backend)
        try FileManager.default.moveItem(at: root.appendingPathComponent("new.txt"), to: root.appendingPathComponent("original-preserved.txt"))
        try Data("two".utf8).write(to: root.appendingPathComponent("new.txt"))
        let staged = try nativeStage("two", dir: dir)
        do {
            _ = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
                root: root, storage: dir, parent: nil, name: "new.txt", requestID: "unrelated-create", contents: staged)
            XCTFail("Only native modify, not a create at the old path, may rebind physical identity")
        } catch { XCTAssertEqual(error as? NASNewFileCommitError, .localIdentityChanged) }
        let remote = await backend.bodies["new.txt"]
        XCTAssertEqual(remote, Data("one".utf8))
    }

    func testNativeOldStageCannotMergeUnknownRemoteWithLatestLocalBytes() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let latest = try capturedGeneration("two", root: root, captures: captures)
        _ = try await backend.uploadNewFile(in: nil, name: "new.txt", contents: captures.appendingPathComponent(latest.0.snapshotName), progress: nil)
        let staged = try nativeStage("one", dir: dir)
        do {
            _ = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
                root: root, storage: dir, parent: nil, name: "new.txt", requestID: "unknown-incumbent", contents: staged)
            XCTFail("Unknown old staging content cannot silently merge into an unrelated incumbent")
        } catch { XCTAssertEqual(error as? NASNewFileCommitError, .ownershipUncertain) }
        let remote = await backend.bodies["new.txt"], writes = await backend.replacements
        XCTAssertEqual(remote, Data("two".utf8)); XCTAssertEqual(writes, 0)
        let protected = try FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("NativeCaptures"), includingPropertiesForKeys: nil)
        XCTAssertEqual(protected.count, 1)
        XCTAssertEqual(try Data(contentsOf: protected[0]), Data("one".utf8))
    }

    func testNativeResponseRunsInsideSharedLeaseAfterDurableProtectionAndProjection() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("one".utf8).write(to: root.appendingPathComponent("new.txt"))
        let staged = try nativeStage("one", dir: dir)
        let backend = GenerationCommitBackend { }; await backend.release()
        let other = try MetadataStore(databaseURL: dir.appendingPathComponent("catalog.sqlite"))
        let audit = NativeCallbackAudit()
        let key = NASNewFileCommitter.creationLeaseKey(scopeID: "fixture-nas", relativePath: "new.txt")
        _ = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
            root: root, storage: dir, parent: nil, name: "new.txt", requestID: "ordered-native-response", contents: staged,
            response: { result in
                guard try await journal.nativePayload(id: result.payloadReceiptID) != nil,
                      try await other.item(relativePath: "new.txt")?.cTag == result.item.cTag else {
                    throw LocalUploadJournalError.unverifiedCommit
                }
                do {
                    try await other.withOperationLease(itemID: key) { }
                    throw LocalUploadJournalError.staleLease
                } catch MetadataStoreError.operationBusy { await audit.mark() }
            })
        let checked = await audit.checked
        XCTAssertTrue(checked)
    }

    func testNativeWaitingForEngineLeaseDoesNotPublishFalseFailedTransfer() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        let began = expectation(description: "engine C1 holds namespace")
        let backend = GenerationCommitBackend { began.fulfill() }
        let first = Task {
            try await NASNewFileCommitter.commit(backend: backend, store: store, parent: nil, name: "new.txt",
                contents: captures.appendingPathComponent(c1.0.snapshotName), expectedMD5: c1.0.expectedMD5, context: c1.1)
        }
        await fulfillment(of: [began], timeout: 4)
        try Data("two".utf8).write(to: root.appendingPathComponent("new.txt"))
        let staged = try nativeStage("two", dir: dir)
        do {
            _ = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
                root: root, storage: dir, parent: nil, name: "new.txt", requestID: "waiting-native", contents: staged)
            XCTFail("In-flight C1 cannot be displaced")
        } catch MetadataStoreError.operationBusy { }
        await backend.release(); _ = try await first.value
        let waiting = try await store.recentTransfers(direction: .upload, limit: 10)
        XCTAssertTrue(waiting.isEmpty, "Namespace admission is not a failed network upload")
        let executor = LocalUploadExecutor(backend: backend, store: store, journal: journal,
            scopeID: "fixture-nas", root: root, captures: captures)
        let second = try await executor.runOne()
        guard case .remoteCommitted = second else { return XCTFail("Native-owned C2 must remain executable after C1") }
        let result = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
            root: root, storage: dir, parent: nil, name: "new.txt", requestID: "waiting-native", contents: staged)
        XCTAssertFalse(result.contentsDeferred)
        let transfers = try await store.recentTransfers(direction: .upload, limit: 10)
        XCTAssertFalse(transfers.contains { $0.status == .failed })
    }
}

extension NASNewFileCommitterTests {
    func testNativeStaleModifyOfSharedOwnedChainDoesNotRestoreOldBody() async throws {
        let (dir, root, captures, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = GenerationCommitBackend { }; await backend.release()
        let c1 = try capturedGeneration("one", root: root, captures: captures)
        _ = try await commitGeneration(c1, captures: captures, store: store, backend: backend)
        let c2 = try capturedGeneration("two", root: root, captures: captures)
        let latest = try await commitGeneration(c2, captures: captures, store: store, backend: backend)
        let staged = try nativeStage("one", dir: dir)
        let authorization = NASNativeModificationAuthorization(item: latest.item, baseVersionMatches: false, requestID: "late-stale-owned-modify")
        let result = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
            root: root, storage: dir, parent: nil, name: "new.txt", requestID: authorization.requestID,
            contents: staged, modification: authorization)
        XCTAssertTrue(result.contentsDeferred); XCTAssertEqual(result.item.cTag, latest.item.cTag)
        let remote = await backend.bodies["new.txt"], count = await backend.replacements
        XCTAssertEqual(remote, Data("two".utf8)); XCTAssertEqual(count, 1)
    }

    func testNativeReplayReusesProtectedPayloadAndNeverRepeatsWrite() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("one".utf8).write(to: root.appendingPathComponent("new.txt"))
        let staged = try nativeStage("one", dir: dir)
        let backend = GenerationCommitBackend { }; await backend.release()
        let first = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
            root: root, storage: dir, parent: nil, name: "new.txt", requestID: "replay-native", contents: staged)
        let second = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
            root: root, storage: dir, parent: nil, name: "new.txt", requestID: "replay-native", contents: staged)
        XCTAssertEqual(first.payloadReceiptID, second.payloadReceiptID)
        XCTAssertEqual(first.latestIntentID, second.latestIntentID)
        let protected = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("NativeCaptures").path)
        XCTAssertEqual(protected.count, 1, "Only the newly created redundant private capsule may be retired")
        let uploads = await backend.uploads
        XCTAssertEqual(uploads, 1)
        XCTAssertEqual(try Data(contentsOf: staged), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new.txt")), Data("one".utf8))
    }
}

extension NASNewFileCommitterTests {
    func testNativeResponseFailureKeepsNativePendingWithoutFalsifyingNASUploadFailure() async throws {
        let (dir, root, _, store, journal) = try await engineFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("one".utf8).write(to: root.appendingPathComponent("new.txt"))
        let staged = try nativeStage("one", dir: dir)
        let backend = GenerationCommitBackend { }; await backend.release()
        do {
            _ = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
                root: root, storage: dir, parent: nil, name: "new.txt", requestID: "response-fails", contents: staged,
                response: { _ in throw URLError(.cannotWriteToFile) })
            XCTFail("Response construction failed")
        } catch { XCTAssertEqual((error as NSError).code, NSURLErrorCannotWriteToFile) }
        let recordRead = try await store.item(relativePath: "new.txt")
        let record = try XCTUnwrap(recordRead)
        let pending = try await store.needsNativeContentConfirmation(scopeID: "fixture-nas", item: record)
        XCTAssertTrue(pending)
        let transfers = try await store.recentTransfers(direction: .upload, limit: 10)
        XCTAssertTrue(transfers.allSatisfy { $0.status == .completed }, "Confirmed NAS data is not a failed upload")
        let retried = try await NASNativeFileIngress.commit(backend: backend, store: store, journal: journal,
            root: root, storage: dir, parent: nil, name: "new.txt", requestID: "response-fails", contents: staged)
        XCTAssertFalse(retried.contentsDeferred)
        let done = try await store.needsNativeContentConfirmation(scopeID: "fixture-nas", item: retried.item)
        XCTAssertFalse(done)
        let uploads = await backend.uploads
        XCTAssertEqual(uploads, 1)
    }
}
