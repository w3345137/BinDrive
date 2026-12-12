import Foundation

/// Mutable current version; the original import receipt remains immutable.
public struct KernelObjectVersion: Codable, Equatable, Sendable {
    public let record: NASObjectRecord
    public let parentID: String?
    public let localGeneration: String
    public let operationID: String?
    public let namespaceBase: KernelNamespaceBaselineProof?
    public init(record: NASObjectRecord, parentID: String?, localGeneration: String, operationID: String?,
                namespaceBase: KernelNamespaceBaselineProof? = nil) {
        self.namespaceBase = namespaceBase
        self.record = record; self.parentID = parentID; self.localGeneration = localGeneration; self.operationID = operationID
    }
}

extension NASObjectRecord {
    public func relocating(path: String, parent: String? = nil, revision: String? = nil, deleted: Bool? = nil) -> NASObjectRecord {
        .init(id: id, client: client, native_id: native_id, parent: parent ?? self.parent, revision: revision ?? self.revision,
            observation: .init(path: path, kind: observation.kind, device: observation.device, inode: observation.inode,
                size: observation.size, mtime_ns: observation.mtime_ns, ctime_ns: observation.ctime_ns,
                sha256: observation.sha256, md5: observation.md5, physical_id: observation.physical_id, digest_version: observation.digest_version), deleted: deleted ?? self.deleted)
    }
}

extension SyncKernelStore {
    /// The caller has verified the current Finder domain and pinned volume.
    /// Keep the mount change in this session and the original evidence intact.
    public func permitBaselineRootDeviceChange(rootID: String, currentIdentity: String, remoteRoot: NASObjectRecord) throws {
        guard let root = try importedBaseline(objectID: rootID),
              let version = try objectVersion(rootID), version.parentID == nil,
              version.record == remoteRoot, root.receipt.object == remoteRoot,
              remoteRoot.native_id == rootID, !remoteRoot.deleted, remoteRoot.parent.isEmpty,
              remoteRoot.observation.path.isEmpty, remoteRoot.observation.kind == "directory",
              try objectState(rootID) == nil else { throw KernelError.conflict }
        try root.validate(scope: scopeID, domain: domainID)
        let old = root.observation.rootIdentity
        if old == currentIdentity { return }
        guard Self.rootDeviceNumberChanged(old, currentIdentity) else { throw KernelError.conflict }
        verifiedBaselineRootMount = (remoteRoot, root.receipt.request_digest, currentIdentity)
    }

    private static func rootDeviceNumberChanged(_ original: String, _ current: String) -> Bool {
        let old = original.split(separator: ";", omittingEmptySubsequences: false)
        let new = current.split(separator: ";", omittingEmptySubsequences: false)
        guard old.count == 3, new.count == 3,
              old[0].hasPrefix("dev="), new[0].hasPrefix("dev="),
              let oldDevice = Int32(old[0].dropFirst(4)), let newDevice = Int32(new[0].dropFirst(4)),
              oldDevice > 0, newDevice > 0, oldDevice != newDevice,
              old[1] == new[1], old[1].hasPrefix("ino="),
              let inode = UInt64(old[1].dropFirst(4)), inode > 0,
              old[2] == new[2], old[2].hasPrefix("birth=") else { return false }
        let birth = old[2].dropFirst(6).split(separator: ".", omittingEmptySubsequences: false)
        return birth.count == 2 && (Int64(birth[0]) ?? 0) > 0
            && Int64(birth[1]).map { (0..<1_000_000_000).contains($0) } == true
    }

