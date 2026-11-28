import Foundation

/// A local inode is a source identity within a verified root, never a path.
/// A second create request cannot manufacture a new NAS object for that source.
/// Atomic replacement keeps the published object ID and may bind a new inode.
public struct KernelNativeIdentityBinding: Equatable, Sendable {
    public let rootIdentity, localIdentity, nativeID: String
    public init(rootIdentity: String, localIdentity: String, nativeID: String) {
        self.rootIdentity = rootIdentity; self.localIdentity = localIdentity; self.nativeID = nativeID
    }
}

extension SyncKernelStore {
    public func nativeIdentityOwner(rootIdentity: String, localIdentity: String) throws -> String? {
        guard [rootIdentity, localIdentity].allSatisfy(KernelEncoding.validToken) else { throw KernelError.invalidInput }
        return try db.scalar("SELECT object_id FROM native_identity_bindings WHERE root_identity=? AND local_identity=?",
            [.text(rootIdentity), .text(localIdentity)])
    }
    public func hasRejectedDeletionBody(objectID: String, sha256: String? = nil, size: Int64) throws -> Bool {
        try db.scalar("""
            SELECT 1 FROM native_payloads WHERE id GLOB 'reject-delete-*'
              AND json_extract(payload,'$.origin')='localObservation'
              AND json_extract(payload,'$.requestID')=? AND (?2 IS NULL OR json_extract(payload,'$.sha256')=?2)
              AND json_extract(payload,'$.byteCount')=? LIMIT 1
            """, [.text(objectID), sha256.map(SQLValue.text) ?? .null, .integer(size)]) != nil
    }

    /// A create admitted for this exact former binding and resident generation.
    /// Reuse the ordinary request alias transaction and its operation receipt.
    public nonisolated static func successorAlias(prior: String, root: String, path: String, generation: String) throws -> String {
        "resident-successor:" + (try KernelEncoding.digest([prior, root, path, generation]))
    }

    public func successorCreation(alias: String) throws -> KernelOperation? {
        guard alias.hasPrefix("resident-successor:"),
              let id = try db.scalar("SELECT operation_id FROM aliases WHERE request_id=?", [.text(alias)]) else { return nil }
        guard let op = try operation(id), op.action == .uploadNew else { throw KernelError.conflict }
        return op
    }

    /// Called after a current Finder identity, resident bytes and the independent
    /// NAS receipt all agree. Keep historical receipts and operations intact.
    public func adoptConfirmedFileBinding(root: String, identity: String, prior: String, successor: KernelObjectVersion, preserved: KernelObjectVersion? = nil) throws {
        let next = successor.record.native_id
        try db.transaction {
            guard let old = try objectVersion(prior) else { throw KernelError.conflict }
            let separateFiles = old == preserved && old.parentID == successor.parentID &&
                old.record.observation.path != successor.record.observation.path &&
                old.record.observation.kind == "file" && old.record.observation.sha256 != successor.record.observation.sha256
            guard next != prior, old.record.deleted || separateFiles, !successor.record.deleted, successor.record.observation.kind == "file",
                  try objectVersion(next) == successor, let state = try objectState(next),
                  state.remoteConfirmed, !state.pendingProjection, state.currentOperation == successor.operationID else { throw KernelError.conflict }
            let owner = try nativeIdentityOwner(rootIdentity: root, localIdentity: identity)
            if owner == prior {
                try db.execute("UPDATE native_identity_bindings SET object_id=? WHERE root_identity=? AND local_identity=? AND object_id=?",
                               [.text(next), .text(root), .text(identity), .text(prior)])
            } else {
                try bindNativeIdentityInTransaction(.init(rootIdentity: root, localIdentity: identity, nativeID: next))
            }
        }
    }

    /// All physical identities previously attributed to this provider object.
    /// More than one may exist after an atomic file replacement; callers must
    /// conservatively consider each one before a destructive operation.
    public func nativeIdentityBindings(rootIdentity: String, nativeID: String) throws -> [KernelNativeIdentityBinding] {
        guard [rootIdentity, nativeID].allSatisfy(KernelEncoding.validToken) else { throw KernelError.invalidInput }
        return try db.rows("SELECT local_identity FROM native_identity_bindings WHERE root_identity=? AND object_id=? ORDER BY local_identity",
                           [.text(rootIdentity), .text(nativeID)]).map { row in
            guard let identity = row.first ?? nil, KernelEncoding.validToken(identity) else { throw KernelError.invalidInput }
            return .init(rootIdentity: rootIdentity, localIdentity: identity, nativeID: nativeID)
        }
    }
    public func bindNativeIdentity(_ binding: KernelNativeIdentityBinding) throws {
        try db.transaction { try bindNativeIdentityInTransaction(binding) }
    }
    func bindNativeIdentityInTransaction(_ binding: KernelNativeIdentityBinding) throws {
        guard [binding.rootIdentity, binding.localIdentity, binding.nativeID].allSatisfy(KernelEncoding.validToken) else { throw KernelError.invalidInput }
        if let existing = try nativeIdentityOwner(rootIdentity: binding.rootIdentity, localIdentity: binding.localIdentity) {
            guard existing == binding.nativeID else { throw KernelError.conflict }
            return
        }
        try db.execute("INSERT INTO native_identity_bindings VALUES(?,?,?)",
            [.text(binding.rootIdentity), .text(binding.localIdentity), .text(binding.nativeID)])
    }

