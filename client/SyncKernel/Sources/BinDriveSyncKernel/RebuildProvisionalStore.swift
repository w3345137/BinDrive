import Foundation
import CryptoKit
import Darwin

/// Local evidence for a proposed File Provider reimport response. A reservation
/// is neither proof that the system accepted it nor a NAS object or receipt.
public struct RebuildProvisionalReservation: Codable, Equatable, Sendable {
    public enum Body: String, Codable, Sendable { case directory, dataless, protectedFile }
    public let requestID, provisionalID, parentID, name: String
    public let body: Body
    public let protectedPayload: KernelNativePayload?
    /// Caller-owned, canonical representation of the system template fields.
    public let template: Data

    fileprivate func validate() throws {
        guard [requestID, provisionalID, parentID, name].allSatisfy(KernelEncoding.validToken),
              !name.contains("/"), name != ".", name != "..",
              !template.isEmpty, template.count <= 1_048_576 else { throw KernelError.invalidInput }
        if body == .protectedFile {
            guard let protectedPayload, protectedPayload.origin == .nativeCallback,
                  protectedPayload.requestID == requestID else { throw KernelError.invalidInput }
            try protectedPayload.validate()
        } else if protectedPayload != nil { throw KernelError.invalidInput }
    }

    /// Each retry may have a freshly cloned staging file and payload ID. Keep
    /// the first durable capture only when the new genuine callback proves the
    /// same request and complete protected body, not just a matching name.
    fileprivate func matchesReplay(_ other: Self) -> Bool {
        guard requestID == other.requestID, provisionalID == other.provisionalID,
              parentID == other.parentID, name == other.name, body == other.body, template == other.template else { return false }
        switch (protectedPayload, other.protectedPayload) {
        case (nil, nil): return true
        case let (old?, new?):
            return old.requestID == new.requestID && old.origin == new.origin && old.sha256 == new.sha256 &&
                old.md5 == new.md5 && old.byteCount == new.byteCount
        default: return false
        }
    }
}

/// A post-response observation supplied by the public File Provider identity
/// API. The caller must independently perform that observation and revalidate
/// the local generation; this record by itself never authorizes a NAS change.
public struct RebuildProvisionalObservation: Codable, Equatable, Sendable {
    public let nativeID, parentNativeID, path, rootIdentity, localIdentity, generation: String
    public init(nativeID: String, parentNativeID: String, path: String, rootIdentity: String, localIdentity: String, generation: String) {
        self.nativeID = nativeID; self.parentNativeID = parentNativeID; self.path = path; self.rootIdentity = rootIdentity
        self.localIdentity = localIdentity; self.generation = generation
    }
}

/// Two genuine observations that cannot both claim the same local source.
/// This is evidence for later reconciliation, never permission to merge them.
public struct RebuildProvisionalIdentityConflict: Equatable, Sendable {
    public let ownerRequestID, requestID: String
    public let ownerObservation, conflictingObservation: RebuildProvisionalObservation
}

/// The Finder identifier and the existing server identity have distinct roles.
/// This binding records initial evidence; it does not publish either item.
public struct RebuildProviderObjectBinding: Codable, Equatable, Sendable {
    public let requestID, providerID, canonicalID, clientID: String
    public let observation: RebuildProvisionalObservation
    public let initialRemote: NASObjectRecord
}

/// A durable quota reservation, created before opening a system staging body.
/// It is not proof that the file exists or that the system accepted a reply.
public struct RebuildCaptureSlot: Equatable, Sendable {
    public let requestID, captureName: String
    public let attempt: Int
    public let byteCount: Int64
    public let protectedPayloadID: String?
}

public struct RebuildCaptureFileIdentity: Codable, Equatable, Sendable {
    public let device, inode, links: UInt64
    public let uid, mode: UInt32
    public let size, mtimeSeconds, mtimeNanoseconds, ctimeSeconds, ctimeNanoseconds, birthSeconds, birthNanoseconds: Int64
    public init(device: UInt64, inode: UInt64, links: UInt64, uid: UInt32, mode: UInt32, size: Int64,
                mtimeSeconds: Int64, mtimeNanoseconds: Int64, ctimeSeconds: Int64, ctimeNanoseconds: Int64,
                birthSeconds: Int64 = 0, birthNanoseconds: Int64 = 0) {
        self.device = device; self.inode = inode; self.links = links; self.uid = uid; self.mode = mode; self.size = size
        self.mtimeSeconds = mtimeSeconds; self.mtimeNanoseconds = mtimeNanoseconds
        self.ctimeSeconds = ctimeSeconds; self.ctimeNanoseconds = ctimeNanoseconds
        self.birthSeconds = birthSeconds; self.birthNanoseconds = birthNanoseconds
    }
}

public struct RebuildCaptureRetirement: Codable, Equatable, Sendable {
    public let requestID, captureName, payloadID, providerID, canonicalID: String
    public let directory, body, sidecar: RebuildCaptureFileIdentity
    public let system: RebuildProvisionalObservation
    public let remote: NASObjectRecord
    public let contentVersion, metadataVersion: Data
}

public struct RebuildCaptureRetirementCandidate: Equatable, Sendable {
    public let captureName, providerID: String
    public let contentVersion, metadataVersion: Data
}