    /// A directory may originate from an imported baseline or a committed v2
    /// create. Walk its current ancestry to the verified root instead of
    /// requiring a historical import receipt for every newly created parent.
    public func baselineParent(_ nativeID: String, rootIdentity: String, clientID: String) throws -> KernelObjectVersion {
        guard let requested = try objectVersion(nativeID) else { throw KernelError.notReady }
        var current = requested, visited = Set<String>()
        while true {
            let record = current.record
            guard visited.insert(record.native_id).inserted, visited.count <= 1024,
                  !record.deleted, record.client == clientID, record.observation.kind == "directory" else { throw KernelError.conflict }
            if let state = try objectState(record.native_id) {
                guard state.remoteConfirmed, !state.pendingProjection else { throw KernelError.inFlight }
            }
            if let parentID = current.parentID {
                guard !record.observation.path.isEmpty, let parent = try objectVersion(parentID),
                      record.parent == parent.record.id,
                      [parent.record.observation.path, (record.observation.path as NSString).lastPathComponent].filter({ !$0.isEmpty }).joined(separator: "/") == record.observation.path else { throw KernelError.conflict }
                current = parent
            } else {
                guard record.observation.path.isEmpty, record.parent.isEmpty,
                      let root = try importedBaseline(objectID: record.native_id) else { throw KernelError.conflict }
                if root.observation.rootIdentity != rootIdentity {
                    guard let mount = verifiedBaselineRootMount, mount.identity == rootIdentity,
                          mount.record == record, mount.receiptDigest == root.receipt.request_digest,
                          root.receipt.object == record else { throw KernelError.conflict }
                }
                return requested
            }
        }
    }
    /// Resolve the original Finder create and today's head in one read snapshot.
    /// A row with pending work or conflicting ownership must never imply absence.
    public func publishedDirectoryCreation(requestID: String, objectID: String, resumingOriginal: Bool = false) throws -> NASObjectRecord? {
        let alias = "creation-request:" + requestID + ":directory"
        let observed = "rebuild-native-callback:" + KernelEncoding.hash(Data(requestID.utf8))
        let rows = try db.rows("""
            SELECT a.operation_id, x.current_operation, c.object_id, r.payload, h.state,
                   b.delivered, v.payload, observed.operation_id, c.state
              FROM (SELECT 1)
              LEFT JOIN aliases a ON a.request_id=?
              LEFT JOIN objects x ON x.id=?
              LEFT JOIN operations c ON c.id=a.operation_id AND c.action='createDirectory'
              LEFT JOIN object_receipts r ON r.operation_id=c.id
              LEFT JOIN operations h ON h.id=x.current_operation
              LEFT JOIN outbox b ON b.operation_id=h.id
              LEFT JOIN object_versions v ON v.object_id=x.id
              LEFT JOIN aliases observed ON observed.request_id=?
            """, [.text(alias), .text(objectID), .text(observed)])
        guard let row = rows.first else { throw KernelError.notReady }
        if row[0] == nil && row[1] == nil && row[7] == nil { return nil }
        // An ordinary callback can resume its own unfinished create through the normal executor.
        if resumingOriginal, let original = row[0], row[1] == original, row[2] == objectID,
           row[7] == nil, row[8] != "committed" || row[5] != "1" { return nil }
        guard let original = row[0], row[2] == objectID, let receiptJSON = row[3],
              row[4] == "committed", row[5] == "1", let versionJSON = row[6],
              row[7] == nil || row[7] == original else { throw KernelError.notReady }
        let receipt = try JSONDecoder().decode(NASObjectMutationReceipt.self, from: Data(receiptJSON.utf8))
        let head = try JSONDecoder().decode(KernelObjectVersion.self, from: Data(versionJSON.utf8)).record
        guard receipt.operation == original, !receipt.object.deleted, receipt.object.native_id == objectID,
              head.native_id == objectID, head.id == receipt.object.id, head.observation.kind == "directory"
        else { throw KernelError.unverifiedReceipt }
        return head
    }

