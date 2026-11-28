import Foundation
import BinDriveCore
import Darwin
import CryptoKit

public enum LocalUploadExecutionIssue: LocalizedError, Equatable {
    case scopeChanged, sourceChanged, parentNotReady, remoteParentMissing, invalidCapture

    public var errorDescription: String? {
        switch self {
        case .scopeChanged: "同步范围已变化，等待重新核对"
        case .sourceChanged: "本地文件已变化，等待重新核对"
        case .parentNotReady: "父目录尚未完成确认，文件内容已保留"
        case .remoteParentMissing: "NAS 原父目录未找到，文件内容已保留，等待路径核对"
        case .invalidCapture: "上传快照不可用，等待核对"
        }
    }
}

/// Builds and durably binds a service request without sending it or marking
/// the system item complete. The caller must revalidate before transmission.
public enum NASServiceUploadPreparation {
    public static func prepare(lease: LocalUploadLease, clientID: String, root: URL, captures: URL,
                               backend: any NASNewFileBackend, store: MetadataStore,
                               journal: LocalUploadIntentJournal) async throws -> NASServiceUploadBinding {
        let intent = lease.intent
        guard await backend.newFileScopeID == intent.scopeID,
              await journal.namespaceScopeID() == intent.scopeID else { throw LocalUploadExecutionIssue.scopeChanged }
        let parentPath = (intent.relativePath as NSString).deletingLastPathComponent
        guard let rootID = try await store.rootID() else { throw LocalUploadExecutionIssue.parentNotReady }
        let expectedID: String
        if parentPath.isEmpty { expectedID = rootID }
        else {
            guard let parent = try await store.item(relativePath: parentPath), parent.isFolder else { throw LocalUploadExecutionIssue.parentNotReady }
            expectedID = parent.id
        }
        guard let remote = try await backend.itemAtExactPath(relativePath: parentPath), remote.isFolder,
              remote.relativePath == parentPath,
              try await store.resolvingNASIdentity(remote).id == expectedID else {
            throw LocalUploadExecutionIssue.parentNotReady
        }
        let checked = try await LocalFileWork.run { () throws -> (String,String,String) in
            let rootMeta = try LocalUploadSnapshotter.metadata(root: root, relativePath: "")
            let source = try LocalUploadSnapshotter.metadata(root: root, relativePath: intent.relativePath)
            guard rootMeta.kind == .directory, !rootMeta.isDataless, source.kind == .file,
                  !source.isDataless, source.generation == intent.sourceGeneration else { throw LocalUploadExecutionIssue.sourceChanged }
            let sha = try LocalUploadSnapshotter.serviceSHA256(captures: captures, intent: intent)
            guard try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == rootMeta.identity,
                  try LocalUploadSnapshotter.metadata(root: root, relativePath: intent.relativePath).generation == source.generation else {
                throw LocalUploadExecutionIssue.sourceChanged
            }
            return (rootMeta.identity,source.identity,sha)
        }
        guard try await journal.planFileIdentity(rootKey: checked.0, relativePath: intent.relativePath, localIdentity: checked.1) else {
            throw NASNewFileCommitError.identityClaimedElsewhere
        }
        let sourceID = SHA256.hash(data: Data((checked.0 + "\0" + checked.1).utf8)).map { String(format:"%02x",$0) }.joined()
        let generation = SHA256.hash(data: Data(intent.sourceGeneration.utf8)).map { String(format:"%02x",$0) }.joined()
        let binding = NASServiceUploadBinding(scope:intent.scopeID, client:clientID, operation:"local-engine:" + intent.id,
            parent:expectedID, name:(intent.relativePath as NSString).lastPathComponent,
            sourceIdentity:sourceID, generation:generation, contentSHA256:checked.2)
        return try await journal.bindNASServiceUpload(lease,binding:binding)
    }
}

public struct NASServiceTransferReceipt: Sendable, Equatable {
    public let operation: String, sha256: String
    public let byteCount: Int64
    public init(operation:String,sha256:String,byteCount:Int64) {self.operation=operation;self.sha256=sha256;self.byteCount=byteCount}
}
/// Content equality is deliberately distinct from a service-created receipt.
/// It does not imply ownership, mutation authority or Finder acknowledgement.
public struct NASServiceEquivalenceEvidence: Sendable, Equatable {
    public let operation: String, sha256: String
    public let byteCount: Int64
    public init(operation:String,sha256:String,byteCount:Int64) {self.operation=operation;self.sha256=sha256;self.byteCount=byteCount}
}
public protocol NASServiceEquivalenceTransport: Sendable {
    func observeEquivalent(_ binding: NASServiceUploadBinding) async throws -> NASServiceEquivalenceEvidence
}
public struct NASLegacyEquivalenceResult: Sendable {
    public let candidate:LegacyParentObservationCandidate
    public let evidence:NASServiceEquivalenceEvidence
}

