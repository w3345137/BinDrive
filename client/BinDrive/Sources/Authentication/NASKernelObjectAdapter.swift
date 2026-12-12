import Foundation
import BinDriveCore
import BinDriveSyncKernel

public enum NASKernelObjectAdapter {
    /// Make an already committed rebuild object visible after its original
    /// local source has been independently proven gone. The catalog is hidden
    /// until the last verification and policy restoration have succeeded.
    static func projectMissingRebuildSource(operationID: String, record: NASObjectRecord,
        ledger: SyncKernelStore, catalog: MetadataStore, permit: SyncWriterPermit,
        context: RebuildCatalogContext, owner: KernelCatalogOwner,
        verify: @escaping @Sendable () async throws -> Void,
        restore: @escaping @Sendable (RemoteDriveItem) async throws -> RemoteDriveItem) async throws -> RemoteDriveItem {
        guard let publication = try await ledger.publication(operationID: operationID),
              let request = try await ledger.boundObjectMutation(operationID: operationID),
              let receipt = try await ledger.objectMutationReceipt(operationID: operationID) else { throw KernelError.notReady }
        try receipt.validate(for: request)
        guard receipt.object == record, publication.projection.operation.objectID == record.native_id,
              publication.context.relativePath == record.observation.path else { throw KernelError.conflict }
        if try await catalog.isClaimedRebuildItem(id: record.native_id, epoch: context.epoch, path: record.observation.path) {
            guard let current = try await catalog.kernelObject(itemID: record.native_id), current.owner == owner,
                  current.operationID == operationID, current.sequence == publication.projection.sequence,
                  current.remoteID == record.id, current.item.eTag == record.revision,
                  let item = try await catalog.item(id: record.native_id), !item.isDeleted,
                  item.id == current.item.id, item.parentID == current.item.parentID,
                  item.relativePath == current.item.relativePath, item.isFolder == current.item.isFolder,
                  item.eTag == record.revision else { throw KernelError.conflict }
            try await ledger.acknowledgeProjection(sequence: publication.projection.sequence, operationID: operationID)
            return item
        }
        try await verify()
        return try await project(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit,
            rebuildHidden: context, beforeAcknowledge: { item in
                try await verify()
                let restored = try await restore(item)
                try await verify()
                try await catalog.claimRebuildItem(restored, context: context, owner: owner, permit: permit, resident: false)
                return restored
            })
    }

    static func catalogState(version: KernelObjectVersion, owner: KernelCatalogOwner, sequence: Int64, previous: RemoteDriveItem?,
                             namespaceContentTag: String? = nil, previousVerifiedState: KernelCatalogObject? = nil) -> KernelCatalogObject {
        let record = version.record, observation = record.observation
        let root = observation.path.isEmpty
        var opaqueTag = namespaceContentTag
        if opaqueTag == nil, let previousVerifiedState, previousVerifiedState.contentVersionScheme == 3,
           previousVerifiedState.owner == owner, previousVerifiedState.remoteID == record.id,
           previousVerifiedState.sha256 == observation.sha256 { opaqueTag = previousVerifiedState.item.cTag }
        let item = RemoteDriveItem(id: record.native_id, parentID: version.parentID,
            name: root ? (previous?.name ?? "NAS") : (observation.path as NSString).lastPathComponent,
            relativePath: observation.path, isFolder: observation.kind == "directory", isRoot: root, isDeleted: record.deleted,
            size: observation.size, modifiedAt: Date(timeIntervalSince1970: Double(observation.mtime_ns) / 1_000_000_000),
            eTag: record.revision, cTag: observation.kind == "file" ? (opaqueTag ?? observation.sha256) : record.revision, quickXorHash: nil,
            availabilityPolicy: previous?.availabilityPolicy ?? .cloudOnly,
            contentFingerprint: observation.legacyMD5,
            createdAt: previous?.createdAt, permissions: previous?.permissions)
        return .init(owner: owner, sequence: sequence, operationID: sequence == 0 ? nil : version.operationID,
            generation: version.localGeneration, remoteID: record.id, sha256: observation.kind == "file" ? observation.sha256 : nil, item: item,
            contentVersionScheme: opaqueTag == nil ? 2 : 3, digestVersion: observation.digest_version)
    }
    public static func publishBaseline(nativeID: String, expected: RemoteDriveItem, ledger: SyncKernelStore,
                                       catalog: MetadataStore, permit: SyncWriterPermit) async throws -> RemoteDriveItem {
        let state = try await baselineState(nativeID: nativeID, expected: expected, ledger: ledger)
        return try await catalog.installKernelBaseline(state, expected: expected, permit: permit)
    }

