import Foundation

/// Evidence from a current local absence and the confirmed native parent.
/// The adapter must reobserve it before remote admission and before projection.
public struct KernelDiscoveryImportEvidence: Codable, Equatable, Sendable {
    public let domainID, rootIdentity, parentID, parentLocalIdentity: String
    public let namespaceSHA256, namespaceEpoch, path: String
    public let eventSequence: Int64
    public init(domainID: String, rootIdentity: String, parentID: String, parentLocalIdentity: String,
                namespaceSHA256: String, namespaceEpoch: String, path: String, eventSequence: Int64) {
        self.domainID = domainID; self.rootIdentity = rootIdentity; self.parentID = parentID; self.parentLocalIdentity = parentLocalIdentity
        self.namespaceSHA256 = namespaceSHA256; self.namespaceEpoch = namespaceEpoch; self.path = path; self.eventSequence = eventSequence
    }
    public func digest() throws -> String { try KernelEncoding.digest(self) }
}
public struct KernelDiscoveryImportIntent: Codable, Equatable, Sendable {
    public let evidence: KernelDiscoveryImportEvidence
    public let request: NASBaselineImport
    public init(evidence: KernelDiscoveryImportEvidence, request: NASBaselineImport) { self.evidence = evidence; self.request = request }
}
public struct KernelDiscoveryPublication: Sendable {
    public let intent: KernelDiscoveryImportIntent
    public let receipt: NASBaselineReceipt
    public let operationID: String
}

extension SyncKernelStore {
    /// The intent is recorded before sending anything to NAS. The original
    /// namespace guard is mandatory and the stored request is reused on retry.
    public func prepareDiscoveryImport(_ intent: KernelDiscoveryImportIntent, local: LocalInventoryResult,
                                       index: PreparedNamespaceIdentityIndex) async throws {
        let e = intent.evidence, r = intent.request
        _ = try r.wireData()
        guard r.scope == scopeID, e.domainID == domainID, e.eventSequence > 0,
              [e.rootIdentity, e.parentID, e.parentLocalIdentity, e.namespaceEpoch].allSatisfy(KernelEncoding.validToken),
              KernelEncoding.validHash(e.namespaceSHA256), index.scope == scopeID, index.epoch == e.namespaceEpoch,
              index.sourceSHA256 == e.namespaceSHA256, r.local_presence == "absent", r.expected.path == e.path,
              r.local_generation == "absence:" + (try e.digest()), r.evidence_digest == (try e.digest()),
              local.status == "absent", local.path == e.path, local.rootIdentity == e.rootIdentity,
              local.identity == nil, local.kind == nil, local.presence == nil else { throw KernelError.conflict }
        try await index.requireNoPreparedOwner(r.expected)
        try db.transaction {
            let payload = try KernelEncoding.encode(intent)
            if let old = try db.scalar("SELECT payload FROM discovery_imports WHERE client=? AND sequence=?", [.text(r.client), .integer(e.eventSequence)]) {
                guard old == payload else { throw KernelError.conflict }; return
            }
            guard let raw = try db.scalar("SELECT payload FROM discovery_inbox WHERE client=? AND sequence=?", [.text(r.client), .integer(e.eventSequence)]) else { throw KernelError.notReady }
            let event = try JSONDecoder().decode(NASDirectoryDiscoveryEvent.self, from: Data(raw.utf8))
            try event.validate()
            guard event.kind == "appeared", let appeared = event.after,
                  [event.directory, event.name].filter({ !$0.isEmpty }).joined(separator: "/") == e.path,
                  appeared.kind == r.expected.kind, appeared.device == r.expected.device, appeared.inode == r.expected.inode else { throw KernelError.conflict }
            guard let rootRaw = try db.scalar("SELECT payload FROM imported_baselines WHERE path=''"),
                  let root = try? JSONDecoder().decode(KernelImportedBaseline.self, from: Data(rootRaw.utf8)),
                  let base = root.observation.namespaceBase, base.epoch == e.namespaceEpoch, base.sourceSHA256 == e.namespaceSHA256,
                  root.observation.rootIdentity == e.rootIdentity else { throw KernelError.conflict }
            let parent = try baselineParent(e.parentID, rootIdentity: e.rootIdentity, clientID: r.client)
            guard parent.record.id == r.parent,
                  [parent.record.observation.path, event.name].filter({ !$0.isEmpty }).joined(separator: "/") == e.path,
                  try objectVersion(r.native_id) == nil,
                  try db.scalar("SELECT object_id FROM object_versions WHERE path=? AND deleted=0", [.text(e.path)]) == nil,
                  try db.scalar("SELECT current_operation FROM objects WHERE id=?", [.text(r.native_id)]) == nil else { throw KernelError.conflict }
            try requireLegacyAccess(objectID: r.native_id, paths: [e.path], includeDescendants: true)
            let op = KernelOperation(id: "discovery-" + (try r.requestDigest()), objectID: r.native_id,
                generation: r.local_generation, action: .publishPlaceholder, parentID: e.parentID, name: event.name,
                contentSHA256: r.expected.kind == "file" ? r.expected.sha256 : nil)
            try requireNativeChangeOrder(op)
            try requireObjectNamespaceOrder(op, source: nil, destination: e.path)
            try db.execute("INSERT INTO discovery_imports(client,sequence,path,native_id,payload) VALUES(?,?,?,?,?)",
                           [.text(r.client), .integer(e.eventSequence), .text(e.path), .text(r.native_id), .text(payload)])
            try db.execute("UPDATE discovery_inbox SET admitted=1 WHERE client=? AND sequence=? AND admitted=0", [.text(r.client), .integer(e.eventSequence)])
            guard db.changes == 1 else { throw KernelError.conflict }
        }
    }

