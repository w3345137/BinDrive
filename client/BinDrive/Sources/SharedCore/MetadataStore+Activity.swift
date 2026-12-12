import Foundation
import SQLite3
import Darwin

extension MetadataStore {
    @discardableResult
    public func startTransfer(
        direction: TransferDirection,
        relativePath: String,
        totalBytes: Int64,
        requestSource: DownloadRequestSource = .unknown,
        operationID: String? = nil,
        now: Date = Date()
    ) throws -> String {
        let id = operationID.map { "kernel:" + $0 } ?? UUID().uuidString
        if operationID != nil {
            let retry = try prepare("""
                UPDATE transfer_history SET status='active', updated_at=?, transferred_bytes=0,
                    completed_at=NULL,error_message=NULL,owner_pid=?
                WHERE id=? AND status IN ('failed','cancelled')
                """)
            defer { sqlite3_finalize(retry) }
            sqlite3_bind_double(retry, 1, now.timeIntervalSince1970)
            sqlite3_bind_int(retry, 2, ProcessInfo.processInfo.processIdentifier)
            bind(id, to: 3, in: retry)
            try stepDone(retry)
            let existing = try prepare("SELECT 1 FROM transfer_history WHERE id=?")
            defer { sqlite3_finalize(existing) }
            bind(id, to: 1, in: existing)
            let result = sqlite3_step(existing)
            if result == SQLITE_ROW { return id }
            guard result == SQLITE_DONE else { throw sqliteError() }
        }
        if requestSource != .unknown {
            let context = try prepare("INSERT OR IGNORE INTO transfer_request_context(transfer_id,source) VALUES (?,?)")
            defer { sqlite3_finalize(context) }
            bind(id, to: 1, in: context)
            bind(requestSource.rawValue, to: 2, in: context)
            try stepDone(context)
        }
        let statement = try prepare(
            """
            INSERT INTO transfer_history(
                id, direction, relative_path, total_bytes, transferred_bytes,
                status, started_at, updated_at, completed_at, error_message, owner_pid
            ) VALUES (?, ?, ?, ?, 0, 'active', ?, ?, NULL, NULL, ?)
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(id, to: 1, in: statement)
        bind(direction.rawValue, to: 2, in: statement)
        bind(relativePath, to: 3, in: statement)
        sqlite3_bind_int64(statement, 4, max(totalBytes, 0))
        sqlite3_bind_double(statement, 5, now.timeIntervalSince1970)
        sqlite3_bind_double(statement, 6, now.timeIntervalSince1970)
        sqlite3_bind_int(statement, 7, ProcessInfo.processInfo.processIdentifier)
        try stepDone(statement)
        try pruneTransferHistory()
        return id
    }

    public func updateTransfer(
        id: String,
        transferredBytes: Int64,
        totalBytes: Int64? = nil,
        now: Date = Date()
    ) throws {
        let statement = try prepare(
            """
            UPDATE transfer_history
               SET transferred_bytes = max(transferred_bytes, ?),
                   total_bytes = CASE WHEN ? IS NULL THEN total_bytes ELSE max(total_bytes, ?) END,
                   updated_at = ?
             WHERE id = ? AND status = 'active'
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, max(transferredBytes, 0))
        if let totalBytes {
            sqlite3_bind_int64(statement, 2, max(totalBytes, 0))
            sqlite3_bind_int64(statement, 3, max(totalBytes, 0))
        } else {
            sqlite3_bind_null(statement, 2)
            sqlite3_bind_null(statement, 3)
        }
        sqlite3_bind_double(statement, 4, now.timeIntervalSince1970)
        bind(id, to: 5, in: statement)
        try stepDone(statement)
    }

    public func resolveFinderCreationFailure(requestID: String) throws {
        _ = try reconcileRetriedUploadPresentation(transferIDs: ["kernel:finder-create:" + requestID])
    }

