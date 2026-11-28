import Foundation
import CryptoKit
import BinDriveCore
import BinDriveSyncKernel

/// The actual native modify callback can supply the old published version
/// when no historical upload receipt exists (for example a downloaded file).
/// This proof never claims an old physical generation or a retained old body.
public struct NASKernelNativeFileBase: Sendable {
    let expected: RemoteDriveItem
    let token: String
    let callback: KernelNativePayload
    init(expected: RemoteDriveItem, token: String, callback: KernelNativePayload) throws {
        guard !expected.isFolder, !expected.isRoot, !expected.isDeleted, expected.parentID != nil,
              let eTag = expected.eTag, let cTag = expected.cTag, eTag == cTag, eTag.hasPrefix("nas-"),
              eTag.utf8.count <= 128, Data(cTag.utf8).base64EncodedString() == token,
              let md5 = expected.contentFingerprint, md5.utf8.count == 32,
              md5.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              callback.origin == .nativeCallback, callback.requestID == expected.id else { throw KernelError.conflict }
        self.expected = expected; self.token = token; self.callback = callback
    }
    func legacyProof(scope: String) throws -> NASLegacyFileBaseline {
        struct Evidence: Encodable { let kind, scope, token: String; let expected: RemoteDriveItem; let callback: KernelNativePayload }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(Evidence(kind: "native-modify-base", scope: scope, token: token, expected: expected, callback: callback))
        func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        return .init(scope: scope, nativeID: expected.id, generation: "native-base:" + hash(Data(token.utf8)),
            eTag: expected.eTag!, cTag: expected.cTag!, size: expected.size, md5: expected.contentFingerprint!, receiptDigest: hash(bytes))
    }
}

/// Imports evidence into a staging kernel, not ownership of the active catalog.
/// The existing published ID/version stays unchanged until a separate verified
/// handoff. A legacy permit is valid here: no business mutation is performed.
public enum NASKernelBaselineImporter {
    // A placeholder has no local body to compare with a rescued file. Do not
    // create a fresh common-ancestry decision from pathname and size alone.
    // A server-validated, existing object revision can support a rebind.
    static func requireNewBaselineEvidence(kind: ObjectKind, presence: LocalPresence, hasRebind: Bool) throws {
        if kind == .file, presence == .placeholder, !hasRebind { throw KernelError.conflict }
    }
    /// Each verified ancestor is checkpointed independently. An interrupted run
    /// reuses its original durable decisions; it never synthesizes missing
    /// parents from a path or makes a new remote directory during import.
    public static func importWithAncestors(nativeID: String, root: URL, captures: URL, clientID: String,
                                          ledger: SyncKernelStore, catalog: MetadataStore,
                                          transport: any NASObjectTransport, permit: SyncWriterPermit) async throws -> [KernelImportedBaseline] {
        let plan = try await ancestorPlan(nativeID: nativeID) { try await catalog.item(id: $0) }
        var imported: [KernelImportedBaseline] = []
        for expected in plan {
            try Task.checkCancellation()
            guard try await catalog.item(id: expected.id) == expected else { throw KernelError.conflict }
            if expected.isFolder, try await ledger.objectVersion(expected.id) != nil,
               try await ledger.importedBaseline(objectID: expected.id) == nil {
                let domain = await ledger.domainID, ledgerID = await ledger.ledgerID
                let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
                let parent = try await ledger.baselineParent(expected.id, rootIdentity: rootIdentity, clientID: clientID)
                guard parent.record.observation.path == expected.relativePath,
                      let published = try await catalog.kernelObject(itemID: expected.id), published.item == expected, published.item.eTag == parent.record.revision, published.remoteID == parent.record.id, published.owner.ledgerID == ledgerID else { throw KernelError.conflict }
                _ = try await observe(expected, root: root, domain: domain, rootIdentity: rootIdentity)
                continue
            }
            imported.append(try await importExisting(nativeID: expected.id, root: root, captures: captures, clientID: clientID,
                ledger: ledger, catalog: catalog, transport: transport, permit: permit))
        }
        return imported
    }