/// Epoch-bound view of the proposed handoff in the same SQLite database as the
/// native payload ledger. It is not wired to production File Provider yet.
public actor RebuildProvisionalStore {
    public nonisolated static let providerIDPrefix = "bindrive-rebuild-pending-"
    struct Identity: Codable, Equatable {
        let scope, domain, ledgerID, epoch, rootIdentity, backingSHA256, planSHA256: String
    }
    private let db: SQLiteConnection
    private let identity: Identity
    public nonisolated let contextID: String
    private let lockBaseURL: URL
    private let lockDirectoryName: String

    public init(ledger: SyncKernelStore, epoch: String, rootIdentity: String,
                backingSHA256: String, planSHA256: String) async throws {
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        guard [scope, domain, ledgerID, epoch, rootIdentity].allSatisfy(KernelEncoding.validToken),
              [backingSHA256, planSHA256].allSatisfy(KernelEncoding.validHash) else { throw KernelError.invalidInput }
        let identity = Identity(scope: scope, domain: domain, ledgerID: ledgerID, epoch: epoch, rootIdentity: rootIdentity,
                                backingSHA256: backingSHA256, planSHA256: planSHA256)
        let url = ledger.databaseURL
        // Reopen through the kernel's full schema/owner validator; never
        // create a fresh journal beside a missing or older active ledger.
        let checked = try SyncKernelStore(url: url, scopeID: scope, domainID: domain)
        guard await checked.ledgerID == ledgerID else { throw KernelError.wrongScope }
        let db = try SQLiteConnection(url: url, create: false)
        try db.execute("PRAGMA journal_mode=WAL"); try db.execute("PRAGMA synchronous=FULL")
        let encoded = try KernelEncoding.encode(identity), contextID = KernelEncoding.hash(Data(encoded.utf8))
        try db.transaction {
            guard try db.scalar("PRAGMA user_version") == String(SyncKernelStore.currentSchemaVersion),
                  try db.scalar("SELECT ledger_id FROM adapter_identity WHERE slot=1") == ledgerID else { throw KernelError.wrongScope }
            try db.execute("INSERT OR IGNORE INTO provisional_contexts(context_id,payload) VALUES(?,?)", [.text(contextID), .text(encoded)])
            guard try db.scalar("SELECT payload FROM provisional_contexts WHERE context_id=?", [.text(contextID)]) == encoded else { throw KernelError.conflict }
        }
        self.db = db; self.identity = identity; self.contextID = contextID
        self.lockBaseURL = url.deletingLastPathComponent().standardizedFileURL
        self.lockDirectoryName = url.lastPathComponent + ".provisional-locks"
    }

    /// Acquire before capturing a real callback and retain through completion.
    /// A busy stripe waits for an ordinary system retry; never fake a response.
    public func acquireRequestLock(requestID: String) throws -> RebuildProvisionalRequestLock {
        try RebuildProvisionalRequestLock.acquire(baseURL: lockBaseURL, directoryName: lockDirectoryName, requestID: requestID)
    }

    private func captureName(requestID: String, attempt: Int) throws -> String {
        guard KernelEncoding.validToken(requestID), (0...1_000_000).contains(attempt) else { throw KernelError.invalidInput }
        let seed = try KernelEncoding.encode(attempt == 0 ? [contextID, requestID] : [contextID, requestID, String(attempt)])
        return "provisional-" + KernelEncoding.hash(Data(seed.utf8)) + ".body"
    }

    /// Reserve a bounded amount across all rebuild epochs in this ledger. The
    /// available-space sample must come from the capture volume immediately
    /// before this call; all reservations are conservatively counted even if
    /// APFS clones have not yet consumed their full logical size. A single
    /// file larger than the window may run alone if it still fits above the
    /// free-space floor. Retries reuse the same slot and capture name.
    ///
    /// A slot is intentionally never released here: crash recovery and a
    /// receipt-verified filesystem retirement must be wired before production.
    public func reserveCapture(requestID: String, byteCount: Int64, availableBytes: Int64,
                               freeSpaceFloor: Int64, windowBytes: Int64,
                               lock: RebuildProvisionalRequestLock) throws -> RebuildCaptureSlot {
        guard KernelEncoding.validToken(requestID), byteCount >= 0, availableBytes >= 0,
              freeSpaceFloor >= 0, windowBytes > 0 else { throw KernelError.invalidInput }
        try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
        return try db.transaction {
            try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
            if let row = try db.rows("SELECT capture_name,attempt,byte_count,payload_id FROM provisional_capture_slots WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]).first {
                guard row.count == 4, let attempt = row[1].flatMap(Int.init), let name = row[0],
                      name == (try captureName(requestID: requestID, attempt: attempt)),
                      let value = row[2].flatMap(Int64.init), value == byteCount,
                      try db.scalar("SELECT 1 FROM provisional_capture_retirements WHERE capture_name=?", [.text(name)]) == nil else { throw KernelError.conflict }
                if let payloadID = row[3] {
                    guard let raw = try db.scalar("SELECT payload FROM native_payloads WHERE id=?", [.text(payloadID)]) else { throw KernelError.conflict }
                    let payload = try JSONDecoder().decode(KernelNativePayload.self, from: Data(raw.utf8))
                    guard payload.requestID == requestID, payload.captureID == name, payload.byteCount == value,
                          payload.origin == .nativeCallback else { throw KernelError.conflict }
                }
                return RebuildCaptureSlot(requestID: requestID, captureName: name, attempt: attempt, byteCount: value, protectedPayloadID: row[3])
            }
            guard try db.scalar("SELECT 1 FROM provisional_capture_retirements WHERE context_id=? AND request_id=? AND phase<>'completed' LIMIT 1", [.text(contextID), .text(requestID)]) == nil,
                  let attempt = Int(try db.scalar("SELECT COUNT(*) FROM provisional_capture_retirements WHERE context_id=? AND request_id=? AND phase='completed'", [.text(contextID), .text(requestID)]) ?? ""),
                  (0...1_000_000).contains(attempt) else { throw KernelError.notReady }
            let name = try captureName(requestID: requestID, attempt: attempt)
            guard let count = Int(try db.scalar("SELECT COUNT(*) FROM provisional_capture_slots") ?? ""), count < 64,
                  let used = Int64(try db.scalar("SELECT COALESCE(SUM(byte_count),0) FROM provisional_capture_slots") ?? ""), used >= 0,
                  availableBytes >= freeSpaceFloor else { throw KernelError.notReady }
            let (total, overflow) = used.addingReportingOverflow(byteCount)
            guard !overflow, total <= availableBytes - freeSpaceFloor,
                  total <= windowBytes || (count == 0 && byteCount > windowBytes) else { throw KernelError.notReady }
            try db.execute("INSERT INTO provisional_capture_slots(context_id,request_id,capture_name,attempt,byte_count) VALUES(?,?,?,?,?)",
                           [.text(contextID), .text(requestID), .text(name), .integer(Int64(attempt)), .integer(byteCount)])
            return RebuildCaptureSlot(requestID: requestID, captureName: name, attempt: attempt, byteCount: byteCount, protectedPayloadID: nil)
        }
    }

    /// Attach an already durable and verified native payload to its original
    /// slot. A crash between payload retention and this transaction is
    /// recoverable using the deterministic capture name; this method never
    /// opens or deletes the underlying file.
    public func attachCapture(requestID: String, payload: KernelNativePayload,
                              lock: RebuildProvisionalRequestLock) throws -> RebuildCaptureSlot {
        try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
        try payload.validate()
        return try db.transaction {
            try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
            guard payload.requestID == requestID, payload.origin == .nativeCallback,
                  try db.scalar("SELECT payload FROM native_payloads WHERE id=?", [.text(payload.id)]) == KernelEncoding.encode(payload),
                  let row = try db.rows("SELECT capture_name,attempt,byte_count,payload_id FROM provisional_capture_slots WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]).first,
                  row.count == 4, let attempt = row[1].flatMap(Int.init), row[0] == payload.captureID,
                  payload.captureID == (try captureName(requestID: requestID, attempt: attempt)),
                  row[2].flatMap(Int64.init) == payload.byteCount,
                  try db.scalar("SELECT 1 FROM provisional_capture_retirements WHERE capture_name=?", [.text(payload.captureID)]) == nil else { throw KernelError.conflict }
            if let old = row[3] { guard old == payload.id else { throw KernelError.conflict } }
            else {
                try db.execute("UPDATE provisional_capture_slots SET payload_id=? WHERE context_id=? AND request_id=? AND payload_id IS NULL",
                               [.text(payload.id), .text(contextID), .text(requestID)])
                guard db.changes == 1 else { throw KernelError.conflict }
            }
            return RebuildCaptureSlot(requestID: requestID, captureName: payload.captureID, attempt: attempt, byteCount: payload.byteCount, protectedPayloadID: payload.id)
        }
    }

    public func captureSlot(requestID: String) throws -> RebuildCaptureSlot? {
        guard KernelEncoding.validToken(requestID) else { throw KernelError.invalidInput }
        guard let row = try db.rows("SELECT capture_name,attempt,byte_count,payload_id FROM provisional_capture_slots WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]).first else { return nil }
        guard row.count == 4, let name = row[0], let attempt = row[1].flatMap(Int.init),
              name == (try captureName(requestID: requestID, attempt: attempt)),
              let bytes = row[2].flatMap(Int64.init), bytes >= 0 else { throw KernelError.conflict }
        if let payloadID = row[3] {
            guard let raw = try db.scalar("SELECT payload FROM native_payloads WHERE id=?", [.text(payloadID)]) else { throw KernelError.conflict }
            let payload = try JSONDecoder().decode(KernelNativePayload.self, from: Data(raw.utf8))
            guard payload.id == payloadID, payload.requestID == requestID, payload.captureID == name,
                  payload.byteCount == bytes, payload.origin == .nativeCallback else { throw KernelError.conflict }
        }
        return RebuildCaptureSlot(requestID: requestID, captureName: name, attempt: attempt, byteCount: bytes, protectedPayloadID: row[3])
    }

    /// Recover a reservation that crashed before writing any body or sidecar.
    /// The fixed ledger-owned capture directory is checked while holding the
    /// same request lock and SQLite transaction. Existing or ambiguous files,
    /// retained payloads, and prepared Finder responses are never removed.
    @discardableResult
    public func abandonEmptyCapture(requestID: String, lock: RebuildProvisionalRequestLock) throws -> Bool {
        try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
        return try db.transaction {
            try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
            guard let row = try db.rows("SELECT capture_name,attempt,payload_id FROM provisional_capture_slots WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]).first else { return false }
            guard row.count == 3, let name = row[0], let attempt = row[1].flatMap(Int.init),
                  name == (try captureName(requestID: requestID, attempt: attempt)), row[2] == nil,
                  try db.scalar("SELECT 1 FROM provisional_reservations WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]) == nil,
                  try db.scalar("SELECT 1 FROM native_payloads WHERE json_extract(payload,'$.captureID')=? LIMIT 1", [.text(name)]) == nil,
                  try db.scalar("SELECT 1 FROM protected_captures WHERE capture_id=? LIMIT 1", [.text(name)]) == nil else { return false }
            let base = Darwin.open(lockBaseURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard base >= 0 else { throw KernelError.unsafeDatabase }
            defer { Darwin.close(base) }
            var baseStat = stat(), basePath = stat()
            guard fstat(base, &baseStat) == 0, lstat(lockBaseURL.path, &basePath) == 0,
                  baseStat.st_uid == geteuid(), baseStat.st_mode & 0o077 == 0,
                  baseStat.st_dev == basePath.st_dev, baseStat.st_ino == basePath.st_ino else { throw KernelError.unsafeDatabase }
            let captures = openat(base, "Captures", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if captures < 0 {
                guard errno == ENOENT else { throw KernelError.unsafeDatabase }
                var missing = stat()
                guard fstatat(base, "Captures", &missing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw KernelError.conflict }
            } else {
                defer { Darwin.close(captures) }
                var dir = stat(), entry = stat()
                guard fstat(captures, &dir) == 0, fstatat(base, "Captures", &entry, AT_SYMLINK_NOFOLLOW) == 0,
                      dir.st_mode & S_IFMT == S_IFDIR, dir.st_uid == geteuid(), dir.st_mode & 0o077 == 0,
                      dir.st_dev == entry.st_dev, dir.st_ino == entry.st_ino else { throw KernelError.unsafeDatabase }
                for candidate in [name, name + ".json"] {
                    var value = stat()
                    if fstatat(captures, candidate, &value, AT_SYMLINK_NOFOLLOW) == 0 { return false }
                    guard errno == ENOENT else { throw KernelError.unsafeDatabase }
                }
                var final = stat()
                guard fstatat(base, "Captures", &final, AT_SYMLINK_NOFOLLOW) == 0,
                      final.st_dev == dir.st_dev, final.st_ino == dir.st_ino else { throw KernelError.conflict }
            }
            try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
            try db.execute("DELETE FROM provisional_capture_slots WHERE context_id=? AND request_id=? AND payload_id IS NULL", [.text(contextID), .text(requestID)])
            guard db.changes == 1 else { throw KernelError.conflict }
            return true
        }
    }

    /// Reserve an ID before any genuine completion is invoked. The caller
    /// must also prove the ID is unused in its catalog and by the system, and
    /// validate the capture and its bytes against the durable native ledger.
    public func reserve(requestID: String, parentID: String, name: String, body: RebuildProvisionalReservation.Body,
                        protectedPayload: KernelNativePayload?, template: Data,
                        lock: RebuildProvisionalRequestLock) throws -> RebuildProvisionalReservation {
        guard KernelEncoding.validToken(requestID) else { throw KernelError.invalidInput }
        try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
        let id = try provisionalID(requestID: requestID)
        let value = RebuildProvisionalReservation(requestID: requestID, provisionalID: id, parentID: parentID,
            name: name, body: body, protectedPayload: protectedPayload, template: template)
        try value.validate()
        let result: RebuildProvisionalReservation? = try db.transaction {
            try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
            if let payload = value.protectedPayload {
                guard try db.scalar("SELECT payload FROM native_payloads WHERE id=?", [.text(payload.id)]) == KernelEncoding.encode(payload) else { throw KernelError.conflict }
            }
            if let previous = try reservation(requestID: requestID) {
                if !previous.matchesReplay(value) {
                    let encoded = try KernelEncoding.encode(value)
                    let digest = KernelEncoding.hash(Data(encoded.utf8))
                    try db.execute("INSERT OR IGNORE INTO provisional_replay_conflicts(context_id,request_id,digest,parent_id,payload_id,payload) VALUES(?,?,?,?,?,?)",
                                   [.text(contextID), .text(requestID), .text(digest), .text(value.parentID),
                                    value.protectedPayload.map { .text($0.id) } ?? .null, .text(encoded)])
                    return nil
                }
                guard try db.scalar("SELECT 1 FROM provisional_replay_conflicts WHERE context_id=? AND request_id=? LIMIT 1", [.text(contextID), .text(requestID)]) == nil else { return nil }
                guard try !hasIdentityConflict(requestID: requestID) else { return nil }
                return previous
            }
            try db.execute("INSERT INTO provisional_reservations(context_id,request_id,native_id,parent_id,presentation_key,payload_id,payload) VALUES(?,?,?,?,?,?,?)",
                           [.text(contextID), .text(requestID), .text(id), .text(parentID), .text(RebuildPublicationGate.key(name)),
                            value.protectedPayload.map { .text($0.id) } ?? .null,
                            .text(try KernelEncoding.encode(value))])
            return value
        }
        guard let result else { throw KernelError.conflict }
        return result
    }

    public func reservation(requestID: String) throws -> RebuildProvisionalReservation? {
        guard let row = try db.rows("SELECT native_id,parent_id,presentation_key,payload_id,payload FROM provisional_reservations WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]).first,
              row.count == 5, let raw = row[4] else { return nil }
        let value = try JSONDecoder().decode(RebuildProvisionalReservation.self, from: Data(raw.utf8))
        try value.validate()
        guard value.requestID.utf8.elementsEqual(requestID.utf8), value.provisionalID == (try provisionalID(requestID: requestID)),
              row[0] == value.provisionalID, row[1] == value.parentID,
              row[2] == RebuildPublicationGate.key(value.name), row[3] == value.protectedPayload?.id else { throw KernelError.conflict }
        if let payload = value.protectedPayload {
            guard try db.scalar("SELECT payload FROM native_payloads WHERE id=?", [.text(payload.id)]) == KernelEncoding.encode(payload) else { throw KernelError.conflict }
        }
        return value
    }

    /// A prepared response must be available to item(for:) even before its
    /// completion; returning it here does not publish it in enumeration.
    public func reservation(provisionalID: String) throws -> RebuildProvisionalReservation? {
        guard KernelEncoding.validToken(provisionalID) else { throw KernelError.invalidInput }
        guard let request = try db.scalar("SELECT request_id FROM provisional_reservations WHERE context_id=? AND native_id=?", [.text(contextID), .text(provisionalID)]),
              let value = try reservation(requestID: request), value.provisionalID == provisionalID else { return nil }
        return value
    }

    /// A prepared reply is only a candidate: the system may not have accepted
    /// it. The worker must independently observe the provider ID and source.
    public func reservationsNeedingObservation(afterID: String = "", limit: Int = 32) throws -> [RebuildProvisionalReservation] {
        guard (afterID.isEmpty || KernelEncoding.validToken(afterID)), (1...128).contains(limit) else { throw KernelError.invalidInput }
        let rows = try db.rows("""
            SELECT r.request_id FROM provisional_reservations r
            WHERE r.context_id=? AND r.observation IS NULL AND r.native_id>?
              AND EXISTS (SELECT 1 FROM provisional_presentations p WHERE p.context_id=r.context_id AND p.request_id=r.request_id)
              AND NOT EXISTS (SELECT 1 FROM provisional_replay_conflicts c WHERE c.context_id=r.context_id AND c.request_id=r.request_id)
              AND NOT EXISTS (SELECT 1 FROM provisional_identity_conflicts c WHERE c.context_id=r.context_id AND (c.request_id=r.request_id OR c.owner_request_id=r.request_id))
            ORDER BY r.native_id LIMIT ?
            """, [.text(contextID), .text(afterID), .integer(Int64(limit))])
        return try rows.map { row in
            guard let request = row.first ?? nil, let value = try reservation(requestID: request) else { throw KernelError.conflict }
            return value
        }
    }

    /// Observed objects still need a separate ownership check before they can
    /// use an existing NAS identity. Local-only candidates may also appear.
    public func observedReservationsNeedingBinding(afterID: String = "", limit: Int = 32) throws -> [RebuildProvisionalReservation] {
        guard (afterID.isEmpty || KernelEncoding.validToken(afterID)), (1...128).contains(limit) else { throw KernelError.invalidInput }
        let rows = try db.rows("""
            SELECT r.request_id FROM provisional_reservations r
            WHERE r.context_id=? AND r.observation IS NOT NULL AND r.native_id>?
              AND NOT EXISTS (SELECT 1 FROM provisional_object_bindings b WHERE b.context_id=r.context_id AND b.request_id=r.request_id)
              AND NOT EXISTS (SELECT 1 FROM provisional_replay_conflicts c WHERE c.context_id=r.context_id AND c.request_id=r.request_id)
              AND NOT EXISTS (SELECT 1 FROM provisional_identity_conflicts c WHERE c.context_id=r.context_id AND (c.request_id=r.request_id OR c.owner_request_id=r.request_id))
            ORDER BY r.native_id LIMIT ?
            """, [.text(contextID), .text(afterID), .integer(Int64(limit))])
        return try rows.map { row in
            guard let request = row.first ?? nil, let value = try reservation(requestID: request),
                  try observation(requestID: request) != nil else { throw KernelError.conflict }
            return value
        }
    }

    /// Candidates may be local-only or ambiguous; the frozen plan and fresh
    /// two-sided checks decide which, never the absence of a binding alone.
    public func observedReservationsNeedingLocalCreation(afterID: String = "", limit: Int = 32) throws -> [RebuildProvisionalReservation] {
        guard (afterID.isEmpty || KernelEncoding.validToken(afterID)), (1...128).contains(limit) else { throw KernelError.invalidInput }
        let rows = try db.rows("""
            SELECT r.request_id FROM provisional_reservations r
            WHERE r.context_id=? AND r.observation IS NOT NULL AND r.native_id>?
              AND NOT EXISTS (SELECT 1 FROM provisional_object_bindings b WHERE b.context_id=r.context_id AND b.request_id=r.request_id)
              AND NOT EXISTS (SELECT 1 FROM provisional_local_creations n WHERE n.context_id=r.context_id AND n.request_id=r.request_id)
              AND NOT EXISTS (SELECT 1 FROM provisional_replay_conflicts c WHERE c.context_id=r.context_id AND c.request_id=r.request_id)
              AND NOT EXISTS (SELECT 1 FROM provisional_identity_conflicts c WHERE c.context_id=r.context_id AND (c.request_id=r.request_id OR c.owner_request_id=r.request_id))
            ORDER BY r.native_id LIMIT ?
            """, [.text(contextID), .text(afterID), .integer(Int64(limit))])
        return try rows.map { row in
            guard let request = row.first ?? nil, let value = try reservation(requestID: request),
                  try observation(requestID: request) != nil else { throw KernelError.conflict }
            return value
        }
    }

    /// Shared by the Finder projection and the journal so a prepared content
    /// version cannot be replaced with one belonging to another body or ID.
    public nonisolated static func contentVersion(for reservation: RebuildProvisionalReservation) -> Data {
        let bodyVersion = reservation.protectedPayload?.sha256 ?? reservation.body.rawValue
        return contentVersion(provisionalID: reservation.provisionalID, bodyVersion: bodyVersion)
    }

    public nonisolated static func contentVersion(provisionalID: String, bodyVersion: String) -> Data {
        Data(SHA256.hash(data: Data("provisional-content-v1\0\(provisionalID)\0\(bodyVersion)".utf8)))
    }

    /// Record exactly what the extension is about to return. Preparation is
    /// not a system ACK; a future callback must independently return this same
    /// version and the current source/NAS identity must still be observed.
    public func preparePresentation(requestID: String, contentVersion: Data, metadataVersion: Data) throws {
        guard contentVersion.count == 32, metadataVersion.count == 32 else { throw KernelError.invalidInput }
        try db.transaction {
            guard let reserved = try reservation(requestID: requestID),
                  contentVersion == Self.contentVersion(for: reserved) else { throw KernelError.conflict }
            let values: [SQLValue] = [.text(contextID), .text(requestID), .text(contentVersion.base64EncodedString()), .text(metadataVersion.base64EncodedString())]
            if try db.scalar("SELECT 1 FROM provisional_presentations WHERE context_id=? AND request_id=? AND content_version=? AND metadata_version=?", values) != nil { return }
            guard let count = Int(try db.scalar("SELECT COUNT(*) FROM provisional_presentations WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]) ?? ""),
                  count < 16 else { throw KernelError.notReady }
            try db.execute("INSERT INTO provisional_presentations(context_id,request_id,content_version,metadata_version) VALUES(?,?,?,?)", values)
        }
    }

    /// Resolve an observed system base only while the bound NAS object is
    /// still the exact initial version. This returns evidence, never approval
    /// to overwrite; the caller must perform a conditional mutation and its
    /// own fresh system/parent observations after this snapshot.
    public func unchangedBaseline(providerID: String, contentVersion: Data, metadataVersion: Data,
                                  observedDomainID: String, currentSystem: RebuildProvisionalObservation, currentRemote: NASObjectRecord,
                                  currentPhysical: NASObjectObservation) throws -> RebuildProviderObjectBinding? {
        guard KernelEncoding.validToken(providerID), contentVersion.count == 32, metadataVersion.count == 32 else { throw KernelError.invalidInput }
        try db.execute("BEGIN DEFERRED")
        do {
            let binding = try unchangedBaselineInSnapshot(providerID: providerID, contentVersion: contentVersion, metadataVersion: metadataVersion,
                observedDomainID: observedDomainID, currentSystem: currentSystem, currentRemote: currentRemote, currentPhysical: currentPhysical)
            try db.execute("COMMIT")
            return binding
        } catch { try? db.execute("ROLLBACK"); throw error }
    }

    private func unchangedBaselineInSnapshot(providerID: String, contentVersion: Data, metadataVersion: Data,
                                             observedDomainID: String, currentSystem: RebuildProvisionalObservation,
                                             currentRemote: NASObjectRecord, currentPhysical: NASObjectObservation) throws -> RebuildProviderObjectBinding? {
        guard let binding = try existingBinding(providerID: providerID),
              let reserved = try reservation(requestID: binding.requestID),
              contentVersion == Self.contentVersion(for: reserved),
              try db.scalar("SELECT 1 FROM provisional_presentations WHERE context_id=? AND request_id=? AND content_version=? AND metadata_version=?",
                            [.text(contextID), .text(binding.requestID), .text(contentVersion.base64EncodedString()), .text(metadataVersion.base64EncodedString())]) != nil,
              observedDomainID == identity.domain, currentSystem.nativeID == providerID, currentSystem.rootIdentity == binding.observation.rootIdentity,
              currentSystem.localIdentity == binding.observation.localIdentity,
              [currentSystem.parentNativeID, currentSystem.generation].allSatisfy(KernelEncoding.validToken),
              KernelEncoding.validPath(currentSystem.path), !RebuildSourceIdentity.isSystemTrashPath(currentSystem.path),
              currentRemote == binding.initialRemote, currentPhysical == currentRemote.observation,
              let raw = try db.scalar("SELECT payload FROM object_versions WHERE object_id=? AND deleted=0", [.text(binding.canonicalID)]),
              try JSONDecoder().decode(KernelObjectVersion.self, from: Data(raw.utf8)).record == currentRemote,
              try db.scalar("SELECT 1 FROM operations WHERE object_id=? AND state<>'committed' LIMIT 1", [.text(binding.canonicalID)]) == nil else { return nil }
        return binding
    }

    /// Fence a protected capture only after the system, original local
    /// generation and the exact NAS baseline agree. This transaction never
    /// removes a file. The supplied file identities must be measured from the
    /// private capture directory after verifying the complete bytes/sidecar.
    public func prepareCaptureRetirement(requestID: String, payload: KernelNativePayload,
                                         directory: RebuildCaptureFileIdentity, body: RebuildCaptureFileIdentity,
                                         sidecar: RebuildCaptureFileIdentity, contentVersion: Data, metadataVersion: Data,
                                         observedDomainID: String, currentSystem: RebuildProvisionalObservation,
                                         currentLocal: LocalInventoryResult, currentRemote: NASObjectRecord,
                                         currentPhysical: NASObjectObservation,
                                         lock: RebuildProvisionalRequestLock) throws -> RebuildCaptureRetirement {
        try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
        try payload.validate()
        guard contentVersion.count == 32, metadataVersion.count == 32 else { throw KernelError.invalidInput }
        return try db.transaction {
            try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
            guard let reserved = try reservation(requestID: requestID), reserved.body == .protectedFile,
                  let original = reserved.protectedPayload,
                  let binding = try unchangedBaselineInSnapshot(providerID: reserved.provisionalID, contentVersion: contentVersion,
                      metadataVersion: metadataVersion, observedDomainID: observedDomainID, currentSystem: currentSystem,
                      currentRemote: currentRemote, currentPhysical: currentPhysical),
                  currentSystem == binding.observation, currentLocal.status == "present", currentLocal.kind == .file,
                  currentLocal.presence == .materialized, currentLocal.path == currentSystem.path,
                  currentLocal.rootIdentity == currentSystem.rootIdentity, currentLocal.identity == currentSystem.localIdentity,
                  currentLocal.generation == currentSystem.generation, currentLocal.size == payload.byteCount,
                  payload.origin == .nativeCallback, payload.requestID == requestID,
                  payload.sha256 == original.sha256, payload.md5 == original.md5, payload.byteCount == original.byteCount,
                  currentRemote.observation.kind == "file", currentRemote.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5),
                  try db.scalar("SELECT payload FROM native_payloads WHERE id=? AND operation_id IS NULL", [.text(payload.id)]) == KernelEncoding.encode(payload),
                  let row = try db.rows("SELECT capture_name,attempt,byte_count,payload_id FROM provisional_capture_slots WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]).first,
                  row.count == 4, let attempt = row[1].flatMap(Int.init), row[0] == payload.captureID,
                  payload.captureID == (try captureName(requestID: requestID, attempt: attempt)),
                  row[2].flatMap(Int64.init) == payload.byteCount, row[3] == payload.id,
                  try db.scalar("SELECT 1 FROM protected_captures WHERE capture_id=? LIMIT 1", [.text(payload.captureID)]) == nil,
                  try db.scalar("SELECT 1 FROM operations WHERE json_extract(payload,'$.captureID')=? LIMIT 1", [.text(payload.captureID)]) == nil,
                  try db.scalar("SELECT 1 FROM native_changes WHERE json_extract(payload,'$.payloadID')=? LIMIT 1", [.text(payload.id)]) == nil,
                  try db.scalar("SELECT 1 FROM baseline_intents WHERE json_extract(payload,'$.observation.protectedPayloadID')=? OR json_extract(payload,'$.observation.nativeCallbackPayloadID')=? LIMIT 1", [.text(payload.id), .text(payload.id)]) == nil,
                  try db.scalar("SELECT 1 FROM native_payloads WHERE id<>? AND json_extract(payload,'$.captureID')=? LIMIT 1", [.text(payload.id), .text(payload.captureID)]) == nil else { throw KernelError.conflict }
            let identities = [directory, body, sidecar]
            guard identities.allSatisfy({ $0.device > 0 && $0.inode > 0 && $0.uid == geteuid() && $0.mode & 0o077 == 0 &&
                $0.size >= 0 && (0..<1_000_000_000).contains($0.mtimeNanoseconds) && (0..<1_000_000_000).contains($0.ctimeNanoseconds) &&
                (0..<1_000_000_000).contains($0.birthNanoseconds) }),
                  directory.mode & UInt32(S_IFMT) == UInt32(S_IFDIR),
                  body.mode & UInt32(S_IFMT) == UInt32(S_IFREG), sidecar.mode & UInt32(S_IFMT) == UInt32(S_IFREG),
                  body.links == 1, sidecar.links == 1, body.size == payload.byteCount, sidecar.size <= 65_536,
                  (body.birthSeconds != 0 || body.birthNanoseconds != 0),
                  (sidecar.birthSeconds != 0 || sidecar.birthNanoseconds != 0),
                  body.device == directory.device, sidecar.device == directory.device,
                  body.inode != sidecar.inode else { throw KernelError.unsafeDatabase }
            let proof = RebuildCaptureRetirement(requestID: requestID, captureName: payload.captureID, payloadID: payload.id,
                providerID: reserved.provisionalID, canonicalID: binding.canonicalID, directory: directory, body: body,
                sidecar: sidecar, system: currentSystem, remote: currentRemote, contentVersion: contentVersion, metadataVersion: metadataVersion)
            let encoded = try KernelEncoding.encode(proof)
            if let old = try db.rows("SELECT context_id,request_id,payload_id,proof,phase FROM provisional_capture_retirements WHERE capture_name=?", [.text(payload.captureID)]).first {
                guard old == [contextID, requestID, payload.id, encoded, "prepared"] else { throw KernelError.conflict }
                return proof
            }
            try db.execute("INSERT INTO provisional_capture_retirements(capture_name,context_id,request_id,payload_id,proof,phase) VALUES(?,?,?,?,?,'prepared')",
                           [.text(payload.captureID), .text(contextID), .text(requestID), .text(payload.id), .text(encoded)])
            return proof
        }
    }

    public func captureRetirement(captureName: String) throws -> (proof: RebuildCaptureRetirement, completed: Bool)? {
        guard KernelEncoding.validToken(captureName) else { throw KernelError.invalidInput }
        guard let row = try db.rows("SELECT request_id,payload_id,proof,phase FROM provisional_capture_retirements WHERE context_id=? AND capture_name=?", [.text(contextID), .text(captureName)]).first else { return nil }
        guard row.count == 4, let request = row[0], let payload = row[1], let raw = row[2], let phase = row[3],
              ["prepared", "completed"].contains(phase) else { throw KernelError.conflict }
        let proof = try JSONDecoder().decode(RebuildCaptureRetirement.self, from: Data(raw.utf8))
        guard proof.requestID == request, proof.captureName == captureName, proof.payloadID == payload else { throw KernelError.conflict }
        return (proof, phase == "completed")
    }

    public func pendingCaptureRetirements(limit: Int = 32) throws -> [RebuildCaptureRetirement] {
        guard (1...128).contains(limit) else { throw KernelError.invalidInput }
        return try db.rows("SELECT capture_name FROM provisional_capture_retirements WHERE context_id=? AND phase='prepared' ORDER BY capture_name LIMIT ?", [.text(contextID), .integer(Int64(limit))]).map { row in
            guard let name = row.first ?? nil, let value = try captureRetirement(captureName: name), !value.completed else { throw KernelError.conflict }
            return value.proof
        }
    }

    /// An eligible row is only a scheduling hint. The worker must freshly
    /// observe the system and NAS before it may prepare a retirement intent.
    public func captureRetirementCandidates(limit: Int = 64) throws -> [RebuildCaptureRetirementCandidate] {
        guard (1...128).contains(limit) else { throw KernelError.invalidInput }
        let rows = try db.rows("""
            SELECT s.capture_name,b.provider_id,p.content_version,p.metadata_version
            FROM provisional_capture_slots s
            JOIN provisional_object_bindings b ON b.context_id=s.context_id AND b.request_id=s.request_id
            JOIN provisional_presentations p ON p.context_id=s.context_id AND p.request_id=s.request_id
            WHERE s.context_id=? AND s.payload_id IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM provisional_capture_retirements t WHERE t.capture_name=s.capture_name)
              AND NOT EXISTS (SELECT 1 FROM provisional_replay_conflicts c WHERE c.context_id=s.context_id AND c.request_id=s.request_id)
              AND NOT EXISTS (SELECT 1 FROM provisional_identity_conflicts c WHERE c.context_id=s.context_id AND (c.request_id=s.request_id OR c.owner_request_id=s.request_id))
              AND p.rowid=(SELECT min(p2.rowid) FROM provisional_presentations p2 WHERE p2.context_id=p.context_id AND p2.request_id=p.request_id)
            ORDER BY s.capture_name LIMIT ?
            """, [.text(contextID), .integer(Int64(limit))])
        return try rows.map { row in
            guard row.count == 4, let name = row[0], let provider = row[1], let contentText = row[2], let metadataText = row[3],
                  let content = Data(base64Encoded: contentText), content.count == 32,
                  let metadata = Data(base64Encoded: metadataText), metadata.count == 32,
                  content.base64EncodedString() == contentText, metadata.base64EncodedString() == metadataText else { throw KernelError.conflict }
            return RebuildCaptureRetirementCandidate(captureName: name, providerID: provider, contentVersion: content, metadataVersion: metadata)
        }
    }

    /// Only a completed, still-bound retirement may stand in for an absent
    /// old capture during a genuine, newly protected identical replay.
    public func hasCompletedRetirement(payloadID: String, requestID: String) throws -> Bool {
        guard KernelEncoding.validToken(payloadID), KernelEncoding.validToken(requestID),
              let name = try db.scalar("SELECT capture_name FROM provisional_capture_retirements WHERE context_id=? AND request_id=? AND payload_id=? AND phase='completed'", [.text(contextID), .text(requestID), .text(payloadID)]) else { return false }
        guard let value = try captureRetirement(captureName: name), value.completed,
              value.proof.payloadID == payloadID, value.proof.requestID == requestID,
              let reserved = try reservation(requestID: requestID), reserved.protectedPayload?.id == payloadID,
              let binding = try existingBinding(providerID: reserved.provisionalID), binding.canonicalID == value.proof.canonicalID else { throw KernelError.conflict }
        return true
    }

    /// Keep the identity-conflict check and short private-file unlink in one
    /// SQLite writer transaction. The callback must not perform network or
    /// system queries; a crash rolls back this transaction while the already
    /// committed retirement intent remains available for recovery.
    public func withCaptureRetirementFence<T: Sendable>(captureName: String, lock: RebuildProvisionalRequestLock,
                                                          _ body: @Sendable (RebuildCaptureRetirement) throws -> T) throws -> T {
        guard let initial = try captureRetirement(captureName: captureName), !initial.completed else { throw KernelError.notReady }
        try lock.verify(requestID: initial.proof.requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
        return try db.transaction {
            guard let current = try captureRetirement(captureName: captureName), !current.completed, current.proof == initial.proof,
                  let binding = try existingBinding(providerID: current.proof.providerID),
                  binding.canonicalID == current.proof.canonicalID,
                  let slot = try captureSlot(requestID: current.proof.requestID), slot.captureName == captureName,
                  slot.protectedPayloadID == current.proof.payloadID else { throw KernelError.conflict }
            try lock.verify(requestID: current.proof.requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
            return try body(current.proof)
        }
    }

    /// Release capacity only after the prepared capture and sidecar are both
    /// absent from the same verified directory and that directory is synced.
    /// Actual unlinking is a separate, restartable adapter operation.
    @discardableResult
    public func completeCaptureRetirement(captureName: String, lock: RebuildProvisionalRequestLock) throws -> Bool {
        guard let initial = try captureRetirement(captureName: captureName) else { throw KernelError.notReady }
        let requestID = initial.proof.requestID
        try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
        return try db.transaction {
            try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
            guard let current = try captureRetirement(captureName: captureName), current.proof == initial.proof else { throw KernelError.conflict }
            if current.completed { return false }
            let proof = current.proof
            guard let row = try db.rows("SELECT capture_name,attempt,payload_id FROM provisional_capture_slots WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]).first,
                  row.count == 3, let attempt = row[1].flatMap(Int.init), row[0] == captureName, row[2] == proof.payloadID,
                  captureName == (try self.captureName(requestID: requestID, attempt: attempt)) else { throw KernelError.conflict }
            let base = Darwin.open(lockBaseURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard base >= 0 else { throw KernelError.unsafeDatabase }
            defer { Darwin.close(base) }
            let directory = openat(base, "Captures", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw KernelError.unsafeDatabase }
            defer { Darwin.close(directory) }
            var actual = stat(), entry = stat(), baseActual = stat(), basePath = stat()
            guard fstat(base, &baseActual) == 0, lstat(lockBaseURL.path, &basePath) == 0,
                  baseActual.st_dev == basePath.st_dev, baseActual.st_ino == basePath.st_ino,
                  fstat(directory, &actual) == 0, fstatat(base, "Captures", &entry, AT_SYMLINK_NOFOLLOW) == 0,
                  UInt64(bitPattern: Int64(actual.st_dev)) == proof.directory.device, actual.st_ino == proof.directory.inode,
                  actual.st_dev == entry.st_dev, actual.st_ino == entry.st_ino, actual.st_uid == geteuid(),
                  actual.st_mode & S_IFMT == S_IFDIR, actual.st_mode & 0o077 == 0 else { throw KernelError.unsafeDatabase }
            for name in [captureName, captureName + ".json"] {
                var value = stat()
                if fstatat(directory, name, &value, AT_SYMLINK_NOFOLLOW) == 0 { return false }
                guard errno == ENOENT else { throw KernelError.unsafeDatabase }
            }
            guard fsync(directory) == 0 else { throw KernelError.unsafeDatabase }
            try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
            try db.execute("DELETE FROM provisional_capture_slots WHERE context_id=? AND request_id=? AND capture_name=? AND payload_id=?",
                           [.text(contextID), .text(requestID), .text(captureName), .text(proof.payloadID)])
            guard db.changes == 1 else { throw KernelError.conflict }
            try db.execute("UPDATE provisional_capture_retirements SET phase='completed' WHERE capture_name=? AND context_id=? AND phase='prepared'", [.text(captureName), .text(contextID)])
            guard db.changes == 1 else { throw KernelError.conflict }
            return true
        }
    }

    /// Conflicting callbacks remain recoverable and are not executable work.
    /// A future reconciliation must select a generation using a fresh native
    /// observation; a retry must not silently replace either captured body.
    public func conflictingReplays(requestID: String) throws -> [RebuildProvisionalReservation] {
        guard let original = try reservation(requestID: requestID) else { return [] }
        return try db.rows("SELECT digest,parent_id,payload_id,payload FROM provisional_replay_conflicts WHERE context_id=? AND request_id=? ORDER BY digest", [.text(contextID), .text(requestID)]).map { row in
            guard row.count == 4, let digest = row[0], let raw = row[3], KernelEncoding.hash(Data(raw.utf8)) == digest else { throw KernelError.conflict }
            let value = try JSONDecoder().decode(RebuildProvisionalReservation.self, from: Data(raw.utf8))
            try value.validate()
            guard value.requestID.utf8.elementsEqual(requestID.utf8), value.provisionalID == original.provisionalID,
                  row[1] == value.parentID, row[2] == value.protectedPayload?.id else { throw KernelError.conflict }
            if let payload = value.protectedPayload {
                guard try db.scalar("SELECT payload FROM native_payloads WHERE id=?", [.text(payload.id)]) == KernelEncoding.encode(payload) else { throw KernelError.conflict }
            }
            return value
        }
    }

    /// Only identity-observed children may be considered for enumeration.
    /// A caller still needs its parent/version and collision publication gates.
    public func observedChildren(parentID: String, afterID: String = "", limit: Int = 256) throws -> [RebuildProvisionalReservation] {
        guard KernelEncoding.validToken(parentID), (afterID.isEmpty || KernelEncoding.validToken(afterID)),
              (1...512).contains(limit) else { throw KernelError.invalidInput }
        try db.execute("BEGIN DEFERRED")
        do {
            // Include still-unobserved reservations: publishing the first of
            // two colliding names can make File Provider bounce the second.
            guard try db.scalar("SELECT 1 FROM provisional_reservations WHERE context_id=? AND parent_id=? GROUP BY presentation_key HAVING count(*)>1 LIMIT 1", [.text(contextID), .text(parentID)]) == nil else {
                throw KernelError.conflict
            }
            guard try db.scalar("SELECT 1 FROM provisional_reservations r JOIN provisional_replay_conflicts c ON c.context_id=r.context_id AND c.request_id=r.request_id WHERE r.context_id=? AND r.parent_id=? LIMIT 1", [.text(contextID), .text(parentID)]) == nil,
                  try db.scalar("SELECT 1 FROM provisional_replay_conflicts WHERE context_id=? AND parent_id=? LIMIT 1", [.text(contextID), .text(parentID)]) == nil,
                  try db.scalar("SELECT 1 FROM provisional_identity_conflicts c JOIN provisional_reservations r ON r.context_id=c.context_id AND (r.request_id=c.request_id OR r.request_id=c.owner_request_id) WHERE c.context_id=? AND r.parent_id=? LIMIT 1", [.text(contextID), .text(parentID)]) == nil else {
                throw KernelError.conflict
            }
            let rows = try db.rows("SELECT request_id FROM provisional_reservations WHERE context_id=? AND parent_id=? AND observation IS NOT NULL AND native_id>? ORDER BY native_id LIMIT ?",
                                   [.text(contextID), .text(parentID), .text(afterID), .integer(Int64(limit))])
            let result = try rows.map { row in
                guard let requestID = row.first ?? nil, let value = try reservation(requestID: requestID),
                      value.parentID == parentID, try observation(requestID: requestID) != nil else { throw KernelError.conflict }
                return value
            }
            try db.execute("COMMIT")
            return result
        } catch { try? db.execute("ROLLBACK"); throw error }
    }

    private func provisionalID(requestID: String) throws -> String {
        let seed = try KernelEncoding.encode([identity.scope, identity.domain, identity.ledgerID, identity.epoch, identity.rootIdentity,
                                               identity.backingSHA256, identity.planSHA256, requestID])
        return Self.providerIDPrefix + KernelEncoding.hash(Data(seed.utf8))
    }

    /// Both views must identify the same kernel ledger before capture access.
    public func belongsToLedger(scope: String, domain: String, ledgerID: String) -> Bool {
        identity.scope == scope && identity.domain == domain && identity.ledgerID == ledgerID
    }

    public func matchesRebuild(scope: String, domain: String, ledgerID: String, epoch: String,
                               rootIdentity: String, backingSHA256: String, planSHA256: String) -> Bool {
        identity == Identity(scope: scope, domain: domain, ledgerID: ledgerID, epoch: epoch,
                             rootIdentity: rootIdentity, backingSHA256: backingSHA256, planSHA256: planSHA256)
    }

    private func validate(_ observation: RebuildProvisionalObservation, requestID: String) throws {
        guard [observation.nativeID, observation.parentNativeID, observation.rootIdentity, observation.localIdentity, observation.generation]
                .allSatisfy(KernelEncoding.validToken), KernelEncoding.validPath(observation.path),
              !RebuildSourceIdentity.isSystemTrashPath(observation.path), observation.rootIdentity == identity.rootIdentity else { throw KernelError.invalidInput }
        guard let reserved = try reservation(requestID: requestID), reserved.provisionalID == observation.nativeID,
              reserved.parentID == observation.parentNativeID else { throw KernelError.conflict }
    }

    private func hasIdentityConflict(requestID: String) throws -> Bool {
        try db.scalar("SELECT 1 FROM provisional_identity_conflicts WHERE context_id=? AND (request_id=? OR owner_request_id=?) LIMIT 1",
                      [.text(contextID), .text(requestID), .text(requestID)]) != nil
    }

    private static func hasStableLocalIdentity(_ value: String) -> Bool {
        let parts = value.split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].hasPrefix("dev="), parts[1].hasPrefix("ino="), parts[2].hasPrefix("birth="),
              let device = Int64(parts[0].dropFirst(4)), device != 0,
              let inode = UInt64(parts[1].dropFirst(4)), inode > 0 else { return false }
        let birth = parts[2].dropFirst(6).split(separator: ".", omittingEmptySubsequences: false)
        guard birth.count == 2, let seconds = Int64(birth[0]), seconds >= 0,
              let nanos = Int64(birth[1]), (0..<1_000_000_000).contains(nanos) else { return false }
        return seconds != 0 || nanos != 0
    }

    public func identityConflicts(requestID: String) throws -> [RebuildProvisionalIdentityConflict] {
        guard KernelEncoding.validToken(requestID) else { throw KernelError.invalidInput }
        return try db.rows("SELECT owner_request_id,request_id,digest,observation FROM provisional_identity_conflicts WHERE context_id=? AND (request_id=? OR owner_request_id=?) ORDER BY owner_request_id,request_id,digest",
                           [.text(contextID), .text(requestID), .text(requestID)]).map { row in
            guard row.count == 4, let owner = row[0], let request = row[1], let digest = row[2], let raw = row[3],
                  owner != request, KernelEncoding.hash(Data(raw.utf8)) == digest,
                  let first = try observation(requestID: owner) else { throw KernelError.conflict }
            let second = try JSONDecoder().decode(RebuildProvisionalObservation.self, from: Data(raw.utf8))
            try validate(second, requestID: request)
            guard first.localIdentity == second.localIdentity else { throw KernelError.conflict }
            return RebuildProvisionalIdentityConflict(ownerRequestID: owner, requestID: request,
                ownerObservation: first, conflictingObservation: second)
        }
    }

    /// Prepare an identity translation only when this exact physical source
    /// already has a durable owner and the freshly observed NAS record matches
    /// the ledger. Equal names or bytes alone never establish ownership. The
    /// caller must reobserve the system, NAS and publication barrier before
    /// presenting the provider ID or using the binding for a mutation.
    public func bindExisting(requestID: String, canonicalID: String, clientID: String,
                             currentLocal: LocalInventoryResult, observedRemote: NASObjectRecord,
                             observedPhysical: NASObjectObservation,
                             providerRootID: String, canonicalRootID: String,
                             lock: RebuildProvisionalRequestLock) throws -> RebuildProviderObjectBinding {
        try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
        return try db.transaction {
            try lock.verify(requestID: requestID, baseURL: lockBaseURL, directoryName: lockDirectoryName)
            guard [canonicalID, clientID, providerRootID, canonicalRootID].allSatisfy(KernelEncoding.validToken),
                  let reserved = try reservation(requestID: requestID),
                  let local = try observation(requestID: requestID),
                  Self.hasStableLocalIdentity(local.localIdentity),
                  currentLocal.status == "present", currentLocal.path == local.path,
                  currentLocal.rootIdentity == local.rootIdentity, currentLocal.identity == local.localIdentity,
                  (reserved.body == .directory ? currentLocal.identity : currentLocal.generation) == local.generation,
                  currentLocal.kind == (reserved.body == .directory ? .directory : .file),
                  let presence = currentLocal.presence, presence != .inaccessible,
                  (reserved.body != .dataless || currentLocal.presence == .placeholder),
                  (reserved.body != .protectedFile || currentLocal.presence == .materialized),
                  reserved.provisionalID != canonicalID,
                  try !hasIdentityConflict(requestID: requestID),
                  try db.scalar("SELECT 1 FROM provisional_replay_conflicts WHERE context_id=? AND request_id=? LIMIT 1", [.text(contextID), .text(requestID)]) == nil,
                  try db.scalar("SELECT 1 FROM operations WHERE object_id=? AND state<>'committed' LIMIT 1", [.text(canonicalID)]) == nil,
                  try db.scalar("SELECT object_id FROM native_identity_bindings WHERE root_identity=? AND local_identity=?", [.text(identity.rootIdentity), .text(local.localIdentity)]) == canonicalID,
                  let raw = try db.scalar("SELECT payload FROM object_versions WHERE object_id=? AND deleted=0", [.text(canonicalID)]) else { throw KernelError.conflict }
            guard let rootRaw = try db.scalar("SELECT payload FROM object_versions WHERE object_id=? AND deleted=0", [.text(canonicalRootID)]) else { throw KernelError.notReady }
            let root = try JSONDecoder().decode(KernelObjectVersion.self, from: Data(rootRaw.utf8))
            guard root.parentID == nil, root.record.native_id == canonicalRootID, root.record.client == clientID,
                  !root.record.deleted, root.record.observation.path.isEmpty, root.record.observation.kind == "directory" else { throw KernelError.wrongScope }
            let version = try JSONDecoder().decode(KernelObjectVersion.self, from: Data(raw.utf8))
            try observedRemote.validateReference(scope: identity.scope, client: clientID, objectID: observedRemote.id)
            guard version.record == observedRemote, observedRemote.observation == observedPhysical, !observedRemote.deleted,
                  observedRemote.observation.physical_id.map(KernelEncoding.validHash) == true,
                  observedRemote.native_id == canonicalID, observedRemote.observation.path == local.path,
                  (reserved.body == .directory) == (observedRemote.observation.kind == "directory"),
                  (reserved.body == .directory || currentLocal.size == observedRemote.observation.size) else { throw KernelError.conflict }
            if let body = reserved.protectedPayload {
                guard observedRemote.observation.matchesBody(sha256: body.sha256, size: body.byteCount, md5: body.md5) else { throw KernelError.conflict }
            }
            let parent: String
            if local.parentNativeID == providerRootID {
                parent = canonicalRootID
            } else if let mapped = try existingBinding(providerID: local.parentNativeID) {
                parent = mapped.canonicalID
            } else {
                guard !local.parentNativeID.hasPrefix(Self.providerIDPrefix),
                      try db.scalar("SELECT 1 FROM provisional_object_bindings WHERE context_id=? AND canonical_id=?", [.text(contextID), .text(local.parentNativeID)]) == nil else { throw KernelError.notReady }
                parent = local.parentNativeID
            }
            guard version.parentID == parent,
                  try db.scalar("SELECT 1 FROM provisional_object_bindings WHERE context_id=? AND provider_id=?", [.text(contextID), .text(canonicalID)]) == nil else { throw KernelError.conflict }
            let binding = RebuildProviderObjectBinding(requestID: requestID, providerID: reserved.provisionalID,
                canonicalID: canonicalID, clientID: clientID, observation: local, initialRemote: observedRemote)
            let encoded = try KernelEncoding.encode(binding)
            if let old = try db.scalar("SELECT proof FROM provisional_object_bindings WHERE context_id=? AND provider_id=?", [.text(contextID), .text(reserved.provisionalID)]) {
                guard old == encoded else { throw KernelError.conflict }
                return binding
            }
            guard try db.scalar("SELECT 1 FROM provisional_object_bindings WHERE context_id=? AND canonical_id=?", [.text(contextID), .text(canonicalID)]) == nil else { throw KernelError.conflict }
            try db.execute("INSERT INTO provisional_object_bindings(context_id,provider_id,canonical_id,request_id,proof) VALUES(?,?,?,?,?)",
                           [.text(contextID), .text(binding.providerID), .text(canonicalID), .text(requestID), .text(encoded)])
            return binding
        }
    }

    /// A binding may only be consumed after its own original evidence and
    /// conflict fences have been rechecked. This lookup alone is not a fresh
    /// local or remote observation and never permits a filesystem write.
    public func existingBinding(providerID: String) throws -> RebuildProviderObjectBinding? {
        guard KernelEncoding.validToken(providerID) else { throw KernelError.invalidInput }
        guard let row = try db.rows("SELECT canonical_id,request_id,proof FROM provisional_object_bindings WHERE context_id=? AND provider_id=?", [.text(contextID), .text(providerID)]).first else { return nil }
        guard row.count == 3, let canonical = row[0], let request = row[1], let raw = row[2] else { throw KernelError.conflict }
        let value = try JSONDecoder().decode(RebuildProviderObjectBinding.self, from: Data(raw.utf8))
        guard value.providerID == providerID, value.canonicalID == canonical, value.requestID == request,
              try observation(requestID: request) == value.observation,
              Self.hasStableLocalIdentity(value.observation.localIdentity),
              try !hasIdentityConflict(requestID: request),
              try db.scalar("SELECT 1 FROM provisional_replay_conflicts WHERE context_id=? AND request_id=? LIMIT 1", [.text(contextID), .text(request)]) == nil,
              try db.scalar("SELECT object_id FROM native_identity_bindings WHERE root_identity=? AND local_identity=?", [.text(identity.rootIdentity), .text(value.observation.localIdentity)]) == canonical else { throw KernelError.conflict }
        try value.initialRemote.validateReference(scope: identity.scope, client: value.clientID, objectID: value.initialRemote.id)
        guard value.initialRemote.native_id == canonical, !value.initialRemote.deleted,
              value.initialRemote.observation.physical_id.map(KernelEncoding.validHash) == true,
              value.initialRemote.observation.path == value.observation.path else { throw KernelError.conflict }
        return value
    }

    /// Reverse translation is needed when a NAS event refers to the original
    /// canonical identity while Finder still holds the provisional ID.
    public func existingBinding(canonicalID: String) throws -> RebuildProviderObjectBinding? {
        guard KernelEncoding.validToken(canonicalID) else { throw KernelError.invalidInput }
        guard let provider = try db.scalar("SELECT provider_id FROM provisional_object_bindings WHERE context_id=? AND canonical_id=?", [.text(contextID), .text(canonicalID)]) else { return nil }
        guard let binding = try existingBinding(providerID: provider), binding.canonicalID == canonicalID else { throw KernelError.conflict }
        return binding
    }

    /// Store only an exact first observation. A changed path or generation
    /// needs a future explicit move/revalidation protocol, not silent replay.
    public func observe(requestID: String, observation: RebuildProvisionalObservation) throws {
        let recorded: Bool = try db.transaction {
            try validate(observation, requestID: requestID)
            guard try db.scalar("SELECT 1 FROM provisional_replay_conflicts WHERE context_id=? AND request_id=? LIMIT 1", [.text(contextID), .text(requestID)]) == nil else { throw KernelError.conflict }
            guard try !hasIdentityConflict(requestID: requestID) else { throw KernelError.conflict }
            let encoded = try KernelEncoding.encode(observation)
            if let old = try db.scalar("SELECT observation FROM provisional_reservations WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]) {
                guard old == encoded else { throw KernelError.conflict }
                return true
            }
            if let owner = try db.scalar("SELECT request_id FROM provisional_reservations WHERE context_id=? AND json_extract(observation,'$.localIdentity')=? AND observation IS NOT NULL", [.text(contextID), .text(observation.localIdentity)]) {
                guard owner != requestID, let existing = try self.observation(requestID: owner),
                      existing.localIdentity == observation.localIdentity else { throw KernelError.conflict }
                // Commit the dispute before reporting it. Both requests and
                // both parents remain fenced until explicit reconciliation.
                let digest = KernelEncoding.hash(Data(encoded.utf8))
                try db.execute("INSERT OR IGNORE INTO provisional_identity_conflicts(context_id,owner_request_id,request_id,digest,observation) VALUES(?,?,?,?,?)",
                               [.text(contextID), .text(owner), .text(requestID), .text(digest), .text(encoded)])
                return false
            }
            try db.execute("UPDATE provisional_reservations SET observation=? WHERE context_id=? AND request_id=? AND observation IS NULL", [.text(encoded), .text(contextID), .text(requestID)])
            guard db.changes == 1 else { throw KernelError.conflict }
            return true
        }
        guard recorded else { throw KernelError.conflict }
    }

    public func observation(requestID: String) throws -> RebuildProvisionalObservation? {
        guard let raw = try db.scalar("SELECT observation FROM provisional_reservations WHERE context_id=? AND request_id=?", [.text(contextID), .text(requestID)]) else { return nil }
        let value = try JSONDecoder().decode(RebuildProvisionalObservation.self, from: Data(raw.utf8))
        try validate(value, requestID: requestID)
        return value
    }
}