/// Read-only legacy reconciliation: historical evidence is a candidate only.
/// Parent registry provisioning and Finder acknowledgement are separate gates.
public enum NASLegacyEquivalenceObservation {
    public static func inspect(lease:LocalUploadLease,clientID:String,root:URL,captures:URL,
                               backend:any NASNewFileBackend,store:MetadataStore,journal:LocalUploadIntentJournal,
                               transport:any NASServiceEquivalenceTransport) async throws -> NASLegacyEquivalenceResult? {
        let intent=lease.intent
        guard await backend.newFileScopeID==intent.scopeID,await journal.namespaceScopeID()==intent.scopeID else {throw LocalUploadExecutionIssue.scopeChanged}
        let rootMeta=try await LocalFileWork.run {try LocalUploadSnapshotter.metadata(root:root,relativePath:"")}
        guard rootMeta.kind == .directory,!rootMeta.isDataless else{throw LocalUploadExecutionIssue.sourceChanged}
        guard let candidate=try await journal.legacyParentObservationCandidate(lease,rootIdentity:rootMeta.identity) else{return nil}
        guard let birth=candidate.historicalRemote.createdAt,
              let indexed=try await store.item(id:candidate.historicalRemote.id),indexed.isFolder,
              indexed.relativePath==candidate.historicalRemote.relativePath,
              let prior=try await backend.itemAtExactPath(relativePath:candidate.historicalRemote.relativePath),
              prior.isFolder,!prior.isDeleted,prior.relativePath==candidate.historicalRemote.relativePath,prior.createdAt==birth,
              try await store.resolvingNASIdentity(prior).id==candidate.historicalRemote.id else{return nil}
        let local=try await LocalFileWork.run {() throws -> (String,String) in
            let parent=try LocalUploadSnapshotter.metadata(root:root,relativePath:candidate.currentPath)
            let source=try LocalUploadSnapshotter.metadata(root:root,relativePath:intent.relativePath)
            guard parent.kind == .directory,!parent.isDataless,parent.identity==candidate.localIdentity,
                  source.kind == .file,!source.isDataless,source.generation==intent.sourceGeneration else{throw LocalUploadExecutionIssue.sourceChanged}
            return (source.identity,try LocalUploadSnapshotter.serviceSHA256(captures:captures,intent:intent))
        }
        let sourceID=SHA256.hash(data:Data((rootMeta.identity+"\0"+local.0).utf8)).map{String(format:"%02x",$0)}.joined()
        let generation=SHA256.hash(data:Data(intent.sourceGeneration.utf8)).map{String(format:"%02x",$0)}.joined()
        let binding=NASServiceUploadBinding(scope:intent.scopeID,client:clientID,operation:"legacy-equivalence:"+intent.id,
            parent:candidate.historicalRemote.id,name:(intent.relativePath as NSString).lastPathComponent,
            sourceIdentity:sourceID,generation:generation,contentSHA256:local.1)
        let result=try await transport.observeEquivalent(binding)
        guard result.operation==binding.operation,result.sha256==binding.contentSHA256,result.byteCount==intent.byteCount else {throw LocalUploadJournalError.unverifiedCommit}
        let stillLocal=try await LocalFileWork.run {() throws -> Bool in
            let r=try LocalUploadSnapshotter.metadata(root:root,relativePath:"")
            let p=try LocalUploadSnapshotter.metadata(root:root,relativePath:candidate.currentPath)
            let f=try LocalUploadSnapshotter.metadata(root:root,relativePath:intent.relativePath)
            return r.identity==rootMeta.identity && p.identity==candidate.localIdentity && !p.isDataless && !f.isDataless && f.generation==intent.sourceGeneration
        }
        guard stillLocal,let latest=try await backend.itemAtExactPath(relativePath:candidate.historicalRemote.relativePath),
              latest.isFolder,!latest.isDeleted,latest.relativePath==prior.relativePath,latest.createdAt==birth,
              latest.eTag==prior.eTag,latest.cTag==prior.cTag,
              try await store.resolvingNASIdentity(latest).id==candidate.historicalRemote.id,
              let again=try await journal.legacyParentObservationCandidate(lease,rootIdentity:rootMeta.identity),
              again.localIdentity==candidate.localIdentity,again.historicalRemote.id==candidate.historicalRemote.id,
              again.historicalRemote.relativePath==candidate.historicalRemote.relativePath else {throw LocalUploadExecutionIssue.sourceChanged}
        return NASLegacyEquivalenceResult(candidate:candidate,evidence:result)
    }
}
public enum NASServiceTransferIssue: Error { case unknown, pending, review }
public protocol NASServiceUploadTransport: Sendable {
    func status(_ binding: NASServiceUploadBinding) async throws -> NASServiceTransferReceipt
    func create(_ binding: NASServiceUploadBinding, snapshot: URL) async throws -> NASServiceTransferReceipt
}