    static func ancestorPlan(nativeID: String, lookup: (String) async throws -> RemoteDriveItem?) async throws -> [RemoteDriveItem] {
        var reverse: [RemoteDriveItem] = [], visited = Set<String>(), current = nativeID
        while true {
            guard visited.insert(current).inserted, visited.count <= 1024,
                  let item = try await lookup(current), item.id == current, !item.isDeleted else { throw KernelError.conflict }
            if let child = reverse.last {
                guard item.isFolder, child.parentID == item.id,
                      [item.isRoot ? "" : item.relativePath, child.name].filter({ !$0.isEmpty }).joined(separator: "/") == child.relativePath else { throw KernelError.conflict }
            }
            reverse.append(item)
            if item.isRoot {
                guard item.isFolder, item.parentID == nil, item.relativePath.isEmpty else { throw KernelError.conflict }
                return reverse.reversed()
            }
            guard let parent = item.parentID, !parent.isEmpty, !item.relativePath.isEmpty,
                  !item.name.isEmpty, !item.name.contains("/"), item.name != ".", item.name != ".." else { throw KernelError.conflict }
            current = parent
        }
    }

    public static func importExisting(nativeID: String, root: URL, captures: URL, clientID: String,
                                      ledger: SyncKernelStore, catalog: MetadataStore,
                                      transport: any NASObjectTransport, permit: SyncWriterPermit,
                                      legacyVersion: LegacyConfirmedFileVersion? = nil,
                                      nativeVersion: NASKernelNativeFileBase? = nil,
                                      rebindVersion: NASObjectRecord? = nil) async throws -> KernelImportedBaseline {
        defer { withExtendedLifetime(permit) {} }
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        guard let expected = try await catalog.item(id: nativeID), !expected.isDeleted,
              expected.isRoot || expected.parentID != nil else { throw KernelError.notReady }
        if let rebindVersion {
            guard legacyVersion == nil, nativeVersion == nil, !rebindVersion.deleted,
                  rebindVersion.client == clientID, rebindVersion.native_id == nativeID,
                  rebindVersion.revision == expected.eTag,
                  try await ledger.importedBaseline(objectID: nativeID) == nil else { throw KernelError.conflict }
        }
        if let nativeVersion {
            guard legacyVersion == nil, nativeVersion.expected == expected,
                  try await ledger.nativePayload(nativeVersion.callback.id) == nativeVersion.callback else { throw KernelError.conflict }
        }
        guard try await !catalog.hasUnresolvedLegacyMutation(itemID: nativeID) else { throw KernelError.inFlight }
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        let local = try await observe(expected, root: root, domain: domain, rootIdentity: rootIdentity)
        let parentID = expected.isRoot ? nil : expected.parentID
        let parent: KernelObjectVersion?
        let parentIdentity: Identity?
        if let parentID {
            let parentVersion = try await ledger.baselineParent(parentID, rootIdentity: rootIdentity, clientID: clientID)
            guard let parentRecord = try await catalog.item(id: parentID), parentRecord.isFolder, !parentRecord.isDeleted,
                  parentRecord.relativePath == parentVersion.record.observation.path,
                  [parentRecord.isRoot ? "" : parentRecord.relativePath, expected.name].filter({ !$0.isEmpty }).joined(separator: "/") == expected.relativePath else { throw KernelError.notReady }
            parentIdentity = try await observe(parentRecord, root: root, domain: domain, rootIdentity: rootIdentity)
            if let baseline = try await ledger.importedBaseline(objectID: parentID) {
                guard parentIdentity?.generation == baseline.observation.local.generation else { throw KernelError.conflict }
            } else {
                guard let published = try await catalog.kernelObject(itemID: parentID), published.item == parentRecord, published.item.eTag == parentVersion.record.revision, published.remoteID == parentVersion.record.id, published.owner.ledgerID == ledgerID else { throw KernelError.conflict }
            }
            parent = parentVersion
        } else { parent = nil; parentIdentity = nil }
        var hash: String?, protectedPayloadID: String?
        if local.kind == .file && local.presence == .materialized {
            let captured = try await LocalFileWork.run {
                try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: expected.fileProviderRelativePath,
                    storage: captures, expectedRootIdentity: rootIdentity)
            }
            let protected = try await NASKernelNativeAdapter.retain(captured, requestID: "baseline:" + nativeID,
                origin: .localObservation, storage: captures, ledger: ledger)
            guard captured.sourceGeneration == local.generation else { throw KernelError.conflict }
            hash = protected.sha256; protectedPayloadID = protected.id
        }
        var native = KernelBaselineObservation(domainID: domain, rootIdentity: rootIdentity, parentID: parentID,
            local: .init(objectID: nativeID, path: expected.isRoot ? "" : expected.relativePath, kind: local.kind,
                presence: local.presence, generation: local.generation, sha256: hash))
        if let existing = try await ledger.importedBaseline(objectID: nativeID), let current = try await ledger.objectVersion(nativeID) {
            guard existing.observation.rootIdentity == rootIdentity, current.parentID == parentID,
                  current.record.client == clientID, !current.record.deleted,
                  current.record.observation.path == native.local.path, current.record.observation.kind == local.kind.rawValue else { throw KernelError.conflict }
            let observed = try await transport.observeObject(scope: scope, client: clientID, path: native.local.path)
            let prior = current.record.observation
            let samePendingEdit = existing.request.legacy_base != nil && current.operationID == nil &&
                hash == existing.observation.local.sha256 && local.generation == existing.observation.local.generation
            guard observed.kind == prior.kind, observed.device == prior.device, observed.inode == prior.inode,
                  prior.physical_id == nil || observed.physical_id == prior.physical_id,
                  local.kind == .directory || (observed.sha256 == prior.sha256 && observed.size == prior.size && (hash == nil || hash == prior.sha256 || samePendingEdit)),
                  try await catalog.item(id: nativeID) == expected,
                  try await observe(expected, root: root, domain: domain, rootIdentity: rootIdentity) == local else { throw KernelError.conflict }
            // Child insertions change directory mtime/ctime without changing its
            // identity. Never reimport the old root receipt as a new baseline.
            return existing
        }
        let intent: KernelBaselineIntent
        if let pending = try await ledger.baselineIntent(objectID: nativeID) {
            guard pending.observation.local == native.local, pending.observation.domainID == native.domainID,
                  pending.observation.rootIdentity == native.rootIdentity, pending.observation.parentID == native.parentID,
                  pending.request.client == clientID else { throw KernelError.conflict }
            native = pending.observation // Reuse the original protected body and decision on retry.
            intent = pending
        } else {
            try requireNewBaselineEvidence(kind: local.kind, presence: local.presence, hasRebind: rebindVersion != nil)
            let remote = try await transport.observeObject(scope: scope, client: clientID, path: native.local.path)
            guard remote.kind == local.kind.rawValue else { throw KernelError.conflict }
            if let hash, hash != remote.sha256 {
                guard let protectedPayloadID, local.kind == .file, local.presence == .materialized else { throw KernelError.conflict }
                let proof: NASLegacyFileBaseline
                if let nativeVersion {
                    guard nativeVersion.callback.sha256 == hash,
                          let protected = try await ledger.nativePayload(protectedPayloadID),
                          nativeVersion.callback.byteCount == protected.byteCount, nativeVersion.callback.md5 == protected.md5 else { throw KernelError.conflict }
                    proof = try nativeVersion.legacyProof(scope: scope)
                } else {
                guard let old = legacyVersion,
                      old.nativeID == nativeID, old.intent.scopeID == scope, old.intent.relativePath == expected.relativePath,
                      old.eTag == expected.eTag, old.cTag == expected.cTag, old.size == expected.size,
                      old.md5 == expected.contentFingerprint, old.md5 == old.intent.expectedMD5, old.size == old.intent.byteCount else { throw KernelError.conflict }
                proof = NASLegacyFileBaseline(scope: scope, nativeID: nativeID, generation: old.intent.sourceGeneration,
                    eTag: old.eTag, cTag: old.cTag, size: old.size, md5: old.md5, receiptDigest: old.receiptDigest)
                }
                native = .init(domainID: domain, rootIdentity: rootIdentity, parentID: parentID,
                    local: native.local, legacyBase: proof, protectedPayloadID: protectedPayloadID,
                    nativeBaseToken: nativeVersion?.token, nativeCallbackPayloadID: nativeVersion?.callback.id)
            }
            if let rebindVersion {
                guard rebindVersion.observation == remote, rebindVersion.parent == (parent?.record.id ?? "") else { throw KernelError.conflict }
            }
            let request = NASBaselineImport(scope: scope, client: clientID, decision: UUID().uuidString, nativeID: nativeID,
                parent: parent?.record.id ?? "", localGeneration: local.generation, localPresence: local.presence.rawValue,
                localSHA256: hash ?? "", evidenceDigest: try native.evidenceDigest(), expected: remote, legacyBase: native.legacyBase,
                expectedRevision: rebindVersion?.revision)
            intent = .init(observation: native, request: request)
            try await ledger.prepareBaselineImport(intent)
        }
        guard intent.request.expected_revision == rebindVersion?.revision else { throw KernelError.conflict }
        let receipt = try await transport.importBaseline(intent.request)
        try receipt.validate(for: intent.request)
        // A replayed receipt proves the original import, not the current NAS
        // version. Reobserve both endpoints before accepting common ancestry.
        guard try await transport.observeObject(scope: scope, client: clientID, path: native.local.path).matchesHistoricalObservation(receipt.object.observation),
              try await catalog.item(id: nativeID) == expected,
              try await observe(expected, root: root, domain: domain, rootIdentity: rootIdentity) == local else { throw KernelError.conflict }
        if let parentID {
            guard let parentRecord = try await catalog.item(id: parentID), !parentRecord.isDeleted,
                  parentRecord.relativePath == (try await ledger.objectVersion(parentID)?.record.observation.path) else { throw KernelError.conflict }
            let currentParent = try await observe(parentRecord, root: root, domain: domain, rootIdentity: rootIdentity)
            guard currentParent == parentIdentity,
                  try await ledger.baselineParent(parentID, rootIdentity: rootIdentity, clientID: clientID) == parent else { throw KernelError.conflict }
        }
        let baseline = KernelImportedBaseline(observation: native, request: intent.request, receipt: receipt)
        try await ledger.importBaseline(baseline)
        return baseline
    }

    private struct Identity: Equatable { let kind: ObjectKind; let presence: LocalPresence; let generation: String }
    private static func observe(_ item: RemoteDriveItem, root: URL, domain: String, rootIdentity: String) async throws -> Identity {
        if item.isRoot {
            guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == rootIdentity else { throw KernelError.conflict }
            return .init(kind: .directory, presence: .materialized, generation: rootIdentity)
        }
        let native = try await NASNativeIdentityInventory.inspect(root: root, paths: [item.fileProviderRelativePath], domainID: domain)[0]
        guard native.status == "nativeIdentityObserved", native.nativeID == item.id,
              native.local.rootIdentity == rootIdentity, let kind = native.local.kind, let presence = native.local.presence,
              kind == (item.isFolder ? .directory : .file), let generation = item.isFolder ? native.local.identity : native.local.generation else { throw KernelError.conflict }
        return .init(kind: kind, presence: presence, generation: generation)
    }
}
