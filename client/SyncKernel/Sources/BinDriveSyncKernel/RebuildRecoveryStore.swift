import Foundation

/// A recovery archive, separate from executable work and native upload ACKs.
public struct RebuildDatalessDisposition: Codable, Equatable, Sendable {
    public let requestID, path, rootIdentity, localIdentity, generation, nasDirectorySnapshot: String
    public let tagData: Data?
    /// nil for historical direct-parent proofs; optional to decode existing
    /// recovery ledgers without rewriting or upgrading their records.
    public let ancestorProof: NASMissingDescendantProof?
    public init(requestID: String, local: LocalInventoryResult, nasDirectorySnapshot: String, tagData: Data? = nil,
                ancestorProof: NASMissingDescendantProof? = nil) throws {
        guard KernelEncoding.validToken(requestID), KernelEncoding.validPath(local.path), local.status == "present",
              local.kind == .file, local.presence == .placeholder,
              let root = local.rootIdentity, let identity = local.identity, let generation = local.generation,
              [root, identity, generation].allSatisfy(KernelEncoding.validToken),
              KernelEncoding.validHash(nasDirectorySnapshot), (tagData?.count ?? 0) <= 1_048_576 else { throw KernelError.invalidInput }
        if let ancestorProof {
            try ancestorProof.validate(target: local.path)
            guard ancestorProof.snapshot == nasDirectorySnapshot else { throw KernelError.conflict }
        }
        self.requestID = requestID; path = local.path; rootIdentity = root; localIdentity = identity
        self.generation = generation; self.nasDirectorySnapshot = nasDirectorySnapshot; self.tagData = tagData; self.ancestorProof = ancestorProof
    }
}

public actor RebuildRecoveryStore {
    private let db: SQLiteConnection
    private let identity: Identity
    private struct Identity: Codable, Equatable {
        let scope, domain, epoch, rootIdentity, sourceSHA256, reviewSHA256, archiveSHA256: String
    }
    public init(url: URL, scope: String, domain: String, epoch: String, rootIdentity: String,
                sourceSHA256: String, reviewSHA256: String, archiveSHA256: String, create: Bool = false) throws {
        guard [scope, domain, epoch, rootIdentity].allSatisfy(KernelEncoding.validToken),
              [sourceSHA256, reviewSHA256, archiveSHA256].allSatisfy(KernelEncoding.validHash) else { throw KernelError.invalidInput }
        let identity = Identity(scope: scope, domain: domain, epoch: epoch, rootIdentity: rootIdentity,
            sourceSHA256: sourceSHA256, reviewSHA256: reviewSHA256, archiveSHA256: archiveSHA256)
        let db = try SQLiteConnection(url: url, create: create)
        if create {
            try db.transaction {
                try db.script("CREATE TABLE identity(slot INTEGER PRIMARY KEY,payload TEXT NOT NULL); CREATE TABLE approved_paths(path TEXT PRIMARY KEY,local TEXT NOT NULL); CREATE TABLE dispositions(request_id TEXT PRIMARY KEY,payload TEXT NOT NULL); CREATE TABLE history(request_id TEXT NOT NULL,digest TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(request_id,digest)); PRAGMA user_version=1;")
                try db.execute("INSERT INTO identity VALUES(1,?)", [.text(try KernelEncoding.encode(identity))])
            }
        }
        guard try db.scalar("PRAGMA user_version") == "1", try db.scalar("SELECT payload FROM identity WHERE slot=1") == KernelEncoding.encode(identity) else { throw KernelError.wrongScope }
        try db.execute("PRAGMA journal_mode=WAL"); try db.execute("PRAGMA synchronous=FULL")
        self.db = db; self.identity = identity
    }
    /// Seeded only from the SHA-bound review batch explicitly selected by the
    /// user. A directory or resident file can never enter this disposition.
    public func seedApprovedPaths(_ entries: [LocalInventoryResult]) throws {
        try db.transaction {
            guard try db.scalar("SELECT count(*) FROM approved_paths") == "0", try db.scalar("SELECT count(*) FROM dispositions") == "0",
                  Set(entries.map(\.path)).count == entries.count else { throw KernelError.conflict }
            for local in entries {
                _ = try RebuildDatalessDisposition(requestID: "validate", local: local, nasDirectorySnapshot: identity.sourceSHA256)
                guard local.rootIdentity == identity.rootIdentity else { throw KernelError.wrongScope }
                try db.execute("INSERT INTO approved_paths VALUES(?,?)", [.text(local.path), .text(try KernelEncoding.encode(local))])
            }
        }
    }
    /// The caller has just verified a complete NAS parent manifest is absent
    /// and rechecked the unchanged dataless local inode. No business body or
    /// namespace is changed by this archive transaction.
    public func record(_ disposition: RebuildDatalessDisposition) throws {
        // A decoded historical record bypasses the public initializer. Never
        // turn a system-trash placeholder into a nil-success reimport reply.
        guard !RebuildSourceIdentity.isSystemTrashPath(disposition.path) else { throw KernelError.conflict }
        try db.transaction {
            if let proof = disposition.ancestorProof {
                try proof.validate(target: disposition.path)
                guard proof.snapshot == disposition.nasDirectorySnapshot else { throw KernelError.conflict }
            }
            guard disposition.rootIdentity == identity.rootIdentity,
                  let raw = try db.scalar("SELECT local FROM approved_paths WHERE path=?", [.text(disposition.path)]) else { throw KernelError.notReady }
            let original = try JSONDecoder().decode(LocalInventoryResult.self, from: Data(raw.utf8))
            guard original.kind == .file, original.presence == .placeholder, original.identity == disposition.localIdentity else { throw KernelError.conflict }
            let payload = try KernelEncoding.encode(disposition)
            if let prior = try db.scalar("SELECT payload FROM dispositions WHERE request_id=?", [.text(disposition.requestID)]) {
                let value = try JSONDecoder().decode(RebuildDatalessDisposition.self, from: Data(prior.utf8))
                guard value.path == disposition.path, value.rootIdentity == disposition.rootIdentity,
                      value.localIdentity == disposition.localIdentity else { throw KernelError.conflict }
            }
            try db.execute("INSERT OR IGNORE INTO history VALUES(?,?,?)", [.text(disposition.requestID), .text(KernelEncoding.hash(Data(payload.utf8))), .text(payload)])
            try db.execute("INSERT INTO dispositions VALUES(?,?) ON CONFLICT(request_id) DO UPDATE SET payload=excluded.payload", [.text(disposition.requestID), .text(payload)])
        }
    }
    public func disposition(requestID: String) throws -> RebuildDatalessDisposition? {
        try db.scalar("SELECT payload FROM dispositions WHERE request_id=?", [.text(requestID)]).map {
            try JSONDecoder().decode(RebuildDatalessDisposition.self, from: Data($0.utf8))
        }
    }
}
