import Foundation
import SQLite3
import Darwin

extension MetadataStore {
    public func folderIdentifiers(offset: Int, limit: Int) throws -> [String] {
        guard offset >= 0, limit > 0 else { return [] }
        let statement = try prepare(
            "SELECT id FROM remote_items WHERE is_folder = 1 AND is_root = 0 ORDER BY relative_path COLLATE NOCASE LIMIT ? OFFSET ?"
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(limit))
        sqlite3_bind_int64(statement, 2, Int64(offset))
        var identifiers: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return identifiers }
            guard result == SQLITE_ROW, let identifier = textColumn(statement, index: 0) else {
                throw sqliteError()
            }
            identifiers.append(identifier)
        }
    }

    public func keepDownloadedFolderIdentifiers(offset: Int, limit: Int) throws -> [String] {
        guard offset >= 0, limit > 0 else { return [] }
        let statement = try prepare(
            """
            SELECT id
              FROM remote_items
             WHERE is_folder = 1 AND is_root = 0
               AND availability_policy = 'keep_downloaded'
             ORDER BY (length(relative_path) - length(replace(relative_path, '/', ''))) DESC,
                      relative_path COLLATE NOCASE
             LIMIT ? OFFSET ?
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(limit))
        sqlite3_bind_int64(statement, 2, Int64(offset))
        var identifiers: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return identifiers }
            guard result == SQLITE_ROW, let identifier = textColumn(statement, index: 0) else {
                throw sqliteError()
            }
            identifiers.append(identifier)
        }
    }

    public func folderIdentifiers(inSubtrees itemIDs: [String]) throws -> [String] {
        guard !itemIDs.isEmpty else { return [] }
        let roots = itemIDs.map { _ in "(?)" }.joined(separator: ", ")
        let statement = try prepare(
            """
            WITH RECURSIVE roots(id) AS (VALUES \(roots)),
            subtree(id) AS (
                SELECT id FROM roots
                UNION
                SELECT item.id
                  FROM remote_items item
                  JOIN subtree parent ON item.parent_id = parent.id
            )
            SELECT item.id
              FROM remote_items item
              JOIN subtree ON subtree.id = item.id
             WHERE item.is_folder = 1 AND item.is_root = 0
             ORDER BY (length(item.relative_path) - length(replace(item.relative_path, '/', ''))) DESC,
                      item.relative_path COLLATE NOCASE
            """
        )
        defer { sqlite3_finalize(statement) }
        for (index, itemID) in itemIDs.enumerated() {
            bind(itemID, to: Int32(index + 1), in: statement)
        }
        var identifiers: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return identifiers }
            guard result == SQLITE_ROW, let identifier = textColumn(statement, index: 0) else {
                throw sqliteError()
            }
            identifiers.append(identifier)
        }
    }

    public func fileIdentifiers(inSubtrees itemIDs: [String]) throws -> [String] {
        guard !itemIDs.isEmpty else { return [] }
        let roots = itemIDs.map { _ in "(?)" }.joined(separator: ", ")
        let statement = try prepare(
            """
            WITH RECURSIVE roots(id) AS (VALUES \(roots)),
            subtree(id) AS (
                SELECT id FROM roots
                UNION
                SELECT item.id
                  FROM remote_items item
                  JOIN subtree parent ON item.parent_id = parent.id
            )
            SELECT item.id
              FROM remote_items item
              JOIN subtree ON subtree.id = item.id
             WHERE item.is_folder = 0 AND item.is_root = 0
             ORDER BY (length(item.relative_path) - length(replace(item.relative_path, '/', ''))) DESC,
                      item.relative_path COLLATE NOCASE
            """
        )
        defer { sqlite3_finalize(statement) }
        for (index, itemID) in itemIDs.enumerated() {
            bind(itemID, to: Int32(index + 1), in: statement)
        }
        var identifiers: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return identifiers }
            guard result == SQLITE_ROW, let identifier = textColumn(statement, index: 0) else {
                throw sqliteError()
            }
            identifiers.append(identifier)
        }
    }

    public func itemIdentifiers(inSubtrees itemIDs: [String]) throws -> [String] {
        guard !itemIDs.isEmpty else { return [] }
        let roots = itemIDs.map { _ in "(?)" }.joined(separator: ", ")
        let statement = try prepare(
            """
            WITH RECURSIVE roots(id) AS (VALUES \(roots)),
            subtree(id) AS (
                SELECT id FROM roots
                UNION
                SELECT item.id
                  FROM remote_items item
                  JOIN subtree parent ON item.parent_id = parent.id
            )
            SELECT item.id
              FROM remote_items item
              JOIN subtree ON subtree.id = item.id
             WHERE item.is_root = 0
             ORDER BY (length(item.relative_path) - length(replace(item.relative_path, '/', ''))) DESC,
                      item.relative_path COLLATE NOCASE
            """
        )
        defer { sqlite3_finalize(statement) }
        for (index, itemID) in itemIDs.enumerated() {
            bind(itemID, to: Int32(index + 1), in: statement)
        }
        var identifiers: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return identifiers }
            guard result == SQLITE_ROW, let identifier = textColumn(statement, index: 0) else {
                throw sqliteError()
            }
            identifiers.append(identifier)
        }
    }

    public func keepDownloadedBadgeFingerprint() throws -> String {
        let statement = try prepare(
            """
            SELECT
                (SELECT COUNT(*) FROM remote_items
                  WHERE is_folder = 1 AND is_root = 0
                    AND availability_policy = 'keep_downloaded'),
                (SELECT COUNT(*) FROM remote_items
                  WHERE is_folder = 0 AND is_root = 0
                    AND availability_policy = 'keep_downloaded'),
                (SELECT COALESCE(MAX(updated_at), 0) FROM availability_overrides),
                (SELECT COALESCE(MAX(completed_at), 0) FROM hydration_queue),
                (SELECT COALESCE(MAX(completed_at), 0) FROM directory_discovery_queue)
            """
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
        return [
            "v2",
            String(sqlite3_column_int64(statement, 0)),
            String(sqlite3_column_int64(statement, 1)),
            String(sqlite3_column_double(statement, 2)),
            String(sqlite3_column_double(statement, 3)),
            String(sqlite3_column_double(statement, 4))
        ].joined(separator: "|")
    }

    public func completedKeepDownloadedBadgeFingerprint() throws -> String? {
        try metadataValue("keep_downloaded_badge_fingerprint")
    }

    public func markKeepDownloadedBadgesFinalized(fingerprint: String) throws {
        try setMetadata("keep_downloaded_badge_fingerprint", value: fingerprint)
    }

    public func itemIdentifiers(offset: Int, limit: Int) throws -> [String] {
        guard offset >= 0, limit > 0 else { return [] }
        let statement = try prepare(
            "SELECT id FROM remote_items WHERE is_root = 0 ORDER BY relative_path COLLATE NOCASE LIMIT ? OFFSET ?"
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(limit))
        sqlite3_bind_int64(statement, 2, Int64(offset))
        var identifiers: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return identifiers }
            guard result == SQLITE_ROW, let identifier = textColumn(statement, index: 0) else {
                throw sqliteError()
            }
            identifiers.append(identifier)
        }
    }

    public func reapplyAvailabilityPolicies(using policies: MigrationPolicyStore) throws -> Int {
        let select = try prepare(
            "SELECT id, relative_path, availability_policy FROM remote_items WHERE is_root = 0"
        )
        defer { sqlite3_finalize(select) }
        var items: [(id: String, path: String, current: AvailabilityPolicy)] = []
        while true {
            let step = sqlite3_step(select)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW,
                  let id = textColumn(select, index: 0),
                  let path = textColumn(select, index: 1),
                  let policyText = textColumn(select, index: 2),
                  let current = AvailabilityPolicy(rawValue: policyText) else {
                throw sqliteError()
            }
            items.append((id, path, current))
        }

        let update = try prepare("UPDATE remote_items SET availability_policy = ? WHERE id = ?")
        defer { sqlite3_finalize(update) }
        try execute("BEGIN IMMEDIATE")
        do {
            var changed = 0
            for item in items {
                let policy = policies.policy(forRelativePath: item.path, remoteID: item.id)
                guard policy != item.current else { continue }
                sqlite3_reset(update)
                sqlite3_clear_bindings(update)
                bind(policy.rawValue, to: 1, in: update)
                bind(item.id, to: 2, in: update)
                try stepDone(update)
                changed += 1
            }
            try applyUserAvailabilityOverrides()
            try execute("COMMIT")
            return changed
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func reapplyAvailabilityPoliciesIfNeeded(
        using policies: MigrationPolicyStore,
        fingerprint: String
    ) throws -> Int? {
        if try metadataValue("migration_policy_fingerprint") == fingerprint {
            return nil
        }
        let changed = try reapplyAvailabilityPolicies(using: policies)
        try setMetadata("migration_policy_fingerprint", value: fingerprint)
        return changed
    }

    public func rootID() throws -> String? {
        try metadataValue("root_id")
    }

    public func userAvailabilityOverrideIDs(
        policy: AvailabilityPolicy,
        limit: Int = 100
    ) throws -> [String] {
        guard limit > 0 else { return [] }
        let statement = try prepare(
            """
            SELECT remote_id
              FROM availability_overrides
             WHERE policy = ?
             ORDER BY updated_at DESC
             LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(policy.rawValue, to: 1, in: statement)
        sqlite3_bind_int64(statement, 2, Int64(limit))
        var identifiers: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return identifiers }
            guard result == SQLITE_ROW, let identifier = textColumn(statement, index: 0) else {
                throw sqliteError()
            }
            identifiers.append(identifier)
        }
    }

    public func recordRetainedRecoveryCopy(path: String, bytes: Int64, originalHash: String) throws {
        let query = try prepare("INSERT OR IGNORE INTO retained_recovery_copies(path,bytes,original_hash,created_at) VALUES(?,?,?,strftime('%s','now'))")
        defer { sqlite3_finalize(query) }
        bind(path, to: 1, in: query); sqlite3_bind_int64(query, 2, max(0, bytes)); bind(originalHash, to: 3, in: query)
        try stepDone(query)
        // The catalogue only backs the menu summary; the NAS copies themselves
        // stay put either way. Keep the newest records so the table cannot grow
        // without bound over years of conflict repairs.
        let prune = try prepare("""
            DELETE FROM retained_recovery_copies WHERE path NOT IN (
                SELECT path FROM retained_recovery_copies ORDER BY created_at DESC, path LIMIT 500)
            """)
        defer { sqlite3_finalize(prune) }
        try stepDone(prune)
    }

    /// Catalogued copies only; never a substitute for checking the NAS before deletion.
    public func retainedRecoveryCopySummary() throws -> (count: Int, bytes: Int64) {
        let query = try prepare("SELECT COUNT(*),COALESCE(SUM(bytes),0) FROM retained_recovery_copies")
        defer { sqlite3_finalize(query) }
        guard sqlite3_step(query) == SQLITE_ROW else { throw sqliteError() }
        return (Int(sqlite3_column_int64(query, 0)), sqlite3_column_int64(query, 1))
    }

    public func pendingKeepDownloadedActionIDs(limit: Int = 8) throws -> [String] {
        guard limit > 0 else { return [] }
        let statement = try prepare(
            """
            SELECT action.remote_id FROM pending_keep_downloaded_actions action
            LEFT JOIN availability_action_retry retry ON retry.kind='keep' AND retry.remote_id=action.remote_id
              AND retry.token=action.updated_at
            WHERE COALESCE(retry.next_attempt,0) <= CAST(strftime('%s','now') AS REAL)
            ORDER BY COALESCE(retry.last_attempt,0), action.updated_at LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(limit))
        var identifiers: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return identifiers }
            guard result == SQLITE_ROW,
                  let identifier = textColumn(statement, index: 0) else {
                throw sqliteError()
            }
            identifiers.append(identifier)
        }
    }

    public func completeKeepDownloadedAction(itemID: String) throws {
        let statement = try prepare(
            "DELETE FROM pending_keep_downloaded_actions WHERE remote_id = ?"
        )
        defer { sqlite3_finalize(statement) }
        bind(itemID, to: 1, in: statement)
        try stepDone(statement)
    }

    public func availabilityActionToken(itemID: String, kind: String) throws -> Double? {
        guard kind == "keep" || kind == "release" else { return nil }
        let table = kind == "keep" ? "pending_keep_downloaded_actions" : "pending_release_space_actions"
        let query = try prepare("SELECT updated_at FROM \(table) WHERE remote_id=?")
        defer { sqlite3_finalize(query) }
        bind(itemID, to: 1, in: query)
        return sqlite3_step(query) == SQLITE_ROW ? sqlite3_column_double(query, 0) : nil
    }

    /// Revalidate immediately before an asynchronous platform side effect.
    /// Stale is an ordinary item outcome, never cancellation of its worker.
    public func availabilityWorkIsCurrent(_ expected: RemoteDriveItem, actionID: String,
                                          kind: String, token: Double) throws -> Bool {
        guard kind == "keep" || kind == "release" else { return false }
        try execute("BEGIN DEFERRED")
        defer { try? execute("ROLLBACK") }
        guard try availabilityActionToken(itemID: actionID, kind: kind) == token,
              let current = try item(id: expected.id),
              current.availabilityPolicy == (kind == "keep" ? .keepDownloaded : .cloudOnly),
              current.relativePath == expected.relativePath, current.eTag == expected.eTag,
              current.cTag == expected.cTag, current.size == expected.size else { return false }
        if kind == "release", expected.id != actionID {
            guard try item(id: actionID)?.containsReleaseTarget(current) == true else { return false }
        }
        return true
    }

    /// Retry state never changes the request token. A newer user request ignores
    /// old backoff and cannot be deleted by an older in-flight completion.
    public func deferAvailabilityAction(itemID: String, kind: String, token: Double, failed: Bool, idleDelay: Int32 = 2) throws {
        guard kind == "keep" || kind == "release" else { return }
        let query = try prepare("""
            INSERT INTO availability_action_retry(kind,remote_id,token,last_attempt,next_attempt,attempts)
            VALUES(?,?,?,strftime('%s','now'),strftime('%s','now')+?,?)
            ON CONFLICT(kind,remote_id) DO UPDATE SET token=excluded.token,last_attempt=excluded.last_attempt,
                attempts=CASE WHEN token=excluded.token THEN MIN(6,attempts+excluded.attempts) ELSE excluded.attempts END,
                next_attempt=excluded.last_attempt+CASE WHEN excluded.attempts=0 THEN (excluded.next_attempt-excluded.last_attempt)
                    ELSE MIN(900,30*(1 << CASE WHEN token=excluded.token THEN MIN(attempts,5) ELSE 0 END)) END
            """)
        defer { sqlite3_finalize(query) }
        bind(kind, to: 1, in: query); bind(itemID, to: 2, in: query); sqlite3_bind_double(query, 3, token)
        sqlite3_bind_int(query, 4, failed ? 30 : max(2, idleDelay)); sqlite3_bind_int(query, 5, failed ? 1 : 0)
        try stepDone(query)
    }

    /// A download request only schedules materialization. Keep the user's
    /// action pending until the materialized-item snapshot confirms the file.
    public func deferKeepDownloadVerification(itemID: String, token: Double, after seconds: Int = 20) throws {
        let query = try prepare("""
            INSERT INTO availability_action_retry(kind,remote_id,token,last_attempt,next_attempt,attempts)
            VALUES('keep',?,?,strftime('%s','now'),strftime('%s','now')+?,0)
            ON CONFLICT(kind,remote_id) DO UPDATE SET token=excluded.token,
                last_attempt=excluded.last_attempt,next_attempt=excluded.next_attempt,attempts=0
            """)
        defer { sqlite3_finalize(query) }
        bind(itemID, to: 1, in: query); sqlite3_bind_double(query, 2, token)
        sqlite3_bind_int(query, 3, Int32(max(1, seconds)))
        try stepDone(query)
    }

    public func completeKeepDownloadedAction(itemID: String, token: Double) throws {
        let query = try prepare("DELETE FROM pending_keep_downloaded_actions WHERE remote_id=? AND updated_at=?")
        defer { sqlite3_finalize(query) }
        bind(itemID, to: 1, in: query); sqlite3_bind_double(query, 2, token); try stepDone(query)
    }

    /// Folder acceptance is not recursive download completion. Only retire the
    /// intent when all retained descendants have confirmed local presence and
    /// no queued directory discovery remains. Parent joins use the catalog index.
    public func completeVerifiedFolderDownload(itemID: String, token: Double) throws -> Bool {
        try execute("BEGIN IMMEDIATE")
        do {
            guard try availabilityActionToken(itemID: itemID, kind: "keep") == token,
                  let root = try item(id: itemID), root.isFolder,
                  root.availabilityPolicy == .keepDownloaded else {
                try execute("ROLLBACK"); return false
            }
            let query = try prepare("""
                WITH RECURSIVE subtree(id,is_folder,availability_policy,name) AS (
                    SELECT id,is_folder,availability_policy,name FROM remote_items WHERE id=?
                    UNION ALL
                    SELECT child.id,child.is_folder,child.availability_policy,child.name
                    FROM remote_items child JOIN subtree parent ON child.parent_id=parent.id
                )
                SELECT 1 FROM subtree item
                LEFT JOIN local_materialized_items local ON local.remote_id=item.id AND local.is_folder=0
                LEFT JOIN directory_discovery_queue discovery ON discovery.remote_id=item.id
                WHERE (item.is_folder=0 AND item.availability_policy='keep_downloaded' AND local.remote_id IS NULL
                       AND \(NASUploadPolicy.syncableFileSQL("item.name")))
                   OR (item.is_folder=1 AND discovery.status IS NOT NULL AND discovery.status<>'completed')
                LIMIT 1
                """)
            defer { sqlite3_finalize(query) }
            bind(itemID, to: 1, in: query)
            let result = sqlite3_step(query)
            guard result == SQLITE_ROW || result == SQLITE_DONE else { throw sqliteError() }
            if result == SQLITE_ROW { try execute("ROLLBACK"); return false }
            try completeKeepDownloadedAction(itemID: itemID, token: token)
            try execute("COMMIT"); return true
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Snapshot the requested scope once, preserving legacy checkpoints. Each
    /// subsequent batch uses the runnable-state index, never a subtree scan.
    func prepareReleaseQueue(itemID: String, token: Double) throws {
        let snapshotKey = "release-resident-snapshot:" + itemID
        let stamp = String(token)
        if try metadataValue(snapshotKey) == stamp { return }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try availabilityActionToken(itemID: itemID, kind: "release") == token else { throw CancellationError() }
            if try metadataValue(snapshotKey) == stamp { try execute("COMMIT"); return }
            guard let scope = try item(id: itemID) else { try execute("COMMIT"); return }
            // A pre-upload intent has no scope yet and must be retried after publication.
            // Carry existing protection and retry rows across a legacy queue conversion.
            let clear = try prepare("DELETE FROM release_work_items WHERE action_id=? AND (token!=? OR state NOT IN (1,3))")
            defer { sqlite3_finalize(clear) }
            bind(itemID, to: 1, in: clear); sqlite3_bind_double(clear, 2, token); try stepDone(clear)
            let action = try prepare("INSERT OR REPLACE INTO release_work_actions(action_id,token) VALUES(?,?)")
            defer { sqlite3_finalize(action) }
            bind(itemID, to: 1, in: action); sqlite3_bind_double(action, 2, token); try stepDone(action)
            // Enumerate resident IDs, never recursively expand a cloud directory.
            // A single explicit file can be requested before its residency event arrives.
            let candidates = scope.isFolder ? """
                SELECT item.id FROM local_materialized_items local CROSS JOIN remote_items item
                ON item.id=local.remote_id
                WHERE local.is_folder=0 AND item.is_folder=0 AND item.availability_policy='cloud_only'
                  AND (?='' OR instr(item.relative_path,? || '/')=1)
                """ : """
                SELECT id FROM remote_items WHERE id=? AND is_folder=0 AND availability_policy='cloud_only'
                """
            let seed = try prepare("""
                WITH candidates(id) AS (\(candidates))
                INSERT OR IGNORE INTO release_work_items(action_id,token,item_id,is_folder,depth,state,retry_at)
                SELECT ?,?,c.id,0,0,
                       CASE WHEN done.item_id IS NULL THEN 0 WHEN done.last_error IS NULL THEN 2
                            WHEN done.retry_at IS NULL THEN 3 ELSE 1 END,done.retry_at
                FROM candidates c LEFT JOIN availability_action_progress done
                ON done.action_id=? AND done.token=? AND done.item_id=c.id
                """)
            defer { sqlite3_finalize(seed) }
            let offset: Int32 = scope.isFolder ? 2 : 1
            if scope.isFolder {
                bind(scope.relativePath, to: 1, in: seed); bind(scope.relativePath, to: 2, in: seed)
            } else { bind(itemID, to: 1, in: seed) }
            bind(itemID, to: offset+1, in: seed); sqlite3_bind_double(seed, offset+2, token)
            bind(itemID, to: offset+3, in: seed); sqlite3_bind_double(seed, offset+4, token)
            try stepDone(seed)
            try setMetadata(snapshotKey, value: stamp)
            let counts = try prepare("""
                UPDATE release_work_actions SET
                    total=(SELECT COUNT(*) FROM release_work_items WHERE action_id=?),
                    completed=(SELECT COUNT(*) FROM release_work_items WHERE action_id=? AND state=2),
                    waiting=(SELECT COUNT(*) FROM release_work_items WHERE action_id=? AND state=1),
                    failed=(SELECT COUNT(*) FROM release_work_items WHERE action_id=? AND state=3)
                 WHERE action_id=? AND token=?
                """)
            for i in 1...5 { bind(itemID, to: Int32(i), in: counts) }
            sqlite3_bind_double(counts, 6, token); try stepDone(counts); sqlite3_finalize(counts)
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func releaseSpaceBatch(itemID: String, limit: Int = 32) throws -> (token: Double, ids: [String])? {
        guard let token = try availabilityActionToken(itemID: itemID, kind: "release") else { return nil }
        try prepareReleaseQueue(itemID: itemID, token: token)
        let promote = try prepare("""
            UPDATE release_work_items SET state=0
             WHERE action_id=? AND token=? AND state=1 AND retry_at<=strftime('%s','now')
            """)
        bind(itemID, to: 1, in: promote); sqlite3_bind_double(promote, 2, token)
        try stepDone(promote); sqlite3_finalize(promote)
        let query = try prepare("""
            SELECT item_id FROM release_work_items
             WHERE action_id=? AND token=? AND state=0
               AND (is_folder=0 OR NOT EXISTS (
                    SELECT 1 FROM release_work_items files WHERE files.action_id=? AND files.token=?
                     AND files.is_folder=0 AND files.state IN (0,1)))
             ORDER BY is_folder, depth DESC, item_id LIMIT ?
            """)
        defer { sqlite3_finalize(query) }
        bind(itemID, to: 1, in: query); sqlite3_bind_double(query, 2, token)
        bind(itemID, to: 3, in: query); sqlite3_bind_double(query, 4, token)
        sqlite3_bind_int(query, 5, Int32(max(0, limit)))
        var ids: [String] = []
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let id = textColumn(query, index: 0) else { throw sqliteError() }
            ids.append(id)
        }
        return (token, ids)
    }

    /// Current, structured blockers survive a finished action so an upload
    /// confirmation can revive only its affected file, never re-seed a subtree.
    public func releaseIssues(actionID: String? = nil, limit: Int = 256) throws -> [ReleaseIssue] {
        let query = try prepare("""
            SELECT issue.action_id,issue.item_id,issue.token,COALESCE(item.relative_path,'已移除项目'),
                   issue.reason,issue.error_domain,issue.error_code,issue.detail
              FROM release_issues issue LEFT JOIN remote_items item ON item.id=issue.item_id
              JOIN release_work_actions action ON action.action_id=issue.action_id AND action.token=issue.token
             WHERE (? IS NULL OR issue.action_id=?)
             ORDER BY issue.action_id,issue.item_id LIMIT ?
            """)
        defer { sqlite3_finalize(query) }
        bind(actionID, to: 1, in: query); bind(actionID, to: 2, in: query)
        sqlite3_bind_int(query, 3, Int32(max(0, limit)))
        var result: [ReleaseIssue] = []
        while sqlite3_step(query) == SQLITE_ROW {
            guard let action = textColumn(query, index: 0), let id = textColumn(query, index: 1),
                  let path = textColumn(query, index: 3), let reason = textColumn(query, index: 4),
                  let parsed = ReleaseIssueReason(rawValue: reason) else { continue }
            result.append(ReleaseIssue(actionID: action, itemID: id, token: sqlite3_column_double(query, 2),
                relativePath: path, reason: parsed, errorDomain: textColumn(query, index: 5) ?? "",
                errorCode: Int(sqlite3_column_int64(query, 6)), detail: textColumn(query, index: 7) ?? ""))
        }
        return result
    }

    public func legacyReleaseIssues(limit: Int = 64) throws -> [ReleaseIssue] {
        let query = try prepare("""
            SELECT progress.action_id,progress.item_id,progress.token,item.relative_path,progress.last_error
              FROM availability_action_progress progress
              JOIN remote_items item ON item.id=progress.item_id
              JOIN release_work_actions action ON action.action_id=progress.action_id AND action.token=progress.token
              LEFT JOIN release_issues issue ON issue.action_id=progress.action_id AND issue.item_id=progress.item_id AND issue.token=progress.token
             WHERE progress.last_error IS NOT NULL AND issue.item_id IS NULL
               AND item.availability_policy='cloud_only' LIMIT ?
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_int(query, 1, Int32(limit))
        var result: [ReleaseIssue] = []
        while sqlite3_step(query) == SQLITE_ROW {
            result.append(ReleaseIssue(actionID: textColumn(query, index: 0)!, itemID: textColumn(query, index: 1)!,
                token: sqlite3_column_double(query, 2), relativePath: textColumn(query, index: 3)!,
                reason: .legacy, detail: String((textColumn(query, index: 4) ?? "").prefix(1000))))
        }
        return result
    }

    func releaseIntentIsCurrent(_ issue: ReleaseIssue) throws -> Bool {
        // Check only the item's ancestor chain. A newer child pin/release or a
        // move outside the old root must not resurrect an obsolete intent.
        let query = try prepare("""
            WITH RECURSIVE ancestors(id,parent_id) AS (
                SELECT id,parent_id FROM remote_items WHERE id=? AND availability_policy='cloud_only'
                UNION ALL SELECT item.id,item.parent_id FROM remote_items item JOIN ancestors child ON item.id=child.parent_id
            ) SELECT 1 FROM release_work_actions action
              JOIN availability_overrides rule ON rule.remote_id=action.action_id
             WHERE action.action_id=? AND action.token=? AND rule.updated_at=? AND rule.policy='cloud_only'
               AND EXISTS(SELECT 1 FROM ancestors WHERE id=action.action_id)
               AND NOT EXISTS(SELECT 1 FROM availability_overrides newer JOIN ancestors ON ancestors.id=newer.remote_id WHERE newer.updated_at>?)
            """)
        defer { sqlite3_finalize(query) }
        bind(issue.itemID, to: 1, in: query); bind(issue.actionID, to: 2, in: query)
        for i in [3,4,5] { sqlite3_bind_double(query, Int32(i), issue.token) }
        return sqlite3_step(query) == SQLITE_ROW
    }

    @discardableResult public func recordReleaseIssue(_ issue: ReleaseIssue) throws -> Bool {
        guard try releaseIntentIsCurrent(issue) else { return false }
        let query = try prepare("""
            INSERT INTO release_issues VALUES(?,?,?,?,?,?,?)
            ON CONFLICT(action_id,item_id) DO UPDATE SET token=excluded.token,reason=excluded.reason,
                error_domain=excluded.error_domain,error_code=excluded.error_code,detail=excluded.detail
            """)
        defer { sqlite3_finalize(query) }
        bind(issue.actionID, to: 1, in: query); bind(issue.itemID, to: 2, in: query)
        sqlite3_bind_double(query, 3, issue.token); bind(issue.reason.rawValue, to: 4, in: query)
        bind(issue.errorDomain, to: 5, in: query); sqlite3_bind_int64(query, 6, Int64(issue.errorCode))
        bind(String(issue.detail.prefix(1500)), to: 7, in: query); try stepDone(query)
        return true
    }

    /// System pending is a durable wait, not an ordinary failure retry. This
    /// also adopts a legacy terminal row without resetting unrelated work.
    public func waitForSystemReleaseConfirmation(_ issue: ReleaseIssue) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            guard issue.reason == .uploadConfirmation, try recordReleaseIssue(issue) else {
                try execute("COMMIT"); return
            }
            try restoreReleaseAction(issue)
            let checkpoint = try prepare("""
                INSERT INTO availability_action_progress(action_id,item_id,token,last_error,retry_at,attempts)
                VALUES(?,?,?,?,NULL,0) ON CONFLICT(action_id,item_id) DO UPDATE SET
                    token=excluded.token,last_error=excluded.last_error,retry_at=NULL
                """)
            bind(issue.actionID, to: 1, in: checkpoint); bind(issue.itemID, to: 2, in: checkpoint)
            sqlite3_bind_double(checkpoint, 3, issue.token); bind(issue.reason.title, to: 4, in: checkpoint)
            try stepDone(checkpoint); sqlite3_finalize(checkpoint)
            let queue = try prepare("UPDATE release_work_items SET state=1,retry_at=NULL WHERE action_id=? AND item_id=? AND token=?")
            bind(issue.actionID, to: 1, in: queue); bind(issue.itemID, to: 2, in: queue); sqlite3_bind_double(queue, 3, issue.token)
            try stepDone(queue); sqlite3_finalize(queue)
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// A physical identity/link restriction is terminal for this attempt, not
    /// an upload wait. Keep the issue so condition changes can revive it.
    public func holdReleaseForProtection(_ issue: ReleaseIssue) throws {
        guard issue.reason == .hardLinksObserved || issue.reason == .pathIdentityMismatch else { return }
        if try releaseIssues(actionID: issue.actionID).contains(issue) {
            let query = try prepare("SELECT state FROM release_work_items WHERE action_id=? AND item_id=? AND token=?")
            defer { sqlite3_finalize(query) }
            bind(issue.actionID, to: 1, in: query); bind(issue.itemID, to: 2, in: query)
            sqlite3_bind_double(query, 3, issue.token)
            if sqlite3_step(query) != SQLITE_ROW || sqlite3_column_int(query, 0) == 3 { return }
        }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try recordReleaseIssue(issue) else { try execute("COMMIT"); return }
            try restoreReleaseAction(issue)
            let query = try prepare("UPDATE release_work_items SET state=3,retry_at=NULL WHERE action_id=? AND item_id=? AND token=?")
            bind(issue.actionID, to: 1, in: query); bind(issue.itemID, to: 2, in: query); sqlite3_bind_double(query, 3, issue.token)
            try stepDone(query); sqlite3_finalize(query)
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    @discardableResult public func retireSupersededReleaseIssues() throws -> Int {
        var retired = 0
        for issue in try releaseIssues(limit: Int(Int32.max)) where try !releaseIntentIsCurrent(issue) {
            if try availabilityActionToken(itemID: issue.actionID, kind: "release") == issue.token {
                // Accounting for an obsolete request; never publish local absence.
                try markReleased(actionID: issue.actionID, itemID: issue.itemID, token: issue.token)
            } else {
                let clear = try prepare("DELETE FROM release_issues WHERE action_id=? AND item_id=? AND token=?")
                bind(issue.actionID, to: 1, in: clear); bind(issue.itemID, to: 2, in: clear); sqlite3_bind_double(clear, 3, issue.token)
                try stepDone(clear); sqlite3_finalize(clear)
            }
            retired += 1
        }
        return retired
    }

    public func resumeProtectedRelease(_ issue: ReleaseIssue) throws {
        guard issue.reason == .hardLinksObserved || issue.reason == .pathIdentityMismatch else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try releaseIntentIsCurrent(issue) else { try execute("COMMIT"); return }
            try restoreReleaseAction(issue)
            let query = try prepare("UPDATE release_work_items SET state=0,retry_at=NULL WHERE action_id=? AND item_id=? AND token=?")
            bind(issue.actionID, to: 1, in: query); bind(issue.itemID, to: 2, in: query); sqlite3_bind_double(query, 3, issue.token)
            try stepDone(query); sqlite3_finalize(query)
            let budget = try prepare("UPDATE availability_action_progress SET attempts=0,retry_at=NULL WHERE action_id=? AND item_id=? AND token=?")
            bind(issue.actionID, to: 1, in: budget); bind(issue.itemID, to: 2, in: budget); sqlite3_bind_double(budget, 3, issue.token)
            try stepDone(budget); sqlite3_finalize(budget)
            let retry = try prepare("DELETE FROM availability_action_retry WHERE kind='release' AND remote_id=? AND token=?")
            bind(issue.actionID, to: 1, in: retry); sqlite3_bind_double(retry, 2, issue.token)
            try stepDone(retry); sqlite3_finalize(retry)
            _ = try recordReleaseIssue(ReleaseIssue(actionID: issue.actionID, itemID: issue.itemID, token: issue.token,
                relativePath: issue.relativePath, reason: .resuming, detail: "保护条件已解除，等待原生释放验证"))
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    func restoreReleaseAction(_ issue: ReleaseIssue) throws {
        let pending = try prepare("INSERT OR IGNORE INTO pending_release_space_actions(remote_id,updated_at) VALUES(?,?)")
        bind(issue.actionID, to: 1, in: pending); sqlite3_bind_double(pending, 2, issue.token)
        try stepDone(pending); sqlite3_finalize(pending)
        // Completed actions removed their queue rows. Their failed count is
        // retained; insert the old failed state then use the normal trigger.
        let seed = try prepare("""
            INSERT OR IGNORE INTO release_work_items(action_id,token,item_id,is_folder,depth,state)
            SELECT ?,?,id,is_folder,length(relative_path)-length(replace(relative_path,'/','')),3 FROM remote_items WHERE id=?
            """)
        bind(issue.actionID, to: 1, in: seed); sqlite3_bind_double(seed, 2, issue.token); bind(issue.itemID, to: 3, in: seed)
        try stepDone(seed); sqlite3_finalize(seed)
        let activity = try prepare("""
            INSERT INTO namespace_activity_history(id,kind,relative_path,status,started_at,updated_at,owner_pid)
            SELECT 'release:'||id,'release_space',relative_path,'active',?,strftime('%s','now'),0 FROM remote_items WHERE id=?
            ON CONFLICT(id) DO UPDATE SET status='active',updated_at=strftime('%s','now'),completed_at=NULL,error_message=NULL
            """)
        sqlite3_bind_double(activity, 1, issue.token); bind(issue.actionID, to: 2, in: activity)
        try stepDone(activity); sqlite3_finalize(activity)
    }

    /// Only a complete native snapshot may infer absence. A capped/failed read
    /// never unlocks eviction. Native evict remains the final safety gate.
    public func resumeSystemConfirmedReleases(pendingIDs: Set<String>, snapshotIsComplete: Bool) throws -> Int {
        _ = try retireSupersededReleaseIssues()
        guard snapshotIsComplete else { return 0 }
        var resumed = 0
        for issue in try releaseIssues(limit: Int(Int32.max)) where issue.reason == .uploadConfirmation && !pendingIDs.contains(issue.itemID) {
            try execute("BEGIN IMMEDIATE")
            do {
                guard try releaseIntentIsCurrent(issue) else {
                    if try availabilityActionToken(itemID: issue.actionID, kind: "release") == issue.token {
                        try markReleased(actionID: issue.actionID, itemID: issue.itemID, token: issue.token)
                    } else {
                        let clear = try prepare("DELETE FROM release_issues WHERE action_id=? AND item_id=? AND token=?")
                        bind(issue.actionID, to: 1, in: clear); bind(issue.itemID, to: 2, in: clear); sqlite3_bind_double(clear, 3, issue.token)
                        try stepDone(clear); sqlite3_finalize(clear)
                    }
                    try execute("COMMIT"); continue
                }
                try restoreReleaseAction(issue)
                let queue = try prepare("UPDATE release_work_items SET state=0,retry_at=NULL WHERE action_id=? AND item_id=? AND token=? AND state=1")
                bind(issue.actionID, to: 1, in: queue); bind(issue.itemID, to: 2, in: queue); sqlite3_bind_double(queue, 3, issue.token)
                try stepDone(queue); sqlite3_finalize(queue)
                resumed += Int(sqlite3_changes(connection))
                let update = try prepare("UPDATE release_issues SET reason='resuming' WHERE action_id=? AND item_id=? AND token=?")
                bind(issue.actionID, to: 1, in: update); bind(issue.itemID, to: 2, in: update); sqlite3_bind_double(update, 3, issue.token)
                try stepDone(update); sqlite3_finalize(update)
                let budget = try prepare("UPDATE availability_action_progress SET attempts=0 WHERE action_id=? AND item_id=? AND token=?")
                bind(issue.actionID, to: 1, in: budget); bind(issue.itemID, to: 2, in: budget); sqlite3_bind_double(budget, 3, issue.token)
                try stepDone(budget); sqlite3_finalize(budget)
                let retry = try prepare("DELETE FROM availability_action_retry WHERE kind='release' AND remote_id=? AND token=?")
                bind(issue.actionID, to: 1, in: retry); sqlite3_bind_double(retry, 2, issue.token)
                try stepDone(retry); sqlite3_finalize(retry)
                try execute("COMMIT")
            } catch { try? execute("ROLLBACK"); throw error }
        }
        return resumed
    }

    public func releaseProgress(actionID: String) throws -> ReleaseProgress? {
        let query = try prepare("""
            SELECT total,completed,waiting,failed,
                (SELECT MIN(retry_at) FROM release_work_items WHERE action_id=? AND state=1),
                EXISTS (SELECT 1 FROM release_work_items ready WHERE ready.action_id=action.action_id AND ready.state=0
                    AND (ready.is_folder=0 OR NOT EXISTS (SELECT 1 FROM release_work_items files
                        WHERE files.action_id=action.action_id AND files.is_folder=0 AND files.state IN (0,1))))
              FROM release_work_actions action WHERE action_id=?
                AND NOT EXISTS (SELECT 1 FROM pending_release_space_actions pending
                    WHERE pending.remote_id=action.action_id AND pending.updated_at!=action.token)
            """)
        defer { sqlite3_finalize(query) }
        bind(actionID, to: 1, in: query); bind(actionID, to: 2, in: query)
        guard sqlite3_step(query) == SQLITE_ROW else { return nil }
        var result = ReleaseProgress(total: Int(sqlite3_column_int64(query, 0)),
            completed: Int(sqlite3_column_int64(query, 1)), waiting: Int(sqlite3_column_int64(query, 2)),
            failed: Int(sqlite3_column_int64(query, 3)),
            nextRetry: sqlite3_column_type(query, 4) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(query, 4)),
            hasRunnable: sqlite3_column_int(query, 5) != 0)
        let waits = try prepare("SELECT COUNT(*) FROM release_issues issue JOIN release_work_items work ON work.action_id=issue.action_id AND work.item_id=issue.item_id AND work.token=issue.token WHERE issue.action_id=? AND issue.reason='uploadConfirmation' AND work.state=1")
        defer { sqlite3_finalize(waits) }
        bind(actionID, to: 1, in: waits)
        if sqlite3_step(waits) == SQLITE_ROW { result.awaitingSystem = Int(sqlite3_column_int64(waits, 0)) }
        return result
    }

    public func recordReleaseFailure(actionID: String, itemID: String, token: Double, error: String) throws {
        guard try availabilityActionToken(itemID: actionID, kind: "release") == token else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try availabilityActionToken(itemID: actionID, kind: "release") == token else { try execute("COMMIT"); return }
        // Attempts cap at 8 per request token (~45 minutes of backoff). A row
        // whose retry_at is NULL is terminal for that token: the file stops
        // being retried and is counted as a permanent failure so the whole
        // release action can converge instead of polling forever. A newer
        // user request carries a new token and starts over from attempt 1.
        let query = try prepare("""
            INSERT INTO availability_action_progress(action_id,item_id,token,last_error,retry_at,attempts)
            VALUES(?,?,?,?,strftime('%s','now')+30,1)
            ON CONFLICT(action_id,item_id) DO UPDATE SET token=excluded.token,last_error=excluded.last_error,
                attempts=CASE WHEN token=excluded.token THEN MIN(8,attempts+1) ELSE 1 END,
                retry_at=CASE WHEN token=excluded.token AND attempts+1>=8 THEN NULL
                    ELSE strftime('%s','now')+MIN(900,30*(1 << MIN(attempts,5))) END
            """)
        defer { sqlite3_finalize(query) }
        bind(actionID, to: 1, in: query); bind(itemID, to: 2, in: query)
        sqlite3_bind_double(query, 3, token); bind(error, to: 4, in: query); try stepDone(query)
        let activity = try prepare("""
            UPDATE namespace_activity_history SET updated_at=?, error_message=?
             WHERE id=? AND kind='release_space' AND status='active'
               AND EXISTS (SELECT 1 FROM pending_release_space_actions
                            WHERE remote_id=? AND updated_at=?)
            """)
        defer { sqlite3_finalize(activity) }
        sqlite3_bind_double(activity, 1, Date().timeIntervalSince1970)
        bind(String(error.prefix(500)), to: 2, in: activity)
        bind("release:" + actionID, to: 3, in: activity)
        bind(actionID, to: 4, in: activity)
        sqlite3_bind_double(activity, 5, token)
        try stepDone(activity)
        let queue = try prepare("""
            UPDATE release_work_items SET state=CASE WHEN
                (SELECT retry_at FROM availability_action_progress WHERE action_id=? AND item_id=?) IS NULL THEN 3 ELSE 1 END,
                retry_at=(SELECT retry_at FROM availability_action_progress WHERE action_id=? AND item_id=?)
             WHERE action_id=? AND item_id=? AND token=?
            """)
        defer { sqlite3_finalize(queue) }
        for i in [1,3,5] { bind(actionID, to: Int32(i), in: queue) }
        for i in [2,4,6] { bind(itemID, to: Int32(i), in: queue) }
        sqlite3_bind_double(queue, 7, token); try stepDone(queue)
        try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }

    }

    /// Terminal rows are files that exhausted their retries for this token:
    /// they failed, and retry_at IS NULL marks them as "done trying" so the
    /// action can complete while still reporting an explicit failure count.
    public func releaseSpaceTerminalFailureCount(actionID: String, token: Double) throws -> Int {
        let query = try prepare("""
            SELECT COUNT(*) FROM availability_action_progress progress
            JOIN remote_items item ON item.id=progress.item_id
            WHERE progress.action_id=? AND progress.token=? AND progress.last_error IS NOT NULL
              AND progress.retry_at IS NULL AND item.availability_policy='cloud_only'
            """)
        defer { sqlite3_finalize(query) }
        bind(actionID, to: 1, in: query); sqlite3_bind_double(query, 2, token)
        guard sqlite3_step(query) == SQLITE_ROW else { throw sqliteError() }
        return Int(sqlite3_column_int64(query, 0))
    }

    public func releaseSpaceIsComplete(itemID: String, token: Double) throws -> Bool {
        guard try availabilityActionToken(itemID: itemID, kind: "release") == token else { return false }
        try prepareReleaseQueue(itemID: itemID, token: token)
        // Only a snapshot seeded from a real scope may finish. Its work survives
        // deletion of the catalog row, unlike an intent waiting for first upload.
        guard try metadataValue("release-resident-snapshot:" + itemID) == String(token) else { return false }
        guard let progress = try releaseProgress(actionID: itemID) else { return false }
        return progress.completed + progress.failed == progress.total
    }

    public func markReleased(actionID: String, itemID: String, token: Double) throws {
        try markReleased(actionID: actionID, itemIDs: [itemID], token: token)
    }

    public func markReleased(actionID: String, itemIDs: [String], token: Double) throws {
        guard try availabilityActionToken(itemID: actionID, kind: "release") == token else { return }
        try execute("SAVEPOINT release_checkpoint")
        do {
            guard try availabilityActionToken(itemID: actionID, kind: "release") == token else { try execute("RELEASE release_checkpoint"); return }
            let query = try prepare("INSERT OR REPLACE INTO availability_action_progress(action_id,item_id,token) VALUES(?,?,?)")
            defer { sqlite3_finalize(query) }
            let queue = try prepare("UPDATE release_work_items SET state=2,retry_at=NULL WHERE action_id=? AND item_id=? AND token=? AND state!=2")
            defer { sqlite3_finalize(queue) }
            for itemID in itemIDs {
                sqlite3_reset(query); sqlite3_clear_bindings(query)
                bind(actionID, to: 1, in: query); bind(itemID, to: 2, in: query); sqlite3_bind_double(query, 3, token); try stepDone(query)
                sqlite3_reset(queue); sqlite3_clear_bindings(queue)
                bind(actionID, to: 1, in: queue); bind(itemID, to: 2, in: queue); sqlite3_bind_double(queue, 3, token); try stepDone(queue)
                let clear = try prepare("DELETE FROM release_issues WHERE action_id=? AND item_id=? AND token=?")
                bind(actionID, to: 1, in: clear); bind(itemID, to: 2, in: clear); sqlite3_bind_double(clear, 3, token)
                try stepDone(clear); sqlite3_finalize(clear)
            }
            let activity = try prepare("UPDATE namespace_activity_history SET updated_at=? WHERE id=? AND status='active'")
            defer { sqlite3_finalize(activity) }
            sqlite3_bind_double(activity, 1, Date().timeIntervalSince1970)
            bind("release:" + actionID, to: 2, in: activity); try stepDone(activity)
            try execute("RELEASE release_checkpoint")
        } catch { try? execute("ROLLBACK TO release_checkpoint"); try? execute("RELEASE release_checkpoint"); throw error }
    }

    /// Atomically publish verified physical absence and checkpoint the batch.
    /// A later download observation or policy request wins over an older probe.
    public func recordReleaseBatch(actionID: String, token: Double, verifiedIDs: [String],
                                   skippedIDs: [String], observationRevision: Int64, verifiedPaths: [String: String] = [:],
                                   verifiedItems: [String: RemoteDriveItem] = [:]) throws -> [String] {
        try execute("BEGIN IMMEDIATE")
        do {
            guard try availabilityActionToken(itemID: actionID, kind: "release") == token else {
                try execute("COMMIT"); return []
            }
            let check = try prepare("""
                SELECT availability_policy, COALESCE((SELECT revision FROM local_observations WHERE remote_id=?),0), relative_path
                  FROM remote_items WHERE id=?
                """)
            defer { sqlite3_finalize(check) }
            var verified: [String] = []
            var skipped: [String] = []
            for id in verifiedIDs {
                if let expected = verifiedItems[id], let current = try item(id: id),
                   (current.relativePath != expected.relativePath || current.size != expected.size
                    || current.eTag != expected.eTag || current.cTag != expected.cTag) { continue }
                sqlite3_reset(check); sqlite3_clear_bindings(check)
                bind(id, to: 1, in: check); bind(id, to: 2, in: check)
                let step = sqlite3_step(check)
                guard step == SQLITE_ROW || step == SQLITE_DONE else { throw sqliteError() }
                let policy = textColumn(check, index: 0)
                let currentPath = textColumn(check, index: 2)
                if let expectedPath = verifiedPaths[id], step == SQLITE_ROW, currentPath != expectedPath { continue }
                if step == SQLITE_DONE || policy != AvailabilityPolicy.cloudOnly.rawValue {
                    skipped.append(id)
                } else if sqlite3_column_int64(check, 1) <= observationRevision { verified.append(id) }
            }
            for id in skippedIDs {
                let current = try item(id: id)
                if current == nil || current?.availabilityPolicy != .cloudOnly || current?.isFolder == true { skipped.append(id) }
            }
            let changed = try recordVerifiedLocalPresence(verified, present: false, now: Date())
            try markReleased(actionID: actionID, itemIDs: verified + skipped, token: token)
            try execute("COMMIT")
            return changed
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func completeReleaseSpaceAction(itemID: String, token: Double) throws {
        try finishReleaseSpaceAction(itemID: itemID, token: token, failureCount: 0)
    }

    @discardableResult
    public func finishReleaseSpaceAction(itemID: String, token: Double, failureCount: Int, onlyIfDeleted: Bool = false) throws -> Bool {
        try execute("BEGIN IMMEDIATE")
        do {
            if onlyIfDeleted {
                let work = try prepare("SELECT 1 FROM release_work_items WHERE action_id=? AND token=? LIMIT 1")
                defer { sqlite3_finalize(work) }
                bind(itemID, to: 1, in: work)
                sqlite3_bind_double(work, 2, token)
                guard try availabilityActionToken(itemID: itemID, kind: "release") == token,
                      try item(id: itemID) == nil, try hasCommittedDeletion(itemID: itemID),
                      sqlite3_step(work) == SQLITE_DONE else {
                    try execute("COMMIT")
                    return false
                }
                if let deleted = try kernelObject(itemID: itemID) {
                    let activity = try prepare("""
                        INSERT OR IGNORE INTO namespace_activity_history(id,kind,relative_path,status,started_at,updated_at,owner_pid)
                        VALUES(?, 'release_space', ?, 'active', ?, ?, 0)
                        """)
                    defer { sqlite3_finalize(activity) }
                    bind("release:" + itemID, to: 1, in: activity)
                    bind(deleted.item.relativePath, to: 2, in: activity)
                    sqlite3_bind_double(activity, 3, token)
                    sqlite3_bind_double(activity, 4, token)
                    try stepDone(activity)
                }
            }
            let legacyActivity = try prepare("""
                INSERT OR IGNORE INTO namespace_activity_history(
                    id, kind, relative_path, previous_path, status,
                    started_at, updated_at, completed_at, error_message, owner_pid
                )
                SELECT 'release:' || action.remote_id, 'release_space', item.relative_path,
                       NULL, 'active', action.updated_at, action.updated_at, NULL, NULL, 0
                  FROM pending_release_space_actions action
                  JOIN remote_items item ON item.id = action.remote_id
                 WHERE action.remote_id = ? AND action.updated_at = ?
                """)
            bind(itemID, to: 1, in: legacyActivity)
            sqlite3_bind_double(legacyActivity, 2, token)
            try stepDone(legacyActivity)
            sqlite3_finalize(legacyActivity)
            let query = try prepare("DELETE FROM pending_release_space_actions WHERE remote_id = ? AND updated_at = ?")
            bind(itemID, to: 1, in: query)
            sqlite3_bind_double(query, 2, token)
            try stepDone(query)
            sqlite3_finalize(query)
            if sqlite3_changes(connection) > 0 {
                let activity = try prepare("""
                    UPDATE namespace_activity_history
                       SET status = ?, updated_at = ?, completed_at = ?, error_message = ?
                     WHERE id = ? AND kind = 'release_space' AND status IN ('active', 'failed')
                    """)
                let now = Date().timeIntervalSince1970
                bind(failureCount == 0 ? "completed" : "failed", to: 1, in: activity)
                sqlite3_bind_double(activity, 2, now)
                sqlite3_bind_double(activity, 3, now)
                bind(failureCount == 0 ? nil : "\(failureCount) 个项目多次释放失败", to: 4, in: activity)
                bind("release:" + itemID, to: 5, in: activity)
                try stepDone(activity)
                sqlite3_finalize(activity)
                if failureCount == 0 {
                    let checkpoints = try prepare("DELETE FROM availability_action_progress WHERE action_id=? AND token=? AND last_error IS NULL")
                    defer { sqlite3_finalize(checkpoints) }
                    bind(itemID, to: 1, in: checkpoints)
                    sqlite3_bind_double(checkpoints, 2, token)
                    try stepDone(checkpoints)
                    let clearIssues = try prepare("DELETE FROM release_issues WHERE action_id = ?")
                    bind(itemID, to: 1, in: clearIssues)
                    try stepDone(clearIssues)
                    sqlite3_finalize(clearIssues)
                }
            }
            try execute("COMMIT")
            return true
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func pendingReleaseSpaceActionIDs(limit: Int = 8) throws -> [String] {
        guard limit > 0 else { return [] }
        let statement = try prepare(
            """
            SELECT action.remote_id FROM pending_release_space_actions action
            LEFT JOIN availability_action_retry retry ON retry.kind='release' AND retry.remote_id=action.remote_id
              AND retry.token=action.updated_at
            WHERE COALESCE(retry.next_attempt,0) <= CAST(strftime('%s','now') AS REAL)
            ORDER BY COALESCE(retry.last_attempt,0), action.updated_at LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(limit))
        var identifiers: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return identifiers }
            guard result == SQLITE_ROW,
                  let identifier = textColumn(statement, index: 0) else {
                throw sqliteError()
            }
            identifiers.append(identifier)
        }
    }

    public func completeReleaseSpaceAction(itemID: String) throws {
        let statement = try prepare(
            "DELETE FROM pending_release_space_actions WHERE remote_id = ?"
        )
        defer { sqlite3_finalize(statement) }
        bind(itemID, to: 1, in: statement)
        try stepDone(statement)
    }

    public func needsFolderContentVersionMigration(itemID: String) throws -> Bool {
        let statement = try prepare(
            "SELECT 1 FROM folder_content_version_migrations WHERE remote_id = ? LIMIT 1"
        )
        defer { sqlite3_finalize(statement) }
        bind(itemID, to: 1, in: statement)
        return sqlite3_step(statement) != SQLITE_ROW
    }

    public func completeFolderContentVersionMigration(
        itemID: String,
        completedAt: Date = Date()
    ) throws {
        let statement = try prepare(
            """
            INSERT INTO folder_content_version_migrations(remote_id, completed_at)
            VALUES (?, ?)
            ON CONFLICT(remote_id) DO UPDATE SET completed_at=excluded.completed_at
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(itemID, to: 1, in: statement)
        sqlite3_bind_double(statement, 2, completedAt.timeIntervalSince1970)
        try stepDone(statement)
    }

    /// Restores intent into an inactive fresh catalog. It schedules no download
    /// or eviction: physical residency is preserved independently by reimport.
    public func restorePreparedAvailabilityRules(_ rules: [PreparedAvailabilityRule]) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            let oldActions = try prepare("SELECT 1 FROM availability_overrides UNION ALL SELECT 1 FROM pending_keep_downloaded_actions UNION ALL SELECT 1 FROM pending_release_space_actions LIMIT 1")
            defer { sqlite3_finalize(oldActions) }
            guard try kernelCatalogOwner() == nil,
                  sqlite3_step(oldActions) == SQLITE_DONE,
                  Set(rules.map(\.remoteID)).count == rules.count else { throw KernelCatalogError.invalidEvidence }
            for rule in rules {
                guard rule.updatedAt.isFinite, let item = try item(id: rule.remoteID),
                      item.relativePath == rule.expectedPath, !rule.recursive || item.isFolder else { throw KernelCatalogError.invalidEvidence }
                let insert = try prepare("INSERT INTO availability_overrides(remote_id,policy,recursive,updated_at) VALUES(?,?,?,?)")
                defer { sqlite3_finalize(insert) }
                bind(rule.remoteID, to: 1, in: insert); bind(rule.policy.rawValue, to: 2, in: insert)
                sqlite3_bind_int(insert, 3, rule.recursive ? 1 : 0); sqlite3_bind_double(insert, 4, rule.updatedAt)
                try stepDone(insert)
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func rebuildCatalogContext() throws -> RebuildCatalogContext? {
        try metadataValue("kernel-rebuild-context").map { try JSONDecoder().decode(RebuildCatalogContext.self, from: Data($0.utf8)) }
    }

    public func kernelRootVolume(owner: KernelCatalogOwner, receiptDigest: String) throws -> UUID? {
        guard try kernelCatalogOwner() == owner else { throw KernelCatalogError.wrongOwner }
        guard let saved = try metadataValue("kernel-root-volume:\(owner.ledgerID):\(receiptDigest)") else { return nil }
        guard let volume = UUID(uuidString: saved) else { throw KernelCatalogError.invalidEvidence }
        return volume
    }

    public func pinKernelRootVolume(_ volume: UUID, owner: KernelCatalogOwner, receiptDigest: String,
                                    permit: SyncWriterPermit) throws {
        guard permit.state.mode == .kernel else { throw KernelCatalogError.wrongOwner }
        try execute("BEGIN IMMEDIATE")
        do {
            if let existing = try kernelRootVolume(owner: owner, receiptDigest: receiptDigest) {
                guard existing == volume else { throw KernelCatalogError.conflictingProjection }
            } else {
                try setMetadata("kernel-root-volume:\(owner.ledgerID):\(receiptDigest)", value: volume.uuidString)
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    func validRebuildCursorPath(_ path: String) -> Bool {
        path.isEmpty || (path.utf8.count <= 4096 && !path.hasPrefix("/") && !path.contains("\0") &&
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." })
    }

    /// A scheduling hint only: losing or resetting it must never prove that an
    /// item was processed. The scan wraps and retries every held candidate.
    public func rebuildLocalCandidateCursor(context: RebuildCatalogContext, owner: KernelCatalogOwner,
                                            permit: SyncWriterPermit) throws -> String {
        guard permit.state.mode == .kernel, try kernelCatalogOwner() == owner, try rebuildCatalogContext() == context else { throw KernelCatalogError.wrongOwner }
        guard let raw = try metadataValue("kernel-rebuild-local-candidate-cursor"),
              let saved = try? JSONDecoder().decode(RebuildLocalCandidateCursor.self, from: Data(raw.utf8)),
              saved.context == context, saved.owner == owner, validRebuildCursorPath(saved.afterPath) else { return "" }
        return saved.afterPath
    }

    /// Advance only after the candidate was attempted. A stale concurrent
    /// worker cannot jump over another worker's checkpoint.
    public func checkpointRebuildLocalCandidateCursor(context: RebuildCatalogContext, owner: KernelCatalogOwner,
        permit: SyncWriterPermit, expected: String, next: String) throws -> Bool {
        guard validRebuildCursorPath(expected), validRebuildCursorPath(next) else { throw KernelCatalogError.invalidEvidence }
        try execute("BEGIN IMMEDIATE")
        do {
            let current = try rebuildLocalCandidateCursor(context: context, owner: owner, permit: permit)
            guard current.utf8.elementsEqual(expected.utf8) else { try execute("ROLLBACK"); return false }
            let cursor = RebuildLocalCandidateCursor(context: context, owner: owner, afterPath: next)
            try setMetadata("kernel-rebuild-local-candidate-cursor", value: String(decoding: try JSONEncoder().encode(cursor), as: UTF8.self))
            try execute("COMMIT"); return true
        } catch { try? execute("ROLLBACK"); throw error }
    }

    func validPreparedNativeResponse(_ value: PreparedRebuildNativeResponse) -> Bool {
        let tokens = [value.itemID, value.requestID, value.rootIdentity, value.localIdentity, value.generation]
        guard tokens.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 4096 && !$0.contains("\0") }),
              !value.localPath.isEmpty, validRebuildCursorPath(value.localPath),
              !value.isFolder || (!value.resident && value.generation == value.localIdentity) else { return false }
        func hash(_ value: String) -> Bool { value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
        if let revision = value.remoteRevision, !hash(revision) { return false }
        if value.resident {
            guard !value.isFolder, let revision = value.remoteRevision, let content = value.contentSHA256,
                  hash(revision), hash(content) else { return false }
        } else if value.contentSHA256 != nil { return false }
        return true
    }

    /// Save the evidence before replying to File Provider without making the
    /// object visible in enumeration or claiming that the reply was accepted.
    public func prepareRebuildNativeResponse(_ value: PreparedRebuildNativeResponse, item: RemoteDriveItem,
                                             context: RebuildCatalogContext, owner: KernelCatalogOwner,
                                             permit: SyncWriterPermit) throws {
        guard validPreparedNativeResponse(value), value.itemID == item.id, value.isFolder == item.isFolder else { throw KernelCatalogError.invalidEvidence }
        try execute("BEGIN IMMEDIATE")
        do {
            guard permit.state.mode == .kernel, try kernelCatalogOwner() == owner, try rebuildCatalogContext() == context,
                  try self.item(id: item.id) == item else { throw KernelCatalogError.wrongOwner }
            let pending = try prepare("SELECT 1 FROM rebuild_imports WHERE item_id=? AND epoch=? AND path=? AND claimed=0")
            defer { sqlite3_finalize(pending) }
            bind(item.id, to: 1, in: pending); bind(context.epoch, to: 2, in: pending); bind(item.relativePath, to: 3, in: pending)
            guard sqlite3_step(pending) == SQLITE_ROW else { throw KernelCatalogError.invalidEvidence }
            let rows = try prepare("SELECT request_id,root_identity,local_identity FROM rebuild_native_claims WHERE epoch=? AND item_id=?")
            defer { sqlite3_finalize(rows) }
            bind(context.epoch, to: 1, in: rows); bind(item.id, to: 2, in: rows)
            guard sqlite3_step(rows) == SQLITE_ROW, textColumn(rows, index: 0) == value.requestID,
                  textColumn(rows, index: 1) == value.rootIdentity, textColumn(rows, index: 2) == value.localIdentity else { throw KernelCatalogError.invalidEvidence }
            // A late callback must not replace evidence for an earlier reply.
            // Reconciliation of a changed generation needs its own explicit
            // retirement protocol; until then only exact retries are safe.
            if let previous = try preparedRebuildNativeResponse(itemID: item.id, context: context, owner: owner) {
                guard previous == value, previous.localPath.utf8.elementsEqual(value.localPath.utf8) else {
                    throw KernelCatalogError.conflictingProjection
                }
                try execute("COMMIT")
                return
            }
            let saved = StoredRebuildNativeResponse(context: context, owner: owner, response: value)
            try setMetadata("kernel-rebuild-native-ready:" + item.id, value: String(decoding: try JSONEncoder().encode(saved), as: UTF8.self))
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func preparedRebuildNativeResponse(itemID: String, context: RebuildCatalogContext,
                                              owner: KernelCatalogOwner) throws -> PreparedRebuildNativeResponse? {
        guard try kernelCatalogOwner() == owner, try rebuildCatalogContext() == context else { throw KernelCatalogError.wrongOwner }
        guard let raw = try metadataValue("kernel-rebuild-native-ready:" + itemID) else { return nil }
        let saved = try JSONDecoder().decode(StoredRebuildNativeResponse.self, from: Data(raw.utf8))
        guard saved.context == context, saved.owner == owner, saved.response.itemID == itemID,
              validPreparedNativeResponse(saved.response) else { throw KernelCatalogError.invalidEvidence }
        return saved.response
    }

    /// Record the real callback handoff, after invoking the system completion.
    /// A prepared but never delivered response cannot be confirmed in the
    /// background merely because the system happens to expose the same ID.
    public func markRebuildNativeResponseDelivered(itemID: String, requestID: String, context: RebuildCatalogContext,
                                                    owner: KernelCatalogOwner, permit: SyncWriterPermit) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            guard permit.state.mode == .kernel, try kernelCatalogOwner() == owner, try rebuildCatalogContext() == context,
                  let raw = try metadataValue("kernel-rebuild-native-ready:" + itemID) else { throw KernelCatalogError.wrongOwner }
            var saved = try JSONDecoder().decode(StoredRebuildNativeResponse.self, from: Data(raw.utf8))
            guard saved.context == context, saved.owner == owner, saved.response.itemID == itemID,
                  saved.response.requestID == requestID, validPreparedNativeResponse(saved.response) else { throw KernelCatalogError.invalidEvidence }
            saved.delivered = true
            try setMetadata("kernel-rebuild-native-ready:" + itemID, value: String(decoding: try JSONEncoder().encode(saved), as: UTF8.self))
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func deliveredRebuildNativeResponse(itemID: String, context: RebuildCatalogContext,
                                               owner: KernelCatalogOwner) throws -> PreparedRebuildNativeResponse? {
        guard let response = try preparedRebuildNativeResponse(itemID: itemID, context: context, owner: owner),
              let raw = try metadataValue("kernel-rebuild-native-ready:" + itemID) else { return nil }
        let saved = try JSONDecoder().decode(StoredRebuildNativeResponse.self, from: Data(raw.utf8))
        return saved.delivered ? response : nil
    }

    /// Publish only after the caller obtains a fresh system identity for the
    /// same local generation. The prepared response alone never grants claim.
    public func completeRebuildNativeResponse(_ expected: PreparedRebuildNativeResponse, item: RemoteDriveItem,
        context: RebuildCatalogContext, owner: KernelCatalogOwner, permit: SyncWriterPermit,
        observedNativeID: String, observedRootIdentity: String, observedLocalIdentity: String,
        observedGeneration: String) throws {
        guard permit.state.mode == .kernel, validPreparedNativeResponse(expected), expected.itemID == item.id,
              expected.isFolder == item.isFolder, observedNativeID == item.id,
              observedRootIdentity == expected.rootIdentity, observedLocalIdentity == expected.localIdentity,
              observedGeneration == expected.generation else { throw KernelCatalogError.invalidEvidence }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try self.item(id: item.id) == item,
                  let stored = try deliveredRebuildNativeResponse(itemID: item.id, context: context, owner: owner),
                  stored == expected, stored.localPath.utf8.elementsEqual(expected.localPath.utf8) else { throw KernelCatalogError.conflictingProjection }
            let reservation = try prepare("SELECT request_id,root_identity,local_identity FROM rebuild_native_claims WHERE epoch=? AND item_id=?")
            defer { sqlite3_finalize(reservation) }
            bind(context.epoch, to: 1, in: reservation); bind(item.id, to: 2, in: reservation)
            guard sqlite3_step(reservation) == SQLITE_ROW, textColumn(reservation, index: 0) == expected.requestID,
                  textColumn(reservation, index: 1) == expected.rootIdentity, textColumn(reservation, index: 2) == expected.localIdentity else { throw KernelCatalogError.invalidEvidence }
            let update = try prepare("UPDATE rebuild_imports SET claimed=1 WHERE item_id=? AND epoch=? AND path=? AND claimed=0")
            defer { sqlite3_finalize(update) }
            bind(item.id, to: 1, in: update); bind(context.epoch, to: 2, in: update); bind(item.relativePath, to: 3, in: update)
            try stepDone(update)
            guard sqlite3_changes(connection) == 1 else { throw KernelCatalogError.conflictingProjection }
            try appendRemoteChanges([item])
            if !expected.isFolder { _ = try recordVerifiedLocalPresence([item.id], present: expected.resident, now: Date()) }
            let remove = try prepare("DELETE FROM metadata WHERE key=?")
            defer { sqlite3_finalize(remove) }
            bind("kernel-rebuild-native-ready:" + item.id, to: 1, in: remove); try stepDone(remove)
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// An inactive catalog may contain a remote namespace before File Provider
    /// has associated the cached local data with it. Do not publish those IDs.
    public func prepareRebuildImport(_ context: RebuildCatalogContext, items: [PreparedRebuildItem]) throws {
        guard !context.epoch.isEmpty, !context.epoch.contains("\0"), context.sourceSHA256.count == 64,
              context.sourceSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              Set(items.map(\.id)).count == items.count else { throw KernelCatalogError.invalidEvidence }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try kernelCatalogOwner() == nil, try rebuildCatalogContext() == nil else { throw KernelCatalogError.wrongOwner }
            let insert = try prepare("INSERT INTO rebuild_imports(item_id,epoch,path,claimed) VALUES(?,?,?,0)")
            defer { sqlite3_finalize(insert) }
            for value in items {
                guard let row = try item(id: value.id), !row.isRoot, row.relativePath == value.path else { throw KernelCatalogError.invalidEvidence }
                sqlite3_reset(insert); sqlite3_clear_bindings(insert)
                bind(value.id, to: 1, in: insert); bind(context.epoch, to: 2, in: insert); bind(value.path, to: 3, in: insert)
                try stepDone(insert)
            }
            try setMetadata("kernel-rebuild-context", value: String(decoding: try JSONEncoder().encode(context), as: UTF8.self))
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func unclaimedRebuildItemIDs(_ ids: [String]) throws -> Set<String> {
        guard !ids.isEmpty, try rebuildCatalogContext() != nil else { return [] }
        var result = Set<String>()
        for offset in stride(from: 0, to: ids.count, by: 400) {
            let batch = Array(ids[offset..<min(offset + 400, ids.count)])
            let q = try prepare("SELECT item_id FROM rebuild_imports WHERE claimed=0 AND item_id IN (\(batch.map { _ in "?" }.joined(separator: ",")))")
            defer { sqlite3_finalize(q) }
            for (index, id) in batch.enumerated() { bind(id, to: Int32(index + 1), in: q) }
            while true {
                let step = sqlite3_step(q); if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, let id = textColumn(q, index: 0) else { throw sqliteError() }
                result.insert(id)
            }
        }
        return result
    }

    /// A missing import row is not evidence that a rebuild item was claimed.
    public func isClaimedRebuildItem(id: String, epoch: String, path: String) throws -> Bool {
        let q = try prepare("SELECT claimed FROM rebuild_imports WHERE item_id=? AND epoch=? AND path=?")
        defer { sqlite3_finalize(q) }
        bind(id, to: 1, in: q); bind(epoch, to: 2, in: q); bind(path, to: 3, in: q)
        let step = sqlite3_step(q)
        if step == SQLITE_DONE { return false }
        guard step == SQLITE_ROW else { throw sqliteError() }
        return sqlite3_column_int(q, 0) == 1
    }

    /// The caller has independently verified the current native identity,
    /// local body and committed deletion receipt. Reissue an already
    /// projected tombstone that was hidden while this item was unclaimed.
    /// This does not claim the item or fabricate a native acknowledgement.
    public func releaseVerifiedHiddenRebuildDeletion(_ expected: KernelCatalogObject, context: RebuildCatalogContext,
                                                     owner: KernelCatalogOwner, permit: SyncWriterPermit) throws {
        guard permit.state.mode == .kernel, expected.owner == owner, expected.sequence > 0,
              expected.operationID != nil, expected.item.isDeleted, !expected.item.isRoot else { throw KernelCatalogError.invalidEvidence }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try kernelCatalogOwner() == owner, try rebuildCatalogContext() == context,
                  try kernelObject(itemID: expected.item.id) == expected,
                  try item(id: expected.item.id) == nil else { throw KernelCatalogError.conflictingProjection }
            let q = try prepare("SELECT path FROM rebuild_imports WHERE item_id=? AND epoch=? AND claimed=0")
            defer { sqlite3_finalize(q) }
            bind(expected.item.id, to: 1, in: q); bind(context.epoch, to: 2, in: q)
            guard sqlite3_step(q) == SQLITE_ROW, textColumn(q, index: 0) == expected.item.relativePath else { throw KernelCatalogError.invalidEvidence }
            let key = "kernel-rebuild-deletion-release:" + expected.item.id
            let value = try String(decoding: JSONEncoder().encode(expected), as: UTF8.self)
            if let existing = try metadataValue(key) {
                guard try JSONDecoder().decode(KernelCatalogObject.self, from: Data(existing.utf8)) == expected else { throw KernelCatalogError.conflictingProjection }
            } else {
                try setMetadata(key, value: value)
                try appendRemoteChanges([expected.item])
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Return only unclaimed tombstones whose exact projected state was
    /// explicitly released. A normal hidden item remains hidden.
    public func releasedHiddenRebuildDeletionIDs(_ ids: [String]) throws -> Set<String> {
        let hidden = try unclaimedRebuildItemIDs(ids)
        guard !hidden.isEmpty, let owner = try kernelCatalogOwner(), let context = try rebuildCatalogContext() else { return [] }
        var result = Set<String>()
        for id in hidden {
            guard let raw = try metadataValue("kernel-rebuild-deletion-release:" + id),
                  let released = try? JSONDecoder().decode(KernelCatalogObject.self, from: Data(raw.utf8)),
                  released.owner == owner, released.sequence > 0, released.operationID != nil, released.item.isDeleted,
                  released.item.id == id, try kernelObject(itemID: id) == released,
                  try item(id: id) == nil else { continue }
            let q = try prepare("SELECT path FROM rebuild_imports WHERE item_id=? AND epoch=? AND claimed=0")
            bind(id, to: 1, in: q); bind(context.epoch, to: 2, in: q)
            let step = sqlite3_step(q)
            let path = step == SQLITE_ROW ? textColumn(q, index: 0) : nil
            sqlite3_finalize(q)
            guard step == SQLITE_ROW || step == SQLITE_DONE else { throw sqliteError() }
            if path == released.item.relativePath { result.insert(id) }
        }
        return result
    }

    /// Reserve a one-to-one relationship before returning an existing remote
    /// ID to a native create callback. Apple can retry a request, but two
    /// distinct native requests must never be told they own the same object.
    /// Legacy claims without this evidence are held for reconciliation.
    public func reserveRebuildNativeClaim(_ expected: RemoteDriveItem, context: RebuildCatalogContext,
                                          owner: KernelCatalogOwner, permit: SyncWriterPermit,
                                          requestID: String, rootIdentity: String, localIdentity: String,
                                          verifiedLegacyAdoption: Bool = false) throws {
        guard permit.state.mode == .kernel, !expected.isRoot,
              [requestID, rootIdentity, localIdentity].allSatisfy({ !$0.isEmpty && $0.utf8.count <= 4096 && !$0.contains("\0") }) else { throw KernelCatalogError.invalidEvidence }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try kernelCatalogOwner() == owner, try rebuildCatalogContext() == context,
                  try item(id: expected.id) == expected else { throw KernelCatalogError.conflictingProjection }
            let row = try prepare("SELECT claimed FROM rebuild_imports WHERE item_id=? AND epoch=? AND path=?")
            defer { sqlite3_finalize(row) }
            bind(expected.id, to: 1, in: row); bind(context.epoch, to: 2, in: row); bind(expected.relativePath, to: 3, in: row)
            guard sqlite3_step(row) == SQLITE_ROW else { throw KernelCatalogError.invalidEvidence }
            let claimed = sqlite3_column_int(row, 0) != 0
            let previous = try prepare("SELECT item_id,request_id,root_identity,local_identity FROM rebuild_native_claims WHERE epoch=? AND (item_id=? OR request_id=?)")
            defer { sqlite3_finalize(previous) }
            bind(context.epoch, to: 1, in: previous); bind(expected.id, to: 2, in: previous); bind(requestID, to: 3, in: previous)
            var count = 0
            while true {
                let result = sqlite3_step(previous)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else { throw sqliteError() }
                count += 1
                guard textColumn(previous, index: 0) == expected.id, textColumn(previous, index: 1) == requestID,
                      textColumn(previous, index: 2) == rootIdentity, textColumn(previous, index: 3) == localIdentity else { throw KernelCatalogError.conflictingProjection }
            }
            guard count <= 1 else { throw KernelCatalogError.conflictingProjection }
            if count == 0 {
                guard !claimed || verifiedLegacyAdoption else { throw KernelCatalogError.conflictingProjection }
                let insert = try prepare("INSERT INTO rebuild_native_claims(epoch,item_id,request_id,root_identity,local_identity) VALUES(?,?,?,?,?)")
                defer { sqlite3_finalize(insert) }
                bind(context.epoch, to: 1, in: insert); bind(expected.id, to: 2, in: insert); bind(requestID, to: 3, in: insert)
                bind(rootIdentity, to: 4, in: insert); bind(localIdentity, to: 5, in: insert); try stepDone(insert)
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Releases namespace visibility only. This is not a content/native ACK.
    public func claimedRebuildItems(afterID: String = "", limit: Int = 256) throws -> [RemoteDriveItem] {
        guard (1...1024).contains(limit) else { throw KernelCatalogError.invalidEvidence }
        let q = try prepare("SELECT item_id FROM rebuild_imports WHERE claimed=1 AND item_id>? ORDER BY item_id LIMIT ?")
        defer { sqlite3_finalize(q) }; bind(afterID, to: 1, in: q); sqlite3_bind_int64(q, 2, Int64(limit))
        var values: [RemoteDriveItem] = []
        while true {
            let step = sqlite3_step(q); if step == SQLITE_DONE { return values }
            guard step == SQLITE_ROW, let id = textColumn(q, index: 0), let value = try item(id: id) else { throw sqliteError() }
            values.append(value)
        }
    }

    /// Select parents for system-driven reimport, not objects to claim. The
    /// cursor makes a blocked subtree unable to monopolize the scheduler.
    /// A child or non-root parent without the exact epoch/path marker is not
    /// evidence of a safe migration candidate.
    public func rebuildDirectoriesNeedingImport(context: RebuildCatalogContext, afterID: String = "", limit: Int = 32) throws -> [RemoteDriveItem] {
        guard (1...256).contains(limit), try rebuildCatalogContext() == context else { throw KernelCatalogError.invalidEvidence }
        let q = try prepare("""
            SELECT p.id FROM remote_items p
            LEFT JOIN rebuild_imports pr ON pr.item_id=p.id
            WHERE p.is_folder=1 AND p.id>?
              AND (p.is_root=1 OR (pr.epoch=? AND pr.claimed=1 AND pr.path=p.relative_path))
              AND EXISTS (
                SELECT 1 FROM remote_items c JOIN rebuild_imports cr ON cr.item_id=c.id
                WHERE c.parent_id=p.id AND cr.epoch=? AND cr.claimed=0 AND cr.path=c.relative_path
              ) ORDER BY p.id LIMIT ?
            """)
        defer { sqlite3_finalize(q) }
        bind(afterID, to: 1, in: q); bind(context.epoch, to: 2, in: q)
        bind(context.epoch, to: 3, in: q); sqlite3_bind_int64(q, 4, Int64(limit))
        var result: [RemoteDriveItem] = []
        while true {
            let step = sqlite3_step(q)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW, let id = textColumn(q, index: 0), let item = try item(id: id) else { throw sqliteError() }
            result.append(item)
        }
    }

    /// Only a genuine native callback can create a reservation. This query
    /// selects existing, still-hidden objects for remote baseline preparation;
    /// it does not claim them or infer native ownership from their paths.
    public func reservedRebuildItemsNeedingBaseline(context: RebuildCatalogContext, afterID: String = "", limit: Int = 16) throws -> [RemoteDriveItem] {
        guard (1...128).contains(limit), try rebuildCatalogContext() == context else { throw KernelCatalogError.invalidEvidence }
        let q = try prepare("""
            SELECT i.id FROM rebuild_native_claims n
            JOIN rebuild_imports r ON r.item_id=n.item_id AND r.epoch=n.epoch
            JOIN remote_items i ON i.id=r.item_id AND i.relative_path=r.path
            JOIN remote_items p ON p.id=i.parent_id AND p.is_folder=1
            LEFT JOIN rebuild_imports pr ON pr.item_id=p.id
            WHERE n.epoch=? AND r.claimed=0 AND i.id>?
              AND (p.is_root=1 OR (pr.epoch=n.epoch AND pr.claimed=1 AND pr.path=p.relative_path))
            ORDER BY i.id LIMIT ?
            """)
        defer { sqlite3_finalize(q) }
        bind(context.epoch, to: 1, in: q); bind(afterID, to: 2, in: q); sqlite3_bind_int64(q, 3, Int64(limit))
        var result: [RemoteDriveItem] = []
        while true {
            let step = sqlite3_step(q)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW, let id = textColumn(q, index: 0), let item = try item(id: id) else { throw sqliteError() }
            result.append(item)
        }
    }

    public func claimRebuildItem(_ expected: RemoteDriveItem, context: RebuildCatalogContext,
                                 owner: KernelCatalogOwner, permit: SyncWriterPermit, resident: Bool? = nil) throws {
        guard permit.state.mode == .kernel, !expected.isRoot else { throw KernelCatalogError.wrongOwner }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try kernelCatalogOwner() == owner, try rebuildCatalogContext() == context,
                  try item(id: expected.id) == expected else { throw KernelCatalogError.conflictingProjection }
            let update = try prepare("UPDATE rebuild_imports SET claimed=1 WHERE item_id=? AND epoch=? AND path=? AND claimed=0")
            defer { sqlite3_finalize(update) }
            bind(expected.id, to: 1, in: update); bind(context.epoch, to: 2, in: update); bind(expected.relativePath, to: 3, in: update)
            try stepDone(update)
            if sqlite3_changes(connection) != 0 { try appendRemoteChanges([expected]) }
            if let resident, !expected.isFolder {
                _ = try recordVerifiedLocalPresence([expected.id], present: resident, now: Date())
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Finish a verified two-version reimport as one catalog transaction.
    /// The caller must first recheck the native ID and physical identity at
    /// the conflict path, absence/ownership at the original path, the NAS
    /// original and the committed conflict receipt. This transaction only
    /// publishes visibility and transfers the existing callback reservation.
    public func completeRebuildConflictHandoff(original: KernelCatalogObject, conflict: KernelCatalogObject,
        context: RebuildCatalogContext, owner: KernelCatalogOwner, permit: SyncWriterPermit,
        requestID: String, rootIdentity: String, localIdentity: String) throws {
        guard permit.state.mode == .kernel, original.owner == owner, conflict.owner == owner,
              !original.item.isRoot, !original.item.isFolder, !original.item.isDeleted,
              !conflict.item.isRoot, !conflict.item.isFolder, !conflict.item.isDeleted,
              original.item.id != conflict.item.id, original.item.parentID == conflict.item.parentID,
              original.item.relativePath != conflict.item.relativePath,
              let oldSHA = original.sha256, let newSHA = conflict.sha256, oldSHA != newSHA,
              conflict.sequence > 0, conflict.operationID != nil,
              [requestID, rootIdentity, localIdentity].allSatisfy({ !$0.isEmpty && $0.utf8.count <= 4096 && !$0.contains("\0") }) else { throw KernelCatalogError.invalidEvidence }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try kernelCatalogOwner() == owner, try rebuildCatalogContext() == context,
                  try kernelObject(itemID: original.item.id) == original, try kernelObject(itemID: conflict.item.id) == conflict,
                  try item(id: original.item.id) == original.item, try item(id: conflict.item.id) == conflict.item else { throw KernelCatalogError.conflictingProjection }
            let rows = try prepare("SELECT item_id,path,claimed FROM rebuild_imports WHERE epoch=? AND item_id IN (?,?)")
            defer { sqlite3_finalize(rows) }
            bind(context.epoch, to: 1, in: rows); bind(original.item.id, to: 2, in: rows); bind(conflict.item.id, to: 3, in: rows)
            var claimed: [String: Bool] = [:]
            while true {
                let result = sqlite3_step(rows); if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW, let id = textColumn(rows, index: 0), let path = textColumn(rows, index: 1),
                      path == (id == original.item.id ? original.item.relativePath : conflict.item.relativePath) else { throw KernelCatalogError.invalidEvidence }
                claimed[id] = sqlite3_column_int(rows, 2) != 0
            }
            guard claimed.count == 2, let oldClaimed = claimed[original.item.id], let newClaimed = claimed[conflict.item.id],
                  oldClaimed == newClaimed else { throw KernelCatalogError.invalidEvidence }
            let reservation = try prepare("SELECT item_id,request_id,root_identity,local_identity FROM rebuild_native_claims WHERE epoch=? AND (item_id IN (?,?) OR request_id=?)")
            defer { sqlite3_finalize(reservation) }
            bind(context.epoch, to: 1, in: reservation); bind(original.item.id, to: 2, in: reservation)
            bind(conflict.item.id, to: 3, in: reservation); bind(requestID, to: 4, in: reservation)
            guard sqlite3_step(reservation) == SQLITE_ROW,
                  textColumn(reservation, index: 0) == (oldClaimed ? conflict.item.id : original.item.id),
                  textColumn(reservation, index: 1) == requestID, textColumn(reservation, index: 2) == rootIdentity,
                  textColumn(reservation, index: 3) == localIdentity, sqlite3_step(reservation) == SQLITE_DONE else { throw KernelCatalogError.conflictingProjection }
            if !oldClaimed {
                let move = try prepare("UPDATE rebuild_native_claims SET item_id=? WHERE epoch=? AND item_id=? AND request_id=? AND root_identity=? AND local_identity=?")
                defer { sqlite3_finalize(move) }
                bind(conflict.item.id, to: 1, in: move); bind(context.epoch, to: 2, in: move); bind(original.item.id, to: 3, in: move)
                bind(requestID, to: 4, in: move); bind(rootIdentity, to: 5, in: move); bind(localIdentity, to: 6, in: move)
                try stepDone(move); guard sqlite3_changes(connection) == 1 else { throw KernelCatalogError.conflictingProjection }
                let update = try prepare("UPDATE rebuild_imports SET claimed=1 WHERE epoch=? AND item_id IN (?,?) AND claimed=0")
                defer { sqlite3_finalize(update) }
                bind(context.epoch, to: 1, in: update); bind(original.item.id, to: 2, in: update); bind(conflict.item.id, to: 3, in: update)
                try stepDone(update); guard sqlite3_changes(connection) == 2 else { throw KernelCatalogError.conflictingProjection }
                _ = try recordVerifiedLocalPresence([conflict.item.id], present: true, now: Date())
                try appendRemoteChanges([original.item, conflict.item])
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Restores a freshly created local-only item's original intent without
    /// replaying eviction/hydration actions. New user changes win the row CAS.
    public func restoreRebuildCreatedPolicy(_ expected: RemoteDriveItem, policy: AvailabilityPolicy,
        rule: PreparedAvailabilityRule?, context: RebuildCatalogContext, owner: KernelCatalogOwner,
        permit: SyncWriterPermit, resident: Bool = true) throws -> RemoteDriveItem {
        guard permit.state.mode == .kernel else { throw KernelCatalogError.wrongOwner }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try kernelCatalogOwner() == owner, try rebuildCatalogContext() == context,
                  let state = try kernelObject(itemID: expected.id), state.owner == owner, state.sequence > 0,
                  state.operationID != nil, !expected.isDeleted, !expected.isRoot,
                  try item(id: expected.id) == expected else { throw KernelCatalogError.conflictingProjection }
            if let rule {
                guard rule.remoteID == expected.id, rule.expectedPath == expected.relativePath, rule.policy == policy,
                      rule.updatedAt.isFinite, !rule.recursive || expected.isFolder else { throw KernelCatalogError.invalidEvidence }
                let insert = try prepare("INSERT OR IGNORE INTO availability_overrides(remote_id,policy,recursive,updated_at) VALUES(?,?,?,?)")
                defer { sqlite3_finalize(insert) }
                bind(rule.remoteID, to: 1, in: insert); bind(policy.rawValue, to: 2, in: insert)
                sqlite3_bind_int(insert, 3, rule.recursive ? 1 : 0); sqlite3_bind_double(insert, 4, rule.updatedAt)
                try stepDone(insert)
                let check = try prepare("SELECT policy,recursive,updated_at FROM availability_overrides WHERE remote_id=?")
                defer { sqlite3_finalize(check) }; bind(rule.remoteID, to: 1, in: check)
                guard sqlite3_step(check) == SQLITE_ROW, textColumn(check, index: 0) == policy.rawValue,
                      (sqlite3_column_int(check, 1) != 0) == rule.recursive,
                      sqlite3_column_double(check, 2) == rule.updatedAt else { throw KernelCatalogError.conflictingProjection }
            }
            let effective = expected.applying(policy: policy)
            try writeKernelItem(effective); try saveKernelObject(state.replacing(item: effective))
            if !expected.isFolder { _ = try recordVerifiedLocalPresence([expected.id], present: resident, now: Date()) }
            if effective != expected { try appendRemoteChanges([effective]) }
            try execute("COMMIT"); return effective
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func setUserAvailabilityPolicy(
        itemIDs: [String],
        policy: AvailabilityPolicy,
        updatedAt: Date = Date()
    ) throws {
        guard !itemIDs.isEmpty else { return }
        let select = try prepare(
            "SELECT is_folder, relative_path FROM remote_items WHERE id = ? AND is_root = 0"
        )
        defer { sqlite3_finalize(select) }
        let upsertOverride = try prepare(
            """
            INSERT INTO availability_overrides(remote_id, policy, recursive, updated_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(remote_id) DO UPDATE SET
                policy=excluded.policy,
                recursive=excluded.recursive,
                updated_at=excluded.updated_at
            """
        )
        defer { sqlite3_finalize(upsertOverride) }
        let removePendingKeepSubtree = try prepare("DELETE FROM pending_keep_downloaded_actions WHERE remote_id = ?")
        defer { sqlite3_finalize(removePendingKeepSubtree) }
        let upsertPendingKeep = try prepare(
            """
            INSERT INTO pending_keep_downloaded_actions(remote_id, updated_at)
            VALUES (?, ?)
            ON CONFLICT(remote_id) DO UPDATE SET updated_at=excluded.updated_at
            """
        )
        defer { sqlite3_finalize(upsertPendingKeep) }
        let removePendingReleaseSubtree = try prepare("DELETE FROM pending_release_space_actions WHERE remote_id = ?")
        defer { sqlite3_finalize(removePendingReleaseSubtree) }
        let upsertPendingRelease = try prepare(
            """
            INSERT INTO pending_release_space_actions(remote_id, updated_at)
            VALUES (?, ?)
            ON CONFLICT(remote_id) DO UPDATE SET updated_at=excluded.updated_at
            """
        )
        defer { sqlite3_finalize(upsertPendingRelease) }
        let updateSubtree = try prepare(
            """
            WITH RECURSIVE subtree(id) AS (
                SELECT ?
                UNION ALL
                SELECT item.id
                  FROM remote_items item
                  JOIN subtree parent ON item.parent_id = parent.id
            )
            UPDATE remote_items SET availability_policy = ? WHERE id IN (SELECT id FROM subtree)
            """
        )
        defer { sqlite3_finalize(updateSubtree) }
        let enqueueHydrationSubtree = try prepare(
            """
            WITH RECURSIVE subtree(id) AS (
                SELECT ?
                UNION ALL
                SELECT item.id
                  FROM remote_items item
                  JOIN subtree parent ON item.parent_id = parent.id
            )
            INSERT INTO hydration_queue(
                remote_id, relative_path, expected_size, expected_etag, expected_ctag, status,
                attempt_count, last_attempt_at, completed_at, downloaded_bytes, last_error
            )
            SELECT item.id, item.relative_path, item.size, item.etag, item.ctag,
                   'queued', 0, NULL, NULL, 0, NULL
              FROM remote_items item
              JOIN subtree ON subtree.id = item.id
             WHERE item.is_folder = 0 AND item.is_root = 0
               AND item.availability_policy = 'keep_downloaded' AND \(NASUploadPolicy.syncableFileSQL("item.name"))
            ON CONFLICT(remote_id) DO UPDATE SET
                relative_path=excluded.relative_path,
                expected_size=excluded.expected_size,
                expected_etag=excluded.expected_etag,
                expected_ctag=excluded.expected_ctag,
                status=CASE
                    WHEN hydration_queue.expected_size != excluded.expected_size
                      OR hydration_queue.expected_ctag IS NOT excluded.expected_ctag
                      OR COALESCE(hydration_queue.expected_etag, '') != COALESCE(excluded.expected_etag, '')
                    THEN 'queued'
                    ELSE hydration_queue.status
                END,
                attempt_count=CASE
                    WHEN hydration_queue.expected_size != excluded.expected_size
                      OR hydration_queue.expected_ctag IS NOT excluded.expected_ctag
                      OR COALESCE(hydration_queue.expected_etag, '') != COALESCE(excluded.expected_etag, '')
                    THEN 0
                    ELSE hydration_queue.attempt_count
                END,
                completed_at=CASE
                    WHEN hydration_queue.expected_size != excluded.expected_size
                      OR hydration_queue.expected_ctag IS NOT excluded.expected_ctag
                      OR COALESCE(hydration_queue.expected_etag, '') != COALESCE(excluded.expected_etag, '')
                    THEN NULL
                    ELSE hydration_queue.completed_at
                END,
                downloaded_bytes=CASE
                    WHEN hydration_queue.expected_size != excluded.expected_size
                      OR hydration_queue.expected_ctag IS NOT excluded.expected_ctag
                      OR COALESCE(hydration_queue.expected_etag, '') != COALESCE(excluded.expected_etag, '')
                    THEN 0
                    ELSE hydration_queue.downloaded_bytes
                END,
                attempt_id=CASE
                    WHEN hydration_queue.expected_size != excluded.expected_size
                      OR hydration_queue.expected_ctag IS NOT excluded.expected_ctag
                      OR hydration_queue.expected_etag IS NOT excluded.expected_etag
                      OR hydration_queue.relative_path != excluded.relative_path THEN NULL
                    ELSE hydration_queue.attempt_id
                END
            """
        )
        defer { sqlite3_finalize(enqueueHydrationSubtree) }
        let enqueueDirectorySubtree = try prepare(
            """
            WITH RECURSIVE subtree(id) AS (
                SELECT ?
                UNION ALL
                SELECT item.id
                  FROM remote_items item
                  JOIN subtree parent ON item.parent_id = parent.id
            ), required(id, parent_id, relative_path) AS (
                SELECT parent.id, parent.parent_id, parent.relative_path
                  FROM remote_items file
                  JOIN subtree ON subtree.id = file.id
                  JOIN remote_items parent ON parent.id = file.parent_id
                 WHERE file.is_folder = 0 AND parent.is_root = 0
                UNION
                SELECT parent.id, parent.parent_id, parent.relative_path
                  FROM required child
                  JOIN remote_items parent ON parent.id = child.parent_id
                 WHERE parent.is_folder = 1 AND parent.is_root = 0
            )
            INSERT INTO directory_discovery_queue(
                remote_id, parent_id, relative_path, depth, status,
                attempt_count, last_attempt_at, completed_at, last_error
            )
            SELECT id, parent_id, relative_path,
                   length(relative_path) - length(replace(relative_path, '/', '')) + 1,
                   'queued', 0, NULL, NULL, NULL
              FROM required
             WHERE 1
            ON CONFLICT(remote_id) DO UPDATE SET
                parent_id=excluded.parent_id,
                relative_path=excluded.relative_path,
                depth=excluded.depth
            """
        )
        defer { sqlite3_finalize(enqueueDirectorySubtree) }
        let removeHydrationSubtree = try prepare(
            """
            WITH RECURSIVE subtree(id) AS (
                SELECT ?
                UNION ALL
                SELECT item.id
                  FROM remote_items item
                  JOIN subtree parent ON item.parent_id = parent.id
            )
            DELETE FROM hydration_queue WHERE remote_id IN (
                SELECT item.id FROM remote_items item JOIN subtree ON item.id = subtree.id
                 WHERE item.availability_policy != 'keep_downloaded'
            )
            """
        )
        defer { sqlite3_finalize(removeHydrationSubtree) }

        try execute("BEGIN IMMEDIATE")
        do {
            for itemID in itemIDs {
                sqlite3_reset(select)
                sqlite3_clear_bindings(select)
                bind(itemID, to: 1, in: select)
                guard sqlite3_step(select) == SQLITE_ROW else {
                    throw MetadataStoreError.sqlite("找不到要修改保留状态的项目")
                }
                let recursive = sqlite3_column_int(select, 0) != 0
                guard let relativePath = textColumn(select, index: 1) else {
                    throw MetadataStoreError.sqlite("释放空间项目缺少路径")
                }

                sqlite3_reset(removePendingKeepSubtree)
                sqlite3_clear_bindings(removePendingKeepSubtree)
                bind(itemID, to: 1, in: removePendingKeepSubtree)
                try stepDone(removePendingKeepSubtree)

                sqlite3_reset(removePendingReleaseSubtree)
                sqlite3_clear_bindings(removePendingReleaseSubtree)
                bind(itemID, to: 1, in: removePendingReleaseSubtree)
                try stepDone(removePendingReleaseSubtree)

                if policy != .cloudOnly {
                    let cancel = try prepare("""
                        UPDATE namespace_activity_history
                           SET status='failed', updated_at=?, completed_at=?, error_message='已改为下载到本地'
                         WHERE id=? AND kind='release_space' AND status='active'
                        """)
                    sqlite3_bind_double(cancel, 1, updatedAt.timeIntervalSince1970)
                    sqlite3_bind_double(cancel, 2, updatedAt.timeIntervalSince1970)
                    bind("release:" + itemID, to: 3, in: cancel)
                    try stepDone(cancel)
                    sqlite3_finalize(cancel)
                }

                if policy != .availableEvictable {
                    sqlite3_reset(upsertOverride)
                    sqlite3_clear_bindings(upsertOverride)
                    bind(itemID, to: 1, in: upsertOverride)
                    bind(policy.rawValue, to: 2, in: upsertOverride)
                    sqlite3_bind_int(upsertOverride, 3, recursive ? 1 : 0)
                    sqlite3_bind_double(upsertOverride, 4, updatedAt.timeIntervalSince1970)
                    try stepDone(upsertOverride)

                    sqlite3_reset(updateSubtree)
                    sqlite3_clear_bindings(updateSubtree)
                    bind(itemID, to: 1, in: updateSubtree)
                    bind(policy.rawValue, to: 2, in: updateSubtree)
                    try stepDone(updateSubtree)
                    // A file has no descendants: changing it must not rewrite
                    // unrelated pinned trees and hold the global WAL writer.
                    // Folder changes still preserve more-specific subtree rules.
                    if recursive {
                        try applyUserAvailabilityOverrides()
                    } else {
                        try applyUserAvailabilityOverrides(to: itemID)
                    }
                } else {
                    // One-shot "立即下载": download current non-pinned items as
                    // temporary evictable copies without setting a permanent
                    // folder pin rule (and without downgrading pinned children).
                    let markEvictable = try prepare(
                        recursive
                            ? """
                              WITH RECURSIVE subtree(id) AS (
                                  SELECT ?
                                  UNION ALL
                                  SELECT item.id
                                    FROM remote_items item
                                    JOIN subtree parent ON item.parent_id = parent.id
                              )
                              UPDATE remote_items SET availability_policy = 'available_evictable'
                               WHERE id IN (SELECT id FROM subtree)
                                 AND availability_policy = 'cloud_only'
                              """
                            : """
                              UPDATE remote_items SET availability_policy = 'available_evictable'
                               WHERE id = ? AND availability_policy = 'cloud_only'
                              """
                    )
                    defer { sqlite3_finalize(markEvictable) }
                    bind(itemID, to: 1, in: markEvictable)
                    try stepDone(markEvictable)
                }

                if policy == .keepDownloaded {
                    sqlite3_reset(upsertPendingKeep)
                    sqlite3_clear_bindings(upsertPendingKeep)
                    bind(itemID, to: 1, in: upsertPendingKeep)
                    sqlite3_bind_double(upsertPendingKeep, 2, updatedAt.timeIntervalSince1970)
                    try stepDone(upsertPendingKeep)

                    sqlite3_reset(enqueueHydrationSubtree)
                    sqlite3_clear_bindings(enqueueHydrationSubtree)
                    bind(itemID, to: 1, in: enqueueHydrationSubtree)
                    try stepDone(enqueueHydrationSubtree)

                    sqlite3_reset(enqueueDirectorySubtree)
                    sqlite3_clear_bindings(enqueueDirectorySubtree)
                    bind(itemID, to: 1, in: enqueueDirectorySubtree)
                    try stepDone(enqueueDirectorySubtree)
                } else if policy == .availableEvictable {
                    sqlite3_reset(upsertPendingKeep)
                    sqlite3_clear_bindings(upsertPendingKeep)
                    bind(itemID, to: 1, in: upsertPendingKeep)
                    sqlite3_bind_double(upsertPendingKeep, 2, updatedAt.timeIntervalSince1970)
                    try stepDone(upsertPendingKeep)
                } else {
                    sqlite3_reset(removeHydrationSubtree)
                    sqlite3_clear_bindings(removeHydrationSubtree)
                    bind(itemID, to: 1, in: removeHydrationSubtree)
                    try stepDone(removeHydrationSubtree)

                    let retireFailedPinDownloads = try prepare("""
                        WITH RECURSIVE subtree(id) AS (
                            SELECT ?
                            UNION ALL
                            SELECT item.id FROM remote_items item JOIN subtree parent ON item.parent_id = parent.id
                        )
                        UPDATE transfer_current SET status='cancelled'
                         WHERE direction='download' AND status='failed'
                           AND EXISTS (SELECT 1 FROM transfer_request_context c
                                        WHERE c.transfer_id=transfer_current.id AND c.source='keepDownloaded')
                           AND EXISTS (SELECT 1 FROM remote_items item JOIN subtree ON item.id = subtree.id
                                        WHERE item.relative_path=transfer_current.relative_path COLLATE NOCASE
                                          AND item.availability_policy != 'keep_downloaded')
                        """)
                    bind(itemID, to: 1, in: retireFailedPinDownloads)
                    try stepDone(retireFailedPinDownloads)
                    sqlite3_finalize(retireFailedPinDownloads)

                    if policy == .cloudOnly {
                        try enqueueReleaseActionInTransaction(
                            itemID: itemID,
                            relativePath: relativePath,
                            recursive: recursive,
                            exists: true,
                            token: updatedAt.timeIntervalSince1970
                        )
                    }
                }
            }
            try execute(
                """
                WITH RECURSIVE required(id, parent_id) AS (
                    SELECT parent.id, parent.parent_id
                      FROM (SELECT DISTINCT parent_id FROM remote_items INDEXED BY remote_items_pinned_summary
                           WHERE is_folder=0 AND availability_policy='keep_downloaded') file
                      JOIN remote_items parent ON parent.id = file.parent_id
                     WHERE parent.is_root = 0
                    UNION
                    SELECT parent.id, parent.parent_id
                      FROM required child
                      JOIN remote_items parent ON parent.id = child.parent_id
                     WHERE parent.is_folder = 1 AND parent.is_root = 0
                )
                DELETE FROM directory_discovery_queue
                 WHERE remote_id NOT IN (SELECT id FROM required)
                """
            )
            let revision = (try metadataValue("change_revision").flatMap(Int.init) ?? 0) + 1
            try setMetadata("change_revision", value: String(revision))
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Single atomic state-transition path shared by Finder policy changes,
    /// automatic post-upload / idle releases, and CLI/Quick Action release
    /// intents so queues, activity history, retired download warnings, and
    /// prior release issues stay strictly consistent.
    func enqueueReleaseActionInTransaction(
        itemID: String,
        relativePath: String,
        recursive: Bool,
        exists: Bool,
        token: Double,
        initialDelaySeconds: TimeInterval = 0,
        recordActivity: Bool = true
    ) throws {
        let clearOldIssues = try prepare("DELETE FROM release_issues WHERE action_id = ? AND token != ?")
        defer { sqlite3_finalize(clearOldIssues) }
        bind(itemID, to: 1, in: clearOldIssues)
        sqlite3_bind_double(clearOldIssues, 2, token)
        try stepDone(clearOldIssues)

        if exists {
            let removeHydration = try prepare(
                recursive
                    ? """
                      WITH RECURSIVE subtree(id) AS (
                          SELECT ? UNION ALL
                          SELECT item.id FROM remote_items item
                           JOIN subtree parent ON item.parent_id = parent.id
                      )
                      DELETE FROM hydration_queue WHERE remote_id IN (
                          SELECT item.id FROM remote_items item JOIN subtree ON item.id = subtree.id
                           WHERE item.availability_policy != 'keep_downloaded'
                      )
                      """
                    : "DELETE FROM hydration_queue WHERE remote_id = ? AND EXISTS (SELECT 1 FROM remote_items WHERE id = ? AND availability_policy != 'keep_downloaded')"
            )
            defer { sqlite3_finalize(removeHydration) }
            bind(itemID, to: 1, in: removeHydration)
            if !recursive { bind(itemID, to: 2, in: removeHydration) }
            try stepDone(removeHydration)

            if recursive {
                let removeDiscovery = try prepare("""
                    WITH RECURSIVE subtree(id) AS (
                        SELECT ? UNION ALL
                        SELECT item.id FROM remote_items item
                         JOIN subtree parent ON item.parent_id = parent.id
                    )
                    DELETE FROM directory_discovery_queue WHERE remote_id IN (SELECT id FROM subtree)
                    """)
                defer { sqlite3_finalize(removeDiscovery) }
                bind(itemID, to: 1, in: removeDiscovery)
                try stepDone(removeDiscovery)
            }

            let retireFailedPinDownloads = try prepare(
                recursive
                    ? """
                      WITH RECURSIVE subtree(id) AS (
                          SELECT ? UNION ALL
                          SELECT item.id FROM remote_items item
                           JOIN subtree parent ON item.parent_id = parent.id
                      )
                      UPDATE transfer_current SET status='cancelled'
                       WHERE direction='download' AND status='failed'
                         AND EXISTS (SELECT 1 FROM transfer_request_context c
                                      WHERE c.transfer_id=transfer_current.id AND c.source='keepDownloaded')
                         AND EXISTS (SELECT 1 FROM remote_items item JOIN subtree ON item.id = subtree.id
                                      WHERE item.relative_path=transfer_current.relative_path COLLATE NOCASE
                                        AND item.availability_policy != 'keep_downloaded')
                      """
                    : """
                      UPDATE transfer_current SET status='cancelled'
                       WHERE direction='download' AND status='failed'
                         AND EXISTS (SELECT 1 FROM transfer_request_context c
                                      WHERE c.transfer_id=transfer_current.id AND c.source='keepDownloaded')
                         AND EXISTS (SELECT 1 FROM remote_items item
                                      WHERE item.id=? AND item.relative_path=transfer_current.relative_path COLLATE NOCASE
                                        AND item.availability_policy != 'keep_downloaded')
                      """
            )
            defer { sqlite3_finalize(retireFailedPinDownloads) }
            bind(itemID, to: 1, in: retireFailedPinDownloads)
            try stepDone(retireFailedPinDownloads)
        }

        let pending = try prepare("""
            INSERT INTO pending_release_space_actions(remote_id, updated_at)
            VALUES (?, ?)
            ON CONFLICT(remote_id) DO UPDATE SET updated_at=excluded.updated_at
            """)
        defer { sqlite3_finalize(pending) }
        bind(itemID, to: 1, in: pending)
        sqlite3_bind_double(pending, 2, token)
        try stepDone(pending)

        if initialDelaySeconds > 0 {
            let deferStmt = try prepare("""
                INSERT OR REPLACE INTO availability_action_retry(
                    kind, remote_id, token, last_attempt, next_attempt, attempts
                ) VALUES ('release', ?, ?, ?, ?, 0)
                """)
            defer { sqlite3_finalize(deferStmt) }
            bind(itemID, to: 1, in: deferStmt)
            sqlite3_bind_double(deferStmt, 2, token)
            sqlite3_bind_double(deferStmt, 3, token)
            sqlite3_bind_double(deferStmt, 4, token + initialDelaySeconds)
            try stepDone(deferStmt)
        } else {
            let clearRetry = try prepare("DELETE FROM availability_action_retry WHERE kind='release' AND remote_id=?")
            defer { sqlite3_finalize(clearRetry) }
            bind(itemID, to: 1, in: clearRetry)
            try stepDone(clearRetry)
        }

        if recordActivity {
            let activity = try prepare("""
                INSERT INTO namespace_activity_history(
                    id, kind, relative_path, previous_path, status,
                    started_at, updated_at, completed_at, error_message, owner_pid
                ) VALUES (?, 'release_space', ?, NULL, 'active', ?, ?, NULL, NULL, 0)
                ON CONFLICT(id) DO UPDATE SET relative_path=excluded.relative_path,
                    status='active', started_at=excluded.started_at,
                    updated_at=excluded.updated_at, completed_at=NULL, error_message=NULL
                """)
            defer { sqlite3_finalize(activity) }
            bind("release:" + itemID, to: 1, in: activity)
            bind(relativePath, to: 2, in: activity)
            sqlite3_bind_double(activity, 3, token)
            sqlite3_bind_double(activity, 4, token)
            try stepDone(activity)
        }
    }

    /// Queues a release intent for an item whose upload may still be in flight.
    /// Unlike `setUserAvailabilityPolicy`, this accepts an item that is not in
    /// `remote_items` yet: the override is written by deterministic NAS ID and
    /// applied when `applyRemoteCreation` inserts the item. The normal release
    /// worker then waits for File Provider's upload confirmation.
    @discardableResult
    public func queueReleaseAfterUpload(
        itemID: String,
        relativePath: String,
        now: Date = Date()
    ) throws -> Double {
        guard itemID.hasPrefix("nas-"), !itemID.isEmpty, !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !relativePath.split(separator: "/").contains(where: { $0.isEmpty }) else {
            throw MetadataStoreError.sqlite("无效的上传后释放目标")
        }
        let token = now.timeIntervalSince1970
        try execute("BEGIN IMMEDIATE")
        do {
            let select = try prepare("SELECT is_folder FROM remote_items WHERE id = ?")
            defer { sqlite3_finalize(select) }
            bind(itemID, to: 1, in: select)
            let exists = sqlite3_step(select) == SQLITE_ROW
            let recursive = exists && sqlite3_column_int(select, 0) != 0

            let override = try prepare("""
                INSERT INTO availability_overrides(remote_id, policy, recursive, updated_at)
                VALUES (?, 'cloud_only', ?, ?)
                ON CONFLICT(remote_id) DO UPDATE SET
                    policy=excluded.policy, recursive=excluded.recursive, updated_at=excluded.updated_at
                """)
            defer { sqlite3_finalize(override) }
            bind(itemID, to: 1, in: override)
            sqlite3_bind_int(override, 2, recursive ? 1 : 0)
            sqlite3_bind_double(override, 3, token)
            try stepDone(override)

            if exists {
                for table in try activeRemoteItemTables() {
                    let update = try prepare(
                        recursive
                            ? """
                              WITH RECURSIVE subtree(id) AS (
                                  SELECT ? UNION ALL
                                  SELECT item.id FROM \(table) item
                                   JOIN subtree parent ON item.parent_id = parent.id
                              )
                              UPDATE \(table) SET availability_policy = 'cloud_only'
                               WHERE id IN (SELECT id FROM subtree)
                              """
                            : "UPDATE \(table) SET availability_policy = 'cloud_only' WHERE id = ?"
                    )
                    defer { sqlite3_finalize(update) }
                    bind(itemID, to: 1, in: update)
                    try stepDone(update)
                }
            }

            let removeKeep = try prepare("""
                DELETE FROM pending_keep_downloaded_actions
                 WHERE remote_id = ?
                """)
            defer { sqlite3_finalize(removeKeep) }
            bind(itemID, to: 1, in: removeKeep)
            try stepDone(removeKeep)

            try enqueueReleaseActionInTransaction(
                itemID: itemID,
                relativePath: relativePath,
                recursive: recursive,
                exists: exists,
                token: token
            )

            let revision = (try metadataValue("change_revision").flatMap(Int.init) ?? 0) + 1
            try setMetadata("change_revision", value: String(revision))
            try execute("COMMIT")
            return token
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Establishes the initial File Provider policy for a newly linked NAS.
    /// This deliberately removes inherited pin actions so linking a remote
    /// share only publishes placeholders and never starts background downloads.
    public func resetAllAvailabilityToCloudOnly() throws -> Int {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute(
                """
                UPDATE remote_items
                   SET availability_policy = 'cloud_only'
                 WHERE is_root = 0
                   AND availability_policy != 'cloud_only'
                """
            )
            let changed = Int(sqlite3_changes(connection))
            try execute("DELETE FROM availability_overrides")
            try execute("DELETE FROM pending_keep_downloaded_actions")
            try execute("DELETE FROM pending_release_space_actions")
            try execute("COMMIT")
            return changed
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }


    public func hydrationProgress() throws -> HydrationProgress {
        let statement = try prepare(
            """
            SELECT COUNT(*),
                   SUM(CASE WHEN status = 'queued' THEN 1 ELSE 0 END),
                   SUM(CASE WHEN status IN ('requested', 'downloading') THEN 1 ELSE 0 END),
                   SUM(CASE WHEN status = 'completed' THEN 1 ELSE 0 END),
                   SUM(CASE WHEN status = 'failed' THEN 1 ELSE 0 END),
                   COALESCE(SUM(expected_size), 0),
                   COALESCE(SUM(CASE WHEN status = 'completed' THEN downloaded_bytes ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN status IN ('requested', 'downloading', 'completed')
                                     THEN MIN(downloaded_bytes, expected_size) ELSE 0 END), 0)
              FROM hydration_queue WHERE \(NASUploadPolicy.syncableFileSQL("relative_path"))
            """
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
        return HydrationProgress(
            totalFiles: Int(sqlite3_column_int64(statement, 0)),
            queuedFiles: Int(sqlite3_column_int64(statement, 1)),
            activeFiles: Int(sqlite3_column_int64(statement, 2)),
            completedFiles: Int(sqlite3_column_int64(statement, 3)),
            failedFiles: Int(sqlite3_column_int64(statement, 4)),
            totalBytes: sqlite3_column_int64(statement, 5),
            completedBytes: sqlite3_column_int64(statement, 6),
            transferredBytes: sqlite3_column_int64(statement, 7)
        )
    }

    /// transfer_current 只该保存“当前”传输。历史行（每天上千条）会让待传输
    /// 汇总和版本查询反复扫描整表，是持续 CPU 的来源之一。完成记录保留 24 小时、
    /// 失败/取消保留 7 天，更早的由 transfer_history 负责审计。
    public func pruneTransferCurrent(now: Date = Date()) throws {
        let completedCutoff = now.addingTimeInterval(-24 * 60 * 60).timeIntervalSince1970
        let failureCutoff = now.addingTimeInterval(-7 * 24 * 60 * 60).timeIntervalSince1970
        for (sql, cutoff) in [
            ("DELETE FROM transfer_current WHERE status='completed' AND COALESCE(completed_at, updated_at, started_at) < ?", completedCutoff),
            ("DELETE FROM transfer_current WHERE status IN ('failed','cancelled') AND COALESCE(completed_at, updated_at, started_at) < ?", failureCutoff),
        ] {
            let query = try prepare(sql)
            defer { sqlite3_finalize(query) }
            sqlite3_bind_double(query, 1, cutoff)
            try stepDone(query)
        }
    }

    /// One read snapshot combines queued retained-local files and current
    /// transfers. A retained-local download already in flight is counted once.
    /// Bounded activity history is never the source of pending work.
    public func pendingTransferSummary() throws -> PendingTransferSummary {
        let revision = try metadataValue("pending_transfer_revision") ?? ""
        if let cached = pendingSummaryCache, cached.revision == revision { return cached.value }
        let retainedRevision = try metadataValue("pending_retained_revision") ?? revision
        if pendingRetainedCacheRevision != retainedRevision {
            try execute("CREATE TEMP TABLE IF NOT EXISTS pending_retained_cache(relative_path TEXT PRIMARY KEY COLLATE NOCASE,remaining_bytes INTEGER NOT NULL)")
            try execute("DELETE FROM temp.pending_retained_cache")
            try execute("""
                INSERT INTO temp.pending_retained_cache
                SELECT item.relative_path,max(0,max(item.size)) FROM remote_items item
                LEFT JOIN local_materialized_items local ON local.remote_id=item.id AND local.is_folder=0
                WHERE item.availability_policy='keep_downloaded' AND item.is_folder=0 AND local.remote_id IS NULL AND \(NASUploadPolicy.syncableFileSQL("item.name"))
                GROUP BY item.relative_path COLLATE NOCASE
                """)
            pendingRetainedCacheRevision = retainedRevision
        }
        // Legacy read-only stores can open before the writer upgrades them.
        // Preserve their ranking semantics until the matching index is present.
        let supportsSparseLookup = try Self.schemaVersion(connection) >= 7
        let unfinished = supportsSparseLookup ? """
            WITH unfinished AS MATERIALIZED (
                SELECT current.direction,current.relative_path,current.status,
                    CASE WHEN current.status='failed' THEN max(0,current.total_bytes)
                         ELSE max(0,max(0,current.total_bytes)-max(0,current.transferred_bytes)) END AS remaining_bytes
                FROM transfer_current current INDEXED BY transfer_current_status
                WHERE current.status IN ('active','failed') AND (current.direction != 'download' OR \(NASUploadPolicy.syncableFileSQL("current.relative_path")))
                  AND NOT (current.status='failed' AND (
                        coalesce(current.error_message,'') LIKE '%CancellationError%'
                     OR coalesce(current.error_message,'') LIKE '%-999%'
                     OR coalesce(current.error_message,'') LIKE '%已取消%'))
                  -- A completed on-demand read attempt has no background job
                  -- of its own. A current pin still owns its outstanding work.
                  AND NOT (current.direction='download' AND current.status='failed'
                    AND EXISTS (SELECT 1 FROM transfer_request_context ctx WHERE ctx.transfer_id=current.id
                                AND ctx.source IN ('fileViewer','application','keepDownloaded'))
                    AND NOT EXISTS (SELECT 1 FROM temp.pending_retained_cache pin
                                    WHERE pin.relative_path=current.relative_path COLLATE NOCASE))
                  AND NOT EXISTS (
                    SELECT 1 FROM transfer_current newer
                    WHERE newer.direction=current.direction AND newer.relative_path=current.relative_path COLLATE NOCASE
                      AND (newer.started_at>current.started_at OR (newer.started_at=current.started_at AND newer.id>current.id))
                )
            )
            """ : """
            WITH ranked AS (
                SELECT *, ROW_NUMBER() OVER (PARTITION BY direction,relative_path COLLATE NOCASE ORDER BY started_at DESC,id DESC) AS rank FROM transfer_current
            ), unfinished AS (
                SELECT direction,relative_path,status,CASE WHEN status='failed' THEN max(0,total_bytes)
                    ELSE max(0,max(0,total_bytes)-max(0,transferred_bytes)) END AS remaining_bytes
                FROM ranked WHERE rank=1 AND status IN ('active','failed') AND (direction != 'download' OR \(NASUploadPolicy.syncableFileSQL("relative_path")))
                  AND NOT (status='failed' AND (
                        coalesce(error_message,'') LIKE '%CancellationError%'
                     OR coalesce(error_message,'') LIKE '%-999%'
                     OR coalesce(error_message,'') LIKE '%已取消%'))
            )
            """
        let statement = try prepare("""
            \(unfinished), retained AS (SELECT relative_path,remaining_bytes FROM temp.pending_retained_cache), downloads AS (
                SELECT retained.relative_path, coalesce(transfer.remaining_bytes,retained.remaining_bytes) AS remaining_bytes
                  FROM retained LEFT JOIN unfinished transfer
                    ON transfer.direction='download' AND transfer.relative_path=retained.relative_path COLLATE NOCASE
                UNION ALL
                SELECT transfer.relative_path,transfer.remaining_bytes FROM unfinished transfer
                 WHERE transfer.direction='download' AND NOT EXISTS (
                    SELECT 1 FROM retained WHERE retained.relative_path=transfer.relative_path COLLATE NOCASE
                 )
            )
            SELECT (SELECT count(*) FROM downloads),
                   (SELECT coalesce(sum(remaining_bytes),0) FROM downloads),
                   (SELECT count(*) FROM unfinished WHERE direction='upload'),
                   (SELECT coalesce(sum(remaining_bytes),0) FROM unfinished WHERE direction='upload'),
                   (SELECT count(*) FROM unfinished WHERE status='failed')
            """)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
        let result = PendingTransferSummary(
            downloadFiles: Int(sqlite3_column_int64(statement, 0)),
            downloadBytes: sqlite3_column_int64(statement, 1),
            uploadFiles: Int(sqlite3_column_int64(statement, 2)),
            uploadBytes: sqlite3_column_int64(statement, 3),
            failedFiles: Int(sqlite3_column_int64(statement, 4))
        )
        pendingSummaryCache = (revision, result)
        return result
    }

    public func pinnedDownloadProgress() throws -> PinnedDownloadProgress {
        let revision = try metadataValue("pending_retained_revision") ?? metadataValue("pending_transfer_revision") ?? ""
        if let cached = pinnedProgressCache, cached.revision == revision { return cached.value }
        let statement = try prepare("""
            SELECT COUNT(*), COUNT(local.remote_id), COALESCE(SUM(item.size), 0),
                   COALESCE(SUM(CASE WHEN local.remote_id IS NOT NULL THEN item.size ELSE 0 END), 0)
            FROM remote_items item INDEXED BY remote_items_pinned_summary
            LEFT JOIN local_materialized_items local INDEXED BY local_materialized_kind ON local.remote_id = item.id AND local.is_folder = 0
            WHERE item.availability_policy = 'keep_downloaded' AND item.is_folder = 0 AND \(NASUploadPolicy.syncableFileSQL("item.name"))
            """)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
        let result = PinnedDownloadProgress(
            totalFiles: Int(sqlite3_column_int64(statement, 0)),
            localFiles: Int(sqlite3_column_int64(statement, 1)),
            totalBytes: sqlite3_column_int64(statement, 2),
            localBytes: sqlite3_column_int64(statement, 3)
        )
        pinnedProgressCache = (revision, result)
        return result
    }

    /// Summarizes files that File Provider confirms still have a local body.
    /// The identifiers come from `enumeratorForMaterializedItems`; directories
    /// and stale identifiers are deliberately excluded here.
    public func localMaterializedSummary(remoteIDs: [String]) throws -> LocalMaterializedSummary {
        let identifiers = Array(Set(remoteIDs))
        guard !identifiers.isEmpty else { return .empty }
        var fileCount = 0
        var totalBytes: Int64 = 0
        for start in stride(from: 0, to: identifiers.count, by: 400) {
            let end = min(start + 400, identifiers.count)
            let batch = identifiers[start..<end]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let statement = try prepare(
                "SELECT COUNT(*), COALESCE(SUM(size), 0) FROM remote_items WHERE is_folder = 0 AND id IN (\(placeholders))"
            )
            defer { sqlite3_finalize(statement) }
            for (offset, identifier) in batch.enumerated() {
                bind(identifier, to: Int32(offset + 1), in: statement)
            }
            guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
            fileCount += Int(sqlite3_column_int64(statement, 0))
            totalBytes += sqlite3_column_int64(statement, 1)
        }
        return LocalMaterializedSummary(fileCount: fileCount, totalBytes: totalBytes)
    }

    public func currentLocalMaterializedSummary(now: Date = Date()) throws -> LocalMaterializedSummary {
        let revision = try changeRevision(), observation = try localObservationRevision()
        let fullRefresh = try metadataValue("materialized-summary-full-refresh") ?? ""
        if let cached = localMaterializedSummaryCache, cached.changeRevision == revision,
           cached.observationRevision == observation, cached.fullRefresh == fullRefresh,
           now >= cached.at, now.timeIntervalSince(cached.at) < 60 {
            return cached.value
        }
        let statement = try prepare("SELECT COUNT(*), COALESCE(SUM(item.size), 0) FROM local_materialized_items local JOIN remote_items item INDEXED BY remote_items_local_summary ON item.id = local.remote_id WHERE item.is_folder = 0")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
        let result = LocalMaterializedSummary(fileCount: Int(sqlite3_column_int64(statement, 0)), totalBytes: sqlite3_column_int64(statement, 1))
        localMaterializedSummaryCache = (revision, observation, fullRefresh, now, result)
        return result
    }

    public func totalIndexedFileBytes(now: Date = Date()) throws -> Int64 {
        let revision = try changeRevision()
        if let cached = totalIndexedFileBytesCache,
           cached.changeRevision == revision,
           now >= cached.at, now.timeIntervalSince(cached.at) < 300 {
            return cached.bytes
        }
        let statement = try prepare("SELECT COALESCE(SUM(size), 0) FROM remote_items INDEXED BY remote_items_local_summary WHERE is_folder = 0")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
        let bytes = sqlite3_column_int64(statement, 0)
        totalIndexedFileBytesCache = (revision, now, bytes)
        return bytes
    }

    /// Replaces the last File Provider materialization snapshot with the set
    /// reported by macOS. Availability policy expresses what the user wants;
    /// this table records what is physically present. Keeping those facts
    /// separate prevents Finder from showing a local badge beside a cloud
    /// badge while an eager download is still pending.
    /// Persisted materialized-set sync anchor + baseline snapshot so cold
    /// launches immediately resume in incremental delta mode (OneDrive parity)
    /// instead of running a full domain enumeration through fileproviderd.
    public func persistedMaterializedSetState() throws -> (anchorData: Data?, fileIDs: [String], directoryIDs: [String]) {
        try execute("BEGIN DEFERRED")
        defer { try? execute("ROLLBACK") }
        let anchorData = try metadataValue("materialized_set_anchor").flatMap { Data(base64Encoded: $0) }
        let query = try prepare("SELECT remote_id, is_folder FROM local_materialized_items ORDER BY remote_id")
        defer { sqlite3_finalize(query) }
        var files: [String] = []
        var directories: [String] = []
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let id = textColumn(query, index: 0) else { throw sqliteError() }
            if sqlite3_column_int(query, 1) != 0 {
                directories.append(id)
            } else {
                files.append(id)
            }
        }
        return (anchorData, files, directories)
    }

    public func clearPersistedMaterializedAnchor() throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("DELETE FROM metadata WHERE key = 'materialized_set_anchor'")
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func replaceLocalMaterializedSet(
        fileIDs: [String],
        directoryIDs: [String],
        observedAt: Date = Date(),
        observationRevision: Int64? = nil,
        recentGraceInterval: TimeInterval = 0,
        anchorData: Data? = nil
    ) throws -> [String] {
        let files = Set(fileIDs)
        let directories = Set(directoryIDs)
        let allIdentifiers = files.union(directories)
        try execute("BEGIN IMMEDIATE")
        do {
            try execute(
                "CREATE TEMP TABLE IF NOT EXISTS current_local_materialized_ids (remote_id TEXT PRIMARY KEY NOT NULL, is_folder INTEGER NOT NULL)"
            )
            try execute("DELETE FROM current_local_materialized_ids")
            let insert = try prepare(
                "INSERT OR REPLACE INTO current_local_materialized_ids(remote_id, is_folder) VALUES (?, ?)"
            )
            defer { sqlite3_finalize(insert) }
            for identifier in allIdentifiers {
                sqlite3_reset(insert)
                sqlite3_clear_bindings(insert)
                bind(identifier, to: 1, in: insert)
                sqlite3_bind_int(insert, 2, directories.contains(identifier) ? 1 : 0)
                try stepDone(insert)
            }

            if let observationRevision {
                // A download/eviction verified after the scan began wins over
                // that scan, including explicit absence (eviction tombstones).
                try execute("DELETE FROM current_local_materialized_ids WHERE remote_id IN (SELECT remote_id FROM local_observations WHERE revision > \(observationRevision) AND present = 0)")
                try execute("INSERT OR REPLACE INTO current_local_materialized_ids SELECT remote_id, 0 FROM local_observations WHERE revision > \(observationRevision) AND present = 1")
            }
            if recentGraceInterval > 0 {
                // Protect recently downloaded items from being transiently
                // cleared before fileproviderd indexes them, unless an explicit
                // eviction (present = 0) was recorded for that item.
                let graceCutoff = observedAt.timeIntervalSince1970 - recentGraceInterval
                try execute(
                    """
                    INSERT OR IGNORE INTO current_local_materialized_ids(remote_id, is_folder)
                    SELECT old.remote_id, old.is_folder
                      FROM local_materialized_items old
                     WHERE old.is_folder = 0
                       AND old.observed_at >= \(graceCutoff)
                       AND NOT EXISTS (
                           SELECT 1 FROM local_observations obs
                            WHERE obs.remote_id = old.remote_id AND obs.present = 0
                       )
                    """
                )
            }
            let changed = try prepare(
                """
                WITH RECURSIVE directly_changed(id, parent_id) AS (
                    SELECT old.remote_id, item.parent_id
                      FROM local_materialized_items old
                      LEFT JOIN current_local_materialized_ids current
                        ON current.remote_id = old.remote_id
                      LEFT JOIN remote_items item ON item.id = old.remote_id
                     WHERE current.remote_id IS NULL OR current.is_folder != old.is_folder
                    UNION
                    SELECT current.remote_id, item.parent_id
                      FROM current_local_materialized_ids current
                      LEFT JOIN local_materialized_items old
                        ON old.remote_id = current.remote_id
                      LEFT JOIN remote_items item ON item.id = current.remote_id
                     WHERE old.remote_id IS NULL OR old.is_folder != current.is_folder
                ), affected(id, parent_id) AS (
                    SELECT id, parent_id FROM directly_changed
                    UNION
                    SELECT parent.id, parent.parent_id
                      FROM remote_items parent
                      JOIN affected child ON child.parent_id = parent.id
                )
                SELECT DISTINCT id FROM affected WHERE id IS NOT NULL
                """
            )
            defer { sqlite3_finalize(changed) }
            var changedIdentifiers: [String] = []
            while true {
                let result = sqlite3_step(changed)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW,
                      let identifier = textColumn(changed, index: 0) else {
                    throw sqliteError()
                }
                changedIdentifiers.append(identifier)
            }

            if changedIdentifiers.isEmpty {
                if let anchorData {
                    try setMetadata("materialized_set_anchor", value: anchorData.base64EncodedString())
                }
                try execute("COMMIT")
                return []
            }

            try execute("DELETE FROM local_materialized_items WHERE remote_id NOT IN (SELECT remote_id FROM current_local_materialized_ids)")
            let observed = observedAt.timeIntervalSince1970
            try execute(
                """
                INSERT INTO local_materialized_items(remote_id, is_folder, observed_at)
                SELECT remote_id, is_folder, \(observed)
                  FROM current_local_materialized_ids
                 WHERE 1
                ON CONFLICT(remote_id) DO UPDATE SET
                    is_folder=excluded.is_folder, observed_at=excluded.observed_at
                WHERE local_materialized_items.is_folder != excluded.is_folder
                """
            )
            if let anchorData {
                try setMetadata("materialized_set_anchor", value: anchorData.base64EncodedString())
            }
            // The local fact and its change-stream entry are one commit.
            // Otherwise a crash between them permanently loses the badge update.
            try appendRemoteChanges(changedIdentifiers.compactMap { try item(id: $0) })
            try execute("COMMIT")
            return changedIdentifiers
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Temporary local files (from double-click or right-click "立即下载") whose
    /// policy is NOT `keep_downloaded` and whose last observed timestamp is older
    /// than `cutoff`. Caller must still check live APFS `atime/mtime` before evicting.
    public func idleTemporaryLocalCandidates(
        olderThan cutoff: Date,
        limit: Int = 16
    ) throws -> [(id: String, relativePath: String, observedAt: Date)] {
        guard limit > 0 else { return [] }
        let query = try prepare("""
            SELECT local.remote_id, item.relative_path, local.observed_at
              FROM local_materialized_items local
              JOIN remote_items item ON item.id = local.remote_id
             WHERE local.is_folder = 0
               AND item.is_folder = 0
               AND item.is_root = 0
               AND item.availability_policy != 'keep_downloaded'
               AND local.observed_at <= ?
               AND NOT EXISTS (SELECT 1 FROM pending_release_space_actions p WHERE p.remote_id = local.remote_id)
               AND NOT EXISTS (SELECT 1 FROM pending_keep_downloaded_actions k WHERE k.remote_id = local.remote_id)
             ORDER BY local.observed_at ASC
             LIMIT ?
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, cutoff.timeIntervalSince1970)
        sqlite3_bind_int(query, 2, Int32(limit))
        var result: [(id: String, relativePath: String, observedAt: Date)] = []
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW,
                  let id = textColumn(query, index: 0),
                  let path = textColumn(query, index: 1) else { throw sqliteError() }
            let observed = Date(timeIntervalSince1970: sqlite3_column_double(query, 2))
            result.append((id, path, observed))
        }
    }

    public func touchLocalMaterializedObservedAt(itemID: String, observedAt: Date) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            let stmt = try prepare("UPDATE local_materialized_items SET observed_at = max(observed_at, ?) WHERE remote_id = ?")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, observedAt.timeIntervalSince1970)
            bind(itemID, to: 2, in: stmt)
            try stepDone(stmt)
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Atomically transitions a single non-pinned file to `.cloudOnly` and
    /// enqueues a silent release action if it is still not `keep_downloaded`.
    @discardableResult
    public func enqueueIdleAutoRelease(
        itemID: String,
        relativePath: String,
        initialDelaySeconds: TimeInterval = 0,
        now: Date = Date()
    ) throws -> Bool {
        try execute("BEGIN IMMEDIATE")
        do {
            let check = try prepare("SELECT availability_policy, is_folder FROM remote_items WHERE id = ? AND is_root = 0")
            defer { sqlite3_finalize(check) }
            bind(itemID, to: 1, in: check)
            guard sqlite3_step(check) == SQLITE_ROW,
                  sqlite3_column_int(check, 1) == 0,
                  let rawPolicy = textColumn(check, index: 0),
                  rawPolicy != AvailabilityPolicy.keepDownloaded.rawValue else {
                try execute("ROLLBACK")
                return false
            }
            for table in try activeRemoteItemTables() {
                let update = try prepare("UPDATE \(table) SET availability_policy = 'cloud_only' WHERE id = ? AND availability_policy != 'keep_downloaded'")
                defer { sqlite3_finalize(update) }
                bind(itemID, to: 1, in: update)
                try stepDone(update)
            }
            try enqueueReleaseActionInTransaction(
                itemID: itemID,
                relativePath: relativePath,
                recursive: false,
                exists: true,
                token: now.timeIntervalSince1970,
                initialDelaySeconds: initialDelaySeconds,
                recordActivity: false
            )
            let revision = (try metadataValue("change_revision").flatMap(Int.init) ?? 0) + 1
            try setMetadata("change_revision", value: String(revision))
            try execute("COMMIT")
            return true
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Rows recorded as physically present on this Mac, with the path needed
    /// to re-check the file on disk. fileproviderd can restart without its
    /// materialized-item replica and then report a near-empty set; residency
    /// must survive that, because the content is still on the volume.
    public func localMaterializedFileRows(limit: Int = 20_000) throws -> [(id: String, relativePath: String)] {
        guard limit > 0 else { return [] }
        let statement = try prepare("""
            SELECT local.remote_id, COALESCE(item.relative_path, '')
              FROM local_materialized_items local
              LEFT JOIN remote_items item ON item.id = local.remote_id
             WHERE local.is_folder = 0
             ORDER BY local.remote_id
             LIMIT ?
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(min(limit, 20_000)))
        var rows: [(String, String)] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw sqliteError() }
            rows.append((textColumn(statement, index: 0) ?? "", textColumn(statement, index: 1) ?? ""))
        }
        return rows
    }

    /// A file proven present on disk is not a pending download. Queue rows left
    /// behind by a residency dip must not keep re-fetching content that already
    /// exists locally. In-flight attempts keep their own token and are skipped.
    @discardableResult
    public func markResidentItemsHydrated(_ remoteIDs: [String], now: Date = Date()) throws -> Int {
        guard !remoteIDs.isEmpty else { return 0 }
        let stamp = Int64(now.timeIntervalSince1970)
        var updated = 0
        try execute("BEGIN IMMEDIATE")
        do {
            let statement = try prepare("""
                UPDATE hydration_queue
                   SET status='completed', completed_at=?, downloaded_bytes=expected_size,
                       last_error=NULL, attempt_id=NULL
                 WHERE remote_id=? AND attempt_id IS NULL
                   AND status NOT IN ('completed', 'downloading')
                """)
            defer { sqlite3_finalize(statement) }
            for identifier in Set(remoteIDs) {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_int64(statement, 1, stamp)
                bind(identifier, to: 2, in: statement)
                try stepDone(statement)
                updated += Int(sqlite3_changes(connection))
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        return updated
    }

    /// The system's full materialized-item enumeration can stall on a large
    /// domain. Recent uploads and namespace changes are also useful candidates
    /// because Finder can retain their bodies without ever starting a download.
    /// Activity only nominates paths; current OS presence is verified separately.
    public func localStatusVerificationCandidates(limit: Int = 512, offset: Int = 0, recentOnly: Bool = false) throws -> [String] {
        let statement = try prepare(recentOnly ?
            """
            WITH recent_paths(path) AS (
                SELECT relative_path FROM transfer_current
                 WHERE direction IN ('download','upload') AND status='completed'
                   AND updated_at > strftime('%s','now') - 120
                UNION
                SELECT relative_path FROM namespace_activity_history
                 WHERE kind IN ('rename','move') AND status='completed'
                   AND updated_at > strftime('%s','now') - 120
            )
            SELECT DISTINCT item.id
              FROM recent_paths paths
              CROSS JOIN remote_items item ON item.relative_path=paths.path COLLATE BINARY
             WHERE item.is_folder=0
               AND NOT EXISTS (SELECT 1 FROM local_materialized_items local WHERE local.remote_id=item.id)
             ORDER BY item.id LIMIT ? OFFSET ?
            """ :
            """
            SELECT item.id
              FROM remote_items item
              LEFT JOIN hydration_queue hydration ON hydration.remote_id = item.id
              LEFT JOIN local_materialized_items local ON local.remote_id = item.id
             WHERE item.is_folder = 0 AND (
                (local.remote_id IS NULL AND (hydration.status = 'completed' OR item.availability_policy = 'keep_downloaded'))
                OR EXISTS (SELECT 1 FROM transfer_current transfer WHERE transfer.relative_path = item.relative_path
                    AND transfer.direction = 'download' AND transfer.updated_at > strftime('%s','now') - 120))
             ORDER BY hydration.completed_at DESC, item.id
             LIMIT ? OFFSET ?
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(max(0, limit)))
        sqlite3_bind_int64(statement, 2, Int64(max(0, offset)))
        var identifiers: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let identifier = textColumn(statement, index: 0) { identifiers.append(identifier) }
        }
        return identifiers
    }

    /// Only folders already represented on disk need an explicit metadata
    /// update when the pinned-folder content policy changes. Child files keep
    /// their own keep-downloaded policy; signalling their parents would force
    /// an expensive directory-wide re-enumeration.
    /// Migrate only items which have actually participated in downloads. Do
    /// not emit the whole cloud catalog just because a content policy changed.
    public func cloudOnlyDownloadPolicyMigrationCandidates() throws -> [String] {
        let query = try prepare("""
            SELECT DISTINCT item.id FROM transfer_current transfer
            JOIN remote_items item ON item.relative_path=transfer.relative_path COLLATE BINARY
            WHERE transfer.direction='download' AND transfer.status!='active'
              AND item.availability_policy='cloud_only' AND item.is_folder=0
            ORDER BY item.id
            """)
        defer { sqlite3_finalize(query) }
        var ids: [String] = []
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return ids }
            guard step == SQLITE_ROW, let id = textColumn(query, index: 0) else { throw sqliteError() }
            ids.append(id)
        }
    }

    public func materializedPinnedFolderIDs() throws -> [String] {
        let statement = try prepare(
            """
            SELECT item.id
              FROM remote_items item
              JOIN local_materialized_items local ON local.remote_id = item.id
             WHERE item.is_folder = 1
               AND item.availability_policy = 'keep_downloaded'
             ORDER BY item.id
            """
        )
        defer { sqlite3_finalize(statement) }
        var identifiers: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let identifier = textColumn(statement, index: 0) { identifiers.append(identifier) }
        }
        return identifiers
    }

    public func allKeepDownloadedItemIDs() throws -> [String] {
        let statement = try prepare(
            """
            SELECT id
              FROM remote_items
             WHERE is_root = 0
               AND availability_policy = 'keep_downloaded'
             ORDER BY is_folder DESC, id
            """
        )
        defer { sqlite3_finalize(statement) }
        var identifiers: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let identifier = textColumn(statement, index: 0) { identifiers.append(identifier) }
        }
        return identifiers
    }

    public func changedMaterializedDirectoryIDs(after revision: Int, limit: Int) throws -> [String] {
        guard limit > 0 else { return [] }
        let statement = try prepare(
            """
            SELECT changed.container_id
              FROM directory_change_revisions changed
              JOIN local_materialized_items local ON local.remote_id = changed.container_id
             WHERE changed.revision > ? AND local.is_folder = 1
             ORDER BY changed.revision DESC
             LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(revision))
        sqlite3_bind_int(statement, 2, Int32(limit))
        var identifiers: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let identifier = textColumn(statement, index: 0) { identifiers.append(identifier) }
        }
        return identifiers
    }

    /// Called only after macOS reports the file's download status as Current.
    /// Return the file and ancestor IDs whose local badges need republishing.
    public func localObservationRevision() throws -> Int64 {
        let query = try prepare("SELECT revision FROM local_observation_revision WHERE singleton=1")
        defer { sqlite3_finalize(query) }
        guard sqlite3_step(query) == SQLITE_ROW else { throw sqliteError() }
        return sqlite3_column_int64(query, 0)
    }

    /// Fixture/legacy API only. Production asynchronous verifiers must use the
    /// versioned API below so an old observation cannot undo a newer eviction.
    public func recordVerifiedLocalFiles(_ identifiers: [String], now: Date = Date()) throws -> [String] {
        try recordVerifiedLocalPresence(identifiers, present: true, now: now)
    }

    /// Publish a physical observation only while its namespace, policy and
    /// presence generation still match. Cloud-only files may be local after an
    /// ordinary on-demand read; an in-flight release remains authoritative.
    public func recordVerifiedLocalFilesIfCurrent(
        _ expectedItems: [RemoteDriveItem], observationRevision: Int64,
        now: Date = Date()
    ) throws -> [String] {
        guard !expectedItems.isEmpty else { return [] }
        try execute("BEGIN IMMEDIATE")
        do {
            let observation = try prepare("SELECT revision FROM local_observations WHERE remote_id=?")
            defer { sqlite3_finalize(observation) }
            // The release set is normally empty or tiny. CROSS JOIN fixes
            // SQLite's loop order; an OR/path predicate otherwise chooses a
            // full remote_items scan once per observed file under the writer lock.
            let releasing = try prepare("""
                SELECT 1 FROM pending_release_space_actions action
                CROSS JOIN remote_items root ON root.id=action.remote_id
                WHERE root.id=? OR (root.is_folder=1 AND
                    (root.is_root=1 OR substr(?,1,length(root.relative_path)+1)=root.relative_path || '/'))
                LIMIT 1
                """)
            defer { sqlite3_finalize(releasing) }
            var accepted: [String] = []
            for expected in expectedItems {
                guard let current = try item(id: expected.id), !current.isFolder,
                      !current.isDeleted, current.relativePath == expected.relativePath,
                      current.size == expected.size, current.eTag == expected.eTag,
                      current.cTag == expected.cTag,
                      current.availabilityPolicy == expected.availabilityPolicy else { continue }
                sqlite3_reset(observation); sqlite3_clear_bindings(observation)
                bind(expected.id, to: 1, in: observation)
                let observed = sqlite3_step(observation)
                guard observed == SQLITE_ROW || observed == SQLITE_DONE else { throw sqliteError() }
                if observed == SQLITE_ROW && sqlite3_column_int64(observation, 0) > observationRevision { continue }
                sqlite3_reset(releasing); sqlite3_clear_bindings(releasing)
                bind(expected.id, to: 1, in: releasing)
                bind(current.relativePath, to: 2, in: releasing)
                let release = sqlite3_step(releasing)
                guard release == SQLITE_ROW || release == SQLITE_DONE else { throw sqliteError() }
                if release == SQLITE_ROW { continue }
                accepted.append(expected.id)
            }
            let changed = try recordVerifiedLocalPresence(accepted, present: true, now: now)
            try execute("COMMIT")
            return changed
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Physical verification must not publish an obsolete body after a release,
    /// rename or same-size remote replacement committed while it was awaited.
    /// Keep intent and presence journal are checked/committed under one writer lock.
    public func recordVerifiedLocalFileIfCurrent(_ expected: RemoteDriveItem,
                                                keepActionToken: Double,
                                                now: Date = Date()) throws -> Bool {
        try execute("BEGIN IMMEDIATE")
        do {
            let actionMatches = try availabilityActionToken(itemID: expected.id, kind: "keep") == keepActionToken
            guard actionMatches, let current = try item(id: expected.id), !current.isFolder,
                  current.availabilityPolicy == expected.availabilityPolicy,
                  (current.availabilityPolicy == .keepDownloaded || current.availabilityPolicy == .availableEvictable),
                  current.relativePath == expected.relativePath, current.size == expected.size,
                  current.eTag == expected.eTag, current.cTag == expected.cTag else {
                try execute("ROLLBACK"); return false
            }
            _ = try recordVerifiedLocalPresence([expected.id], present: true, now: now)
            try completeKeepDownloadedAction(itemID: expected.id, token: keepActionToken)
            try execute("COMMIT")
            return true
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func recordVerifiedEvictedFiles(_ identifiers: [String], now: Date = Date()) throws -> [String] {
        try recordVerifiedLocalPresence(identifiers, present: false, now: now)
    }

    func recordVerifiedLocalPresence(_ identifiers: [String], present: Bool, now: Date, notifyFiles: Bool = true) throws -> [String] {
        guard !identifiers.isEmpty else { return [] }
        try execute("SAVEPOINT local_presence")
        do {
            try execute("UPDATE local_observation_revision SET revision = revision + 1 WHERE singleton=1")
            let revision = try localObservationRevision()
            let observation = try prepare("INSERT OR REPLACE INTO local_observations VALUES (?, ?, ?)")
            defer { sqlite3_finalize(observation) }
            let remove = try prepare("DELETE FROM local_materialized_items WHERE remote_id = ?")
            defer { sqlite3_finalize(remove) }
            let insert = try prepare(
                """
                INSERT OR IGNORE INTO local_materialized_items(remote_id, is_folder, observed_at)
                VALUES (?, 0, ?)
                """
            )
            defer { sqlite3_finalize(insert) }
            var inserted: [String] = []
            for identifier in Set(identifiers) {
                sqlite3_reset(insert)
                sqlite3_clear_bindings(insert)
                bind(identifier, to: 1, in: insert)
                sqlite3_bind_double(insert, 2, now.timeIntervalSince1970)
                if present {
                    try stepDone(insert)
                } else {
                    sqlite3_reset(remove)
                    sqlite3_clear_bindings(remove)
                    bind(identifier, to: 1, in: remove)
                    try stepDone(remove)
                }
                if sqlite3_changes(connection) > 0 { inserted.append(identifier) }
                sqlite3_reset(observation)
                sqlite3_clear_bindings(observation)
                bind(identifier, to: 1, in: observation)
                sqlite3_bind_int(observation, 2, present ? 1 : 0)
                sqlite3_bind_int64(observation, 3, revision)
                try stepDone(observation)
            }
            var changed = Set(inserted)
            for identifier in inserted {
                var parent = try item(id: identifier)?.parentID
                while let current = parent, !current.isEmpty, changed.insert(current).inserted {
                    parent = try item(id: current)?.parentID
                }
            }
            // During a native pin download the system itself is applying the
            // file. Re-enumerate its parents for aggregate badges without
            // presenting that same local materialization as another NAS edit.
            if !notifyFiles { changed.subtract(inserted) }
            if !changed.isEmpty {
                try appendRemoteChanges(changed.compactMap { try item(id: $0) })
            }
            try execute("RELEASE local_presence")
            return Array(changed)
        } catch {
            try? execute("ROLLBACK TO local_presence"); try? execute("RELEASE local_presence")
            throw error
        }
    }

    /// Returns items whose local body is complete. A file is complete when it
    /// appears in macOS's materialized-item enumerator. A folder is complete
    /// only when the folder and every descendant file are materialized, which
    /// matches Finder's recursive cloud/check semantics.
    public func locallyCompleteItemIDs(itemIDs: [String]) throws -> Set<String> {
        let uniqueIDs = Array(Set(itemIDs))
        guard !uniqueIDs.isEmpty else { return [] }
        try execute("CREATE TEMP TABLE IF NOT EXISTS requested_local_state_ids (id TEXT PRIMARY KEY NOT NULL)")
        try execute("DELETE FROM requested_local_state_ids")
        let insert = try prepare("INSERT OR IGNORE INTO requested_local_state_ids(id) VALUES (?)")
        defer { sqlite3_finalize(insert) }
        for identifier in uniqueIDs {
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            bind(identifier, to: 1, in: insert)
            try stepDone(insert)
        }

        // Keep the requested page as the outer loop. SQLite otherwise scans
        // the entire remote namespace and evaluates descendant completeness
        // before consulting the small requested set (about 0.4s per page).
        let statement = try prepare(
            """
            SELECT item.id
              FROM requested_local_state_ids requested
              CROSS JOIN local_materialized_items local ON local.remote_id = requested.id
              CROSS JOIN remote_items item ON item.id = requested.id
             WHERE item.is_folder = 0
                OR NOT EXISTS (
                    WITH RECURSIVE descendants(id, is_folder, name) AS (
                        SELECT child.id, child.is_folder, child.name
                          FROM remote_items child WHERE child.parent_id = item.id
                        UNION ALL
                        SELECT child.id, child.is_folder, child.name
                          FROM remote_items child
                          JOIN descendants parent ON child.parent_id = parent.id
                         WHERE parent.is_folder = 1
                    )
                    SELECT 1 FROM descendants descendant
                     WHERE descendant.is_folder = 0 AND \(NASUploadPolicy.syncableFileSQL("descendant.name"))
                       AND NOT EXISTS (
                           SELECT 1 FROM local_materialized_items local_file
                            WHERE local_file.remote_id = descendant.id
                       )
                     LIMIT 1
                )
            """
        )
        defer { sqlite3_finalize(statement) }
        var identifiers = Set<String>()
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return identifiers }
            guard result == SQLITE_ROW,
                  let identifier = textColumn(statement, index: 0) else {
                throw sqliteError()
            }
            identifiers.insert(identifier)
        }
    }

    /// Repairs persistent pin intent using the last successful materialized-set
    /// snapshot, including false completions and abandoned requests after restart.
    public func reserveMissingPinnedFiles(limit: Int, now: Date = Date()) throws -> [HydrationCandidate] {
        guard limit > 0 else { return [] }
        // The priority scan can touch tens of thousands of persistent pins.
        // Run it as a read before taking the cross-process SQLite writer lock.
        // The selected IDs are only hints: eligibility and the admission cap
        // are both checked again under the same transaction as the reservation.
        // The NAS has one small and one bulk content lane. Do not keep issuing
        // native background reads into a lane already transferring: immediate
        // deferral would otherwise churn through every queued item. This is a
        // bounded scheduling hint, not completion; stale process records expire
        // here and all content identity/version checks still run on admission.
        func selectCandidates(ids: [String]?, limit: Int) throws -> [(HydrationCandidate, String?)] {
            guard ids?.isEmpty != true else { return [] }
            let source = ids == nil ? "remote_items item INDEXED BY remote_items_pinned_files" : "remote_items item"
            let restriction = ids.map { " AND item.id IN (" + $0.map { _ in "?" }.joined(separator: ",") + ")" } ?? ""
            let select = try prepare("""
                SELECT item.id, item.relative_path, item.size, item.etag, item.ctag
                  FROM \(source)
                  LEFT JOIN hydration_queue queue ON queue.remote_id = item.id
                 WHERE item.availability_policy = 'keep_downloaded' AND item.is_folder = 0 AND \(NASUploadPolicy.syncableFileSQL("item.name"))
                   AND NOT EXISTS (SELECT 1 FROM rebuild_imports held
                       WHERE held.item_id = item.id AND held.claimed = 0)
                   AND (queue.status = 'failed' OR NOT EXISTS (
                       SELECT 1 FROM local_materialized_items local WHERE local.remote_id = item.id))
                   AND (queue.remote_id IS NULL OR (queue.status = 'queued' AND COALESCE(queue.last_attempt_at, 0) < ? - 15)
                     OR (queue.status = 'completed' AND COALESCE(queue.completed_at, 0) < ? - 90)
                     OR (queue.status IN ('requested','downloading') AND COALESCE(queue.last_attempt_at, 0) < ? - 900)
                     OR (queue.status = 'failed' AND COALESCE(queue.last_attempt_at, 0) < ? -
                         CASE WHEN queue.attempt_count >= 3 THEN 120 ELSE 15 * (1 << queue.attempt_count) END))
                   AND NOT EXISTS (
                       SELECT 1 FROM transfer_current running INDEXED BY transfer_current_status
                        WHERE running.status = 'active' AND running.direction = 'download'
                          AND running.updated_at > ? - 120
                          AND (running.total_bytes > 1048576) = (item.size > 1048576))
                   \(restriction)
                 ORDER BY COALESCE((
                     SELECT MAX(policy.updated_at) FROM availability_overrides policy
                     JOIN remote_items root ON root.id = policy.remote_id
                     WHERE policy.policy = 'keep_downloaded' AND
                       (policy.remote_id = item.id OR (policy.recursive = 1 AND
                        (root.is_root = 1 OR substr(item.relative_path, 1, length(root.relative_path) + 1) = root.relative_path || '/')))
                 ), 0) DESC, COALESCE(queue.last_attempt_at, 0), item.relative_path COLLATE NOCASE
                 LIMIT ?
                """)
            defer { sqlite3_finalize(select) }
            for index in 1...5 { sqlite3_bind_double(select, Int32(index), now.timeIntervalSince1970) }
            for (offset, id) in (ids ?? []).enumerated() { bind(id, to: Int32(offset + 6), in: select) }
            sqlite3_bind_int64(select, Int32(6 + (ids?.count ?? 0)), Int64(limit))
            var rows: [(HydrationCandidate, String?)] = []
            while true {
                let result = sqlite3_step(select)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW, let id = textColumn(select, index: 0),
                      let path = textColumn(select, index: 1) else { throw sqliteError() }
                let size = sqlite3_column_int64(select, 2), etag = textColumn(select, index: 3)
                let attempt = HydrationAttempt(remoteID: id, token: UUID().uuidString, relativePath: path,
                    expectedSize: size, expectedETag: etag, expectedCTag: textColumn(select, index: 4))
                rows.append((HydrationCandidate(remoteID: id, relativePath: path, expectedSize: size, attempt: attempt), etag))
            }
            return rows
        }
        func availableSlots() throws -> Int {
            let active = try prepare("SELECT COUNT(*) FROM hydration_queue WHERE \(NASUploadPolicy.syncableFileSQL("relative_path")) AND ((status='requested' AND COALESCE(last_attempt_at, 0) > ? - 900) OR (status='downloading' AND COALESCE(last_attempt_at, 0) > ? - 900))")
            defer { sqlite3_finalize(active) }
            sqlite3_bind_double(active, 1, now.timeIntervalSince1970)
            sqlite3_bind_double(active, 2, now.timeIntervalSince1970)
            guard sqlite3_step(active) == SQLITE_ROW else { throw sqliteError() }
            return min(limit, max(0, DownloadAdmissionController.maximumConcurrentDownloads - Int(sqlite3_column_int64(active, 0))))
        }
        guard try availableSlots() > 0 else { return [] }
        let searchLimit = DownloadAdmissionController.maximumConcurrentDownloads
        let shortlist = try selectCandidates(ids: nil, limit: searchLimit).map { $0.0.remoteID }
        guard !shortlist.isEmpty else { return [] }
        try execute("BEGIN IMMEDIATE")
        do {
            // A requested item may still be in URL resolution or a coordinated
            // foreground read for up to 600 seconds. Its lease must outlive
            // that wait; expiring it after 60 seconds reissues system work.
            let available = try availableSlots()
            guard available > 0 else { try execute("COMMIT"); return [] }
            let rows = try selectCandidates(ids: shortlist, limit: available)
            let reserve = try prepare("""
                INSERT INTO hydration_queue(remote_id, relative_path, expected_size, expected_etag, expected_ctag,
                    status, attempt_count, last_attempt_at, downloaded_bytes, attempt_id)
                VALUES (?, ?, ?, ?, ?, 'requested', 1, ?, 0, ?)
                ON CONFLICT(remote_id) DO UPDATE SET status='requested',
                    relative_path=excluded.relative_path, expected_size=excluded.expected_size,
                    expected_etag=excluded.expected_etag, expected_ctag=excluded.expected_ctag,
                    attempt_count=hydration_queue.attempt_count+1,
                    last_attempt_at=excluded.last_attempt_at, completed_at=NULL, last_error=NULL, downloaded_bytes=0,
                    attempt_id=excluded.attempt_id
                """)
            defer { sqlite3_finalize(reserve) }
            for (candidate, etag) in rows {
                sqlite3_reset(reserve); sqlite3_clear_bindings(reserve)
                bind(candidate.remoteID, to: 1, in: reserve); bind(candidate.relativePath, to: 2, in: reserve)
                sqlite3_bind_int64(reserve, 3, candidate.expectedSize); bind(etag, to: 4, in: reserve)
                bind(candidate.attempt?.expectedCTag, to: 5, in: reserve)
                sqlite3_bind_double(reserve, 6, now.timeIntervalSince1970)
                bind(candidate.attempt?.token, to: 7, in: reserve)
                try stepDone(reserve)
            }
            try execute("COMMIT")
            return rows.map { $0.0 }
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func reserveHydrationCandidates(limit: Int, now: Date = Date()) throws -> [HydrationCandidate] {
        guard limit > 0 else { return [] }
        try execute("BEGIN IMMEDIATE")
        do {
            let select = try prepare(
                """
                SELECT remote_id, relative_path, expected_size, expected_etag, expected_ctag
                 FROM hydration_queue
                 WHERE \(NASUploadPolicy.syncableFileSQL("relative_path")) AND (status = 'queued'
                    OR (status = 'failed'
                        AND COALESCE(last_attempt_at, 0) <= ? -
                            CASE
                                WHEN attempt_count >= 3 THEN 120
                                ELSE 15 * (1 << attempt_count)
                            END))
                 ORDER BY expected_size ASC, relative_path COLLATE NOCASE
                 LIMIT ?
                """
            )
            defer { sqlite3_finalize(select) }
            sqlite3_bind_double(select, 1, now.timeIntervalSince1970)
            sqlite3_bind_int64(select, 2, Int64(limit))
            var candidates: [HydrationCandidate] = []
            while true {
                let step = sqlite3_step(select)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW,
                      let id = textColumn(select, index: 0),
                      let path = textColumn(select, index: 1) else {
                    throw sqliteError()
                }
                candidates.append(HydrationCandidate(
                    remoteID: id,
                    relativePath: path,
                    expectedSize: sqlite3_column_int64(select, 2),
                    attempt: HydrationAttempt(remoteID: id, token: UUID().uuidString, relativePath: path,
                        expectedSize: sqlite3_column_int64(select, 2), expectedETag: textColumn(select, index: 3),
                        expectedCTag: textColumn(select, index: 4))
                ))
            }

            let update = try prepare(
                """
                UPDATE hydration_queue
                   SET status = 'requested', attempt_count = attempt_count + 1,
                       last_attempt_at = ?, last_error = NULL, completed_at = NULL, downloaded_bytes = 0, attempt_id = ?
                 WHERE remote_id = ?
                """
            )
            defer { sqlite3_finalize(update) }
            for candidate in candidates {
                sqlite3_reset(update)
                sqlite3_clear_bindings(update)
                sqlite3_bind_double(update, 1, now.timeIntervalSince1970)
                bind(candidate.attempt?.token, to: 2, in: update)
                bind(candidate.remoteID, to: 3, in: update)
                try stepDone(update)
            }
            try execute("COMMIT")
            return candidates
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func reserveUserRequestedHydrationCandidates(
        inSubtrees itemIDs: [String],
        limit: Int,
        now: Date = Date()
    ) throws -> [HydrationCandidate] {
        guard !itemIDs.isEmpty, limit > 0 else { return [] }
        let roots = itemIDs.enumerated().map { index, _ in
            index == 0 ? "SELECT ?" : "UNION SELECT ?"
        }.joined(separator: "\n")
        let select = try prepare(
            """
            WITH RECURSIVE subtree(id) AS (
                \(roots)
                UNION ALL
                SELECT item.id
                  FROM remote_items item
                  JOIN subtree parent ON item.parent_id = parent.id
            )
            SELECT queue.remote_id, queue.relative_path, queue.expected_size, queue.expected_etag, queue.expected_ctag
              FROM hydration_queue queue
              JOIN subtree ON subtree.id = queue.remote_id
             WHERE queue.status = 'queued' AND \(NASUploadPolicy.syncableFileSQL("queue.relative_path"))
             ORDER BY COALESCE(queue.last_attempt_at, 0), queue.relative_path COLLATE NOCASE
             LIMIT ?
            """
        )
        defer { sqlite3_finalize(select) }
        for (index, itemID) in itemIDs.enumerated() {
            bind(itemID, to: Int32(index + 1), in: select)
        }
        sqlite3_bind_int64(select, Int32(itemIDs.count + 1), Int64(limit))
        var candidates: [HydrationCandidate] = []
        while true {
            let step = sqlite3_step(select)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW,
                  let id = textColumn(select, index: 0),
                  let path = textColumn(select, index: 1) else {
                throw sqliteError()
            }
            candidates.append(HydrationCandidate(
                remoteID: id,
                relativePath: path,
                expectedSize: sqlite3_column_int64(select, 2),
                attempt: HydrationAttempt(remoteID: id, token: UUID().uuidString, relativePath: path,
                    expectedSize: sqlite3_column_int64(select, 2), expectedETag: textColumn(select, index: 3),
                    expectedCTag: textColumn(select, index: 4))
            ))
        }
        guard !candidates.isEmpty else { return [] }

        try execute("BEGIN IMMEDIATE")
        do {
            let update = try prepare(
                """
                UPDATE hydration_queue
                   SET status = 'requested', attempt_count = attempt_count + 1,
                       last_attempt_at = ?, last_error = NULL, completed_at = NULL, downloaded_bytes = 0, attempt_id = ?
                 WHERE remote_id = ? AND status = 'queued'
                   AND expected_size = ? AND expected_etag IS ? AND relative_path = ?
                   AND expected_ctag IS ?
                """
            )
            defer { sqlite3_finalize(update) }
            var reserved: [HydrationCandidate] = []
            for candidate in candidates {
                sqlite3_reset(update)
                sqlite3_clear_bindings(update)
                sqlite3_bind_double(update, 1, now.timeIntervalSince1970)
                bind(candidate.attempt?.token, to: 2, in: update)
                bind(candidate.remoteID, to: 3, in: update)
                sqlite3_bind_int64(update, 4, candidate.expectedSize)
                bind(candidate.attempt?.expectedETag, to: 5, in: update)
                bind(candidate.relativePath, to: 6, in: update)
                bind(candidate.attempt?.expectedCTag, to: 7, in: update)
                try stepDone(update)
                if sqlite3_changes(connection) > 0 { reserved.append(candidate) }
            }
            try execute("COMMIT")
            return reserved
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func activeHydrationCandidates(limit: Int) throws -> [HydrationCandidate] {
        guard limit > 0 else { return [] }
        let statement = try prepare(
            """
            SELECT remote_id, relative_path, expected_size, downloaded_bytes, status, attempt_id, expected_etag, expected_ctag
             FROM hydration_queue
             WHERE status IN ('requested', 'downloading') AND \(NASUploadPolicy.syncableFileSQL("relative_path"))
             ORDER BY CASE status WHEN 'downloading' THEN 0 ELSE 1 END,
                      CASE WHEN status = 'downloading' THEN last_attempt_at END DESC,
                      CASE WHEN status = 'requested' THEN last_attempt_at END,
                      expected_size, relative_path COLLATE NOCASE
             LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(limit))
        var candidates: [HydrationCandidate] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return candidates }
            guard step == SQLITE_ROW,
                  let id = textColumn(statement, index: 0),
                  let path = textColumn(statement, index: 1) else {
                throw sqliteError()
            }
            let size = sqlite3_column_int64(statement, 2)
            let token = textColumn(statement, index: 5)
            let etag = textColumn(statement, index: 6)
            let ctag = textColumn(statement, index: 7)
            let attempt: HydrationAttempt?
            if let token {
                attempt = HydrationAttempt(remoteID: id, token: token, relativePath: path,
                    expectedSize: size, expectedETag: etag, expectedCTag: ctag)
            } else { attempt = nil }
            candidates.append(HydrationCandidate(
                remoteID: id,
                relativePath: path,
                expectedSize: sqlite3_column_int64(statement, 2),
                downloadedBytes: sqlite3_column_int64(statement, 3),
                isDownloading: textColumn(statement, index: 4) == "downloading",
                attempt: attempt
            ))
        }
    }

    /// A File Provider request may supersede a queued repair reservation. It
    /// tracks only existing pin queue rows; ordinary on-demand reads create none.
    public func beginHydrationAttempt(for expected: RemoteDriveItem, now: Date = Date()) throws -> HydrationAttempt? {
        let token = UUID().uuidString
        let statement = try prepare("""
            UPDATE hydration_queue
               SET attempt_id = CASE WHEN status = 'requested' AND expected_size = ?
                       AND expected_etag IS ? AND expected_ctag IS ? AND relative_path = ? THEN COALESCE(attempt_id, ?) ELSE ? END,
                   attempt_count = CASE WHEN status = 'requested' THEN attempt_count ELSE attempt_count + 1 END,
                   status = 'downloading', downloaded_bytes = 0,
                   expected_size = ?, expected_etag = ?, expected_ctag = ?, relative_path = ?,
                   last_attempt_at = ?, completed_at = NULL, last_error = NULL
             WHERE remote_id = ? AND EXISTS (
                SELECT 1 FROM remote_items item
                 WHERE item.id = hydration_queue.remote_id AND item.is_folder = 0
                   AND item.size = ? AND item.etag IS ? AND item.ctag IS ? AND item.relative_path = ?
             ) RETURNING attempt_id
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, expected.size)
        bind(expected.eTag, to: 2, in: statement)
        bind(expected.cTag, to: 3, in: statement)
        bind(expected.relativePath, to: 4, in: statement)
        bind(token, to: 5, in: statement)
        bind(token, to: 6, in: statement)
        sqlite3_bind_int64(statement, 7, expected.size)
        bind(expected.eTag, to: 8, in: statement)
        bind(expected.cTag, to: 9, in: statement)
        bind(expected.relativePath, to: 10, in: statement)
        sqlite3_bind_double(statement, 11, now.timeIntervalSince1970)
        bind(expected.id, to: 12, in: statement)
        sqlite3_bind_int64(statement, 13, expected.size)
        bind(expected.eTag, to: 14, in: statement)
        bind(expected.cTag, to: 15, in: statement)
        bind(expected.relativePath, to: 16, in: statement)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW, let acceptedToken = textColumn(statement, index: 0) else { throw sqliteError() }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw sqliteError() }
        return HydrationAttempt(remoteID: expected.id, token: acceptedToken, relativePath: expected.relativePath,
            expectedSize: expected.size, expectedETag: expected.eTag, expectedCTag: expected.cTag,
            isProviderFetch: true)
    }

    @discardableResult
    public func markHydrationProgress(attempt: HydrationAttempt, bytes: Int64, now: Date = Date()) throws -> Bool {
        try updateHydrationAttempt(attempt, status: "downloading", bytes: bytes, error: nil, now: now)
    }

    @discardableResult
    public func markHydrationCompleted(attempt: HydrationAttempt, bytes: Int64, now: Date = Date()) throws -> Bool {
        guard bytes == attempt.expectedSize else { return false }
        return try updateHydrationAttempt(attempt, status: "completed", bytes: bytes, error: nil, now: now)
    }

    @discardableResult
    /// Backpressure cancels only this background read attempt, retaining its
    /// durable intent. Late progress/failure cannot mutate the queued attempt.
    public func deferHydrationAttempt(_ attempt: HydrationAttempt, now: Date = Date()) throws -> Bool {
        try updateHydrationAttempt(attempt, status: "queued", bytes: nil, error: nil, now: now)
    }

    public func markHydrationFailed(attempt: HydrationAttempt, error: String, now: Date = Date()) throws -> Bool {
        try updateHydrationAttempt(attempt, status: "failed", bytes: nil, error: String(error.prefix(1_000)),
            now: now, allowDownloading: attempt.isProviderFetch)
    }

    /// Physical pin verification and queue acknowledgement share one write
    /// transaction. A superseded reservation must not publish stale presence.
    @discardableResult
    public func recordVerifiedHydration(attempt: HydrationAttempt, bytes: Int64, now: Date = Date()) throws -> Bool {
        guard bytes == attempt.expectedSize else { return false }
        try execute("BEGIN IMMEDIATE")
        do {
            let query = try prepare("""
                SELECT queue.status FROM hydration_queue queue JOIN remote_items item ON item.id = queue.remote_id
                 WHERE queue.remote_id = ? AND queue.attempt_id = ?
                   AND queue.relative_path = ? AND queue.expected_size = ? AND queue.expected_etag IS ?
                   AND queue.status IN ('requested', 'downloading', 'completed')
                   AND item.relative_path = ? AND item.size = ? AND item.etag IS ?
                   AND item.is_folder = 0 AND item.availability_policy = 'keep_downloaded'
                   AND queue.expected_ctag IS ? AND item.ctag IS ?
                """)
            bind(attempt.remoteID, to: 1, in: query)
            bind(attempt.token, to: 2, in: query)
            bind(attempt.relativePath, to: 3, in: query)
            sqlite3_bind_int64(query, 4, attempt.expectedSize)
            bind(attempt.expectedETag, to: 5, in: query)
            bind(attempt.relativePath, to: 6, in: query)
            sqlite3_bind_int64(query, 7, attempt.expectedSize)
            bind(attempt.expectedETag, to: 8, in: query)
            bind(attempt.expectedCTag, to: 9, in: query)
            bind(attempt.expectedCTag, to: 10, in: query)
            let result = sqlite3_step(query)
            let status = result == SQLITE_ROW ? textColumn(query, index: 0) : nil
            sqlite3_finalize(query)
            guard result == SQLITE_ROW || result == SQLITE_DONE else { throw sqliteError() }
            guard let status else { try execute("COMMIT"); return false }
            if status != "completed" {
                guard try updateHydrationAttempt(attempt, status: "completed", bytes: bytes, error: nil, now: now) else {
                    try execute("ROLLBACK"); return false
                }
            }
            _ = try recordVerifiedLocalPresence([attempt.remoteID], present: true, now: now, notifyFiles: false)
            try execute("COMMIT")
            return true
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// One SQL statement fences the attempt, queue version and canonical item.
    /// Completed/failed attempts cannot be reopened by their late progress.
    func updateHydrationAttempt(_ attempt: HydrationAttempt, status: String,
                                        bytes: Int64?, error: String?, now: Date,
                                        allowDownloading: Bool = true) throws -> Bool {
        let statement = try prepare("""
            UPDATE hydration_queue
               SET status = ?,
                   downloaded_bytes = CASE WHEN ? IS NULL THEN downloaded_bytes
                       ELSE MAX(downloaded_bytes, MAX(0, MIN(expected_size, ?))) END,
                   last_attempt_at = ?,
                   completed_at = CASE WHEN ? = 'completed' THEN ? ELSE completed_at END,
                   attempt_count = CASE WHEN ? = 'completed' THEN 0 ELSE attempt_count END,
                   last_error = ?
             WHERE remote_id = ? AND attempt_id = ? AND relative_path = ?
               AND expected_size = ? AND expected_etag IS ? AND expected_ctag IS ?
               AND status IN ('requested', 'downloading')
               AND EXISTS (SELECT 1 FROM remote_items item
                    WHERE item.id = hydration_queue.remote_id AND item.is_folder = 0
                      AND item.size = ? AND item.etag IS ? AND item.ctag IS ? AND item.relative_path = ?)
               AND (? = 1 OR status = 'requested')
            """)
        defer { sqlite3_finalize(statement) }
        bind(status, to: 1, in: statement)
        if let bytes {
            sqlite3_bind_int64(statement, 2, bytes); sqlite3_bind_int64(statement, 3, bytes)
        } else {
            sqlite3_bind_null(statement, 2); sqlite3_bind_null(statement, 3)
        }
        sqlite3_bind_double(statement, 4, now.timeIntervalSince1970)
        bind(status, to: 5, in: statement)
        sqlite3_bind_double(statement, 6, now.timeIntervalSince1970)
        bind(status, to: 7, in: statement)
        bind(error, to: 8, in: statement)
        bind(attempt.remoteID, to: 9, in: statement)
        bind(attempt.token, to: 10, in: statement)
        bind(attempt.relativePath, to: 11, in: statement)
        sqlite3_bind_int64(statement, 12, attempt.expectedSize)
        bind(attempt.expectedETag, to: 13, in: statement)
        bind(attempt.expectedCTag, to: 14, in: statement)
        sqlite3_bind_int64(statement, 15, attempt.expectedSize)
        bind(attempt.expectedETag, to: 16, in: statement)
        bind(attempt.expectedCTag, to: 17, in: statement)
        bind(attempt.relativePath, to: 18, in: statement)
        sqlite3_bind_int(statement, 19, allowDownloading ? 1 : 0)
        try stepDone(statement)
        return sqlite3_changes(connection) > 0
    }

    // Source-compatible legacy entry points can update only pre-migration,
    // unfenced rows. Never infer a new attempt on behalf of an old callback.
    public func markHydrationDownloading(remoteID: String) throws {
        try updateHydration(
            remoteID: remoteID,
            sql: "UPDATE hydration_queue SET status = 'downloading', downloaded_bytes = 0, last_attempt_at = strftime('%s','now'), last_error = NULL WHERE remote_id = ? AND attempt_id IS NULL AND status NOT IN ('completed', 'failed')"
        )
    }

    public func markHydrationProgress(remoteID: String, bytes: Int64) throws {
        let statement = try prepare(
            """
            UPDATE hydration_queue
               SET status = 'downloading', downloaded_bytes = MAX(downloaded_bytes, MAX(0, MIN(expected_size, ?))),
                   last_attempt_at = ?, last_error = NULL
             WHERE remote_id = ? AND attempt_id IS NULL AND status NOT IN ('completed', 'failed')
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, bytes)
        sqlite3_bind_double(statement, 2, Date().timeIntervalSince1970)
        bind(remoteID, to: 3, in: statement)
        try stepDone(statement)
    }

    public func markAcknowledgedZeroByteHydrationsCompleted(now: Date = Date()) throws -> Int {
        let statement = try prepare(
            """
            UPDATE hydration_queue
               SET status = 'completed', completed_at = ?, downloaded_bytes = 0, last_error = NULL
             WHERE expected_size = 0
               AND attempt_count > 0
               AND status IN ('requested', 'downloading', 'failed') AND attempt_id IS NULL
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
        try stepDone(statement)
        return Int(sqlite3_changes(connection))
    }

    public func markHydrationCompleted(remoteID: String, bytes: Int64, now: Date = Date()) throws {
        let statement = try prepare(
            """
            UPDATE hydration_queue
               SET status = 'completed', completed_at = ?, downloaded_bytes = ?,
                   attempt_count = 0, last_error = NULL
             WHERE remote_id = ? AND attempt_id IS NULL
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
        sqlite3_bind_int64(statement, 2, bytes)
        bind(remoteID, to: 3, in: statement)
        try stepDone(statement)
    }

    public func markHydrationMaterialized(remoteIDs: [String], now: Date = Date()) throws -> Int {
        guard !remoteIDs.isEmpty else { return 0 }
        let statement = try prepare(
            """
            UPDATE hydration_queue
               SET status = 'completed', completed_at = ?, downloaded_bytes = expected_size,
                   attempt_count = 0, last_error = NULL
             WHERE remote_id = ? AND status != 'completed'
            """
        )
        defer { sqlite3_finalize(statement) }
        try execute("BEGIN IMMEDIATE")
        do {
            var changed = 0
            for remoteID in remoteIDs {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
                bind(remoteID, to: 2, in: statement)
                try stepDone(statement)
                changed += Int(sqlite3_changes(connection))
            }
            try execute("COMMIT")
            return changed
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func reconcileHydrationMaterializedSet(
        remoteIDs: [String],
        now: Date = Date()
    ) throws -> (completed: Int, requeued: Int) {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("CREATE TEMP TABLE IF NOT EXISTS current_materialized_ids (id TEXT PRIMARY KEY NOT NULL)")
            try execute("DELETE FROM current_materialized_ids")
            let insert = try prepare("INSERT OR IGNORE INTO current_materialized_ids(id) VALUES (?)")
            defer { sqlite3_finalize(insert) }
            for remoteID in remoteIDs {
                sqlite3_reset(insert)
                sqlite3_clear_bindings(insert)
                bind(remoteID, to: 1, in: insert)
                try stepDone(insert)
            }

            try execute(
                """
                UPDATE hydration_queue
                   SET status = 'queued', completed_at = NULL, downloaded_bytes = 0,
                       attempt_count = 0, last_error = '本地内容已被释放，等待重新下载'
                 WHERE status = 'completed'
                   AND remote_id NOT IN (SELECT id FROM current_materialized_ids)
                """
            )
            let requeued = Int(sqlite3_changes(connection))
            try execute(
                """
                UPDATE hydration_queue
                   SET status = 'completed', completed_at = \(now.timeIntervalSince1970),
                       downloaded_bytes = expected_size, attempt_count = 0, last_error = NULL
                 WHERE status != 'completed'
                   AND remote_id IN (SELECT id FROM current_materialized_ids)
                """
            )
            let completed = Int(sqlite3_changes(connection))
            try execute("COMMIT")
            return (completed, requeued)
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func markHydrationFailed(remoteID: String, error: String, now: Date = Date()) throws {
        let statement = try prepare(
            """
            UPDATE hydration_queue
               SET status = 'failed', last_error = ?, last_attempt_at = ?
             WHERE remote_id = ? AND attempt_id IS NULL AND status != 'completed'
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(String(error.prefix(1_000)), to: 1, in: statement)
        sqlite3_bind_double(statement, 2, now.timeIntervalSince1970)
        bind(remoteID, to: 3, in: statement)
        try stepDone(statement)
    }

    public func deferHydrationRequest(remoteID: String, error: String) throws {
        let statement = try prepare(
            """
            UPDATE hydration_queue
               SET status = 'queued', last_error = ?
             WHERE remote_id = ? AND status != 'completed' AND attempt_id IS NULL
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(String(error.prefix(1_000)), to: 1, in: statement)
        bind(remoteID, to: 2, in: statement)
        try stepDone(statement)
    }

    public func requeueFailedHydrations(maximumAttempts: Int = 10) throws -> Int {
        let statement = try prepare(
            """
            UPDATE hydration_queue
               SET status = 'queued'
             WHERE status = 'failed' AND attempt_count < ?
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(maximumAttempts))
        try stepDone(statement)
        return Int(sqlite3_changes(connection))
    }
}
