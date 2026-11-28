import Foundation

/// A current public native identity plus a protected observation of local bytes.
/// A placeholder is never read to manufacture a local content version.
public struct KernelRemoteLocalEvidence: Codable, Equatable, Sendable {
    public let domainID, rootIdentity, nativeID, path, generation: String
    public let presence: LocalPresence
    public let kind: ObjectKind
    public let protectedPayloadID: String?
    public let expectedCurrentOperationID: String?
    public init(domainID: String, rootIdentity: String, nativeID: String, path: String, generation: String,
                presence: LocalPresence, kind: ObjectKind, protectedPayloadID: String?, expectedCurrentOperationID: String?) {
        self.domainID = domainID; self.rootIdentity = rootIdentity; self.nativeID = nativeID; self.path = path
        self.generation = generation; self.presence = presence; self.kind = kind; self.protectedPayloadID = protectedPayloadID
        self.expectedCurrentOperationID = expectedCurrentOperationID
    }
}
public struct KernelRemotePublication: Sendable {
    public let receipt: NASObjectRefreshReceipt
    public let before, after: NASObjectRecord
    public let local: KernelRemoteLocalEvidence
    public let parentID: String
}

extension SyncKernelStore {
    public func remoteCursor(clientID: String) throws -> Int64 {
        guard NASObjectWire.token(clientID) else { throw KernelError.invalidInput }
        return Int64(try db.scalar("SELECT sequence FROM remote_cursors WHERE client=?", [.text(clientID)]) ?? "0") ?? 0
    }
    /// The durable inbox and cursor advance in one transaction. Local conflicts
    /// never discard a fetched event and cannot block fetching unrelated events.
    public func receiveRemoteChanges(_ page: NASObjectChangePage, clientID: String, limit: Int) throws {
        try page.validate(scope: scopeID, client: clientID, after: page.after, limit: limit)
        try db.transaction {
            let cursor = try remoteCursor(clientID: clientID)
            guard page.after == cursor || (page.after < cursor && page.next <= cursor) else { throw KernelError.conflict }
            for event in page.events {
                let encoded = try KernelEncoding.encode(event)
                if let old = try db.scalar("SELECT payload FROM remote_inbox WHERE client=? AND sequence=?", [.text(clientID), .integer(event.sequence)]) {
                    guard old == encoded else { throw KernelError.conflict }
                } else {
                    guard page.after == cursor else { throw KernelError.conflict }
                    try db.execute("INSERT INTO remote_inbox(client,sequence,payload) VALUES(?,?,?)", [.text(clientID), .integer(event.sequence), .text(encoded)])
                }
            }
            if page.after == cursor {
                try db.execute("INSERT INTO remote_cursors VALUES(?,?) ON CONFLICT(client) DO UPDATE SET sequence=excluded.sequence", [.text(clientID), .integer(page.next)])
            }
        }
    }
    public func pendingRemoteChanges(clientID: String, afterSequence: Int64 = 0, limit: Int = 16) throws -> [NASObjectRefreshReceipt] {
        guard NASObjectWire.token(clientID), afterSequence >= 0, (1...128).contains(limit) else { throw KernelError.invalidInput }
        return try db.rows("SELECT payload FROM remote_inbox WHERE client=? AND admitted=0 AND sequence>? ORDER BY sequence LIMIT ?",
            [.text(clientID), .integer(afterSequence), .integer(Int64(limit))]).map { row in
            guard let raw = row[0] else { throw KernelError.schemaMismatch }
            return try JSONDecoder().decode(NASObjectRefreshReceipt.self, from: Data(raw.utf8))
        }
    }
    /// An import may already have adopted the exact result of an older
    /// directory metadata refresh. Consuming that historical receipt does not
    /// publish anything or acknowledge Finder: the original inbox payload and
    /// the independently validated baseline receipt remain durable evidence.
    /// Moves, replacements, content changes and later local operations are not
    /// covered by this narrow idempotence rule.
    public func resolveRemoteCoveredByBaseline(_ receipt: NASObjectRefreshReceipt) throws -> Bool {
        try receipt.validate()
        guard receipt.request.scope == scopeID, receipt.before.count == 1,
              let old = receipt.before.first, let new = receipt.after.first,
              old.observation.kind == "directory", new.observation.kind == "directory",
              old.id == new.id, old.native_id == new.native_id, old.client == new.client,
              old.parent == new.parent, !old.deleted, !new.deleted,
              old.observation.path == new.observation.path,
              old.observation.device == new.observation.device,
              old.observation.inode == new.observation.inode,
              old.observation.physical_id != nil,
              old.observation.physical_id == new.observation.physical_id,
              old.observation.size == new.observation.size,
              old.observation.sha256 == new.observation.sha256,
              old.observation.md5 == new.observation.md5 else { return false }
        return try db.transaction {
            let client = receipt.request.client
            guard let row = try db.rows("SELECT payload,admitted FROM remote_inbox WHERE client=? AND sequence=?", [.text(client), .integer(receipt.sequence)]).first,
                  row[0] == (try KernelEncoding.encode(receipt)) else { throw KernelError.notReady }
            guard let baseline = try importedBaseline(objectID: new.native_id),
                  baseline.receipt.object == new,
                  let current = try objectVersion(new.native_id), current.record == new,
                  current.parentID == baseline.observation.parentID,
                  current.localGeneration == (baseline.request.legacy_base?.generation ?? baseline.request.local_generation),
                  try objectState(new.native_id) == nil else { return false }
            try baseline.validate(scope: scopeID, domain: domainID)
            if row[1] == "1" { return true }
            guard row[1] == "0" else { throw KernelError.schemaMismatch }
            try db.execute("UPDATE remote_inbox SET admitted=1 WHERE client=? AND sequence=? AND admitted=0", [.text(client), .integer(receipt.sequence)])
            guard db.changes == 1 else { throw KernelError.conflict }
            return true
        }
    }
    public func remotePublication(operationID: String) throws -> KernelRemotePublication? {
        guard let row = try db.rows("SELECT i.payload,p.local_evidence FROM remote_publications p JOIN remote_inbox i ON i.client=p.client AND i.sequence=p.event_sequence WHERE p.operation_id=?", [.text(operationID)]).first,
              let raw = row[0], let evidence = row[1], let operation = try operation(operationID) else { return nil }
        let receipt = try JSONDecoder().decode(NASObjectRefreshReceipt.self, from: Data(raw.utf8))
        let local = try JSONDecoder().decode(KernelRemoteLocalEvidence.self, from: Data(evidence.utf8))
        try receipt.validate()
        guard let index = receipt.before.firstIndex(where: { $0.native_id == operation.objectID }),
              local.nativeID == operation.objectID, operation.action == .publishRemoteChange else { throw KernelError.schemaMismatch }
        return .init(receipt: receipt, before: receipt.before[index], after: receipt.after[index], local: local, parentID: operation.parentID)
    }
    /// Eligible polling candidates are current versions, not historical import
    /// paths. Advancing this scheduling cursor never implies an object is synced.
    public func remoteObservationCandidates(clientID: String, afterID: String = "", limit: Int = 16) throws -> [KernelObjectVersion] {
        guard (1...128).contains(limit) else { throw KernelError.invalidInput }
        return try db.rows("SELECT payload FROM object_versions WHERE deleted=0 AND path<>'' AND object_id>? ORDER BY object_id LIMIT ?", [.text(afterID), .integer(Int64(limit))]).compactMap { row in
            guard let raw = row[0] else { throw KernelError.schemaMismatch }
            let version = try JSONDecoder().decode(KernelObjectVersion.self, from: Data(raw.utf8))
            return version.record.client == clientID ? version : nil
        }
    }
    private func version(remoteID: String) throws -> KernelObjectVersion? {
        guard let raw = try db.scalar("SELECT payload FROM object_versions WHERE remote_id=?", [.text(remoteID)]) else { return nil }
        return try JSONDecoder().decode(KernelObjectVersion.self, from: Data(raw.utf8))
    }
    /// Receiving a page advances its cursor atomically and never backfills or
    /// replaces a past payload. Once this receipt exists, earlier pending rows
    /// can only leave the queue. Decode that immutable prefix outside the writer.
    private func blockedByEarlierRemoteChanges(_ receipt: NASObjectRefreshReceipt, encoded: String, affected: Set<String>) throws -> Bool {
        let client = receipt.request.client
        guard let row = try db.rows("SELECT payload,admitted FROM remote_inbox WHERE client=? AND sequence=?",
                                    [.text(client), .integer(receipt.sequence)]).first,
              row[0] == encoded else { throw KernelError.notReady }
        if row[1] == "1" { return false }
        let directoryTimesOnly = receipt.updatesOnlyDirectoryTimes
        for row in try db.rows("SELECT payload FROM remote_inbox WHERE client=? AND admitted=0 AND sequence<?", [.text(client), .integer(receipt.sequence)]) {
            guard let raw = row[0] else { throw KernelError.schemaMismatch }
            let prior = try JSONDecoder().decode(NASObjectRefreshReceipt.self, from: Data(raw.utf8))
            // A timestamp receipt reserves its own directory, not its subtree.
            // Keep ordering for the same ID/path and for structural changes.
            if directoryTimesOnly && prior.updatesOnlyDirectoryTimes,
               prior.before[0].id != receipt.before[0].id,
               prior.before[0].observation.physical_id != receipt.before[0].observation.physical_id,
               receipt.before[0].observation.path.hasPrefix(prior.before[0].observation.path + "/") { continue }
            let paths = (prior.before + prior.after).map { $0.observation.path }
            if prior.before.contains(where: { affected.contains($0.id) }) || (receipt.before + receipt.after).contains(where: { item in
                paths.contains(where: { path in path == item.observation.path || (!directoryTimesOnly && path.hasPrefix(item.observation.path + "/")) || item.observation.path.hasPrefix(path + "/") })
            }) { return true }
        }
        return false
    }