/// Verify the exact bytes delivered by a native callback against an owned
/// service receipt. This is evidence only; it deliberately does not return an
/// NSFileProviderItem or change any journal/catalog state.
public struct NASServiceNativeReceiptVerification: Sendable {
    public let candidate: NASServiceNativeReceiptCandidate
    public let remote: RemoteDriveItem
    public let rootIdentity: String
    public let localIdentity: String
}
public enum NASServiceNativeReceiptVerifier {
    public static func inspect(relativePath:String,parentID:String,root:URL,captures:URL,
                               nativeCaptures:URL,nativeBody:LocalUploadIntent,
                               backend:any NASNewFileBackend,store:MetadataStore,
                               journal:LocalUploadIntentJournal,transport:any NASServiceUploadTransport) async throws -> NASServiceNativeReceiptVerification? {
        let scope=await journal.namespaceScopeID()
        guard await backend.newFileScopeID==scope,nativeBody.scopeID==scope else {throw LocalUploadExecutionIssue.scopeChanged}
        let before=try await LocalFileWork.run {() throws -> (LocalFileMetadata,LocalFileMetadata) in
            let rootMeta=try LocalUploadSnapshotter.metadata(root:root,relativePath:"")
            let file=try LocalUploadSnapshotter.metadata(root:root,relativePath:relativePath)
            guard rootMeta.kind == .directory,!rootMeta.isDataless,file.kind == .file,!file.isDataless else {throw LocalUploadExecutionIssue.sourceChanged}
            return (rootMeta,file)
        }
        guard let candidate=try await journal.nativeReceiptCandidate(relativePath:relativePath,
              sourceGeneration:before.1.generation,parentID:parentID) else {return nil}
        let expectedSource=SHA256.hash(data:Data((before.0.identity+"\0"+before.1.identity).utf8)).map{String(format:"%02x",$0)}.joined()
        guard candidate.binding.sourceIdentity==expectedSource,nativeBody.byteCount==candidate.intent.byteCount else {throw LocalUploadJournalError.unverifiedCommit}
        let hashes=try await LocalFileWork.run {() throws -> (String,String) in
            (try LocalUploadSnapshotter.serviceSHA256(captures:captures,intent:candidate.intent),
             try LocalUploadSnapshotter.serviceSHA256(captures:nativeCaptures,intent:nativeBody))
        }
        guard hashes.0==candidate.binding.contentSHA256,hashes.1==hashes.0 else {throw LocalUploadJournalError.unverifiedCommit}
        let receipt=try await transport.status(candidate.binding)
        guard receipt.operation==candidate.binding.operation,receipt.sha256==hashes.0,
              receipt.byteCount==candidate.intent.byteCount else {throw LocalUploadJournalError.unverifiedCommit}
        guard let remote=try await backend.itemAtExactPath(relativePath:relativePath),!remote.isFolder,!remote.isDeleted,
              remote.relativePath==relativePath,remote.size==candidate.intent.byteCount,
              remote.eTag != nil || remote.cTag != nil,
              try await backend.serverMD5(item:remote)==candidate.intent.expectedMD5,
              let resolved=try? await store.resolvingNASIdentity(remote),
              resolved.parentID==parentID,
              let latest=try await backend.itemAtExactPath(relativePath:relativePath),
              latest.relativePath==remote.relativePath,latest.size==remote.size,latest.eTag==remote.eTag,
              latest.cTag==remote.cTag,latest.createdAt==remote.createdAt,
              try await store.resolvingNASIdentity(latest).id==resolved.id else {throw LocalUploadJournalError.unverifiedCommit}
        let after=try await LocalFileWork.run {() throws -> (LocalFileMetadata,LocalFileMetadata) in
            (try LocalUploadSnapshotter.metadata(root:root,relativePath:""),
             try LocalUploadSnapshotter.metadata(root:root,relativePath:relativePath))
        }
        guard after.0.identity==before.0.identity,after.1==before.1,
              try await journal.nativeReceiptCandidate(relativePath:relativePath,sourceGeneration:before.1.generation,parentID:parentID)==candidate else {
            throw LocalUploadExecutionIssue.sourceChanged
        }
        return NASServiceNativeReceiptVerification(candidate:candidate,remote:resolved,
            rootIdentity:before.0.identity,localIdentity:before.1.identity)
    }
}

