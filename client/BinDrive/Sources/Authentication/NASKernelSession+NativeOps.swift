import Foundation
import CryptoKit
import Darwin
import FileProvider
import BinDriveCore
import BinDriveSyncKernel
import os

extension NASKernelSession {

    /// The callback body is retained before any identity/parent lookup. Failed
    /// admission leaves a recoverable payload, not an invented successful item.
    func createCallback(requestID: String, parentID: String, name: String, isFolder: Bool,
                                payload: KernelNativePayload?, root: URL,
                                expectedLocal: LocalInventoryResult? = nil, preserved: KernelObjectVersion? = nil) async throws -> (RemoteDriveItem, String, String) {
        guard let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted else { throw KernelError.notReady }
        let path = [parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        guard !RebuildSourceIdentity.isSystemTrashPath(path) else { throw KernelError.notReady }
        let sourcePath = RemoteDriveItem.presentationPath(relativePath: path, isFolder: isFolder)
        if let plan = namespace?.importPlan, plan.hasCleanupHolds {
            guard try await !plan.isCleanupHeld(path: path), try await !plan.isCleanupHeld(path: sourcePath) else { throw KernelError.notReady }
        }
        let local = LocalInventory.inspect(root: root, relativePath: sourcePath)
        guard local.status == "present", local.kind == (isFolder ? .directory : .file),
              let physicalRoot = local.rootIdentity, let identity = local.identity else { throw KernelError.notReady }
        try requireNoHistoricalIdentityConflict(local)
        if let expectedLocal {
            guard local.rootIdentity == expectedLocal.rootIdentity, local.identity == expectedLocal.identity,
                  local.generation == expectedLocal.generation, local.presence == expectedLocal.presence else { throw KernelError.conflict }
        }
        let creationKey = preserved.map { "preserved-version:" + $0.record.native_id } ?? requestID
        let objectID = try await NASKernelNativeAdapter.creationObjectID(scope: ledger.scopeID, domain: ledger.domainID, requestID: creationKey)
        var successorAlias: String?
        var retiredOwner: String?
        var binding: KernelNativeIdentityBinding? = .init(rootIdentity: physicalRoot, localIdentity: identity, nativeID: objectID)
        if let owner = try await ledger.nativeIdentityOwner(rootIdentity: physicalRoot, localIdentity: identity), owner != objectID {
            guard !isFolder, local.presence == .materialized, let generation = local.generation,
                  let payload, payload.origin == .nativeCallback, payload.requestID == requestID,
                  let old = try await ledger.objectVersion(owner), old.record.observation.kind == "file"
            else { throw KernelError.conflict }
            if old.record.deleted || old == preserved {
                retiredOwner = owner
            } else {
                guard old.parentID == parentID, old.record.observation.path != path,
                      LocalInventory.inspect(root: root, relativePath: RemoteDriveItem.presentationPath(relativePath: old.record.observation.path, isFolder: false)).status == "absent",
                      try await ledger.hasRejectedDeletionBody(objectID: owner, sha256: payload.sha256, size: payload.byteCount)
                else { throw KernelError.conflict }
            }
            let storage = captures
            let digest = try await LocalFileWork.run {
                try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: sourcePath,
                    rootIdentity: physicalRoot, expectedGeneration: generation, storage: storage)
            }
            guard digest == payload.sha256 else { throw KernelError.conflict }
            // Create-only admission protects both versions. Leave the old binding in
            // place until Finder and the NAS independently confirm the new object.
            Self.namespaceLog.notice("create secured successor for retained object id=\(owner, privacy: .public)")
            successorAlias = try SyncKernelStore.successorAlias(prior: owner, root: physicalRoot, path: sourcePath, generation: generation)
            binding = nil
        }
        if namespace != nil, let rootID = try await catalog.rootID(), try await ledger.objectVersion(rootID) == nil {
            _ = try await prepareNamespaceObject(nativeID: rootID, root: root)
        }
        try await requireBaselineRoot(root: root, identity: physicalRoot)
        try await ensureDirectoryBaseline(nativeID: parentID, root: root)
        let after = LocalInventory.inspect(root: root, relativePath: sourcePath)
        guard after.status == "present", after.rootIdentity == physicalRoot, after.identity == identity,
              isFolder || after.generation == local.generation else { throw KernelError.notReady }
        var committedName = name
        if let payload, let version = try await ledger.objectVersion(objectID), let opID = version.operationID,
           let op = try await ledger.operation(opID), op.name != name {
            // Finder may renumber the local item before receiving our reply.
            // Resume only the same committed request with exactly the same bytes.
            guard expectedLocal != nil, op.action == .uploadNew, op.parentID == parentID,
                  op.generation == "creation-request:" + objectID, !version.record.deleted,
                  let captureID = op.captureID, let original = try await ledger.nativePayload(captureID),
                  original.requestID == requestID, original.origin == .nativeCallback,
                  original.byteCount == payload.byteCount, original.sha256 == payload.sha256,
                  version.record.observation.sha256 == payload.sha256 else { throw KernelError.conflict }
            committedName = op.name
        }
        let admitted = try await NASKernelNativeAdapter.admitCreationRequest(requestID: requestID, parentID: parentID,
            name: committedName, isFolder: isFolder, payload: payload, clientID: profile.clientID, ledger: ledger, catalog: catalog,
            nativeIdentity: binding, successorAlias: successorAlias, creationKey: creationKey)
        if try await ledger.operationState(admitted.id) != "committed" {
            try await writableHealth()
            if let recovery = try await ledger.claimUncertain(owner: processOwner, operationID: admitted.id) {
                try await execute(recovery, recovery: true, committed: { _ in })
            } else if let ready = try await ledger.claim(owner: processOwner, operationID: admitted.id) {
                try await execute(ready, recovery: false, committed: { _ in })
            }
        }
        let item = try await projectObjectOperation(admitted.id)
        if let retiredOwner {
            guard let version = try await ledger.objectVersion(objectID), version.operationID == admitted.id,
                  version.record.observation.path == [parent.relativePath, committedName].filter { !$0.isEmpty }.joined(separator: "/"), version.record.observation.sha256 == payload?.sha256,
                  LocalInventory.inspect(root: root, relativePath: sourcePath).generation == local.generation else { throw KernelError.conflict }
            try await ledger.adoptConfirmedFileBinding(root: physicalRoot, identity: identity, prior: retiredOwner, successor: version, preserved: preserved)
        }
        return (item, admitted.objectID, admitted.generation)
    }
    /// OS database recovery may reimport the current domain without a legacy
    /// migration plan. Reuse only an authenticated, unchanged remote identity;
    /// this path never creates, renames, deletes, or uploads remote content.
    public func verifiedSystemRecoveryItem(parentID: String, name: String, isFolder: Bool) async throws -> RemoteDriveItem? {
        guard namespace?.isFreshRemoteNamespace == true,
              let item = try await catalog.item(parentID: parentID, name: name) else { return nil }
        guard !item.isDeleted, item.isFolder == isFolder,
              let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted else { throw KernelError.conflict }
        if let state = try await catalog.kernelObject(itemID: item.id),
           let version = try await ledger.objectVersion(item.id) {
            guard state.item == item, state.owner.ledgerID == (await ledger.ledgerID),
                  state.remoteID == version.record.id else { throw KernelError.conflict }
            let remote = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: state.remoteID)
            try remote.validateReference(scope: profile.scope, client: profile.clientID, objectID: state.remoteID)
            guard remote == version.record, !remote.deleted else { throw KernelError.conflict }
        } else {
            try await verifyReimportMetadata(item, parent: parent, requireUniquePresentation: true)
        }
        guard try await catalog.item(id: item.id) == item else { throw KernelError.conflict }
        return item
    }

    /// Only a different, published object occupying this exact name is a Finder
    /// collision. Ownership and revision mismatches must keep their original error.
    public func confirmedCreationCollision(requestID: String, parentID: String, name: String) async throws -> RemoteDriveItem? {
        let requestedID = try await NASKernelNativeAdapter.creationObjectID(scope: ledger.scopeID, domain: ledger.domainID, requestID: requestID)
        guard let item = try await catalog.item(parentID: parentID, name: name),
              item.id != requestedID, item.id != requestID,
              let version = try await ledger.objectVersion(item.id), !version.record.deleted,
              version.parentID == parentID, version.record.observation.path == item.relativePath,
              version.record.revision == item.eTag else { return nil }
        return item
    }

    public func createCallbackFile(contents: URL, requestID: String, parentID: String, name: String, root: URL) async throws -> NASKernelCallbackReady {
        do {
            try await NASKernelNativeAdapter.preflightCreationRequest(requestID: requestID, parentID: parentID, name: name, ledger: ledger, catalog: catalog)
        } catch KernelCatalogError.conflictingProjection {
            // Finder can keep submitting the pre-collision name after it has
            // already renamed the local document. Admit its actual name only
            // when both the document ID and the callback bytes agree.
            guard let docID = RebuildSourceIdentity.temporaryDocumentID(requestID),
                  let occupied = try await confirmedCreationCollision(requestID: requestID, parentID: parentID, name: name),
                  let local = try await LocalFileWork.run({
                      try Self.bouncedDocument(root: root, occupiedPath: occupied.relativePath, documentID: docID)
                  }) else { throw KernelCatalogError.conflictingProjection }
            let actualName = (local.path as NSString).lastPathComponent
            return try await createReimportCallbackFile(contents: contents, requestID: requestID, parentID: parentID,
                name: actualName, root: root, relativePath: local.path, local: local)
        }
        let payload = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: requestID,
            root: root, storage: captures, ledger: ledger, permit: permit)
        var actualName = name
        var local: LocalInventoryResult?
        var preserved: KernelObjectVersion?
        let originalID = try await NASKernelNativeAdapter.creationObjectID(scope: ledger.scopeID, domain: ledger.domainID, requestID: requestID)
        if let previous = try await ledger.objectVersion(originalID), !previous.record.deleted,
           previous.record.observation.sha256 != payload.sha256 {
            // The same provisional Finder request can deliver edited bytes after
            // its first create committed. Only admit an independent numbered file.
            guard previous.parentID == parentID, let opID = previous.operationID,
                  let op = try await ledger.operation(opID), op.action == .uploadNew, op.name == name,
                  let capture = op.captureID, let prior = try await ledger.nativePayload(capture),
                  prior.requestID == requestID, prior.origin == .nativeCallback, prior.sha256 == previous.record.observation.sha256,
                  let docID = RebuildSourceIdentity.temporaryDocumentID(requestID),
                  let source = try await LocalFileWork.run({ try Self.bouncedDocument(root: root, occupiedPath: previous.record.observation.path, documentID: docID) }),
                  let sourceIdentity = source.identity, let rootIdentity = source.rootIdentity, let generation = source.generation
            else { throw KernelError.conflict }
            let original = try await NASNativeIdentityInventory.inspect(root: root, paths: [previous.record.observation.path], domainID: ledger.domainID)[0]
            guard original.nativeID == originalID, original.local.rootIdentity == rootIdentity,
                  let originalIdentity = original.local.identity, originalIdentity != sourceIdentity else { throw KernelError.conflict }
            let storage = captures
            let sha = try await LocalFileWork.run {
                try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: source.path, rootIdentity: rootIdentity,
                    expectedGeneration: generation, storage: storage)
            }
            guard sha == payload.sha256 else { throw KernelError.conflict }
            actualName = (source.path as NSString).lastPathComponent
            local = source
            preserved = previous
        }
        let (item, objectID, generation) = try await createCallback(requestID: requestID, parentID: parentID, name: actualName,
            isFolder: false, payload: payload, root: root, expectedLocal: local, preserved: preserved)
        let response = try await ledger.prepareNativeResponse(payloadID: payload.id, objectID: objectID, observedGeneration: generation)
        return .init(item: item, response: response)
    }

    public enum PriorDirectoryCreation: Sendable { case unknown, published(RemoteDriveItem), deleted }

    public static func priorDirectoryCreation(requestID: String, scopeID: String, catalog: MetadataStore) async throws -> PriorDirectoryCreation {
        let ledger = try await openOwnedLedger(catalog: catalog, scopeID: scopeID)
        return try await priorDirectoryCreation(requestID: requestID, ledger: ledger, catalog: catalog)
    }

    private static func priorDirectoryCreation(requestID: String, ledger: SyncKernelStore, catalog: MetadataStore, resumingOriginal: Bool = false) async throws -> PriorDirectoryCreation {
        let id = try await NASKernelNativeAdapter.creationObjectID(scope: ledger.scopeID, domain: ledger.domainID, requestID: requestID)
        let publishedID = try await catalog.creationReceipt(requestID: requestID)
        guard publishedID == nil || publishedID == id else { throw KernelError.notReady }
        guard let head = try await ledger.publishedDirectoryCreation(requestID: requestID, objectID: id, resumingOriginal: resumingOriginal) else {
            guard publishedID == nil else { throw KernelError.notReady }
            return .unknown
        }
        if head.deleted { return .deleted }
        guard let item = try await catalog.item(id: id), item.isFolder, !item.isDeleted,
              item.eTag == head.revision else { throw KernelError.notReady }
        return .published(item)
    }

    public func priorFinderDirectoryCreation(requestID: String) async throws -> PriorDirectoryCreation {
        try await Self.priorDirectoryCreation(requestID: requestID, ledger: ledger, catalog: catalog, resumingOriginal: true)
    }

    public func createCallbackDirectory(requestID: String, parentID: String, name: String, root: URL) async throws -> RemoteDriveItem {
        try await NASKernelNativeAdapter.preflightCreationRequest(requestID: requestID, parentID: parentID, name: name, ledger: ledger, catalog: catalog)
        return try await createCallback(requestID: requestID, parentID: parentID, name: name, isFolder: true, payload: nil, root: root).0
    }


    public func createFile(contents: URL, nativeID: String, parentID: String, name: String, root: URL) async throws -> NASKernelCallbackReady {
        let payload = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: nativeID,
            root: root, storage: captures, ledger: ledger, permit: permit)
        if try await usesObjectProtocol() { try await ensureDirectoryBaseline(nativeID: parentID, root: root) }
        guard !name.isEmpty, !name.contains("/"), ![".", ".."].contains(name),
              let parent = try await catalog.item(id: parentID) else { throw KernelError.invalidInput }
        let path = [parent.isRoot ? "" : parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        try await requireCleanupClear(paths: [path])
        guard !RebuildSourceIdentity.isSystemTrashPath(path) else { throw KernelError.notReady }
        let objectMode = try await usesObjectProtocol()
        if objectMode { guard try await ledger.objectVersion(parentID) != nil else { throw KernelError.notReady } }
        let id = try await NASKernelNativeAdapter.admitCreate(payload: payload, nativeID: nativeID, parentID: parentID,
            root: root, relativePath: path, storage: captures, ledger: ledger, catalog: catalog, permit: permit,
            clientID: objectMode ? profile.clientID : nil)
        if try await ledger.operationState(id) != "committed" {
            try await writableHealth()
            if let recovery = try await ledger.claimUncertain(owner: processOwner, operationID: id) {
                try await execute(recovery, recovery: true, committed: { _ in })
            } else if let ready = try await ledger.claim(owner: processOwner, operationID: id) {
                try await execute(ready, recovery: false, committed: { _ in })
            }
        }
        if let operation = try await ledger.operation(id) { try await requireCleanupClear(operation: operation) }
        let item = try await NASKernelNativeAdapter.project(operationID: id, ledger: ledger, catalog: catalog, permit: permit)
        let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: await ledger.domainID)[0]
        guard observed.status == "nativeIdentityObserved", observed.nativeID == nativeID, let generation = observed.local.generation else { throw KernelError.conflict }
        let response = try await ledger.prepareNativeResponse(payloadID: payload.id, objectID: nativeID, observedGeneration: generation)
        return .init(item: item, response: response)
    }

    public func delivered(_ ready: NASKernelCallbackReady) async throws {
        if let state = try await catalog.kernelObject(itemID: ready.item.id) {
            guard state.operationID == ready.response.operationID, state.generation == ready.response.generation,
                  state.item.eTag == ready.response.revision else { throw KernelError.conflict }
            try await catalog.recordKernelObjectResponse(state, permit: permit); return
        }
        guard let projection = try await catalog.kernelCatalogProjection(itemID: ready.item.id),
              projection.operationID == ready.response.operationID, projection.generation == ready.response.generation,
              projection.revision == ready.response.revision else { throw KernelError.conflict }
        try await catalog.recordKernelContentResponse(projection: projection, permit: permit)
        // Do not set native_ack here. Invoking a completion handler is not
        // independent evidence that File Provider accepted the generation.
    }

    public func createDirectory(nativeID: String, parentID: String, name: String, root: URL) async throws -> RemoteDriveItem {
        if try await usesObjectProtocol() { try await ensureDirectoryBaseline(nativeID: parentID, root: root) }
        guard !name.isEmpty, !name.contains("/"), ![".", ".."].contains(name),
              let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted else { throw KernelCatalogError.parentChanged }
        try await NASKernelNativeAdapter.verifyCreationNamespace(nativeID: nativeID, parentID: parentID, name: name,
            ledger: ledger, catalog: catalog)
        let path = [parent.isRoot ? "" : parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        try await requireCleanupClear(paths: [path])
        let domain = await ledger.domainID
        let expectedHead = try await ledger.objectState(nativeID)?.currentOperation
        let before = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: domain)[0]
        guard before.status == "nativeIdentityObserved", before.nativeID == nativeID, before.local.kind == .directory,
              let identity = before.local.identity, let rootIdentity = before.local.rootIdentity else { throw KernelError.notReady }
        // Child insertions alter directory mtime/size without replacing the
        // directory. Creation identity must survive those normal changes.
        let generation = "directory:" + rootIdentity + "|" + identity
        if !parent.isRoot {
            let observedParent = try await NASNativeIdentityInventory.inspect(root: root, paths: [parent.relativePath], domainID: domain)[0]
            try KernelNativeIdentityCheck.requireMatch(status: observedParent.status, actual: observedParent.nativeID,
                expected: parentID, mismatch: KernelCatalogError.parentChanged)
            guard observedParent.local.kind == .directory else { throw KernelCatalogError.parentChanged }
        }
        let after = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: domain)[0]
        guard after.status == "nativeIdentityObserved", after.nativeID == nativeID,
              after.local.identity == identity, after.local.rootIdentity == rootIdentity,
              let currentParent = try await catalog.item(id: parentID), currentParent.relativePath == parent.relativePath,
              currentParent.isFolder, !currentParent.isDeleted else { throw KernelError.conflict }
        let op = KernelOperation(id: UUID().uuidString, objectID: nativeID, generation: generation,
            action: .createDirectory, parentID: parentID, name: name)
        let context = KernelPublicationContext(relativePath: path, byteCount: 0, md5: nil)
        let id: String
        if try await usesObjectProtocol() {
            guard try await ledger.objectVersion(parentID) != nil else { throw KernelError.notReady }
            id = try await ledger.admitObjectMutation(op, clientID: profile.clientID, requestAlias: "directory:" + op.id,
                context: context, expectedCurrentOperationID: expectedHead)
        } else {
            id = try await ledger.admitDirectory(op, requestAlias: "directory:" + op.id,
                context: context, expectedCurrentOperationID: expectedHead)
        }
        if try await ledger.operationState(id) != "committed" {
            try await writableHealth()
            if let recovery = try await ledger.claimUncertain(owner: processOwner, operationID: id) {
                try await execute(recovery, recovery: true, committed: { _ in })
            } else if let ready = try await ledger.claim(owner: processOwner, operationID: id) {
                try await execute(ready, recovery: false, committed: { _ in })
            }
        }
        if let operation = try await ledger.operation(id) { try await requireCleanupClear(operation: operation) }
        let item = try await NASKernelNativeAdapter.project(operationID: id, ledger: ledger, catalog: catalog, permit: permit)
        let final = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: domain)[0]
        guard final.status == "nativeIdentityObserved", final.nativeID == nativeID,
              final.local.identity == identity, final.local.rootIdentity == rootIdentity else { throw KernelError.conflict }
        return item
    }

    public func protectDeferredContents(_ contents: URL, requestID: String, root: URL) async throws {
        _ = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: requestID,
            root: root, storage: captures, ledger: ledger, permit: permit)
    }

    /// Reads bind object identity and the full content digest. Metadata-only
    /// moves do not invalidate bytes; writes retain their own revision CAS.
    @discardableResult
    public func download(_ item: RemoteDriveItem, to destination: URL, progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> KernelCatalogObject? {
        guard !RebuildSourceIdentity.isSystemTrashPath(item.relativePath) else { throw KernelError.notReady }
        if let state = try await catalog.kernelObject(itemID: item.id) {
            guard state.owner.ledgerID == (await ledger.ledgerID),
                  let version = try await ledger.objectVersion(item.id) else { throw KernelError.unverifiedReceipt }
            let content = try KernelDownloadContent(state: state, requested: item)
            try content.validate(version.record)
            // Resolve location/revision by immutable object ID. A rename is not
            // a content change. The authenticated endpoint still verifies the
            // complete bytes against the selected record before returning them.
            // Retry bounded transient `.retry` responses (e.g. brief tunnel/503
            // hiccups) instead of immediately failing a Finder download.
            let retryDelays: [Duration] = [.milliseconds(500), .milliseconds(1_500)]
            var attempt = 0
            while true {
                try Task.checkCancellation()
                do {
                    let recordStarted = Date()
                    let remote = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: state.remoteID)
                    NSLog("BinDrive kernel download objectRecord seconds=%.3f", Date().timeIntervalSince(recordStarted))
                    try remote.validateReference(scope: profile.scope, client: profile.clientID, objectID: state.remoteID)
                    try content.validate(remote)
                    let streamStarted = Date()
                    let receipt = try await client.downloadObject(remote, scope: profile.scope, client: profile.clientID, to: destination, progress: progress)
                    NSLog("BinDrive kernel download verifiedStream bytes=%lld seconds=%.3f", receipt.observation.size, Date().timeIntervalSince(streamStarted))
                    try content.validate(receipt)
                    guard let current = try await catalog.kernelObject(itemID: item.id) else { throw KernelError.unverifiedReceipt }
                    try content.validate(current)
                    return current
                } catch NASServiceError.retry where attempt < retryDelays.count {
                    try? FileManager.default.removeItem(at: destination)
                    let delay = retryDelays[attempt]
                    attempt += 1
                    NSLog("BinDrive kernel download transient retry=%d item=%@", attempt, item.id)
                    try await Task.sleep(for: delay)
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    throw error
                }
            }
        }
        guard let projection = try await catalog.kernelCatalogProjection(itemID: item.id), !projection.isFolder,
              projection.owner.ledgerID == (await ledger.ledgerID) else { throw KernelError.unverifiedReceipt }
        try projection.validate(item: item)
        let request = try await ledger.committedFileRequest(operationID: projection.operationID)
        guard request.sourceIdentity == item.id, request.contentSHA256 == projection.sha256,
              request.remoteObjectID == projection.remoteID else { throw KernelError.unverifiedReceipt }
        let receipt = try await client.downloadFile(request, revision: projection.revision, to: destination, progress: progress)
        guard receipt.revision == projection.revision,
              try await catalog.kernelCatalogProjection(itemID: item.id) == projection,
              let current = try await catalog.item(id: item.id), current.eTag == item.eTag, current.cTag == item.cTag,
              current.relativePath == item.relativePath, current.size == item.size, !current.isDeleted else {
            try? FileManager.default.removeItem(at: destination)
            throw KernelError.unverifiedReceipt
        }
        return nil
    }

    public func downloadResponse(_ item: RemoteDriveItem, to destination: URL, progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> NASKernelDownloadReady {
        if let state = try await download(item, to: destination, progress: progress) {
            _ = try KernelDownloadContent(state: state, requested: item)
            return .init(item: state.item, state: state, projection: nil)
        }
        guard let projection = try await catalog.kernelCatalogProjection(itemID: item.id), projection.revision == item.eTag else { throw KernelError.conflict }
        return .init(item: item, state: nil, projection: projection)
    }
    public func delivered(_ response: NASKernelDownloadReady) async throws {
        if let state = response.state { try await catalog.recordKernelObjectResponse(state, permit: permit) }
        else if let projection = response.projection { try await catalog.recordKernelContentResponse(projection: projection, permit: permit) }
    }

    func runObjectStep(_ operation: KernelOperation, payloadID: String?, context: KernelPublicationContext) async throws -> RemoteDriveItem {
        if let plan = namespace?.importPlan, plan.hasCleanupHolds {
            guard try await !plan.isCleanupHeld(path: context.relativePath) else { throw KernelError.notReady }
        }
        let id: String
        if let existing = try await ledger.operation(operation.id) {
            guard existing == operation else { throw KernelError.conflict }
            id = existing.id
        } else {
            let head = try await ledger.objectState(operation.objectID)?.currentOperation
            id = try await ledger.admitObjectMutation(operation, clientID: profile.clientID, requestAlias: "change:" + operation.id,
                payloadID: payloadID, context: context, expectedCurrentOperationID: head)
        }
        if try await ledger.operationState(id) != "committed" {
            try await writableHealth(); try await recoverOwners()
            if let lease = try await ledger.claimUncertain(owner: processOwner, operationID: id) {
                try await execute(lease, recovery: true, committed: { _ in })
            } else if let lease = try await ledger.claim(owner: processOwner, operationID: id) {
                try await execute(lease, recovery: false, committed: { _ in })
            }
        }
        return try await projectObjectOperation(id)
    }

    /// Uses only an already durable intent and protected content. This method
    /// may finish in the background; it never fabricates native acceptance.
    func resumeNativeChange(_ change: KernelNativeChange) async throws -> RemoteDriveItem {
        guard try await ledger.nativeChange(key: change.key) == change else { throw KernelError.conflict }
        if let plan = namespace?.importPlan, plan.hasCleanupHolds {
            guard try await !plan.isCleanupHeld(path: change.relativePath),
                  try await !plan.isCleanupHeld(path: change.original.record.observation.path) else { throw KernelError.notReady }
        }
        if change.action == "modify", change.original.record.observation.kind == "file" { try await publishStagedNativeBaseline(change) }
        let id = change.original.record.native_id, original = change.original.record.observation
        let move = change.action == "modify" && original.path != change.relativePath
        if move {
            let operation = KernelOperation(id: change.moveID, objectID: id, generation: change.generation, action: .moveRemote,
                parentID: change.parentID, name: change.name, expectedRemoteRevision: change.original.record.revision)
            _ = try await runObjectStep(operation, payloadID: nil,
                context: .init(relativePath: change.relativePath, observation: original))
        }
        if let payloadID = change.payloadID {
            guard let payload = try await ledger.nativePayload(payloadID) else { throw KernelError.notReady }
            let revision: String
            if move {
                guard let receipt = try await ledger.objectMutationReceipt(operationID: change.moveID) else { throw KernelError.notReady }
                revision = receipt.object.revision
            } else { revision = change.original.record.revision }
            let operation = KernelOperation(id: change.contentID, objectID: id, generation: change.generation, action: .uploadChange,
                parentID: change.parentID, name: change.name, expectedRemoteRevision: revision,
                contentSHA256: payload.sha256, captureID: payload.captureID)
            _ = try await runObjectStep(operation, payloadID: payloadID,
                context: .init(relativePath: change.relativePath, byteCount: payload.byteCount, md5: payload.md5))
        }
        if let target = change.requestedMTimeNS {
            // Mixed content+date callbacks are deliberately split by the
            // File Provider adapter so content acceptance keeps its own head.
            guard change.payloadID == nil else { throw KernelError.notReady }
            let health = try await client.health(scopeID: profile.scope, clientID: profile.clientID, expectedServiceID: profile.serviceID)
            guard health.writeEnabled, health.capabilities.contains("conditional-file-mtime-v1") else { throw KernelError.notReady }
            let previous = move ? try await ledger.objectMutationReceipt(operationID: change.moveID)?.object : change.original.record
            guard let previous, previous.observation.kind == "file" else { throw KernelError.notReady }
            // A namespace identity survives edits and moves. Multiple distinct date
            // intents on that identity must not collide in the operation ledger.
            let dateGeneration: String
            if change.generation.hasPrefix("namespace:") {
                dateGeneration = try await ledger.operation(change.timestampID)?.generation ?? ("metadata:" + change.key)
            } else {
                dateGeneration = change.generation
            }
            let operation = KernelOperation(id: change.timestampID, objectID: id, generation: dateGeneration, action: .setRemoteMTime,
                parentID: change.parentID, name: change.name, expectedRemoteRevision: previous.revision, requestedMTimeNS: target)
            _ = try await runObjectStep(operation, payloadID: nil,
                context: .init(relativePath: change.relativePath, observation: previous.observation))
        }
        if change.action == "delete" {
            if try await ledger.operation(change.deleteID) == nil {
                let expected = Set([id] + (original.kind == "directory" ? try await ledger.objectDescendants(id).map { $0.record.native_id } : []))
                guard try await catalog.kernelDeletionClosure(itemID: id, owner: .init(scopeID: profile.scope, domainID: ledger.domainID,
                    ledgerID: ledger.ledgerID)) == expected else { throw KernelError.conflict }
            }
            let operation = KernelOperation(id: change.deleteID, objectID: id, generation: change.generation, action: .deleteRemote,
                parentID: change.parentID, name: change.name, expectedRemoteRevision: change.original.record.revision)
            _ = try await runObjectStep(operation, payloadID: nil,
                context: .init(relativePath: change.relativePath, observation: original))
        }
        try await ledger.completeNativeChange(change)
        guard let current = try await catalog.kernelObject(itemID: id), let version = try await ledger.objectVersion(id),
              current.item.eTag == version.record.revision, current.item.relativePath == version.record.observation.path,
              current.item.isDeleted == version.record.deleted else { throw KernelError.conflict }
        return current.item
    }

    func observeNativeChange(nativeID: String, parentID: String, path: String, root: URL,
                                     expectedBody: KernelNativePayload?, original: KernelObjectVersion, namespaceOnly: Bool = false) async throws -> (String, String) {
        let domain = await ledger.domainID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        guard let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted,
              [parent.isRoot ? "" : parent.relativePath, (path as NSString).lastPathComponent].filter({ !$0.isEmpty }).joined(separator: "/") == path else { throw KernelCatalogError.parentChanged }
        if !parent.isRoot {
            let nativeParent = try await NASNativeIdentityInventory.inspect(root: root, paths: [parent.relativePath], domainID: domain)[0]
            try KernelNativeIdentityCheck.requireMatch(status: nativeParent.status, actual: nativeParent.nativeID,
                expected: parentID, mismatch: KernelCatalogError.parentChanged)
            guard nativeParent.local.kind == .directory, nativeParent.local.rootIdentity == rootIdentity else { throw KernelCatalogError.parentChanged }
        }
        let folder = original.record.observation.kind == "directory"
        let localPath = RemoteDriveItem.presentationPath(relativePath: path, isFolder: folder)
        let before = try await NASNativeIdentityInventory.inspect(root: root, paths: [localPath], domainID: domain)[0]
        NSLog("BinDrive kernel modification observation status=%@ sameID=%d sameRoot=%d sameKind=%d", before.status,
            before.nativeID == nativeID, before.local.rootIdentity == rootIdentity, before.local.kind == (folder ? .directory : .file))
        try KernelNativeIdentityCheck.requireMatch(status: before.status, actual: before.nativeID,
            expected: nativeID, mismatch: KernelError.conflict)
        guard before.local.rootIdentity == rootIdentity, before.local.kind == (folder ? .directory : .file),
              let identity = before.local.identity else { throw KernelError.conflict }
        // A namespace callback acknowledges only the move. Its token must never
        // compare equal to the filesystem generation used to acknowledge bytes.
        let ownsNamespace: Bool
        if namespaceOnly, !folder, expectedBody == nil {
            ownsNamespace = try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: identity) == nativeID
        } else {
            ownsNamespace = false
        }
        guard let generation = KernelNativeIdentityCheck.modificationGeneration(before.local, namespaceOnly: ownsNamespace) else { throw KernelError.conflict }
        if !folder && !ownsNamespace && (expectedBody != nil || before.local.presence == .materialized) {
            guard before.local.presence == .materialized else { throw KernelError.notReady }
            let scope = await ledger.scopeID, storage = captures
            let expectedSHA = expectedBody?.sha256 ?? original.record.observation.sha256
            let expectedSize = expectedBody?.byteCount ?? original.record.observation.size
            // Matching bytes are already protected by the callback or the committed NAS object.
            // Preserve a separate durable capture when that proof cannot be established.
            let matchesProtectedBody: Bool
            if before.local.size == expectedSize {
                do {
                    let digest = try await LocalFileWork.run {
                        try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: localPath,
                            rootIdentity: rootIdentity, expectedGeneration: generation, storage: storage)
                    }
                    matchesProtectedBody = digest == expectedSHA
                } catch is CancellationError { throw CancellationError() }
                catch { matchesProtectedBody = false }
            } else {
                matchesProtectedBody = false
            }
            if !matchesProtectedBody {
                let body = try await LocalFileWork.run {
                    try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: localPath, storage: storage, expectedRootIdentity: rootIdentity)
                }
                let captured = try await NASKernelNativeAdapter.retain(body, requestID: "modify-observation:" + nativeID,
                    origin: .localObservation, storage: storage, ledger: ledger)
                guard body.sourceGeneration == generation,
                      captured.sha256 == expectedSHA,
                      captured.byteCount == expectedSize else { throw KernelError.conflict }
            }
        }
        let after = try await NASNativeIdentityInventory.inspect(root: root, paths: [localPath], domainID: domain)[0]
        try KernelNativeIdentityCheck.requireMatch(status: after.status, actual: after.nativeID,
            expected: nativeID, mismatch: KernelError.conflict)
        guard after.local.rootIdentity == rootIdentity,
              after.local.identity == identity,
              KernelNativeIdentityCheck.modificationGeneration(after.local, namespaceOnly: ownsNamespace) == generation else { throw KernelError.conflict }
        if !folder, let owner = try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: identity), owner != nativeID {
            // A separately committed successor may inherit this historical binding
            // only after the previous object's tombstone is in our ledger.
            try await ledger.adoptConfirmedFileBinding(root: rootIdentity, identity: identity, prior: owner, successor: original)
        } else {
            try await ledger.bindNativeIdentity(.init(rootIdentity: rootIdentity, localIdentity: identity, nativeID: nativeID))
        }
        return (generation, rootIdentity)
    }

    public func protectModificationContents(_ contents: URL?, nativeID: String, root: URL) async throws -> KernelNativePayload? {
        if let item = try await catalog.item(id: nativeID) {
            try await ledger.requireLegacyBaselineAccess(nativeID: nativeID, path: item.relativePath)
        }
        guard let contents else { return nil }
        return try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: nativeID,
            root: root, storage: captures, ledger: ledger, permit: permit, reuseUnbound: true)
    }

    /// Existing parents enter the same ledger on demand before a child create.
    func matchesNamespaceBase(nativeID: String, token: String) async throws -> Bool {
        guard let namespace, let entry = try await namespace.entry(nativeID: nativeID),
              let proof = try await ledger.initialNamespaceProof(nativeID: nativeID),
              proof.epoch == namespace.epoch, proof.sourceSHA256 == namespace.sourceSHA256,
              proof.versionHint == entry.versionHint else { return false }
        let data = entry.kind == "directory" ? Data(SHA256.hash(data: Data(entry.versionHint.utf8))) : Data(entry.versionHint.utf8)
        return token == data.base64EncodedString()
    }

    /// Resolves an explicitly prepared namespace into a verified NAS object.
    /// Its base is the published cloud namespace, never a claim that current
    /// local edited bytes match the NAS. No mutation/native ACK is generated.
    public func prepareNamespaceObject(nativeID: String, root: URL, expectedNASRevision: String? = nil) async throws -> RemoteDriveItem {
        let domain = await ledger.domainID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        guard let expected = try await catalog.item(id: nativeID), !expected.isDeleted else { throw KernelError.notReady }
        if let version = try await ledger.objectVersion(nativeID) {
            if let expectedNASRevision {
                guard !version.record.deleted, version.record.revision == expectedNASRevision else { throw KernelError.conflict }
                let remote = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id)
                guard remote == version.record else { throw KernelError.conflict }
            }
            try await requireBaselineRoot(root: root, identity: rootIdentity)
            if let state = try await catalog.kernelObject(itemID: nativeID) {
                guard state.remoteID == version.record.id, state.item.eTag == version.record.revision else { throw KernelError.conflict }
                return state.item
            }
            return try await NASKernelObjectAdapter.publishBaseline(nativeID: nativeID, expected: expected, ledger: ledger, catalog: catalog, permit: permit)
        }
        guard let namespace, let originalEntry = try await namespace.entry(nativeID: nativeID) else { throw KernelError.conflict }
        if let expectedNASRevision {
            guard originalEntry.nasReference?.revision == expectedNASRevision else { throw KernelError.conflict }
        }
        let resolvedPath = try await ledger.relocatedNamespacePath(originalEntry.path, epoch: namespace.epoch, sourceSHA256: namespace.sourceSHA256)
        let entry = resolvedPath == originalEntry.path ? originalEntry : try originalEntry.relocated(to: resolvedPath)
        guard expected.eTag == entry.versionHint, expected.relativePath == entry.path,
              expected.isFolder == (entry.kind == "directory"),
              expected.isRoot == entry.path.isEmpty else { throw KernelError.conflict }
        let parent: KernelObjectVersion?
        if let parentID = expected.parentID {
            let parentPath = (entry.path as NSString).deletingLastPathComponent
            guard !entry.path.isEmpty, entry.parentPath == parentPath,
                  let row = try await catalog.item(id: parentID), row.isFolder, !row.isDeleted,
                  row.relativePath == parentPath else { throw KernelError.conflict }
            if expectedNASRevision != nil {
                // A receipt-only pass must not provision or refresh ancestors.
                let version = try await ledger.baselineParent(parentID, rootIdentity: rootIdentity, clientID: profile.clientID)
                guard let state = try await catalog.kernelObject(itemID: parentID),
                      state.remoteID == version.record.id, state.item.eTag == version.record.revision,
                      state.item.relativePath == parentPath, row.eTag == version.record.revision else { throw KernelError.conflict }
                parent = version
            } else {
                let parentRow = try await prepareNamespaceObject(nativeID: parentID, root: root)
                guard entry.parentPath == parentPath, parentRow.relativePath == parentPath,
                      let version = try await ledger.objectVersion(parentID) else { throw KernelError.conflict }
                parent = version
            }
        } else {
            guard expected.isRoot, entry.path.isEmpty else { throw KernelError.conflict }
            parent = nil
        }
        let fresh = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: entry.path)
        guard entry.matches(fresh) else {
            Self.namespaceLog.notice("baseline object identity differs id=\(nativeID, privacy: .public)")
            throw KernelError.conflict
        }
        var reference: NASObjectRecord?
        if let known = entry.nasReference {
            var current = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: known.id)
            guard !current.deleted, current.native_id == nativeID, current.parent == (parent?.record.id ?? ""),
                  current.observation.path == entry.path else { throw KernelError.conflict }
            if let expectedNASRevision {
                guard current.revision == expectedNASRevision, current.observation == fresh else { throw KernelError.conflict }
            }
            if current.observation != fresh {
                guard fresh.physical_id != nil else { throw KernelError.notReady }
                let draft = NASObjectRefresh(scope: profile.scope, client: profile.clientID, operation: "namespace-refresh",
                    objectID: current.id, expectedRevision: current.revision, parent: current.parent, expected: fresh)
                let request = NASObjectRefresh(scope: profile.scope, client: profile.clientID, operation: "namespace-refresh-" + (try draft.requestDigest()),
                    objectID: current.id, expectedRevision: current.revision, parent: current.parent, expected: fresh)
                let receipt = try await client.refreshObject(request)
                guard let updated = receipt.after.first(where: { $0.id == current.id }) else { throw KernelError.unverifiedReceipt }
                current = updated
            }
            reference = current
        }
        let proof = await KernelNamespaceBaselineProof(epoch: namespace.epoch, sourceSHA256: namespace.sourceSHA256, versionHint: entry.versionHint)
        let generation = expected.isRoot ? rootIdentity : "namespace:" + entry.versionHint
        let observation = KernelBaselineObservation(domainID: domain, rootIdentity: rootIdentity, parentID: expected.parentID,
            local: .init(objectID: nativeID, path: entry.path, kind: expected.isFolder ? .directory : .file,
                         presence: expected.isRoot ? .materialized : .placeholder, generation: generation), namespaceBase: proof)
        let request = NASBaselineImport(scope: profile.scope, client: profile.clientID, decision: UUID().uuidString,
            nativeID: nativeID, parent: parent?.record.id ?? "", localGeneration: generation,
            localPresence: observation.local.presence.rawValue, localSHA256: "", evidenceDigest: try observation.evidenceDigest(),
            expected: fresh, expectedRevision: reference?.revision)
        let intent: KernelBaselineIntent
        do {
            intent = try await ledger.prepareNamespaceBaselineImport(.init(observation: observation, request: request))
        } catch KernelError.conflict {
            Self.namespaceLog.notice("baseline evidence differs from saved intent id=\(nativeID, privacy: .public)")
            throw KernelError.conflict
        }
        let receipt = try await client.importBaseline(intent.request)
        try receipt.validate(for: intent.request)
        guard try await client.observeObject(scope: profile.scope, client: profile.clientID, path: entry.path) == receipt.object.observation,
              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == rootIdentity else {
            Self.namespaceLog.notice("baseline observation changed after NAS import id=\(nativeID, privacy: .public)")
            throw KernelError.conflict
        }
        if try await catalog.item(id: nativeID) != expected {
            // Another callback may already have projected this exact receipt.
            // The catalog installer still compares the receipt inside its transaction.
            guard let state = try await catalog.kernelObject(itemID: nativeID),
                  state.sequence == 0, state.remoteID == receipt.object.id,
                  state.item.eTag == receipt.object.revision else {
                Self.namespaceLog.notice("baseline catalog version changed id=\(nativeID, privacy: .public)")
                throw KernelError.conflict
            }
        }
        try await ledger.importBaseline(.init(observation: intent.observation, request: intent.request, receipt: receipt))
        let published = try await NASKernelObjectAdapter.publishBaseline(nativeID: nativeID, expected: expected, ledger: ledger, catalog: catalog, permit: permit)
        if published.isRoot, let volume = try Self.mountedVolume(root),
           try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == rootIdentity {
            let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
            try await catalog.pinKernelRootVolume(volume, owner: owner, receiptDigest: receipt.request_digest, permit: permit)
        }
        return published
    }

    public struct NamespaceBaselineCheckpoint: Decodable, Equatable, Sendable {
        public let path: String
        public let parent: String?
        public let size: Int64
        public let etag, ctag: String?
    }

    public struct NamespaceBaselineSelection: Sendable {
        public let id: String
        public let revision: String?
        public let observation: NASBaselineObservationResult?
        public let checkpoint: NamespaceBaselineCheckpoint?
        public let takeoverObject: NASObjectRecord?
        public init(id: String, revision: String?, observation: NASBaselineObservationResult? = nil,
                    checkpoint: NamespaceBaselineCheckpoint? = nil, takeoverObject: NASObjectRecord? = nil) {
            self.id = id; self.revision = revision; self.observation = observation; self.checkpoint = checkpoint; self.takeoverObject = takeoverObject
        }
    }

    public struct NamespaceBaselineResult: Encodable, Sendable {
        public let nativeID, status: String
        public let revision, stage, reason: String?
        public let nativeAcknowledgement = false
    }

    struct NamespaceBatchCandidate {
        let selection: NamespaceBaselineSelection
        let expected: RemoteDriveItem
        let entry: PreparedNamespaceEntry
        let parent: KernelObjectVersion
        let local: LocalInventoryResult
        let request: NASBaselineObservationRequest
    }

    /// Read and seal a single cloud file while normal synchronization runs.
    /// The commit still resolves the Finder identity and validates this reply
    /// against the current namespace and the original durable intent.
    public func observeNamespaceBaselineFile(_ selection: NamespaceBaselineSelection, root: URL) async throws -> NASBaselineObservationResult {
        let replies = try await observeNamespaceBaselineFiles([selection], root: root)
        guard let reply = replies[0],
              reply.observation?.physical_id != nil else { throw KernelError.conflict }
        return reply
    }

    /// Read cloud file bodies on the NAS while ordinary sync is available.
    /// The resulting observations do not grant permission to write the index.
    public func observeNamespaceBaselineFiles(_ selection: [NamespaceBaselineSelection], root: URL) async throws -> [NASBaselineObservationResult?] {
        guard !SyncPauseState.isPaused, let namespace, (1...64).contains(selection.count),
              Set(selection.map(\.id)).count == selection.count,
              selection.allSatisfy({ $0.observation == nil }) else { throw KernelError.notReady }
        let domain = await ledger.domainID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        let health = try await client.health(scopeID: profile.scope, clientID: profile.clientID, expectedServiceID: profile.serviceID)
        guard health.capabilities.contains("baseline-required-seal-v1") else { throw KernelError.notReady }
        var requests: [(index: Int, request: NASBaselineObservationRequest)] = []
        for (index, item) in selection.enumerated() {
            guard let expected = try await catalog.item(id: item.id), !expected.isDeleted, !expected.isFolder,
                  let original = try await namespace.entry(nativeID: item.id) else { continue }
            do {
                try await ledger.requireLegacyBaselineAccess(nativeID: item.id, path: expected.relativePath)
            } catch let error as KernelError where error == .inFlight || error == .conflict {
                continue
            }
            if selection.count > 1, try await ledger.baselineIntent(objectID: item.id) != nil { continue }
            let path = try await ledger.relocatedNamespacePath(original.path, epoch: namespace.epoch, sourceSHA256: namespace.sourceSHA256)
            let entry = original.path == path ? original : try original.relocated(to: path)
            let local = LocalInventory.inspect(root: root, relativePath: expected.fileProviderRelativePath)
            guard local.rootIdentity == rootIdentity, Self.isCloudBaselineFile(local),
                  expected.relativePath.utf8.elementsEqual(entry.path.utf8), expected.eTag == entry.versionHint,
                  item.revision.map({ $0 == entry.nasReference?.revision }) ?? (entry.nasReference == nil) else { continue }
            requests.append((index, .init(entry: entry, record: entry.nasReference)))
        }
        var results = [NASBaselineObservationResult?](repeating: nil, count: selection.count)
        if requests.isEmpty { return results }
        guard !SyncPauseState.isPaused else { throw KernelError.notReady }
        let replies = try await client.observeBaselineBatch(scope: profile.scope, client: profile.clientID, requests: requests.map(\.request))
        guard replies.count == requests.count else { throw KernelError.unverifiedReceipt }
        for (reply, candidate) in zip(replies, requests) {
            try reply.validate(for: candidate.request, scope: profile.scope, client: profile.clientID)
            results[candidate.index] = reply
        }
        if selection.count == 1, results[0]?.code == "retry" { throw NASServiceError.retry }
        return results
    }

    static func isCloudBaselineFile(_ local: LocalInventoryResult) -> Bool {
        local.status == "ancestorPlaceholder" || local.status == "absent" ||
            (local.status == "present" && local.presence == .placeholder)
    }

    static let rootMountVerification = BaselineRootMountVerification()

    static func mountedVolume(_ root: URL) throws -> UUID? {
        // A new URL avoids reusing resource values cached before a remount.
        try URL(fileURLWithPath: root.path, isDirectory: true).resourceValues(forKeys: [.volumeUUIDStringKey])
            .volumeUUIDString.flatMap(UUID.init(uuidString:))
    }

    func requireBaselineRoot(root: URL, identity: String) async throws {
        guard let rootID = try await catalog.rootID(), let baseline = try await ledger.importedBaseline(objectID: rootID),
              try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == identity else { throw KernelError.wrongScope }
        guard baseline.observation.rootIdentity != identity else { return }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        guard let volume = try await catalog.kernelRootVolume(owner: owner, receiptDigest: baseline.receipt.request_digest) else {
            throw KernelError.wrongScope
        }
        try await verifyBaselineRootMount(root: root, rootID: rootID, identity: identity, volume: volume, baseline: baseline, owner: owner)
    }

    /// The repair CLI supplies the independently known volume for an older
    /// ledger. Save it only after the current Finder and NAS roots are proven.
    public func permitBaselineRootDeviceChange(root: URL, volumeUUID: UUID, rememberVolume: Bool = false) async throws {
        guard let rootID = try await catalog.rootID(), let baseline = try await ledger.importedBaseline(objectID: rootID) else { throw KernelError.conflict }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        let identity = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        if let pinned = try await catalog.kernelRootVolume(owner: owner, receiptDigest: baseline.receipt.request_digest), pinned != volumeUUID {
            throw KernelError.conflict
        }
        try await verifyBaselineRootMount(root: root, rootID: rootID, identity: identity, volume: volumeUUID, baseline: baseline, owner: owner)
        if rememberVolume {
            try await catalog.pinKernelRootVolume(volumeUUID, owner: owner, receiptDigest: baseline.receipt.request_digest, permit: permit)
        }
    }

    func verifyBaselineRootMount(root: URL, rootID: String, identity: String, volume: UUID,
                                         baseline: KernelImportedBaseline, owner: KernelCatalogOwner) async throws {
        guard try Self.mountedVolume(root) == volume, let state = try await catalog.kernelObject(itemID: rootID),
              state.owner == owner, state.item.isRoot, !state.item.isDeleted else { throw KernelError.conflict }
        let key = BaselineRootMountVerification.Key(owner: owner, serviceID: profile.serviceID,
            rootPath: root.standardizedFileURL.path, identity: identity, receiptDigest: baseline.receipt.request_digest, volume: volume)
        let remote = try await Self.rootMountVerification.verify(key) { [client, profile] in
            guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: owner.domainID) == identity else {
                throw KernelError.conflict
            }
            let remote = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: state.remoteID)
            let observed = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: "")
            guard remote == baseline.receipt.object, remote.client == profile.clientID,
                  observed.kind == "directory", observed.path.isEmpty,
                  observed.device == remote.observation.device, observed.inode == remote.observation.inode,
                  let physicalID = remote.observation.physical_id, observed.physical_id == physicalID else { throw KernelError.conflict }
            return remote
        }
        guard remote.id == state.remoteID, remote.revision == state.item.eTag, try Self.mountedVolume(root) == volume,
              try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == identity,
              try await catalog.kernelObject(itemID: rootID) == state else { throw KernelError.conflict }
        try await ledger.permitBaselineRootDeviceChange(rootID: rootID, currentIdentity: identity, remoteRoot: remote)
    }

    /// Existing Finder rows only. Every remote receipt is tied to a durable
    /// local intent before sending it. Retrying reconstructs the same batch from
    /// the catalog and those intents, including after a partial NAS commit.
    public func prepareNamespaceBaselineBatch(_ selection: [NamespaceBaselineSelection], root: URL, online: Bool = false) async throws -> [NamespaceBaselineResult] {
        func canCommit() -> Bool { online ? !SyncPauseState.isPaused : SyncPauseState.isUserPaused }
        guard (1...64).contains(selection.count), Set(selection.map(\.id)).count == selection.count,
              canCommit(), let namespace else { throw KernelError.notReady }
        let start = ProcessInfo.processInfo.systemUptime
        var finderTime: TimeInterval = 0
        let domain = await ledger.domainID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        let scope = profile.scope, clientID = profile.clientID
        var candidates: [NamespaceBatchCandidate] = []
        var results: [String: NamespaceBaselineResult] = [:]
        var importedIDs: Set<String> = []
        func held(_ id: String, _ stage: String, _ reason: String) {
            results[id] = .init(nativeID: id, status: "held", revision: nil, stage: stage, reason: reason)
        }
        func ready(_ id: String, _ revision: String) {
            results[id] = .init(nativeID: id, status: "baselinePrepared", revision: revision, stage: nil, reason: nil)
        }
        // The frozen namespace is immutable. Restrict reuse of move proofs to
        // this call; a failed page falls back to each candidate independently.
        var frozen: [String: PreparedNamespaceEntry] = [:]
        for item in selection {
            if let entry = try? await namespace.entry(nativeID: item.id) { frozen[item.id] = entry }
        }
        let frozenIDs = selection.map(\.id).filter { frozen[$0] != nil }
        let resolved = try? await ledger.relocatedNamespacePaths(frozenIDs.compactMap { frozen[$0]?.path },
            epoch: namespace.epoch, sourceSHA256: namespace.sourceSHA256)
        let pagePaths = Dictionary(uniqueKeysWithValues: zip(frozenIDs, resolved ?? []))
        for item in selection {
            var stage = "catalog"
            do {
                guard let expected = try await catalog.item(id: item.id), !expected.isDeleted, !expected.isRoot,
                      let parentID = expected.parentID else { throw KernelError.notReady }
                if let issued = item.takeoverObject {
                    guard online, item.observation == nil, item.revision == issued.revision,
                          issued.client == clientID, issued.native_id == item.id, !issued.deleted,
                          issued.observation.kind == "file", issued.observation.path.utf8.elementsEqual(expected.relativePath.utf8),
                          issued.observation.physical_id != nil else { throw KernelError.conflict }
                    try issued.validateReference(scope: scope, client: clientID, objectID: issued.id)
                }
                if online {
                    stage = "onlineEligibility"
                    guard !expected.isFolder, expected.availabilityPolicy == .cloudOnly,
                          let checkpoint = item.checkpoint else { throw KernelError.notReady }
                    guard expected.relativePath.utf8.elementsEqual(checkpoint.path.utf8),
                          expected.parentID == checkpoint.parent, expected.size == checkpoint.size,
                          expected.cTag == checkpoint.ctag else { throw KernelError.conflict }
                }
                stage = "historyGuard"
                try await ledger.requireLegacyBaselineAccess(nativeID: item.id, path: expected.relativePath)
                stage = "parent"
                let parent = try await ledger.baselineParent(parentID, rootIdentity: rootIdentity, clientID: clientID)
                guard let parentState = try await catalog.kernelObject(itemID: parentID), !parentState.item.isDeleted,
                      parentState.remoteID == parent.record.id, parentState.item.eTag == parent.record.revision,
                      parentState.item.relativePath == (expected.relativePath as NSString).deletingLastPathComponent else {
                    throw KernelError.conflict
                }
                stage = "existingVersion"
                if let localVersion = try await ledger.objectVersion(item.id) {
                    let record = localVersion.record
                    guard !record.deleted, record.parent == parent.record.id,
                          record.observation.path.utf8.elementsEqual(expected.relativePath.utf8),
                          item.revision.map({ $0 == record.revision }) ?? true else { throw KernelError.conflict }
                    // A batch interrupted after local ledger commit reuses the
                    // original intent and asks NAS to revalidate its receipt.
                    if let state = try await catalog.kernelObject(itemID: item.id) {
                        guard state.remoteID == record.id, state.item.eTag == record.revision,
                              expected.eTag == record.revision else { throw KernelError.conflict }
                        ready(item.id, record.revision)
                        continue
                    }
                    importedIDs.insert(item.id)
                }
                stage = "pendingOperation"
                if try await ledger.objectState(item.id) != nil { throw KernelError.inFlight }
                if online, expected.eTag != item.checkpoint?.etag { throw KernelError.conflict }
                stage = "frozenNamespace"
                guard let original = frozen[item.id] else { throw KernelError.notReady }
                let path: String
                if let cached = pagePaths[item.id] { path = cached }
                else { path = try await ledger.relocatedNamespacePath(original.path, epoch: namespace.epoch, sourceSHA256: namespace.sourceSHA256) }
                let entry = original.path == path ? original : try original.relocated(to: path)
                guard expected.eTag == entry.versionHint, expected.relativePath.utf8.elementsEqual(entry.path.utf8),
                      expected.isFolder == (entry.kind == "directory"),
                      (item.takeoverObject.map { $0.parent == parent.record.id && (entry.matches($0.observation) || entry.matchesIssuedTakeover($0)) && (entry.nasReference == nil || entry.nasReference == $0) } ?? (item.revision.map { $0 == entry.nasReference?.revision } ?? (entry.nasReference == nil))) else { throw KernelError.conflict }
                let localPath = expected.fileProviderRelativePath
                stage = "localObservation"
                var local = LocalInventory.inspect(root: root, relativePath: localPath)
                guard local.rootIdentity == rootIdentity else { throw KernelError.conflict }
                switch local.status {
                case "present":
                    stage = "nativeIdentity"
                    let finderStart = ProcessInfo.processInfo.systemUptime
                    defer { finderTime += ProcessInfo.processInfo.systemUptime - finderStart }
                    var observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [localPath], domainID: domain)
                    if observed.first?.status == "identityOrGenerationChanged" {
                        observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [localPath], domainID: domain)
                    }
                    guard let native = observed.first, native.status == "nativeIdentityObserved" else {
                        stage = "nativeIdentity." + (observed.first?.status ?? "unavailable")
                        throw KernelError.notReady
                    }
                    guard native.nativeID == item.id else { throw KernelError.conflict }
                    guard local.rootIdentity == native.local.rootIdentity, local.identity == native.local.identity,
                          local.kind == native.local.kind, local.presence == native.local.presence else {
                        stage = "nativeIdentity.localIdentityChanged"
                        throw KernelError.notReady
                    }
                    // The probe rechecked this generation on both sides of
                    // the system callback. Keep it for the final CAS.
                    local = native.local
                case "ancestorPlaceholder":
                    // File Provider has no leaf dirent below a dormant parent.
                    // The existing catalog row and frozen native ID are the
                    // identity. No open, create or reimport request is issued.
                    break
                case "absent":
                    // The catalog may already know this remote-only child
                    // even though Finder has never materialized its dirent.
                    guard expected.availabilityPolicy == .cloudOnly,
                          try await ledger.nativeIdentityBindings(rootIdentity: rootIdentity, nativeID: item.id).isEmpty else { throw KernelError.notReady }
                default:
                    stage = "localObservation." + local.status
                    throw KernelError.notReady
                }
                if online && !Self.isCloudBaselineFile(local) {
                    held(item.id, "localChanged", "notCloudOnly")
                    continue
                }
                candidates.append(.init(selection: item, expected: expected, entry: entry, parent: parent, local: local,
                                        request: .init(entry: entry, record: item.takeoverObject ?? entry.nasReference)))
            } catch {
                // Only candidates that passed the current identity checks can
                // be sent, including locally imported but unprojected rows.
                importedIDs.remove(item.id)
                held(item.id, stage, String(describing: error))
            }
        }

        if candidates.isEmpty { return selection.compactMap { results[$0.id] } }
        let eligible = ProcessInfo.processInfo.systemUptime
        var pending: [KernelBaselineIntent?] = []
        for candidate in candidates {
            pending.append(try await ledger.baselineIntent(objectID: candidate.selection.id))
        }
        let needsObservation = candidates.indices.filter {
            pending[$0] == nil && candidates[$0].selection.observation == nil &&
                candidates[$0].selection.takeoverObject?.observation.usesSHA256Receipt != true
        }
        var observations: [Int: NASBaselineObservationResult] = [:]
        if !needsObservation.isEmpty {
            let requests = needsObservation.map { candidates[$0].request }
            let replies = try await client.observeBaselineBatch(scope: scope, client: clientID, requests: requests)
            guard replies.count == requests.count else { throw KernelError.unverifiedReceipt }
            for (index, reply) in zip(needsObservation, replies) {
                try reply.validate(for: candidates[index].request, scope: scope, client: clientID)
                observations[index] = reply
            }
        }

        var prepared: [(candidate: NamespaceBatchCandidate, intent: KernelBaselineIntent, submission: NASBaselineSubmission)] = []
        var drafts: [(candidate: NamespaceBatchCandidate, intent: KernelBaselineIntent, seal: String)] = []
        for index in candidates.indices {
            let candidate = candidates[index], id = candidate.selection.id
            do {
                let observation: NASObjectObservation, seal: String
                if let reply = candidate.selection.observation {
                    try reply.validate(for: candidate.request, scope: scope, client: clientID)
                    guard !candidate.expected.isFolder, Self.isCloudBaselineFile(candidate.local),
                          let fresh = reply.observation, let signed = reply.seal, fresh.physical_id != nil,
                          pending[index].map({ $0.request.expected == fresh }) ?? true else { throw KernelError.conflict }
                    observation = fresh
                    seal = signed
                } else if let previous = pending[index] {
                    observation = previous.request.expected
                    seal = ""
                } else if let issued = candidate.selection.takeoverObject, issued.observation.usesSHA256Receipt {
                    // NAS verifies this exact issued revision during the import RPC.
                    observation = issued.observation
                    seal = ""
                } else if let reply = observations[index], let fresh = reply.observation, let signed = reply.seal {
                    observation = fresh
                    seal = signed
                } else {
                    held(id, "nasObservation", observations[index]?.code ?? "unverifiedReceipt")
                    continue
                }
                if let issued = candidate.selection.takeoverObject {
                    guard issued.observation == observation,
                          pending[index].map({ $0.request.expected_revision == issued.revision }) ?? true,
                          observations[index].map({ $0.record == issued }) ?? (pending[index] != nil || issued.observation.usesSHA256Receipt) else {
                        throw KernelError.conflict
                    }
                }
                guard candidate.entry.matches(observation) || candidate.selection.takeoverObject.map(candidate.entry.matchesIssuedTakeover) == true, canCommit() else { throw KernelError.conflict }
                let resident = !candidate.expected.isFolder && candidate.local.presence == .materialized
                let presence: LocalPresence = resident ? .materialized : .placeholder
                let generation: String
                let localSHA: String
                if resident {
                    guard let current = candidate.local.generation, candidate.local.size == observation.size else { throw KernelError.conflict }
                    let scratch = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("BaselineVerification", isDirectory: true)
                    let sha = try await LocalFileWork.run {
                        try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: candidate.expected.fileProviderRelativePath,
                            rootIdentity: rootIdentity, expectedGeneration: current, storage: scratch)
                    }
                    guard sha == observation.sha256 else { throw KernelError.conflict }
                    generation = current
                    localSHA = sha
                } else {
                    generation = "namespace:" + candidate.entry.versionHint
                    localSHA = ""
                }
                let evidence = KernelBaselineObservation(domainID: domain, rootIdentity: rootIdentity, parentID: candidate.expected.parentID,
                    local: .init(objectID: id, path: candidate.entry.path, kind: candidate.expected.isFolder ? .directory : .file,
                                 presence: presence, generation: generation, sha256: resident ? localSHA : nil),
                    namespaceBase: .init(epoch: namespace.epoch, sourceSHA256: namespace.sourceSHA256, versionHint: candidate.entry.versionHint))
                let request = NASBaselineImport(scope: scope, client: clientID, decision: UUID().uuidString, nativeID: id,
                    parent: candidate.parent.record.id, localGeneration: generation, localPresence: presence.rawValue,
                    localSHA256: localSHA, evidenceDigest: try evidence.evidenceDigest(), expected: observation,
                    expectedRevision: candidate.selection.revision)
                let intent: KernelBaselineIntent
                if let saved = pending[index], resident, saved.observation.local.presence == .placeholder {
                    guard saved.observation.namespaceBase == evidence.namespaceBase,
                          saved.observation.rootIdentity == rootIdentity, saved.request.expected == observation,
                          saved.request.expected_revision == candidate.selection.revision,
                          saved.request.parent == request.parent else { throw KernelError.conflict }
                    intent = saved
                } else if importedIDs.contains(id) {
                    guard let saved = pending[index], saved.observation == evidence, saved.request.expected == observation,
                          saved.request.expected_revision == candidate.selection.revision,
                          saved.request.parent == request.parent else { throw KernelError.conflict }
                    intent = saved
                } else {
                    drafts.append((candidate, .init(observation: evidence, request: request), seal))
                    continue
                }
                if online { _ = try await ledger.prepareNamespaceBaselineImport(intent, online: true) }
                prepared.append((candidate, intent, .init(request: intent.request, seal: seal, requireSeal: candidate.selection.observation != nil)))
            } catch {
                held(id, "intent", String(describing: error))
            }
        }
        if !drafts.isEmpty {
            guard canCommit() else { throw KernelError.notReady }
            do {
                let intents = try await ledger.prepareNamespaceBaselineIntents(drafts.map(\.intent), online: online)
                for (draft, intent) in zip(drafts, intents) {
                    prepared.append((draft.candidate, intent, .init(request: intent.request, seal: draft.seal, requireSeal: draft.candidate.selection.observation != nil)))
                }
            } catch let error as KernelError where error == .conflict || error == .inFlight {
                // The batch transaction rolled back. Keep the existing
                // per-object conflict handling for unaffected candidates.
                for draft in drafts {
                    guard canCommit() else { throw KernelError.notReady }
                    do {
                        let intent = try await ledger.prepareNamespaceBaselineImport(draft.intent, online: online)
                        prepared.append((draft.candidate, intent, .init(request: intent.request, seal: draft.seal, requireSeal: draft.candidate.selection.observation != nil)))
                    } catch {
                        held(draft.candidate.selection.id, "intent", String(describing: error))
                    }
                }
            }
        }
        if prepared.isEmpty { return selection.compactMap { results[$0.id] } }
        guard canCommit() else { throw KernelError.notReady }
        let submissions = prepared.map(\.submission)
        let sending = ProcessInfo.processInfo.systemUptime
        let replies = try await client.importBaselineBatch(scope: scope, client: clientID, submissions: submissions)
        let replied = ProcessInfo.processInfo.systemUptime
        guard replies.count == submissions.count, canCommit(),
              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == rootIdentity else {
            throw KernelError.notReady
        }
        var imported: [(candidate: NamespaceBatchCandidate, baseline: KernelImportedBaseline)] = []
        for (entry, reply) in zip(prepared, replies) {
            let id = entry.candidate.selection.id
            try reply.validate(for: entry.submission)
            guard let receipt = reply.receipt else {
                if selection.count == 1 && entry.submission.require_seal == true && reply.code == "retry" { throw NASServiceError.retry }
                held(id, "nasCommit", reply.code ?? "unverifiedReceipt")
                continue
            }
            let current = LocalInventory.inspect(root: root, relativePath: entry.candidate.expected.fileProviderRelativePath)
            guard Self.sameBaselineLocal(entry.candidate.local, current),
                  try await catalog.item(id: id) == entry.candidate.expected else {
                held(id, "localChanged", "conflict")
                continue
            }
            imported.append((entry.candidate, .init(observation: entry.intent.observation, request: entry.intent.request, receipt: receipt)))
        }
        if !imported.isEmpty {
            guard canCommit() else { throw KernelError.notReady }
            func publishGroup(_ group: [(candidate: NamespaceBatchCandidate, baseline: KernelImportedBaseline)]) async throws -> [(String, String)] {
                try await ledger.importBaselineBatch(group.map(\.baseline), online: online)
                var projections: [(state: KernelCatalogObject, expected: RemoteDriveItem)] = []
                for (candidate, baseline) in group {
                    let state = try await NASKernelObjectAdapter.baselineState(nativeID: candidate.selection.id, expected: candidate.expected, ledger: ledger)
                    guard state.item.eTag == baseline.receipt.object.revision else { throw KernelError.conflict }
                    projections.append((state, candidate.expected))
                }
                guard canCommit() else { throw KernelError.notReady }
                if online {
                    for (candidate, _) in group {
                        let current = LocalInventory.inspect(root: root, relativePath: candidate.expected.fileProviderRelativePath)
                        guard Self.sameBaselineLocal(candidate.local, current) else { throw KernelError.conflict }
                    }
                }
                let rows = try await catalog.installKernelBaselines(projections, permit: permit)
                return try rows.map { row in
                    guard let revision = row.eTag else { throw KernelError.unverifiedReceipt }
                    return (row.id, revision)
                }
            }
            func candidateConflict(_ error: Error) -> Bool {
                if let error = error as? KernelError { return error == .conflict || error == .inFlight }
                if let error = error as? KernelCatalogError { return error == .conflictingProjection || error == .parentChanged }
                return false
            }
            do {
                for (id, revision) in try await publishGroup(imported) { ready(id, revision) }
            } catch where online && candidateConflict(error) {
                // Reuse committed intents/receipts. A single racing file must
                // not prevent the other objects in the page from projecting.
                for entry in imported {
                    guard canCommit() else { throw KernelError.notReady }
                    do {
                        for (id, revision) in try await publishGroup([entry]) { ready(id, revision) }
                    }
                    catch where candidateConflict(error) {
                        held(entry.candidate.selection.id, "localChanged", String(describing: error))
                    }
                }
            }
        }
        if online && selection.first?.takeoverObject != nil {
            let end = ProcessInfo.processInfo.systemUptime
            Self.baselineLog.info("takeover items=\(selection.count) eligibleMs=\(Int((eligible-start)*1000)) finderMs=\(Int(finderTime*1000)) prepareMs=\(Int((sending-eligible)*1000)) nasMs=\(Int((replied-sending)*1000)) publishMs=\(Int((end-replied)*1000))")
        }
        return selection.compactMap { results[$0.id] }
    }

    static func sameBaselineLocal(_ before: LocalInventoryResult, _ after: LocalInventoryResult) -> Bool {
        before.status == after.status && before.rootIdentity == after.rootIdentity && before.identity == after.identity &&
            before.generation == after.generation && before.presence == after.presence
    }

    /// Unresolved legacy work, changed native identity, or changed NAS ancestry
    /// still holds this subtree; no alternate legacy writer is opened.
    func ensureDirectoryBaseline(nativeID: String, root: URL) async throws {
        guard let row = try await catalog.item(id: nativeID), row.isFolder, !row.isDeleted else { throw KernelCatalogError.parentChanged }
        if let version = try await ledger.objectVersion(nativeID), let state = try await catalog.kernelObject(itemID: nativeID),
           state.remoteID == version.record.id, state.item.eTag == version.record.revision, state.item == row { return }
        if namespace != nil { _ = try await prepareNamespaceObject(nativeID: nativeID, root: root); return }
        let imported = try await NASKernelBaselineImporter.importWithAncestors(nativeID: nativeID, root: root, captures: captures,
            clientID: profile.clientID, ledger: ledger, catalog: catalog, transport: client, permit: permit)
        for baseline in imported {
            let id = baseline.request.native_id
            guard let expected = try await catalog.item(id: id), let version = try await ledger.objectVersion(id) else { throw KernelError.notReady }
            if let state = try await catalog.kernelObject(itemID: id), state.remoteID == version.record.id,
               state.item.eTag == version.record.revision, state.item == expected { continue }
            _ = try await NASKernelObjectAdapter.publishBaseline(nativeID: id, expected: expected, ledger: ledger, catalog: catalog, permit: permit)
        }
        guard let version = try await ledger.objectVersion(nativeID), let state = try await catalog.kernelObject(itemID: nativeID),
              state.remoteID == version.record.id, state.item.eTag == version.record.revision else { throw KernelError.notReady }
    }

    func adoptNativeFileBaseline(nativeID: String, baseToken: String, key: String, metadataToken: String?, parentID: String,
                                         name: String, path: String, payload: KernelNativePayload, root: URL) async throws -> KernelNativeChange {
        guard let expected = try await catalog.item(id: nativeID), expected.parentID == parentID,
              expected.name == name, expected.relativePath == path else { throw KernelError.conflict }
        let native = try NASKernelNativeFileBase(expected: expected, token: baseToken, callback: payload)
        try await ensureDirectoryBaseline(nativeID: parentID, root: root)
        let health = try await client.health(scopeID: profile.scope, clientID: profile.clientID, expectedServiceID: profile.serviceID)
        guard health.capabilities.contains("legacy-file-baselines") else { throw KernelError.notReady }
        let baseline = try await NASKernelBaselineImporter.importExisting(nativeID: nativeID, root: root, captures: captures,
            clientID: profile.clientID, ledger: ledger, catalog: catalog, transport: client, permit: permit, nativeVersion: native)
        guard let version = try await ledger.objectVersion(nativeID), version.operationID == nil,
              version.record == baseline.receipt.object else { throw KernelError.conflict }
        let (generation, rootIdentity) = try await observeNativeChange(nativeID: nativeID, parentID: parentID, path: path,
            root: root, expectedBody: payload, original: version)
        guard rootIdentity == baseline.observation.rootIdentity else { throw KernelError.conflict }
        let change = KernelNativeChange(id: UUID().uuidString, key: key, baseToken: baseToken, action: "modify",
            generation: generation, rootIdentity: rootIdentity,
            original: version, parentID: parentID, name: name, relativePath: path, payloadID: payload.id, metadataToken: metadataToken)
        // Persist the original native token and complete intent BEFORE changing
        // the published version. A crash after publication can then resume the
        // old callback without passing a stale-version check or reuploading.
        try await ledger.prepareNativeChange(change)
        _ = try await NASKernelObjectAdapter.publishBaseline(nativeID: nativeID, expected: expected, ledger: ledger, catalog: catalog, permit: permit)
        return change
    }

    func publishStagedNativeBaseline(_ change: KernelNativeChange) async throws {
        let id = change.original.record.native_id
        guard try await catalog.kernelObject(itemID: id) == nil else { return }
        guard let expected = try await catalog.item(id: id), !expected.isFolder,
              let tag = expected.cTag, Data(tag.utf8).base64EncodedString() == change.baseToken,
              try await ledger.objectVersion(id) == change.original else { throw KernelError.conflict }
        _ = try await NASKernelObjectAdapter.publishBaseline(nativeID: id, expected: expected, ledger: ledger, catalog: catalog, permit: permit)
    }

    /// An unchanged filename callback has no content base to reconcile.
    public func confirmUnchangedFileNamespace(_ item: RemoteDriveItem) async throws {
        try await requireCleanupClear(paths: [item.relativePath])
        guard !item.isDeleted, !item.isFolder, !RebuildSourceIdentity.isSystemTrashPath(item.relativePath),
              let version = try await ledger.objectVersion(item.id), !version.record.deleted,
              version.record.native_id == item.id, version.record.observation.path == item.relativePath,
              version.parentID == item.parentID, version.record.revision == item.eTag,
              let state = try await ledger.objectState(item.id), state.currentOperation == version.operationID,
              state.remoteConfirmed, !state.pendingProjection,
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id) == version.record,
              try await ledger.objectVersion(item.id) == version,
              try await ledger.objectState(item.id) == state,
              try await catalog.item(id: item.id) == item else { throw KernelError.notReady }
    }

    public func delivered(_ ready: NASKernelModificationReady) async throws {
        if let content = ready.contentResponse { try await delivered(content) }
        else if let metadata = ready.metadataResponse { try await catalog.recordKernelObjectResponse(metadata, permit: permit) }
    }

    /// The current v2 receipt already covers these captured callback bytes.
    /// Journal only an actual namespace change. Keep the callback capture
    /// intact and leave unrelated Finder fields pending.
    func confirmMatchingCallback(_ payload: KernelNativePayload, original: KernelObjectVersion,
                                         parentID: String, name: String, path: String, root: URL,
                                         generation: String, rootIdentity: String, baseToken: String,
                                         metadataToken: String?) async throws -> NASKernelModificationReady {
        let id = original.record.native_id
        var expected = original.record
        if original.record.observation.path != path {
            let base = try KernelNativeChange.requestKey(nativeID: id, baseToken: baseToken, action: "modify",
                parentID: parentID, name: name, sha256: nil, metadataToken: metadataToken)
            let predecessor = try await ledger.nativeModificationPredecessor(nativeID: id, baseKey: base)
            let key = try KernelNativeChange.requestKey(nativeID: id, baseToken: baseToken, action: "modify",
                parentID: parentID, name: name, sha256: nil, metadataToken: metadataToken, predecessorOperationID: predecessor)
            let change: KernelNativeChange
            if let existing = try await ledger.nativeChange(key: key) {
                guard existing.original == original, existing.payloadID == nil,
                      existing.rootIdentity == rootIdentity, existing.relativePath == path else { throw KernelError.conflict }
                change = existing
            } else {
                change = .init(id: UUID().uuidString, key: key, baseToken: baseToken, action: "modify",
                    generation: generation, rootIdentity: rootIdentity, original: original, parentID: parentID,
                    name: name, relativePath: path, payloadID: nil, metadataToken: metadataToken, predecessorOperationID: predecessor)
                try await ledger.prepareNativeChange(change)
            }
            _ = try await resumeNativeChange(change)
            guard let receipt = try await ledger.objectMutationReceipt(operationID: change.moveID) else { throw KernelError.notReady }
            expected = receipt.object
        }
        guard expected.native_id == id, expected.id == original.record.id, !expected.deleted,
              expected.observation.path == path, expected.observation.usesSHA256Receipt,
              expected.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5),
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: expected.id) == expected,
              let projection = try await catalog.kernelObject(itemID: id), projection.remoteID == expected.id,
              projection.item.eTag == expected.revision, projection.item.relativePath == path,
              let version = try await ledger.objectVersion(id), version.record == expected, version.parentID == parentID,
              try await ledger.canConfirmCurrentBody(version) else { throw KernelError.notReady }
        let local = LocalInventory.inspect(root: root, relativePath: projection.item.fileProviderRelativePath)
        guard local.rootIdentity == rootIdentity, local.generation == generation else { throw KernelError.notReady }
        return .init(item: projection.item, contentResponse: nil, metadataResponse: nil, confirmedCurrentContents: true)
    }

    public func modify(nativeID: String, baseToken: String, matchesCurrentVersion: Bool, parentID: String, name: String,
                       payload: KernelNativePayload?, root: URL, requestedMTimeNS: Int64? = nil, metadataToken: String? = nil,
                       allowsFirstSyncFolderRename: Bool = false, contentOnlyRetry: Bool = false, namespaceOnly: Bool = false) async throws -> NASKernelModificationReady {
        guard payload == nil || requestedMTimeNS == nil else { throw KernelError.invalidInput }
        if let item = try await catalog.item(id: nativeID) { try await requireCleanupClear(paths: [item.relativePath]) }
        if let item = try await catalog.item(id: nativeID), RebuildSourceIdentity.isSystemTrashPath(item.relativePath) {
            throw KernelError.notReady
        }
        if let parent = try await catalog.item(id: parentID) {
            let target = [parent.isRoot ? "" : parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
            try await requireCleanupClear(paths: [target])
            guard !RebuildSourceIdentity.isSystemTrashPath(target) else { throw KernelError.notReady }
        }
        if namespace != nil, try await ledger.objectVersion(nativeID) == nil {
            guard matchesCurrentVersion else {
                Self.namespaceLog.notice("modify base version differs id=\(nativeID, privacy: .public)")
                throw KernelError.conflict
            }
            _ = try await prepareNamespaceObject(nativeID: nativeID, root: root)
        }
        if namespace != nil { try await ensureDirectoryBaseline(nativeID: parentID, root: root) }
        if let payload {
            guard payload.origin == .nativeCallback, try await ledger.nativePayload(payload.id) == payload else { throw KernelError.invalidInput }
            if let date = try await ledger.pendingFileDate(nativeID: nativeID) {
                // The existing dispatcher owns this intent. Wait only on its
                // exact journal key before reading the successor's base.
                for delay in [100, 250, 500, 1000, 2000, 4000] {
                    if try await ledger.nativeChange(key: date.key, unfinishedOnly: true) == nil { break }
                    try await Task.sleep(for: .milliseconds(delay))
                }
                guard try await ledger.nativeChange(key: date.key, unfinishedOnly: true) == nil else { throw KernelError.busy }
            }
        }
        guard !name.isEmpty, !name.contains("/"), name != ".", name != "..",
              let parent = try await catalog.item(id: parentID), !parent.isDeleted, parent.isFolder else { throw KernelCatalogError.parentChanged }
        let path = [parent.isRoot ? "" : parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        let baseKey = try KernelNativeChange.requestKey(nativeID: nativeID, baseToken: baseToken, action: "modify", parentID: parentID, name: name, sha256: payload?.sha256, requestedMTimeNS: requestedMTimeNS, metadataToken: metadataToken)
        let predecessor = try await ledger.nativeModificationPredecessor(nativeID: nativeID, baseKey: baseKey)
        var key = try KernelNativeChange.requestKey(nativeID: nativeID, baseToken: baseToken, action: "modify", parentID: parentID, name: name, sha256: payload?.sha256, requestedMTimeNS: requestedMTimeNS, metadataToken: metadataToken, predecessorOperationID: predecessor)
        var previous = try await ledger.nativeChange(key: key)
        // Preserve already-journaled requests from before metadata-scoped keys.
        // Completed historical intents must not capture a new A -> B -> A move.
        if previous == nil, metadataToken != nil {
            let legacyKey = try KernelNativeChange.requestKey(nativeID: nativeID, baseToken: baseToken, action: "modify", parentID: parentID, name: name, sha256: payload?.sha256, requestedMTimeNS: requestedMTimeNS)
            if let pending = try await ledger.nativeChange(key: legacyKey, unfinishedOnly: true) {
                key = legacyKey; previous = pending
            }
        }
        if previous == nil, predecessor == nil, matchesCurrentVersion, let payload,
           try await catalog.kernelObject(itemID: nativeID) == nil {
            previous = try await adoptNativeFileBaseline(nativeID: nativeID, baseToken: baseToken, key: key, metadataToken: metadataToken,
                parentID: parentID, name: name, path: path, payload: payload, root: root)
        }
        if let previous { try await publishStagedNativeBaseline(previous) }
        let original: KernelObjectVersion
        if let previous { original = previous.original }
        else {
            let matchesBase = matchesCurrentVersion ? true : try await matchesNamespaceBase(nativeID: nativeID, token: baseToken)
            let matchesContinuation = matchesBase ? false : try await ledger.permitsNativeModificationContinuation(nativeID: nativeID, baseToken: baseToken)
            guard let version = try await ledger.objectVersion(nativeID), !version.record.deleted,
                  let state = try await catalog.kernelObject(itemID: nativeID), state.item.eTag == version.record.revision else { throw KernelError.conflict }
            if !matchesBase && !matchesContinuation {
                guard allowsFirstSyncFolderRename, payload == nil, requestedMTimeNS == nil,
                      version.parentID == parentID, version.record.observation.path != path else { throw KernelError.conflict }
                try await verifyFirstSyncFolderRename(version, state: state)
            }
            original = version
        }
        // Legacy MD5 projections still couple a metadata delivery to native byte
        // confirmation. Keep their original verification and response contract.
        let namespaceReceipt = original.record.observation.usesSHA256Receipt
        let (generation, rootIdentity) = try await observeNativeChange(nativeID: nativeID, parentID: parentID, path: path, root: root,
            expectedBody: payload, original: original,
            namespaceOnly: namespaceOnly && namespaceReceipt && (previous.map { $0.generation.hasPrefix("namespace:") } ?? matchesCurrentVersion)
                && payload == nil && (requestedMTimeNS != nil || original.record.observation.path != path))
        if let payload, payload.requestID == nativeID, requestedMTimeNS == nil,
           let current = try await ledger.objectVersion(nativeID), current.record.observation.usesSHA256Receipt,
           current.record.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5),
           (previous == nil && current == original) || (previous != nil && current.record.observation.path == path),
           try await ledger.nativeChange(key: key, unfinishedOnly: true) == nil {
            guard try await ledger.canConfirmCurrentBody(current) else { throw KernelError.notReady }
            return try await confirmMatchingCallback(payload, original: current, parentID: parentID, name: name,
                path: path, root: root, generation: generation, rootIdentity: rootIdentity, baseToken: baseToken,
                metadataToken: metadataToken)
        }
        let change: KernelNativeChange
        if let previous {
            if contentOnlyRetry, previous.generation != generation, previous.rootIdentity == rootIdentity,
               Self.onlyFileTimesChanged(previous.generation, generation),
               previous.relativePath == path, previous.parentID == parentID,
               let payload, payload.requestID == nativeID, requestedMTimeNS == nil,
               let version = try await ledger.objectVersion(nativeID), version.operationID == previous.contentID,
               !version.record.deleted, version.record.native_id == nativeID, version.parentID == parentID,
               version.record.observation.path == path, version.record.observation.kind == "file",
               version.record.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5),
               try await ledger.nativeChange(key: previous.key, unfinishedOnly: true) == nil,
               let head = try await ledger.objectState(nativeID), head.currentOperation == previous.contentID,
               head.remoteConfirmed, !head.pendingProjection,
               let projection = try await catalog.kernelObject(itemID: nativeID),
               projection.operationID == previous.contentID, projection.remoteID == version.record.id,
               projection.item.eTag == version.record.revision,
               try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id) == version.record {
                // Finder requested the already committed bytes. Its date stays pending.
                // Never attach a new filesystem generation to the older operation.
                let local = LocalInventory.inspect(root: root, relativePath: projection.item.fileProviderRelativePath)
                guard local.generation == generation, local.rootIdentity == rootIdentity,
                      try await ledger.objectState(nativeID) == head,
                      try await ledger.objectVersion(nativeID) == version,
                      try await catalog.kernelObject(itemID: nativeID) == projection else { throw KernelError.conflict }
                return .init(item: projection.item, contentResponse: nil, metadataResponse: projection, confirmedCurrentContents: true)
            }
            guard previous.generation == generation, previous.rootIdentity == rootIdentity, previous.relativePath == path else { throw KernelError.conflict }
            change = previous
        } else {
            change = .init(id: UUID().uuidString, key: key, baseToken: baseToken, action: "modify", generation: generation, rootIdentity: rootIdentity,
                original: original, parentID: parentID, name: name, relativePath: path, payloadID: payload?.id, requestedMTimeNS: requestedMTimeNS, metadataToken: metadataToken, predecessorOperationID: predecessor)
            try await ledger.prepareNativeChange(change)
        }
        let item = try await resumeNativeChange(change)
        // A metadata-only callback has no local bytes to acknowledge. Finder
        // may already have moved or edited the file while the NAS was committing.
        if namespaceOnly, namespaceReceipt, payload == nil, let target = requestedMTimeNS,
           let head = try await ledger.objectVersion(nativeID), head.operationID == change.timestampID,
           head.record.native_id == nativeID, head.record.id == original.record.id, !head.record.deleted,
           head.record.revision == item.eTag, head.record.observation.path == path,
           head.record.observation.mtime_ns == target {
            return .init(item: item, contentResponse: nil, metadataResponse: nil)
        }
        let final = try await NASNativeIdentityInventory.inspect(root: root, paths: [item.fileProviderRelativePath], domainID: ledger.domainID)[0]
        try KernelNativeIdentityCheck.requireMatch(status: final.status, actual: final.nativeID,
            expected: nativeID, mismatch: KernelError.conflict)
        guard final.local.rootIdentity == rootIdentity,
              KernelNativeIdentityCheck.modificationGeneration(final.local, namespaceOnly: generation.hasPrefix("namespace:")) == generation else { throw KernelError.conflict }
        if change.payloadID != nil {
            guard let payload else { throw KernelError.notReady }
            try await ledger.attachNativeChangeCallback(change, payloadID: payload.id, observedGeneration: generation)
            let response = try await ledger.prepareNativeResponse(payloadID: payload.id, objectID: nativeID, observedGeneration: generation)
            return .init(item: item, contentResponse: .init(item: item, response: response), metadataResponse: nil)
        }
        let metadata = !generation.hasPrefix("namespace:") && !item.isFolder && (original.record.observation.path != path || requestedMTimeNS != nil) ? try await catalog.kernelObject(itemID: nativeID) : nil
        return .init(item: item, contentResponse: nil, metadataResponse: metadata)
    }

    static func onlyFileTimesChanged(_ old: String, _ new: String) -> Bool {
        let keys = ["dev=", "ino=", "birth=", "size=", "mtime=", "ctime="]
        let lhs = old.split(separator: ";"), rhs = new.split(separator: ";")
        guard old != new, lhs.count == keys.count, rhs.count == keys.count else { return false }
        for index in keys.indices {
            let key = keys[index]
            guard lhs[index].hasPrefix(key), rhs[index].hasPrefix(key),
                  lhs[index].count > key.count, rhs[index].count > key.count else { return false }
        }
        return lhs.prefix(4) == rhs.prefix(4)
    }

    /// A rename can arrive while Finder still has its before-first-sync
    /// sentinel for a just-created folder. The create receipt supplies its
    /// exact remote revision, which the normal move transaction must still CAS.
    func verifyFirstSyncFolderRename(_ version: KernelObjectVersion, state: KernelCatalogObject) async throws {
        let record = version.record
        guard record.observation.kind == "directory", let id = version.operationID, state.operationID == id,
              state.remoteID == record.id, state.item.relativePath == record.observation.path,
              let creation = try await ledger.operation(id), creation.action == .createDirectory,
              creation.objectID == record.native_id,
              let head = try await ledger.objectState(record.native_id),
              head.currentOperation == id, head.remoteConfirmed, !head.pendingProjection,
              let request = try await ledger.boundObjectMutation(operationID: id), request.action == "create-directory",
              let receipt = try await ledger.objectMutationReceipt(operationID: id), receipt.object == record else {
            throw KernelError.conflict
        }
        try receipt.validate(for: request)
        let remote = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: record.id)
        try remote.validateReference(scope: profile.scope, client: profile.clientID, objectID: record.id)
        guard remote == record else { throw KernelError.conflict }
        Self.namespaceLog.notice("first-sync folder rename verified by creation receipt id=\(record.native_id, privacy: .public)")
    }

    /// A later Finder delete may arrive after maintenance or an earlier reply
    /// already removed the catalog row. A committed tombstone is the result;
    /// path absence alone is never sufficient to acknowledge the request.
    public func committedDeletion(nativeID: String) async throws -> RemoteDriveItem? {
        guard let version = try await ledger.objectVersion(nativeID), version.record.deleted else { return nil }
        try await requireCleanupClear(paths: [version.record.observation.path])
        guard let operationID = version.operationID,
              let operation = try await ledger.operation(operationID), operation.action == .deleteRemote,
              let request = try await ledger.boundObjectMutation(operationID: operationID), request.action == "delete",
              let receipt = try await ledger.objectMutationReceipt(operationID: operationID), receipt.object.deleted else { throw KernelError.unverifiedReceipt }
        try receipt.validate(for: request)
        let head = try await ledger.objectState(operation.objectID)
        guard let head, head.currentOperation == operationID, head.remoteConfirmed, !head.pendingProjection else {
            NSLog("BinDrive deletion reply waiting head=%@ expected=%@ committed=%d projectionPending=%d", head?.currentOperation ?? "nil", operationID,
                head?.remoteConfirmed == true, head?.pendingProjection == true)
            throw KernelError.notReady
        }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        guard let state = try await catalog.kernelObject(itemID: nativeID), state.owner == owner,
              state.operationID == operationID, state.item.isDeleted, !state.item.isRoot,
              state.remoteID == version.record.id, state.item.eTag == version.record.revision,
              state.item.relativePath == version.record.observation.path,
              try await catalog.item(id: nativeID) == nil else { throw KernelError.notReady }
        return state.item
    }

    /// Reimport may still be delivering a callback for an item the user has
    /// since deleted. Only a matching committed tombstone plus actual local
    /// absence can finish that stale import. Any staged bytes are retained and
    /// must match the deleted version; a newer edit remains held for recovery.
    func finishDeletedReimport(contents: URL?, requestID: String, nativeID: String, path: String, isFolder: Bool, root: URL) async throws -> Bool {
        guard LocalInventory.inspect(root: root, relativePath: path).status == "absent",
              let deleted = try await committedDeletion(nativeID: nativeID), deleted.relativePath == path,
              deleted.isFolder == isFolder else { return false }
        if let contents {
            guard !isFolder, let version = try await ledger.objectVersion(nativeID) else { throw KernelError.conflict }
            let payload = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: "deleted-import:" + requestID,
                root: root, storage: captures, ledger: ledger, permit: permit)
            guard version.record.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5) else { throw KernelError.conflict }
        }
        let after = LocalInventory.inspect(root: root, relativePath: path)
        guard after.status == "absent" else {
            NSLog("BinDrive deleted import changed during capture status=%@", after.status)
            throw KernelError.notReady
        }
        return true
    }

    /// A deletion rejected by Finder may restore the remote version. Keep a durable
    /// copy of differing resident bytes first, reusable across callbacks and restarts.
    static func protectRejectedDeletionBody(itemID: String, root: URL, path: String, rootID: String,
                                           generation: String, observation: NASObjectObservation,
                                           storage: URL, ledger: SyncKernelStore) async throws {
        let scope = await ledger.scopeID
        let digest = try await LocalFileWork.run {
            try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: path,
                rootIdentity: rootID, expectedGeneration: generation, storage: storage)
        }
        if digest == observation.sha256 { return }
        let identity = [scope, rootID, itemID, generation, digest].joined(separator: "\0")
        let id = "reject-delete-" + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        if let prior = try await ledger.nativePayload(id) {
            let intent = LocalUploadIntent(scopeID: scope, relativePath: path, sourceGeneration: generation,
                byteCount: prior.byteCount, snapshotName: prior.captureID, expectedMD5: prior.md5)
            let saved = try await LocalFileWork.run { try LocalUploadSnapshotter.serviceSHA256(captures: storage, intent: intent) }
            guard prior.origin == .localObservation, prior.requestID == itemID, prior.sha256 == digest,
                  saved == digest else { throw KernelError.conflict }
            return
        }
        let body = try await LocalFileWork.run {
            try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: path, storage: storage, expectedRootIdentity: rootID)
        }
        guard body.sourceGeneration == generation else { throw KernelError.conflict }
        let saved = try await NASKernelNativeAdapter.retain(body, requestID: itemID, origin: .localObservation,
            payloadID: id, storage: storage, ledger: ledger)
        guard saved.sha256 == digest else { throw KernelError.conflict }
    }

    /// Return the system's rejected-deletion response only for a verified live NAS head.
    public func shouldRejectSupersededDeletion(_ item: RemoteDriveItem, root: URL,
                                                baseToken: String, matchesCurrentVersion: Bool) async throws -> Bool {
        guard !item.isRoot, !item.isDeleted, !RebuildSourceIdentity.isSystemTrashPath(item.relativePath) else { return false }
        try await requireCleanupClear(paths: [item.relativePath])
        let path = item.fileProviderRelativePath
        let occupant = LocalInventory.inspect(root: root, relativePath: path)
        guard let rootID = occupant.rootIdentity else { return false }
        var occupantOwner: String?
        var retiredBinding = false
        if occupant.status == "absent" {
            guard !item.isFolder, !matchesCurrentVersion,
                  try await !matchesNamespaceBase(nativeID: item.id, token: baseToken) else { return false }
        } else {
            guard occupant.status == "present", occupant.kind == (item.isFolder ? .directory : .file),
                  occupant.presence == .materialized, let identity = occupant.identity else { return false }
            occupantOwner = try await ledger.nativeIdentityOwner(rootIdentity: rootID, localIdentity: identity)
            if let owner = occupantOwner, owner != item.id {
                guard !item.isFolder, try await ledger.objectVersion(owner)?.record.deleted == true else { return false }
                retiredBinding = true
            }
        }
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID) == rootID else { return false }
        let bindings = try await ledger.nativeIdentityBindings(rootIdentity: rootID, nativeID: item.id)
        // A live file can temporarily report a zero birth time. This weaker
        // match may only veto deletion after protecting the resident bytes.
        let protectResident = !item.isFolder && occupant.identity.map { current in
            retiredBinding || occupantOwner == item.id || bindings.contains {
                RebuildSourceIdentity.permitsZeroBirthParentRecheck(frozen: $0.localIdentity, current: current)
            }
        } == true
        guard protectResident || (!bindings.isEmpty && bindings.allSatisfy({
            LocalInventory.confirmsMissingInode(root: root, expectedRootIdentity: rootID, localIdentity: $0.localIdentity)
        })),
              let state = try await ledger.objectState(item.id), state.remoteConfirmed, !state.pendingProjection,
              let version = try await ledger.objectVersion(item.id), version.operationID == state.currentOperation,
              !version.record.deleted, version.record.native_id == item.id,
              version.record.revision == item.eTag, version.record.observation.path == item.relativePath,
              let parent = item.parentID else { return false }
        let key = try KernelNativeChange.requestKey(nativeID: item.id, baseToken: baseToken, action: "delete",
            parentID: parent, name: item.name, sha256: nil)
        guard try await ledger.nativeChange(key: key) == nil else { return false }
        let live = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id)
        try live.validateReference(scope: profile.scope, client: profile.clientID, objectID: version.record.id)
        guard !live.deleted, live.native_id == item.id, live.parent == version.record.parent,
              live == version.record || (item.isFolder && live.observation.isSameDirectoryIgnoringTimes(as: version.record.observation)),
              try await ledger.objectState(item.id) == state, try await catalog.item(id: item.id) == item,
              try await ledger.nativeChange(key: key) == nil else { return false }
        if protectResident {
            guard let generation = occupant.generation else { return false }
            try await Self.protectRejectedDeletionBody(itemID: item.id, root: root, path: path, rootID: rootID,
                generation: generation, observation: live.observation, storage: captures, ledger: ledger)
            guard try await ledger.objectState(item.id) == state, try await catalog.item(id: item.id) == item,
                  try await ledger.nativeChange(key: key) == nil else { return false }
        }
        if let identity = occupant.identity,
           try await ledger.nativeIdentityOwner(rootIdentity: rootID, localIdentity: identity) != occupantOwner { return false }
        let after = LocalInventory.inspect(root: root, relativePath: path)
        return after.status == occupant.status && after.identity == occupant.identity
            && after.rootIdentity == rootID && after.generation == occupant.generation
    }

    func verifyDeletionSources(root: URL, expectedRootIdentity: String, originalPath: String,
                                       kind: ObjectKind, nativeID: String, verifiedTrashIdentity: String?) async throws {
        let bindings = try await ledger.nativeIdentityBindings(rootIdentity: expectedRootIdentity, nativeID: nativeID)
        var confirmed: [String: String] = [:]
        if kind == .file, LocalInventory.inspect(root: root, relativePath: originalPath).status == "absent" {
            for b in bindings {
                guard let raw = b.localIdentity.split(separator: ";").first(where: { $0.hasPrefix("ino=") }),
                      let inode = UInt64(raw.dropFirst(4)),
                      let url = LocalInventory.itemURL(root: root, expectedRootIdentity: expectedRootIdentity, inode: inode, kind: .file) else { continue }
                let path = String(url.path.dropFirst(root.standardizedFileURL.path.count + 1))
                guard path != originalPath, !RebuildSourceIdentity.isSystemTrashPath(path), confirmed[path] == nil else { continue }
                let local = LocalInventory.inspect(root: root, relativePath: path)
                guard local.presence == .materialized, let generation = local.generation, let size = local.size else { continue }
                let alias = try SyncKernelStore.successorAlias(prior: nativeID, root: expectedRootIdentity, path: path, generation: generation)
                let creation = try await ledger.successorCreation(alias: alias)
                let candidate: RemoteDriveItem?
                if let creation {
                    guard let head = try await ledger.objectState(creation.objectID), head.remoteConfirmed, !head.pendingProjection else { throw KernelError.notReady }
                    candidate = try await catalog.item(id: creation.objectID)
                } else {
                    candidate = try await catalog.item(relativePath: path)
                }
                guard let candidate else {
                    // Waiting can never authorize deletion. No body read is needed.
                    if creation != nil { throw KernelError.notReady }
                    if try await ledger.hasRejectedDeletionBody(objectID: nativeID, size: size) { throw KernelError.notReady }
                    continue
                }
                guard candidate.id != nativeID,
                      !candidate.isFolder, !candidate.isDeleted,
                      let version = try await ledger.objectVersion(candidate.id), !version.record.deleted,
                      version.record.revision == candidate.eTag, version.record.observation.path == path else { continue }
                let native = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: ledger.domainID)[0]
                guard native.status == "nativeIdentityObserved", native.nativeID == candidate.id,
                      native.local.rootIdentity == expectedRootIdentity, native.local.presence == .materialized,
                      native.local.generation == generation,
                      native.local.size == version.record.observation.size else { continue }
                if creation?.contentSHA256 != version.record.observation.sha256 {
                    let storage = captures
                    let digest = try await LocalFileWork.run {
                        try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: path, rootIdentity: expectedRootIdentity,
                            expectedGeneration: generation, storage: storage)
                    }
                    guard digest == version.record.observation.sha256 else { continue }
                }
                guard try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id) == version.record,
                      LocalInventory.inspect(root: root, relativePath: path).generation == generation else { continue }
                // Remember the confirmed successor only for this invocation. Its
                // generation is checked again by the final synchronous path walk.
                Self.namespaceLog.notice("delete verified independent successor id=\(nativeID, privacy: .public) successor=\(candidate.id, privacy: .public)")
                confirmed[path] = generation
            }
        }
        try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: expectedRootIdentity,
            originalPath: originalPath, kind: kind, bindings: bindings, verifiedTrashIdentity: verifiedTrashIdentity,
            confirmedSuccessors: confirmed)
    }

    public func delete(nativeID: String, baseToken: String, matchesCurrentVersion: Bool, recursive: Bool, root: URL, systemTrashPath: String? = nil) async throws -> RemoteDriveItem {
        if let item = try await catalog.item(id: nativeID) { try await requireCleanupClear(paths: [item.relativePath]) }
        if let item = try await catalog.item(id: nativeID), RebuildSourceIdentity.isSystemTrashPath(item.relativePath) {
            throw KernelError.notReady
        }
        if let committed = try await committedDeletion(nativeID: nativeID) {
            guard !RebuildSourceIdentity.isSystemTrashPath(committed.relativePath) else { throw KernelError.notReady }
            return committed
        }
        if namespace != nil, try await ledger.objectVersion(nativeID) == nil {
            guard matchesCurrentVersion else {
                Self.namespaceLog.notice("delete base version differs id=\(nativeID, privacy: .public)")
                throw KernelError.conflict
            }
            _ = try await prepareNamespaceObject(nativeID: nativeID, root: root)
        }
        guard let state = try await catalog.kernelObject(itemID: nativeID), !state.item.isRoot,
              let parentID = state.item.parentID else { throw KernelError.notReady }
        let key = try KernelNativeChange.requestKey(nativeID: nativeID, baseToken: baseToken, action: "delete", parentID: parentID, name: state.item.name, sha256: nil)
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID)
        // A stale system deletion can refer to an object which is still in the
        // active root under another path. A matching physical identity is a
        // reason to hold, never proof that this is a safe move or deletion.
        let kind: ObjectKind = state.item.isFolder ? .directory : .file
        var verifiedTrashIdentity: String?
        if let systemTrashPath {
            let parts = systemTrashPath.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == ".Trash", !parts[1].isEmpty,
                  parts[1] != ".", parts[1] != ".." else { throw KernelError.invalidInput }
            let trash = try await NASNativeIdentityInventory.inspect(root: root, paths: [systemTrashPath], domainID: ledger.domainID)[0]
            guard trash.status == "nativeIdentityObserved", trash.nativeID == nativeID,
                  trash.local.rootIdentity == rootIdentity, trash.local.kind == kind,
                  let identity = trash.local.identity else {
                Self.namespaceLog.notice("delete trash identity not verified id=\(nativeID, privacy: .public) status=\(trash.status, privacy: .public)")
                throw KernelError.conflict
            }
            verifiedTrashIdentity = identity
        }
        try await verifyDeletionSources(root: root, expectedRootIdentity: rootIdentity, originalPath: state.item.fileProviderRelativePath, kind: kind,
            nativeID: nativeID,
            verifiedTrashIdentity: verifiedTrashIdentity)
        let change: KernelNativeChange
        if let previous = try await ledger.nativeChange(key: key) {
            guard previous.rootIdentity == rootIdentity else { throw KernelError.conflict }; change = previous
        } else {
            let matchesBase = matchesCurrentVersion ? true : try await matchesNamespaceBase(nativeID: nativeID, token: baseToken)
            guard matchesBase, let version = try await ledger.objectVersion(nativeID), !version.record.deleted,
                  version.record.revision == state.item.eTag else { throw KernelError.conflict }
            if state.item.isFolder, !recursive {
                guard try await catalog.children(parentID: nativeID, offset: 0, limit: 1).isEmpty,
                      try await ledger.objectDescendants(nativeID).isEmpty else { throw KernelError.conflict }
            }
            change = .init(id: UUID().uuidString, key: key, baseToken: baseToken, action: "delete", generation: "delete:" + key,
                rootIdentity: rootIdentity, original: version, parentID: parentID, name: state.item.name, relativePath: state.item.relativePath, payloadID: nil)
            if namespace != nil, recursive, state.item.isFolder {
                let versions = try await ledger.objectDescendants(nativeID)
                let revisions = Dictionary(uniqueKeysWithValues: versions.map { ($0.record.native_id, $0.record.revision) })
                let missing = try await catalog.kernelDeletionBaselineCandidates(itemID: nativeID, revisions: revisions)
                for id in missing {
                    try Task.checkCancellation()
                    _ = try await prepareNamespaceObject(nativeID: id, root: root)
                }
            }
            try await ledger.prepareNativeChange(change)
        }
        return try await resumeNativeChange(change)
    }
}