    /// Publish an authenticated remote version only after observing every
    /// affected local item. It joins the SAME operations/outbox sequence as
    /// uploads; no parallel catalog writer or automatic native ACK is created.
    @discardableResult
    public func admitRemoteChange(_ receipt: NASObjectRefreshReceipt, local: [KernelRemoteLocalEvidence]) throws -> [String] {
        try receipt.validate()
        guard receipt.request.scope == scopeID else { throw KernelError.wrongScope }
        let encoded = try KernelEncoding.encode(receipt)
        let affected = Set(receipt.before.map(\.id))
        let blockedByPrior = try blockedByEarlierRemoteChanges(receipt, encoded: encoded, affected: affected)
        return try db.transaction {
            let client = receipt.request.client
            guard let row = try db.rows("SELECT payload,admitted FROM remote_inbox WHERE client=? AND sequence=?", [.text(client), .integer(receipt.sequence)]).first,
                  row[0] == encoded else { throw KernelError.notReady }
            if row[1] == "1" {
                return try db.rows("SELECT p.operation_id FROM remote_publications p JOIN outbox b ON b.operation_id=p.operation_id WHERE p.client=? AND p.event_sequence=? ORDER BY b.sequence", [.text(client), .integer(receipt.sequence)]).compactMap { $0[0] }
            }
            guard local.count == receipt.before.count, Set(local.map(\.nativeID)).count == local.count,
                  Set(local.map(\.nativeID)) == Set(receipt.before.map(\.native_id)),
                  !receipt.before.contains(where: { $0.observation.path.isEmpty }) else { throw KernelError.invalidInput }
            let proofs = Dictionary(uniqueKeysWithValues: local.map { ($0.nativeID, $0) })
            let directoryTimesOnly = receipt.updatesOnlyDirectoryTimes
            guard !blockedByPrior else { throw KernelError.inFlight }
            var contexts: [String: (KernelRemoteLocalEvidence, String)] = [:]
            for (old, new) in zip(receipt.before, receipt.after) {
                guard let proof = proofs[old.native_id], proof.domainID == domainID,
                      [proof.rootIdentity, proof.generation].allSatisfy(KernelEncoding.validToken),
                      proof.path == old.observation.path, proof.presence != .inaccessible,
                      proof.kind.rawValue == old.observation.kind,
                      let current = try objectVersion(old.native_id), current.record == old,
                      let oldParent = current.parentID else { throw KernelError.conflict }
                _ = try baselineParent(oldParent, rootIdentity: proof.rootIdentity, clientID: client)
                let state = try objectState(old.native_id)
                guard state?.currentOperation == proof.expectedCurrentOperationID,
                      state == nil || (state!.remoteConfirmed && !state!.pendingProjection) else { throw KernelError.inFlight }
                if proof.kind == .file, proof.presence == .materialized {
                    guard let bodyID = proof.protectedPayloadID, let body = try nativePayload(bodyID), body.origin == .localObservation,
                          old.observation.matchesBody(sha256: body.sha256, size: body.byteCount, md5: body.md5) else { throw KernelError.conflict }
                } else { guard proof.protectedPayloadID == nil else { throw KernelError.invalidInput } }
                guard let parent = try version(remoteID: new.parent), !parent.record.deleted,
                      parent.record.client == client, parent.record.observation.kind == "directory" else { throw KernelError.notReady }
                if !affected.contains(new.parent) {
                    _ = try baselineParent(parent.record.native_id, rootIdentity: proof.rootIdentity, clientID: client)
                    let expectedPath = [parent.record.observation.path, (new.observation.path as NSString).lastPathComponent].filter { !$0.isEmpty }.joined(separator: "/")
                    guard new.observation.path == expectedPath else { throw KernelError.conflict }
                }
                contexts[old.native_id] = (proof, parent.record.native_id)
                // A directory event must cover the complete known ledger
                // subtree; a partial event may not move children silently.
                if old.observation.kind == "directory", old.observation.path != new.observation.path {
                    let descendants = try objectDescendants(old.native_id)
                    guard descendants.allSatisfy({ affected.contains($0.record.id) }) else { throw KernelError.conflict }
                }
            }
            // An unbound callback body can arrive before its native intent is
            // journaled. Do not overwrite that gap with a remote publication.
            for row in try db.rows("""
                SELECT json_extract(payload,'$.requestID'), json_extract(payload,'$.origin')
                FROM native_payloads WHERE operation_id IS NULL
                  AND json_extract(payload,'$.origin') IS NOT 'localObservation'
                """) {
                guard let requestID = row[0], row[1] == KernelPayloadOrigin.nativeCallback.rawValue else { throw KernelError.schemaMismatch }
                if proofs[requestID] != nil { throw KernelError.inFlight }
            }
            let ordered = receipt.after.sorted {
                let a = $0.observation.path.split(separator: "/").count, b = $1.observation.path.split(separator: "/").count
                return a == b ? $0.observation.path.utf8.lexicographicallyPrecedes($1.observation.path.utf8) : a < b
            }
            let previous = Dictionary(uniqueKeysWithValues: receipt.before.map { ($0.native_id, $0) })
            var operations: [String] = []
            for new in ordered {
                guard let (proof, parentID) = contexts[new.native_id], let old = previous[new.native_id] else { throw KernelError.invalidInput }
                let id = "remote-" + KernelEncoding.hash(Data((client + "\0" + String(receipt.sequence) + "\0" + new.id).utf8))
                let op = KernelOperation(id: id, objectID: new.native_id, generation: "remote:" + new.revision,
                    action: .publishRemoteChange, parentID: parentID, name: (new.observation.path as NSString).lastPathComponent,
                    expectedRemoteRevision: old.revision, contentSHA256: new.observation.kind == "file" ? new.observation.sha256 : nil)
                try requireNativeChangeOrder(op, includesDescendants: !directoryTimesOnly)
                try requireObjectNamespaceOrder(op, source: old.observation.path, destination: new.observation.path,
                                                includesDescendants: !directoryTimesOnly)
                let operationID = try enqueueInTransaction(op, requestAlias: id, expectedCurrentOperationID: proof.expectedCurrentOperationID, allowRemotePublication: true)
                guard operationID == id else { throw KernelError.conflict }
                let context = KernelPublicationContext(relativePath: new.observation.path, observation: new.observation)
                try bindPublicationContext(context, operationID: id)
                let evidence = RemoteCommitEvidence(operationID: id, requestDigest: try requestDigest(op), remoteID: new.id,
                    revision: new.revision, contentSHA256: op.contentSHA256)
                try recordCommitAndEnqueueProjection(evidence)
                try db.execute("INSERT INTO remote_publications VALUES(?,?,?,?)", [.text(id), .text(client), .integer(receipt.sequence), .text(try KernelEncoding.encode(proof))])
                if let body = proof.protectedPayloadID, let payload = try nativePayload(body) { try retainCapture(payload.captureID, operation: id) }
                try saveObjectVersion(.init(record: new, parentID: parentID, localGeneration: proof.generation, operationID: id))
                if new.observation.kind == "directory" { try registerConfirmedParent(objectID: new.native_id, revision: new.revision) }
                operations.append(id)
            }
            try db.execute("UPDATE remote_inbox SET admitted=1 WHERE client=? AND sequence=?", [.text(client), .integer(receipt.sequence)])
            return operations
        }
    }
}