/// Prepares and delivers a response for one protected native create request.
/// The durable result records only that our callback ran; fileproviderd's
/// acceptance and safe capture retirement remain separate observations.
private actor NASServiceNativeDeliveryState {
    var sent=false
    func markSent(){sent=true}
}
public enum NASServiceNativeCreateResponse {
    public static func deliver(payload:NativeFilePayloadReceipt,parentID:String,root:URL,captures:URL,nativeCaptures:URL,
                               backend:any NASNewFileBackend,store:MetadataStore,journal:LocalUploadIntentJournal,
                               transport:any NASServiceUploadTransport,
                               respond:@Sendable (RemoteDriveItem) async throws -> Void) async throws -> Bool {
        let scope=await journal.namespaceScopeID()
        guard payload.scopeID==scope,try await journal.nativePayload(id:payload.id)==payload else {throw LocalUploadJournalError.unverifiedCommit}
        let key=NASNewFileCommitter.creationLeaseKey(scopeID:scope,relativePath:payload.relativePath)
        let delivery=NASServiceNativeDeliveryState()
        do { return try await store.withOperationLease(itemID:key) {
            guard let checked=try await NASServiceNativeReceiptVerifier.inspect(relativePath:payload.relativePath,parentID:parentID,
                root:root,captures:captures,nativeCaptures:nativeCaptures,nativeBody:payload.body,
                backend:backend,store:store,journal:journal,transport:transport) else{return false}
            guard checked.rootIdentity==payload.rootIdentity,checked.localIdentity==payload.localIdentity else {throw LocalUploadExecutionIssue.sourceChanged}
            let intent=checked.candidate.intent
            let pending=NativeContentConfirmation(scopeID:scope,sourceGeneration:intent.sourceGeneration,
                md5:intent.expectedMD5,remote:checked.remote,contentsDeferred:true)
            let effective=try await store.applyNASServiceNativeCreation(checked.remote,requestID:payload.requestID,nativeConfirmation:pending)
            guard let again=try await NASServiceNativeReceiptVerifier.inspect(relativePath:payload.relativePath,parentID:parentID,
                root:root,captures:captures,nativeCaptures:nativeCaptures,nativeBody:payload.body,
                backend:backend,store:store,journal:journal,transport:transport),
                again.candidate==checked.candidate,again.remote.id==effective.id,
                again.rootIdentity==payload.rootIdentity,again.localIdentity==payload.localIdentity else {throw LocalUploadExecutionIssue.sourceChanged}
            do {try await respond(effective)}
            catch {try? await journal.recordNativeResponseFailure(payloadID:payload.id);throw error}
            await delivery.markSent()
            // Never throw after delivering a callback: doing so could cause a
            // caller to invoke its completion twice. The catalog remains
            // deferred until system acceptance can be independently observed.
            try? await journal.recordNativeResponse(payloadID:payload.id,latestIntentID:intent.id,
                confirmedMD5:intent.expectedMD5,contentsDeferred:false)
            return true
        } } catch {
            if await delivery.sent {return true}
            throw error
        }
    }
}

