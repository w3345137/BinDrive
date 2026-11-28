import Foundation
import CryptoKit
import BinDriveCore
import Darwin

/// Keep the capability returned by getUserVisibleURL alive across all joined
/// filesystem work. A URL cached in memory does not by itself open its scope.
public final class NASLocalRootAccess: @unchecked Sendable {
    private let url: URL
    private let acquired: Bool
    public init(_ url: URL) { self.url = url; acquired = url.startAccessingSecurityScopedResource() }
    deinit { if acquired { url.stopAccessingSecurityScopedResource() } }
}

public protocol NASNewFileBackend: Sendable {
    var newFileScopeID: String { get async }
    func itemAtExactPath(relativePath: String) async throws -> RemoteDriveItem?
    func serverMD5(item: RemoteDriveItem) async throws -> String
    func uploadNewFile(in parent: RemoteDriveItem?, name: String, contents: URL,
                       progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> RemoteDriveItem
    func createNewDirectory(in parent: RemoteDriveItem?, name: String) async throws -> RemoteDriveItem
    func moveDirectory(_ item: RemoteDriveItem, to parent: RemoteDriveItem?, name: String,
                       store: MetadataStore, rootID: String) async throws -> RemoteDriveItem
    /// Creates any missing ancestors on the NAS for `relativePath` and returns
    /// the target directory. Used when a local file or directory has no parent
    /// on the NAS yet; it never overwrites an existing directory.
    func ensureDirectoryPath(relativePath: String) async throws -> RemoteDriveItem
    /// Names already present in `parent`. One listing replaces one existence
    /// lookup per file when a directory receives a burst of small files.
    func childNames(in parent: RemoteDriveItem) async throws -> Set<String>
    func replaceFileGeneration(of item: RemoteDriveItem, with contents: URL, store: MetadataStore,
                               progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> RemoteDriveItem
}

extension NASNewFileBackend {
    public func createNewDirectory(in parent: RemoteDriveItem?, name: String) async throws -> RemoteDriveItem {
        throw CocoaError(.featureUnsupported)
    }
    public func moveDirectory(_ item: RemoteDriveItem, to parent: RemoteDriveItem?, name: String,
                              store: MetadataStore, rootID: String) async throws -> RemoteDriveItem {
        throw CocoaError(.featureUnsupported)
    }
    public func ensureDirectoryPath(relativePath: String) async throws -> RemoteDriveItem {
        throw CocoaError(.featureUnsupported)
    }
    public func childNames(in parent: RemoteDriveItem) async throws -> Set<String> {
        throw CocoaError(.featureUnsupported)
    }
    public func replaceFileGeneration(of item: RemoteDriveItem, with contents: URL, store: MetadataStore,
                                      progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> RemoteDriveItem {
        throw CocoaError(.featureUnsupported)
    }
}

public struct NASFileGenerationContext: Sendable {
    public let root: URL
    public let rootIdentity: String
    public let relativePath: String
    public let sourceGeneration: String
    public let localIdentity: String
    public init(root: URL, rootIdentity: String, relativePath: String, sourceGeneration: String) throws {
        let fields = sourceGeneration.split(separator: ";", omittingEmptySubsequences: false)
        guard fields.count == 6, fields[0].hasPrefix("dev="), fields[1].hasPrefix("ino="),
              fields[2].hasPrefix("birth="), fields[3].hasPrefix("size="),
              fields[4].hasPrefix("mtime="), fields[5].hasPrefix("ctime="), !rootIdentity.isEmpty else {
            throw NASNewFileCommitError.localIdentityChanged
        }
        self.root = root; self.rootIdentity = rootIdentity; self.relativePath = relativePath
        self.sourceGeneration = sourceGeneration; self.localIdentity = fields.prefix(3).joined(separator: ";")
    }
}

public struct VerifiedNASFileCommit: Sendable {
    public enum Origin: Sendable { case uploaded, reused, reconciledAfterWriteError, advancedGeneration }
    public let item: RemoteDriveItem
    public let md5: String
    public let origin: Origin
}

public struct NASFileCommitPublication: Sendable {
    public let transferID: String?
    public let pendingUploadID: String?
    public let creationRequestID: String?
    public init(transferID: String? = nil, pendingUploadID: String? = nil, creationRequestID: String? = nil) {
        self.transferID = transferID; self.pendingUploadID = pendingUploadID; self.creationRequestID = creationRequestID
    }
}

/// Only the native modify callback can supply this authority. A path-based
/// create replay cannot authorize editing a previously unrelated incumbent.
public struct NASNativeModificationAuthorization: Sendable {
    public let item: RemoteDriveItem
    public let baseVersionMatches: Bool
    public let requestID: String
    public init(item: RemoteDriveItem, baseVersionMatches: Bool, requestID: String) {
        self.item = item; self.baseVersionMatches = baseVersionMatches; self.requestID = requestID
    }
}

public enum NASNewFileCommitError: LocalizedError, Equatable {
    case capturedBodyChanged, remoteChangedDuringVerification, invalidRemoteMetadata
    case localIdentityChanged, pendingOtherGeneration, ownershipUncertain, identityClaimedElsewhere
    public var errorDescription: String? {
        switch self {
        case .capturedBodyChanged: "已保护的上传正文发生变化，未上传"
        case .remoteChangedDuringVerification: "远端在内容核对期间变化，已保留本地正文"
        case .invalidRemoteMetadata: "远端结果缺少可验证的版本信息"
        case .localIdentityChanged: "本地文件或同步根身份已变化，等待核对"
        case .pendingOtherGeneration: "同一文件的前一代提交尚待确认，其他文件继续传输"
        case .ownershipUncertain: "无法证明已有远端文件属于此本地创建，已保留双方内容"
        case .identityClaimedElsewhere: "同一本地文件身份已有其他路径记录；可能是移动、硬链接或重复项，已保留内容等待核对"
        }
    }
}

/// Shared by the local engine and File Provider. Its lease covers the exact
/// target, presence check, network write and commit verification across both
/// processes. No code path authorizes overwrite or blindly repeats a write.
public enum NASNewFileCommitter {
    public static func creationLeaseKey(scopeID: String, relativePath: String) -> String {
        "namespace-create:" + SHA256.hash(data: Data((scopeID + "\0" + relativePath.precomposedStringWithCanonicalMapping.lowercased()).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Settle only a positively acknowledged creation that is still exactly
    /// present on the NAS. This performs no upload or replacement; an absent,
    /// changed, or unverified item remains pending for explicit reconciliation.
    public static func settleAcknowledgedCreation(
        backend: any NASNewFileBackend, store: MetadataStore, parent: RemoteDriveItem?,
        scopeID: String, relativePath: String, rootIdentity: String, localIdentity: String
    ) async throws -> Bool {
        guard await backend.newFileScopeID == scopeID else { throw LocalUploadExecutionIssue.scopeChanged }
        let key = creationLeaseKey(scopeID: scopeID, relativePath: relativePath)
        return try await store.withOperationLease(itemID: key) {
            guard var record = try await store.fileGenerationRecord(scopeID: scopeID, relativePath: relativePath),
                  record.rootIdentity == rootIdentity, record.localIdentity == localIdentity,
                  record.baseline == nil, let pending = record.pending,
                  let acknowledged = pending.positiveCreateResponse,
                  let current = try await backend.itemAtExactPath(relativePath: relativePath),
                  sameVersion(current, acknowledged) else { return false }
            guard let rootID = try await store.rootID(),
                  acknowledged.parentID == (parent?.id ?? rootID) else { return false }
            let verified = try await verify(current, path: relativePath, size: acknowledged.size,
                hash: pending.md5, backend: backend, origin: .reconciledAfterWriteError)
            let receipt = NASFileGenerationReceipt(sourceGeneration: pending.sourceGeneration,
                md5: pending.md5, remote: verified.item, mayAdvance: true)
            _ = try await publishGeneration(record: &record, receipt: receipt, parent: parent,
                store: store, publication: nil)
            return true
        }
    }
    public static func commit(backend: any NASNewFileBackend, store: MetadataStore,
                              parent: RemoteDriveItem?, name: String, contents: URL,
                              expectedMD5: String? = nil,
                              context: NASFileGenerationContext? = nil,
                              publication: NASFileCommitPublication? = nil,
                              preparePublication: (@Sendable () async throws -> NASFileCommitPublication)? = nil,
                              nativeModification: NASNativeModificationAuthorization? = nil,
                              allowEquivalentReadOnlyReconciliation: Bool = false,
                              allowUnacknowledgedNativeReconciliation: Bool = false,
                              requiresOwnedExisting: Bool = false,
                              knownAbsent: Bool = false,
                              didCommit: (@Sendable (VerifiedNASFileCommit) async throws -> Void)? = nil,
                              progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> VerifiedNASFileCommit {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0"),
              SynologyNASService.fileStationSafeName(name) == name,
              parent == nil || parent?.isFolder == true else { throw SynologyNASError.invalidPath(name) }
        try Task.checkCancellation()
        let hash = try await LocalFileWork.run { try SynologyNASService.fileMD5(contents) }
        if let expectedMD5, expectedMD5 != hash { throw NASNewFileCommitError.capturedBodyChanged }
        let size = Int64(try contents.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1)
        guard size >= 0 else { throw NASNewFileCommitError.capturedBodyChanged }
        let path = [parent?.relativePath ?? "", name].filter { !$0.isEmpty }.joined(separator: "/")
        let scope = await backend.newFileScopeID
        let key = creationLeaseKey(scopeID: scope, relativePath: path)
        return try await store.withOperationLease(itemID: key) {
            try Task.checkCancellation()
            if let context {
                guard context.relativePath == path else { throw NASNewFileCommitError.localIdentityChanged }
                if let prior = try await store.fileGenerationRecord(scopeID: scope, relativePath: path),
                   let waiting = prior.pending,
                   waiting.sourceGeneration != context.sourceGeneration || waiting.md5 != hash {
                    guard allowEquivalentReadOnlyReconciliation, nativeModification == nil,
                          prior.baseline == nil,
                          waiting.base == nil, waiting.md5 == hash,
                          let rootID = try await store.rootID(),
                          let remote = try await backend.itemAtExactPath(relativePath: path) else {
                        throw NASNewFileCommitError.pendingOtherGeneration
                    }
                    if let acknowledged = waiting.positiveCreateResponse {
                        guard acknowledged.parentID == (parent?.id ?? rootID), sameVersion(remote, acknowledged) else {
                            throw NASNewFileCommitError.pendingOtherGeneration
                        }
                    } else {
                        // Equal content can satisfy an actual native create,
                        // but it does not prove our earlier write succeeded or
                        // authorize any future overwrite. Never use this path
                        // for the background executor or for an absent item.
                        guard allowUnacknowledgedNativeReconciliation else { throw NASNewFileCommitError.pendingOtherGeneration }
                        if let parent {
                            guard let liveParent = try await backend.itemAtExactPath(relativePath: parent.relativePath),
                                  liveParent.isFolder, liveParent.relativePath == parent.relativePath,
                                  try await store.resolvingNASIdentity(liveParent).id == parent.id,
                                  parent.createdAt == nil || liveParent.createdAt == parent.createdAt else {
                                throw NASNewFileCommitError.pendingOtherGeneration
                            }
                        } else if remote.parentID != rootID { throw NASNewFileCommitError.pendingOtherGeneration }
                    }
                    let verified = try await verify(remote, path: path, size: size, hash: hash,
                        backend: backend, origin: .reconciledAfterWriteError)
                    let stillCurrent = try await LocalFileWork.run {
                        let root = try LocalUploadSnapshotter.metadata(root: context.root, relativePath: "")
                        let generation = try LocalUploadSnapshotter.currentGeneration(root: context.root, relativePath: path)
                        return root.identity == context.rootIdentity && generation == context.sourceGeneration
                    }
                    guard stillCurrent else { throw LocalUploadCaptureError.sourceChanged }
                    var replacement = NASFileGenerationRecord(scopeID: scope, relativePath: path,
                        rootIdentity: context.rootIdentity, localIdentity: context.localIdentity)
                    // Equal bytes establish no right to replace the incumbent.
                    replacement.baseline = NASFileGenerationReceipt(sourceGeneration: context.sourceGeneration,
                        md5: hash, remote: verified.item, mayAdvance: false)
                    try await store.archiveEquivalentGeneration(prior, replacement: replacement)
                }
                let publication = try await preparePublication?() ?? publication
                let result = try await commitGeneration(backend: backend, store: store, parent: parent,
                    name: name, contents: contents, hash: hash, size: size, scope: scope,
                    context: context, publication: publication, nativeModification: nativeModification,
                    requiresOwnedExisting: requiresOwnedExisting, knownAbsent: knownAbsent, progress: progress)
                try await didCommit?(result)
                return result
            }
            if !knownAbsent, let existing = try await backend.itemAtExactPath(relativePath: path) {
                return try await verify(existing, path: path, size: size, hash: hash, backend: backend, origin: .reused)
            }
            if let parent {
                // getinfo for a missing child also returns nil when its parent
                // disappeared. Do not stream a body to that stale path or
                // recreate it: a move/delete may still be reconciling.
                guard let currentParent = try await backend.itemAtExactPath(relativePath: parent.relativePath),
                      currentParent.isFolder, currentParent.relativePath == parent.relativePath,
                      try await store.resolvingNASIdentity(currentParent).id == parent.id,
                      parent.createdAt == nil || currentParent.createdAt == parent.createdAt else {
                    throw LocalUploadExecutionIssue.remoteParentMissing
                }
            }
            let uploaded: RemoteDriveItem
            do {
                uploaded = try await backend.uploadNewFile(in: parent, name: name, contents: contents, progress: progress)
            } catch {
                let failure = error as NSError
                if error is CancellationError || (failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled) { throw error }
                // A lost reply does not establish absence. A successful exact
                // lookup may prove the captured bytes already committed.
                try Task.checkCancellation()
                guard let existing = try await backend.itemAtExactPath(relativePath: path) else { throw error }
                return try await verify(existing, path: path, size: size, hash: hash, backend: backend, origin: .reconciledAfterWriteError)
            }
            try Task.checkCancellation()
            // `uploadNewFile` already resolved the created item with an exact
            // path lookup; verifying it directly saves one whole round trip per
            // file on a NAS where every API call costs ~0.5s.
            guard uploaded.relativePath == path, !uploaded.isFolder else {
                throw NASNewFileCommitError.invalidRemoteMetadata
            }
            return try await verify(uploaded, path: path, size: size, hash: hash, backend: backend, origin: .uploaded)
        }
    }

    private static func commitGeneration(backend: any NASNewFileBackend, store: MetadataStore,
                                         parent: RemoteDriveItem?, name: String, contents: URL,
                                         hash: String, size: Int64, scope: String, context: NASFileGenerationContext,
                                         publication: NASFileCommitPublication?,
                                         nativeModification: NASNativeModificationAuthorization?, requiresOwnedExisting: Bool, knownAbsent: Bool,
                                         progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> VerifiedNASFileCommit {
        let path = context.relativePath
        var record = try await store.fileGenerationRecord(scopeID: scope, relativePath: path)
            ?? NASFileGenerationRecord(scopeID: scope, relativePath: path,
                                       rootIdentity: context.rootIdentity, localIdentity: context.localIdentity)
        guard record.rootIdentity == context.rootIdentity,
              record.localIdentity == context.localIdentity || nativeModification != nil else {
            throw NASNewFileCommitError.localIdentityChanged
        }
        if let pending = record.pending {
            guard pending.sourceGeneration == context.sourceGeneration, pending.md5 == hash else {
                throw NASNewFileCommitError.pendingOtherGeneration
            }
        }
        let resuming = record.pending != nil
        try await LocalFileWork.run {
            let root = try LocalUploadSnapshotter.metadata(root: context.root, relativePath: "")
            guard root.identity == context.rootIdentity else { throw NASNewFileCommitError.localIdentityChanged }
            if !resuming {
                guard try LocalUploadSnapshotter.currentGeneration(root: context.root, relativePath: path) == context.sourceGeneration else {
                    throw LocalUploadCaptureError.sourceChanged
                }
            }
        }
        if let nativeModification {
            record = try await prepareNativeBase(record: record, authorization: nativeModification,
                context: context, backend: backend, store: store)
        }
        // Cached absence only accelerates a brand-new non-overwriting create.
        // Recovery and owned generations still require an exact remote read.
        let maySkipPresence = knownAbsent && record.baseline == nil && record.pending == nil
            && nativeModification == nil && !requiresOwnedExisting
        let existing = maySkipPresence ? nil : try await backend.itemAtExactPath(relativePath: path)
        let positivePending = if let existing,let response=record.pending?.positiveCreateResponse {
            sameVersion(existing,response)
        } else { false }
        if requiresOwnedExisting, existing != nil, record.baseline?.hasMutationAuthority != true, !positivePending {
            throw NASNewFileCommitError.ownershipUncertain
        }
        if let baseline = record.baseline, record.pending == nil,
           baseline.sourceGeneration == context.sourceGeneration {
            guard baseline.md5 == hash, let existing, sameVersion(existing, baseline.remote) else {
                throw SynologyNASError.versionConflict(path)
            }
            let result = try await verify(existing, path: path, size: size, hash: hash, backend: backend, origin: .reused)
            let effective = try await publishGeneration(record: &record, receipt: baseline, parent: parent, store: store, publication: publication)
            return VerifiedNASFileCommit(item: effective, md5: result.md5, origin: result.origin)
        }
        if let baseline = record.baseline {
            guard baseline.hasMutationAuthority else { throw NASNewFileCommitError.ownershipUncertain }
            if record.pending == nil {
                guard let existing, sameVersion(existing, baseline.remote) else { throw SynologyNASError.versionConflict(path) }
                _ = try await verify(existing, path: path, size: baseline.remote.size, hash: baseline.md5, backend: backend, origin: .reused)
                record.pending = NASPendingFileGeneration(sourceGeneration: context.sourceGeneration, md5: hash, base: baseline)
                try await store.saveFileGenerationRecord(record)
            }
            guard record.pending?.base == baseline else { throw NASNewFileCommitError.ownershipUncertain }
            // A previous request may have completed before its reply or local
            // receipt. Settle that exact generation; never send C3 as C2.
            let result: VerifiedNASFileCommit
            if let existing, existing.size == size, try await backend.serverMD5(item: existing) == hash {
                result = try await verify(existing, path: path, size: size, hash: hash, backend: backend, origin: .reconciledAfterWriteError)
            } else {
                do {
                    if let recovery = try await store.contentReplacement(itemID: baseline.remote.id) {
                        guard recovery.sourcePath == path, recovery.originalHash == baseline.md5, recovery.newHash == hash else {
                            throw NASNewFileCommitError.pendingOtherGeneration
                        }
                    }
                    _ = try await backend.replaceFileGeneration(of: baseline.remote.rebased(fingerprint: baseline.md5),
                        with: contents, store: store, progress: progress)
                } catch {
                    if error is CancellationError || (error as NSError).code == NSURLErrorCancelled { throw error }
                    guard let current = try await backend.itemAtExactPath(relativePath: path) else { throw error }
                    // Preserve the original error unless the intended bytes
                    // really arrived. A different remote version is not success.
                    guard current.size == size, try await backend.serverMD5(item: current) == hash else { throw error }
                }
                guard let current = try await backend.itemAtExactPath(relativePath: path) else { throw NASNewFileCommitError.invalidRemoteMetadata }
                result = try await verify(current, path: path, size: size, hash: hash, backend: backend, origin: .advancedGeneration)
            }
            let receipt = NASFileGenerationReceipt(sourceGeneration: context.sourceGeneration, md5: hash,
                remote: result.item, mayAdvance: true, authorityKind: baseline.authorityKind,
                authorityRequestID: baseline.authorityRequestID)
            let effective = try await publishGeneration(record: &record, receipt: receipt, parent: parent, store: store, publication: publication)
            return VerifiedNASFileCommit(item: effective, md5: result.md5, origin: result.origin)
        }
        if let existing {
            let result = try await verify(existing, path: path, size: size, hash: hash, backend: backend, origin: .reused)
            // Equal bytes or a lost reply do not establish that our non-
            // overwriting create succeeded. Only a positive response does.
            let positive = record.pending?.positiveCreateResponse.map { sameVersion(existing, $0) } ?? false
            let receipt = NASFileGenerationReceipt(sourceGeneration: context.sourceGeneration, md5: hash,
                remote: result.item, mayAdvance: positive)
            let effective = try await publishGeneration(record: &record, receipt: receipt, parent: parent, store: store, publication: publication)
            return VerifiedNASFileCommit(item: effective, md5: result.md5, origin: result.origin)
        }
        guard !resuming else { throw NASNewFileCommitError.ownershipUncertain }
        try Task.checkCancellation()
        record.pending = NASPendingFileGeneration(sourceGeneration: context.sourceGeneration, md5: hash, base: nil)
        try await store.saveFileGenerationRecord(record)
        var origin = VerifiedNASFileCommit.Origin.uploaded
        var createdItem: RemoteDriveItem?
        do {
            let response = try await backend.uploadNewFile(in: parent, name: name, contents: contents, progress: progress)
            createdItem = response
            record.pending?.positiveCreateResponse = response
            try await store.saveFileGenerationRecord(record)
        } catch {
            if error is LocalUploadConnectionWait {
                record.pending = nil
                try await store.saveFileGenerationRecord(record)
                throw error // Explicit admission rejection proves no body request was sent.
            }
            if error is CancellationError || (error as NSError).code == NSURLErrorCancelled { throw error }
            guard let current = try await backend.itemAtExactPath(relativePath: path) else { throw error }
            _ = try await verify(current, path: path, size: size, hash: hash, backend: backend, origin: .reconciledAfterWriteError)
            origin = .reconciledAfterWriteError
        }
        // uploadNewFile returns its exact-path readback. verify still checks
        // server MD5 and re-reads the version afterwards; no assurance is dropped.
        let candidate: RemoteDriveItem?
        if let createdItem { candidate = createdItem }
        else { candidate = try await backend.itemAtExactPath(relativePath: path) }
        guard let current = candidate else { throw NASNewFileCommitError.invalidRemoteMetadata }
        let result = try await verify(current, path: path, size: size, hash: hash, backend: backend, origin: origin)
        let positive = record.pending?.positiveCreateResponse.map { sameVersion(current, $0) } ?? false
        let receipt = NASFileGenerationReceipt(sourceGeneration: context.sourceGeneration, md5: hash,
            remote: result.item, mayAdvance: positive)
        let effective = try await publishGeneration(record: &record, receipt: receipt, parent: parent, store: store, publication: publication)
        return VerifiedNASFileCommit(item: effective, md5: result.md5, origin: result.origin)
    }

    private static func sameCatalogVersion(_ left: RemoteDriveItem, _ right: RemoteDriveItem) -> Bool {
        !left.isFolder && !right.isFolder && !left.isDeleted && !right.isDeleted &&
        left.relativePath == right.relativePath && left.size == right.size &&
        left.eTag == right.eTag && left.cTag == right.cTag
    }

    private static func prepareNativeBase(record: NASFileGenerationRecord,
                                           authorization: NASNativeModificationAuthorization,
                                           context: NASFileGenerationContext, backend: any NASNewFileBackend,
                                           store: MetadataStore) async throws -> NASFileGenerationRecord {
        guard !authorization.requestID.isEmpty,
              let catalog = try await store.item(id: authorization.item.id), !catalog.isFolder,
              catalog.relativePath == context.relativePath, authorization.item.relativePath == context.relativePath else {
            throw NASNewFileCommitError.localIdentityChanged
        }
        let sharedBase = record.baseline.flatMap { receipt -> NASFileGenerationReceipt? in
            receipt.hasMutationAuthority && sameCatalogVersion(catalog, receipt.remote) ? receipt : nil
        }
        if sharedBase != nil, record.localIdentity == context.localIdentity { return record }
        guard record.pending == nil else { throw NASNewFileCommitError.pendingOtherGeneration }
        guard sharedBase != nil || (authorization.baseVersionMatches && sameCatalogVersion(catalog, authorization.item)) else {
            throw SynologyNASError.versionConflict(context.relativePath)
        }
        guard let current = try await backend.itemAtExactPath(relativePath: context.relativePath),
              sameCatalogVersion(current, catalog) else { throw SynologyNASError.versionConflict(context.relativePath) }
        let base: NASFileGenerationReceipt
        if let sharedBase {
            _ = try await verify(current, path: context.relativePath, size: current.size,
                hash: sharedBase.md5, backend: backend, origin: .reused)
            base = NASFileGenerationReceipt(sourceGeneration: sharedBase.sourceGeneration, md5: sharedBase.md5,
                remote: sharedBase.remote, mayAdvance: true, authorityKind: "native-modify",
                authorityRequestID: authorization.requestID)
        } else {
            let hash = try await backend.serverMD5(item: current)
            _ = try await verify(current, path: context.relativePath, size: current.size, hash: hash, backend: backend, origin: .reused)
            base = NASFileGenerationReceipt(sourceGeneration: "native-base:" + UUID().uuidString,
                md5: hash, remote: current, mayAdvance: true, authorityKind: "native-modify",
                authorityRequestID: authorization.requestID)
        }
        var rebound = NASFileGenerationRecord(scopeID: record.scopeID, relativePath: context.relativePath,
            rootIdentity: context.rootIdentity, localIdentity: context.localIdentity)
        rebound.baseline = base; rebound.projectionPending = record.projectionPending
        try await store.saveFileGenerationRecord(rebound)
        return rebound
    }

    private static func sameVersion(_ left: RemoteDriveItem, _ right: RemoteDriveItem) -> Bool {
        !left.isFolder && !right.isFolder && !left.isDeleted && !right.isDeleted &&
        left.id == right.id && left.relativePath == right.relativePath && left.size == right.size &&
        left.eTag == right.eTag && left.cTag == right.cTag && left.createdAt == right.createdAt
    }

    private static func publishGeneration(record: inout NASFileGenerationRecord,
                                           receipt: NASFileGenerationReceipt, parent: RemoteDriveItem?,
                                           store: MetadataStore, publication: NASFileCommitPublication?) async throws -> RemoteDriveItem {
        record.baseline = receipt; record.pending = nil; record.projectionPending = true
        try await store.saveFileGenerationRecord(record)
        guard let rootID = try await store.rootID() else { throw LocalUploadExecutionIssue.parentNotReady }
        let effective = try await store.applyNASCreation(receipt.remote.rebased(parentID: parent?.id ?? rootID,
            policy: parent?.availabilityPolicy ?? .cloudOnly), completingTransferID: publication?.transferID,
            creationRequestID: publication?.creationRequestID, pendingUploadID: publication?.pendingUploadID,
            nativeConfirmation: NativeContentConfirmation(scopeID: record.scopeID, sourceGeneration: receipt.sourceGeneration,
                md5: receipt.md5, remote: receipt.remote, contentsDeferred: true))
        record.projectionPending = false
        try await store.saveFileGenerationRecord(record)
        return effective
    }

    private static func verify(_ item: RemoteDriveItem, path: String, size: Int64, hash: String,
                               backend: any NASNewFileBackend, origin: VerifiedNASFileCommit.Origin) async throws -> VerifiedNASFileCommit {
        guard !item.isFolder, item.relativePath == path, item.size == size else { throw SynologyNASError.api(414) }
        guard let version = item.cTag ?? item.eTag, !version.isEmpty else { throw NASNewFileCommitError.invalidRemoteMetadata }
        try Task.checkCancellation()
        guard try await backend.serverMD5(item: item) == hash else { throw SynologyNASError.api(414) }
        try Task.checkCancellation()
        guard let current = try await backend.itemAtExactPath(relativePath: path),
              sameVersion(current, item) else {
            throw NASNewFileCommitError.remoteChangedDuringVerification
        }
        return VerifiedNASFileCommit(item: current, md5: hash, origin: origin)
    }
}

extension SynologyNASService: NASNewFileBackend {
    public func replaceFileGeneration(of item: RemoteDriveItem, with contents: URL, store: MetadataStore,
                                      progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> RemoteDriveItem {
        try await replaceContents(of: item, with: contents, recoveryStore: store, progressHandler: progress)
    }
    public func createNewDirectory(in parent: RemoteDriveItem?, name: String) async throws -> RemoteDriveItem {
        try await createFolder(in: parent, name: name)
    }
    public func moveDirectory(_ item: RemoteDriveItem, to parent: RemoteDriveItem?, name: String,
                              store: MetadataStore, rootID: String) async throws -> RemoteDriveItem {
        let operation = NASNamespaceOperation(original: item, desiredName: name,
            desiredParentID: parent?.id ?? rootID, baseVersion: Data())
        return try await executeNamespaceOperation(operation, recoveryStore: store, rootID: rootID)
    }
    public func uploadNewFile(in parent: RemoteDriveItem?, name: String, contents: URL,
                              progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> RemoteDriveItem {
        // Only an actual successful create response establishes ownership.
        // A matching readback after a lost response is reconciled by the
        // committer without granting future replacement authority.
        try await uploadStreaming(in: parent, name: name, contents: contents, overwrite: false,
                                  allowReconciledReadback: false, progressHandler: progress)
    }
}

public struct NASNativeFileCommit: Sendable {
    public let item: RemoteDriveItem
    public let payloadReceiptID: String
    public let latestIntentID: String
    public let contentsDeferred: Bool
}

private actor NativeFileCommitResponse {
    var value: NASNativeFileCommit?
    var transferID: String?
    var pendingID: String?
    var responseDelivered = false
    func set(_ value: NASNativeFileCommit) { self.value = value }
    func setPending(_ value: String) { pendingID = value }
    func setTransfer(_ value: String) { transferID = value }
    func delivered() { responseDelivered = true }
}

/// Native callbacks and filesystem discovery enter the same durable generation
/// lane. The native staging body is independently retained; completion may only
/// acknowledge that exact body when it is also the latest verified local body.
public enum NASNativeFileIngress {
    public static func commit(backend: any NASNewFileBackend, store: MetadataStore,
                              journal: LocalUploadIntentJournal, root: URL, storage: URL,
                              parent: RemoteDriveItem?, name: String, requestID: String, contents: URL,
                              modification: NASNativeModificationAuthorization? = nil,
                              progress: (@Sendable (Int64, Int64) -> Void)? = nil,
                              response: (@Sendable (NASNativeFileCommit) async throws -> Void)? = nil) async throws -> NASNativeFileCommit {
        let scope = await backend.newFileScopeID
        guard await journal.namespaceScopeID() == scope else { throw LocalUploadExecutionIssue.scopeChanged }
        let access = NASLocalRootAccess(root)
        defer { withExtendedLifetime(access) { } }
        let path = [parent?.relativePath ?? "", name].filter { !$0.isEmpty }.joined(separator: "/")
        let metadata: (LocalFileMetadata, LocalFileMetadata)
        do {
            metadata = try await LocalFileWork.run {
                let rootMetadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: "")
                let file = try LocalUploadSnapshotter.metadata(root: root, relativePath: path)
                guard rootMetadata.kind == .directory, file.kind == .file, !file.isDataless else {
                    throw LocalUploadCaptureError.dataless
                }
                return (rootMetadata, file)
            }
        } catch {
            let failure = error as NSError
            NSLog("BinDrive native ingress stage=metadata domain=%@ code=%ld", failure.domain, failure.code)
            throw error
        }
        let storage = try LocalUploadSnapshotter.privateStorageURL(root: root, storage: storage)
        let nativeCaptures = storage.appendingPathComponent("NativeCaptures", isDirectory: true)
        let captures = storage.appendingPathComponent("Captures", isDirectory: true)
        let nativeBody: LocalUploadIntent
        do {
            nativeBody = try await LocalFileWork.run {
                try LocalUploadSnapshotter.captureSystemStaging(scopeID: scope, contents: contents,
                    userRoot: root, storage: nativeCaptures)
            }
        } catch {
            let failure = error as NSError
            NSLog("BinDrive native ingress stage=system-capture domain=%@ code=%ld", failure.domain, failure.code)
            throw error
        }
        let proposed = NativeFilePayloadReceipt(scopeID: scope, requestID: requestID, relativePath: path,
            rootIdentity: metadata.0.identity, localIdentity: metadata.1.identity, body: nativeBody)
        let payload = try await journal.retainNativePayload(proposed)
        if payload.body.snapshotName != proposed.body.snapshotName {
            try retireRedundantBody(proposed.body, canonical: payload.body, storage: nativeCaptures)
        }
        let current: LocalUploadIntent
        if let captured = try await journal.capturedIntent(relativePath: path, sourceGeneration: metadata.1.generation) {
            current = captured
        } else {
            let captured: LocalUploadIntent
            do {
                captured = try await LocalFileWork.run {
                    try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: path,
                        storage: captures, expectedRootIdentity: metadata.0.identity)
                }
            } catch {
                let failure = error as NSError
                NSLog("BinDrive native ingress stage=current-capture domain=%@ code=%ld", failure.domain, failure.code)
                throw error
            }
            let epoch = try await journal.currentPriorityEpoch()
            current = try await journal.enqueue(captured, isLive: true, priorityEpoch: epoch)
            if current.snapshotName != captured.snapshotName {
                try retireRedundantBody(captured, canonical: current, storage: captures)
            }
        }
        let context = try NASFileGenerationContext(root: root, rootIdentity: metadata.0.identity,
            relativePath: path, sourceGeneration: current.sourceGeneration)
        guard context.localIdentity == payload.localIdentity else { throw NASNewFileCommitError.localIdentityChanged }
        if modification == nil {
            guard try await journal.planFileIdentity(rootKey: context.rootIdentity, relativePath: path,
                                                     localIdentity: context.localIdentity) else {
                throw NASNewFileCommitError.identityClaimedElsewhere
            }
        }
        guard let rootID = try await store.rootID() else { throw LocalUploadExecutionIssue.parentNotReady }
        let pendingID = "native-generation:" + payload.id + ":" + current.id
        let box = NativeFileCommitResponse()
        let progressGate = TransferProgressGate(interval: 1)
        do {
            _ = try await NASNewFileCommitter.commit(backend: backend, store: store, parent: parent, name: name,
                contents: captures.appendingPathComponent(current.snapshotName), expectedMD5: current.expectedMD5,
                context: context, preparePublication: {
                    // An admission wait is not a failed upload. Do not publish
                    // a transfer row before acquiring the shared namespace.
                    await box.setPending(pendingID)
                    try await store.createPendingUpload(id: pendingID, parentID: parent?.id ?? rootID,
                        name: name, relativePath: path, size: current.byteCount, intent: "native-owned-generation")
                    let transferID = try await store.startTransfer(direction: .upload, relativePath: path, totalBytes: current.byteCount)
                    await box.setTransfer(transferID)
                    try await journal.bindNativeTransfer(transferID, intent: current, payloadID: payload.id)
                    return NASFileCommitPublication(transferID: transferID, pendingUploadID: pendingID,
                        creationRequestID: modification == nil ? requestID : nil)
                },
                nativeModification: modification,
                // A native create cannot rebind a prior physical identity or
                // acknowledge an unrelated incumbent merely because bytes
                // match. Keep the system request and both captures pending.
                allowEquivalentReadOnlyReconciliation: false,
                allowUnacknowledgedNativeReconciliation: false,
                requiresOwnedExisting: modification == nil,
                didCommit: { committed in
                    let localGeneration = try await LocalFileWork.run {
                        try LocalUploadSnapshotter.currentGeneration(root: root, relativePath: path)
                    }
                    let deferred = payload.body.expectedMD5 != committed.md5 || localGeneration != current.sourceGeneration
                    let result = NASNativeFileCommit(item: committed.item, payloadReceiptID: payload.id,
                        latestIntentID: current.id, contentsDeferred: deferred)
                    await box.set(result)
                    try await store.recordNativeContentResponse(itemID: committed.item.id,
                        fact: NativeContentConfirmation(scopeID: scope, sourceGeneration: current.sourceGeneration,
                            md5: committed.md5, remote: committed.item, contentsDeferred: deferred))
                    try await journal.recordNativeResponse(payloadID: payload.id, latestIntentID: current.id,
                        confirmedMD5: committed.md5, contentsDeferred: deferred)
                    // Response ordering belongs inside the common namespace
                    // lease, before another generation can publish its result.
                    try await response?(result)
                    await box.delivered()
                }, progress: { done, total in
                    progress?(done, total)
                    guard done > 0, progressGate.shouldReport(bytes: done, total: total) else { return }
                    Task {
                        if let transferID = await box.transferID {
                            try? await store.updateTransfer(id: transferID, transferredBytes: done, totalBytes: total)
                        }
                        try? await store.updatePendingUpload(id: pendingID, transferredBytes: done, totalBytes: total)
                    }
                })
        } catch {
            if let confirmed = await box.value {
                if !(await box.responseDelivered) {
                    // NAS confirmation survives a response-construction failure.
                    // Keep native work pending without inventing an upload failure.
                    try? await store.recordNativeContentResponse(itemID: confirmed.item.id,
                        fact: NativeContentConfirmation(scopeID: scope, sourceGeneration: current.sourceGeneration,
                            md5: current.expectedMD5, remote: confirmed.item, contentsDeferred: true))
                    try? await journal.recordNativeResponseFailure(payloadID: payload.id)
                }
            } else {
                if let transferID = await box.transferID { try? await store.failTransfer(id: transferID, error: error) }
                if let pendingID = await box.pendingID { try? await store.failPendingUpload(id: pendingID, error: error.localizedDescription) }
            }
            throw error
        }
        guard let result = await box.value else { throw NASNewFileCommitError.invalidRemoteMetadata }
        return result
    }

    private static func retireRedundantBody(_ proposed: LocalUploadIntent, canonical: LocalUploadIntent, storage: URL) throws {
        let owned = storage.appendingPathComponent(proposed.snapshotName)
        let retained = storage.appendingPathComponent(canonical.snapshotName)
        var old = stat(), value = stat()
        guard proposed.snapshotName != canonical.snapshotName, proposed.expectedMD5 == canonical.expectedMD5,
              proposed.snapshotName.hasSuffix(".body"), UUID(uuidString: String(proposed.snapshotName.dropLast(5))) != nil,
              lstat(retained.path, &old) == 0, old.st_mode & S_IFMT == S_IFREG, old.st_nlink == 1,
              old.st_size == canonical.byteCount,
              lstat(owned.path, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
              value.st_nlink == 1, value.st_uid == geteuid() else { throw LocalUploadCaptureError.unsafePath }
        try FileManager.default.removeItem(at: owned)
    }
}
