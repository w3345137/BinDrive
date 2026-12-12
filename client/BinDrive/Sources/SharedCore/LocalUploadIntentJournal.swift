import Foundation
import SQLite3
import CryptoKit
import Darwin

/// A captured local creation belongs to the engine before any network write.
/// The payload name resolves only inside engine-owned storage; it never names
/// the user's original file. This journal is separate from the FP catalog so
/// an unavailable system discovery queue cannot hide local upload ownership.
public struct LocalUploadIntent: Codable, Sendable, Equatable {
    public let id: String
    public let scopeID: String
    public let relativePath: String
    public let sourceGeneration: String
    public let byteCount: Int64
    public let snapshotName: String
    public let expectedMD5: String

    public init(scopeID: String, relativePath: String, sourceGeneration: String, byteCount: Int64,
                snapshotName: String, expectedMD5: String) {
        id = Self.identifier(scopeID: scopeID, relativePath: relativePath, sourceGeneration: sourceGeneration)
        self.scopeID = scopeID; self.relativePath = relativePath; self.sourceGeneration = sourceGeneration
        self.byteCount = byteCount; self.snapshotName = snapshotName; self.expectedMD5 = expectedMD5
    }

    fileprivate static func identifier(scopeID: String, relativePath: String, sourceGeneration: String) -> String {
        SHA256.hash(data: Data((scopeID + "\0" + relativePath + "\0" + sourceGeneration).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// A historical full-version receipt used only after fresh native/NAS
/// verification. Retired captures are not represented as available old bytes.
public struct LegacyConfirmedFileVersion: Codable, Sendable, Equatable {
    public let intent: LocalUploadIntent
    public let nativeID, eTag, cTag, md5, receiptDigest: String
    public let size: Int64
}

public struct LocalUploadLease: Sendable, Equatable {
    public let intent: LocalUploadIntent
    public let token: String
    public let attemptCount: Int

    /// A stale or inaccessible local path must not monopolize capture workers.
    /// Keep its owned body and retry later; never infer deletion from ENOENT.
    public var localValidationRetryDelay: TimeInterval {
        min(900, 15 * pow(2, Double(max(0, min(attemptCount - 1, 6)))))
    }
}

/// Durable binding of one existing captured generation to one NAS operation.
/// It is not a transfer receipt and never marks the intent complete.
public struct NASServiceUploadBinding: Codable, Sendable, Equatable {
    public let scope: String, client: String, operation: String, parent: String, name: String
    public let sourceIdentity: String, generation: String, contentSHA256: String
    public init(scope: String, client: String, operation: String, parent: String, name: String,
                sourceIdentity: String, generation: String, contentSHA256: String) {
        self.scope = scope; self.client = client; self.operation = operation; self.parent = parent; self.name = name
        self.sourceIdentity = sourceIdentity; self.generation = generation; self.contentSHA256 = contentSHA256
    }
}

/// Evidence for a *candidate* native response. The caller must revalidate the
/// live file, system staging bytes, NAS operation and current remote item.
/// Retrieving this value never completes an intent or acknowledges Finder.
public struct NASServiceNativeReceiptCandidate: Sendable, Equatable {
    public let intent: LocalUploadIntent
    public let binding: NASServiceUploadBinding
}

/// Historical evidence for read-only rechecking, never a namespace mapping
/// or authorization to write, move, merge or delete either directory.
public struct LegacyParentObservationCandidate: Sendable {
    public let rootIdentity: String
    public let currentPath: String
    public let localIdentity: String
    public let historicalRemote: RemoteDriveItem
}

/// Own the system's staging bytes before completing a native callback. This
/// receipt is not an upload intent: its physical source is a staging file,
/// while relativePath names the user's logical destination.
public struct NativeFilePayloadReceipt: Codable, Sendable, Equatable {
    public let id: String
    public let scopeID: String
    public let requestID: String
    public let relativePath: String
    public let rootIdentity: String
    public let localIdentity: String
    public let body: LocalUploadIntent
    public init(scopeID: String, requestID: String, relativePath: String, rootIdentity: String,
                localIdentity: String, body: LocalUploadIntent) {
        id = SHA256.hash(data: Data([scopeID, requestID, relativePath, rootIdentity, localIdentity, body.expectedMD5].joined(separator: "\0").utf8))
            .map { String(format: "%02x", $0) }.joined()
        self.scopeID = scopeID; self.requestID = requestID; self.relativePath = relativePath
        self.rootIdentity = rootIdentity; self.localIdentity = localIdentity; self.body = body
    }
}

public struct LocalDirectoryIntent: Codable, Sendable, Equatable {
    public let id: String
    public let scopeID: String
    public let rootKey: String
    public let relativePath: String
    public let localIdentity: String
    public init(scopeID: String, rootKey: String, relativePath: String, localIdentity: String) {
        id = SHA256.hash(data: Data([scopeID, rootKey, relativePath, localIdentity].joined(separator: "\0").utf8))
            .map { String(format: "%02x", $0) }.joined()
        self.scopeID = scopeID; self.rootKey = rootKey; self.relativePath = relativePath; self.localIdentity = localIdentity
    }
}

public struct LocalDirectoryLease: Sendable {
    public let intent: LocalDirectoryIntent
    public let token: String
}

public struct LocalFileEvent: Sendable, Equatable {
    public let relativePath: String
    public let eventID: UInt64
    public let flags: UInt32
    public let isLive: Bool
    public let priorityEventID: UInt64
    public init(relativePath: String, eventID: UInt64, flags: UInt32, isLive: Bool? = nil, priorityEventID: UInt64? = nil) {
        self.relativePath = relativePath; self.eventID = eventID; self.flags = flags
        self.isLive = isLive ?? (!relativePath.isEmpty && flags != 0)
        self.priorityEventID = priorityEventID ??
            ((self.isLive && ((flags & 6912) != 0 || flags == 0)) ? eventID : 0)
    }
}

public struct LocalFileObservation: Sendable, Equatable {
    public let relativePath: String
    public let eventID: UInt64
    public let flags: UInt32
    public let revision: Int64
    public let leaseToken: String?
    public let isLive: Bool
    public let priorityEventID: UInt64
}

public struct LocalFileEventCheckpoint: Sendable, Equatable {
    public let eventID: UInt64
    public let needsRescan: Bool
}

public struct LocalDirectoryCreation: Sendable {
    public let state: String
    public let remote: RemoteDriveItem?
}

public struct LocalDirectoryMoveCandidate: Sendable {
    public let receipt: LocalDirectoryCreation
}

public enum LocalUploadJournalError: Error, Equatable {
    case invalidIntent, inconsistentGeneration, staleLease, unverifiedCommit
    case engineMismatch, engineBusy
    case sqlite(String)
}
public enum LocalUploadEngine: Sendable { case legacy, nasService }

/// Cross-process ownership is an SQLite transaction, not an actor-only lock.
/// A failed item backs off independently. Never steal a lease from a living
/// process merely because a timeout elapsed: its NAS write may still commit.
public actor LocalUploadIntentJournal {
    /// Lightweight read-only guard for native callbacks. It never initializes
    /// or migrates the journal and fails closed on unknown/corrupt schemas.
    public nonisolated static func engineForNativeMutation(databaseURL:URL) throws -> LocalUploadEngine {
        var attributes=stat()
        if lstat(databaseURL.path,&attributes) != 0 {
            if errno == ENOENT { return .legacy }
            throw LocalUploadJournalError.sqlite("cannot inspect upload journal")
        }
        guard attributes.st_mode & S_IFMT == S_IFREG,attributes.st_nlink == 1,attributes.st_uid == geteuid() else {
            throw LocalUploadJournalError.sqlite("unsafe upload journal")
        }
        var db:OpaquePointer?
        // The existing WAL can require write access to its shared-memory file
        // even for reads on macOS. Open without CREATE, then forbid SQL writes.
        guard sqlite3_open_v2(databaseURL.path,&db,SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,nil)==SQLITE_OK,let db else {
            if let db { sqlite3_close(db) };throw LocalUploadJournalError.sqlite("cannot read upload journal")
        }
        defer {sqlite3_close(db)};sqlite3_busy_timeout(db,250)
        guard sqlite3_exec(db,"PRAGMA query_only=ON",nil,nil,nil)==SQLITE_OK else {throw LocalUploadJournalError.sqlite("cannot protect read-only engine check")}
        var query:OpaquePointer?
        guard sqlite3_prepare_v2(db,"PRAGMA user_version",-1,&query,nil)==SQLITE_OK,let query else {throw LocalUploadJournalError.sqlite("cannot read upload journal version: \(String(cString:sqlite3_errmsg(db)))")}
        defer{sqlite3_finalize(query)};guard sqlite3_step(query)==SQLITE_ROW else {throw LocalUploadJournalError.sqlite("cannot read upload journal version: \(String(cString:sqlite3_errmsg(db)))")}
        switch sqlite3_column_int(query,0) {case 1...8:return .legacy;case 9:return .nasService;default:throw LocalUploadJournalError.sqlite("unsupported upload journal version")}
    }
    private final class Connection: @unchecked Sendable {
        let raw: OpaquePointer
        init(_ raw: OpaquePointer) { self.raw = raw }
        deinit { sqlite3_close(raw) }
    }
    private let connection: Connection
    private var db: OpaquePointer { connection.raw }
    private let ownerPID: Int32
    private let scopeID: String
    private var liveObservationSelections: [String: Int] = [:]
    private var liveUploadSelections = 0

    public func namespaceScopeID() -> String { scopeID }

    public func currentPriorityEpoch() throws -> Int64? {
        let query = try statement("SELECT epoch FROM local_upload_priority_epochs WHERE scope_id=?")
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query)
        let step = sqlite3_step(query)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw failure() }
        return sqlite3_column_int64(query, 0)
    }

    public init(databaseURL: URL, scopeID: String, ownerPID: Int32 = getpid()) throws {
        guard !scopeID.isEmpty, scopeID.utf8.count <= 256, !scopeID.contains("\0"), ownerPID > 0 else {
            throw LocalUploadJournalError.invalidIntent
        }
        // Protect the database before WAL/SHM files are created; chmod after
        // journal_mode=WAL would leave side files with the original mode.
        let created = Darwin.open(databaseURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        if created >= 0 { close(created) }
        else if errno != EEXIST { throw LocalUploadJournalError.sqlite("cannot create local upload journal") }
        var attributes = stat()
        guard lstat(databaseURL.path, &attributes) == 0,
              attributes.st_mode & S_IFMT == S_IFREG, attributes.st_nlink == 1,
              attributes.st_uid == geteuid() else {
            throw LocalUploadJournalError.sqlite("local upload journal is not an owned regular file")
        }
        var raw: OpaquePointer?
        let code = sqlite3_open_v2(databaseURL.path, &raw,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let raw else {
            if let raw { sqlite3_close(raw) }
            throw LocalUploadJournalError.sqlite("cannot open local upload journal")
        }
        connection = Connection(raw); self.ownerPID = ownerPID; self.scopeID = scopeID
        sqlite3_busy_timeout(raw, 5_000)
        guard sqlite3_exec(raw, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw LocalUploadJournalError.sqlite("cannot initialize upload journal")
        }
        var initializing = true
        defer { if initializing { sqlite3_exec(raw, "ROLLBACK", nil, nil, nil) } }
        var versionQuery: OpaquePointer?
        guard sqlite3_prepare_v2(raw, "PRAGMA user_version", -1, &versionQuery, nil) == SQLITE_OK,
              let versionQuery else { throw LocalUploadJournalError.sqlite("cannot read upload journal version") }
        let version = sqlite3_step(versionQuery) == SQLITE_ROW ? sqlite3_column_int(versionQuery, 0) : -1
        sqlite3_finalize(versionQuery)
        guard (0...9).contains(version) else { throw LocalUploadJournalError.sqlite("unsupported upload journal version") }
        if version == 0 {
            var existing: OpaquePointer?
            guard sqlite3_prepare_v2(raw, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' LIMIT 1", -1, &existing, nil) == SQLITE_OK,
                  let existing else { throw LocalUploadJournalError.sqlite("cannot inspect upload journal") }
            let step = sqlite3_step(existing); sqlite3_finalize(existing)
            guard step == SQLITE_DONE else { throw LocalUploadJournalError.sqlite("not an empty upload journal") }
        }
        guard chmod(databaseURL.path, S_IRUSR | S_IWUSR) == 0 else {
            throw LocalUploadJournalError.sqlite("cannot protect upload journal")
        }
        guard sqlite3_exec(raw, """
            CREATE TABLE IF NOT EXISTS local_upload_intents(
                id TEXT PRIMARY KEY, scope_id TEXT NOT NULL, path_key TEXT NOT NULL, payload TEXT NOT NULL,
                state TEXT NOT NULL DEFAULT 'queued', next_attempt REAL NOT NULL,
                created_at REAL NOT NULL, updated_at REAL NOT NULL,
                owner_pid INTEGER, owner_token TEXT, attempts INTEGER NOT NULL DEFAULT 0,
                remote_id TEXT, remote_version TEXT, confirmed_md5 TEXT,
                error_detail TEXT);
            CREATE INDEX IF NOT EXISTS local_upload_ready
                ON local_upload_intents(scope_id,state,next_attempt,created_at);
            CREATE INDEX IF NOT EXISTS local_upload_path
                ON local_upload_intents(scope_id,path_key,state);
            CREATE TABLE IF NOT EXISTS local_file_identity_claims(
                scope_id TEXT NOT NULL, root_key TEXT NOT NULL, local_identity TEXT NOT NULL,
                path_key TEXT NOT NULL, PRIMARY KEY(scope_id,root_key,local_identity));
            CREATE TABLE IF NOT EXISTS local_file_identity_seeded(
                scope_id TEXT NOT NULL, root_key TEXT NOT NULL,
                PRIMARY KEY(scope_id,root_key));
            CREATE INDEX IF NOT EXISTS local_file_identity_path
                ON local_file_identity_claims(scope_id,root_key,path_key);
            CREATE TABLE IF NOT EXISTS local_upload_priority_epochs(scope_id TEXT PRIMARY KEY,epoch INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS local_file_observations(
                scope_id TEXT NOT NULL, root_key TEXT NOT NULL, path_key TEXT NOT NULL,
                relative_path TEXT NOT NULL, event_id INTEGER NOT NULL, flags INTEGER NOT NULL,
                revision INTEGER NOT NULL DEFAULT 1, state TEXT NOT NULL DEFAULT 'ready',
                ready_at REAL NOT NULL, error_detail TEXT,
                PRIMARY KEY(scope_id,root_key,path_key));
            CREATE INDEX IF NOT EXISTS local_file_observations_ready
                ON local_file_observations(scope_id,root_key,state,ready_at);
            CREATE TABLE IF NOT EXISTS local_file_observation_owners(
                scope_id TEXT NOT NULL, root_key TEXT NOT NULL, path_key TEXT NOT NULL,
                revision INTEGER NOT NULL, owner_pid INTEGER NOT NULL, owner_instance TEXT,
                token TEXT NOT NULL, PRIMARY KEY(scope_id,root_key,path_key));
            CREATE TABLE IF NOT EXISTS local_directory_scans(
                scope_id TEXT NOT NULL, root_key TEXT NOT NULL, path_key TEXT NOT NULL,
                revision INTEGER NOT NULL, PRIMARY KEY(scope_id,root_key,path_key));
            CREATE TABLE IF NOT EXISTS local_file_checkpoints(
                scope_id TEXT NOT NULL, root_key TEXT NOT NULL, event_id INTEGER NOT NULL,
                needs_rescan INTEGER NOT NULL,
                PRIMARY KEY(scope_id,root_key));
            CREATE TABLE IF NOT EXISTS local_directory_creations(
                scope_id TEXT NOT NULL, root_key TEXT NOT NULL, path_key TEXT NOT NULL,
                local_identity TEXT NOT NULL, state TEXT NOT NULL, remote_payload TEXT,
                PRIMARY KEY(scope_id,root_key,path_key,local_identity));
            CREATE INDEX IF NOT EXISTS local_directory_identity_receipts
                ON local_directory_creations(scope_id,root_key,local_identity,state,path_key);
            CREATE TABLE IF NOT EXISTS local_directory_jobs(
                id TEXT PRIMARY KEY,scope_id TEXT NOT NULL,root_key TEXT NOT NULL,path_key TEXT NOT NULL,
                payload TEXT NOT NULL,state TEXT NOT NULL DEFAULT 'queued',is_realtime INTEGER NOT NULL,event_id INTEGER NOT NULL,
                next_attempt REAL NOT NULL,created_at REAL NOT NULL,owner_pid INTEGER,owner_instance TEXT,
                owner_token TEXT,error_detail TEXT,parent_key TEXT,parent_revision INTEGER);
            CREATE INDEX IF NOT EXISTS local_directory_jobs_ready
                ON local_directory_jobs(scope_id,root_key,state,is_realtime DESC,next_attempt,created_at,id);
            CREATE INDEX IF NOT EXISTS local_directory_claim_order
                ON local_directory_jobs(scope_id,root_key,is_realtime DESC,next_attempt,created_at,id)
                WHERE state IN ('queued','retry');
            CREATE INDEX IF NOT EXISTS local_directory_claim_covering
                ON local_directory_jobs(scope_id,root_key,is_realtime DESC,next_attempt,created_at,id,parent_key,path_key,event_id)
                WHERE state IN ('queued','retry');
            CREATE INDEX IF NOT EXISTS local_directory_live_event
                ON local_directory_jobs(scope_id,root_key,event_id)
                WHERE state IN ('queued','retry') AND is_realtime=1;
            CREATE INDEX IF NOT EXISTS local_directory_jobs_path ON local_directory_jobs(scope_id,root_key,path_key,state);
            CREATE INDEX IF NOT EXISTS local_directory_scope_path ON local_directory_jobs(scope_id,path_key,state);
            CREATE TABLE IF NOT EXISTS local_upload_transfer_bindings(
                scope_id TEXT NOT NULL, transfer_id TEXT NOT NULL, intent_id TEXT NOT NULL,
                owner_pid INTEGER NOT NULL, PRIMARY KEY(scope_id,transfer_id));
            CREATE TABLE IF NOT EXISTS nas_service_upload_bindings(
                scope_id TEXT NOT NULL, intent_id TEXT NOT NULL, client_id TEXT NOT NULL,
                operation_id TEXT NOT NULL, payload TEXT NOT NULL,
                PRIMARY KEY(scope_id,intent_id), UNIQUE(scope_id,client_id,operation_id));
            CREATE TABLE IF NOT EXISTS nas_service_upload_observations(
                scope_id TEXT NOT NULL,intent_id TEXT NOT NULL,operation_id TEXT NOT NULL,
                sha256 TEXT NOT NULL,byte_count INTEGER NOT NULL,observed_at REAL NOT NULL,
                PRIMARY KEY(scope_id,intent_id));
            CREATE TABLE IF NOT EXISTS legacy_equivalence_observations(
                scope_id TEXT NOT NULL,intent_id TEXT NOT NULL,root_identity TEXT NOT NULL,
                local_parent_identity TEXT NOT NULL,current_parent TEXT NOT NULL,historical_parent_id TEXT NOT NULL,
                historical_parent_path TEXT NOT NULL,source_generation TEXT NOT NULL,sha256 TEXT NOT NULL,
                byte_count INTEGER NOT NULL,observed_at REAL NOT NULL,PRIMARY KEY(scope_id,intent_id));
            CREATE TABLE IF NOT EXISTS local_upload_parent_waits(
                intent_id TEXT PRIMARY KEY, scope_id TEXT NOT NULL, parent_key TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS local_file_parent_waits(
                scope_id TEXT NOT NULL, root_key TEXT NOT NULL, path_key TEXT NOT NULL,
                revision INTEGER NOT NULL, parent_key TEXT NOT NULL,
                PRIMARY KEY(scope_id,root_key,path_key));
            CREATE TABLE IF NOT EXISTS local_directory_availability(
                scope_id TEXT NOT NULL, parent_key TEXT NOT NULL, revision INTEGER NOT NULL,
                PRIMARY KEY(scope_id,parent_key));
            CREATE TABLE IF NOT EXISTS native_file_payloads(
                id TEXT PRIMARY KEY,scope_id TEXT NOT NULL,request_id TEXT NOT NULL,
                path_key TEXT NOT NULL,payload TEXT NOT NULL,state TEXT NOT NULL,
                latest_intent_id TEXT,confirmed_md5 TEXT,updated_at REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS native_file_payload_recovery
                ON native_file_payloads(scope_id,state,updated_at,id);
            """, nil, nil, nil) == SQLITE_OK else {
            throw LocalUploadJournalError.sqlite(String(cString: sqlite3_errmsg(raw)))
        }
        if version < 2 {
            guard sqlite3_exec(raw, """
                ALTER TABLE local_upload_intents ADD COLUMN is_live INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE local_file_observations ADD COLUMN is_live INTEGER NOT NULL DEFAULT 0;
                UPDATE local_file_observations SET is_live=1 WHERE relative_path!='' AND flags!=0;
                """, nil, nil, nil) == SQLITE_OK else {
                throw LocalUploadJournalError.sqlite(String(cString: sqlite3_errmsg(raw)))
            }
        }
        if version < 4 {
            guard sqlite3_exec(raw, "ALTER TABLE local_upload_intents ADD COLUMN priority_epoch INTEGER NOT NULL DEFAULT 0", nil, nil, nil) == SQLITE_OK else {
                throw LocalUploadJournalError.sqlite(String(cString: sqlite3_errmsg(raw)))
            }
        }
        if version < 8 {
            // Fixtures and freshly created journals may already carry the
            // column, so add it only when it is really missing.
            var exists = false
            var columns: OpaquePointer?
            if sqlite3_prepare_v2(raw, "PRAGMA table_info(local_upload_intents)", -1, &columns, nil) == SQLITE_OK,
               let columns {
                while sqlite3_step(columns) == SQLITE_ROW {
                    if let name = sqlite3_column_text(columns, 1), String(cString: name) == "capture_retired" {
                        exists = true
                    }
                }
                sqlite3_finalize(columns)
            }
            if !exists {
                guard sqlite3_exec(raw, "ALTER TABLE local_upload_intents ADD COLUMN capture_retired INTEGER NOT NULL DEFAULT 0", nil, nil, nil) == SQLITE_OK else {
                    throw LocalUploadJournalError.sqlite(String(cString: sqlite3_errmsg(raw)))
                }
            }
        }
        if version < 5 {
            // Old merged flags cannot identify the actual content event. Keep
            // the work, but do not invent current-session provenance for it.
            guard sqlite3_exec(raw, "ALTER TABLE local_file_observations ADD COLUMN priority_event_id INTEGER NOT NULL DEFAULT 0", nil, nil, nil) == SQLITE_OK else {
                throw LocalUploadJournalError.sqlite(String(cString: sqlite3_errmsg(raw)))
            }
        }
        guard sqlite3_exec(raw, """
            DROP INDEX IF EXISTS local_upload_ready_priority;
            CREATE INDEX IF NOT EXISTS local_upload_capture_retirement
                ON local_upload_intents(scope_id,state,updated_at) WHERE capture_retired=0;
            CREATE INDEX IF NOT EXISTS local_upload_ready_priority_epoch
                ON local_upload_intents(scope_id,priority_epoch DESC,is_live DESC,next_attempt,created_at,id)
                WHERE state IN ('queued','retry');
            CREATE INDEX IF NOT EXISTS local_file_observations_dispatch
                ON local_file_observations(scope_id,root_key,is_live DESC,ready_at,event_id DESC,path_key)
                WHERE state='ready';
            CREATE INDEX IF NOT EXISTS local_file_observations_priority_event
                ON local_file_observations(scope_id,root_key,priority_event_id DESC,ready_at,is_live,flags)
                WHERE state='ready' AND is_live>0 AND priority_event_id>0;
            CREATE INDEX IF NOT EXISTS local_observation_ready_priority
                ON local_file_observations(scope_id,root_key,state,is_live DESC,ready_at,event_id DESC,path_key);
            CREATE INDEX IF NOT EXISTS local_directory_parent_wait
                ON local_directory_jobs(scope_id,root_key,parent_key,state);
            CREATE INDEX IF NOT EXISTS local_upload_parent_wait_lookup
                ON local_upload_parent_waits(scope_id,parent_key,intent_id);
            CREATE INDEX IF NOT EXISTS local_file_parent_wait_lookup
                ON local_file_parent_waits(scope_id,root_key,parent_key,path_key,revision);
            PRAGMA user_version=\(version == 9 ? 9 : 8);
            COMMIT;
            """, nil, nil, nil) == SQLITE_OK else {
            throw LocalUploadJournalError.sqlite(String(cString: sqlite3_errmsg(raw)))
        }
        if version < 7 {
            // Ready-set scheduling reads each pending directory's parent path.
            // Older rows only stored the full path, so derive it once here with
            // the raw SQLite API (init is nonisolated).
            var rows: OpaquePointer?
            if sqlite3_prepare_v2(raw, "SELECT id, path_key FROM local_directory_jobs WHERE parent_key IS NULL", -1, &rows, nil) == SQLITE_OK,
               let rows {
                var pending: [(String, String)] = []
                while sqlite3_step(rows) == SQLITE_ROW {
                    if let idText = sqlite3_column_text(rows, 0), let pathText = sqlite3_column_text(rows, 1) {
                        pending.append((String(cString: idText), String(cString: pathText)))
                    }
                }
                sqlite3_finalize(rows)
                if !pending.isEmpty {
                    var update: OpaquePointer?
                    if sqlite3_prepare_v2(raw, "UPDATE local_directory_jobs SET parent_key=? WHERE id=?", -1, &update, nil) == SQLITE_OK,
                       let update {
                        for (id, path) in pending {
                            sqlite3_reset(update); sqlite3_clear_bindings(update)
                            let parent = Self.parentPath(of: path)
                            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                            guard sqlite3_bind_text(update, 1, parent, -1, transient) == SQLITE_OK,
                                  sqlite3_bind_text(update, 2, id, -1, transient) == SQLITE_OK,
                                  sqlite3_step(update) == SQLITE_DONE else {
                                sqlite3_finalize(update)
                                throw LocalUploadJournalError.sqlite(String(cString: sqlite3_errmsg(raw)))
                            }
                        }
                        sqlite3_finalize(update)
                    }
                }
            }
        }
        initializing = false
        guard sqlite3_exec(raw, "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL", nil, nil, nil) == SQLITE_OK else {
            throw LocalUploadJournalError.sqlite("cannot configure durable upload journal")
        }
        // The journal contains private relative paths, never credentials.
        guard chmod(databaseURL.path, S_IRUSR | S_IWUSR) == 0 else {
            throw LocalUploadJournalError.sqlite("cannot protect local upload journal")
        }
    }

    /// An explicit reconciliation creates a new scheduling generation without
    /// deleting captured bytes, remote receipts, or namespace mutation history.
    /// It is idempotent per root/request and must precede starting any workers.
    public func beginFilesystemReconciliation(rootKey: String, request: String, eventID: UInt64,
                                               now: Date = Date()) throws {
        guard !rootKey.isEmpty, !request.isEmpty, eventID <= UInt64(Int64.max) else {
            throw LocalUploadJournalError.invalidIntent
        }
        try transaction {
            try execute("""
                CREATE TABLE IF NOT EXISTS local_reconciliation_runs(
                    scope_id TEXT NOT NULL,root_key TEXT NOT NULL,request TEXT NOT NULL,
                    started_at REAL NOT NULL,event_id INTEGER NOT NULL,
                    PRIMARY KEY(scope_id,root_key,request));
                CREATE TABLE IF NOT EXISTS local_reconciliation_history(
                    scope_id TEXT NOT NULL,request TEXT NOT NULL,intent_id TEXT NOT NULL,
                    old_state TEXT NOT NULL,old_attempts INTEGER NOT NULL,
                    old_next_attempt REAL NOT NULL,old_error TEXT,
                    PRIMARY KEY(scope_id,request,intent_id));
                """)
            let existing = try statement("SELECT 1 FROM local_reconciliation_runs WHERE scope_id=? AND root_key=? AND request=?")
            defer { sqlite3_finalize(existing) }
            bind(scopeID, at: 1, to: existing); bind(rootKey, at: 2, to: existing); bind(request, at: 3, to: existing)
            if sqlite3_step(existing) == SQLITE_ROW { return }
            // Never reassign work owned by a live process. Startup has not
            // launched this coordinator's workers yet.
            let owners = try statement("""
                SELECT owner_pid FROM local_upload_intents WHERE scope_id=? AND state='leased'
                UNION SELECT owner_pid FROM local_directory_jobs WHERE scope_id=? AND state='leased'
                UNION SELECT owner_pid FROM local_file_observation_owners WHERE scope_id=?
                """)
            defer { sqlite3_finalize(owners) }
            for i: Int32 in 1...3 { bind(scopeID, at: i, to: owners) }
            while sqlite3_step(owners) == SQLITE_ROW {
                let pid = sqlite3_column_int(owners, 0)
                if pid > 0 && (kill(pid, 0) == 0 || errno != ESRCH) {
                    throw LocalUploadJournalError.sqlite("reconciliation awaits joined upload owners")
                }
            }
            let history = try statement("""
                INSERT OR IGNORE INTO local_reconciliation_history
                SELECT scope_id,?,id,state,attempts,next_attempt,error_detail FROM local_upload_intents
                WHERE scope_id=? AND state IN ('queued','retry','blocked','leased')
                """)
            defer { sqlite3_finalize(history) }; bind(request, at: 1, to: history); bind(scopeID, at: 2, to: history); try done(history)
            for sql in [
                "UPDATE local_upload_intents SET state='retained',owner_pid=NULL,owner_token=NULL WHERE scope_id=? AND state IN ('queued','retry','blocked','leased')",
                "UPDATE local_directory_jobs SET state='retained',owner_pid=NULL,owner_instance=NULL,owner_token=NULL WHERE scope_id=? AND state IN ('queued','retry','blocked','leased')",
                "UPDATE local_file_observations SET state='handled' WHERE scope_id=? AND state='ready'",
                "DELETE FROM local_file_observation_owners WHERE scope_id=?"
            ] {
                let update = try statement(sql); defer { sqlite3_finalize(update) }
                bind(scopeID, at: 1, to: update); try done(update)
            }
            let root = try statement("""
                INSERT INTO local_file_observations(scope_id,root_key,path_key,relative_path,event_id,flags,ready_at)
                VALUES(?,?,'','',?,131072,?)
                ON CONFLICT(scope_id,root_key,path_key) DO UPDATE SET
                    event_id=MAX(event_id,excluded.event_id),revision=revision+1,state='ready',
                    flags=131072,is_live=0,priority_event_id=0,ready_at=excluded.ready_at,error_detail=NULL
                """)
            defer { sqlite3_finalize(root) }; bind(scopeID, at: 1, to: root); bind(rootKey, at: 2, to: root)
            sqlite3_bind_int64(root, 3, Int64(eventID)); sqlite3_bind_double(root, 4, now.timeIntervalSince1970); try done(root)
            let receipt = try statement("INSERT INTO local_reconciliation_runs VALUES(?,?,?,?,?)")
            defer { sqlite3_finalize(receipt) }; bind(scopeID, at: 1, to: receipt); bind(rootKey, at: 2, to: receipt)
            bind(request, at: 3, to: receipt); sqlite3_bind_double(receipt, 4, now.timeIntervalSince1970)
            sqlite3_bind_int64(receipt, 5, Int64(eventID)); try done(receipt)
        }
    }

    /// Seed known backlog paths as observations, never as runnable uploads.
    /// A full tree walk can contain hundreds of thousands of placeholders; it
    /// must not keep existing captured files from reaching local validation.
    public func seedRetainedReconciliation(rootKey: String, request: String, eventID: UInt64) throws {
        guard !rootKey.isEmpty, !request.isEmpty, eventID <= UInt64(Int64.max) else {
            throw LocalUploadJournalError.invalidIntent
        }
        try transaction {
            try execute("""
                CREATE TABLE IF NOT EXISTS local_reconciliation_seeds(
                    scope_id TEXT NOT NULL,root_key TEXT NOT NULL,request TEXT NOT NULL,
                    PRIMARY KEY(scope_id,root_key,request));
                """)
            let receipt = try statement("INSERT OR IGNORE INTO local_reconciliation_seeds VALUES(?,?,?)")
            defer { sqlite3_finalize(receipt) }
            bind(scopeID, at: 1, to: receipt); bind(rootKey, at: 2, to: receipt); bind(request + ":generation-recheck-v4", at: 3, to: receipt)
            try done(receipt)
            guard sqlite3_changes(db) == 1 else { return }
            // Earlier executors classified a changed source as a permanent
            // capture failure. Revalidate those exact legacy failures; never
            // reset actual version/ownership conflicts.
            let legacy = try statement("""
                UPDATE local_upload_intents SET state='retained'
                WHERE scope_id=? AND state='blocked'
                  AND error_detail='捕获校验：BinDriveAuth.LocalUploadExecutionIssue (1)'
                """)
            defer { sqlite3_finalize(legacy) }
            bind(scopeID, at: 1, to: legacy); try done(legacy)
            let seeds = try statement("""
                INSERT INTO local_file_observations(scope_id,root_key,path_key,relative_path,event_id,flags,ready_at)
                SELECT scope_id,?,path_key,json_extract(payload,'$.relativePath'),?,0,0
                FROM local_upload_intents
                WHERE scope_id=? AND state='retained' AND json_valid(payload)
                  AND json_type(payload,'$.relativePath')='text'
                ON CONFLICT(scope_id,root_key,path_key) DO UPDATE SET
                    revision=local_file_observations.revision+1,state='ready',
                    ready_at=0,error_detail=NULL
                """)
            defer { sqlite3_finalize(seeds) }
            bind(rootKey, at: 1, to: seeds); sqlite3_bind_int64(seeds, 2, Int64(eventID))
            bind(scopeID, at: 3, to: seeds); try done(seeds)
            let directories = try statement("""
                INSERT INTO local_file_observations(scope_id,root_key,path_key,relative_path,event_id,flags,ready_at)
                SELECT scope_id,root_key,path_key,json_extract(payload,'$.relativePath'),?,0,-1
                FROM local_directory_jobs
                WHERE scope_id=? AND root_key=? AND state='retained' AND json_valid(payload)
                  AND json_type(payload,'$.relativePath')='text'
                ON CONFLICT(scope_id,root_key,path_key) DO UPDATE SET
                    revision=local_file_observations.revision+1,state='ready',
                    ready_at=-1,error_detail=NULL
                """)
            defer { sqlite3_finalize(directories) }
            sqlite3_bind_int64(directories, 1, Int64(eventID))
            bind(scopeID, at: 2, to: directories); bind(rootKey, at: 3, to: directories); try done(directories)
        }
    }

    /// Dependencies are observations, never permission to recreate a directory.
    /// An already queued dependency keeps its revision, so many waiting children
    /// cannot continually invalidate the same in-flight parent observation.
    public func requestDirectoryObservation(relativePath: String, rootKey: String) throws {
        guard !relativePath.isEmpty, !rootKey.isEmpty,
              relativePath.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else { return }
        let query = try statement("""
            INSERT INTO local_file_observations(scope_id,root_key,path_key,relative_path,event_id,flags,ready_at)
            VALUES(?,?,?,?,0,0,-1)
            ON CONFLICT(scope_id,root_key,path_key) DO UPDATE SET
                revision=local_file_observations.revision+CASE WHEN local_file_observations.state='ready' THEN 0 ELSE 1 END,
                state='ready',ready_at=-1,error_detail=NULL
            WHERE local_file_observations.state!='ready' OR local_file_observations.ready_at>=0
            """)
        defer { sqlite3_finalize(query) }
        bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        bind(relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 3, to: query)
        bind(relativePath, at: 4, to: query); try done(query)
    }

    /// Called only after discovery has inspected this exact local generation.
    /// Historical receipts stay intact; absent/moved sources stay retained.
    public func admitReconciledCapture(_ intent: LocalUploadIntent, now: Date = Date()) throws {
        guard valid(intent) else { throw LocalUploadJournalError.invalidIntent }
        try transaction {
            let query = try statement("""
                UPDATE local_upload_intents SET state='queued',attempts=0,next_attempt=?,updated_at=?,
                    error_detail=NULL,is_live=0,priority_epoch=0
                WHERE scope_id=? AND id=? AND state IN ('retained','sourceMissing','superseded')
                """)
            defer { sqlite3_finalize(query) }
            sqlite3_bind_double(query, 1, now.timeIntervalSince1970); sqlite3_bind_double(query, 2, now.timeIntervalSince1970)
            bind(scopeID, at: 3, to: query); bind(intent.id, at: 4, to: query); try done(query)
            // A restored exact generation may become current again. Conversely,
            // a retained older generation must not remain pending forever once
            // discovery has validated a usable owner for the current bytes.
            // Do not touch live leases, conflicts, receipts or capture bodies.
            let retire = try statement("""
                UPDATE local_upload_intents SET state='superseded',updated_at=?,
                    error_detail='当前本地版本已有有效任务或确认回执；旧版本捕获保留'
                WHERE scope_id=? AND path_key=? AND state='retained' AND id<>?
                  AND json_valid(payload) AND json_extract(payload,'$.relativePath')=?
                  AND EXISTS(SELECT 1 FROM local_upload_intents current
                      WHERE current.scope_id=? AND current.id=?
                        AND current.state IN ('queued','retry','leased','remoteCommitted'))
                """)
            defer { sqlite3_finalize(retire) }
            sqlite3_bind_double(retire, 1, now.timeIntervalSince1970)
            bind(scopeID, at: 2, to: retire)
            bind(intent.relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 3, to: retire)
            bind(intent.id, at: 4, to: retire); bind(intent.relativePath, at: 5, to: retire)
            bind(scopeID, at: 6, to: retire); bind(intent.id, at: 7, to: retire); try done(retire)
        }
    }

    public func enqueueDirectory(_ intent: LocalDirectoryIntent, realtime: Bool = false, eventID: UInt64 = 0, now: Date = Date()) throws {
        guard intent.scopeID == scopeID, !intent.rootKey.isEmpty, !intent.localIdentity.isEmpty, eventID <= UInt64(Int64.max),
              !intent.relativePath.isEmpty,
              intent.relativePath.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
              intent.id == LocalDirectoryIntent(scopeID: scopeID, rootKey: intent.rootKey,
                  relativePath: intent.relativePath, localIdentity: intent.localIdentity).id else { throw LocalUploadJournalError.invalidIntent }
        let query = try statement("""
            INSERT INTO local_directory_jobs(id,scope_id,root_key,path_key,payload,is_realtime,event_id,next_attempt,created_at,parent_key)
            VALUES(?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET is_realtime=MAX(is_realtime,excluded.is_realtime),event_id=MAX(event_id,excluded.event_id),parent_key=excluded.parent_key,
                state=CASE WHEN state IN ('retained','sourceMissing','skipped') THEN 'queued' ELSE state END,
                next_attempt=CASE WHEN state IN ('retained','sourceMissing','skipped') THEN excluded.next_attempt ELSE next_attempt END,
                parent_revision=CASE WHEN state IN ('retained','sourceMissing','skipped') THEN NULL ELSE parent_revision END
            """)
        defer { sqlite3_finalize(query) }; bind(intent.id, at: 1, to: query); bind(scopeID, at: 2, to: query)
        bind(intent.rootKey, at: 3, to: query); bind(intent.relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 4, to: query)
        bind(String(decoding: try JSONEncoder().encode(intent), as: UTF8.self), at: 5, to: query)
        sqlite3_bind_int(query, 6, realtime ? 1 : 0); sqlite3_bind_int64(query, 7, Int64(eventID))
        sqlite3_bind_double(query, 8, now.timeIntervalSince1970); sqlite3_bind_double(query, 9, now.timeIntervalSince1970)
        bind(Self.parentPath(of: intent.relativePath), at: 10, to: query); try done(query)
    }

    /// Parent path used by ready-set scheduling. Top-level directories use the
    /// empty string, which the claim query treats as always ready (the share
    /// root itself is confirmed when the session authenticates).
    static func parentPath(of relativePath: String) -> String {
        let normalized = relativePath.precomposedStringWithCanonicalMapping.lowercased()
        let parent = (normalized as NSString).deletingLastPathComponent
        return parent == "." ? "" : parent
    }

    public func claimDirectory(rootKey: String, realtimeOnly: Bool = false, afterEventID: UInt64? = nil, now: Date = Date(),
                               processIsAlive: (Int32) -> Bool = { kill($0, 0) == 0 || errno != ESRCH }) throws -> LocalDirectoryLease? {
        try transaction {
            try requireEngine(.legacy)
            let owners = try statement("SELECT id,owner_pid,owner_instance FROM local_directory_jobs WHERE scope_id=? AND root_key=? AND state='leased'")
            bind(scopeID, at: 1, to: owners); bind(rootKey, at: 2, to: owners)
            var obsolete = [String]()
            while true {
                let step = sqlite3_step(owners)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, let id = string(owners, 0) else { sqlite3_finalize(owners); throw failure() }
                let pid = sqlite3_column_int(owners, 1)
                let old = string(owners, 2), actual = LocalProcessIdentity.token(pid: pid)
                if pid <= 0 || !processIsAlive(pid) || (old != nil && actual != nil && old != actual) { obsolete.append(id) }
            }
            sqlite3_finalize(owners)
            for id in obsolete {
                let reset = try statement("UPDATE local_directory_jobs SET state='retry',next_attempt=?,owner_pid=NULL,owner_instance=NULL,owner_token=NULL WHERE id=?")
                defer { sqlite3_finalize(reset) }; sqlite3_bind_double(reset, 1, now.timeIntervalSince1970)
                bind(id, at: 2, to: reset); try done(reset)
            }
            for _ in 0..<64 {
                let query = try statement("""
                    SELECT id,payload FROM local_directory_jobs candidate INDEXED BY \(realtimeOnly && afterEventID != nil ? "local_directory_live_event" : "local_directory_claim_covering")
                    WHERE scope_id=? AND root_key=? AND state IN ('queued','retry') AND next_attempt<=?
                      \(realtimeOnly ? "AND is_realtime=1" : "")
                      AND (parent_key IS NULL OR parent_key=''
                           OR EXISTS(SELECT 1 FROM local_directory_availability available
                                       WHERE available.scope_id=candidate.scope_id
                                         AND available.parent_key=candidate.parent_key))
                      AND NOT EXISTS(
                        SELECT 1 FROM local_directory_jobs active WHERE active.scope_id=candidate.scope_id
                          AND active.root_key=candidate.root_key AND active.path_key=candidate.path_key AND active.state='leased')
                      \(afterEventID.map { "AND event_id>\($0)" } ?? "")
                    ORDER BY is_realtime DESC,next_attempt,created_at,id LIMIT 1
                    """)
                defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
                sqlite3_bind_double(query, 3, now.timeIntervalSince1970)
                let step = sqlite3_step(query)
                if step == SQLITE_DONE { return nil }
                guard step == SQLITE_ROW, let id = string(query, 0), let payload = string(query, 1) else { throw failure() }
                guard let intent = try? JSONDecoder().decode(LocalDirectoryIntent.self, from: Data(payload.utf8)),
                      intent.id == id, intent.scopeID == scopeID, intent.rootKey == rootKey,
                      !intent.relativePath.isEmpty, !intent.localIdentity.isEmpty,
                      intent.relativePath.utf8.count <= 4096,
                      intent.relativePath.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
                      intent.id == LocalDirectoryIntent(scopeID: scopeID, rootKey: rootKey, relativePath: intent.relativePath, localIdentity: intent.localIdentity).id else {
                    let hold = try statement("UPDATE local_directory_jobs SET state='blocked',error_detail='invalid directory intent; retained' WHERE id=?")
                    defer { sqlite3_finalize(hold) }; bind(id, at: 1, to: hold); try done(hold); continue
                }
                let token = UUID().uuidString
                let claim = try statement("UPDATE local_directory_jobs SET state='leased',owner_pid=?,owner_instance=?,owner_token=? WHERE id=?")
                defer { sqlite3_finalize(claim) }; sqlite3_bind_int(claim, 1, ownerPID)
                if let instance = LocalProcessIdentity.token(pid: ownerPID) { bind(instance, at: 2, to: claim) }
                bind(token, at: 3, to: claim); bind(id, at: 4, to: claim); try done(claim)
                return LocalDirectoryLease(intent: intent, token: token)
            }
            return nil
        }
    }

    public func finishDirectory(_ lease: LocalDirectoryLease, detail: String? = nil, retryAt: Date? = nil,
                                 blocked: Bool = false, skipped: Bool = false,
                                 parentPath: String? = nil, parentRevision: Int64? = nil, publishParent: Bool = false,
                                 now: Date = Date()) throws {
        try transaction {
            let query = try statement("""
                UPDATE local_directory_jobs SET state=?,error_detail=?,next_attempt=?,owner_pid=NULL,owner_instance=NULL,owner_token=NULL,
                    parent_key=?,parent_revision=? WHERE id=? AND scope_id=? AND state='leased' AND owner_token=?
                """)
            defer { sqlite3_finalize(query) }; bind(skipped ? "skipped" : blocked ? "blocked" : retryAt == nil ? "completed" : "retry", at: 1, to: query)
            if let detail { bind(String(detail.prefix(1000)), at: 2, to: query) }
            sqlite3_bind_double(query, 3, (retryAt ?? now).timeIntervalSince1970)
            if let parentPath { bind(parentPath.precomposedStringWithCanonicalMapping.lowercased(), at: 4, to: query) }
            if let parentRevision { sqlite3_bind_int64(query, 5, parentRevision) }
            bind(lease.intent.id, at: 6, to: query); bind(scopeID, at: 7, to: query); bind(lease.token, at: 8, to: query); try done(query)
            guard sqlite3_changes(db) == 1 else { throw LocalUploadJournalError.staleLease }
            if publishParent && retryAt == nil && !blocked {
                try publishParentAvailable(rootKey: lease.intent.rootKey, relativePath: lease.intent.relativePath, now: now)
            }
            if retryAt != nil, let parentPath, let parentRevision,
               try parentAvailabilityRevision(relativePath: parentPath) > parentRevision {
                let ready = try statement("UPDATE local_directory_jobs SET next_attempt=MIN(next_attempt,?) WHERE id=? AND state='retry'")
                defer { sqlite3_finalize(ready) }; sqlite3_bind_double(ready, 1, now.timeIntervalSince1970)
                bind(lease.intent.id, at: 2, to: ready); try done(ready)
            }
        }
    }

    @discardableResult
    public func requeueSkippedDirectoryConflicts(rootKey: String, now: Date = Date()) throws -> Int {
        let query = try statement("""
            UPDATE local_directory_jobs SET state='queued',next_attempt=?,error_detail=NULL,
                owner_pid=NULL,owner_instance=NULL,owner_token=NULL,parent_revision=NULL
            WHERE scope_id=? AND root_key=? AND (
                (state='skipped' AND error_detail='重复目录身份冲突，永久跳过') OR
                (state='blocked' AND error_detail='无法核实同名 NAS 目录属于这次本地创建，已保留双方内容')
            )
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, now.timeIntervalSince1970)
        bind(scopeID, at: 2, to: query); bind(rootKey, at: 3, to: query)
        try done(query)
        return Int(sqlite3_changes(db))
    }

    public func directoryState(of id: String) throws -> String? {
        let query = try statement("SELECT state FROM local_directory_jobs WHERE id=? AND scope_id=?")
        defer { sqlite3_finalize(query) }; bind(id, at: 1, to: query); bind(scopeID, at: 2, to: query)
        let step = sqlite3_step(query)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw failure() }; return string(query, 0)
    }

    public func blockedDirectoryJobs(rootKey: String) throws -> Int {
        let query = try statement("SELECT COUNT(*) FROM local_directory_jobs WHERE scope_id=? AND root_key=? AND state='blocked'")
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        guard sqlite3_step(query) == SQLITE_ROW else { throw failure() }; return Int(sqlite3_column_int64(query, 0))
    }

    public func directoryHoldDescription(rootKey: String) throws -> String {
        let query = try statement("""
            SELECT error_detail,COUNT(*) FROM local_directory_jobs
            WHERE scope_id=? AND root_key=? AND state='blocked' GROUP BY error_detail
            """)
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        var missing = 0, other = 0
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw failure() }
            let count = Int(sqlite3_column_int64(query, 1))
            if string(query, 0)?.hasPrefix("原本地目录已移动或删除") == true { missing += count }
            else { other += count }
        }
        let files = try blockedFileObservations(rootKey: rootKey)
        var parts: [String] = []
        if missing > 0 { parts.append("\(missing) 个目录原路径已移动或删除，等待核对") }
        if other > 0 { parts.append("\(other) 个目录身份或权限需要核对") }
        if files > 0 { parts.append("\(files) 项本地文件观察需要核对") }
        return parts.joined(separator: "；")
    }

    public func nextDirectoryDate(rootKey: String, realtimeOnly: Bool = false, afterEventID: UInt64? = nil) throws -> Date? {
        let query = try statement("""
            SELECT MIN(next_attempt) FROM local_directory_jobs candidate INDEXED BY \(realtimeOnly && afterEventID != nil ? "local_directory_live_event" : "local_directory_claim_covering") WHERE scope_id=? AND root_key=?
             AND state IN ('queued','retry') \(realtimeOnly ? "AND is_realtime=1" : "")
             AND (parent_key IS NULL OR parent_key=''
                  OR EXISTS(SELECT 1 FROM local_directory_availability available
                      WHERE available.scope_id=candidate.scope_id
                        AND available.parent_key=candidate.parent_key))
             \(afterEventID.map { "AND event_id>\($0)" } ?? "")
             AND NOT EXISTS(SELECT 1 FROM local_directory_jobs active WHERE active.scope_id=candidate.scope_id
                 AND active.root_key=candidate.root_key AND active.path_key=candidate.path_key AND active.state='leased')
            """)
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        guard sqlite3_step(query) == SQLITE_ROW else { throw failure() }
        return sqlite3_column_type(query, 0) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(query, 0))
    }

    /// Scheduling hints can be reconstructed from the catalog after restart.
    /// They do not authorize a remote create: the executor still verifies the
    /// parent and local identity. Page by key so recovery remains bounded.
    public func unresolvedDirectoryParents(rootKey: String, after: String = "", limit: Int = 128) throws -> [String] {
        let query = try statement("""
            SELECT DISTINCT parent_key FROM local_directory_jobs candidate
            WHERE scope_id=? AND root_key=? AND parent_key>?
              AND state IN ('queued','retry')
              AND NOT EXISTS(SELECT 1 FROM local_directory_availability available
                  WHERE available.scope_id=candidate.scope_id AND available.parent_key=candidate.parent_key)
            ORDER BY parent_key LIMIT ?
            """)
        defer { sqlite3_finalize(query) }
        bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query); bind(after, at: 3, to: query)
        sqlite3_bind_int(query, 4, Int32(max(1, min(limit, 256))))
        var paths: [String] = []
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return paths }
            guard step == SQLITE_ROW, let path = string(query, 0) else { throw failure() }
            paths.append(path)
        }
    }

    /// An attempt's failure is not a durable intent's current state. Resolve
    /// exact bindings, never infer recovery from a filename or elapsed time.
    public func settledOrRetryingTransferIDs(_ ids: [String]) throws -> [String] {
        let query = try statement("""
            SELECT 1 FROM local_upload_transfer_bindings binding
            JOIN local_upload_intents intent ON intent.id=binding.intent_id AND intent.scope_id=binding.scope_id
            WHERE binding.scope_id=? AND binding.transfer_id=?
              AND intent.state IN ('queued','retry','sourceMissing','superseded','remoteCommitted')
            """)
        defer { sqlite3_finalize(query) }
        var result: [String] = []
        for id in ids {
            sqlite3_reset(query); sqlite3_clear_bindings(query)
            bind(scopeID, at: 1, to: query); bind(id, at: 2, to: query)
            let step = sqlite3_step(query)
            if step == SQLITE_ROW { result.append(id) }
            else if step != SQLITE_DONE { throw failure() }
        }
        return result
    }

    public func bindTransfer(_ transferID: String, to lease: LocalUploadLease) throws {
        guard !transferID.isEmpty else { throw LocalUploadJournalError.invalidIntent }
        let query = try statement("""
            INSERT INTO local_upload_transfer_bindings(scope_id,transfer_id,intent_id,owner_pid)
            SELECT scope_id,?,id,owner_pid FROM local_upload_intents
             WHERE id=? AND state='leased' AND owner_token=? AND scope_id=?
            """)
        defer { sqlite3_finalize(query) }; bind(transferID, at: 1, to: query); bind(lease.intent.id, at: 2, to: query)
        bind(lease.token, at: 3, to: query); bind(scopeID, at: 4, to: query); try done(query)
        guard sqlite3_changes(db) == 1 else { throw LocalUploadJournalError.staleLease }
    }

    /// Native work uses the common namespace lease, not a fabricated engine
    /// upload lease. Bind its actual process and protected local generation
    /// before sending a byte, so an update can recover the exact payload.
    public func bindNativeTransfer(_ transferID: String, intent: LocalUploadIntent, payloadID: String) throws {
        guard !transferID.isEmpty, valid(intent) else { throw LocalUploadJournalError.invalidIntent }
        try transaction {
            guard let native = try nativePayload(id: payloadID), native.relativePath == intent.relativePath,
                  intent.sourceGeneration.hasPrefix(native.localIdentity + ";"),
                  let captured = try capturedIntent(relativePath: intent.relativePath, sourceGeneration: intent.sourceGeneration),
                  captured == intent else { throw LocalUploadJournalError.unverifiedCommit }
            let binding = try statement("INSERT INTO local_upload_transfer_bindings(scope_id,transfer_id,intent_id,owner_pid) VALUES(?,?,?,?)")
            defer { sqlite3_finalize(binding) }; bind(scopeID, at: 1, to: binding); bind(transferID, at: 2, to: binding)
            bind(intent.id, at: 3, to: binding); sqlite3_bind_int(binding, 4, ownerPID); try done(binding)
            let pending = try statement("UPDATE native_file_payloads SET latest_intent_id=?,updated_at=? WHERE scope_id=? AND id=?")
            defer { sqlite3_finalize(pending) }; bind(intent.id, at: 1, to: pending)
            sqlite3_bind_double(pending, 2, Date().timeIntervalSince1970); bind(scopeID, at: 3, to: pending); bind(payloadID, at: 4, to: pending)
            try done(pending); guard sqlite3_changes(db) == 1 else { throw LocalUploadJournalError.staleLease }
        }
    }

    public func directoryChildrenRecorded(_ observation: LocalFileObservation, rootKey: String) throws -> Bool {
        let query = try statement("SELECT revision FROM local_directory_scans WHERE scope_id=? AND root_key=? AND path_key=?")
        defer { sqlite3_finalize(query) }
        bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        bind(observation.relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 3, to: query)
        let result = sqlite3_step(query)
        if result == SQLITE_DONE { return false }
        guard result == SQLITE_ROW else { throw failure() }
        return sqlite3_column_int64(query, 0) == observation.revision
    }

    public func recordDirectoryChildren(_ observation: LocalFileObservation, rootKey: String) throws {
        let query = try statement("""
            INSERT INTO local_directory_scans(scope_id,root_key,path_key,revision)
            SELECT scope_id,root_key,path_key,revision FROM local_file_observations
             WHERE scope_id=? AND root_key=? AND path_key=? AND revision=?
            ON CONFLICT(scope_id,root_key,path_key) DO UPDATE SET revision=excluded.revision
            """)
        defer { sqlite3_finalize(query) }
        bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        bind(observation.relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 3, to: query)
        sqlite3_bind_int64(query, 4, observation.revision); try done(query)
    }

    private func statement(_ sql: String) throws -> OpaquePointer {
        var value: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &value, nil) == SQLITE_OK, let value else { throw failure() }
        return value
    }
    private func failure() -> LocalUploadJournalError { .sqlite(String(cString: sqlite3_errmsg(db))) }
    private func bind(_ value: String, at index: Int32, to query: OpaquePointer) {
        _ = value.withCString { sqlite3_bind_text(query, index, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    }
    private func done(_ query: OpaquePointer) throws {
        guard sqlite3_step(query) == SQLITE_DONE else { throw failure() }
    }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }
    private func string(_ query: OpaquePointer, _ index: Int32) -> String? {
        sqlite3_column_text(query, index).map { String(cString: $0) }
    }
    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do { let value = try body(); try execute("COMMIT"); return value }
        catch { try? execute("ROLLBACK"); throw error }
    }

    private func activeEngineVersion() throws -> Int32 {
        let query=try statement("PRAGMA user_version");defer{sqlite3_finalize(query)}
        guard sqlite3_step(query)==SQLITE_ROW else {throw failure()};return sqlite3_column_int(query,0)
    }
    public func requireEngine(_ engine:LocalUploadEngine) throws {
        let version=try activeEngineVersion()
        guard (engine == .legacy && version == 8) || (engine == .nasService && version == 9) else {throw LocalUploadJournalError.engineMismatch}
    }

    /// The caller must first independently stop and join every older app and
    /// File Provider process, then prevent their relaunch during cutover.
    /// Schema fencing cannot stop a version-8 connection already open.
    /// No production caller may invoke this until that barrier is verified.
    public func activateNASServiceAfterExternalQuiescence() throws {
        try transaction {
            guard try activeEngineVersion()==8 else {throw LocalUploadJournalError.engineMismatch}
            let query=try statement("SELECT (SELECT count(*) FROM local_upload_intents WHERE state='leased') + (SELECT count(*) FROM local_directory_jobs WHERE state='leased') + (SELECT count(*) FROM local_file_observation_owners)")
            defer{sqlite3_finalize(query)};guard sqlite3_step(query)==SQLITE_ROW else{throw failure()}
            guard sqlite3_column_int64(query,0)==0 else {throw LocalUploadJournalError.engineBusy}
            try execute("PRAGMA user_version=9")
        }
    }

    private func valid(_ intent: LocalUploadIntent) -> Bool {
        let components = intent.relativePath.split(separator: "/", omittingEmptySubsequences: false)
        return intent.scopeID == scopeID && !components.isEmpty && intent.relativePath.utf8.count <= 4096 &&
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) &&
              !intent.sourceGeneration.isEmpty && intent.sourceGeneration.utf8.count <= 4096 && intent.byteCount >= 0 &&
              !intent.snapshotName.isEmpty && intent.snapshotName.utf8.count <= 255 && intent.snapshotName != "." && intent.snapshotName != ".." &&
              !intent.snapshotName.contains("/") && !intent.snapshotName.contains("\0") &&
              intent.expectedMD5.count == 32 &&
              intent.expectedMD5.allSatisfy({ "0123456789abcdef".contains($0) }) &&
              intent.id == LocalUploadIntent(scopeID: intent.scopeID, relativePath: intent.relativePath, sourceGeneration: intent.sourceGeneration,
                  byteCount: intent.byteCount, snapshotName: intent.snapshotName, expectedMD5: intent.expectedMD5).id
    }

    @discardableResult
    public func beginPriorityEpoch() throws -> Int64 {
        try transaction {
            let select = try statement("SELECT epoch FROM local_upload_priority_epochs WHERE scope_id=?")
            defer { sqlite3_finalize(select) }; bind(scopeID, at: 1, to: select)
            let result = sqlite3_step(select)
            guard result == SQLITE_ROW || result == SQLITE_DONE else { throw failure() }
            let previous = result == SQLITE_ROW ? sqlite3_column_int64(select, 0) : 0
            guard previous >= 0, previous < Int64.max else { throw LocalUploadJournalError.invalidIntent }
            let next = previous + 1
            let update = try statement("INSERT INTO local_upload_priority_epochs(scope_id,epoch) VALUES(?,?) ON CONFLICT(scope_id) DO UPDATE SET epoch=excluded.epoch")
            defer { sqlite3_finalize(update) }; bind(scopeID, at: 1, to: update); sqlite3_bind_int64(update, 2, next); try done(update)
            liveUploadSelections = 0
            return next
        }
    }

    @discardableResult
    public func enqueue(_ intent: LocalUploadIntent, now: Date = Date(), isLive: Bool = false, priorityEpoch: Int64? = nil) throws -> LocalUploadIntent {
        guard valid(intent), priorityEpoch == nil || priorityEpoch! > 0 else {
            throw LocalUploadJournalError.invalidIntent
        }
        return try transaction {
            if isLive {
                let live = try statement("UPDATE local_upload_intents SET is_live=1,priority_epoch=MAX(priority_epoch,?) WHERE scope_id=? AND id=? AND state IN ('queued','retry')")
                defer { sqlite3_finalize(live) }; sqlite3_bind_int64(live, 1, priorityEpoch ?? 0)
                bind(scopeID, at: 2, to: live); bind(intent.id, at: 3, to: live); try done(live)
            }
            let existing = try statement("SELECT payload FROM local_upload_intents WHERE id=?")
            defer { sqlite3_finalize(existing) }; bind(intent.id, at: 1, to: existing)
            let step = sqlite3_step(existing)
            if step == SQLITE_ROW, let payload = string(existing, 0) {
                let known = try JSONDecoder().decode(LocalUploadIntent.self, from: Data(payload.utf8))
                guard known.relativePath == intent.relativePath, known.sourceGeneration == intent.sourceGeneration,
                      known.byteCount == intent.byteCount, known.expectedMD5 == intent.expectedMD5 else {
                    throw LocalUploadJournalError.inconsistentGeneration
                }
                return known // Caller may retire only its redundant, engine-owned capture.
            }
            guard step == SQLITE_DONE else { throw failure() }
            let query = try statement("INSERT INTO local_upload_intents(id,scope_id,path_key,payload,next_attempt,created_at,updated_at,is_live,priority_epoch) VALUES(?,?,?,?,?,?,?,?,?)")
            defer { sqlite3_finalize(query) }
            bind(intent.id, at: 1, to: query)
            bind(scopeID, at: 2, to: query)
            bind(intent.relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 3, to: query)
            bind(String(decoding: try JSONEncoder().encode(intent), as: UTF8.self), at: 4, to: query)
            for i: Int32 in 5...7 { sqlite3_bind_double(query, i, now.timeIntervalSince1970) }
            sqlite3_bind_int(query, 8, isLive ? 1 : 0)
            sqlite3_bind_int64(query, 9, isLive ? priorityEpoch ?? 0 : 0)
            try done(query)
            return intent
        }
    }

    public func claimNext(now: Date = Date(), priorityEpoch: Int64? = nil, realtimeOnly: Bool = false, engine:LocalUploadEngine = .legacy, processIsAlive: (Int32) -> Bool = {
        kill($0, 0) == 0 || errno != ESRCH
    }) throws -> LocalUploadLease? {
        // Reserving admission is stronger than sorting. A historical path can
        // block inside File Provider before any NAS request is made; it must
        // never occupy every slot available to current-session creations.
        guard !realtimeOnly || (priorityEpoch ?? 0) > 0 else { return nil }
        return try transaction {
            try requireEngine(engine)
            let owners = try statement("SELECT DISTINCT owner_pid FROM local_upload_intents WHERE state='leased' AND scope_id=?")
            bind(scopeID, at: 1, to: owners)
            var dead: [Int32] = []
            while true {
                let step = sqlite3_step(owners)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { sqlite3_finalize(owners); throw failure() }
                let pid = sqlite3_column_int(owners, 0)
                if pid <= 0 || !processIsAlive(pid) { dead.append(pid) }
            }
            sqlite3_finalize(owners)
            for pid in dead {
                let recover = try statement("UPDATE local_upload_intents SET state='retry',next_attempt=?,owner_pid=NULL,owner_token=NULL,error_detail='upload owner exited; verify NAS before retry' WHERE state='leased' AND owner_pid=? AND scope_id=?")
                defer { sqlite3_finalize(recover) }
                sqlite3_bind_double(recover, 1, now.timeIntervalSince1970); sqlite3_bind_int(recover, 2, pid)
                bind(scopeID, at: 3, to: recover); try done(recover)
            }
            // A malformed persisted record is isolated, not an eternal head
            // of line. Bound each pass so recovery cannot monopolize a worker.
            for _ in 0..<64 {
                let query = try statement("""
                    SELECT id,payload,is_live,priority_epoch,attempts
                    FROM local_upload_intents candidate
                    WHERE candidate.scope_id=? AND state IN ('queued','retry') AND next_attempt<=?
                      \(realtimeOnly ? "AND is_live=1 AND priority_epoch=\(priorityEpoch!)" : "")
                      AND NOT EXISTS (SELECT 1 FROM local_upload_parent_waits waiting
                          WHERE waiting.scope_id=candidate.scope_id AND waiting.intent_id=candidate.id
                            AND NOT EXISTS (SELECT 1 FROM local_directory_availability available
                                WHERE available.scope_id=waiting.scope_id AND available.parent_key=waiting.parent_key))
                      AND NOT EXISTS (SELECT 1 FROM local_upload_intents active
                          WHERE active.scope_id=candidate.scope_id AND active.path_key=candidate.path_key AND active.state='leased')
                    ORDER BY priority_epoch \(liveUploadSelections >= 32 ? "ASC" : "DESC"),
                        is_live \(liveUploadSelections >= 32 ? "ASC" : "DESC"),next_attempt,created_at,id LIMIT 1
                    """)
                defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query)
                sqlite3_bind_double(query, 2, now.timeIntervalSince1970)
                let step = sqlite3_step(query)
                if step == SQLITE_DONE { return nil }
                guard step == SQLITE_ROW, let id = string(query, 0), let payload = string(query, 1) else { throw failure() }
                guard let intent = try? JSONDecoder().decode(LocalUploadIntent.self, from: Data(payload.utf8)),
                      intent.id == id, valid(intent) else {
                    let block = try statement("UPDATE local_upload_intents SET state='blocked',error_detail='invalid captured intent metadata; retained for review',updated_at=? WHERE id=?")
                    defer { sqlite3_finalize(block) }; sqlite3_bind_double(block, 1, now.timeIntervalSince1970)
                    bind(id, at: 2, to: block); try done(block)
                    continue
                }
                let token = UUID().uuidString
                let update = try statement("UPDATE local_upload_intents SET state='leased',owner_pid=?,owner_token=?,attempts=attempts+1,updated_at=? WHERE id=?")
                defer { sqlite3_finalize(update) }; sqlite3_bind_int(update, 1, ownerPID)
                bind(token, at: 2, to: update); sqlite3_bind_double(update, 3, now.timeIntervalSince1970)
                bind(intent.id, at: 4, to: update); try done(update)
                // Count general-lane admissions, including retries from prior
                // sessions. Counting only this session's live files lets an old
                // high-priority retry batch starve the entire older backlog
                // forever after restart. The reserved realtime lane must not
                // consume/reset the general lane's fairness budget.
                if !realtimeOnly {
                    liveUploadSelections = liveUploadSelections >= 32 ? 0 : liveUploadSelections + 1
                }
                return LocalUploadLease(intent: intent, token: token,
                    attemptCount: Int(sqlite3_column_int64(query, 4)) + 1)
            }
            return nil
        }
    }

    public func deferUpload(_ lease: LocalUploadLease, detail: String, retryAt: Date?, now: Date = Date(), dependencyPath: String? = nil, dependencyRevision: Int64? = nil, sourceUnavailable: Bool = false, changedSourceRoot: String? = nil) throws {
        guard lease.intent.scopeID == scopeID else { throw LocalUploadJournalError.staleLease }
        try transaction {
        let query = try statement("UPDATE local_upload_intents SET state=?,next_attempt=?,error_detail=?,updated_at=?,owner_pid=NULL,owner_token=NULL WHERE id=? AND state='leased' AND owner_token=?")
        defer { sqlite3_finalize(query) }
        bind(changedSourceRoot != nil ? "superseded" : sourceUnavailable ? "sourceMissing" : retryAt == nil ? "blocked" : "retry", at: 1, to: query)
        sqlite3_bind_double(query, 2, (retryAt ?? .distantFuture).timeIntervalSince1970)
        bind(String(detail.prefix(1000)), at: 3, to: query); sqlite3_bind_double(query, 4, now.timeIntervalSince1970)
        bind(lease.intent.id, at: 5, to: query); bind(lease.token, at: 6, to: query); try done(query)
        guard sqlite3_changes(db) == 1 else { throw LocalUploadJournalError.staleLease }
        let clear = try statement("DELETE FROM local_upload_parent_waits WHERE intent_id=?")
        defer { sqlite3_finalize(clear) }; bind(lease.intent.id, at: 1, to: clear); try done(clear)
        if let rootKey = changedSourceRoot {
            guard !rootKey.isEmpty else { throw LocalUploadJournalError.invalidIntent }
            // Retire only this stale attempt and durably schedule the current
            // source in the same transaction. No lost wakeup after a crash;
            // neither the old capture nor any remote content is removed.
            let observe = try statement("""
                INSERT INTO local_file_observations(scope_id,root_key,path_key,relative_path,event_id,flags,ready_at)
                VALUES(?,?,?,?,0,0,?)
                ON CONFLICT(scope_id,root_key,path_key) DO UPDATE SET
                    revision=local_file_observations.revision+1,state='ready',
                    ready_at=MIN(local_file_observations.ready_at,excluded.ready_at),error_detail=NULL
                """)
            defer { sqlite3_finalize(observe) }
            bind(scopeID, at: 1, to: observe); bind(rootKey, at: 2, to: observe)
            bind(lease.intent.relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 3, to: observe)
            bind(lease.intent.relativePath, at: 4, to: observe)
            sqlite3_bind_double(observe, 5, now.timeIntervalSince1970); try done(observe)
        }
        if let dependencyPath, retryAt != nil {
            let wait = try statement("INSERT INTO local_upload_parent_waits(intent_id,scope_id,parent_key) VALUES(?,?,?)")
            defer { sqlite3_finalize(wait) }; bind(lease.intent.id, at: 1, to: wait); bind(scopeID, at: 2, to: wait)
            bind(dependencyPath.precomposedStringWithCanonicalMapping.lowercased(), at: 3, to: wait); try done(wait)
            if let dependencyRevision, try parentAvailabilityRevision(relativePath: dependencyPath) > dependencyRevision {
                let ready = try statement("UPDATE local_upload_intents SET next_attempt=MIN(next_attempt,?) WHERE id=? AND state='retry'")
                defer { sqlite3_finalize(ready) }; sqlite3_bind_double(ready, 1, now.timeIntervalSince1970)
                bind(lease.intent.id, at: 2, to: ready); try done(ready)
            }
        }
        }
    }

    /// Read a bounded page of one particular retry reason. No receipt,
    /// capture or state is changed by discovery.
    public func deferredUploads(detail: String, limit: Int = 1024) throws -> [LocalUploadIntent] {
        guard !detail.isEmpty, limit > 0 else { return [] }
        let query = try statement("SELECT payload FROM local_upload_intents WHERE scope_id=? AND state='retry' AND error_detail=? ORDER BY updated_at,id LIMIT ?")
        defer { sqlite3_finalize(query) }
        bind(scopeID, at: 1, to: query); bind(detail, at: 2, to: query); sqlite3_bind_int(query, 3, Int32(min(limit, 1024)))
        var result: [LocalUploadIntent] = []
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw failure() }
            if let raw = string(query, 0), let intent = try? JSONDecoder().decode(LocalUploadIntent.self, from: Data(raw.utf8)), valid(intent) {
                result.append(intent)
            }
        }
    }

    /// Advance only an unchanged retry of the specified reason; the regular
    /// executor still rechecks source, receipt, parent and NAS content.
    public func wakeDeferredUpload(_ intent: LocalUploadIntent, detail: String, now: Date = Date()) throws {
        guard valid(intent), !detail.isEmpty else { throw LocalUploadJournalError.invalidIntent }
        try transaction {
            let selected = try statement("SELECT payload FROM local_upload_intents WHERE scope_id=? AND id=? AND state='retry' AND error_detail=?")
            defer { sqlite3_finalize(selected) }
            bind(scopeID, at: 1, to: selected); bind(intent.id, at: 2, to: selected); bind(detail, at: 3, to: selected)
            let step = sqlite3_step(selected)
            if step == SQLITE_DONE { return }
            guard step == SQLITE_ROW, let raw = string(selected, 0),
                  try JSONDecoder().decode(LocalUploadIntent.self, from: Data(raw.utf8)) == intent else {
                throw LocalUploadJournalError.inconsistentGeneration
            }
            let query = try statement("UPDATE local_upload_intents SET next_attempt=MIN(next_attempt,?) WHERE scope_id=? AND id=? AND state='retry' AND error_detail=?")
            defer { sqlite3_finalize(query) }
            sqlite3_bind_double(query, 1, now.timeIntervalSince1970); bind(scopeID, at: 2, to: query)
            bind(intent.id, at: 3, to: query); bind(detail, at: 4, to: query); try done(query)
        }
    }

    /// A missing local source withdraws only unstarted uploads. It is NOT
    /// authority to delete remote data. Captures and remote receipts survive;
    /// an observation at a new/restored path can admit its current generation.
    public func suspendUploadsBelowMissingPath(_ relativePath: String) throws {
        guard !relativePath.isEmpty else { return }
        let key = relativePath.precomposedStringWithCanonicalMapping.lowercased()
        try transaction {
            for table in ["local_upload_intents", "local_directory_jobs"] {
                // Keep equality and descendant range separate. The OR form
                // made SQLite scan every row in this scope for every missing
                // file, starving discovery and upload confirmations.
                for descendants in [false, true] {
                    let pathPredicate = descendants ? "path_key>=? AND path_key<?" : "path_key=?"
                    let query = try statement("""
                        UPDATE \(table) SET state='sourceMissing',error_detail='本地原路径已删除或移动；停止旧路径上传，快照保留'
                        WHERE scope_id=? AND \(pathPredicate)
                          AND state IN ('queued','retry','retained')
                        """)
                    defer { sqlite3_finalize(query) }
                    bind(scopeID, at: 1, to: query)
                    bind(descendants ? key + "/" : key, at: 2, to: query)
                    if descendants { bind(key + "0", at: 3, to: query) }
                    try done(query)
                }
            }
        }
    }

    public func confirmRemoteCommit(_ lease: LocalUploadLease, remoteID: String, remoteVersion: String,
                                    confirmedMD5: String, now: Date = Date()) throws {
        guard lease.intent.scopeID == scopeID else { throw LocalUploadJournalError.staleLease }
        guard !remoteID.isEmpty, !remoteVersion.isEmpty, confirmedMD5 == lease.intent.expectedMD5 else {
            throw LocalUploadJournalError.unverifiedCommit
        }
        let query = try statement("UPDATE local_upload_intents SET state='remoteCommitted',remote_id=?,remote_version=?,confirmed_md5=?,updated_at=?,error_detail=NULL,owner_pid=NULL,owner_token=NULL WHERE id=? AND state='leased' AND owner_token=?")
        defer { sqlite3_finalize(query) }; bind(remoteID, at: 1, to: query); bind(remoteVersion, at: 2, to: query)
        bind(confirmedMD5, at: 3, to: query); sqlite3_bind_double(query, 4, now.timeIntervalSince1970)
        bind(lease.intent.id, at: 5, to: query); bind(lease.token, at: 6, to: query); try done(query)
        guard sqlite3_changes(db) == 1 else { throw LocalUploadJournalError.staleLease }
    }

    /// The caller must independently validate snapshot bytes and parent/root
    /// identity. Once persisted, changing any request field is a conflict.
    public func bindNASServiceUpload(_ lease: LocalUploadLease, binding: NASServiceUploadBinding) throws -> NASServiceUploadBinding {
        let intent = lease.intent
        let ids = [binding.scope, binding.client, binding.operation, binding.parent, binding.sourceIdentity, binding.generation]
        let generationID = SHA256.hash(data: Data(intent.sourceGeneration.utf8)).map { String(format: "%02x", $0) }.joined()
        guard valid(intent), binding.scope == scopeID, binding.operation == "local-engine:" + intent.id,
              ids.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 && !$0.contains("\0") }),
              binding.name == (intent.relativePath as NSString).lastPathComponent,
              binding.name.utf8.count <= 255, binding.generation == generationID, binding.contentSHA256.utf8.count == 64,
              binding.contentSHA256.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw LocalUploadJournalError.invalidIntent
        }
        return try transaction {
            let owner = try statement("SELECT payload FROM local_upload_intents WHERE scope_id=? AND id=? AND state='leased' AND owner_token=?")
            defer { sqlite3_finalize(owner) }; bind(scopeID, at: 1, to: owner); bind(intent.id, at: 2, to: owner); bind(lease.token, at: 3, to: owner)
            let ownerStep = sqlite3_step(owner)
            if ownerStep == SQLITE_DONE { throw LocalUploadJournalError.staleLease }
            guard ownerStep == SQLITE_ROW else { throw failure() }
            guard let payload = string(owner, 0),
                  let current = try? JSONDecoder().decode(LocalUploadIntent.self, from: Data(payload.utf8)), current == intent else {
                throw LocalUploadJournalError.staleLease
            }
            let lookup = try statement("SELECT payload FROM nas_service_upload_bindings WHERE scope_id=? AND intent_id=?")
            defer { sqlite3_finalize(lookup) }; bind(scopeID, at: 1, to: lookup); bind(intent.id, at: 2, to: lookup)
            let step = sqlite3_step(lookup)
            if step == SQLITE_ROW {
                guard let raw = string(lookup, 0), let previous = try? JSONDecoder().decode(NASServiceUploadBinding.self, from: Data(raw.utf8)), previous == binding else {
                    throw LocalUploadJournalError.inconsistentGeneration
                }
                return previous
            }
            guard step == SQLITE_DONE else { throw failure() }
            let data = try JSONEncoder().encode(binding)
            guard let payload = String(data: data, encoding: .utf8) else { throw LocalUploadJournalError.invalidIntent }
            let insert = try statement("INSERT INTO nas_service_upload_bindings(scope_id,intent_id,client_id,operation_id,payload) VALUES(?,?,?,?,?)")
            defer { sqlite3_finalize(insert) }; bind(scopeID, at: 1, to: insert); bind(intent.id, at: 2, to: insert)
            bind(binding.client, at: 3, to: insert); bind(binding.operation, at: 4, to: insert); bind(payload, at: 5, to: insert)
            try done(insert); return binding
        }
    }

    /// A remote receipt is an observation only: it does not acknowledge a
    /// File Provider callback, retire the snapshot or complete the intent.
    public func recordNASServiceObservation(_ lease: LocalUploadLease, binding: NASServiceUploadBinding,
                                            operation: String, sha256: String, byteCount: Int64, now: Date = Date()) throws {
        guard operation == binding.operation, sha256 == binding.contentSHA256,
              byteCount == lease.intent.byteCount, byteCount >= 0 else { throw LocalUploadJournalError.unverifiedCommit }
        try transaction {
            let owner = try statement("SELECT i.payload,b.payload FROM local_upload_intents i JOIN nas_service_upload_bindings b ON b.scope_id=i.scope_id AND b.intent_id=i.id WHERE i.scope_id=? AND i.id=? AND i.state='leased' AND i.owner_token=?")
            defer { sqlite3_finalize(owner) }; bind(scopeID, at:1,to:owner); bind(lease.intent.id,at:2,to:owner); bind(lease.token,at:3,to:owner)
            let step=sqlite3_step(owner); if step == SQLITE_DONE { throw LocalUploadJournalError.staleLease }
            guard step == SQLITE_ROW else { throw failure() }
            guard let rawIntent=string(owner,0),let rawBinding=string(owner,1),
                  (try? JSONDecoder().decode(LocalUploadIntent.self,from:Data(rawIntent.utf8))) == lease.intent,
                  (try? JSONDecoder().decode(NASServiceUploadBinding.self,from:Data(rawBinding.utf8))) == binding else {
                throw LocalUploadJournalError.inconsistentGeneration
            }
            let existing=try statement("SELECT operation_id,sha256,byte_count FROM nas_service_upload_observations WHERE scope_id=? AND intent_id=?")
            defer { sqlite3_finalize(existing) }; bind(scopeID,at:1,to:existing); bind(lease.intent.id,at:2,to:existing)
            let old=sqlite3_step(existing)
            if old == SQLITE_ROW {
                guard string(existing,0)==operation,string(existing,1)==sha256,sqlite3_column_int64(existing,2)==byteCount else { throw LocalUploadJournalError.inconsistentGeneration }
                return
            }
            guard old == SQLITE_DONE else { throw failure() }
            let insert=try statement("INSERT INTO nas_service_upload_observations VALUES(?,?,?,?,?,?)")
            defer { sqlite3_finalize(insert) }; bind(scopeID,at:1,to:insert);bind(lease.intent.id,at:2,to:insert)
            bind(operation,at:3,to:insert);bind(sha256,at:4,to:insert);sqlite3_bind_int64(insert,5,byteCount);sqlite3_bind_double(insert,6,now.timeIntervalSince1970);try done(insert)
        }
    }

    /// Release the lease only after a matching remote observation was saved.
    /// This state deliberately remains ineligible for capture retirement.
    public func awaitNativeReceipt(_ lease:LocalUploadLease,receiptOperation:String,sha256:String,byteCount:Int64,now:Date=Date()) throws {
        try transaction {
            try requireEngine(.nasService)
            let query=try statement("""
                UPDATE local_upload_intents SET state='awaitingNativeReceipt',updated_at=?,owner_pid=NULL,owner_token=NULL,
                    error_detail='NAS 已确认，等待 Finder 系统确认'
                WHERE scope_id=? AND id=? AND state='leased' AND owner_token=? AND EXISTS (
                    SELECT 1 FROM nas_service_upload_observations o WHERE o.scope_id=local_upload_intents.scope_id
                    AND o.intent_id=local_upload_intents.id AND o.operation_id=? AND o.sha256=? AND o.byte_count=?)
                """)
            defer{sqlite3_finalize(query)};sqlite3_bind_double(query,1,now.timeIntervalSince1970)
            bind(scopeID,at:2,to:query);bind(lease.intent.id,at:3,to:query);bind(lease.token,at:4,to:query)
            bind(receiptOperation,at:5,to:query);bind(sha256,at:6,to:query);sqlite3_bind_int64(query,7,byteCount)
            try done(query);guard sqlite3_changes(db)==1 else {throw LocalUploadJournalError.unverifiedCommit}
        }
    }

    public func nativeReceiptCandidate(relativePath:String,sourceGeneration:String,parentID:String) throws -> NASServiceNativeReceiptCandidate? {
        try requireEngine(.nasService)
        let id=LocalUploadIntent.identifier(scopeID:scopeID,relativePath:relativePath,sourceGeneration:sourceGeneration)
        let query=try statement("""
            SELECT i.payload,b.payload,o.operation_id,o.sha256,o.byte_count
            FROM local_upload_intents i
            JOIN nas_service_upload_bindings b ON b.scope_id=i.scope_id AND b.intent_id=i.id
            JOIN nas_service_upload_observations o ON o.scope_id=i.scope_id AND o.intent_id=i.id
            WHERE i.scope_id=? AND i.id=? AND i.state='awaitingNativeReceipt'
            """)
        defer{sqlite3_finalize(query)};bind(scopeID,at:1,to:query);bind(id,at:2,to:query)
        let step=sqlite3_step(query);if step==SQLITE_DONE{return nil};guard step==SQLITE_ROW else{throw failure()}
        guard let rawIntent=string(query,0),let rawBinding=string(query,1),
              let intent=try? JSONDecoder().decode(LocalUploadIntent.self,from:Data(rawIntent.utf8)),
              let binding=try? JSONDecoder().decode(NASServiceUploadBinding.self,from:Data(rawBinding.utf8)),
              valid(intent),intent.id==id,intent.relativePath==relativePath,intent.sourceGeneration==sourceGeneration,
              binding.scope==scopeID,binding.parent==parentID,binding.name==(relativePath as NSString).lastPathComponent,
              binding.operation=="local-engine:"+id,string(query,2)==binding.operation,
              string(query,3)==binding.contentSHA256,sqlite3_column_int64(query,4)==intent.byteCount else {
            throw LocalUploadJournalError.unverifiedCommit
        }
        return NASServiceNativeReceiptCandidate(intent:intent,binding:binding)
    }

    /// Persist equality evidence without treating it as ownership or Finder
    /// acknowledgement. Both directories and all captured bytes are retained.
    public func awaitLegacyNativeIdentity(_ lease:LocalUploadLease,candidate:LegacyParentObservationCandidate,
                                          operation:String,sha256:String,byteCount:Int64,now:Date=Date()) throws {
        guard operation=="legacy-equivalence:"+lease.intent.id,sha256.utf8.count==64,
              sha256.allSatisfy({"0123456789abcdef".contains($0)}),byteCount==lease.intent.byteCount else {throw LocalUploadJournalError.unverifiedCommit}
        guard let again=try legacyParentObservationCandidate(lease,rootIdentity:candidate.rootIdentity),
              again.currentPath==candidate.currentPath,again.localIdentity==candidate.localIdentity,
              again.historicalRemote.id==candidate.historicalRemote.id,
              again.historicalRemote.relativePath==candidate.historicalRemote.relativePath else {throw LocalUploadJournalError.staleLease}
        try transaction {
            try requireEngine(.nasService)
            let insert=try statement("""
                INSERT INTO legacy_equivalence_observations VALUES(?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(scope_id,intent_id) DO NOTHING
                """)
            defer{sqlite3_finalize(insert)};bind(scopeID,at:1,to:insert);bind(lease.intent.id,at:2,to:insert)
            bind(candidate.rootIdentity,at:3,to:insert);bind(candidate.localIdentity,at:4,to:insert);bind(candidate.currentPath,at:5,to:insert)
            bind(candidate.historicalRemote.id,at:6,to:insert);bind(candidate.historicalRemote.relativePath,at:7,to:insert)
            bind(lease.intent.sourceGeneration,at:8,to:insert);bind(sha256,at:9,to:insert);sqlite3_bind_int64(insert,10,byteCount);sqlite3_bind_double(insert,11,now.timeIntervalSince1970);try done(insert)
            let existing=try statement("SELECT root_identity,local_parent_identity,current_parent,historical_parent_id,historical_parent_path,source_generation,sha256,byte_count FROM legacy_equivalence_observations WHERE scope_id=? AND intent_id=?")
            defer{sqlite3_finalize(existing)};bind(scopeID,at:1,to:existing);bind(lease.intent.id,at:2,to:existing)
            guard sqlite3_step(existing)==SQLITE_ROW,string(existing,0)==candidate.rootIdentity,string(existing,1)==candidate.localIdentity,
                  string(existing,2)==candidate.currentPath,string(existing,3)==candidate.historicalRemote.id,
                  string(existing,4)==candidate.historicalRemote.relativePath,string(existing,5)==lease.intent.sourceGeneration,
                  string(existing,6)==sha256,sqlite3_column_int64(existing,7)==byteCount else{throw LocalUploadJournalError.inconsistentGeneration}
            let update=try statement("UPDATE local_upload_intents SET state='awaitingLegacyNativeIdentity',updated_at=?,owner_pid=NULL,owner_token=NULL,error_detail='NAS 内容一致，等待 Finder 目录身份确认' WHERE scope_id=? AND id=? AND state='leased' AND owner_token=?")
            defer{sqlite3_finalize(update)};sqlite3_bind_double(update,1,now.timeIntervalSince1970);bind(scopeID,at:2,to:update)
            bind(lease.intent.id,at:3,to:update);bind(lease.token,at:4,to:update);try done(update)
            guard sqlite3_changes(db)==1 else{throw LocalUploadJournalError.staleLease}
        }
    }

    public func state(of id: String) throws -> String? {
        let query = try statement("SELECT state FROM local_upload_intents WHERE id=? AND scope_id=?")
        defer { sqlite3_finalize(query) }; bind(id, at: 1, to: query); bind(scopeID, at: 2, to: query)
        let step = sqlite3_step(query)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw failure() }
        return string(query, 0)
    }

    public func legacyParentObservationCandidate(_ lease:LocalUploadLease,rootIdentity:String) throws -> LegacyParentObservationCandidate? {
        let intent=lease.intent
        guard valid(intent),!rootIdentity.isEmpty else {throw LocalUploadJournalError.invalidIntent}
        let parent=(intent.relativePath as NSString).deletingLastPathComponent
        guard !parent.isEmpty else{return nil}
        return try transaction {
            let owner=try statement("SELECT payload FROM local_upload_intents WHERE scope_id=? AND id=? AND state='leased' AND owner_token=?")
            defer{sqlite3_finalize(owner)};bind(scopeID,at:1,to:owner);bind(intent.id,at:2,to:owner);bind(lease.token,at:3,to:owner)
            let step=sqlite3_step(owner);if step==SQLITE_DONE{throw LocalUploadJournalError.staleLease};guard step==SQLITE_ROW else{throw failure()}
            guard let raw=string(owner,0),let owned=try? JSONDecoder().decode(LocalUploadIntent.self,from:Data(raw.utf8)),owned==intent else {throw LocalUploadJournalError.staleLease}
            let job=try statement("SELECT payload FROM local_directory_jobs WHERE scope_id=? AND root_key=? AND path_key=? AND state='blocked' LIMIT 2")
            defer{sqlite3_finalize(job)};bind(scopeID,at:1,to:job);bind(rootIdentity,at:2,to:job);bind(parent.precomposedStringWithCanonicalMapping.lowercased(),at:3,to:job)
            let first=sqlite3_step(job);if first==SQLITE_DONE{return nil};guard first==SQLITE_ROW,let jobRaw=string(job,0),
                let directory=try? JSONDecoder().decode(LocalDirectoryIntent.self,from:Data(jobRaw.utf8)),directory.scopeID==scopeID,
                directory.rootKey==rootIdentity,directory.relativePath.precomposedStringWithCanonicalMapping==parent.precomposedStringWithCanonicalMapping,
                !directory.localIdentity.isEmpty else{return nil}
            guard sqlite3_step(job)==SQLITE_DONE else{return nil}
            let receipt=try statement("SELECT remote_payload FROM local_directory_creations WHERE scope_id=? AND root_key=? AND local_identity=? AND state='created' LIMIT 2")
            defer{sqlite3_finalize(receipt)};bind(scopeID,at:1,to:receipt);bind(rootIdentity,at:2,to:receipt);bind(directory.localIdentity,at:3,to:receipt)
            let row=sqlite3_step(receipt);if row==SQLITE_DONE{return nil};guard row==SQLITE_ROW,let receiptRaw=string(receipt,0),
                let remote=try? JSONDecoder().decode(RemoteDriveItem.self,from:Data(receiptRaw.utf8)),remote.isFolder,!remote.isDeleted,
                !remote.id.isEmpty,!remote.relativePath.isEmpty,remote.relativePath != parent else{return nil}
            guard sqlite3_step(receipt)==SQLITE_DONE else{return nil}
            return LegacyParentObservationCandidate(rootIdentity:rootIdentity,currentPath:parent,localIdentity:directory.localIdentity,historicalRemote:remote)
        }
    }

    /// APFS cloning itself generates source-file events. Reusing ownership of
    /// this exact generation must precede cloning/hashing, not follow it.
    public func legacyConfirmedFileVersion(for expected: RemoteDriveItem) throws -> LegacyConfirmedFileVersion? {
        guard !expected.isFolder, !expected.isRoot, !expected.isDeleted,
              let eTag = expected.eTag, let cTag = expected.cTag, eTag == cTag, let md5 = expected.contentFingerprint else { return nil }
        let query = try statement("SELECT payload,remote_id,remote_version,confirmed_md5 FROM local_upload_intents WHERE scope_id=? AND state='remoteCommitted' AND remote_id=? AND remote_version=? AND confirmed_md5=? ORDER BY updated_at DESC")
        defer { sqlite3_finalize(query) }
        bind(scopeID, at: 1, to: query); bind(expected.id, at: 2, to: query); bind(eTag, at: 3, to: query); bind(md5, at: 4, to: query)
        while true {
            let step = sqlite3_step(query); if step == SQLITE_DONE { return nil }
            guard step == SQLITE_ROW, let raw = string(query, 0),
                  let intent = try? JSONDecoder().decode(LocalUploadIntent.self, from: Data(raw.utf8)) else { throw failure() }
            guard valid(intent), intent.relativePath == expected.relativePath, intent.byteCount == expected.size,
                  intent.expectedMD5 == md5, string(query, 1) == expected.id, string(query, 2) == eTag, string(query, 3) == md5 else { continue }
            struct Evidence: Encodable { let intent: LocalUploadIntent; let nativeID, eTag, cTag, md5: String; let size: Int64 }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(Evidence(intent: intent, nativeID: expected.id, eTag: eTag, cTag: cTag, md5: md5, size: expected.size))
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return .init(intent: intent, nativeID: expected.id, eTag: eTag, cTag: cTag, md5: md5, receiptDigest: digest, size: expected.size)
        }
    }

    public func capturedIntent(relativePath: String, sourceGeneration: String) throws -> LocalUploadIntent? {
        let id = LocalUploadIntent.identifier(scopeID: scopeID, relativePath: relativePath, sourceGeneration: sourceGeneration)
        let query = try statement("SELECT payload FROM local_upload_intents WHERE scope_id=? AND id=?")
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(id, at: 2, to: query)
        let step = sqlite3_step(query)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW, let payload = string(query, 0),
              let intent = try? JSONDecoder().decode(LocalUploadIntent.self, from: Data(payload.utf8)), valid(intent),
              intent.relativePath == relativePath, intent.sourceGeneration == sourceGeneration else {
            throw LocalUploadJournalError.invalidIntent
        }
        return intent
    }

    public func retainNativePayload(_ receipt: NativeFilePayloadReceipt, now: Date = Date()) throws -> NativeFilePayloadReceipt {
        guard receipt.scopeID == scopeID, !receipt.requestID.isEmpty, receipt.requestID.utf8.count <= 4096,
              !receipt.relativePath.isEmpty, !receipt.rootIdentity.isEmpty, !receipt.localIdentity.isEmpty,
              valid(receipt.body) else { throw LocalUploadJournalError.invalidIntent }
        return try transaction {
            if let existing = try nativePayload(id: receipt.id) {
                guard existing.requestID == receipt.requestID, existing.body.expectedMD5 == receipt.body.expectedMD5,
                      existing.relativePath == receipt.relativePath, existing.rootIdentity == receipt.rootIdentity,
                      existing.localIdentity == receipt.localIdentity else { throw LocalUploadJournalError.inconsistentGeneration }
                return existing
            }
            let query = try statement("INSERT INTO native_file_payloads(id,scope_id,request_id,path_key,payload,state,updated_at) VALUES(?,?,?,?,?,'protected',?)")
            defer { sqlite3_finalize(query) }
            bind(receipt.id, at: 1, to: query); bind(scopeID, at: 2, to: query)
            bind(receipt.requestID, at: 3, to: query)
            bind(receipt.relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 4, to: query)
            bind(String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self), at: 5, to: query)
            sqlite3_bind_double(query, 6, now.timeIntervalSince1970); try done(query)
            return receipt
        }
    }

    public func nativePayload(id: String) throws -> NativeFilePayloadReceipt? {
        let query = try statement("SELECT payload FROM native_file_payloads WHERE scope_id=? AND id=?")
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(id, at: 2, to: query)
        let step = sqlite3_step(query)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW, let payload = string(query, 0),
              let receipt = try? JSONDecoder().decode(NativeFilePayloadReceipt.self, from: Data(payload.utf8)),
              receipt.id == id, receipt.scopeID == scopeID, valid(receipt.body) else { throw LocalUploadJournalError.invalidIntent }
        return receipt
    }

    public func nativePayloadResponseState(id: String) throws -> String? {
        let query = try statement("SELECT state FROM native_file_payloads WHERE scope_id=? AND id=?")
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(id, at: 2, to: query)
        let step = sqlite3_step(query)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw failure() }
        return string(query, 0)
    }

    /// responseReady/contentsDeferred describe our return value, never proof
    /// that fileproviderd has already applied it or that eviction is safe.
    public func recordNativeResponse(payloadID: String, latestIntentID: String, confirmedMD5: String,
                                     contentsDeferred: Bool, now: Date = Date()) throws {
        guard !latestIntentID.isEmpty, !confirmedMD5.isEmpty else { throw LocalUploadJournalError.invalidIntent }
        let query = try statement("UPDATE native_file_payloads SET state=?,latest_intent_id=?,confirmed_md5=?,updated_at=? WHERE scope_id=? AND id=?")
        defer { sqlite3_finalize(query) }
        bind(contentsDeferred ? "contentsDeferred" : "responseReady", at: 1, to: query)
        bind(latestIntentID, at: 2, to: query); bind(confirmedMD5, at: 3, to: query)
        sqlite3_bind_double(query, 4, now.timeIntervalSince1970); bind(scopeID, at: 5, to: query); bind(payloadID, at: 6, to: query)
        try done(query); guard sqlite3_changes(db) == 1 else { throw LocalUploadJournalError.staleLease }
    }

    public func recordNativeResponseFailure(payloadID: String, now: Date = Date()) throws {
        let query = try statement("UPDATE native_file_payloads SET state='responseRetry',updated_at=? WHERE scope_id=? AND id=?")
        defer { sqlite3_finalize(query) }; sqlite3_bind_double(query, 1, now.timeIntervalSince1970)
        bind(scopeID, at: 2, to: query); bind(payloadID, at: 3, to: query); try done(query)
        guard sqlite3_changes(db) == 1 else { throw LocalUploadJournalError.staleLease }
    }

    /// Persist the complete delivered batch before its cursor. A later batch
    /// can arrive first at this actor; older events cannot resurrect handled
    /// work or overwrite a newer observation. Root identity scopes history.
    public func recordFileEvents(_ events: [LocalFileEvent], rootKey: String,
                                 through eventID: UInt64, requiresRescan: Bool = false,
                                 now: Date = Date()) throws {
        guard !rootKey.isEmpty, rootKey.utf8.count <= 512, !rootKey.contains("\0"),
              eventID <= UInt64(Int64.max), events.count <= 100_000,
              events.allSatisfy({ event in
                  let parts = event.relativePath.split(separator: "/", omittingEmptySubsequences: false)
                  return event.eventID <= eventID && event.priorityEventID <= event.eventID && event.relativePath.utf8.count <= 4096 &&
                      (event.relativePath.isEmpty || parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") })
              }) else { throw LocalUploadJournalError.invalidIntent }
        try transaction {
            let insert = try statement("""
                INSERT INTO local_file_observations(scope_id,root_key,path_key,relative_path,event_id,flags,ready_at,is_live,priority_event_id)
                VALUES(?,?,?,?,?,?,?,?,?)
                ON CONFLICT(scope_id,root_key,path_key) DO UPDATE SET
                    relative_path=excluded.relative_path,event_id=excluded.event_id,
                    flags=CASE WHEN local_file_observations.state='ready' THEN local_file_observations.flags | excluded.flags ELSE excluded.flags END,
                    is_live=CASE WHEN local_file_observations.state='ready' THEN MAX(local_file_observations.is_live,excluded.is_live) ELSE excluded.is_live END,
                    priority_event_id=CASE WHEN local_file_observations.state='ready' THEN MAX(local_file_observations.priority_event_id,excluded.priority_event_id) ELSE excluded.priority_event_id END,
                    revision=local_file_observations.revision+1,state='ready',
                    ready_at=excluded.ready_at,error_detail=NULL
                WHERE excluded.event_id>local_file_observations.event_id
                """)
            defer { sqlite3_finalize(insert) }
            for event in events {
                sqlite3_reset(insert); sqlite3_clear_bindings(insert)
                bind(scopeID, at: 1, to: insert); bind(rootKey, at: 2, to: insert)
                bind(event.relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 3, to: insert)
                bind(event.relativePath, at: 4, to: insert)
                sqlite3_bind_int64(insert, 5, Int64(event.eventID))
                sqlite3_bind_int64(insert, 6, Int64(event.flags))
                // Short quiescence avoids capturing intermediate editor saves;
                // this is a retry time, never evidence that the source is stable.
                sqlite3_bind_double(insert, 7, now.timeIntervalSince1970)
                sqlite3_bind_int(insert, 8, event.isLive ? 1 : 0)
                sqlite3_bind_int64(insert, 9, Int64(event.priorityEventID))
                try done(insert)
            }
            if requiresRescan {
                // History loss itself creates durable traversal work even if
                // there is no root event, or its ID predates a handled root.
                let rescan = try statement("""
                    INSERT INTO local_file_observations(scope_id,root_key,path_key,relative_path,event_id,flags,ready_at)
                    VALUES(?,?,'','',?,131072,?)
                    ON CONFLICT(scope_id,root_key,path_key) DO UPDATE SET
                        event_id=MAX(local_file_observations.event_id,excluded.event_id),
                        revision=local_file_observations.revision+1,state='ready',
                        ready_at=excluded.ready_at,error_detail='event history requires metadata traversal'
                    """)
                defer { sqlite3_finalize(rescan) }; bind(scopeID, at: 1, to: rescan); bind(rootKey, at: 2, to: rescan)
                sqlite3_bind_int64(rescan, 3, Int64(eventID)); sqlite3_bind_double(rescan, 4, now.timeIntervalSince1970)
                try done(rescan)
            }
            let checkpoint = try statement("""
                INSERT INTO local_file_checkpoints(scope_id,root_key,event_id,needs_rescan) VALUES(?,?,?,?)
                ON CONFLICT(scope_id,root_key) DO UPDATE SET
                    event_id=MAX(local_file_checkpoints.event_id,excluded.event_id),
                    needs_rescan=MAX(local_file_checkpoints.needs_rescan,excluded.needs_rescan)
                """)
            defer { sqlite3_finalize(checkpoint) }
            bind(scopeID, at: 1, to: checkpoint); bind(rootKey, at: 2, to: checkpoint)
            sqlite3_bind_int64(checkpoint, 3, Int64(eventID)); sqlite3_bind_int(checkpoint, 4, requiresRescan ? 1 : 0)
            try done(checkpoint)
        }
    }

    public func fileEventCheckpoint(rootKey: String) throws -> LocalFileEventCheckpoint? {
        let query = try statement("SELECT event_id,needs_rescan FROM local_file_checkpoints WHERE scope_id=? AND root_key=?")
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        let step = sqlite3_step(query)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw failure() }
        return LocalFileEventCheckpoint(eventID: UInt64(sqlite3_column_int64(query, 0)), needsRescan: sqlite3_column_int(query, 1) != 0)
    }

    public func nextFileObservation(rootKey: String, now: Date = Date()) throws -> LocalFileObservation? {
        try chooseFileObservation(rootKey: rootKey, now: now, realtimeOnly: false, backfillOnly: false)
    }

    private func chooseFileObservation(rootKey: String, now: Date, realtimeOnly: Bool, backfillOnly: Bool, afterEventID: UInt64? = nil) throws -> LocalFileObservation? {
        let reserved = realtimeOnly && afterEventID != nil
        let query = try statement("""
            SELECT relative_path,event_id,flags,revision,is_live,priority_event_id FROM local_file_observations candidates
                INDEXED BY \(reserved ? "local_file_observations_priority_event" : "local_file_observations_dispatch")
            WHERE scope_id=? AND root_key=? AND state='ready' AND ready_at<=?
              AND is_live IN (0,1)
              \(realtimeOnly ? "AND is_live>0 AND ((flags & 196608)!=0 OR flags=0)" : "")
              \(backfillOnly ? "AND is_live=0" : "")
              \(reserved ? "AND priority_event_id>0" : "")
              \(afterEventID.map { "AND priority_event_id>\($0)" } ?? "")
              AND NOT EXISTS (SELECT 1 FROM local_file_observation_owners held
                  WHERE held.scope_id=candidates.scope_id AND held.root_key=candidates.root_key
                    AND held.path_key=candidates.path_key)
            ORDER BY is_live DESC,ready_at,event_id DESC,path_key LIMIT 1
            """)
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        sqlite3_bind_double(query, 3, now.timeIntervalSince1970)
        let step = sqlite3_step(query)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW, let path = string(query, 0) else { throw failure() }
        return LocalFileObservation(relativePath: path, eventID: UInt64(sqlite3_column_int64(query, 1)),
            flags: UInt32(sqlite3_column_int64(query, 2)), revision: sqlite3_column_int64(query, 3), leaseToken: nil,
            isLive: sqlite3_column_int(query, 4) != 0, priorityEventID: UInt64(sqlite3_column_int64(query, 5)))
    }

    public func claimFileObservation(rootKey: String, now: Date = Date(), realtimeOnly: Bool = false,
                                     afterEventID: UInt64? = nil,
                                     processIsAlive: (Int32) -> Bool = { kill($0, 0) == 0 || errno != ESRCH }) throws -> LocalFileObservation? {
        try transaction {
            let owners = try statement("""
                SELECT held.path_key,held.owner_pid,held.owner_instance,held.revision,item.revision,item.state
                FROM local_file_observation_owners held LEFT JOIN local_file_observations item
                  ON item.scope_id=held.scope_id AND item.root_key=held.root_key AND item.path_key=held.path_key
                WHERE held.scope_id=? AND held.root_key=?
                """)
            bind(scopeID, at: 1, to: owners); bind(rootKey, at: 2, to: owners)
            var obsolete: [String] = []
            while true {
                let step = sqlite3_step(owners)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { sqlite3_finalize(owners); throw failure() }
                let pid = sqlite3_column_int(owners, 1)
                let savedInstance = string(owners, 2), currentInstance = LocalProcessIdentity.token(pid: pid)
                let replacedProcess = savedInstance != nil && currentInstance != nil && savedInstance != currentInstance
                if string(owners, 5) != "ready" || pid <= 0 || !processIsAlive(pid) || replacedProcess {
                    if let path = string(owners, 0) { obsolete.append(path) }
                }
            }
            sqlite3_finalize(owners)
            for path in obsolete {
                let clear = try statement("DELETE FROM local_file_observation_owners WHERE scope_id=? AND root_key=? AND path_key=?")
                defer { sqlite3_finalize(clear) }; bind(scopeID, at: 1, to: clear); bind(rootKey, at: 2, to: clear); bind(path, at: 3, to: clear); try done(clear)
            }
            let backfillDue = !realtimeOnly && (liveObservationSelections[rootKey] ?? 0) >= 32
            var next = try chooseFileObservation(rootKey: rootKey, now: now, realtimeOnly: realtimeOnly, backfillOnly: backfillDue, afterEventID: afterEventID)
            if next == nil && backfillDue { next = try chooseFileObservation(rootKey: rootKey, now: now, realtimeOnly: false, backfillOnly: false) }
            guard let next else { return nil }
            let token = UUID().uuidString
            let insert = try statement("INSERT OR REPLACE INTO local_file_observation_owners(scope_id,root_key,path_key,revision,owner_pid,owner_instance,token) VALUES(?,?,?,?,?,?,?)")
            defer { sqlite3_finalize(insert) }; bind(scopeID, at: 1, to: insert); bind(rootKey, at: 2, to: insert)
            bind(next.relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 3, to: insert)
            sqlite3_bind_int64(insert, 4, next.revision); sqlite3_bind_int(insert, 5, ownerPID)
            if let identity = LocalProcessIdentity.token(pid: ownerPID) { bind(identity, at: 6, to: insert) }
            else { sqlite3_bind_null(insert, 6) }
            bind(token, at: 7, to: insert); try done(insert)
            if !realtimeOnly { liveObservationSelections[rootKey] = next.isLive ? (liveObservationSelections[rootKey] ?? 0) + 1 : 0 }
            return LocalFileObservation(relativePath: next.relativePath, eventID: next.eventID, flags: next.flags, revision: next.revision, leaseToken: token, isLive: next.isLive, priorityEventID: next.priorityEventID)
        }
    }

    /// A capture/classification can finish after a newer write event. Only the
    /// revision actually inspected may be retired; newer events stay ready.
    public func finishFileObservation(_ observation: LocalFileObservation, rootKey: String,
                                      detail: String? = nil, retryAt: Date? = nil, dependencyPath: String? = nil, dependencyRevision: Int64? = nil, blocked: Bool = false) throws {
        try transaction {
        let query = try statement("""
            UPDATE local_file_observations SET state=?,ready_at=?,error_detail=?
            WHERE scope_id=? AND root_key=? AND path_key=? AND revision=? AND event_id=?
              AND (? IS NULL OR EXISTS(SELECT 1 FROM local_file_observation_owners held
                WHERE held.scope_id=local_file_observations.scope_id AND held.root_key=local_file_observations.root_key
                  AND held.path_key=local_file_observations.path_key AND held.revision=local_file_observations.revision AND held.token=?))
            """)
        defer { sqlite3_finalize(query) }
        bind(blocked ? "blocked" : retryAt == nil ? "handled" : "ready", at: 1, to: query)
        sqlite3_bind_double(query, 2, (retryAt ?? .distantFuture).timeIntervalSince1970)
        if let detail { bind(String(detail.prefix(1000)), at: 3, to: query) } else { sqlite3_bind_null(query, 3) }
        bind(scopeID, at: 4, to: query); bind(rootKey, at: 5, to: query)
        bind(observation.relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 6, to: query)
        sqlite3_bind_int64(query, 7, observation.revision); sqlite3_bind_int64(query, 8, Int64(observation.eventID))
        if let token = observation.leaseToken { bind(token, at: 9, to: query); bind(token, at: 10, to: query) }
        else { sqlite3_bind_null(query, 9); sqlite3_bind_null(query, 10) }
        try done(query)
        if sqlite3_changes(db) == 1 {
            let key = observation.relativePath.precomposedStringWithCanonicalMapping.lowercased()
            let clear = try statement("DELETE FROM local_file_parent_waits WHERE scope_id=? AND root_key=? AND path_key=?")
            defer { sqlite3_finalize(clear) }; bind(scopeID, at: 1, to: clear); bind(rootKey, at: 2, to: clear); bind(key, at: 3, to: clear); try done(clear)
            if let dependencyPath, retryAt != nil {
                let wait = try statement("INSERT INTO local_file_parent_waits(scope_id,root_key,path_key,revision,parent_key) VALUES(?,?,?,?,?)")
                defer { sqlite3_finalize(wait) }; bind(scopeID, at: 1, to: wait); bind(rootKey, at: 2, to: wait); bind(key, at: 3, to: wait)
                sqlite3_bind_int64(wait, 4, observation.revision)
                bind(dependencyPath.precomposedStringWithCanonicalMapping.lowercased(), at: 5, to: wait); try done(wait)
                if let dependencyRevision, try parentAvailabilityRevision(relativePath: dependencyPath) > dependencyRevision {
                    let ready = try statement("UPDATE local_file_observations SET ready_at=MIN(ready_at,?) WHERE scope_id=? AND root_key=? AND path_key=? AND revision=?")
                    defer { sqlite3_finalize(ready) }; sqlite3_bind_double(ready, 1, Date().timeIntervalSince1970)
                    bind(scopeID, at: 2, to: ready); bind(rootKey, at: 3, to: ready); bind(key, at: 4, to: ready)
                    sqlite3_bind_int64(ready, 5, observation.revision); try done(ready)
                }
            }
        }
        if let token = observation.leaseToken {
            let clear = try statement("DELETE FROM local_file_observation_owners WHERE scope_id=? AND root_key=? AND path_key=? AND token=?")
            defer { sqlite3_finalize(clear) }; bind(scopeID, at: 1, to: clear); bind(rootKey, at: 2, to: clear)
            bind(observation.relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 3, to: clear); bind(token, at: 4, to: clear); try done(clear)
        }
        }
    }

    /// Clear a rescan marker only after the entire persisted traversal is
    /// committed and no newer history-loss marker has advanced the cursor.
    public func finishFileEventRescan(rootKey: String, through eventID: UInt64) throws {
        guard eventID <= UInt64(Int64.max) else { throw LocalUploadJournalError.invalidIntent }
        let query = try statement("""
            UPDATE local_file_checkpoints SET needs_rescan=0 WHERE scope_id=? AND root_key=? AND event_id=?
              AND NOT EXISTS (SELECT 1 FROM local_file_observations candidate
                  WHERE candidate.scope_id=local_file_checkpoints.scope_id AND candidate.root_key=local_file_checkpoints.root_key
                    AND candidate.state IN ('ready','blocked'))
            """)
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        sqlite3_bind_int64(query, 3, Int64(eventID)); try done(query)
    }

    public func outstandingFileObservations(rootKey: String) throws -> Int {
        let query = try statement("SELECT COUNT(*) FROM local_file_observations WHERE scope_id=? AND root_key=? AND state IN ('ready','blocked')")
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        guard sqlite3_step(query) == SQLITE_ROW else { throw failure() }
        return Int(sqlite3_column_int64(query, 0))
    }

    public func blockedFileObservations(rootKey: String) throws -> Int {
        let query = try statement("SELECT COUNT(*) FROM local_file_observations WHERE scope_id=? AND root_key=? AND state='blocked'")
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        guard sqlite3_step(query) == SQLITE_ROW else { throw failure() }
        return Int(sqlite3_column_int64(query, 0))
    }

    public func nextFileObservationDate(rootKey: String, realtimeOnly: Bool = false, afterEventID: UInt64? = nil) throws -> Date? {
        let reserved = realtimeOnly && afterEventID != nil
        let query = try statement("""
            SELECT MIN(ready_at) FROM local_file_observations
                INDEXED BY \(reserved ? "local_file_observations_priority_event" : "local_file_observations_ready")
            WHERE scope_id=? AND root_key=? AND state='ready'
              \(realtimeOnly ? "AND is_live>0 AND ((flags & 196608)!=0 OR flags=0)" : "")
              \(reserved ? "AND priority_event_id>0" : "")
              \(afterEventID.map { "AND priority_event_id>\($0)" } ?? "")
              AND NOT EXISTS (SELECT 1 FROM local_file_observation_owners held
                WHERE held.scope_id=local_file_observations.scope_id AND held.root_key=local_file_observations.root_key
                  AND held.path_key=local_file_observations.path_key)
            """)
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        guard sqlite3_step(query) == SQLITE_ROW else { throw failure() }
        return sqlite3_column_type(query, 0) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(query, 0))
    }

    public func nextUploadAttemptDate(priorityEpoch: Int64? = nil, realtimeOnly: Bool = false) throws -> Date? {
        guard !realtimeOnly || (priorityEpoch ?? 0) > 0 else { return nil }
        let query = try statement("""
            SELECT MIN(next_attempt) FROM local_upload_intents candidate
            WHERE candidate.scope_id=? AND state IN ('queued','retry')
              \(realtimeOnly ? "AND is_live=1 AND priority_epoch=\(priorityEpoch!)" : "")
              AND NOT EXISTS (SELECT 1 FROM local_upload_parent_waits waiting
                  WHERE waiting.scope_id=candidate.scope_id AND waiting.intent_id=candidate.id
                    AND NOT EXISTS (SELECT 1 FROM local_directory_availability available
                        WHERE available.scope_id=waiting.scope_id AND available.parent_key=waiting.parent_key))
              AND NOT EXISTS (SELECT 1 FROM local_upload_intents active
                  WHERE active.scope_id=candidate.scope_id AND active.path_key=candidate.path_key AND active.state='leased')
            """)
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query)
        guard sqlite3_step(query) == SQLITE_ROW else { throw failure() }
        return sqlite3_column_type(query, 0) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(query, 0))
    }

    /// A volume/event-history reset invalidates cursor ordering, not files or
    /// captured uploads. Reclassify persisted candidates and backfill the root.
    public func resetFileEventHistory(rootKey: String, now: Date = Date()) throws {
        try transaction {
            let cursor = try statement("DELETE FROM local_file_checkpoints WHERE scope_id=? AND root_key=?")
            defer { sqlite3_finalize(cursor) }; bind(scopeID, at: 1, to: cursor); bind(rootKey, at: 2, to: cursor); try done(cursor)
            let reset = try statement("UPDATE local_file_observations SET event_id=0,priority_event_id=0,revision=revision+1,state='ready',ready_at=?,error_detail='event history reset; reclassify metadata' WHERE scope_id=? AND root_key=?")
            defer { sqlite3_finalize(reset) }; sqlite3_bind_double(reset, 1, now.timeIntervalSince1970)
            bind(scopeID, at: 2, to: reset); bind(rootKey, at: 3, to: reset); try done(reset)
            let directories = try statement("UPDATE local_directory_jobs SET is_realtime=0,event_id=0 WHERE scope_id=? AND root_key=?")
            defer { sqlite3_finalize(directories) }; bind(scopeID, at: 1, to: directories); bind(rootKey, at: 2, to: directories); try done(directories)
        }
    }

    /// Reserve a physical file identity before any new remote creation. A
    /// different path may be a move, a hard link, or a replayed collision;
    /// none of those facts grants permission to create a second remote item.
    /// Historical confirmed uploads seed the fence once per sync root.
    public func planFileIdentity(rootKey: String, relativePath: String, localIdentity: String) throws -> Bool {
        let rootFields = rootKey.split(separator: ";", omittingEmptySubsequences: false)
        let identityFields = localIdentity.split(separator: ";", omittingEmptySubsequences: false)
        guard rootFields.count == 3, identityFields.count == 3,
              rootFields[0].hasPrefix("dev="), identityFields[0] == rootFields[0],
              identityFields[1].hasPrefix("ino="), identityFields[2].hasPrefix("birth="),
              !relativePath.isEmpty, relativePath.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            throw LocalUploadJournalError.invalidIntent
        }
        let pathKey = relativePath.precomposedStringWithCanonicalMapping.lowercased()
        return try transaction {
            let check = try statement("SELECT 1 FROM local_file_identity_seeded WHERE scope_id=? AND root_key=?")
            bind(scopeID, at: 1, to: check); bind(rootKey, at: 2, to: check)
            let seedStatus = sqlite3_step(check); sqlite3_finalize(check)
            guard seedStatus == SQLITE_ROW || seedStatus == SQLITE_DONE else { throw failure() }
            if seedStatus == SQLITE_DONE {
                let seed = try statement("""
                    INSERT OR IGNORE INTO local_file_identity_claims(scope_id,root_key,local_identity,path_key)
                    SELECT scope_id,?,substr(json_extract(payload,'$.sourceGeneration'),1,
                        instr(json_extract(payload,'$.sourceGeneration'),';size=')-1),path_key
                    FROM local_upload_intents
                    WHERE scope_id=? AND state='remoteCommitted' AND json_valid(payload)
                      AND json_extract(payload,'$.sourceGeneration') LIKE ?
                      AND instr(json_extract(payload,'$.sourceGeneration'),';size=')>1
                    ORDER BY created_at,id
                    """)
                bind(rootKey, at: 1, to: seed); bind(scopeID, at: 2, to: seed)
                bind(String(rootFields[0]) + ";%", at: 3, to: seed)
                do { try done(seed) } catch { sqlite3_finalize(seed); throw error }
                sqlite3_finalize(seed)
                let marker = try statement("INSERT INTO local_file_identity_seeded(scope_id,root_key) VALUES(?,?)")
                bind(scopeID, at: 1, to: marker); bind(rootKey, at: 2, to: marker)
                do { try done(marker) } catch { sqlite3_finalize(marker); throw error }
                sqlite3_finalize(marker)
            }
            let insert = try statement("INSERT OR IGNORE INTO local_file_identity_claims(scope_id,root_key,local_identity,path_key) VALUES(?,?,?,?)")
            bind(scopeID, at: 1, to: insert); bind(rootKey, at: 2, to: insert)
            bind(localIdentity, at: 3, to: insert); bind(pathKey, at: 4, to: insert)
            do { try done(insert) } catch { sqlite3_finalize(insert); throw error }
            sqlite3_finalize(insert)
            let owner = try statement("SELECT path_key FROM local_file_identity_claims WHERE scope_id=? AND root_key=? AND local_identity=?")
            defer { sqlite3_finalize(owner) }
            bind(scopeID, at: 1, to: owner); bind(rootKey, at: 2, to: owner); bind(localIdentity, at: 3, to: owner)
            guard sqlite3_step(owner) == SQLITE_ROW, let saved = string(owner, 0) else { throw failure() }
            return saved == pathKey
        }
    }

    /// Update an existing claim only after the caller has confirmed the same
    /// remote item was moved and the local file still has this identity.
    /// Ambiguous paths stay blocked; no file or capture is removed.
    @discardableResult
    public func rebindFileIdentityAfterConfirmedMove(rootKey: String, from oldPath: String,
                                                     to newPath: String, localIdentity: String,
                                                     now: Date = Date()) throws -> Bool {
        func validPath(_ path: String) -> Bool {
            !path.isEmpty && path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }
        }
        guard !rootKey.isEmpty, !localIdentity.isEmpty, validPath(oldPath), validPath(newPath) else {
            throw LocalUploadJournalError.invalidIntent
        }
        let oldKey = oldPath.precomposedStringWithCanonicalMapping.lowercased()
        let newKey = newPath.precomposedStringWithCanonicalMapping.lowercased()
        guard oldKey != newKey else { return false }
        return try transaction {
            let occupied = try statement("SELECT 1 FROM local_file_identity_claims WHERE scope_id=? AND root_key=? AND path_key=? AND local_identity<>? LIMIT 1")
            bind(scopeID, at: 1, to: occupied); bind(rootKey, at: 2, to: occupied)
            bind(newKey, at: 3, to: occupied); bind(localIdentity, at: 4, to: occupied)
            let occupiedStep = sqlite3_step(occupied); sqlite3_finalize(occupied)
            guard occupiedStep == SQLITE_ROW || occupiedStep == SQLITE_DONE else { throw failure() }
            guard occupiedStep == SQLITE_DONE else { return false }
            let update = try statement("UPDATE local_file_identity_claims SET path_key=? WHERE scope_id=? AND root_key=? AND local_identity=? AND path_key=?")
            bind(newKey, at: 1, to: update); bind(scopeID, at: 2, to: update)
            bind(rootKey, at: 3, to: update); bind(localIdentity, at: 4, to: update); bind(oldKey, at: 5, to: update)
            do { try done(update) } catch { sqlite3_finalize(update); throw error }
            sqlite3_finalize(update)
            guard sqlite3_changes(db) == 1 else { return false }
            let wake = try statement("""
                UPDATE local_upload_intents SET state='retry', next_attempt=?, updated_at=?, attempts=0,
                    error_detail='已确认文件移动，等待重新核对'
                WHERE scope_id=? AND path_key=? AND state='blocked'
                  AND error_detail='同一本地文件身份已有其他路径记录；可能是移动、硬链接或重复项，已保留内容等待核对'
                  AND json_valid(payload)
                  AND substr(json_extract(payload,'$.sourceGeneration'),1,
                      instr(json_extract(payload,'$.sourceGeneration'),';size=')-1)=?
                """)
            defer { sqlite3_finalize(wake) }
            sqlite3_bind_double(wake, 1, now.timeIntervalSince1970); sqlite3_bind_double(wake, 2, now.timeIntervalSince1970)
            bind(scopeID, at: 3, to: wake); bind(newKey, at: 4, to: wake); bind(localIdentity, at: 5, to: wake)
            try done(wake)
            return true
        }
    }

    public func directoryMoveCandidates(rootKey: String, localIdentity: String,
                                        excludingPath: String) throws -> [LocalDirectoryMoveCandidate] {
        let query = try statement("""
            SELECT state,remote_payload FROM local_directory_creations
            WHERE scope_id=? AND root_key=? AND local_identity=? AND state='created' AND path_key<>?
            ORDER BY path_key LIMIT 2
            """)
        defer { sqlite3_finalize(query) }
        bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        bind(localIdentity, at: 3, to: query)
        bind(excludingPath.precomposedStringWithCanonicalMapping.lowercased(), at: 4, to: query)
        var result: [LocalDirectoryMoveCandidate] = []
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW, let state = string(query, 0) else { throw failure() }
            let remote = try string(query, 1).map { try JSONDecoder().decode(RemoteDriveItem.self, from: Data($0.utf8)) }
            result.append(LocalDirectoryMoveCandidate(receipt: LocalDirectoryCreation(state: state, remote: remote)))
        }
    }

    public func rebindDirectoryAfterConfirmedMove(rootKey: String, from oldPath: String,
                                                  to newPath: String, localIdentity: String,
                                                  remote: RemoteDriveItem) throws {
        let oldKey = oldPath.precomposedStringWithCanonicalMapping.lowercased()
        let newKey = newPath.precomposedStringWithCanonicalMapping.lowercased()
        guard !rootKey.isEmpty, !oldKey.isEmpty, !newKey.isEmpty, oldKey != newKey,
              remote.isFolder, !remote.isDeleted, remote.relativePath == newPath else {
            throw LocalUploadJournalError.invalidIntent
        }
        try transaction {
            let select = try statement("""
                SELECT path_key,local_identity,remote_payload FROM local_directory_creations
                WHERE scope_id=? AND root_key=? AND state='created'
                  AND (path_key=? OR (path_key>=? AND path_key<?))
                ORDER BY path_key
                """)
            defer { sqlite3_finalize(select) }
            bind(scopeID, at: 1, to: select); bind(rootKey, at: 2, to: select)
            bind(oldKey, at: 3, to: select); bind(oldKey + "/", at: 4, to: select)
            bind(oldKey + "0", at: 5, to: select)
            var rows: [(key: String, identity: String, remote: RemoteDriveItem)] = []
            while true {
                let step = sqlite3_step(select)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, let key = string(select, 0), let identity = string(select, 1),
                      let payload = string(select, 2) else { throw failure() }
                let item = try JSONDecoder().decode(RemoteDriveItem.self, from: Data(payload.utf8))
                guard item.relativePath == oldPath || item.relativePath.hasPrefix(oldPath + "/") else {
                    throw LocalUploadJournalError.invalidIntent
                }
                rows.append((key, identity, item))
            }
            guard rows.contains(where: { $0.key == oldKey && $0.identity == localIdentity }) else {
                throw LocalUploadJournalError.staleLease
            }
            for row in rows {
                let suffix = String(row.key.dropFirst(oldKey.count))
                let targetKey = newKey + suffix
                let occupied = try statement("SELECT local_identity FROM local_directory_creations WHERE scope_id=? AND root_key=? AND path_key=?")
                defer { sqlite3_finalize(occupied) }
                bind(scopeID, at: 1, to: occupied); bind(rootKey, at: 2, to: occupied); bind(targetKey, at: 3, to: occupied)
                while true {
                    let step = sqlite3_step(occupied)
                    if step == SQLITE_DONE { break }
                    guard step == SQLITE_ROW, let identity = string(occupied, 0), identity == row.identity else {
                        throw LocalUploadJournalError.inconsistentGeneration
                    }
                }
                let suffixPath = String(row.remote.relativePath.dropFirst(oldPath.count))
                let updated: RemoteDriveItem
                if row.key == oldKey {
                    guard row.identity == localIdentity else { throw LocalUploadJournalError.inconsistentGeneration }
                    updated = remote
                } else {
                    updated = RemoteDriveItem(id: row.remote.id, parentID: row.remote.parentID,
                        name: row.remote.name, relativePath: newPath + suffixPath,
                        isFolder: row.remote.isFolder, isRoot: row.remote.isRoot,
                        isDeleted: row.remote.isDeleted, size: row.remote.size,
                        modifiedAt: row.remote.modifiedAt, eTag: row.remote.eTag,
                        cTag: row.remote.cTag, quickXorHash: row.remote.quickXorHash,
                        availabilityPolicy: row.remote.availabilityPolicy,
                        contentFingerprint: row.remote.contentFingerprint,
                        createdAt: row.remote.createdAt, permissions: row.remote.permissions)
                }
                let payload = String(decoding: try JSONEncoder().encode(updated), as: UTF8.self)
                let insert = try statement("""
                    INSERT INTO local_directory_creations(scope_id,root_key,path_key,local_identity,state,remote_payload)
                    VALUES(?,?,?,?, 'created', ?)
                    ON CONFLICT(scope_id,root_key,path_key,local_identity) DO UPDATE SET
                        state='created',remote_payload=excluded.remote_payload
                    """)
                defer { sqlite3_finalize(insert) }
                bind(scopeID, at: 1, to: insert); bind(rootKey, at: 2, to: insert)
                bind(targetKey, at: 3, to: insert); bind(row.identity, at: 4, to: insert)
                bind(payload, at: 5, to: insert); try done(insert)
                let remove = try statement("DELETE FROM local_directory_creations WHERE scope_id=? AND root_key=? AND path_key=? AND local_identity=?")
                defer { sqlite3_finalize(remove) }
                bind(scopeID, at: 1, to: remove); bind(rootKey, at: 2, to: remove)
                bind(row.key, at: 3, to: remove); bind(row.identity, at: 4, to: remove)
                try done(remove)
            }
            for table in ["local_directory_jobs", "local_upload_intents"] {
                for descendants in [false, true] {
                    let predicate = descendants ? "path_key>=? AND path_key<?" : "path_key=?"
                    let states = table == "local_directory_jobs" ? "'queued','retry','blocked','leased'" : "'queued','retry','blocked'"
                    let hold = try statement("""
                        UPDATE \(table) SET state='retained',error_detail='目录已确认移动到新路径，旧路径任务保留为历史'
                        WHERE scope_id=? AND \(predicate) AND state IN (\(states))
                        """)
                    defer { sqlite3_finalize(hold) }
                    bind(scopeID, at: 1, to: hold)
                    bind(descendants ? oldKey + "/" : oldKey, at: 2, to: hold)
                    if descendants { bind(oldKey + "0", at: 3, to: hold) }
                    try done(hold)
                }
            }
        }
    }

    public func directoryCreation(rootKey: String, relativePath: String, localIdentity: String) throws -> LocalDirectoryCreation? {
        let query = try statement("SELECT state,remote_payload FROM local_directory_creations WHERE scope_id=? AND root_key=? AND path_key=? AND local_identity=?")
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        bind(relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 3, to: query); bind(localIdentity, at: 4, to: query)
        let step = sqlite3_step(query)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW, let state = string(query, 0) else { throw failure() }
        let remote = try string(query, 1).map { try JSONDecoder().decode(RemoteDriveItem.self, from: Data($0.utf8)) }
        return LocalDirectoryCreation(state: state, remote: remote)
    }

    public func hasDirectoryCreation(relativePath: String) throws -> Bool {
        let query = try statement("SELECT 1 FROM local_directory_creations WHERE scope_id=? AND path_key=? LIMIT 1")
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query)
        bind(relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 2, to: query)
        let step = sqlite3_step(query)
        guard step == SQLITE_ROW || step == SQLITE_DONE else { throw failure() }
        return step == SQLITE_ROW
    }

    @discardableResult
    public func planDirectoryCreation(rootKey: String, relativePath: String, localIdentity: String) throws -> Bool {
        guard !rootKey.isEmpty, !localIdentity.isEmpty, !relativePath.isEmpty,
              relativePath.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            throw LocalUploadJournalError.invalidIntent
        }
        // File Provider can replay the same local inode under a numbered path.
        // A path lease alone cannot prevent different paths racing to create
        // multiple NAS directories. Atomically reserve by physical identity too;
        // a rename or a prior ambiguous create requires namespace reconciliation.
        let pathKey = relativePath.precomposedStringWithCanonicalMapping.lowercased()
        let query = try statement("""
            INSERT OR IGNORE INTO local_directory_creations(scope_id,root_key,path_key,local_identity,state)
            SELECT ?,?,?,?,'planned' WHERE NOT EXISTS (
                SELECT 1 FROM local_directory_creations
                 WHERE scope_id=? AND root_key=? AND local_identity=?
                   AND state IN ('planned','created') AND path_key<>?
            )
            """)
        defer { sqlite3_finalize(query) }
        bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        bind(pathKey, at: 3, to: query); bind(localIdentity, at: 4, to: query)
        bind(scopeID, at: 5, to: query); bind(rootKey, at: 6, to: query)
        bind(localIdentity, at: 7, to: query); bind(pathKey, at: 8, to: query)
        try done(query)
        return sqlite3_changes(db) == 1
    }

    /// Only the namespace-lease owner that inserted an unsent plan may call
    /// this. A transport ambiguity is never permission to remove a receipt.
    public func withdrawUnsentDirectoryPlan(rootKey: String, relativePath: String, localIdentity: String) throws {
        let query = try statement("DELETE FROM local_directory_creations WHERE scope_id=? AND root_key=? AND path_key=? AND local_identity=? AND state='planned'")
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query); bind(rootKey, at: 2, to: query)
        bind(relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 3, to: query); bind(localIdentity, at: 4, to: query); try done(query)
    }

    /// Save a positive create response before any local catalog publication.
    /// A lost response remains planned, never fabricated as an owned folder.
    public func confirmDirectoryCreation(rootKey: String, relativePath: String, localIdentity: String, remote: RemoteDriveItem) throws {
        guard remote.isFolder, !remote.isDeleted, remote.relativePath == relativePath else { throw LocalUploadJournalError.invalidIntent }
        let query = try statement("UPDATE local_directory_creations SET state='created',remote_payload=? WHERE scope_id=? AND root_key=? AND path_key=? AND local_identity=? AND state='planned'")
        defer { sqlite3_finalize(query) }
        bind(String(decoding: try JSONEncoder().encode(remote), as: UTF8.self), at: 1, to: query)
        bind(scopeID, at: 2, to: query); bind(rootKey, at: 3, to: query)
        bind(relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 4, to: query); bind(localIdentity, at: 5, to: query)
        try done(query)
        guard sqlite3_changes(db) == 1 else { throw LocalUploadJournalError.staleLease }
    }

    /// 采纳 NAS 上已存在的同名目录：把回执直接登记为已创建并记录当前远端。
    /// 用于目录被重建、由旧版本创建或回执与远端不一致的情况；调用方必须先
    /// 证明本地目录身份未变。
    public func adoptDirectoryCreation(rootKey: String, relativePath: String,
                                       localIdentity: String, remote: RemoteDriveItem) throws {
        guard remote.isFolder, !remote.isDeleted, remote.relativePath == relativePath else {
            throw LocalUploadJournalError.invalidIntent
        }
        let payload = String(decoding: try JSONEncoder().encode(remote), as: UTF8.self)
        let key = relativePath.precomposedStringWithCanonicalMapping.lowercased()
        let insert = try statement("""
            INSERT INTO local_directory_creations(scope_id,root_key,path_key,local_identity,state,remote_payload)
            VALUES(?,?,?,?, 'created', ?)
            ON CONFLICT(scope_id,root_key,path_key) DO UPDATE SET
                local_identity=excluded.local_identity, state='created', remote_payload=excluded.remote_payload
            """)
        defer { sqlite3_finalize(insert) }
        bind(scopeID, at: 1, to: insert); bind(rootKey, at: 2, to: insert)
        bind(key, at: 3, to: insert); bind(localIdentity, at: 4, to: insert); bind(payload, at: 5, to: insert)
        try done(insert)
    }

    /// Only tasks explicitly waiting on this parent are promoted. Network
    /// failures and filename conflicts keep their own backoff/hold state.
    public func parentDirectoryAvailable(rootKey: String, relativePath: String, now: Date = Date()) throws {
        try transaction { try publishParentAvailable(rootKey: rootKey, relativePath: relativePath, now: now) }
    }

    private func publishParentAvailable(rootKey: String, relativePath: String, now: Date) throws {
        let parent = relativePath.precomposedStringWithCanonicalMapping.lowercased()
            let availability = try statement("INSERT INTO local_directory_availability(scope_id,parent_key,revision) VALUES(?,?,1) ON CONFLICT(scope_id,parent_key) DO UPDATE SET revision=local_directory_availability.revision+1")
            defer { sqlite3_finalize(availability) }; bind(scopeID, at: 1, to: availability); bind(parent, at: 2, to: availability); try done(availability)
            let uploads = try statement("""
                UPDATE local_upload_intents SET next_attempt=MIN(next_attempt,?)
                WHERE scope_id=? AND state='retry' AND id IN
                    (SELECT intent_id FROM local_upload_parent_waits WHERE scope_id=? AND parent_key=?)
                """)
            defer { sqlite3_finalize(uploads) }; sqlite3_bind_double(uploads, 1, now.timeIntervalSince1970)
            bind(scopeID, at: 2, to: uploads); bind(scopeID, at: 3, to: uploads); bind(parent, at: 4, to: uploads); try done(uploads)
            let observations = try statement("""
                UPDATE local_file_observations SET ready_at=MIN(ready_at,?)
                WHERE rowid IN (
                    SELECT o.rowid FROM local_file_parent_waits w
                    CROSS JOIN local_file_observations o
                      ON o.scope_id=w.scope_id AND o.root_key=w.root_key AND o.path_key=w.path_key
                    WHERE w.scope_id=? AND w.root_key=? AND w.parent_key=?
                      AND o.state='ready' AND o.revision=w.revision)
                """)
            defer { sqlite3_finalize(observations) }; sqlite3_bind_double(observations, 1, now.timeIntervalSince1970)
            // Start with the indexed parent waiters, then address observations
            // by their unique key. A tuple-IN predicate otherwise makes SQLite
            // walk every ready observation each time a directory is confirmed.
            bind(scopeID, at: 2, to: observations); bind(rootKey, at: 3, to: observations)
            bind(parent, at: 4, to: observations); try done(observations)
            let directories = try statement("UPDATE local_directory_jobs SET next_attempt=MIN(next_attempt,?) WHERE scope_id=? AND root_key=? AND state='retry' AND parent_key=?")
            defer { sqlite3_finalize(directories) }; sqlite3_bind_double(directories, 1, now.timeIntervalSince1970)
            bind(scopeID, at: 2, to: directories); bind(rootKey, at: 3, to: directories); bind(parent, at: 4, to: directories); try done(directories)
    }

    /// Captures whose upload the NAS already confirmed. They are kept for a
    /// grace period and can be dropped once the local original is proven
    /// unchanged, otherwise the payload tree grows without bound.
    public struct RetirableCapture: Sendable {
        public let intentID: String
        public let relativePath: String
        public let sourceGeneration: String
        public let snapshotName: String
        public let byteCount: Int64
    }

    public func retirableCaptures(olderThan age: TimeInterval, limit: Int = 2000,
                                  now: Date = Date()) throws -> [RetirableCapture] {
        let query = try statement("""
            SELECT id, payload, updated_at FROM local_upload_intents
             WHERE scope_id=? AND state='remoteCommitted' AND capture_retired=0 AND updated_at<=?
             ORDER BY updated_at LIMIT ?
            """)
        defer { sqlite3_finalize(query) }
        bind(scopeID, at: 1, to: query)
        sqlite3_bind_double(query, 2, now.addingTimeInterval(-age).timeIntervalSince1970)
        sqlite3_bind_int(query, 3, Int32(limit))
        var result: [RetirableCapture] = []
        while sqlite3_step(query) == SQLITE_ROW {
            guard let id = string(query, 0), let payload = string(query, 1),
                  let intent = try? JSONDecoder().decode(LocalUploadIntent.self, from: Data(payload.utf8)) else { continue }
            result.append(RetirableCapture(intentID: id, relativePath: intent.relativePath,
                                           sourceGeneration: intent.sourceGeneration,
                                           snapshotName: intent.snapshotName, byteCount: intent.byteCount))
        }
        return result
    }

    /// Captures whose local source the journal already marked missing. The
    /// caller re-verifies absence before deleting: a transient lookup failure
    /// must not destroy the only copy of pending bytes.
    public func orphanedCaptures(limit: Int = 2000) throws -> [RetirableCapture] {
        let query = try statement("""
            SELECT id, payload FROM local_upload_intents
             WHERE scope_id=? AND state='sourceMissing' AND capture_retired=0
             ORDER BY updated_at LIMIT ?
            """)
        defer { sqlite3_finalize(query) }
        bind(scopeID, at: 1, to: query)
        sqlite3_bind_int(query, 2, Int32(limit))
        var result: [RetirableCapture] = []
        while sqlite3_step(query) == SQLITE_ROW {
            guard let id = string(query, 0), let payload = string(query, 1),
                  let intent = try? JSONDecoder().decode(LocalUploadIntent.self, from: Data(payload.utf8)) else { continue }
            result.append(RetirableCapture(intentID: id, relativePath: intent.relativePath,
                                           sourceGeneration: intent.sourceGeneration,
                                           snapshotName: intent.snapshotName, byteCount: intent.byteCount))
        }
        return result
    }

    public func markCaptureRetired(_ intentID: String, now: Date = Date()) throws {
        // Missing source paths are not proof that captured bytes are redundant.
        let query = try statement("UPDATE local_upload_intents SET capture_retired=1, updated_at=? WHERE id=? AND scope_id=? AND state='remoteCommitted' AND capture_retired=0")
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, now.timeIntervalSince1970)
        bind(intentID, at: 2, to: query); bind(scopeID, at: 3, to: query)
        try done(query)
        guard sqlite3_changes(db) == 1 else { throw LocalUploadJournalError.staleLease }
    }

    public func parentAvailabilityRevision(relativePath: String) throws -> Int64 {
        let query = try statement("SELECT revision FROM local_directory_availability WHERE scope_id=? AND parent_key=?")
        defer { sqlite3_finalize(query) }; bind(scopeID, at: 1, to: query)
        bind(relativePath.precomposedStringWithCanonicalMapping.lowercased(), at: 2, to: query)
        let step = sqlite3_step(query)
        if step == SQLITE_DONE { return 0 }
        guard step == SQLITE_ROW else { throw failure() }
        return sqlite3_column_int64(query, 0)
    }
}