/// This operation intentionally does not advance File Provider or the old
/// intent state. Integration must separately reconcile the native receipt.
public enum NASServiceUploadExecution {
    public static func run(lease: LocalUploadLease,clientID:String,root:URL,captures:URL,
                           backend:any NASNewFileBackend,store:MetadataStore,journal:LocalUploadIntentJournal,
                           transport:any NASServiceUploadTransport,mayRun:@Sendable ()->Bool) async throws -> NASServiceTransferReceipt {
        try await journal.requireEngine(.nasService)
        let key=NASNewFileCommitter.creationLeaseKey(scopeID:lease.intent.scopeID,relativePath:lease.intent.relativePath)
        return try await store.withOperationLease(itemID:key) {
            try await runLocked(lease:lease,clientID:clientID,root:root,captures:captures,backend:backend,
                                store:store,journal:journal,transport:transport,mayRun:mayRun)
        }
    }
    private static func runLocked(lease: LocalUploadLease,clientID:String,root:URL,captures:URL,
                           backend:any NASNewFileBackend,store:MetadataStore,journal:LocalUploadIntentJournal,
                           transport:any NASServiceUploadTransport,mayRun:@Sendable ()->Bool) async throws -> NASServiceTransferReceipt {
        try await journal.requireEngine(.nasService)
        guard mayRun() else { throw CancellationError() }; try Task.checkCancellation()
        let binding=try await NASServiceUploadPreparation.prepare(lease:lease,clientID:clientID,root:root,captures:captures,backend:backend,store:store,journal:journal)
        guard mayRun() else { throw CancellationError() }; try Task.checkCancellation()
        let receipt:NASServiceTransferReceipt
        do { receipt=try await transport.status(binding) }
        catch NASServiceTransferIssue.unknown {
            guard mayRun() else { throw CancellationError() };try Task.checkCancellation()
            let checked=try await NASServiceUploadPreparation.prepare(lease:lease,clientID:clientID,root:root,captures:captures,backend:backend,store:store,journal:journal)
            guard checked==binding,mayRun() else { throw CancellationError() }
            receipt=try await transport.create(binding,snapshot:captures.appendingPathComponent(lease.intent.snapshotName))
        }
        catch NASServiceTransferIssue.pending {
            guard mayRun() else { throw CancellationError() };try Task.checkCancellation()
            let checked=try await NASServiceUploadPreparation.prepare(lease:lease,clientID:clientID,root:root,captures:captures,backend:backend,store:store,journal:journal)
            guard checked==binding,mayRun() else { throw CancellationError() }
            receipt=try await transport.create(binding,snapshot:captures.appendingPathComponent(lease.intent.snapshotName))
        }
        guard receipt.operation==binding.operation,receipt.sha256==binding.contentSHA256,receipt.byteCount==lease.intent.byteCount else { throw LocalUploadJournalError.unverifiedCommit }
        try await journal.recordNASServiceObservation(lease,binding:binding,operation:receipt.operation,sha256:receipt.sha256,byteCount:receipt.byteCount)
        return receipt
    }
}

/// Isolated worker building block; it is not started by the current app.
public enum NASServiceUploadWorker {
    public static func runOne(clientID:String,root:URL,captures:URL,backend:any NASNewFileBackend,store:MetadataStore,
                              journal:LocalUploadIntentJournal,transport:any NASServiceUploadTransport,
                              legacyTransport:(any NASServiceEquivalenceTransport)? = nil,
                              priorityEpoch:Int64? = nil, realtimeOnly:Bool = false,
                              mayRun:@Sendable ()->Bool) async throws -> Bool {
        guard mayRun() else{return false};try Task.checkCancellation()
        guard let lease=try await journal.claimNext(priorityEpoch:priorityEpoch,realtimeOnly:realtimeOnly,engine:.nasService) else{return false}
        do {
            do {
                let result=try await NASServiceUploadExecution.run(lease:lease,clientID:clientID,root:root,captures:captures,
                    backend:backend,store:store,journal:journal,transport:transport,mayRun:mayRun)
                try await journal.awaitNativeReceipt(lease,receiptOperation:result.operation,sha256:result.sha256,byteCount:result.byteCount)
            } catch LocalUploadExecutionIssue.parentNotReady {
                guard let legacyTransport,mayRun() else{throw LocalUploadExecutionIssue.parentNotReady}
                guard let observation=try await NASLegacyEquivalenceObservation.inspect(lease:lease,clientID:clientID,root:root,
                    captures:captures,backend:backend,store:store,journal:journal,transport:legacyTransport) else{throw LocalUploadExecutionIssue.parentNotReady}
                guard mayRun() else{throw CancellationError()};try Task.checkCancellation()
                try await journal.awaitLegacyNativeIdentity(lease,candidate:observation.candidate,operation:observation.evidence.operation,
                    sha256:observation.evidence.sha256,byteCount:observation.evidence.byteCount)
            }
        } catch {
            let retry:Date?
            let busy:Bool
            if let issue=error as? MetadataStoreError,case .operationBusy=issue {busy=true} else {busy=false}
            if busy { retry=Date().addingTimeInterval(2) }
            else if error is CancellationError || LocalUploadTransport.isConnectionFailure(error) || error is LocalUploadConnectionWait {
                retry=Date().addingTimeInterval(30)
            } else { retry=nil }
            let detail=busy ? "同一文件正在处理，稍后继续" : (retry == nil ? "等待核对 NAS 同步状态，原文件和快照已保留" : "等待 NAS 连接恢复，上传记录和快照已保留")
            try await journal.deferUpload(lease,detail:detail,retryAt:retry)
            throw error
        }
        return true
    }
}

