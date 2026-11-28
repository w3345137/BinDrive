import Foundation
import SQLite3
import Darwin

extension MetadataStore {
    static func configure(_ database: OpaquePointer) throws {
        sqlite3_busy_timeout(database, 15_000)
        // Refuse an unknown format before any persistent configuration write.
        try checkSchemaRevision(schemaVersion(database))
        try enableWALIfNeeded(database)
        try execute(database, sql: "PRAGMA synchronous=FULL")
        try execute(database, sql: "PRAGMA foreign_keys=ON")
    }

    static func enableWALIfNeeded(_ database: OpaquePointer) throws {
        // Two first-time openers can both observe DELETE mode. SQLite may
        // return BUSY immediately during the mode switch despite its handler;
        // finalize that statement and re-read in case the other opener won.
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        defer { sqlite3_busy_timeout(database, 15_000) }
        while true {
            let remaining = max(deadline - ProcessInfo.processInfo.systemUptime, 0)
            sqlite3_busy_timeout(database, Int32(max(1, min(15_000, remaining * 1_000))))
            do {
                if try pragmaValue(database, sql: "PRAGMA journal_mode").lowercased() == "wal" { return }
                guard try pragmaValue(database, sql: "PRAGMA journal_mode=WAL").lowercased() == "wal" else {
                    throw MetadataStoreError.sqlite("无法启用 WAL 日志模式")
                }
                return
            } catch let error as MetadataStoreError {
                guard error.isTransientContention, ProcessInfo.processInfo.systemUptime < deadline else { throw error }
                sqlite3_sleep(25)
            }
        }
    }

    static func pragmaValue(_ database: OpaquePointer, sql: String) throws -> String {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw MetadataStoreError.sqlite("\(sql): \(String(cString: sqlite3_errmsg(database)))")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else {
            throw MetadataStoreError.sqlite("\(sql): \(String(cString: sqlite3_errmsg(database)))")
        }
        return String(cString: value)
    }

    static func schemaVersion(_ database: OpaquePointer) throws -> Int {
        guard let version = Int(try pragmaValue(database, sql: "PRAGMA user_version")) else {
            throw MetadataStoreError.sqlite("元数据库 schema 版本无效")
        }
        return version
    }

    static func checkSchemaRevision(_ version: Int) throws {
        guard (0...schemaRevision).contains(version) else {
            throw MetadataStoreError.unsupportedSchemaVersion(found: version, supported: schemaRevision)
        }
    }

    static func migrateSchemaIfNeeded(_ database: OpaquePointer) throws {
        let version = try schemaVersion(database)
        try checkSchemaRevision(version)
        guard version < schemaRevision else { return }
        try execute(database, sql: "BEGIN IMMEDIATE")
        do {
            // Another process may have migrated while BEGIN waited for it.
            let lockedVersion = try schemaVersion(database)
            try checkSchemaRevision(lockedVersion)
            if lockedVersion < schemaRevision {
                if lockedVersion == 10 {
                    // This additive table was introduced without advancing v10.
                    // Upgrade existing installations without rebuilding indexes.
                    try execute(database, sql: "CREATE TABLE IF NOT EXISTS transfer_transport_failures (transfer_id TEXT PRIMARY KEY NOT NULL REFERENCES transfer_history(id) ON DELETE CASCADE)")
                } else {
                    try createSchema(database)
                }
                try execute(database, sql: "PRAGMA user_version=\(schemaRevision)")
            }
            try execute(database, sql: "COMMIT")
        } catch {
            try? execute(database, sql: "ROLLBACK")
            throw error
        }
    }