    /// Join a later real Finder callback to an already-admitted local
    /// observation. This does not acknowledge the callback or create a second
    /// NAS object; the normal receipt and projection must still complete.
    public func attachObservedCreationCallback(rootIdentity: String, localIdentity: String, nativeID: String,
                                               observedGeneration: String, parentID: String, name: String,
                                               relativePath: String, callbackPayloadID: String) throws -> String {
        try db.transaction {
            guard try nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: localIdentity) == nativeID,
                  let state = try objectState(nativeID), let op = try operation(state.currentOperation),
                  op.action == .uploadNew, op.objectID == nativeID, op.generation == observedGeneration,
                  op.parentID == parentID, op.name == name,
                  let request = try boundObjectMutation(operationID: op.id), request.action == "create-file",
                  request.native_id == nativeID, request.sha256 == op.contentSHA256,
                  let context = try publicationContext(operationID: op.id), context.relativePath == relativePath,
                  let callback = try nativePayload(callbackPayloadID), callback.origin == .nativeCallback,
                  callback.sha256 == op.contentSHA256, callback.byteCount == context.byteCount, callback.md5 == context.md5 else { throw KernelError.conflict }
            if op.id.hasPrefix("rebuild-local-") {
                guard let source = op.sourceNativeID, source == callback.requestID else { throw KernelError.conflict }
            }
            var sourceVerified = false
            for row in try db.rows("SELECT payload FROM native_payloads WHERE operation_id=?", [.text(op.id)]) {
                guard let raw = row[0] else { throw KernelError.schemaMismatch }
                let source = try JSONDecoder().decode(KernelNativePayload.self, from: Data(raw.utf8))
                if source.origin == .localObservation && source.captureID == op.captureID && source.sha256 == callback.sha256 &&
                    source.md5 == callback.md5 && source.byteCount == callback.byteCount { sourceVerified = true }
            }
            guard sourceVerified else { throw KernelError.conflict }
            if let existing = try db.scalar("SELECT operation_id FROM native_payloads WHERE id=?", [.text(callbackPayloadID)]), existing != op.id { throw KernelError.conflict }
            try db.execute("UPDATE native_payloads SET operation_id=? WHERE id=?", [.text(op.id), .text(callbackPayloadID)])
            try recordObservedCreationCallbackAlias(requestID: callback.requestID, operationID: op.id)
            return op.id
        }
    }

    public func attachObservedDirectoryCallback(rootIdentity: String, localIdentity: String, nativeID: String,
                                                observedGeneration: String, parentID: String, name: String,
                                                relativePath: String, requestID: String) throws -> String {
        try db.transaction {
            guard KernelEncoding.validToken(requestID),
                  try nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: localIdentity) == nativeID,
                  let state = try objectState(nativeID), let op = try operation(state.currentOperation),
                  op.action == .createDirectory, op.objectID == nativeID, op.generation == observedGeneration,
                  op.parentID == parentID, op.name == name,
                  let request = try boundObjectMutation(operationID: op.id), request.action == "create-directory", request.native_id == nativeID,
                  let context = try publicationContext(operationID: op.id), context.relativePath == relativePath else { throw KernelError.conflict }
            if op.id.hasPrefix("rebuild-local-") {
                guard let source = op.sourceNativeID, source == requestID else { throw KernelError.conflict }
            }
            try recordObservedCreationCallbackAlias(requestID: requestID, operationID: op.id)
            return op.id
        }
    }

    private func recordObservedCreationCallbackAlias(requestID: String, operationID: String) throws {
        guard KernelEncoding.validToken(requestID) else { throw KernelError.invalidInput }
        let alias = "rebuild-native-callback:" + KernelEncoding.hash(Data(requestID.utf8))
        if let existing = try db.scalar("SELECT operation_id FROM aliases WHERE request_id=?", [.text(alias)]) {
            guard existing == operationID else { throw KernelError.conflict }
        } else {
            try db.execute("INSERT INTO aliases VALUES(?,?)", [.text(alias), .text(operationID)])
        }
    }

    public func hasObservedCreationCallback(operationID: String) throws -> Bool {
        try db.scalar("SELECT 1 FROM aliases WHERE operation_id=? AND request_id LIKE 'rebuild-native-callback:%' LIMIT 1", [.text(operationID)]) != nil
    }

}