    public func completeTransfer(
        id: String,
        transferredBytes: Int64,
        now: Date = Date()
    ) throws {
        let statement = try prepare(
            """
            UPDATE transfer_history
               SET transferred_bytes = max(transferred_bytes, ?),
                   total_bytes = max(total_bytes, ?), status = 'completed',
                   updated_at = ?, completed_at = ?, error_message = NULL
             WHERE id = ? AND status = 'active'
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, max(transferredBytes, 0))
        sqlite3_bind_int64(statement, 2, max(transferredBytes, 0))
        sqlite3_bind_double(statement, 3, now.timeIntervalSince1970)
        sqlite3_bind_double(statement, 4, now.timeIntervalSince1970)
        bind(id, to: 5, in: statement)
        try stepDone(statement)
    }

    /// A cancelled download has no unsent local changes. Upload cancellation
    /// remains a failure until its local payload has reached the server.
    public func deferDownloadTransfer(id: String, reason: String, now: Date = Date()) throws {
        let statement = try prepare("UPDATE transfer_history SET status='cancelled',updated_at=?,completed_at=?,error_message=? WHERE id=? AND direction='download' AND status='active'")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, now.timeIntervalSince1970)
        bind(NASActivityMessage.waitingForRetry + " · " + reason, to: 3, in: statement)
        bind(id, to: 4, in: statement)
        try stepDone(statement)
    }

    public func failTransfer(id: String, error: Error, now: Date = Date()) throws {
        let nsError = error as NSError
        let cancelled = error is CancellationError ||
            (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) ||
            (nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.userCancelled.rawValue)
        guard cancelled else { return try failTransfer(id: id, error: error.localizedDescription, now: now) }
        let statement = try prepare("UPDATE transfer_history SET status = CASE WHEN direction = 'download' THEN 'cancelled' ELSE 'failed' END, updated_at=?, completed_at=?, error_message=? WHERE id=? AND status='active'")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, now.timeIntervalSince1970)
        bind(error.localizedDescription, to: 3, in: statement)
        bind(id, to: 4, in: statement)
        try stepDone(statement)
    }

    public func failTransfer(id: String, error: String, now: Date = Date()) throws {
        let statement = try prepare(
            """
            UPDATE transfer_history
               SET status = 'failed', updated_at = ?, completed_at = ?, error_message = ?
             WHERE id = ? AND status = 'active'
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, now.timeIntervalSince1970)
        bind(String(error.prefix(500)), to: 3, in: statement)
        bind(id, to: 4, in: statement)
        try stepDone(statement)
    }

    /// New records carry their process owner. Detect a dead process without
    /// waiting for the legacy 30-minute fallback or timing out a live slow upload.
    @discardableResult
    func reconcileInterruptedTransfers(
        now: Date = Date(),
        processIsAlive: (Int32) -> Bool = { pid in
            kill(pid, 0) == 0 || errno != ESRCH
        }
    ) throws -> Int {
        let active = try prepare("SELECT id, owner_pid, updated_at FROM transfer_history WHERE status = 'active'")
        var expired: [String] = []
        while sqlite3_step(active) == SQLITE_ROW {
            guard let id = textColumn(active, index: 0) else { continue }
            let hasOwner = sqlite3_column_type(active, 1) != SQLITE_NULL
            let owner = sqlite3_column_int(active, 1)
            if (hasOwner && owner > 0 && !processIsAlive(owner)) ||
                (!hasOwner && sqlite3_column_double(active, 2) < now.addingTimeInterval(-30 * 60).timeIntervalSince1970) {
                expired.append(id)
            }
        }
        sqlite3_finalize(active)
        for id in expired {
            let update = try prepare("""
                UPDATE transfer_history SET status='failed', completed_at=?, updated_at=?,
                       error_message='传输进程已中断，可重新尝试'
                 WHERE id=? AND status='active'
                """)
            sqlite3_bind_double(update, 1, now.timeIntervalSince1970)
            sqlite3_bind_double(update, 2, now.timeIntervalSince1970)
            bind(id, to: 3, in: update)
            try stepDone(update)
            sqlite3_finalize(update)
        }
        return expired.count
    }

