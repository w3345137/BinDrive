import Foundation

extension PreparedNamespaceEntry {
    /// A view of immutable preparation evidence at a receipt-proven location.
    public func relocated(to path: String) throws -> PreparedNamespaceEntry {
        guard KernelEncoding.validPath(path), !self.path.isEmpty else { throw KernelError.invalidInput }
        return .init(path: path, nativeID: nativeID, kind: kind, versionHint: versionHint,
                     parentPath: (path as NSString).deletingLastPathComponent,
                     metadata: metadata, nasReference: nasReference)
    }
}

extension SyncKernelStore {
    func namespaceProof(_ version: KernelObjectVersion) throws -> KernelNamespaceBaselineProof? {
        if let proof = version.namespaceBase { return proof }
        return try importedBaseline(objectID: version.record.native_id)?.observation.namespaceBase
    }

    public func initialNamespaceProof(nativeID: String) throws -> KernelNamespaceBaselineProof? {
        guard let version = try objectVersion(nativeID), version.operationID == nil, !version.record.deleted else { return nil }
        if let proof = version.namespaceBase { return proof }
        guard let baseline = try importedBaseline(objectID: nativeID),
              version.record == baseline.receipt.object else { return nil }
        return baseline.observation.namespaceBase
    }

    /// Only completed, digest-bound moves in this namespace can relocate dormant
    /// descendants. Path similarity or the current catalog alone grants nothing.
    public func relocatedNamespacePath(_ original: String, epoch: String, sourceSHA256: String) throws -> String {
        try relocatedNamespacePaths([original], epoch: epoch, sourceSHA256: sourceSHA256)[0]
    }

    /// Resolve a single page against the same ordered move history. Preserve
    /// positions because canonically equivalent names may have different bytes.
    public func relocatedNamespacePaths(_ originals: [String], epoch: String, sourceSHA256: String) throws -> [String] {
        var paths = originals
        for row in try db.rows("SELECT id FROM operations WHERE action='moveRemote' AND state='committed' ORDER BY sequence") {
            guard let id = row[0], let change = try nativeChange(operationID: id),
                  change.original.record.observation.kind == "directory" else { continue }
            let from = change.original.record.observation.path
            guard !from.isEmpty else { continue }
            let affected = paths.indices.filter { paths[$0].hasPrefix(from + "/") }
            guard !affected.isEmpty,
                  let proof = try namespaceProof(change.original),
                  proof.epoch == epoch, proof.sourceSHA256 == sourceSHA256 else { continue }
            guard let request = try boundObjectMutation(operationID: id), request.action == "move",
                  request.object_id == change.original.record.id,
                  request.expected_revision == change.original.record.revision,
                  let receipt = try objectMutationReceipt(operationID: id) else { throw KernelError.unverifiedReceipt }
            try receipt.validate(for: request)
            guard !receipt.object.deleted, receipt.object.observation.kind == "directory",
                  receipt.object.observation.path == change.relativePath else { throw KernelError.unverifiedReceipt }
            for index in affected { paths[index] = change.relativePath + paths[index].dropFirst(from.count) }
        }
        return paths
    }
}

extension SyncKernelStore {
    /// Independent File Provider callbacks can prepare the same ancestor.
    /// Reuse the saved decision only when all evidence and request fields match.
    public func prepareNamespaceBaselineImport(_ intent: KernelBaselineIntent, online: Bool = false) throws -> KernelBaselineIntent {
        try db.transaction {
            if online { try requireOnlineNamespaceBaselineClear(intent) }
            return try prepareNamespaceBaselineImportInTransaction(intent)
        }
    }

    // Call in the same transaction as intent creation or receipt adoption.
    // An unrelated upload may continue while this exact cloud file is bound.
    func requireOnlineNamespaceBaselineClear(_ intent: KernelBaselineIntent) throws {
        try requireOnlineNamespaceBaselinesClear([intent])
    }

    func requireOnlineNamespaceBaselinesClear(_ intents: [KernelBaselineIntent]) throws {
        let parameters = Array(repeating: "?", count: intents.count).joined(separator: ",")
        guard try db.scalar("""
            SELECT 1 FROM native_payloads WHERE operation_id IS NULL AND response IS NULL
              AND json_extract(payload,'$.origin')='nativeCallback'
              AND json_extract(payload,'$.requestID') IN (\(parameters)) LIMIT 1
            """, intents.map { .text($0.request.native_id) }) == nil else { throw KernelError.inFlight }
        let candidates = try intents.map(onlineNamespaceCandidate)
        try requireObjectNamespaceOrder(candidates, baseline: true)
    }