    public func discoveryImport(clientID: String, sequence: Int64) throws -> KernelDiscoveryImportIntent? {
        guard NASObjectWire.token(clientID), sequence > 0 else { throw KernelError.invalidInput }
        guard let raw = try db.scalar("SELECT payload FROM discovery_imports WHERE client=? AND sequence=?", [.text(clientID), .integer(sequence)]) else { return nil }
        return try JSONDecoder().decode(KernelDiscoveryImportIntent.self, from: Data(raw.utf8))
    }

    public func pendingDiscoveryImports(clientID: String, afterSequence: Int64 = 0, limit: Int = 32) throws -> [KernelDiscoveryImportIntent] {
        guard NASObjectWire.token(clientID), afterSequence >= 0, (1...128).contains(limit) else { throw KernelError.invalidInput }
        return try db.rows("SELECT payload FROM discovery_imports WHERE client=? AND receipt IS NULL AND sequence>? ORDER BY sequence LIMIT ?",
                           [.text(clientID), .integer(afterSequence), .integer(Int64(limit))]).map {
            guard let raw = $0[0] else { throw KernelError.schemaMismatch }
            return try JSONDecoder().decode(KernelDiscoveryImportIntent.self, from: Data(raw.utf8))
        }
    }

    /// Receipt and publication enter the same durable outbox as all other
    /// objects. Recheck the current NAS object and local parent/absence before
    /// calling, then recheck again when actually applying the catalog projection.
    @discardableResult
    public func confirmDiscoveryImport(_ intent: KernelDiscoveryImportIntent, receipt: NASBaselineReceipt,
                                       local: LocalInventoryResult, parentLocalIdentity: String,
                                       currentRemote: NASObjectObservation) throws -> String {
        let e = intent.evidence, r = intent.request
        try receipt.validate(for: r)
        guard currentRemote == receipt.object.observation,
              local.path == e.path, local.status == "absent", local.rootIdentity == e.rootIdentity,
              parentLocalIdentity == e.parentLocalIdentity else { throw KernelError.conflict }
        return try db.transaction {
            guard let row = try db.rows("SELECT payload,receipt,operation_id FROM discovery_imports WHERE client=? AND sequence=?", [.text(r.client), .integer(e.eventSequence)]).first,
                  row[0] == (try KernelEncoding.encode(intent)) else { throw KernelError.notReady }
            let encodedReceipt = try KernelEncoding.encode(receipt)
            if let old = row[1], let operation = row[2] { guard old == encodedReceipt else { throw KernelError.conflict }; return operation }
            guard row[1] == nil, row[2] == nil, try objectVersion(r.native_id) == nil,
                  try db.scalar("SELECT object_id FROM object_versions WHERE path=? AND deleted=0", [.text(e.path)]) == nil else { throw KernelError.conflict }
            let parent = try baselineParent(e.parentID, rootIdentity: e.rootIdentity, clientID: r.client)
            guard parent.record.id == r.parent else { throw KernelError.conflict }
            let name = (e.path as NSString).lastPathComponent
            let op = KernelOperation(id: "discovery-" + (try r.requestDigest()), objectID: r.native_id,
                generation: r.local_generation, action: .publishPlaceholder, parentID: e.parentID, name: name,
                contentSHA256: r.expected.kind == "file" ? r.expected.sha256 : nil)
            try requireNativeChangeOrder(op); try requireObjectNamespaceOrder(op, source: nil, destination: e.path)
            let id = try enqueueInTransaction(op, requestAlias: op.id, allowRemotePublication: true)
            let context = KernelPublicationContext(relativePath: e.path, observation: r.expected)
            try context.validate(for: op); try bindPublicationContext(context, operationID: id)
            let commit = RemoteCommitEvidence(operationID: id, requestDigest: try requestDigest(op), remoteID: receipt.object.id,
                revision: receipt.object.revision, contentSHA256: op.contentSHA256)
            try recordCommitAndEnqueueProjection(commit)
            try db.execute("UPDATE discovery_imports SET receipt=?,operation_id=? WHERE client=? AND sequence=?", [.text(encodedReceipt), .text(id), .text(r.client), .integer(e.eventSequence)])
            try saveObjectVersion(.init(record: receipt.object, parentID: e.parentID, localGeneration: r.local_generation, operationID: id))
            if r.expected.kind == "directory" { try registerConfirmedParent(objectID: r.native_id, revision: receipt.object.revision) }
            return id
        }
    }
    public func discoveryPublication(operationID: String) throws -> KernelDiscoveryPublication? {
        guard let row = try db.rows("SELECT payload,receipt FROM discovery_imports WHERE operation_id=?", [.text(operationID)]).first,
              let raw = row[0], let receipt = row[1] else { return nil }
        let intent = try JSONDecoder().decode(KernelDiscoveryImportIntent.self, from: Data(raw.utf8))
        let value = try JSONDecoder().decode(NASBaselineReceipt.self, from: Data(receipt.utf8))
        try value.validate(for: intent.request)
        return .init(intent: intent, receipt: value, operationID: operationID)
    }
}