    public func objectVersion(_ nativeID: String) throws -> KernelObjectVersion? {
        guard let raw = try db.scalar("SELECT payload FROM object_versions WHERE object_id=?", [.text(nativeID)]) else { return nil }
        return try JSONDecoder().decode(KernelObjectVersion.self, from: Data(raw.utf8))
    }
    public func liveObjectVersion(path: String) throws -> KernelObjectVersion? {
        guard KernelEncoding.validPath(path) else { throw KernelError.invalidInput }
        guard let raw = try db.scalar("SELECT payload FROM object_versions WHERE path=? AND deleted=0", [.text(path)]) else { return nil }
        return try JSONDecoder().decode(KernelObjectVersion.self, from: Data(raw.utf8))
    }
    func saveObjectVersion(_ version: KernelObjectVersion) throws {
        let record = version.record
        try db.execute("INSERT INTO object_versions VALUES(?,?,?,?,?) ON CONFLICT(object_id) DO UPDATE SET remote_id=excluded.remote_id,path=excluded.path,deleted=excluded.deleted,payload=excluded.payload",
            [.text(record.native_id), .text(record.id), .text(record.observation.path), .integer(record.deleted ? 1 : 0), .text(try KernelEncoding.encode(version))])
    }
    public func objectDescendants(_ nativeID: String) throws -> [KernelObjectVersion] {
        guard let root = try objectVersion(nativeID), root.record.observation.kind == "directory", !root.record.deleted else { throw KernelError.notReady }
        let path = root.record.observation.path
        let rows = path.isEmpty ? try db.rows("SELECT payload FROM object_versions WHERE deleted=0 AND path<>'' ORDER BY path") :
            try db.rows("SELECT payload FROM object_versions WHERE deleted=0 AND path>=? AND path<? ORDER BY path", [.text(path + "/"), .text(path + "0")])
        return try rows.map { row in
            guard let raw = row[0] else { throw KernelError.schemaMismatch }
            return try JSONDecoder().decode(KernelObjectVersion.self, from: Data(raw.utf8))
        }
    }
    public func boundObjectMutation(operationID: String) throws -> NASObjectMutation? {
        guard let raw = try db.scalar("SELECT payload FROM transport_bindings WHERE operation_id=? AND protocol='object-v2'", [.text(operationID)]) else { return nil }
        return try JSONDecoder().decode(NASObjectMutation.self, from: Data(raw.utf8))
    }
    public func deletedObjectVersions(operationID: String) throws -> [KernelObjectVersion] {
        try db.rows("SELECT payload FROM object_versions WHERE deleted=1").compactMap { row in
            guard let raw = row[0] else { throw KernelError.schemaMismatch }
            let value = try JSONDecoder().decode(KernelObjectVersion.self, from: Data(raw.utf8))
            return value.operationID == operationID ? value : nil
        }
    }
    public func objectMutationReceipt(operationID: String) throws -> NASObjectMutationReceipt? {
        guard let raw = try db.scalar("SELECT payload FROM object_receipts WHERE operation_id=?", [.text(operationID)]) else { return nil }
        return try JSONDecoder().decode(NASObjectMutationReceipt.self, from: Data(raw.utf8))
    }

    /// One unresolved mutation per object, with parent/subtree ordering in the
    /// same ledger used by native ingress, background work, leases and outbox.
    @discardableResult
    public func admitObjectMutation(_ operation: KernelOperation, clientID: String, requestAlias: String,
                                    payloadID: String? = nil, context: KernelPublicationContext,
                                    expectedCurrentOperationID: String?, nativeIdentity: KernelNativeIdentityBinding? = nil) throws -> String {
        try db.transaction {
            try admitObjectMutationInTransaction(operation, clientID: clientID, requestAlias: requestAlias,
                payloadID: payloadID, context: context, expectedCurrentOperationID: expectedCurrentOperationID, nativeIdentity: nativeIdentity)
        }
    }