    static func createSchema(_ database: OpaquePointer) throws {
        let table = """
            id TEXT PRIMARY KEY NOT NULL,
            parent_id TEXT,
            name TEXT NOT NULL,
            relative_path TEXT NOT NULL,
            is_folder INTEGER NOT NULL,
            is_root INTEGER NOT NULL,
            size INTEGER NOT NULL,
            modified_at REAL,
            etag TEXT,
            ctag TEXT,
            quickxor TEXT,
            availability_policy TEXT NOT NULL
        """
        try execute(database, sql: "CREATE TABLE IF NOT EXISTS remote_items (\(table))")
        try execute(database, sql: "CREATE TABLE IF NOT EXISTS remote_items_staging (\(table))")
        // Initialize once under a write transaction; all future mutations,
        // including whole-index replacement and rollback, maintain the count.
        try execute(database, sql: "SAVEPOINT seed_remote_item_totals")
        do {
            try execute(database, sql: "CREATE TABLE IF NOT EXISTS remote_item_totals(singleton INTEGER PRIMARY KEY CHECK(singleton=1), item_count INTEGER NOT NULL)")
            try execute(database, sql: "INSERT INTO remote_item_totals SELECT 1,(SELECT COUNT(*) FROM remote_items) WHERE NOT EXISTS(SELECT 1 FROM remote_item_totals WHERE singleton=1)")
            try execute(database, sql: "CREATE TRIGGER IF NOT EXISTS remote_item_count_insert AFTER INSERT ON remote_items BEGIN UPDATE remote_item_totals SET item_count=item_count+1 WHERE singleton=1; END")
            try execute(database, sql: "CREATE TRIGGER IF NOT EXISTS remote_item_count_delete AFTER DELETE ON remote_items BEGIN UPDATE remote_item_totals SET item_count=item_count-1 WHERE singleton=1; END")
            try execute(database, sql: "RELEASE seed_remote_item_totals")
        } catch {
            try? execute(database, sql: "ROLLBACK TO seed_remote_item_totals")
            try? execute(database, sql: "RELEASE seed_remote_item_totals")
            throw error
        }

        try execute(database, sql: "CREATE INDEX IF NOT EXISTS remote_items_parent ON remote_items(parent_id, name)")
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS remote_items_identity_path ON remote_items(relative_path COLLATE BINARY)")
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS remote_items_path_nocase ON remote_items(relative_path COLLATE NOCASE)")
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS remote_items_pinned_files ON remote_items(relative_path COLLATE NOCASE, id) WHERE availability_policy='keep_downloaded' AND is_folder=0")
        // Local-only upload records. The full Finder-visible pending identity
        // is a separate migration; these rows keep byte progress, the latest
        // failure and a future release intent durable across processes.
        try execute(database, sql: """
            CREATE TABLE IF NOT EXISTS pending_uploads (
                id TEXT PRIMARY KEY NOT NULL,
                parent_id TEXT NOT NULL,
                name TEXT NOT NULL,
                relative_path TEXT NOT NULL,
                size INTEGER NOT NULL,
                transferred_bytes INTEGER NOT NULL DEFAULT 0,
                status TEXT NOT NULL,
                intent TEXT,
                error_message TEXT,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS pending_uploads_parent ON pending_uploads(parent_id, updated_at DESC);
            CREATE INDEX IF NOT EXISTS pending_uploads_status ON pending_uploads(status, updated_at DESC);
            """)
        // Creation time is NAS metadata, not a File Provider presentation
        // field; keep it out of remote_items so snapshot replacement does not
        // have to touch every existing item query.
        try execute(database, sql: """
            CREATE TABLE IF NOT EXISTS remote_item_created_at (
                remote_id TEXT PRIMARY KEY NOT NULL,
                created_at REAL NOT NULL
            );
            """)
        // FileStation file/folder ACL projected onto Finder capabilities.
        // Nil/absent rows keep the provider's historical permissive defaults.
        try execute(database, sql: """
            CREATE TABLE IF NOT EXISTS remote_item_permissions (
                remote_id TEXT PRIMARY KEY NOT NULL,
                can_read INTEGER NOT NULL,
                can_write INTEGER NOT NULL,
                can_delete INTEGER NOT NULL,
                can_append INTEGER NOT NULL,
                can_execute INTEGER NOT NULL
            );
            """)
        try execute(database, sql: "CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL)")
        try execute(database, sql: "CREATE TABLE IF NOT EXISTS rebuild_imports(item_id TEXT PRIMARY KEY NOT NULL,epoch TEXT NOT NULL,path TEXT NOT NULL,claimed INTEGER NOT NULL CHECK(claimed IN (0,1)))")
        try execute(database, sql: "CREATE TABLE IF NOT EXISTS rebuild_native_claims(epoch TEXT NOT NULL,item_id TEXT NOT NULL,request_id TEXT NOT NULL,root_identity TEXT NOT NULL,local_identity TEXT NOT NULL,PRIMARY KEY(epoch,item_id),UNIQUE(epoch,request_id))")
        try execute(database, sql: "CREATE TABLE IF NOT EXISTS directory_change_revisions (container_id TEXT PRIMARY KEY NOT NULL, revision INTEGER NOT NULL)")
        try execute(database, sql: """
            INSERT OR IGNORE INTO metadata(key,value)
            SELECT 'directory_change_tracking_started_revision',
                   COALESCE((SELECT value FROM metadata WHERE key='change_revision'),'0')
            """)
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS remote_change_log (
                revision INTEGER NOT NULL,
                item_id TEXT NOT NULL,
                is_deleted INTEGER NOT NULL,
                PRIMARY KEY (revision, item_id)
            )
            """
        )
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS remote_change_revision ON remote_change_log(revision)")
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS availability_overrides (
                remote_id TEXT PRIMARY KEY NOT NULL,
                policy TEXT NOT NULL,
                recursive INTEGER NOT NULL,
                updated_at REAL NOT NULL
            )
            """
        )
        try execute(database, sql: """
            CREATE TABLE IF NOT EXISTS retained_recovery_copies (
                path TEXT PRIMARY KEY NOT NULL, bytes INTEGER NOT NULL,
                original_hash TEXT NOT NULL, created_at REAL NOT NULL
            )
            """)
        try execute(database, sql: """
            CREATE TABLE IF NOT EXISTS availability_action_retry (
                kind TEXT NOT NULL, remote_id TEXT NOT NULL, token REAL NOT NULL,
                last_attempt REAL NOT NULL, next_attempt REAL NOT NULL, attempts INTEGER NOT NULL,
                PRIMARY KEY(kind,remote_id)
            )
            """)
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS pending_keep_downloaded_actions (
                remote_id TEXT PRIMARY KEY NOT NULL,
                updated_at REAL NOT NULL
            )
            """
        )
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS pending_release_space_actions (
                remote_id TEXT PRIMARY KEY NOT NULL,
                updated_at REAL NOT NULL
            )
            """
        )
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS folder_content_version_migrations (
                remote_id TEXT PRIMARY KEY NOT NULL,
                completed_at REAL NOT NULL
            )
            """
        )
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS hydration_queue (
                remote_id TEXT PRIMARY KEY NOT NULL,
                relative_path TEXT NOT NULL,
                expected_size INTEGER NOT NULL,
                expected_etag TEXT,
                expected_ctag TEXT,
                status TEXT NOT NULL,
                attempt_count INTEGER NOT NULL DEFAULT 0,
                last_attempt_at REAL,
                completed_at REAL,
                downloaded_bytes INTEGER NOT NULL DEFAULT 0,
                last_error TEXT,
                attempt_id TEXT
            )
            """
        )
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS hydration_queue_status ON hydration_queue(status, expected_size)")
        // Additive migration: existing queue rows retain their retry/progress
        // state and remain compatible with legacy callers until next reserved.
        var hydrationHasAttempt = false
        var hydrationHasCTag = false
        var hydrationColumns: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA table_info(hydration_queue)", -1, &hydrationColumns, nil) == SQLITE_OK else {
            throw MetadataStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        while sqlite3_step(hydrationColumns) == SQLITE_ROW {
            if let column = sqlite3_column_text(hydrationColumns, 1), String(cString: column) == "attempt_id" {
                hydrationHasAttempt = true
            }
            if let column = sqlite3_column_text(hydrationColumns, 1), String(cString: column) == "expected_ctag" {
                hydrationHasCTag = true
            }
        }
        sqlite3_finalize(hydrationColumns)
        if !hydrationHasAttempt { try execute(database, sql: "ALTER TABLE hydration_queue ADD COLUMN attempt_id TEXT") }
        if !hydrationHasCTag { try execute(database, sql: "ALTER TABLE hydration_queue ADD COLUMN expected_ctag TEXT") }
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS local_materialized_items (
                remote_id TEXT PRIMARY KEY NOT NULL,
                is_folder INTEGER NOT NULL,
                observed_at REAL NOT NULL
            )
            """
        )
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS directory_discovery_queue (
                remote_id TEXT PRIMARY KEY NOT NULL,
                parent_id TEXT,
                relative_path TEXT NOT NULL,
                depth INTEGER NOT NULL,
                status TEXT NOT NULL,
                attempt_count INTEGER NOT NULL DEFAULT 0,
                last_attempt_at REAL,
                completed_at REAL,
                last_error TEXT
            )
            """
        )
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS directory_discovery_status ON directory_discovery_queue(status, depth)")
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS client_index_queue (
                remote_id TEXT PRIMARY KEY NOT NULL,
                relative_path TEXT NOT NULL,
                depth INTEGER NOT NULL,
                status TEXT NOT NULL,
                last_attempt_at REAL,
                completed_at REAL,
                last_error TEXT
            )
            """
        )
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS client_index_status ON client_index_queue(status, depth, relative_path)")
        // Match the scheduler's ordering, so LIMIT 1 does not sort the entire
        // catalog on each reservation. Eligibility and stale-work fences stay unchanged.
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS client_index_priority ON client_index_queue(CASE status WHEN 'queued' THEN 0 ELSE 1 END, depth, relative_path COLLATE NOCASE)")
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS directory_refresh_state (
                parent_id TEXT PRIMARY KEY NOT NULL,
                last_attempt_at REAL,
                last_success_at REAL,
                lease_until REAL,
                last_error TEXT
            )
            """
        )
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS transfer_history (
                id TEXT PRIMARY KEY NOT NULL,
                direction TEXT NOT NULL,
                relative_path TEXT NOT NULL,
                total_bytes INTEGER NOT NULL,
                transferred_bytes INTEGER NOT NULL,
                status TEXT NOT NULL,
                started_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                completed_at REAL,
                error_message TEXT
            )
            """
        )
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS transfer_history_recent ON transfer_history(direction, updated_at DESC)")
        // 看板的吞吐统计按 completed_at 过滤；没有这个索引时会退化成整表扫描。
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS transfer_history_completed ON transfer_history(status, completed_at)")
        try execute(
            database,
            sql: """
            CREATE TABLE IF NOT EXISTS namespace_activity_history (
                id TEXT PRIMARY KEY NOT NULL,
                kind TEXT NOT NULL,
                relative_path TEXT NOT NULL,
                previous_path TEXT,
                status TEXT NOT NULL,
                started_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                completed_at REAL,
                error_message TEXT,
                owner_pid INTEGER NOT NULL
            )
            """
        )
        try execute(database, sql: "CREATE TABLE IF NOT EXISTS nas_creation_receipts(request_id TEXT PRIMARY KEY NOT NULL, remote_id TEXT NOT NULL)")
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS namespace_activity_recent ON namespace_activity_history(updated_at DESC)")
        var columns: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA table_info(transfer_history)", -1, &columns, nil) == SQLITE_OK else {
            throw MetadataStoreError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        var hasOwner = false
        while sqlite3_step(columns) == SQLITE_ROW {
            if let name = sqlite3_column_text(columns, 1), String(cString: name) == "owner_pid" { hasOwner = true }
        }
        sqlite3_finalize(columns)
        try execute(database, sql: """
            CREATE TABLE IF NOT EXISTS release_work_actions (
                action_id TEXT PRIMARY KEY NOT NULL, token REAL NOT NULL,
                total INTEGER NOT NULL DEFAULT 0, completed INTEGER NOT NULL DEFAULT 0,
                waiting INTEGER NOT NULL DEFAULT 0, failed INTEGER NOT NULL DEFAULT 0)
            """)
        try execute(database, sql: """
            CREATE TABLE IF NOT EXISTS release_work_items (
                action_id TEXT NOT NULL, token REAL NOT NULL, item_id TEXT NOT NULL,
                is_folder INTEGER NOT NULL, depth INTEGER NOT NULL,
                state INTEGER NOT NULL, retry_at REAL, PRIMARY KEY(action_id,item_id))
            """)
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS release_work_ready ON release_work_items(action_id,token,state,is_folder,depth DESC,item_id)")
        try execute(database, sql: "CREATE INDEX IF NOT EXISTS release_work_retry ON release_work_items(action_id,state,retry_at)")
        try execute(database, sql: """
            CREATE TRIGGER IF NOT EXISTS release_work_counts AFTER UPDATE OF state ON release_work_items
            WHEN old.state != new.state BEGIN
                UPDATE release_work_actions SET
                    completed=completed+(new.state=2)-(old.state=2),
                    waiting=waiting+(new.state=1)-(old.state=1),
                    failed=failed+(new.state=3)-(old.state=3)
                 WHERE action_id=new.action_id AND token=new.token;
            END
            """)
        try execute(database, sql: """
            CREATE TRIGGER IF NOT EXISTS release_work_cleanup AFTER DELETE ON pending_release_space_actions BEGIN
                DELETE FROM release_work_items WHERE action_id=old.remote_id AND token=old.updated_at;
            END
            """)
        try execute(database, sql: "CREATE TABLE IF NOT EXISTS availability_action_progress(action_id TEXT NOT NULL,item_id TEXT NOT NULL,token REAL NOT NULL,last_error TEXT,retry_at REAL,attempts INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(action_id,item_id))")
        try execute(database, sql: """
            CREATE TABLE IF NOT EXISTS release_issues(
                action_id TEXT NOT NULL, item_id TEXT NOT NULL, token REAL NOT NULL,
                reason TEXT NOT NULL, error_domain TEXT NOT NULL, error_code INTEGER NOT NULL,
                detail TEXT NOT NULL, PRIMARY KEY(action_id,item_id));
            CREATE INDEX IF NOT EXISTS release_issue_reason ON release_issues(reason);
            CREATE INDEX IF NOT EXISTS release_legacy_failures ON availability_action_progress(action_id,item_id) WHERE last_error IS NOT NULL;
            """)
        try execute(database, sql: "CREATE TABLE IF NOT EXISTS nas_operation_locks(item_id TEXT PRIMARY KEY,owner TEXT NOT NULL,owner_pid INTEGER NOT NULL)")
        if !hasOwner { try execute(database, sql: "ALTER TABLE transfer_history ADD COLUMN owner_pid INTEGER") }
        // Current operation state is independent of the bounded activity log.
        // Inserts supersede by start order; late callbacks only update their own ID.
        try execute(database, sql: """
            CREATE TABLE IF NOT EXISTS transfer_request_context (
                transfer_id TEXT PRIMARY KEY NOT NULL, source TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS transfer_transport_failures (
                transfer_id TEXT PRIMARY KEY NOT NULL REFERENCES transfer_history(id) ON DELETE CASCADE
            );
            CREATE TABLE IF NOT EXISTS transfer_current (
                id TEXT PRIMARY KEY NOT NULL, direction TEXT NOT NULL,
                relative_path TEXT NOT NULL, total_bytes INTEGER NOT NULL,
                transferred_bytes INTEGER NOT NULL, status TEXT NOT NULL,
                started_at REAL NOT NULL, updated_at REAL NOT NULL,
                completed_at REAL, error_message TEXT, owner_pid INTEGER,
                UNIQUE(direction, relative_path)
            );
            CREATE TRIGGER IF NOT EXISTS transfer_context_history_delete AFTER DELETE ON transfer_history BEGIN
                DELETE FROM transfer_request_context WHERE transfer_id=old.id
                    AND NOT EXISTS (SELECT 1 FROM transfer_current WHERE id=old.id);
            END;
            CREATE TRIGGER IF NOT EXISTS transfer_context_current_delete AFTER DELETE ON transfer_current BEGIN
                DELETE FROM transfer_request_context WHERE transfer_id=old.id
                    AND NOT EXISTS (SELECT 1 FROM transfer_history WHERE id=old.id);
            END;
            CREATE INDEX IF NOT EXISTS transfer_current_recent ON transfer_current(direction, updated_at);
            CREATE INDEX IF NOT EXISTS transfer_current_status ON transfer_current(status);
            CREATE INDEX IF NOT EXISTS transfer_current_identity_order ON transfer_current(direction,relative_path COLLATE NOCASE,started_at DESC,id DESC);
            CREATE INDEX IF NOT EXISTS transfer_current_path ON transfer_current(relative_path, direction, updated_at);
            CREATE TABLE IF NOT EXISTS state_migrations (name TEXT PRIMARY KEY);
            INSERT OR IGNORE INTO transfer_current
            SELECT id, direction, relative_path, total_bytes, transferred_bytes,
                   status, started_at, updated_at, completed_at, error_message, owner_pid
              FROM (SELECT *, ROW_NUMBER() OVER (
                    PARTITION BY direction, relative_path ORDER BY started_at DESC, rowid DESC
                    ) AS rank FROM transfer_history)
             WHERE rank = 1 AND NOT EXISTS (
                 SELECT 1 FROM state_migrations WHERE name = 'transfer_current_v1');
            INSERT OR IGNORE INTO state_migrations VALUES ('transfer_current_v1');
            CREATE TRIGGER IF NOT EXISTS transfer_current_insert AFTER INSERT ON transfer_history BEGIN
                DELETE FROM transfer_current WHERE direction = new.direction AND relative_path = new.relative_path;
                INSERT INTO transfer_current VALUES (new.id, new.direction, new.relative_path,
                    new.total_bytes, new.transferred_bytes, new.status, new.started_at,
                    new.updated_at, new.completed_at, new.error_message, new.owner_pid);
            END;
            CREATE TRIGGER IF NOT EXISTS transfer_current_update AFTER UPDATE ON transfer_history BEGIN
                UPDATE transfer_current SET total_bytes = new.total_bytes,
                    transferred_bytes = new.transferred_bytes, status = new.status,
                    updated_at = new.updated_at, completed_at = new.completed_at,
                    error_message = new.error_message, owner_pid = new.owner_pid
                  WHERE id = new.id;
            END;
            UPDATE transfer_history SET status='cancelled'
             WHERE direction='download' AND status='failed'
               AND error_message IN ('已取消', 'cancelled', 'The operation was cancelled.')
               AND NOT EXISTS (SELECT 1 FROM state_migrations WHERE name='cancelled_download_v1');
            UPDATE transfer_current SET status='cancelled'
             WHERE direction='download' AND status='failed'
               AND error_message IN ('已取消', 'cancelled', 'The operation was cancelled.')
               AND NOT EXISTS (SELECT 1 FROM state_migrations WHERE name='cancelled_download_v1');
            INSERT OR IGNORE INTO state_migrations VALUES ('cancelled_download_v1');
            CREATE TABLE IF NOT EXISTS local_observation_revision (singleton INTEGER PRIMARY KEY CHECK(singleton=1), revision INTEGER NOT NULL);
            INSERT OR IGNORE INTO local_observation_revision VALUES (1, 0);
            CREATE TABLE IF NOT EXISTS local_observations (remote_id TEXT PRIMARY KEY, present INTEGER NOT NULL, revision INTEGER NOT NULL);
            """)

        // Listing identity/order has its own revision: downloads and badge
        // observations must not repeatedly restart a large directory's pages.
        try execute(database, sql: """
            CREATE TABLE IF NOT EXISTS directory_listing_revisions(container_id TEXT PRIMARY KEY NOT NULL, revision INTEGER NOT NULL);
            CREATE TRIGGER IF NOT EXISTS directory_listing_insert AFTER INSERT ON remote_items WHEN new.parent_id IS NOT NULL BEGIN
                INSERT INTO directory_listing_revisions VALUES(new.parent_id,1)
                ON CONFLICT(container_id) DO UPDATE SET revision=revision+1;
            END;
            CREATE TRIGGER IF NOT EXISTS directory_listing_delete AFTER DELETE ON remote_items WHEN old.parent_id IS NOT NULL BEGIN
                INSERT INTO directory_listing_revisions VALUES(old.parent_id,1)
                ON CONFLICT(container_id) DO UPDATE SET revision=revision+1;
            END;
            CREATE TRIGGER IF NOT EXISTS directory_listing_update_old AFTER UPDATE OF id,name,parent_id ON remote_items
            WHEN old.id IS NOT new.id OR old.name IS NOT new.name OR old.parent_id IS NOT new.parent_id BEGIN
                INSERT INTO directory_listing_revisions SELECT old.parent_id,1 WHERE old.parent_id IS NOT NULL
                ON CONFLICT(container_id) DO UPDATE SET revision=revision+1;
                INSERT INTO directory_listing_revisions SELECT new.parent_id,1 WHERE new.parent_id IS NOT NULL AND new.parent_id IS NOT old.parent_id
                ON CONFLICT(container_id) DO UPDATE SET revision=revision+1;
            END;
            """)

        // SQLite triggers cover every writer, including rename, recovery and
        // deletion. The floor starts at the existing revision: pre-migration
        // semantic changes have no durable path history and require a reset.
        let pruneActivityHistory = """
            DELETE FROM transfer_activity_change_log
            WHERE revision <= (SELECT CAST(value AS INTEGER)-10000 FROM metadata WHERE key='transfer_activity_revision')
              AND (SELECT CAST(value AS INTEGER)%128 FROM metadata WHERE key='transfer_activity_revision')=0;
            UPDATE metadata SET value=MAX(CAST(value AS INTEGER),
                (SELECT CAST(value AS INTEGER)-10000 FROM metadata WHERE key='transfer_activity_revision'))
            WHERE key='transfer_activity_change_floor'
              AND (SELECT CAST(value AS INTEGER)%128 FROM metadata WHERE key='transfer_activity_revision')=0;
            """
        try execute(database, sql: """
            INSERT OR IGNORE INTO metadata(key,value) VALUES('transfer_activity_revision','0');
            CREATE TABLE IF NOT EXISTS transfer_activity_change_log(
                revision INTEGER NOT NULL, path TEXT NOT NULL, PRIMARY KEY(revision,path)) WITHOUT ROWID;
            INSERT OR IGNORE INTO metadata(key,value)
                SELECT 'transfer_activity_change_floor',value FROM metadata WHERE key='transfer_activity_revision';
            DROP TRIGGER IF EXISTS transfer_activity_insert;
            DROP TRIGGER IF EXISTS transfer_activity_delete;
            DROP TRIGGER IF EXISTS transfer_activity_update;
            CREATE TRIGGER transfer_activity_insert AFTER INSERT ON transfer_current BEGIN
                UPDATE metadata SET value=CAST(value AS INTEGER)+1 WHERE key='transfer_activity_revision';
                INSERT INTO transfer_activity_change_log SELECT CAST(value AS INTEGER),new.relative_path FROM metadata WHERE key='transfer_activity_revision';
                \(pruneActivityHistory)
            END;
            CREATE TRIGGER transfer_activity_delete AFTER DELETE ON transfer_current BEGIN
                UPDATE metadata SET value=CAST(value AS INTEGER)+1 WHERE key='transfer_activity_revision';
                INSERT INTO transfer_activity_change_log SELECT CAST(value AS INTEGER),old.relative_path FROM metadata WHERE key='transfer_activity_revision';
                \(pruneActivityHistory)
            END;
            CREATE TRIGGER transfer_activity_update
            AFTER UPDATE OF id,direction,relative_path,status,started_at,completed_at,error_message ON transfer_current
            WHEN old.id IS NOT new.id OR old.direction IS NOT new.direction
              OR old.relative_path IS NOT new.relative_path OR old.status IS NOT new.status
              OR old.started_at IS NOT new.started_at OR old.completed_at IS NOT new.completed_at
              OR old.error_message IS NOT new.error_message BEGIN
                UPDATE metadata SET value=CAST(value AS INTEGER)+1 WHERE key='transfer_activity_revision';
                INSERT OR IGNORE INTO transfer_activity_change_log SELECT CAST(value AS INTEGER),old.relative_path FROM metadata WHERE key='transfer_activity_revision';
                INSERT OR IGNORE INTO transfer_activity_change_log SELECT CAST(value AS INTEGER),new.relative_path FROM metadata WHERE key='transfer_activity_revision';
                \(pruneActivityHistory)
            END;
            """)

        // GUI aggregates only change with transfer payload/lifecycle,
        // retained-file metadata, or retained-file presence. Pure-cloud release
        // checkpoints must not force an O(namespace) query on every UI tick.
        try execute(database, sql: "INSERT OR IGNORE INTO metadata(key,value) VALUES('pending_retained_revision',lower(hex(randomblob(16))))")
        let retainedRevisionChange = """
            INSERT INTO metadata(key,value) VALUES('pending_retained_revision',lower(hex(randomblob(16))))
            ON CONFLICT(key) DO UPDATE SET value=excluded.value;
            """
        try execute(database, sql: """
            CREATE TRIGGER IF NOT EXISTS retained_cache_remote_insert AFTER INSERT ON remote_items
            WHEN new.availability_policy='keep_downloaded' AND new.is_folder=0 BEGIN \(retainedRevisionChange) END;
            CREATE TRIGGER IF NOT EXISTS retained_cache_remote_delete AFTER DELETE ON remote_items
            WHEN old.availability_policy='keep_downloaded' AND old.is_folder=0 BEGIN \(retainedRevisionChange) END;
            CREATE TRIGGER IF NOT EXISTS retained_cache_remote_update AFTER UPDATE OF id,relative_path,size,is_folder,availability_policy ON remote_items
            WHEN ((old.availability_policy='keep_downloaded' AND old.is_folder=0) OR (new.availability_policy='keep_downloaded' AND new.is_folder=0))
              AND (old.id IS NOT new.id OR old.relative_path IS NOT new.relative_path OR old.size IS NOT new.size
                   OR old.is_folder IS NOT new.is_folder OR old.availability_policy IS NOT new.availability_policy)
            BEGIN \(retainedRevisionChange) END;
            CREATE TRIGGER IF NOT EXISTS retained_cache_local_insert AFTER INSERT ON local_materialized_items
            WHEN new.is_folder=0 AND EXISTS(SELECT 1 FROM remote_items WHERE id=new.remote_id AND availability_policy='keep_downloaded' AND is_folder=0)
            BEGIN \(retainedRevisionChange) END;
            CREATE TRIGGER IF NOT EXISTS retained_cache_local_delete AFTER DELETE ON local_materialized_items
            WHEN old.is_folder=0 AND EXISTS(SELECT 1 FROM remote_items WHERE id=old.remote_id AND availability_policy='keep_downloaded' AND is_folder=0)
            BEGIN \(retainedRevisionChange) END;
            CREATE TRIGGER IF NOT EXISTS retained_cache_local_update AFTER UPDATE OF remote_id,is_folder ON local_materialized_items
            WHEN (old.remote_id IS NOT new.remote_id OR old.is_folder IS NOT new.is_folder)
              AND EXISTS(SELECT 1 FROM remote_items WHERE id IN (old.remote_id,new.remote_id) AND availability_policy='keep_downloaded' AND is_folder=0)
            BEGIN \(retainedRevisionChange) END;
            """)
        try execute(database, sql: """
            CREATE TRIGGER IF NOT EXISTS pending_summary_remote_items_insert AFTER INSERT ON remote_items WHEN new.availability_policy='keep_downloaded' AND new.is_folder=0 BEGIN
                INSERT INTO metadata(key,value) VALUES('pending_transfer_revision',lower(hex(randomblob(16))))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value;
            END
            """)
        try execute(database, sql: """
            CREATE TRIGGER IF NOT EXISTS pending_summary_remote_items_delete AFTER DELETE ON remote_items WHEN old.availability_policy='keep_downloaded' AND old.is_folder=0 BEGIN
                INSERT INTO metadata(key,value) VALUES('pending_transfer_revision',lower(hex(randomblob(16))))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value;
            END
            """)
        try execute(database, sql: """
            CREATE TRIGGER IF NOT EXISTS pending_summary_remote_items_update AFTER UPDATE OF id,relative_path,size,is_folder,availability_policy ON remote_items WHEN (old.availability_policy='keep_downloaded' AND old.is_folder=0) OR (new.availability_policy='keep_downloaded' AND new.is_folder=0) BEGIN
                INSERT INTO metadata(key,value) VALUES('pending_transfer_revision',lower(hex(randomblob(16))))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value;
            END
            """)
        try execute(database, sql: """
            CREATE TRIGGER IF NOT EXISTS pending_summary_local_materialized_items_insert AFTER INSERT ON local_materialized_items WHEN EXISTS(SELECT 1 FROM remote_items WHERE id=new.remote_id AND availability_policy='keep_downloaded' AND is_folder=0) BEGIN
                INSERT INTO metadata(key,value) VALUES('pending_transfer_revision',lower(hex(randomblob(16))))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value;
            END
            """)
        try execute(database, sql: """
            CREATE TRIGGER IF NOT EXISTS pending_summary_local_materialized_items_delete AFTER DELETE ON local_materialized_items WHEN EXISTS(SELECT 1 FROM remote_items WHERE id=old.remote_id AND availability_policy='keep_downloaded' AND is_folder=0) BEGIN
                INSERT INTO metadata(key,value) VALUES('pending_transfer_revision',lower(hex(randomblob(16))))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value;
            END
            """)
        try execute(database, sql: """
            CREATE TRIGGER IF NOT EXISTS pending_summary_local_materialized_items_update AFTER UPDATE OF remote_id,is_folder ON local_materialized_items WHEN EXISTS(SELECT 1 FROM remote_items WHERE id IN (old.remote_id,new.remote_id) AND availability_policy='keep_downloaded' AND is_folder=0) BEGIN
                INSERT INTO metadata(key,value) VALUES('pending_transfer_revision',lower(hex(randomblob(16))))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value;
            END
            """)
        try execute(database, sql: """
            CREATE TRIGGER IF NOT EXISTS pending_summary_transfer_current_insert AFTER INSERT ON transfer_current BEGIN
                INSERT INTO metadata(key,value) VALUES('pending_transfer_revision',lower(hex(randomblob(16))))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value;
            END
            """)
        try execute(database, sql: """
            CREATE TRIGGER IF NOT EXISTS pending_summary_transfer_current_delete AFTER DELETE ON transfer_current BEGIN
                INSERT INTO metadata(key,value) VALUES('pending_transfer_revision',lower(hex(randomblob(16))))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value;
            END
            """)
        try execute(database, sql: """
            CREATE TRIGGER IF NOT EXISTS pending_summary_transfer_current_update AFTER UPDATE OF id,direction,relative_path,total_bytes,transferred_bytes,status,started_at ON transfer_current BEGIN
                INSERT INTO metadata(key,value) VALUES('pending_transfer_revision',lower(hex(randomblob(16))))
                ON CONFLICT(key) DO UPDATE SET value=excluded.value;
            END
            """)

        try execute(database, sql: "CREATE TRIGGER IF NOT EXISTS keep_action_retry_cleanup AFTER DELETE ON pending_keep_downloaded_actions BEGIN DELETE FROM availability_action_retry WHERE kind='keep' AND remote_id=old.remote_id AND token=old.updated_at; END")
        try execute(database, sql: "CREATE TRIGGER IF NOT EXISTS release_action_retry_cleanup AFTER DELETE ON pending_release_space_actions BEGIN DELETE FROM availability_action_retry WHERE kind='release' AND remote_id=old.remote_id AND token=old.updated_at; END")


    }

    /// A new item changes neither existing descendants nor their rules. Resolve
    /// just its lineage with the same ordering as the full snapshot operation.
    func applyUserAvailabilityOverrides(to remoteID: String) throws {
        let select = try prepare("""
            WITH RECURSIVE lineage(id) AS (
                SELECT ?
                UNION
                SELECT item.parent_id FROM remote_items item
                JOIN lineage child ON item.id = child.id
                WHERE item.parent_id IS NOT NULL
            )
            SELECT rule.policy FROM availability_overrides rule
            JOIN lineage ancestor ON ancestor.id = rule.remote_id
            JOIN remote_items item ON item.id = rule.remote_id
            WHERE rule.remote_id = ? OR rule.recursive = 1
            ORDER BY length(item.relative_path) DESC, rule.updated_at DESC, rule.remote_id DESC
            LIMIT 1
            """)
        defer { sqlite3_finalize(select) }
        bind(remoteID, to: 1, in: select)
        bind(remoteID, to: 2, in: select)
        let result = sqlite3_step(select)
        if result == SQLITE_DONE { return }
        guard result == SQLITE_ROW, let policy = textColumn(select, index: 0) else { throw sqliteError() }
        for table in ["remote_items", "remote_items_staging"] {
            let update = try prepare("UPDATE \(table) SET availability_policy = ? WHERE id = ? AND availability_policy != ?")
            defer { sqlite3_finalize(update) }
            bind(policy, to: 1, in: update)
            bind(remoteID, to: 2, in: update)
            bind(policy, to: 3, in: update)
            try stepDone(update)
        }
    }

    func applyUserAvailabilityOverrides() throws {
        let select = try prepare(
            """
            SELECT rule.remote_id, rule.policy, rule.recursive
              FROM availability_overrides rule
              JOIN remote_items item ON item.id = rule.remote_id
             ORDER BY length(item.relative_path), rule.updated_at, rule.remote_id
            """
        )
        defer { sqlite3_finalize(select) }
        var overrides: [(remoteID: String, policy: String, recursive: Bool)] = []
        while true {
            let result = sqlite3_step(select)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  let remoteID = textColumn(select, index: 0),
                  let policy = textColumn(select, index: 1) else {
                throw sqliteError()
            }
            overrides.append((remoteID, policy, sqlite3_column_int(select, 2) != 0))
        }

        for table in ["remote_items", "remote_items_staging"] {
            let updateExact = try prepare(
                "UPDATE \(table) SET availability_policy = ? WHERE id = ? AND availability_policy != ?"
            )
            defer { sqlite3_finalize(updateExact) }
            let updateSubtree = try prepare(
                """
                WITH RECURSIVE subtree(id) AS (
                    SELECT ?
                    UNION ALL
                    SELECT item.id
                      FROM \(table) item
                      JOIN subtree parent ON item.parent_id = parent.id
                )
                UPDATE \(table) SET availability_policy = ? WHERE id IN (SELECT id FROM subtree)
                    AND availability_policy != ?
                """
            )
            defer { sqlite3_finalize(updateSubtree) }

            for override in overrides {
                let statement = override.recursive ? updateSubtree : updateExact
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                if override.recursive {
                    bind(override.remoteID, to: 1, in: statement)
                    bind(override.policy, to: 2, in: statement)
                    bind(override.policy, to: 3, in: statement)
                } else {
                    bind(override.policy, to: 1, in: statement)
                    bind(override.remoteID, to: 2, in: statement)
                    bind(override.policy, to: 3, in: statement)
                }
                try stepDone(statement)
            }
        }
    }

    func appendRemoteChanges(_ items: [RemoteDriveItem]) throws {
        let revision = (try metadataValue("change_revision").flatMap(Int.init) ?? 0) + 1
        let insert = try prepare(
            "INSERT OR REPLACE INTO remote_change_log(revision, item_id, is_deleted) VALUES (?, ?, ?)"
        )
        defer { sqlite3_finalize(insert) }
        let markContainer = try prepare(
            "INSERT OR REPLACE INTO directory_change_revisions(container_id,revision) VALUES (?,?)"
        )
        defer { sqlite3_finalize(markContainer) }
        var latest: [String: RemoteDriveItem] = [:]
        for item in items { latest[item.id] = item }
        // Folder decorations aggregate the full descendant tree. In particular,
        // removing the final failed transfer removes its path from the current
        // activity snapshot, so that snapshot cannot later identify the old
        // ancestors whose warning must be cleared. Journal the surviving chain
        // in this same namespace transaction. Visit each ancestor only once,
        // and stop at roots, missing records or malformed cycles.
        var pending = items.filter { !$0.isRoot }.compactMap(\.parentID)
        var visited = Set<String>()
        while let parentID = pending.popLast() {
            guard !parentID.isEmpty, visited.insert(parentID).inserted else { continue }
            let parent: RemoteDriveItem
            if let existing = latest[parentID] {
                parent = existing
            } else if let stored = try item(id: parentID) {
                latest[parentID] = stored
                parent = stored
            } else { continue }
            if !parent.isRoot, let next = parent.parentID { pending.append(next) }
        }
        for item in latest.values {
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            sqlite3_bind_int64(insert, 1, Int64(revision))
            bind(item.id, to: 2, in: insert)
            sqlite3_bind_int(insert, 3, item.isDeleted ? 1 : 0)
            try stepDone(insert)
            if item.isFolder && !item.isDeleted {
                sqlite3_reset(markContainer)
                sqlite3_clear_bindings(markContainer)
                bind(item.id, to: 1, in: markContainer)
                sqlite3_bind_int64(markContainer, 2, Int64(revision))
                try stepDone(markContainer)
            }
        }
        try setMetadata("change_revision", value: String(revision))
        try pruneRemoteChanges(through: revision)
    }

}