    static func baselineState(nativeID: String, expected: RemoteDriveItem, ledger: SyncKernelStore) async throws -> KernelCatalogObject {
        guard let baseline = try await ledger.importedBaseline(objectID: nativeID),
              let version = try await ledger.objectVersion(nativeID), version.operationID == nil,
              version.record == baseline.receipt.object, expected.id == nativeID else { throw KernelError.notReady }
        try await ledger.requireLegacyBaselineAccess(nativeID: nativeID, path: version.record.observation.path)
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        let opaqueTag = expected.isFolder ? nil : baseline.observation.namespaceBase?.versionHint
        if let opaqueTag { guard opaqueTag == expected.cTag else { throw KernelError.conflict } }
        return catalogState(version: version, owner: owner, sequence: 0, previous: expected, namespaceContentTag: opaqueTag)
    }
    public static func project(operationID: String, ledger: SyncKernelStore, catalog: MetadataStore,
                               permit: SyncWriterPermit,
                               deletionNamespace: PreparedNamespaceStore? = nil,
                               verifyDeletionAbsence: (@Sendable () throws -> Void)? = nil, rebuildHidden: RebuildCatalogContext? = nil,
                               beforeAcknowledge: (@Sendable (RemoteDriveItem) async throws -> RemoteDriveItem)? = nil) async throws -> RemoteDriveItem {
        guard let publication = try await ledger.publication(operationID: operationID),
              let request = try await ledger.boundObjectMutation(operationID: operationID),
              let receipt = try await ledger.objectMutationReceipt(operationID: operationID) else { throw KernelError.notReady }
        try receipt.validate(for: request)
        let operation = publication.projection.operation
        let version = KernelObjectVersion(record: receipt.object, parentID: operation.parentID,
            localGeneration: operation.generation, operationID: operationID)
        let previous = try await catalog.item(id: operation.objectID)
        let state = catalogState(version: version, owner: .init(scopeID: publication.scopeID, domainID: publication.domainID, ledgerID: publication.ledgerID),
            sequence: publication.projection.sequence, previous: previous, previousVerifiedState: try await catalog.kernelObject(itemID: operation.objectID))
        let deletedIDs: Set<String>
        if request.action == "delete" {
            deletedIDs = Set(try await ledger.deletedObjectVersions(operationID: operationID).map { $0.record.native_id })
        } else { deletedIDs = [] }
        var baselines: [(state: KernelCatalogObject, expected: RemoteDriveItem)] = []
        if request.action == "delete", operation.generation == "remote:" + receipt.object.revision,
           let previous, !previous.isDeleted {
            guard let deletionNamespace else { throw KernelError.notReady }
            let rows = try await catalog.deletionProjectionRows(nativeID: operation.objectID)
            var prior: [NASObjectRecord] = []
            for row in rows {
                guard let entry = try await deletionNamespace.entry(nativeID: row.id), let record = entry.nasReference,
                      entry.matches(record.observation), entry.path == row.relativePath,
                      entry.versionHint == row.eTag, entry.versionHint == row.cTag,
                      row.size == record.observation.size, row.isFolder == (record.observation.kind == "directory") else {
                    throw KernelError.conflict
                }
                let old = KernelObjectVersion(record: record, parentID: row.parentID,
                    localGeneration: "namespace:" + entry.versionHint, operationID: nil)
                let baseline = catalogState(version: old, owner: state.owner, sequence: 0, previous: row,
                    namespaceContentTag: row.isFolder ? nil : entry.versionHint)
                baselines.append((baseline, row))
                prior.append(record)
            }
            try receipt.validateDirectoryDeletion(for: request, prior: prior)
            let parents = Dictionary(uniqueKeysWithValues: prior.map { ($0.id, $0.native_id) })
            guard zip(baselines, prior).allSatisfy({ pair, record in
                pair.expected.id == operation.objectID ? pair.expected.parentID == operation.parentID :
                    pair.expected.parentID == parents[record.parent]
            }) else { throw KernelError.conflict }
        }
        if request.action == "delete", operation.generation == "remote:" + receipt.object.revision {
            guard let verifyDeletionAbsence else { throw KernelError.notReady }
            try verifyDeletionAbsence()
        }
        let isLocalFileCreation = request.action == "create-file" && rebuildHidden == nil
        let projected = try await catalog.applyKernelObject(state, expectedRevision: operation.expectedRemoteRevision, deletedIDs: deletedIDs,
            deletionBaselines: baselines, permit: permit, rebuildHidden: rebuildHidden, isLocalFileCreation: isLocalFileCreation,
            finderCreationRequestID: publication.context.finderCreationRequestID)
        // Rebuild policy must be restored before the durable outbox is acked.
        // A crash in between replays the same projection and restoration.
        let item = try await beforeAcknowledge?(projected) ?? projected
        try await ledger.acknowledgeProjection(sequence: publication.projection.sequence, operationID: operationID)
        return item
    }
    /// Called after the session rechecks current native identity/local bytes.
    /// A crash after catalog commit simply replays the same outbox sequence.
    public static func projectRemote(operationID: String, ledger: SyncKernelStore, catalog: MetadataStore,
                                     permit: SyncWriterPermit) async throws -> RemoteDriveItem {
        guard let remote = try await ledger.remotePublication(operationID: operationID),
              let publication = try await ledger.publication(operationID: operationID) else { throw KernelError.notReady }
        let operation = publication.projection.operation, evidence = publication.projection.evidence
        guard operation.action == .publishRemoteChange, operation.objectID == remote.after.native_id,
              operation.expectedRemoteRevision == remote.before.revision, evidence.revision == remote.after.revision,
              evidence.remoteID == remote.after.id, publication.context.relativePath == remote.after.observation.path,
              operation.contentSHA256 == (remote.after.observation.kind == "file" ? remote.after.observation.sha256 : nil) else { throw KernelError.unverifiedReceipt }
        let previous = try await catalog.item(id: operation.objectID)
        let version = KernelObjectVersion(record: remote.after, parentID: remote.parentID,
            localGeneration: remote.local.generation, operationID: operationID)
        let owner = KernelCatalogOwner(scopeID: publication.scopeID, domainID: publication.domainID, ledgerID: publication.ledgerID)
        let state = catalogState(version: version, owner: owner, sequence: publication.projection.sequence, previous: previous,
            previousVerifiedState: try await catalog.kernelObject(itemID: operation.objectID))
        let item = try await catalog.applyKernelObject(state, expectedRevision: remote.before.revision, permit: permit)
        try await ledger.acknowledgeProjection(sequence: publication.projection.sequence, operationID: operationID)
        return item
    }