    /// Caller owns the single SQLite writer transaction.
    func admitObjectMutationInTransaction(_ operation: KernelOperation, clientID: String, requestAlias: String,
                                          payloadID: String?, context: KernelPublicationContext,
                                          expectedCurrentOperationID: String?, nativeIdentity: KernelNativeIdentityBinding?) throws -> String {
        try operation.validate(); try context.validate(for: operation)
            if let nativeIdentity {
                guard nativeIdentity.nativeID == operation.objectID,
                      [.uploadNew, .createDirectory].contains(operation.action) else { throw KernelError.invalidInput }
                try bindNativeIdentityInTransaction(nativeIdentity)
            }
            let action: String
            switch operation.action {
            case .uploadNew: action = "create-file"
            case .createDirectory: action = "create-directory"
            case .uploadChange: action = "replace"
            case .moveRemote: action = "move"
            case .deleteRemote: action = "delete"
            case .setRemoteMTime: action = "set-mtime"
            default: throw KernelError.invalidInput
            }
            let payload: KernelNativePayload?
            if let payloadID {
                guard let body = try nativePayload(payloadID), body.captureID == operation.captureID,
                      body.sha256 == operation.contentSHA256, body.byteCount == context.byteCount, body.md5 == context.md5,
                      [.uploadNew, .uploadChange].contains(operation.action) else { throw KernelError.invalidInput }
                payload = body
            } else {
                guard ![ReconciliationAction.uploadNew, .uploadChange].contains(operation.action) else { throw KernelError.invalidInput }
                payload = nil
            }
            if let conflict = context.rebuildConflict {
                guard let payload, payload.origin == .nativeCallback, payload.requestID == conflict.requestID,
                      let nativeIdentity, nativeIdentity.rootIdentity == conflict.rootIdentity,
                      nativeIdentity.localIdentity == conflict.localIdentity,
                      operation.name == (try RebuildConflictName.make(originalName: (conflict.sourcePath as NSString).lastPathComponent,
                                                                      scope: scopeID, requestID: conflict.requestID)) else { throw KernelError.conflict }
            }
            if let existing = try db.scalar("SELECT id FROM operations WHERE work_digest=?", [.text(try operation.workDigest())]) {
                guard let bound = try boundObjectMutation(operationID: existing), bound.client == clientID,
                      try publicationContext(operationID: existing)?.acceptsRetry(context) == true else { throw KernelError.conflict }
                let id = try enqueueInTransaction(operation, requestAlias: requestAlias, expectedCurrentOperationID: expectedCurrentOperationID)
                try attachObjectPayload(payload?.id, operationID: id); return id
            }
            if let conflict = context.rebuildConflict {
                guard let payload, let original = try objectVersion(conflict.originalObjectID), !original.record.deleted,
                      original.record.client == clientID, original.record.revision == conflict.originalRevision,
                      original.record.observation.path == conflict.sourcePath, original.parentID == operation.parentID,
                      original.record.observation.kind == "file", original.record.observation.sha256 != payload.sha256 else { throw KernelError.conflict }
            }
            try requireNativeChangeOrder(operation)
            if let state = try objectState(operation.objectID) {
                guard state.currentOperation == expectedCurrentOperationID, state.remoteConfirmed, !state.pendingProjection else { throw KernelError.inFlight }
            } else { guard expectedCurrentOperationID == nil else { throw KernelError.conflict } }
            let before = try objectVersion(operation.objectID)
            if action.hasPrefix("create-") {
                guard before == nil, operation.expectedRemoteRevision == nil else { throw KernelError.conflict }
            } else {
                guard let before, !before.record.deleted, !before.record.observation.path.isEmpty,
                      before.record.client == clientID, before.record.revision == operation.expectedRemoteRevision else { throw KernelError.conflict }
            }
            guard let parent = try objectVersion(operation.parentID), !parent.record.deleted,
                  parent.record.observation.kind == "directory", parent.record.client == clientID else { throw KernelError.notReady }
            let path = [parent.record.observation.path, operation.name].filter { !$0.isEmpty }.joined(separator: "/")
            guard path == context.relativePath else { throw KernelError.conflict }
            if action.hasPrefix("create-") {
                // NAS can distinguish names which Finder presents as equal.
                // Check all committed siblings as well as the in-flight
                // reservation below, before sending a new create.
                let siblings = try db.rows("SELECT path FROM object_versions WHERE deleted=0 AND json_extract(payload,'$.parentID')=?", [.text(operation.parentID)])
                for row in siblings {
                    guard let sibling = row.first ?? nil else { throw KernelError.schemaMismatch }
                    let siblingName = (sibling as NSString).lastPathComponent
                    if RebuildPublicationGate.key(siblingName) == RebuildPublicationGate.key(operation.name) { throw KernelError.conflict }
                }
            }
            if let parentState = try objectState(operation.parentID) {
                guard parentState.remoteConfirmed, !parentState.pendingProjection else { throw KernelError.inFlight }
            }
            if action == "replace" || action == "delete" || action == "set-mtime" {
                guard before?.record.observation.path == path, before?.parentID == operation.parentID else { throw KernelError.conflict }
            }
            if action == "set-mtime", before?.record.observation.kind != "file" { throw KernelError.conflict }
            if action == "move", let before, before.record.observation.kind == "directory" {
                guard !path.hasPrefix(before.record.observation.path + "/") else { throw KernelError.conflict }
            }
            if action == "move" || action == "delete" || action == "set-mtime" {
                guard let before, context.byteCount == before.record.observation.size,
                      context.md5 == before.record.observation.legacyMD5,
                      context.receiptSHA256 == (before.record.observation.usesSHA256Receipt ? before.record.observation.sha256 : nil) else { throw KernelError.conflict }
            }
            try requireObjectNamespaceOrder(operation, source: before?.record.observation.path, destination: path)
            var treeDigest: String?
            if action == "delete", let before, before.record.observation.kind == "directory" {
                treeDigest = try NASObjectTreeDigest.digest(root: before.record, records: [before.record] + objectDescendants(operation.objectID).map(\.record))
            }
            let id = try enqueueInTransaction(operation, requestAlias: requestAlias, expectedCurrentOperationID: expectedCurrentOperationID)
            let request = NASObjectMutation(scope: scopeID, client: clientID, operation: id, action: action, nativeID: operation.objectID,
                expectedRevision: operation.expectedRemoteRevision ?? "", parent: action == "delete" ? "" : parent.record.id,
                name: action == "delete" ? "" : operation.name, sha256: operation.contentSHA256 ?? "",
                size: payload?.byteCount ?? 0, expectedTreeDigest: treeDigest, mtimeNS: operation.requestedMTimeNS)
            _ = try request.wireData()
            try db.execute("INSERT INTO transport_bindings VALUES(?,'object-v2',?)", [.text(id), .text(try KernelEncoding.encode(request))])
            try bindPublicationContext(context, operationID: id)
            try attachObjectPayload(payload?.id, operationID: id)
            return id
    }
    private func attachObjectPayload(_ payloadID: String?, operationID: String) throws {
        guard let payloadID else { return }
        if let old = try db.scalar("SELECT operation_id FROM native_payloads WHERE id=?", [.text(payloadID)]), old != operationID { throw KernelError.conflict }
        try db.execute("UPDATE native_payloads SET operation_id=? WHERE id=?", [.text(operationID), .text(payloadID)])
    }
    func requireObjectNamespaceOrder(_ candidate: KernelOperation, source: String?, destination: String,
                                     baseline: Bool = false, includesDescendants: Bool = true) throws {
        try requireObjectNamespaceOrder([(candidate, source, destination)], baseline: baseline,
                                        includesDescendants: includesDescendants)
    }