    private func onlineNamespaceCandidate(_ intent: KernelBaselineIntent) throws -> (KernelOperation, String?, String) {
        let request = intent.request
        guard intent.observation.namespaceBase != nil, intent.observation.local.kind == .file,
              intent.observation.local.presence == .placeholder,
              intent.observation.protectedPayloadID == nil, intent.observation.nativeCallbackPayloadID == nil,
              let parentID = intent.observation.parentID else { throw KernelError.invalidInput }
        guard try objectState(request.native_id) == nil else { throw KernelError.inFlight }
        let candidate = KernelOperation(id: request.decision, objectID: request.native_id, generation: request.local_generation,
            action: .publishRemoteChange, parentID: parentID, name: (request.expected.path as NSString).lastPathComponent)
        return (candidate, nil, request.expected.path)
    }

    /// Persist the complete selected set before dispatch. A failed group
    /// leaves no partially prepared intents; callers can isolate a conflict.
    public func prepareNamespaceBaselineIntents(_ intents: [KernelBaselineIntent], online: Bool = false) throws -> [KernelBaselineIntent] {
        guard (1...64).contains(intents.count),
              Set(intents.map(\.request.native_id)).count == intents.count else { throw KernelError.invalidInput }
        return try db.transaction {
            if online { try requireOnlineNamespaceBaselinesClear(intents) }
            return try intents.map(prepareNamespaceBaselineImportInTransaction)
        }
    }

    private func prepareNamespaceBaselineImportInTransaction(_ intent: KernelBaselineIntent) throws -> KernelBaselineIntent {
        guard intent.observation.namespaceBase != nil else { throw KernelError.invalidInput }
        try intent.validate(scope: scopeID, domain: domainID)
        let id = intent.request.native_id
        try requireLegacyAccess(objectID: id, paths: [intent.request.expected.path], includeDescendants: false)
        guard let saved = try baselineIntent(objectID: id) else {
            try prepareBaselineImportInTransaction(intent)
            return intent
        }
        if saved.observation == intent.observation, saved.request == intent.request.usingDecision(saved.request.decision) {
            return saved
        }
        try relocatePendingNamespaceImportInTransaction(from: saved, to: intent)
        return intent
    }

    /// Preserve an obsolete intent, then conditionally replace only its path
    /// binding. This does not acknowledge any import or mutate a remote file.
    public func relocatePendingNamespaceImport(from old: KernelBaselineIntent, to new: KernelBaselineIntent) throws {
        try new.validate(scope: scopeID, domain: domainID)
        try db.transaction { try relocatePendingNamespaceImportInTransaction(from: old, to: new) }
    }

    private func relocatePendingNamespaceImportInTransaction(from old: KernelBaselineIntent, to new: KernelBaselineIntent) throws {
        guard let proof = old.observation.namespaceBase,
              new.observation.namespaceBase == proof,
              old.observation.rootIdentity == new.observation.rootIdentity,
              old.observation.parentID == new.observation.parentID,
              old.observation.protectedPayloadID == nil, new.observation.protectedPayloadID == nil,
              old.observation.nativeCallbackPayloadID == nil, new.observation.nativeCallbackPayloadID == nil,
              old.request.local_presence == "placeholder", new.request.local_presence == "placeholder",
              old.request.legacy_base == nil, new.request.legacy_base == nil,
              old.request.expected_revision == nil, new.request.expected_revision == nil,
              old.request.scope == new.request.scope, old.request.client == new.request.client,
              old.request.native_id == new.request.native_id, old.request.parent == new.request.parent,
              old.request.local_generation == new.request.local_generation,
              old.request.local_sha256 == new.request.local_sha256,
              old.request.decision != new.request.decision,
              old.request.expected.path != new.request.expected.path else { throw KernelError.conflict }
        let prior = old.request.expected, fresh = new.request.expected
        guard prior.kind == "file", prior.physical_id != nil,
              NASObjectObservation(path: fresh.path, kind: prior.kind, device: prior.device, inode: prior.inode,
                size: prior.size, mtime_ns: prior.mtime_ns, ctime_ns: prior.ctime_ns,
                sha256: prior.sha256, md5: prior.md5, physical_id: prior.physical_id, digest_version: prior.digest_version) == fresh else { throw KernelError.conflict }
        guard try baselineIntent(objectID: old.request.native_id) == old,
              try importedBaseline(objectID: old.request.native_id) == nil,
              try objectVersion(old.request.native_id) == nil,
              try objectState(old.request.native_id) == nil,
              try relocatedNamespacePath(prior.path, epoch: proof.epoch, sourceSHA256: proof.sourceSHA256) == fresh.path else { throw KernelError.conflict }
        try db.execute("CREATE TABLE IF NOT EXISTS relocated_baseline_intents(decision TEXT PRIMARY KEY,payload TEXT NOT NULL)")
        try db.execute("INSERT INTO relocated_baseline_intents VALUES(?,?)", [.text(old.request.decision), .text(try KernelEncoding.encode(old))])
        try db.execute("UPDATE baseline_intents SET payload=? WHERE object_id=?", [.text(try KernelEncoding.encode(new)), .text(new.request.native_id)])
    }
}