public actor LocalUploadExecutor {
    public enum Outcome: Sendable { case idle, deferred, reobserve, remoteCommitted(RemoteDriveItem) }
    private let backend: any NASNewFileBackend
    private let store: MetadataStore
    private let journal: LocalUploadIntentJournal
    private let scopeID: String
    private let root: URL
    private let captures: URL
    private let mayRun: @Sendable () -> Bool
    private let transport: LocalUploadTransport?
    /// Parent lookups are the one NAS round trip that repeats for every file in
    /// a burst. Cache them briefly so a directory full of small files costs one
    /// lookup instead of one per file.
    private var parentCache: [String: (item: RemoteDriveItem, at: Date)] = [:]
    /// 同目录子项名缓存：一次列目录可替代本目录后续文件的存在性查询。
    private var childNamesCache: [String: (names: Set<String>, at: Date)] = [:]
    private static let parentCacheTTL: TimeInterval = 120

    public init(backend: any NASNewFileBackend, store: MetadataStore, journal: LocalUploadIntentJournal,
                scopeID: String, root: URL, captures: URL,
                mayRun: @escaping @Sendable () -> Bool = { true }, transport: LocalUploadTransport? = nil) {
        self.backend = backend; self.store = store; self.journal = journal
        self.scopeID = scopeID; self.root = root; self.captures = captures; self.mayRun = mayRun; self.transport = transport
    }

    public func runOne(priorityEpoch: Int64? = nil, realtimeOnly: Bool = false) async throws -> Outcome {
        guard mayRun(), !Task.isCancelled else { return .idle }
        if let transport, !(await transport.mayStartNetworkWork()) { return .idle }
        guard let lease = try await journal.claimNext(priorityEpoch: priorityEpoch, realtimeOnly: realtimeOnly) else { return .idle }
        let intent = lease.intent
        var transfer: String?
        var pending: String?
        var stage = "捕获校验"
        var parentRevision: Int64?
        var verifiedRootIdentity: String?
        do {
            guard mayRun() else { throw CancellationError() }
            guard intent.scopeID == scopeID, await backend.newFileScopeID == scopeID else {
                throw LocalUploadExecutionIssue.scopeChanged
            }
            try Task.checkCancellation()
            let rootIdentity = try await LocalFileWork.run {
                try LocalUploadSnapshotter.metadata(root: self.root, relativePath: "").identity
            }
            verifiedRootIdentity = rootIdentity
            let context = try NASFileGenerationContext(root: root, rootIdentity: rootIdentity,
                relativePath: intent.relativePath, sourceGeneration: intent.sourceGeneration)
            let record = try await store.fileGenerationRecord(scopeID: scopeID, relativePath: intent.relativePath)
            let resuming = record?.rootIdentity == rootIdentity && record?.localIdentity == context.localIdentity &&
                record?.pending?.sourceGeneration == intent.sourceGeneration && record?.pending?.md5 == intent.expectedMD5
            if !resuming {
                let unchanged = try await LocalFileWork.run {
                    try LocalUploadSnapshotter.currentGeneration(root: self.root, relativePath: intent.relativePath) == intent.sourceGeneration
                }
                guard unchanged else { throw LocalUploadExecutionIssue.sourceChanged }
            }
            let payload = captures.appendingPathComponent(intent.snapshotName)
            var value = stat()
            guard lstat(payload.path, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
                  value.st_nlink == 1, value.st_flags & 0x40000000 == 0, value.st_size == intent.byteCount else {
                throw LocalUploadExecutionIssue.invalidCapture
            }
            // A different pending generation cannot be committed yet. Defer
            // before starting a transfer or hashing the entire capture again;
            // the committer repeats this check under the namespace lease to
            // protect against concurrent changes.
            if let previous = record?.pending,
               previous.sourceGeneration != intent.sourceGeneration || previous.md5 != intent.expectedMD5 {
                guard previous.md5 == intent.expectedMD5, previous.positiveCreateResponse != nil,
                      record?.baseline == nil else {
                    throw NASNewFileCommitError.pendingOtherGeneration
                }
            }
            stage = "父目录确认"
            parentRevision = try await journal.parentAvailabilityRevision(relativePath: (intent.relativePath as NSString).deletingLastPathComponent)
            guard let rootID = try await store.rootID() else { throw LocalUploadExecutionIssue.parentNotReady }
            let parentPath = (intent.relativePath as NSString).deletingLastPathComponent
            let name = (intent.relativePath as NSString).lastPathComponent
            let parent: RemoteDriveItem?
            if parentPath.isEmpty { parent = nil }
            else {
                guard let known = try await store.item(relativePath: parentPath), known.isFolder else {
                    NSLog("BinDrive parentWait path=%@ reason=catalog-missing", parentPath)
                    throw LocalUploadExecutionIssue.parentNotReady
                }
                if let cached = parentCache[parentPath], cached.item.id == known.id,
                   Date().timeIntervalSince(cached.at) < Self.parentCacheTTL {
                    parent = known
                } else {
                    let current = try await backend.itemAtExactPath(relativePath: parentPath)
                    if let current, current.isFolder, current.relativePath == parentPath,
                       try await store.resolvingNASIdentity(current).id == known.id {
                        parentCache[parentPath] = (known, Date())
                        parent = known
                    } else if current == nil {
                        // A missing old path may have been moved or deleted;
                        // do not recreate it or treat the catalog as proof.
                        parentCache[parentPath] = nil
                        throw LocalUploadExecutionIssue.remoteParentMissing
                    } else {
                        parentCache[parentPath] = nil
                        let remoteID = try? await store.resolvingNASIdentity(current ?? known).id
                        NSLog("BinDrive parentWait path=%@ reason=identity known=%@ remote=%@ remotePath=%@",
                              parentPath, known.id, remoteID ?? "nil", (current ?? known).relativePath)
                        throw LocalUploadExecutionIssue.parentNotReady
                    }
                }
            }
            guard mayRun() else { throw CancellationError() }
            try Task.checkCancellation()
            var knownAbsent = false
            if let parent, !parentPath.isEmpty {
                let names: Set<String>?
                if let cached = childNamesCache[parentPath],
                   Date().timeIntervalSince(cached.at) < Self.parentCacheTTL {
                    names = cached.names
                } else if let listed = try? await backend.childNames(in: parent) {
                    childNamesCache[parentPath] = (listed, Date())
                    names = listed
                } else {
                    names = nil
                }
                knownAbsent = names.map { !$0.contains(name) } ?? false
            }
            guard try await journal.planFileIdentity(rootKey: rootIdentity, relativePath: intent.relativePath,
                                                     localIdentity: context.localIdentity) else {
                throw NASNewFileCommitError.identityClaimedElsewhere
            }
            let pendingID = "local-engine:" + intent.id
            pending = pendingID
            try await store.createPendingUpload(id: pendingID, parentID: parent?.id ?? rootID,
                name: name, relativePath: intent.relativePath, size: intent.byteCount, intent: "captured-local-creation")
            let transferID = try await store.startTransfer(direction: .upload, relativePath: intent.relativePath, totalBytes: intent.byteCount)
            transfer = transferID
            try await journal.bindTransfer(transferID, to: lease)
            let catalog = store
            let progressGate = TransferProgressGate(interval: 1)
            stage = "NAS 提交与内容核对"
            let result = try await NASNewFileCommitter.commit(backend: backend, store: store,
                parent: parent, name: name, contents: payload, expectedMD5: intent.expectedMD5, context: context,
                publication: NASFileCommitPublication(transferID: transferID, pendingUploadID: pendingID,
                    creationRequestID: "local-engine:" + intent.id),
                allowEquivalentReadOnlyReconciliation: true,
                knownAbsent: knownAbsent,
                progress: { done, total in
                    guard done > 0, progressGate.shouldReport(bytes: done, total: total) else { return }
                    Task {
                        try? await catalog.updateTransfer(id: transferID, transferredBytes: done, totalBytes: total)
                        try? await catalog.updatePendingUpload(id: pendingID, transferredBytes: done, totalBytes: total)
                    }
                })
            // Publication is inside the common namespace lease. Reapplying an
            // older result here could regress a newer native generation.
            let effective = result.item
            stage = "NAS 确认记账"
            try await journal.confirmRemoteCommit(lease, remoteID: effective.id,
                remoteVersion: effective.cTag ?? effective.eTag ?? "", confirmedMD5: result.md5)
            // The original and capture remain owned; do not infer native
            // acknowledgement, latest-local-generation or eviction safety.
            if !parentPath.isEmpty, var cached = childNamesCache[parentPath] {
                cached.names.insert(name)
                childNamesCache[parentPath] = cached
            }
            return .remoteCommitted(effective)
        } catch {
            let ns = error as NSError
            let sourceUnavailable: Bool
            if case LocalUploadCaptureError.system(ENOENT) = error { sourceUnavailable = true }
            else { sourceUnavailable = false }
            let sourceChanged = (error as? LocalUploadExecutionIssue) == .sourceChanged ||
                (error as? LocalUploadCaptureError) == .sourceChanged
            let waiting = LocalUploadTransport.isConnectionFailure(error)
            let detail: String
            if sourceUnavailable { detail = "本地原路径已删除或移动；停止旧路径上传，快照保留" }
            else if sourceChanged { detail = "本地文件已更新；旧捕获保留，已重新安排当前版本核对" }
            else if waiting { detail = "等待 NAS 连接恢复（\(stage)），原件和上传快照已保留" }
            else if (error as? LocalUploadExecutionIssue) == .parentNotReady {
                detail = "等待父目录在 NAS 上确认，文件内容已保留"
            } else if (error as? LocalUploadExecutionIssue) == .remoteParentMissing {
                detail = "NAS 原父目录未找到，已保留文件，等待移动或删除状态核对"
            } else if let issue = error as? LocalUploadCaptureError {
                switch issue {
                case .unsafePath: detail = "原路径的父目录不可安全访问或已移动；上传快照保留，延后核对"
                case .unsupportedType: detail = "原路径当前不是可上传的普通文件；上传快照保留，延后核对"
                case .dataless: detail = "原文件当前为云端占位；上传快照保留，等待本地状态核对"
                case .sourceChanged: detail = "本地文件已变化；上传快照保留，等待新版本核对"
                case let .system(code): detail = "本地路径访问失败（POSIX \(code)）；上传快照保留，延后核对"
                }
            } else if error is NASNewFileCommitError { detail = error.localizedDescription }
            else if case SynologyNASError.versionConflict = error { detail = "远端版本已变化，已保留双方内容，其他文件继续传输" }
            else if case SynologyNASError.remoteItemMissing = error { detail = "NAS 原路径未找到该文件，上传快照已保留，等待核对" }
            else if case SynologyNASError.api(408) = error { detail = "NAS 路径不可用（File Station 408），上传快照已保留，等待核对" }
            else { detail = "\(stage)：\(ns.domain) (\(ns.code))" }
            if let transfer { try? await store.failTransfer(id: transfer, error: error) }
            if let pending { try? await store.failPendingUpload(id: pending, error: detail) }
            let permanent: Bool
            if case SynologyNASError.api(414) = error { permanent = true }
            else if case SynologyNASError.versionConflict = error { permanent = true }
            else if case SynologyNASError.invalidPath = error { permanent = true }
            else if let issue = error as? LocalUploadExecutionIssue {
                permanent = issue != .parentNotReady && issue != .remoteParentMissing
            } else if let issue = error as? NASNewFileCommitError {
                permanent = issue == .capturedBodyChanged || issue == .localIdentityChanged || issue == .ownershipUncertain || issue == .identityClaimedElsewhere
            } else { permanent = false }
            let isNASPathUnavailable: Bool
            if case SynologyNASError.api(408) = error { isNASPathUnavailable = true }
            else { isNASPathUnavailable = false }
            let backoff = error is LocalUploadCaptureError || isNASPathUnavailable ||
                (error as? NASNewFileCommitError) == .pendingOtherGeneration ||
                (error as? LocalUploadExecutionIssue) == .parentNotReady ||
                (error as? LocalUploadExecutionIssue) == .remoteParentMissing
            try await journal.deferUpload(lease, detail: detail,
                retryAt: permanent || sourceUnavailable ? nil : Date().addingTimeInterval(backoff ? lease.localValidationRetryDelay : 15),
                dependencyPath: (error as? LocalUploadExecutionIssue) == .parentNotReady ? (intent.relativePath as NSString).deletingLastPathComponent : nil,
                dependencyRevision: parentRevision, sourceUnavailable: sourceUnavailable,
                changedSourceRoot: sourceChanged ? verifiedRootIdentity : nil)
            if (error as? LocalUploadExecutionIssue) == .parentNotReady, let verifiedRootIdentity {
                let parentPath = (intent.relativePath as NSString).deletingLastPathComponent
                if !parentPath.isEmpty, try await store.item(relativePath: parentPath) == nil {
                    try await journal.requestDirectoryObservation(relativePath: parentPath, rootKey: verifiedRootIdentity)
                    return .reobserve
                }
            }
            return sourceChanged && verifiedRootIdentity != nil ? .reobserve : .deferred
        }
    }
}