    // All candidates belong to one transaction. Read each reservation and
    // outstanding operation once, including its current object path.
    func requireObjectNamespaceOrder(_ candidates: [(operation: KernelOperation, source: String?, destination: String)],
                                     baseline: Bool, includesDescendants: Bool = true) throws {
        func overlaps(_ left: String, _ right: String) -> Bool {
            let a = baseline ? RebuildPublicationGate.key(left) : left
            let b = baseline ? RebuildPublicationGate.key(right) : right
            return a == b || a.hasPrefix(b + "/") || (includesDescendants && b.hasPrefix(a + "/"))
        }
        // A discovery intent reserves its destination before the remote
        // receipt creates an operation. Native callbacks and independent
        // workers must observe the same reservation in this transaction.
        for row in try db.rows("""
            SELECT d.path,d.native_id FROM discovery_imports d
            LEFT JOIN outbox b ON b.operation_id=d.operation_id
            WHERE d.receipt IS NULL OR b.delivered IS NULL OR b.delivered=0
            """) {
            guard let reserved = row[0], let owner = row[1] else { throw KernelError.schemaMismatch }
            for (candidate, source, destination) in candidates {
                if candidate.action == .publishPlaceholder && candidate.objectID == owner && source == nil && destination == reserved { continue }
                if overlaps(destination, reserved) || source.map({ overlaps($0, reserved) }) == true { throw KernelError.inFlight }
            }
        }
        for row in try db.rows("SELECT o.payload,c.payload FROM operations o LEFT JOIN publication_contexts c ON c.operation_id=o.id WHERE o.state NOT IN ('committed','archived')") {
            guard let raw = row[0] else { throw KernelError.schemaMismatch }
            let prior = try JSONDecoder().decode(KernelOperation.self, from: Data(raw.utf8))
            // Different native identities can otherwise race to create the
            // same Finder-visible name before either one has a remote version.
            // Hold the later admission in the same transaction; a server-side
            // no-replace result alone cannot resolve ownership on the Mac.
            if [.uploadNew, .createDirectory].contains(prior.action), candidates.contains(where: { candidate in
                (baseline || [.uploadNew, .createDirectory].contains(candidate.operation.action)) &&
                    candidate.operation.parentID == prior.parentID &&
                    RebuildPublicationGate.key(candidate.operation.name) == RebuildPublicationGate.key(prior.name)
            }) { throw KernelError.inFlight }
            let ordered = candidates.filter {
                [.moveRemote, .deleteRemote].contains(prior.action) ||
                    [.moveRemote, .deleteRemote, .publishRemoteChange, .publishPlaceholder].contains($0.operation.action)
            }
            guard !ordered.isEmpty else { continue }
            guard let rawContext = row[1] else { throw KernelError.inFlight }
            let context = try JSONDecoder().decode(KernelPublicationContext.self, from: Data(rawContext.utf8))
            let priorPaths = [context.relativePath, try objectVersion(prior.objectID)?.record.observation.path].compactMap { $0 }
            for (_, source, destination) in ordered {
                if priorPaths.contains(where: { path in
                    overlaps(destination, path) || source.map { overlaps($0, path) } == true
                }) { throw KernelError.inFlight }
            }
        }
    }