    /// Publish only a receipt-backed NAS-only object into the existing catalog.
    /// The caller rechecks local absence and NAS freshness before the first
    /// projection. Replays after the catalog commit reuse the same sequence.
    public static func projectDiscovery(operationID: String, ledger: SyncKernelStore, catalog: MetadataStore,
                                        permit: SyncWriterPermit) async throws -> RemoteDriveItem {
        guard let incoming = try await ledger.discoveryPublication(operationID: operationID),
              let publication = try await ledger.publication(operationID: operationID) else { throw KernelError.notReady }
        let op = publication.projection.operation, proof = publication.projection.evidence
        let request = incoming.intent.request, record = incoming.receipt.object
        try incoming.receipt.validate(for: request)
        guard op.action == .publishPlaceholder, op.objectID == record.native_id,
              op.parentID == incoming.intent.evidence.parentID, op.expectedRemoteRevision == nil,
              proof.remoteID == record.id, proof.revision == record.revision,
              publication.context.relativePath == record.observation.path,
              op.contentSHA256 == (record.observation.kind == "file" ? record.observation.sha256 : nil) else { throw KernelError.unverifiedReceipt }
        let version = KernelObjectVersion(record: record, parentID: op.parentID, localGeneration: op.generation, operationID: operationID)
        let owner = KernelCatalogOwner(scopeID: publication.scopeID, domainID: publication.domainID, ledgerID: publication.ledgerID)
        let state = catalogState(version: version, owner: owner, sequence: publication.projection.sequence, previous: nil)
        let item = try await catalog.applyKernelObject(state, expectedRevision: nil, permit: permit)
        try await ledger.acknowledgeProjection(sequence: publication.projection.sequence, operationID: operationID)
        return item
    }

}

/// A read is bound to object identity and content, never to its location.
/// Metadata CAS remains mandatory for writes; this contract only admits bytes.
struct KernelDownloadContent {
    let state: KernelCatalogObject
    init(state: KernelCatalogObject, requested: RemoteDriveItem) throws {
        guard !state.item.isFolder, !state.item.isDeleted, !requested.isDeleted, !requested.isFolder,
              state.item.id == requested.id, state.item.cTag != nil,
              state.item.cTag == requested.cTag, state.item.size == requested.size,
              state.sha256?.count == 64 else { throw KernelError.unverifiedReceipt }
        self.state = state
    }
    func validate(_ current: KernelCatalogObject) throws {
        guard current.owner == state.owner, current.remoteID == state.remoteID,
              current.item.id == state.item.id, !current.item.isDeleted, !current.item.isFolder,
              current.sha256 == state.sha256, current.item.size == state.item.size,
              current.item.cTag == state.item.cTag else { throw KernelError.unverifiedReceipt }
    }
    func validate(_ remote: NASObjectRecord) throws {
        guard remote.id == state.remoteID, remote.native_id == state.item.id,
              !remote.deleted, remote.observation.kind == "file",
              remote.observation.sha256 == state.sha256,
              remote.observation.size == state.item.size else { throw KernelError.unverifiedReceipt }
    }
}