    /// 最近一段时间内已经完成的字节数，用来估算小文件吞吐。
    /// 只看进行中的传输增量时，小文件在两个采样点之间就完成了，速度会长期显示 0。
    public func completedTransferBytes(since date: Date) throws -> (upload: Int64, download: Int64) {
        let statement = try prepare("""
            SELECT direction, COALESCE(SUM(total_bytes), 0)
              FROM transfer_history
             WHERE status = 'completed' AND completed_at >= ?
             GROUP BY direction
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, date.timeIntervalSince1970)
        var upload: Int64 = 0, download: Int64 = 0
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, let raw = sqlite3_column_text(statement, 0) else {
                throw MetadataStoreError.sqlite(String(cString: sqlite3_errmsg(connection)))
            }
            let direction = String(cString: raw)
            let bytes = sqlite3_column_int64(statement, 1)
            if direction == TransferDirection.upload.rawValue { upload += bytes } else { download += bytes }
        }
        return (upload, download)
    }

    public func recentTransfers(
        direction: TransferDirection,
        limit: Int,
        reconcileRetiredStatus: Bool = false
    ) throws -> [TransferRecord] {
        guard limit > 0 else { return [] }
        if !isReadOnly { try reconcileInterruptedTransfers() }
        let statusProjection = reconcileRetiredStatus
            ? "CASE WHEN ranked.status = 'failed' AND current.status = 'cancelled' THEN 'cancelled' ELSE ranked.status END"
            : "ranked.status"
        let errorProjection = reconcileRetiredStatus
            ? "CASE WHEN ranked.status = 'failed' AND current.status = 'cancelled' THEN NULL ELSE ranked.error_message END"
            : "ranked.error_message"
        let currentJoin = reconcileRetiredStatus
            ? "LEFT JOIN transfer_current current ON current.id = ranked.id"
            : ""
        let statement = try prepare(
            """
            WITH ranked AS (
                SELECT id, direction, relative_path, total_bytes, transferred_bytes,
                       status, started_at, updated_at, completed_at, error_message,
                       ROW_NUMBER() OVER (
                           PARTITION BY direction, lower(relative_path)
                           ORDER BY updated_at DESC, started_at DESC
                       ) AS path_rank
                  FROM transfer_history
                 WHERE direction = ?
            )
            SELECT ranked.id, ranked.direction, ranked.relative_path, ranked.total_bytes, ranked.transferred_bytes,
                   \(statusProjection), ranked.started_at, ranked.updated_at, ranked.completed_at, \(errorProjection),
                   (SELECT source FROM transfer_request_context WHERE transfer_id=ranked.id)
              FROM ranked
              \(currentJoin)
             WHERE ranked.path_rank = 1 \(reconcileRetiredStatus && direction == .download ? "AND " + NASUploadPolicy.syncableFileSQL("ranked.relative_path") : "")
             ORDER BY (ranked.status='active') DESC, ranked.updated_at DESC, ranked.started_at DESC
             LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(direction.rawValue, to: 1, in: statement)
        sqlite3_bind_int64(statement, 2, Int64(limit))
        var records: [TransferRecord] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return records }
            guard result == SQLITE_ROW,
                  let id = textColumn(statement, index: 0),
                  let directionValue = textColumn(statement, index: 1),
                  let decodedDirection = TransferDirection(rawValue: directionValue),
                  let relativePath = textColumn(statement, index: 2),
                  let statusValue = textColumn(statement, index: 5),
                  let status = TransferStatus(rawValue: statusValue) else {
                throw MetadataStoreError.sqlite("传输历史字段无效")
            }
            records.append(TransferRecord(
                id: id,
                direction: decodedDirection,
                relativePath: relativePath,
                totalBytes: sqlite3_column_int64(statement, 3),
                transferredBytes: sqlite3_column_int64(statement, 4),
                status: status,
                startedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 6)),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 7)),
                completedAt: sqlite3_column_type(statement, 8) == SQLITE_NULL
                    ? nil
                    : Date(timeIntervalSince1970: sqlite3_column_double(statement, 8)),
                errorMessage: textColumn(statement, index: 9),
                requestSource: textColumn(statement, index: 10).flatMap(DownloadRequestSource.init(rawValue:)) ?? .unknown
            ))
        }
    }

    @discardableResult
    public func startNamespaceActivity(
        kind: NamespaceActivityKind,
        relativePath: String,
        previousPath: String? = nil,
        now: Date = Date(), itemID: String? = nil, operationID: String? = nil
    ) throws -> String {
        let id = operationID.map { "kernel:" + $0 } ?? itemID.map { kind.rawValue + ":" + $0 } ?? UUID().uuidString
        let statement = try prepare(
            """
            INSERT INTO namespace_activity_history(
                id, kind, relative_path, previous_path, status,
                started_at, updated_at, completed_at, error_message, owner_pid
            ) VALUES (?, ?, ?, ?, 'active', ?, ?, NULL, NULL, ?)
            ON CONFLICT(id) DO UPDATE SET relative_path=excluded.relative_path,
                previous_path=excluded.previous_path,status='active',started_at=excluded.started_at,
                updated_at=excluded.updated_at,completed_at=NULL,error_message=NULL,owner_pid=excluded.owner_pid
            WHERE namespace_activity_history.status != 'completed' OR ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(id, to: 1, in: statement)
        bind(kind.rawValue, to: 2, in: statement)
        bind(relativePath, to: 3, in: statement)
        bind(previousPath, to: 4, in: statement)
        sqlite3_bind_double(statement, 5, now.timeIntervalSince1970)
        sqlite3_bind_double(statement, 6, now.timeIntervalSince1970)
        sqlite3_bind_int(statement, 7, ProcessInfo.processInfo.processIdentifier)
        sqlite3_bind_int(statement, 8, operationID == nil ? 1 : 0)
        try stepDone(statement)
        try pruneNamespaceActivityHistory()
        return id
    }

    public func completeNamespaceActivity(
        id: String,
        relativePath: String? = nil,
        now: Date = Date()
    ) throws {
        let statement = try prepare(
            """
            UPDATE namespace_activity_history
               SET relative_path = COALESCE(?, relative_path), status = 'completed',
                   updated_at = ?, completed_at = ?, error_message = NULL
             WHERE id = ? AND status IN ('active','failed')
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(relativePath, to: 1, in: statement)
        sqlite3_bind_double(statement, 2, now.timeIntervalSince1970)
        sqlite3_bind_double(statement, 3, now.timeIntervalSince1970)
        bind(id, to: 4, in: statement)
        try stepDone(statement)
    }

    /// A committed remote mutation can outlive the process that owned its UI
    /// activity. Only changed canonical paths without a pending intent qualify
    /// for an independent remote confirmation; unchanged failures stay visible.
    public func namespaceActivitiesAwaitingConfirmation() throws -> [(activityID: String, item: RemoteDriveItem)] {
        let statement = try prepare("""
            SELECT h.id, r.id FROM namespace_activity_history h
            JOIN remote_items r ON r.id=substr(h.id,8)
            WHERE h.kind='rename' AND h.status='failed' AND substr(h.id,1,7)='rename:'
              AND r.relative_path != COALESCE(h.previous_path,h.relative_path)
              AND NOT EXISTS (SELECT 1 FROM metadata m WHERE m.key='namespace-operation:' || r.id)
            ORDER BY h.updated_at LIMIT 16
            """)
        defer { sqlite3_finalize(statement) }
        var result: [(activityID: String, item: RemoteDriveItem)] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { throw sqliteError() }
            if let activityID = textColumn(statement, index: 0), let id = textColumn(statement, index: 1),
               let record = try item(id: id) { result.append((activityID, record)) }
        }
    }

    public func confirmRecoveredNamespaceActivity(itemID: String, confirmedPath: String) throws {
        guard try namespaceOperation(itemID: itemID) == nil,
              try item(id: itemID)?.relativePath == confirmedPath else { return }
        let statement = try prepare("""
            UPDATE namespace_activity_history SET relative_path=?,status='completed',
                updated_at=?,completed_at=?,error_message=NULL
            WHERE id=? AND status='failed'
            """)
        defer { sqlite3_finalize(statement) }
        bind(confirmedPath, to: 1, in: statement)
        let now = Date().timeIntervalSince1970
        sqlite3_bind_double(statement, 2, now); sqlite3_bind_double(statement, 3, now)
        bind("rename:" + itemID, to: 4, in: statement)
        try stepDone(statement)
    }

    public func failNamespaceActivity(id: String, error: String, now: Date = Date()) throws {
        let statement = try prepare(
            """
            UPDATE namespace_activity_history
               SET status = 'failed', updated_at = ?, completed_at = ?, error_message = ?
             WHERE id = ? AND status = 'active'
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, now.timeIntervalSince1970)
        bind(String(error.prefix(500)), to: 3, in: statement)
        bind(id, to: 4, in: statement)
        try stepDone(statement)
    }

    public func cancelNamespaceActivity(id: String, note: String? = nil, now: Date = Date()) throws {
        let statement = try prepare(
            """
            UPDATE namespace_activity_history
               SET status = 'cancelled', updated_at = ?, completed_at = ?, error_message = ?
             WHERE id = ? AND status IN ('active', 'failed')
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, now.timeIntervalSince1970)
        bind(note.map { String($0.prefix(500)) }, to: 3, in: statement)
        bind(id, to: 4, in: statement)
        try stepDone(statement)
    }

    public func recentNamespaceActivities(limit: Int) throws -> [NamespaceActivityRecord] {
        guard limit > 0 else { return [] }
        if !isReadOnly { try maintainNamespaceActivityState() }
        let statement = try prepare(
            """
            SELECT id, kind, relative_path, previous_path, status,
                   started_at, updated_at, completed_at, error_message
              FROM (SELECT *, ROW_NUMBER() OVER (
                  PARTITION BY kind,CASE WHEN id LIKE 'kernel:%' THEN id ELSE COALESCE(previous_path,relative_path) END
                  ORDER BY updated_at DESC,started_at DESC,id DESC) AS latest
                  FROM namespace_activity_history)
             WHERE latest=1
             ORDER BY (status='active') DESC, updated_at DESC, started_at DESC
             LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(limit))
        var records: [NamespaceActivityRecord] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return records }
            guard result == SQLITE_ROW,
                  let id = textColumn(statement, index: 0),
                  let kindValue = textColumn(statement, index: 1),
                  let kind = NamespaceActivityKind(rawValue: kindValue),
                  let relativePath = textColumn(statement, index: 2),
                  let statusValue = textColumn(statement, index: 4),
                  let status = TransferStatus(rawValue: statusValue) else {
                throw MetadataStoreError.sqlite("文件活动历史字段无效")
            }
            records.append(NamespaceActivityRecord(
                id: id,
                kind: kind,
                relativePath: relativePath,
                previousPath: textColumn(statement, index: 3),
                status: status,
                startedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 5)),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 6)),
                completedAt: sqlite3_column_type(statement, 7) == SQLITE_NULL
                    ? nil
                    : Date(timeIntervalSince1970: sqlite3_column_double(statement, 7)),
                errorMessage: textColumn(statement, index: 8),
                releaseProgress: kind == .releaseSpace ? try releaseProgress(actionID: String(id.dropFirst("release:".count))) : nil,
                releaseIssues: kind == .releaseSpace ? try releaseIssues(actionID: String(id.dropFirst("release:".count)), limit: 8) : []
            ))
        }
    }

    /// End the obsolete attempt's current warning, not its durable upload job.
    /// Exact IDs fence concurrent retries; audit history is intentionally intact.
    @discardableResult
    public func reconcileRetriedUploadPresentation(transferIDs: [String]) throws -> Int {
        guard !transferIDs.isEmpty else { return 0 }
        let statement = try prepare("UPDATE transfer_current SET status='cancelled' WHERE id=? AND direction='upload' AND status='failed'")
        defer { sqlite3_finalize(statement) }
        var changed = 0
        for id in transferIDs {
            sqlite3_reset(statement); sqlite3_clear_bindings(statement)
            bind(id, to: 1, in: statement); try stepDone(statement)
            changed += Int(sqlite3_changes(connection))
        }
        return changed
    }

    /// Retire only the presentation of preflight connectivity failures after
    /// an authenticated request to this NAS/share succeeds. This neither
    /// completes a download nor changes its queue, policy, bytes or history.
    @discardableResult
    public func markRetryableTransportFailure(transferID: String) throws {
        let statement = try prepare("INSERT OR IGNORE INTO transfer_transport_failures(transfer_id) SELECT id FROM transfer_history WHERE id=? AND status='failed'")
        defer { sqlite3_finalize(statement) }
        bind(transferID, to: 1, in: statement)
        try stepDone(statement)
    }

    public func reconcileRecoveredTransportPresentation(before recoveryStartedAt: Date) throws -> Int {
        let statement = try prepare("""
            UPDATE transfer_current SET status='cancelled'
             WHERE status='failed' AND updated_at < ?
               AND (EXISTS (SELECT 1 FROM transfer_transport_failures f WHERE f.transfer_id=transfer_current.id)
                OR (direction='upload' AND error_message IN (
                    '发生SSL错误，无法建立到该服务器的安全连接。',
                    'An SSL error has occurred and a secure connection to the server cannot be made.'))
                OR (direction='download' AND (error_message LIKE '下载前版本校验失败：%' OR error_message LIKE '内核指定版本下载失败：%')
               AND (error_message LIKE '%无法连接服务器%'
                 OR error_message LIKE '%局域网和 Tailscale 均无法连接 NAS%'
                 OR error_message LIKE '%NAS 链路正在重建%'
                 OR error_message LIKE '%网络连接已中断%'
                 OR error_message LIKE '%发生SSL错误，无法建立到该服务器的安全连接%'
                 OR error_message LIKE '%kCFErrorDomainCFNetwork%'
                 OR error_message LIKE '%NASServiceError错误7%'
                 OR error_message LIKE '%NAS 链路短暂波动%'
                 OR error_message LIKE '%NSURLErrorDomain错误-1001%')))
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, recoveryStartedAt.timeIntervalSince1970)
        try stepDone(statement)
        return Int(sqlite3_changes(connection))
    }

    /// Retires failed download rows in `transfer_current` when the user triggers
    /// manual retry so stale single-file errors clear immediately while keeping
    /// `transfer_history` intact, and returns the distinct relative paths to
    /// re-request via File Provider.
    public func retireFailedDownloadsForManualRetry(before cutoff: Date = Date(), limit: Int = 20) throws -> [String] {
        guard limit > 0 else { return [] }
        let select = try prepare("""
            SELECT DISTINCT relative_path
              FROM transfer_current
             WHERE direction='download' AND status='failed' AND updated_at <= ?
             ORDER BY updated_at DESC
             LIMIT ?
            """)
        defer { sqlite3_finalize(select) }
        sqlite3_bind_double(select, 1, cutoff.timeIntervalSince1970)
        sqlite3_bind_int64(select, 2, Int64(limit))
        var paths: [String] = []
        while sqlite3_step(select) == SQLITE_ROW {
            if let path = textColumn(select, index: 0), !path.isEmpty {
                paths.append(path)
            }
        }
        let retire = try prepare("""
            UPDATE transfer_current SET status='cancelled'
             WHERE direction='download' AND status='failed' AND updated_at <= ?
            """)
        defer { sqlite3_finalize(retire) }
        sqlite3_bind_double(retire, 1, cutoff.timeIntervalSince1970)
        try stepDone(retire)
        return paths
    }

    /// Maintenance belongs to a background writer, never to presentation reads.
    public func reconcileActivityState() throws {
        guard !isReadOnly else { throw MetadataStoreError.sqlite("只读连接不能执行活动维护") }
        try reconcileInterruptedTransfers()
        _ = try reconcileStalePendingUploads()
        _ = try prunePendingUploads()
        try maintainNamespaceActivityState()
        try execute("""
            DELETE FROM hydration_queue
             WHERE remote_id NOT IN (
                 SELECT id FROM remote_items WHERE is_folder = 0 AND availability_policy = 'keep_downloaded'
             )
            """)
        // Retire failed keep-downloaded warnings once the item is no longer
        // pinned; transfer_history remains intact for diagnostics.
        try execute("""
            UPDATE transfer_current SET status='cancelled'
             WHERE direction='download' AND status='failed'
               AND EXISTS (SELECT 1 FROM transfer_request_context c
                            WHERE c.transfer_id=transfer_current.id AND c.source='keepDownloaded')
               AND NOT EXISTS (SELECT 1 FROM remote_items i
                                WHERE i.relative_path=transfer_current.relative_path COLLATE NOCASE
                                  AND i.availability_policy='keep_downloaded')
            """)
        // Converge release presentation and prune stale release issues when
        // the latest release_work_actions token completed with zero failures.
        try execute("""
            DELETE FROM release_issues
             WHERE EXISTS (
                 SELECT 1 FROM release_work_actions action
                  WHERE action.action_id = release_issues.action_id
                    AND (action.token != release_issues.token
                         OR (action.failed = 0 AND action.waiting = 0 AND action.completed = action.total))
             )
            """)
        try execute("""
            UPDATE namespace_activity_history
               SET status = 'completed',
                   updated_at = strftime('%s', 'now'),
                   completed_at = COALESCE(completed_at, strftime('%s', 'now')),
                   error_message = NULL
             WHERE kind = 'release_space'
               AND status = 'failed'
               AND substr(id, 1, 8) = 'release:'
               AND NOT EXISTS (
                   SELECT 1 FROM pending_release_space_actions p
                    WHERE p.remote_id = substr(namespace_activity_history.id, 9)
               )
               AND EXISTS (
                   SELECT 1 FROM release_work_actions action
                    WHERE action.action_id = substr(namespace_activity_history.id, 9)
                      AND action.failed = 0 AND action.waiting = 0 AND action.completed = action.total
               )
            """)
    }

    func maintainNamespaceActivityState() throws {
        try reconcileInterruptedNamespaceActivities()
        // Import legacy release requests without coupling a UI read to a write.
        try execute("""
            INSERT OR IGNORE INTO namespace_activity_history(
                id, kind, relative_path, previous_path, status,
                started_at, updated_at, completed_at, error_message, owner_pid
            )
            SELECT 'release:' || action.remote_id, 'release_space', item.relative_path,
                   NULL, 'active', action.updated_at, action.updated_at, NULL, NULL, 0
              FROM pending_release_space_actions action
              JOIN remote_items item ON item.id = action.remote_id
            """)
    }

    @discardableResult
    func reconcileInterruptedNamespaceActivities(
        now: Date = Date(),
        processIsAlive: (Int32) -> Bool = { pid in
            kill(pid, 0) == 0 || errno != ESRCH
        }
    ) throws -> Int {
        let query = try prepare(
            "SELECT id, owner_pid FROM namespace_activity_history WHERE status = 'active' AND kind != 'release_space'"
        )
        var interrupted: [String] = []
        while sqlite3_step(query) == SQLITE_ROW {
            guard let id = textColumn(query, index: 0) else { continue }
            let pid = Int32(sqlite3_column_int(query, 1))
            if pid <= 0 || !processIsAlive(pid) { interrupted.append(id) }
        }
        sqlite3_finalize(query)
        for id in interrupted {
            try failNamespaceActivity(id: id, error: "操作进程已中断，可重新尝试", now: now)
        }
        return interrupted.count
    }

    /// Returns only live transfers without expiring or otherwise mutating history.
    /// Finder Sync polls this lightweight view to badge active items and ancestors.
    public func activeTransfers(limit: Int = 128) throws -> [TransferRecord] {
        guard limit > 0 else { return [] }
        let statement = try prepare(
            """
            SELECT id, direction, relative_path, total_bytes, transferred_bytes,
                   status, started_at, updated_at, completed_at, error_message,
                   (SELECT source FROM transfer_request_context WHERE transfer_id=transfer_history.id)
              FROM transfer_history
             WHERE status = 'active'
             ORDER BY updated_at DESC, started_at DESC
             LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(limit))
        var records: [TransferRecord] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return records }
            guard result == SQLITE_ROW,
                  let id = textColumn(statement, index: 0),
                  let directionValue = textColumn(statement, index: 1),
                  let direction = TransferDirection(rawValue: directionValue),
                  let relativePath = textColumn(statement, index: 2),
                  let statusValue = textColumn(statement, index: 5),
                  let status = TransferStatus(rawValue: statusValue) else {
                throw MetadataStoreError.sqlite("活动传输字段无效")
            }
            records.append(TransferRecord(
                id: id,
                direction: direction,
                relativePath: relativePath,
                totalBytes: sqlite3_column_int64(statement, 3),
                transferredBytes: sqlite3_column_int64(statement, 4),
                status: status,
                startedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 6)),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 7)),
                completedAt: sqlite3_column_type(statement, 8) == SQLITE_NULL
                    ? nil
                    : Date(timeIntervalSince1970: sqlite3_column_double(statement, 8)),
                errorMessage: textColumn(statement, index: 9),
                requestSource: textColumn(statement, index: 10).flatMap(DownloadRequestSource.init(rawValue:)) ?? .unknown
            ))
        }
    }

    /// Complete current state. Limits and age filters belong only to history UI.
    public func transfersForFileProviderBadges(
        limit: Int = 512,
        since: Date = Date().addingTimeInterval(-24 * 60 * 60),
        includeCompleted: Bool = true
    ) throws -> [TransferRecord] {
        // Foreground reads end with their caller. Keep recent failures visible; a
        // retained download continues to own its failure until it is resolved.
        let unfinished = """
            status IN ('active','failed') AND NOT (status='failed' AND direction='download'
                AND ((updated_at < ?
                      AND EXISTS (SELECT 1 FROM transfer_request_context c WHERE c.transfer_id=transfer_current.id
                                  AND c.source IN ('fileViewer','application')))
                  OR EXISTS (SELECT 1 FROM transfer_request_context c WHERE c.transfer_id=transfer_current.id
                             AND c.source='keepDownloaded'))
                AND NOT EXISTS (SELECT 1 FROM remote_items i WHERE i.relative_path=transfer_current.relative_path COLLATE NOCASE
                                AND i.availability_policy='keep_downloaded'))
            """
        let statement = try prepare(
            """
            SELECT id, direction, relative_path, total_bytes, transferred_bytes,
                   status, started_at, updated_at, completed_at, error_message,
                   (SELECT source FROM transfer_request_context WHERE transfer_id=transfer_current.id)
              FROM transfer_current
             WHERE \(includeCompleted ? "1" : unfinished) AND (direction != 'download' OR \(NASUploadPolicy.syncableFileSQL("relative_path")))
             ORDER BY started_at DESC, id
            """
        )
        defer { sqlite3_finalize(statement) }
        if !includeCompleted { sqlite3_bind_double(statement, 1, since.timeIntervalSince1970) }
        var records: [TransferRecord] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return records }
            guard result == SQLITE_ROW,
                  let id = textColumn(statement, index: 0),
                  let directionValue = textColumn(statement, index: 1),
                  let direction = TransferDirection(rawValue: directionValue),
                  let relativePath = textColumn(statement, index: 2),
                  let statusValue = textColumn(statement, index: 5),
                  let status = TransferStatus(rawValue: statusValue) else {
                throw MetadataStoreError.sqlite("Finder 传输状态字段无效")
            }
            records.append(TransferRecord(
                id: id,
                direction: direction,
                relativePath: relativePath,
                totalBytes: sqlite3_column_int64(statement, 3),
                transferredBytes: sqlite3_column_int64(statement, 4),
                status: status,
                startedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 6)),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 7)),
                completedAt: sqlite3_column_type(statement, 8) == SQLITE_NULL
                    ? nil
                    : Date(timeIntervalSince1970: sqlite3_column_double(statement, 8)),
                errorMessage: textColumn(statement, index: 9),
                requestSource: textColumn(statement, index: 10).flatMap(DownloadRequestSource.init(rawValue:)) ?? .unknown
            ))
        }
    }

    /// Containers whose children can currently show a provider-owned badge.
    /// This bounded set is used after an app upgrade to refresh old Finder
    /// metadata without signalling every directory in the NAS namespace.
    public func fileProviderBadgeContainerIDs(
        since: Date = Date().addingTimeInterval(-24 * 60 * 60)
    ) throws -> [String] {
        let statement = try prepare(
            """
            WITH RECURSIVE affected(id, parent_id) AS (
                SELECT item.id, item.parent_id
                  FROM remote_items item
                  JOIN transfer_current transfer
                    ON transfer.relative_path = item.relative_path
                 WHERE transfer.status = 'active' OR transfer.updated_at >= ?
                UNION
                SELECT parent.id, parent.parent_id
                  FROM remote_items parent
                  JOIN affected child ON child.parent_id = parent.id
            )
            SELECT DISTINCT parent_id
              FROM affected
             WHERE parent_id IS NOT NULL
            UNION
            SELECT DISTINCT parent_id
              FROM remote_items
             WHERE availability_policy = 'keep_downloaded'
               AND parent_id IS NOT NULL
            ORDER BY 1
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, since.timeIntervalSince1970)
        var identifiers: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return identifiers }
            guard result == SQLITE_ROW,
                  let identifier = textColumn(statement, index: 0) else {
                throw MetadataStoreError.sqlite("Finder 徽标目录字段无效")
            }
            identifiers.append(identifier)
        }
    }

    /// Transactional semantic revision, independent of clocks, history pruning,
    /// and byte progress. Rename and error changes invalidate the same projection
    /// used by item lookup and directory enumeration.
    public func transferActivityRevision() throws -> String {
        try metadataValue("transfer_activity_revision") ?? "0"
    }

    public func transferActivitySnapshot(includeCompleted: Bool = true) throws -> (revision: String, records: [TransferRecord]) {
        try execute("BEGIN DEFERRED")
        defer { try? execute("ROLLBACK") }
        return (try transferActivityRevision(), try transfersForFileProviderBadges(includeCompleted: includeCompleted))
    }

    /// Durable touched paths include completed/deleted transfers and both sides
    /// of a move. Reading a bounded interval never replays unrelated history.
    public func transferActivityDelta(after previous: String?, through target: String) throws -> TransferActivityDelta {
        guard let previous, let after = Int64(previous), let through = Int64(target),
              after >= 0, through >= after else { return .requiresFullEnumeration }
        try execute("BEGIN DEFERRED")
        defer { try? execute("ROLLBACK") }
        guard let current = Int64(try transferActivityRevision()),
              let floor = try metadataValue("transfer_activity_change_floor").flatMap(Int64.init),
              after >= floor, through <= current else { return .requiresFullEnumeration }
        if after == through { return .paths([]) }
        let statement = try prepare("""
            SELECT revision, path FROM transfer_activity_change_log
            WHERE revision > ? AND revision <= ? ORDER BY revision, path
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, after)
        sqlite3_bind_int64(statement, 2, through)
        var revisions = Set<Int64>()
        var paths = Set<String>()
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW, let path = textColumn(statement, index: 1) else { throw sqliteError() }
            revisions.insert(sqlite3_column_int64(statement, 0))
            paths.insert(path)
        }
        // Every semantic revision appends a path. A missing record must cause
        // one full reset rather than acknowledge an incomplete delta forever.
        guard Int64(revisions.count) == through - after else { return .requiresFullEnumeration }
        return .paths(paths.sorted())
    }

    /// Explicit maintenance/tests can trim further. Semantic append triggers
    /// also bound retained history periodically; byte progress never prunes.
    public func pruneTransferActivityChanges(retainingRevisions count: Int = 10_000) throws {
        guard !isReadOnly else { throw MetadataStoreError.sqlite("只读连接不可裁剪活动历史") }
        try execute("BEGIN IMMEDIATE")
        do {
            let current = Int64(try transferActivityRevision()) ?? 0
            let existingFloor = try metadataValue("transfer_activity_change_floor").flatMap(Int64.init) ?? current
            let floor = max(existingFloor, current - Int64(max(count, 0)))
            try execute("DELETE FROM transfer_activity_change_log WHERE revision <= \(floor)")
            try setMetadata("transfer_activity_change_floor", value: String(floor))
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Snapshot only terminal download failures attached to the old canonical
    /// namespace. Never infer that an upload or a local-only task is obsolete
    /// merely because an authoritative NAS snapshot does not contain its path.
    func captureCanonicalFailedDownloads() throws {
        try execute("""
            CREATE TEMP TABLE IF NOT EXISTS canonical_failed_downloads(
                id TEXT PRIMARY KEY NOT NULL, relative_path TEXT NOT NULL);
            DELETE FROM canonical_failed_downloads;
            INSERT OR IGNORE INTO canonical_failed_downloads
            SELECT transfer.id,transfer.relative_path FROM transfer_current transfer
            JOIN remote_items item ON item.relative_path=transfer.relative_path COLLATE BINARY
            WHERE transfer.direction='download' AND transfer.status='failed';
            """)
    }

    /// Called inside the same transaction after applying the final namespace.
    /// Same-path replacement and case-only renames retain their current state;
    /// all diagnostic history remains intact even when a removed download's
    /// obsolete current warning is retired.
    func retireDeletedCanonicalFailedDownloads() throws {
        try execute("""
            DELETE FROM transfer_current WHERE direction='download' AND status='failed'
              AND EXISTS (SELECT 1 FROM canonical_failed_downloads captured
                  WHERE captured.id=transfer_current.id
                    AND captured.relative_path=transfer_current.relative_path COLLATE BINARY)
              AND NOT EXISTS (SELECT 1 FROM remote_items current
                  WHERE current.relative_path=transfer_current.relative_path COLLATE NOCASE);
            DELETE FROM canonical_failed_downloads;
            """)
    }

    func pruneTransferHistory(maximumRows: Int = 200) throws {
        let statement = try prepare(
            """
            DELETE FROM transfer_history
             WHERE status != 'active' AND id NOT IN (
                SELECT id FROM transfer_history ORDER BY updated_at DESC LIMIT ?
             )
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(maximumRows))
        try stepDone(statement)
    }

    func pruneNamespaceActivityHistory(maximumRows: Int = 200) throws {
        let statement = try prepare(
            """
            DELETE FROM namespace_activity_history
             WHERE id IN (
                SELECT id FROM namespace_activity_history
                 WHERE status != 'active'
                 ORDER BY updated_at DESC
                 LIMIT -1 OFFSET ?
             )
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(maximumRows))
        try stepDone(statement)
    }

    /// 清除已结束（完成/失败）的传输与文件活动记录；进行中的记录保留。
    @discardableResult
    public func clearFinishedActivityHistory() throws -> Int {
        var removed = 0
        let transfer = try prepare("DELETE FROM transfer_history WHERE status != 'active'")
        defer { sqlite3_finalize(transfer) }
        try stepDone(transfer)
        removed += Int(sqlite3_changes(connection))
        let activity = try prepare("DELETE FROM namespace_activity_history WHERE status != 'active'")
        defer { sqlite3_finalize(activity) }
        try stepDone(activity)
        removed += Int(sqlite3_changes(connection))
        return removed
    }

    func updateHydration(remoteID: String, sql: String) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(remoteID, to: 1, in: statement)
        try stepDone(statement)
    }

}