    /// Record an authenticated, already committed delete of a frozen legacy tree.
    /// The caller checks the Finder domain, local absence and protected bodies.
    /// Admission and publication share one transaction; no sender can lease this work.
    public func receiveCommittedDirectoryDeletion(request: NASObjectMutation, receipt: NASObjectMutationReceipt,
                                                  prior: [NASObjectRecord], parentID: String, rootIdentity: String) throws {
        guard request.scope == scopeID else { throw KernelError.wrongScope }
        try receipt.validateDirectoryDeletion(for: request, prior: prior)
        let head = receipt.object
        let path = head.observation.path
        let id = request.operation
        let nativeIDs = Set(prior.map(\.native_id))
        let parents = Dictionary(uniqueKeysWithValues: prior.map { ($0.id, $0.native_id) })
        try db.transaction {
            if let existing = try objectMutationReceipt(operationID: id) {
                guard existing == receipt, try boundObjectMutation(operationID: id) == request,
                      try publication(operationID: id) != nil else { throw KernelError.conflict }
                return
            }
            let parent = try baselineParent(parentID, rootIdentity: rootIdentity, clientID: request.client)
            guard parent.record.id == head.parent,
                  parent.record.observation.path == (path as NSString).deletingLastPathComponent else { throw KernelError.conflict }
            let generation = "remote:" + head.revision
            let operation = KernelOperation(id: id, objectID: head.native_id, generation: generation,
                action: .deleteRemote, parentID: parentID, name: (path as NSString).lastPathComponent,
                expectedRemoteRevision: request.expected_revision)
            try requireNativeChangeOrder(operation)
            try requireObjectNamespaceOrder(operation, source: path, destination: path, baseline: true)
            try requireLegacyAccess(objectID: head.native_id, paths: [path], includeDescendants: true)
            let existingHeads = try db.rows("""
                SELECT object_id FROM object_versions WHERE deleted=0 AND path=?
                UNION ALL
                SELECT object_id FROM object_versions WHERE deleted=0 AND path>=? AND path<?
                """,
                                            [.text(path), .text(path + "/"), .text(path + "0")])
            guard existingHeads.allSatisfy({ $0[0].map(nativeIDs.contains) == true }) else { throw KernelError.conflict }
            for row in try db.rows("SELECT json_extract(payload,'$.requestID') FROM native_payloads WHERE operation_id IS NULL AND json_extract(payload,'$.origin') IS NOT 'localObservation'") {
                guard let requestID = row[0], !nativeIDs.contains(requestID) else { throw KernelError.inFlight }
            }
            for record in prior {
                let nativeID = record.native_id
                guard try objectState(nativeID) == nil else { throw KernelError.inFlight }
                if let current = try objectVersion(nativeID), current.record != record { throw KernelError.conflict }
                try requireLegacyAccess(objectID: nativeID, paths: [], includeDescendants: false)
            }
            guard try enqueueInTransaction(operation, requestAlias: id) == id else { throw KernelError.conflict }
            try bindPublicationContext(.init(relativePath: path, observation: head.observation), operationID: id)
            try db.execute("INSERT INTO transport_bindings VALUES(?,'object-v2',?)", [.text(id), .text(try KernelEncoding.encode(request))])
            try db.execute("INSERT INTO object_receipts VALUES(?,?)", [.text(id), .text(try KernelEncoding.encode(receipt))])
            for original in prior {
                let isRoot = original.id == head.id
                let deleted = isRoot ? head : original.relocating(path: original.observation.path, revision: head.revision, deleted: true)
                guard let nativeParent = isRoot ? parentID : parents[original.parent] else { throw KernelError.conflict }
                try saveObjectVersion(.init(record: deleted, parentID: nativeParent, localGeneration: generation, operationID: id))
                if original.observation.kind == "directory" { try invalidateParent(objectID: original.native_id) }
            }
            try recordCommitAndEnqueueProjection(.init(operationID: id, requestDigest: requestDigest(operation),
                remoteID: head.id, revision: head.revision, contentSHA256: nil))
        }
    }

