import Foundation
import CryptoKit
import Darwin

/// Derived from the entire frozen namespace, bound to its verified SHA-256.
/// A candidate is only a reason to investigate a possible old owner; a match
/// on device/inode alone is never proof of a move or permission to overwrite.
public struct PreparedIdentityCandidate: Equatable, Sendable {
    public let nativeID, path, kind: String
}

public actor PreparedNamespaceIdentityIndex {
    private let db: SQLiteConnection
    public let count: Int
    public nonisolated let sourceSHA256, scope, epoch: String

    private static func sourceHash(_ url: URL) throws -> String {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw KernelError.unsafeDatabase }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var before = stat(), after = stat(), named = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
              before.st_uid == geteuid(), before.st_mode & 0o077 == 0 else { throw KernelError.unsafeDatabase }
        let wal = URL(fileURLWithPath: url.path + "-wal")
        if let attributes = try? FileManager.default.attributesOfItem(atPath: wal.path),
           (attributes[.size] as? NSNumber)?.int64Value != 0 { throw KernelError.conflict }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty { hash.update(data: chunk) }
        guard fstat(fd, &after) == 0, lstat(url.path, &named) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              named.st_dev == before.st_dev, named.st_ino == before.st_ino else { throw KernelError.conflict }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Build independently; a partial build is never published as an index.
    /// The caller obtains sourceSHA256, scope and epoch from the verified
    /// rebuild manifest, not from the index being built.
    public static func build(source: URL, destination: URL, sourceSHA256: String, scope: String, epoch: String) throws {
        guard source.isFileURL, destination.isFileURL, source != destination,
              KernelEncoding.validHash(sourceSHA256), KernelEncoding.validToken(scope), KernelEncoding.validToken(epoch),
              !FileManager.default.fileExists(atPath: destination.path) else { throw KernelError.invalidInput }
        guard try sourceHash(source) == sourceSHA256 else { throw KernelError.conflict }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".namespace-index-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            let db = try SQLiteConnection(url: temporary, create: true)
            // The SQLite URI opens the evidence database read-only. Never add
            // an index to or change the signed original namespace itself.
            // A frozen WAL-mode database may have no SHM/WAL companions after
            // copy/checkpoint. Immutable reads require neither companion and
            // cannot create them. sourceHash already rejects a nonempty WAL,
            // and the same digest is verified again before publishing.
            try db.execute("ATTACH DATABASE ? AS prepared", [.text(source.absoluteString + "?mode=ro&immutable=1")])
            guard try db.rows("SELECT epoch,scope FROM prepared.identity WHERE slot=1") == [[epoch, scope]] else { throw KernelError.wrongScope }
            try db.transaction {
                try db.script("""
                    CREATE TABLE identity(slot INTEGER PRIMARY KEY CHECK(slot=1),scope TEXT NOT NULL,epoch TEXT NOT NULL,source_sha256 TEXT NOT NULL,entry_count INTEGER NOT NULL);
                    CREATE TABLE entries(native_id TEXT PRIMARY KEY,path TEXT NOT NULL UNIQUE,kind TEXT NOT NULL,device INTEGER NOT NULL,inode INTEGER NOT NULL);
                    CREATE INDEX entries_physical ON entries(device,inode);
                    """)
                let invalid = try db.scalar("""
                    SELECT count(*) FROM prepared.namespace WHERE native_id='' OR kind NOT IN ('file','directory')
                     OR json_type(observation,'$.device')!='integer' OR json_extract(observation,'$.device')<=0
                     OR json_type(observation,'$.inode')!='integer' OR json_extract(observation,'$.inode')<=0
                    """)
                guard invalid == "0" else { throw KernelError.conflict }
                try db.execute("""
                    INSERT INTO entries(native_id,path,kind,device,inode)
                    SELECT native_id,path,kind,json_extract(observation,'$.device'),json_extract(observation,'$.inode') FROM prepared.namespace
                    """)
                guard let sourceCount = try db.scalar("SELECT count(*) FROM prepared.namespace"),
                      sourceCount == (try db.scalar("SELECT count(*) FROM entries")), let count = Int64(sourceCount), count > 0 else { throw KernelError.conflict }
                try db.execute("INSERT INTO identity VALUES(1,?,?,?,?)", [.text(scope), .text(epoch), .text(sourceSHA256), .integer(count)])
                try db.execute("PRAGMA user_version=1")
            }
            try db.execute("DETACH DATABASE prepared")
            guard try sourceHash(source) == sourceSHA256, try db.scalar("PRAGMA quick_check") == "ok" else { throw KernelError.conflict }
        }
        // link(2) refuses to replace an existing file; the fully closed SQLite
        // database is made visible in one step and then its temporary name is removed.
        guard Darwin.link(temporary.path, destination.path) == 0 else { throw KernelError.conflict }
        let parent = Darwin.open(destination.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw KernelError.unsafeDatabase }
        defer { Darwin.close(parent) }
        guard fsync(parent) == 0 else { throw KernelError.unsafeDatabase }
    }

    public init(url: URL, sourceSHA256: String, scope: String, epoch: String) throws {
        let db = try SQLiteConnection(url: url, create: false)
        try db.execute("PRAGMA query_only=ON")
        guard try db.scalar("PRAGMA user_version") == "1", try db.scalar("PRAGMA quick_check") == "ok",
              let row = try db.rows("SELECT scope,epoch,source_sha256,entry_count FROM identity WHERE slot=1").first,
              row.count == 4, row[0] == scope, row[1] == epoch, row[2] == sourceSHA256,
              let n = row[3].flatMap(Int.init), n > 0,
              try db.scalar("SELECT count(*) FROM entries") == String(n) else { throw KernelError.conflict }
        self.db = db; count = n; self.sourceSHA256 = sourceSHA256; self.scope = scope; self.epoch = epoch
    }

    public func candidates(device: UInt64, inode: UInt64) throws -> [PreparedIdentityCandidate] {
        guard device > 0, inode > 0, device <= UInt64(Int64.max), inode <= UInt64(Int64.max) else { throw KernelError.invalidInput }
        return try db.rows("SELECT native_id,path,kind FROM entries WHERE device=? AND inode=? ORDER BY path",
                           [.integer(Int64(device)), .integer(Int64(inode))]).map { row in
            guard let id = row[0], let path = row[1], let kind = row[2] else { throw KernelError.schemaMismatch }
            return .init(nativeID: id, path: path, kind: kind)
        }
    }

    /// Conservative admission guard for a remote-only candidate. A previously
    /// recorded path or physical candidate must be reconciled, not assigned a
    /// fresh native ID. Passing is not proof of local absence or NAS freshness.
    public func requireNoPreparedOwner(_ observation: NASObjectObservation) throws {
        try observation.validate()
        guard !observation.path.isEmpty, observation.physical_id.map(KernelEncoding.validHash) == true,
              observation.device <= UInt64(Int64.max), observation.inode <= UInt64(Int64.max) else { throw KernelError.invalidInput }
        guard try db.scalar("SELECT native_id FROM entries WHERE path=? LIMIT 1", [.text(observation.path)]) == nil,
              try db.scalar("SELECT native_id FROM entries WHERE device=? AND inode=? LIMIT 1",
                            [.integer(Int64(observation.device)), .integer(Int64(observation.inode))]) == nil else { throw KernelError.conflict }
    }
}
