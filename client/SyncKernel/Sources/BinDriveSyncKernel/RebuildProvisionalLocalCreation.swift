import Foundation

/// Durable preparation evidence, not a server receipt or a Finder acknowledgement.
public struct RebuildProvisionalLocalCreation: Codable, Equatable, Sendable {
    public let contextID, requestID, providerID, operationID, parentID: String
    public let observation: RebuildProvisionalObservation
    public let payloadID: String?
    public let manifestSnapshot: String
    public let parentObservation: NASObjectObservation
}

extension SyncKernelStore {
    /// The caller must hold the real request lock and have freshly verified the
    /// system identity, current local generation, full staging/source equality,
    /// and NAS directory manifest. This method commits the exact evidence,
    /// source ownership and object-v2 request in one SQLite transaction.
    /// The new operation is deliberately held until send-time revalidation and
    /// Finder projection are implemented; this API never performs network I/O.
    @discardableResult
    public func prepareProvisionalLocalCreation(contextID: String, reservation: RebuildProvisionalReservation,
                                                observation: RebuildProvisionalObservation, local: LocalInventoryResult,
                                                canonicalParentID: String, providerRootID: String, canonicalRootID: String,
                                                clientID: String, manifest: NASDirectoryManifest,
                                                lock: RebuildProvisionalRequestLock) throws -> RebuildProvisionalLocalCreation {
        let requestID = reservation.requestID
        let base = databaseURL.deletingLastPathComponent(), lockDirectory = databaseURL.lastPathComponent + ".provisional-locks"
        try lock.verify(requestID: requestID, baseURL: base, directoryName: lockDirectory)
        guard KernelEncoding.validHash(contextID), [requestID, canonicalParentID, providerRootID, canonicalRootID, clientID].allSatisfy(KernelEncoding.validToken),
              KernelEncoding.validPath(observation.path), !RebuildSourceIdentity.isSystemTrashPath(observation.path),
              reservation.body != .dataless else { throw KernelError.invalidInput }
        return try db.transaction {
            try lock.verify(requestID: requestID, baseURL: base, directoryName: lockDirectory)
            guard let rawContext = try db.scalar("SELECT payload FROM provisional_contexts WHERE context_id=?", [.text(contextID)]),
                  KernelEncoding.hash(Data(rawContext.utf8)) == contextID else { throw KernelError.wrongScope }
            let identity = try JSONDecoder().decode(RebuildProvisionalStore.Identity.self, from: Data(rawContext.utf8))
            let seed = try KernelEncoding.encode([identity.scope, identity.domain, identity.ledgerID, identity.epoch, identity.rootIdentity,
                                                   identity.backingSHA256, identity.planSHA256, requestID])
            let expectedProvider = RebuildProvisionalStore.providerIDPrefix + KernelEncoding.hash(Data(seed.utf8))
            guard identity.scope == scopeID, identity.domain == domainID, identity.ledgerID == ledgerID,
                  identity.rootIdentity == observation.rootIdentity,
                  reservation.provisionalID == expectedProvider, observation.nativeID == expectedProvider,
                  observation.parentNativeID == reservation.parentID,
                  try db.scalar("SELECT payload FROM provisional_reservations WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]) == KernelEncoding.encode(reservation),
                  try db.scalar("SELECT observation FROM provisional_reservations WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]) == KernelEncoding.encode(observation),
                  try db.scalar("SELECT 1 FROM provisional_presentations WHERE context_id=? AND request_id=? LIMIT 1", [.text(contextID), .text(requestID)]) != nil,
                  try db.scalar("SELECT 1 FROM provisional_replay_conflicts WHERE context_id=? AND request_id=? LIMIT 1", [.text(contextID), .text(requestID)]) == nil,
                  try db.scalar("SELECT 1 FROM provisional_identity_conflicts WHERE context_id=? AND (owner_request_id=? OR request_id=?) LIMIT 1", [.text(contextID), .text(requestID), .text(requestID)]) == nil,
                  try db.scalar("SELECT 1 FROM provisional_reservations WHERE context_id=? AND parent_id=? AND presentation_key=? AND request_id<>? LIMIT 1",
                                [.text(contextID), .text(reservation.parentID), .text(RebuildPublicationGate.key(reservation.name)), .text(requestID)]) == nil,
                  local.status == "present", local.path == observation.path, local.rootIdentity == observation.rootIdentity,
                  local.identity == observation.localIdentity, local.presence == .materialized,
                  local.kind == (reservation.body == .directory ? .directory : .file),
                  (reservation.body == .directory ? local.identity : local.generation) == observation.generation,
                  (observation.path as NSString).lastPathComponent.utf8.elementsEqual(reservation.name.utf8) else { throw KernelError.conflict }

            guard let root = try objectVersion(canonicalRootID), root.parentID == nil, !root.record.deleted,
                  root.record.native_id == canonicalRootID, root.record.client == clientID,
                  root.record.observation.path.isEmpty, root.record.observation.kind == "directory",
                  let parent = try objectVersion(canonicalParentID), !parent.record.deleted,
                  parent.record.client == clientID, parent.record.observation.kind == "directory" else { throw KernelError.notReady }
            if reservation.parentID == providerRootID {
                guard canonicalParentID == canonicalRootID else { throw KernelError.conflict }
            } else if reservation.parentID != canonicalParentID {
                guard let raw = try db.scalar("SELECT proof FROM provisional_object_bindings WHERE context_id=? AND provider_id=? AND canonical_id=?",
                                              [.text(contextID), .text(reservation.parentID), .text(canonicalParentID)]) else { throw KernelError.notReady }
                let binding = try JSONDecoder().decode(RebuildProviderObjectBinding.self, from: Data(raw.utf8))
                guard binding.providerID == reservation.parentID, binding.canonicalID == canonicalParentID,
                      binding.initialRemote == parent.record,
                      try db.scalar("SELECT observation FROM provisional_reservations WHERE context_id=? AND request_id=?", [.text(contextID), .text(binding.requestID)]) == KernelEncoding.encode(binding.observation),
                      try nativeIdentityOwner(rootIdentity: identity.rootIdentity, localIdentity: binding.observation.localIdentity) == canonicalParentID,
                      try db.scalar("SELECT 1 FROM provisional_identity_conflicts WHERE context_id=? AND (owner_request_id=? OR request_id=?) LIMIT 1", [.text(contextID), .text(binding.requestID), .text(binding.requestID)]) == nil,
                      try db.scalar("SELECT 1 FROM provisional_replay_conflicts WHERE context_id=? AND request_id=? LIMIT 1", [.text(contextID), .text(binding.requestID)]) == nil else { throw KernelError.conflict }
            } else if reservation.parentID.hasPrefix(RebuildProvisionalStore.providerIDPrefix) {
                guard let raw = try db.scalar("SELECT observation FROM provisional_reservations WHERE context_id=? AND native_id=?", [.text(contextID), .text(reservation.parentID)]) else { throw KernelError.notReady }
                let observedParent = try JSONDecoder().decode(RebuildProvisionalObservation.self, from: Data(raw.utf8))
                guard observedParent.nativeID == canonicalParentID,
                      try nativeIdentityOwner(rootIdentity: identity.rootIdentity, localIdentity: observedParent.localIdentity) == canonicalParentID else { throw KernelError.conflict }
            }
            guard manifest.path == parent.record.observation.path, manifest.directory.path == manifest.path,
                  manifest.directory.kind == "directory", manifest.directory.device == parent.record.observation.device,
                  manifest.directory.inode == parent.record.observation.inode,
                  (parent.record.observation.physical_id == nil || parent.record.observation.physical_id == manifest.directory.physical_id),
                  KernelEncoding.validHash(manifest.snapshot), try manifest.digest() == manifest.snapshot,
                  [manifest.path, reservation.name].filter({ !$0.isEmpty }).joined(separator: "/") == observation.path else { throw KernelError.conflict }
            var last: String?
            for entry in manifest.entries {
                try entry.validate()
                guard last.map({ $0.utf8.lexicographicallyPrecedes(entry.name.utf8) }) ?? true,
                      RebuildPublicationGate.key(entry.name) != RebuildPublicationGate.key(reservation.name) else { throw KernelError.conflict }
                last = entry.name
            }
            let payload = reservation.protectedPayload
            if reservation.body == .protectedFile {
                guard let payload, payload.origin == .nativeCallback, payload.requestID == requestID,
                      local.size == payload.byteCount, try nativePayload(payload.id) == payload,
                      try db.scalar("SELECT 1 FROM provisional_capture_slots WHERE context_id=? AND request_id=? AND capture_name=? AND byte_count=? AND payload_id=?",
                                    [.text(contextID), .text(requestID), .text(payload.captureID), .integer(payload.byteCount), .text(payload.id)]) != nil,
                      try db.scalar("SELECT 1 FROM provisional_capture_retirements WHERE capture_name=?", [.text(payload.captureID)]) == nil else { throw KernelError.conflict }
            } else if payload != nil { throw KernelError.conflict }

            let digest = KernelEncoding.hash(Data(try KernelEncoding.encode([contextID, requestID]).utf8))
            let operationID = "provisional-local-" + digest
            let proof = RebuildProvisionalLocalCreation(contextID: contextID, requestID: requestID, providerID: reservation.provisionalID,
                operationID: operationID, parentID: canonicalParentID, observation: observation, payloadID: payload?.id,
                manifestSnapshot: manifest.snapshot, parentObservation: manifest.directory)
            let encoded = try KernelEncoding.encode(proof)
            if let old = try db.rows("SELECT operation_id,proof FROM provisional_local_creations WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]).first {
                guard old == [operationID, encoded], let operation = try operation(operationID), operation.objectID == reservation.provisionalID else { throw KernelError.conflict }
                return proof
            }
            let operation = KernelOperation(id: operationID, objectID: reservation.provisionalID, generation: observation.generation,
                action: reservation.body == .directory ? .createDirectory : .uploadNew, parentID: canonicalParentID,
                name: reservation.name, contentSHA256: payload?.sha256, captureID: payload?.captureID)
            let context = KernelPublicationContext(relativePath: observation.path, byteCount: payload?.byteCount ?? 0, md5: payload?.md5)
            let admitted = try admitObjectMutationInTransaction(operation, clientID: clientID, requestAlias: operationID,
                payloadID: payload?.id, context: context, expectedCurrentOperationID: nil,
                nativeIdentity: .init(rootIdentity: identity.rootIdentity, localIdentity: observation.localIdentity, nativeID: reservation.provisionalID))
            guard admitted == operationID else { throw KernelError.conflict }
            try db.execute("INSERT INTO provisional_local_creations(context_id,request_id,operation_id,proof,ready) VALUES(?,?,?,?,0)",
                           [.text(contextID), .text(requestID), .text(operationID), .text(encoded)])
            return proof
        }
    }
}
