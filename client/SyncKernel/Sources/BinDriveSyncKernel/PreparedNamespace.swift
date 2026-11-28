import Foundation

/// Immutable preparation evidence. It is not a content version, native ACK or
/// permission to overwrite. The authenticated NAS must reobserve before import.
public struct PreparedNamespaceEntry: Sendable {
    public struct Metadata: Codable, Sendable {
        public let kind: String
        public let device, inode: UInt64
        public let size, mtime_ns, ctime_ns: Int64
    }
    public let path, nativeID, kind, versionHint: String
    public let parentPath: String?
    public let metadata: Metadata
    public let nasReference: NASObjectRecord?
    public func matches(_ observation: NASObjectObservation) -> Bool {
        guard observation.path == path, observation.kind == kind,
              observation.device == metadata.device, observation.inode == metadata.inode else { return false }
        // Child insertion changes directory times, not the directory identity.
        return kind == "directory" || (observation.size == metadata.size && observation.mtime_ns == metadata.mtime_ns && observation.ctime_ns == metadata.ctime_ns)
    }
    // The issuer rehashed after a timestamp change. Its exact current revision
    // still has to match both the frozen file identity and the local shadow SHA.
    public func matchesIssuedTakeover(_ record: NASObjectRecord) -> Bool {
        let o = record.observation
        return o.usesSHA256Receipt && record.native_id == nativeID && !record.deleted &&
            path.utf8.elementsEqual(o.path.utf8) && kind == "file" &&
            metadata.device == o.device && metadata.inode == o.inode && metadata.size == o.size
    }
    public func matchesInventory(_ entry: NASInventoryEntry) -> Bool {
        guard entry.name == (path as NSString).lastPathComponent, entry.kind == kind,
              entry.device == metadata.device, entry.inode == metadata.inode else { return false }
        return kind == "directory" || (entry.size == metadata.size && entry.mtime_ns == metadata.mtime_ns && entry.ctime_ns == metadata.ctime_ns)
    }
}

