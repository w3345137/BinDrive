import Foundation

/// The entire native callback is durable before its first remote step. A move
/// followed by content replacement keeps the original native base token, so a
/// retry can resume after the move without treating that stale base as a new edit.
public struct KernelNativeChange: Codable, Equatable, Sendable {
    public let id, key, baseToken, action, generation, rootIdentity: String
    public let original: KernelObjectVersion
    public let parentID, name, relativePath: String
    public let payloadID: String?
    /// Retained as part of the callback intent; never acknowledged merely
    /// because content or a rename finished. Older intents omit this field.
    public let requestedMTimeNS: Int64?
    public let metadataToken: String?
    public let predecessorOperationID: String?
    public let moveID, contentID, deleteID: String
    public var timestampID: String { id + "-mtime" }
    public init(id: String, key: String, baseToken: String, action: String, generation: String, rootIdentity: String,
                original: KernelObjectVersion, parentID: String, name: String, relativePath: String, payloadID: String?, requestedMTimeNS: Int64? = nil, metadataToken: String? = nil, predecessorOperationID: String? = nil) {
        self.id = id; self.key = key; self.baseToken = baseToken; self.action = action
        self.generation = generation; self.rootIdentity = rootIdentity; self.original = original
        self.parentID = parentID; self.name = name; self.relativePath = relativePath; self.payloadID = payloadID
        self.requestedMTimeNS = requestedMTimeNS
        self.metadataToken = metadataToken
        self.predecessorOperationID = predecessorOperationID
        moveID = id + "-move"; contentID = id + "-contents"; deleteID = id + "-delete"
    }
    public static func requestKey(nativeID: String, baseToken: String, action: String, parentID: String, name: String, sha256: String?, requestedMTimeNS: Int64? = nil, metadataToken: String? = nil, predecessorOperationID: String? = nil) throws -> String {
        var fields = [nativeID, baseToken, action, parentID, name, sha256 ?? ""]
        if let metadataToken { fields += ["native-metadata", metadataToken] }
        if let predecessorOperationID { fields += ["after-operation", predecessorOperationID] }
        if let requestedMTimeNS { fields += ["mtime_ns", String(requestedMTimeNS)] }
        return try KernelEncoding.digest(fields)
    }
}