    public func confirmObjectMutation(_ lease: KernelLease, receipt: NASObjectMutationReceipt) throws {
        try db.transaction {
            _ = try verify(lease, states: ["sent", "checking"])
            guard let request = try boundObjectMutation(operationID: lease.operation.id) else { throw KernelError.notReady }
            try receipt.validate(for: request)
            let prior = try objectVersion(lease.operation.objectID)
            if request.action.hasPrefix("create-") { guard prior == nil else { throw KernelError.conflict } }
            else {
                guard let prior, prior.record.id == receipt.object.id, !prior.record.deleted,
                      prior.record.revision == request.expected_revision else { throw KernelError.conflict }
                if request.action == "move" || request.action == "delete" || request.action == "set-mtime" {
                    let a = prior.record.observation, b = receipt.object.observation
                    guard a.kind == b.kind, a.device == b.device, a.inode == b.inode,
                          a.sha256 == b.sha256, a.md5 == b.md5, a.digest_version == b.digest_version, a.size == b.size,
                          a.physical_id == nil || a.physical_id == b.physical_id else { throw KernelError.unverifiedReceipt }
                }
            }
            guard let context = try publicationContext(operationID: lease.operation.id), receipt.object.observation.path == context.relativePath,
                  receipt.object.observation.size == context.byteCount,
                  (receipt.object.observation.usesSHA256Receipt
                    ? receipt.object.observation.sha256 == (context.receiptSHA256 ?? request.sha256)
                    : receipt.object.observation.legacyMD5 == context.md5) else { throw KernelError.unverifiedReceipt }
            let descendants = prior?.record.observation.kind == "directory" && ["move", "delete"].contains(request.action) ? try objectDescendants(lease.operation.objectID) : []
            if request.action == "delete", let prior, prior.record.observation.kind == "directory" {
                try receipt.validateDirectoryDeletion(for: request, prior: [prior.record] + descendants.map(\.record))
            }
            try saveObjectVersion(.init(record: receipt.object, parentID: lease.operation.parentID,
                localGeneration: lease.operation.generation, operationID: lease.operation.id, namespaceBase: prior?.namespaceBase))
            for child in descendants {
                let record = request.action == "delete" ? child.record.relocating(path: child.record.observation.path, revision: receipt.object.revision, deleted: true) :
                    child.record.relocating(path: receipt.object.observation.path + child.record.observation.path.dropFirst(prior!.record.observation.path.count))
                try saveObjectVersion(.init(record: record, parentID: child.parentID, localGeneration: child.localGeneration,
                    operationID: request.action == "delete" ? lease.operation.id : child.operationID, namespaceBase: child.namespaceBase))
                if record.deleted { try invalidateParent(objectID: record.native_id) }
            }
            try db.execute("INSERT INTO object_receipts VALUES(?,?)", [.text(lease.operation.id), .text(try KernelEncoding.encode(receipt))])
            try confirmRemoteInTransaction(lease, evidence: .init(operationID: lease.operation.id, requestDigest: requestDigest(lease.operation),
                remoteID: receipt.object.id, revision: receipt.object.revision, contentSHA256: lease.operation.contentSHA256))
            if receipt.object.deleted { try invalidateParent(objectID: receipt.object.native_id) }
            else if receipt.object.observation.kind == "directory" { try registerConfirmedParent(objectID: receipt.object.native_id, revision: receipt.object.revision) }
        }
    }
}