public actor PreparedNamespaceStore {
    private let db: SQLiteConnection
    public nonisolated let scope, epoch, rootID, client, sourceSHA256: String
    public nonisolated let importPlan: RebuildImportPlan?
    public nonisolated let isFreshRemoteNamespace: Bool
    public nonisolated let historicalIdentityReview: RebuildHistoricalIdentityReview?
    public nonisolated let reimportMarker: URL
    struct Manifest: Decodable {
        let scope, domain, epoch, rootID, sourceNamespaceSHA256: String
        let preserveResidencyRequired: Bool?
        let freshRemoteNamespace: Bool?
        let legacyJobsImported: Int?
        let sourceReconciliationSHA256, rootIdentity: String?
        let cleanupHoldCount: Int?
        let cleanupHoldSHA256: String?
        let historicalIdentityReview: RebuildHistoricalIdentityReviewDescriptor?
    }
    public init(directory: URL, scope: String, domain: String, client: String) throws {
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: directory.appendingPathComponent("rebuild-source.json")))
        guard manifest.scope == scope, manifest.domain == domain,
              KernelEncoding.validToken(manifest.epoch), KernelEncoding.validHash(manifest.sourceNamespaceSHA256) else { throw KernelError.wrongScope }
        let db = try SQLiteConnection(url: directory.appendingPathComponent("namespace.sqlite"), create: false)
        try db.execute("PRAGMA query_only=ON")
        let identity = try db.rows("SELECT epoch,scope FROM identity WHERE slot=1")
        guard identity == [[manifest.epoch, scope]],
              let root = try db.scalar("SELECT nas_reference FROM namespace WHERE path='' AND native_id=?", [.text(manifest.rootID)]) else { throw KernelError.wrongScope }
        let record = try JSONDecoder().decode(NASObjectRecord.self, from: Data(root.utf8))
        try record.validateReference(scope: scope, client: record.client, objectID: record.id)
        guard record.client == client, record.native_id == manifest.rootID, !record.deleted, record.observation.path.isEmpty else { throw KernelError.conflict }
        self.db = db; self.scope = scope; epoch = manifest.epoch; rootID = manifest.rootID; self.client = record.client; sourceSHA256 = manifest.sourceNamespaceSHA256
        reimportMarker = directory.appendingPathComponent("reimport-epoch.json")
        isFreshRemoteNamespace = manifest.freshRemoteNamespace == true
        if isFreshRemoteNamespace {
            guard manifest.preserveResidencyRequired == false, manifest.legacyJobsImported == 0,
                  manifest.sourceReconciliationSHA256 == nil, manifest.rootIdentity == nil,
                  manifest.cleanupHoldCount == nil, manifest.cleanupHoldSHA256 == nil,
                  manifest.historicalIdentityReview == nil,
                  !FileManager.default.fileExists(atPath: directory.appendingPathComponent("reconciliation.sqlite").path),
                  !FileManager.default.fileExists(atPath: reimportMarker.path) else { throw KernelError.conflict }
        }
        if manifest.preserveResidencyRequired == true {
            guard let hash = manifest.sourceReconciliationSHA256, let root = manifest.rootIdentity else { throw KernelError.invalidInput }
            let plan = try RebuildImportPlan(url: directory.appendingPathComponent("reconciliation.sqlite"), scope: scope, rootIdentity: root, sourceSHA256: hash)
            guard plan.cleanupHoldCount == manifest.cleanupHoldCount, plan.cleanupHoldSHA256 == manifest.cleanupHoldSHA256 else { throw KernelError.conflict }
            importPlan = plan
        } else {
            guard manifest.cleanupHoldCount == nil, manifest.cleanupHoldSHA256 == nil else { throw KernelError.invalidInput }
            importPlan = nil
        }
        let markerURL = directory.appendingPathComponent("reimport-epoch.json")
        let marker: RebuildImportEpoch?
        if FileManager.default.fileExists(atPath: markerURL.path) {
            marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: Data(contentsOf: markerURL))
        } else { marker = nil }
        if let descriptor = manifest.historicalIdentityReview {
            guard manifest.preserveResidencyRequired == true,
                  let root = manifest.rootIdentity, let hash = manifest.sourceReconciliationSHA256,
                  marker?.historicalIdentityReviewSHA256 == descriptor.sha256 else { throw KernelError.wrongScope }
            historicalIdentityReview = try RebuildHistoricalIdentityReview.load(
                url: directory.appendingPathComponent("historical-identity-review.json"), descriptor: descriptor,
                scope: scope, domain: domain, epoch: manifest.epoch, rootIdentity: root, planSHA256: hash)
        } else {
            guard marker?.historicalIdentityReviewSHA256 == nil else { throw KernelError.wrongScope }
            historicalIdentityReview = nil
        }
    }
    public func entry(nativeID: String) throws -> PreparedNamespaceEntry? {
        let rows = try db.rows("SELECT path,parent_path,kind,observation,version_hint,nas_reference FROM namespace WHERE native_id=?", [.text(nativeID)])
        guard let row = rows.first else { return nil }
        guard rows.count == 1, let path = row[0], let kind = row[2], let raw = row[3], let hint = row[4],
              path.isEmpty || KernelEncoding.validPath(path), ["file", "directory"].contains(kind) else { throw KernelError.invalidInput }
        let metadata = try JSONDecoder().decode(PreparedNamespaceEntry.Metadata.self, from: Data(raw.utf8))
        let reference = try row[5].map { try JSONDecoder().decode(NASObjectRecord.self, from: Data($0.utf8)) }
        if let reference {
            try reference.validateReference(scope: scope, client: client, objectID: reference.id)
            guard reference.native_id == nativeID, reference.observation.path == path else { throw KernelError.conflict }
        }
        guard metadata.kind == kind, metadata.device > 0, metadata.inode > 0, metadata.size >= 0 else { throw KernelError.invalidInput }
        return .init(path: path, nativeID: nativeID, kind: kind, versionHint: hint, parentPath: row[1], metadata: metadata, nasReference: reference)
    }
    public func identifiers(paths: [String]) throws -> [(id: String, path: String)] {
        var result: [(id: String, path: String)] = []
        for start in stride(from: 0, to: paths.count, by: 400) {
            let batch = Array(paths[start..<min(start + 400, paths.count)])
            guard batch.allSatisfy({ KernelEncoding.validPath($0) }) else { throw KernelError.invalidInput }
            let rows = try db.rows("SELECT native_id,path FROM namespace WHERE path IN (\(batch.map { _ in "?" }.joined(separator: ",")))", batch.map(SQLValue.text))
            for row in rows {
                guard let id = row[0], let path = row[1] else { throw KernelError.invalidInput }
                result.append((id, path))
            }
        }
        return result
    }

    /// Require the index built from this exact frozen namespace before an
    /// apparent NAS addition may receive a new native identity.
    public func requireUnownedRemoteCandidate(_ observation: NASObjectObservation,
                                              index: PreparedNamespaceIdentityIndex) async throws {
        guard index.scope == scope, index.epoch == epoch, index.sourceSHA256 == sourceSHA256 else { throw KernelError.wrongScope }
        try await index.requireNoPreparedOwner(observation)
    }
}