extension SyncKernelStore {
    /// A later modification can still carry the base of an earlier local edit
    /// whose NAS commit completed before the system accepted its reply,
    /// including when a split local metadata step (`-mtime` or `-move`) with
    /// the same base token followed that content commit. Only a verified chain
    /// of completed local intents ending at a matching content intent may
    /// bridge the base. Callers must still verify the current local bytes and
    /// use a conditional NAS mutation.
    public func permitsNativeModificationContinuation(nativeID: String, baseToken: String) throws -> Bool {
        guard let current = try objectVersion(nativeID), !current.record.deleted,
              current.record.observation.kind == "file", let headOperationID = current.operationID,
              let state = try objectState(nativeID), state.currentOperation == headOperationID,
              state.remoteConfirmed, !state.pendingProjection else { return false }
        var stepVersion = current
        var visited = Set<String>()
        let maxSteps = 16
        while let stepOperationID = stepVersion.operationID {
            guard visited.insert(stepOperationID).inserted, visited.count <= maxSteps,
                  !stepVersion.record.deleted, stepVersion.record.id == current.record.id,
                  stepVersion.record.native_id == nativeID, stepVersion.record.observation.kind == "file",
                  try operationState(stepOperationID) == "committed" else { return false }
            if stepOperationID.hasSuffix("-contents") {
                let changeID = String(stepOperationID.dropLast("-contents".count))
                guard let raw = try db.scalar("SELECT payload FROM native_changes WHERE id=? AND object_id=? AND complete=1",
                    [.text(changeID), .text(nativeID)]) else { return false }
                let change = try JSONDecoder().decode(KernelNativeChange.self, from: Data(raw.utf8))
                guard change.action == "modify", change.baseToken == baseToken, change.contentID == stepOperationID,
                      change.original.record.native_id == nativeID,
                      stepVersion.parentID == change.parentID, stepVersion.record.observation.path == change.relativePath,
                      stepVersion.localGeneration == change.generation,
                      let payloadID = change.payloadID, let payload = try nativePayload(payloadID),
                      stepVersion.record.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5),
                      current.record.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5),
                      let contentRequest = try boundObjectMutation(operationID: change.contentID), contentRequest.action == "replace",
                      let contentReceipt = try objectMutationReceipt(operationID: change.contentID),
                      contentReceipt.object == stepVersion.record else { return false }
                try contentReceipt.validate(for: contentRequest)
                if change.original.record.observation.path != change.relativePath {
                    guard let moveRequest = try boundObjectMutation(operationID: change.moveID), moveRequest.action == "move",
                          moveRequest.expected_revision == change.original.record.revision,
                          let moved = try objectMutationReceipt(operationID: change.moveID),
                          moved.object.observation.path == change.relativePath,
                          contentRequest.expected_revision == moved.object.revision else { return false }
                    try moved.validate(for: moveRequest)
                } else if change.original.parentID != change.parentID || contentRequest.expected_revision != change.original.record.revision {
                    return false
                }
                return true
            }
            if stepOperationID.hasSuffix("-mtime") {
                let changeID = String(stepOperationID.dropLast("-mtime".count))
                guard let raw = try db.scalar("SELECT payload FROM native_changes WHERE id=? AND object_id=? AND complete=1",
                    [.text(changeID), .text(nativeID)]) else { return false }
                let change = try JSONDecoder().decode(KernelNativeChange.self, from: Data(raw.utf8))
                let expectedGeneration = change.generation.hasPrefix("namespace:") ? ("metadata:" + change.key) : change.generation
                guard change.action == "modify", change.baseToken == baseToken, change.timestampID == stepOperationID,
                      change.payloadID == nil, let targetMTime = change.requestedMTimeNS,
                      change.original.record.native_id == nativeID, change.original.record.id == current.record.id,
                      !change.original.record.deleted,
                      stepVersion.parentID == change.parentID, stepVersion.record.observation.path == change.relativePath,
                      stepVersion.localGeneration == expectedGeneration,
                      try operation(stepOperationID)?.generation == expectedGeneration,
                      let timeRequest = try boundObjectMutation(operationID: change.timestampID),
                      timeRequest.action == "set-mtime", timeRequest.mtime_ns == targetMTime,
                      let timeReceipt = try objectMutationReceipt(operationID: change.timestampID),
                      timeReceipt.object == stepVersion.record else { return false }
                try timeReceipt.validate(for: timeRequest)
                let priorObs = change.original.record.observation, currObs = stepVersion.record.observation
                guard currObs.sha256 == priorObs.sha256, currObs.size == priorObs.size,
                      currObs.md5 == priorObs.md5, currObs.digest_version == priorObs.digest_version else { return false }
                if change.original.record.observation.path != change.relativePath {
                    guard let moveRequest = try boundObjectMutation(operationID: change.moveID), moveRequest.action == "move",
                          moveRequest.expected_revision == change.original.record.revision,
                          let moved = try objectMutationReceipt(operationID: change.moveID),
                          moved.object.observation.path == change.relativePath,
                          timeRequest.expected_revision == moved.object.revision else { return false }
                    try moved.validate(for: moveRequest)
                } else if change.original.parentID != change.parentID || timeRequest.expected_revision != change.original.record.revision {
                    return false
                }
                stepVersion = change.original
                continue
            }
            if stepOperationID.hasSuffix("-move") {
                let changeID = String(stepOperationID.dropLast("-move".count))
                guard let raw = try db.scalar("SELECT payload FROM native_changes WHERE id=? AND object_id=? AND complete=1",
                    [.text(changeID), .text(nativeID)]) else { return false }
                let change = try JSONDecoder().decode(KernelNativeChange.self, from: Data(raw.utf8))
                guard change.action == "modify", change.baseToken == baseToken, change.moveID == stepOperationID,
                      change.payloadID == nil, change.requestedMTimeNS == nil,
                      change.original.record.native_id == nativeID, change.original.record.id == current.record.id,
                      !change.original.record.deleted,
                      change.original.record.observation.path != change.relativePath,
                      stepVersion.parentID == change.parentID, stepVersion.record.observation.path == change.relativePath,
                      stepVersion.localGeneration == change.generation,
                      let moveRequest = try boundObjectMutation(operationID: change.moveID), moveRequest.action == "move",
                      moveRequest.expected_revision == change.original.record.revision,
                      let moved = try objectMutationReceipt(operationID: change.moveID),
                      moved.object == stepVersion.record else { return false }
                try moved.validate(for: moveRequest)
                let priorObs = change.original.record.observation, currObs = stepVersion.record.observation
                guard currObs.sha256 == priorObs.sha256, currObs.size == priorObs.size,
                      currObs.md5 == priorObs.md5, currObs.digest_version == priorObs.digest_version else { return false }
                stepVersion = change.original
                continue
            }
            return false
        }
        return false
    }

    /// Bind an intent to the durable object head, not only a content token or
    /// a system metadata token that can lag behind rapid Finder changes.
    /// A retry after commit resolves back to the owning intent in O(1).
    public func nativeModificationPredecessor(nativeID: String, baseKey: String) throws -> String? {
        guard let current = try objectVersion(nativeID), let head = current.operationID else { return nil }
        if let change = try nativeChange(operationID: head), change.action == "modify" {
            let body = try change.payloadID.flatMap { try nativePayload($0) }
            let logicalKey = try KernelNativeChange.requestKey(nativeID: nativeID, baseToken: change.baseToken,
                action: change.action, parentID: change.parentID, name: change.name, sha256: body?.sha256,
                requestedMTimeNS: change.requestedMTimeNS, metadataToken: change.metadataToken)
            if logicalKey == baseKey { return change.predecessorOperationID }
        }
        return head
    }

    /// A byte callback can follow a date callback before the latter is projected.
    /// Other kinds of unfinished work retain their existing conflict handling.
    public func pendingFileDate(nativeID: String) throws -> KernelNativeChange? {
        guard let raw = try db.scalar("SELECT payload FROM native_changes WHERE object_id=? AND complete=0 LIMIT 1", [.text(nativeID)]) else { return nil }
        let change = try JSONDecoder().decode(KernelNativeChange.self, from: Data(raw.utf8))
        guard change.action == "modify", change.requestedMTimeNS != nil, change.payloadID == nil,
              change.original.record.observation.usesSHA256Receipt else { return nil }
        return change
    }

    public func nativeChange(key: String, unfinishedOnly: Bool = false) throws -> KernelNativeChange? {
        guard let raw = try db.scalar("SELECT payload FROM native_changes WHERE request_key=?" + (unfinishedOnly ? " AND complete=0" : ""), [.text(key)]) else { return nil }
        return try JSONDecoder().decode(KernelNativeChange.self, from: Data(raw.utf8))
    }
    /// Find a native intent for any of its durable steps, including after a
    /// remote receipt has advanced the current object path.
    public func nativeChange(operationID: String) throws -> KernelNativeChange? {
        for suffix in ["-move", "-contents", "-delete", "-mtime"] where operationID.hasSuffix(suffix) {
            let changeID = String(operationID.dropLast(suffix.count))
            guard KernelEncoding.validToken(changeID),
                  let raw = try db.scalar("SELECT payload FROM native_changes WHERE id=?", [.text(changeID)]) else { return nil }
            let change = try JSONDecoder().decode(KernelNativeChange.self, from: Data(raw.utf8))
            guard [change.moveID, change.contentID, change.deleteID, change.timestampID].contains(operationID) else { throw KernelError.conflict }
            return change
        }
        return nil
    }
    /// Find the callback intent that owns a delete step, including completed
    /// intents retained for receipt recovery. Unrelated maintenance operations
    /// have no native intent and must not be conflated with Finder deletions.
    public func nativeDeletionChange(operationID: String) throws -> KernelNativeChange? {
        guard operationID.hasSuffix("-delete") else { return nil }
        let changeID = String(operationID.dropLast("-delete".count))
        guard KernelEncoding.validToken(changeID),
              let raw = try db.scalar("SELECT payload FROM native_changes WHERE id=?", [.text(changeID)]) else { return nil }
        let change = try JSONDecoder().decode(KernelNativeChange.self, from: Data(raw.utf8))
        guard change.action == "delete", change.deleteID == operationID else { throw KernelError.conflict }
        return change
    }
    /// Keep the original delete quarantined while Finder restores the remote directory.
    public func keepHeldDirectory(operationID: String, status: NASObjectMutationStatus, head: NASObjectRecord, restoredNativeID: String? = nil) throws {
        try db.transaction {
            guard status.confirmsNoDeleteApplied, try heldDeletionIDs([operationID]).contains(operationID),
                  let change = try nativeDeletionChange(operationID: operationID),
                  let request = try boundObjectMutation(operationID: operationID),
                  request.operation == operationID, request.action == "delete", request.scope == scopeID,
                  request.object_id == head.id, request.native_id == head.native_id, request.client == head.client,
                  !head.deleted, head.observation.kind == "directory",
                  let current = try objectVersion(head.native_id), current == change.original,
                  let state = try objectState(head.native_id), state.currentOperation == operationID,
                  try objectMutationReceipt(operationID: operationID) == nil else { throw KernelError.conflict }
            if current.record != head {
                let rows = try db.rows("SELECT payload FROM remote_inbox WHERE client=? AND admitted=0 AND json_extract(payload,'$.before[0].id')=?",
                                       [.text(head.client), .text(head.id)])
                let exact = try rows.contains { row in
                    guard let raw = row[0] else { throw KernelError.schemaMismatch }
                    let receipt = try JSONDecoder().decode(NASObjectRefreshReceipt.self, from: Data(raw.utf8))
                    return receipt.updatesOnlyDirectoryTimes && receipt.before == [current.record] && receipt.after == [head]
                }
                guard exact else { throw KernelError.conflict }
            }
            if let restoredNativeID {
                guard restoredNativeID == head.native_id,
                      try db.scalar("SELECT reason FROM operations WHERE id=?", [.text(operationID)]) == "user-kept-directory",
                      let predecessor = current.operationID,
                      try db.scalar("SELECT 1 FROM operations o JOIN outbox b ON b.operation_id=o.id WHERE o.id=? AND o.object_id=? AND o.state='committed' AND b.delivered=1",
                                    [.text(predecessor), .text(restoredNativeID)]) == "1" else { throw KernelError.conflict }
                try db.execute("UPDATE objects SET current_operation=? WHERE id=? AND current_operation=?",
                               [.text(predecessor), .text(restoredNativeID), .text(operationID)])
                guard db.changes == 1 else { throw KernelError.conflict }
                try db.execute("UPDATE operations SET state='archived' WHERE id=? AND state='uncertain' AND owner IS NULL AND receipt IS NULL",
                               [.text(operationID)])
                guard db.changes == 1 else { throw KernelError.conflict }
                try db.execute("UPDATE native_changes SET complete=1 WHERE id=? AND complete=0 AND request_key=?",
                               [.text(change.id), .text(change.key)])
                guard db.changes == 1 else { throw KernelError.conflict }
                return
            }
            try db.execute("UPDATE operations SET reason='user-kept-directory' WHERE id=? AND (reason IS NULL OR reason='user-kept-directory')",
                           [.text(operationID)])
            guard db.changes == 1 else { throw KernelError.conflict }
        }
    }

    public func nextKeptDirectoryAwaitingFinder(after operationID: String) throws -> (id: String, nativeID: String)? {
        // The persisted decision survives either process restarting. Rotate
        // through held roots so one missing directory can't block the others.
        let rows = try db.rows("""
            SELECT o.id,o.object_id FROM operations o JOIN objects x ON x.current_operation=o.id AND x.id=o.object_id
            JOIN dispatch_schedule s ON s.operation_id=o.id
            WHERE o.state='uncertain' AND o.reason='user-kept-directory' AND o.action='deleteRemote' AND s.not_before=?
            ORDER BY (o.id<=?),o.id LIMIT 1
            """, [.integer(.max), .text(operationID)])
        guard let row = rows.first else { return nil }
        guard let id = row[0], let native = row[1] else { throw KernelError.schemaMismatch }
        return (id, native)
    }

    public func shouldRestoreKeptDirectory(nativeID: String, baseToken: String) throws -> Bool {
        for row in try db.rows("SELECT id,state FROM operations WHERE object_id=? AND action='deleteRemote' AND reason='user-kept-directory'", [.text(nativeID)]) {
            guard let id = row[0], let change = try nativeDeletionChange(operationID: id) else { throw KernelError.schemaMismatch }
            if row[1] == "uncertain" || (row[1] == "archived" && change.baseToken == baseToken) { return true }
        }
        return false
    }

    public func canConfirmCurrentBody(_ version: KernelObjectVersion) throws -> Bool {
        let id = version.record.native_id
        guard !version.record.deleted, try objectVersion(id) == version,
              try db.scalar("SELECT 1 FROM native_changes WHERE object_id=? AND complete=0 LIMIT 1", [.text(id)]) == nil else { return false }
        if let state = try objectState(id) {
            return state.currentOperation == version.operationID && state.remoteConfirmed && !state.pendingProjection
        }
        return version.operationID == nil
    }

    public func pendingNativeChanges(limit: Int = 16, dispatchAt: Date? = nil) throws -> [KernelNativeChange] {
        guard (1...128).contains(limit) else { throw KernelError.invalidInput }
        // Audit reads stay ordered and never advance dispatch. The cursor is a
        // scheduling hint only: durable intents survive restart independently.
        let schedule = dispatchAt == nil ? "" : """
            AND NOT EXISTS (
                SELECT 1 FROM dispatch_schedule d JOIN operations o ON o.id=d.operation_id
                WHERE d.operation_id IN (n.id||'-move', n.id||'-contents', n.id||'-mtime', n.id||'-delete')
                  AND o.object_id=n.object_id AND o.state!='committed' AND d.not_before>?)
            """
        func page(after cursor: Int64) throws -> [[String?]] {
            var args: [SQLValue] = [.integer(cursor)]
            if let dispatchAt { args.append(.integer(Int64(dispatchAt.timeIntervalSince1970))) }
            args.append(.integer(Int64(limit)))
            return try db.rows("SELECT n.rowid,n.payload FROM native_changes n WHERE n.complete=0 AND n.rowid>? " +
                               schedule + " ORDER BY n.rowid LIMIT ?", args)
        }
        let cursor = dispatchAt == nil ? 0 : nativeDispatchCursor
        var rows = try page(after: cursor)
        if rows.isEmpty && cursor != 0 { rows = try page(after: 0) }
        if dispatchAt != nil {
            nativeDispatchCursor = rows.count == limit ? Int64(rows.last?[0] ?? "") ?? 0 : 0
        }
        return try rows.map { row in
            guard let raw = row[1] else { throw KernelError.schemaMismatch }
            return try JSONDecoder().decode(KernelNativeChange.self, from: Data(raw.utf8))
        }
    }
    public func prepareNativeChange(_ change: KernelNativeChange) throws {
        try db.transaction {
            if let previous = try nativeChange(key: change.key) {
                guard previous == change else { throw KernelError.conflict }; return
            }
            guard [change.id, change.generation, change.rootIdentity, change.baseToken].allSatisfy(KernelEncoding.validToken),
                  ["modify", "delete"].contains(change.action), !change.original.record.deleted,
                  !change.original.record.observation.path.isEmpty,
                  try objectVersion(change.original.record.native_id) == change.original,
                  change.predecessorOperationID == nil || change.predecessorOperationID == change.original.operationID,
                  let parent = try objectVersion(change.parentID), !parent.record.deleted,
                  parent.record.observation.kind == "directory",
                  [parent.record.observation.path, change.name].filter({ !$0.isEmpty }).joined(separator: "/") == change.relativePath,
                  !change.name.isEmpty, !change.name.contains("/"), change.name != ".", change.name != ".." else { throw KernelError.conflict }
            guard try db.scalar("SELECT id FROM native_changes WHERE object_id=? AND complete=0", [.text(change.original.record.native_id)]) == nil else { throw KernelError.inFlight }
            if let state = try objectState(change.original.record.native_id) { guard state.remoteConfirmed, !state.pendingProjection else { throw KernelError.inFlight } }
            let payload = try change.payloadID.map { id -> KernelNativePayload in
                guard let value = try nativePayload(id) else { throw KernelError.invalidInput }; return value
            }
            guard change.key == (try KernelNativeChange.requestKey(nativeID: change.original.record.native_id, baseToken: change.baseToken,
                action: change.action, parentID: change.parentID, name: change.name, sha256: payload?.sha256, requestedMTimeNS: change.requestedMTimeNS, metadataToken: change.metadataToken, predecessorOperationID: change.predecessorOperationID)),
                  change.requestedMTimeNS == nil || (change.action == "modify" && change.original.record.observation.kind == "file"),
                  payload == nil || (change.action == "modify" && change.original.record.observation.kind == "file"),
                  change.action != "delete" || (change.parentID == change.original.parentID && change.relativePath == change.original.record.observation.path) else { throw KernelError.invalidInput }
            try requireLegacyAccess(objectID: change.original.record.native_id, paths: [change.original.record.observation.path, change.relativePath], includeDescendants: true)
            try requireNativeChangeOrder(.init(id: change.moveID, objectID: change.original.record.native_id,
                generation: change.generation, action: .moveRemote, parentID: change.parentID, name: change.name,
                expectedRemoteRevision: change.original.record.revision))
            try db.execute("INSERT INTO native_changes VALUES(?,?,?,?,0)", [.text(change.id), .text(change.key), .text(change.original.record.native_id), .text(try KernelEncoding.encode(change))])
        }
    }
    public func completeNativeChange(_ change: KernelNativeChange) throws {
        try db.transaction {
            guard try nativeChange(key: change.key) == change, let version = try objectVersion(change.original.record.native_id) else { throw KernelError.conflict }
            let finalID = change.action == "delete" ? change.deleteID : (change.requestedMTimeNS != nil ? change.timestampID : (change.payloadID == nil ? change.moveID : change.contentID))
            if change.action == "modify", change.payloadID == nil, change.requestedMTimeNS == nil, change.original.record.observation.path == change.relativePath {
                guard version == change.original else { throw KernelError.conflict }
            } else {
                guard version.operationID == finalID, let state = try objectState(version.record.native_id),
                      state.currentOperation == finalID, state.remoteConfirmed, !state.pendingProjection else { throw KernelError.notReady }
                if let target = change.requestedMTimeNS {
                    guard let request = try boundObjectMutation(operationID: finalID), request.action == "set-mtime", request.mtime_ns == target,
                          let receipt = try objectMutationReceipt(operationID: finalID), receipt.object == version.record else { throw KernelError.notReady }
                    try receipt.validate(for: request)
                }
            }
            try db.execute("UPDATE native_changes SET complete=1 WHERE id=?", [.text(change.id)])
        }
    }
    /// A later real native callback may acknowledge a migration operation
    /// whose original body came from a protected local observation. Coalesce
    /// only the identical bytes and generation; never relabel that observation
    /// itself as a native callback or resend a committed operation.
    public func attachNativeChangeCallback(_ change: KernelNativeChange, payloadID: String, observedGeneration: String) throws {
        guard try nativeChange(key: change.key) == change, change.generation == observedGeneration,
              let payload = try nativePayload(payloadID), payload.origin == .nativeCallback,
              let originalID = change.payloadID, let original = try nativePayload(originalID),
              payload.sha256 == original.sha256, payload.md5 == original.md5, payload.byteCount == original.byteCount,
              let operation = try operation(change.contentID), operation.generation == observedGeneration,
              operation.objectID == change.original.record.native_id,
              let bound = try boundObjectMutation(operationID: operation.id),
              let context = try publicationContext(operationID: operation.id) else { throw KernelError.conflict }
        let equivalent = KernelOperation(id: UUID().uuidString, objectID: operation.objectID, generation: operation.generation,
            action: operation.action, parentID: operation.parentID, name: operation.name,
            expectedRemoteRevision: operation.expectedRemoteRevision, contentSHA256: payload.sha256, captureID: payload.captureID)
        let id = try admitObjectMutation(equivalent, clientID: bound.client, requestAlias: "callback:" + payload.id,
            payloadID: payload.id, context: context, expectedCurrentOperationID: operation.id)
        guard id == operation.id else { throw KernelError.conflict }
    }

    func requireNativeChangeOrder(_ operation: KernelOperation, includesDescendants: Bool = true) throws {
        for row in try db.rows("SELECT payload FROM native_changes WHERE complete=0") {
            guard let raw = row[0] else { throw KernelError.schemaMismatch }
            let change = try JSONDecoder().decode(KernelNativeChange.self, from: Data(raw.utf8))
            if [change.moveID, change.contentID, change.deleteID, change.timestampID].contains(operation.id) { continue }
            // Parent namespace mutations must wait for a child's complete native
            // intent, including the gap between its move and replacement steps.
            let paths = [change.original.record.observation.path, change.relativePath]
            let parent = try objectVersion(operation.parentID)?.record.observation.path ?? ""
            let destination = [parent, operation.name].filter { !$0.isEmpty }.joined(separator: "/")
            let candidates = [try objectVersion(operation.objectID)?.record.observation.path, destination].compactMap { $0 }
            if change.original.record.native_id == operation.objectID || candidates.contains(where: { a in paths.contains(where: { b in
                a == b || a.hasPrefix(b + "/") || (includesDescendants && b.hasPrefix(a + "/"))
            }) }) { throw KernelError.inFlight }
        }
    }
}