public enum NASObjectExecution {
    public static func run(_ lease: KernelLease, store: SyncKernelStore, protectedBody: URL?, transport: any NASObjectTransport,
                           progress: (@Sendable (Int64) -> Void)? = nil,
                           checkWriterFence: @Sendable () async throws -> Void) async throws {
        do {
            guard let request = try await store.boundObjectMutation(operationID: lease.operation.id) else { throw KernelError.notReady }
            let snapshot: NASFileSnapshot?
            if let protectedBody { snapshot = try NASFileSnapshot(protectedBody: protectedBody, expectedSHA256: request.sha256) }
            else { snapshot = nil }
            guard ["replace", "create-file"].contains(request.action) == (snapshot != nil), snapshot == nil || snapshot?.byteCount == request.size else { throw KernelError.invalidInput }
            try await checkWriterFence(); try await store.markSent(lease)
            let receipt = try await transport.applyObjectMutation(request, snapshot: snapshot, progress: progress)
            try await store.confirmObjectMutation(lease, receipt: receipt)
        } catch { try? await store.requestFailed(lease); throw error }
    }
    public static func recover(_ lease: KernelLease, store: SyncKernelStore, transport: any NASObjectTransport,
                               protectedBody: URL? = nil, progress: (@Sendable (Int64) -> Void)? = nil,
                               checkWriterFence: @Sendable () async throws -> Void) async throws {
        do {
            guard let request = try await store.boundObjectMutation(operationID: lease.operation.id) else { throw KernelError.notReady }
            let status = try await transport.objectMutationStatus(request)
            let receipt: NASObjectMutationReceipt
            if status.state == "committed", let committed = status.receipt { receipt = committed }
            else if status.state == "prepared", status.receipt == nil {
                // The server has durably captured this exact request and body.
                // Resume the same durable server journal.
                try await checkWriterFence()
                receipt = try await transport.applyObjectMutation(request, snapshot: nil)
            } else if status.state == "absent", status.receipt == nil {
                // Replay the SAME operation identity and exact request/body.
                // The NAS serializes lookup + apply and binds the operation to
                // its digest. A late first send either wins and this obtains
                // its receipt, or this wins and the late send obtains ours.
                // Never allocate a new ID or infer this from pathname absence.
                let snapshot: NASFileSnapshot?
                if ["replace", "create-file"].contains(request.action) {
                    guard let protectedBody else { throw KernelError.notReady }
                    let body = try NASFileSnapshot(protectedBody: protectedBody, expectedSHA256: request.sha256)
                    guard body.byteCount == request.size else { throw KernelError.invalidInput }
                    snapshot = body
                } else {
                    guard protectedBody == nil else { throw KernelError.invalidInput }
                    snapshot = nil
                }
                try await checkWriterFence()
                receipt = try await transport.applyObjectMutation(request, snapshot: snapshot, progress: progress)
            } else { throw KernelError.notReady }
            try await store.confirmObjectMutation(lease, receipt: receipt)
        } catch { try? await store.requestFailed(lease); throw error }
    }
}
