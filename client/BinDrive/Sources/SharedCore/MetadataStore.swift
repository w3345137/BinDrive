import Foundation
import SQLite3
import Darwin

public struct RemoteNameSearchResult: Equatable, Sendable {
    public let id: String
    public let name: String
    public let relativePath: String
    public let isFolder: Bool
    public let size: Int64

    public init(id: String, name: String, relativePath: String, isFolder: Bool, size: Int64) {
        self.id = id
        self.name = name
        self.relativePath = relativePath
        self.isFolder = isFolder
        self.size = size
    }
}

public struct ClientIndexCandidate: Equatable, Sendable {
    public let remoteID: String
    public let relativePath: String
}

public struct PreparedAvailabilityRule: Sendable {
    public let remoteID, expectedPath: String
    public let policy: AvailabilityPolicy
    public let recursive: Bool
    public let updatedAt: Double
    public init(remoteID: String, expectedPath: String, policy: AvailabilityPolicy, recursive: Bool, updatedAt: Double) {
        self.remoteID = remoteID; self.expectedPath = expectedPath; self.policy = policy
        self.recursive = recursive; self.updatedAt = updatedAt
    }
}

public struct RebuildCatalogContext: Codable, Equatable, Sendable {
    public let epoch, sourceSHA256: String
    public init(epoch: String, sourceSHA256: String) { self.epoch = epoch; self.sourceSHA256 = sourceSHA256 }
}

struct RebuildLocalCandidateCursor: Codable {
    let context: RebuildCatalogContext
    let owner: KernelCatalogOwner
    let afterPath: String
}

/// Evidence prepared for a real reimport response. It is not a system claim:
/// that requires a later public native-ID observation of this generation.
public struct PreparedRebuildNativeResponse: Codable, Equatable, Sendable {
    public let itemID, requestID, rootIdentity, localIdentity, localPath, generation: String
    public let isFolder, resident: Bool
    public let remoteRevision, contentSHA256: String?
    public init(itemID: String, requestID: String, rootIdentity: String, localIdentity: String, localPath: String,
                generation: String, isFolder: Bool, resident: Bool, remoteRevision: String?, contentSHA256: String?) {
        self.itemID = itemID; self.requestID = requestID; self.rootIdentity = rootIdentity; self.localIdentity = localIdentity
        self.localPath = localPath; self.generation = generation; self.isFolder = isFolder; self.resident = resident
        self.remoteRevision = remoteRevision; self.contentSHA256 = contentSHA256
    }
}
struct StoredRebuildNativeResponse: Codable {
    let context: RebuildCatalogContext
    let owner: KernelCatalogOwner
    let response: PreparedRebuildNativeResponse
    var delivered: Bool = false
}

public struct PreparedRebuildItem: Sendable {
    public let id, path: String
    public init(id: String, path: String) { self.id = id; self.path = path }
}

public actor MetadataStore {
    // Bump whenever createSchema gains a migration; current databases must not
    // reacquire the writer lock just to open another process's connection.
    static let schemaRevision = 11
    static let remoteRootPathKey = "remote_root_path"
    static let folderVersionRepairKey = "folder_version_stamp_repair_v1"
    private let database: SQLiteConnection
    let isReadOnly: Bool
    var connection: OpaquePointer { database.raw }
    var pendingSummaryCache: (revision: String, value: PendingTransferSummary)?
    var pendingRetainedCacheRevision: String?
    var pinnedProgressCache: (revision: String, value: PinnedDownloadProgress)?
    var localMaterializedSummaryCache: (changeRevision: Int, observationRevision: Int64, fullRefresh: String, at: Date, value: LocalMaterializedSummary)?
    var totalIndexedFileBytesCache: (changeRevision: Int, at: Date, bytes: Int64)?
    var discoveryPreparedAt: Date?
    var discoveryPreparedRevision: Int?

    /// Opening a writer may wait for another process's transaction and migrate
    /// the schema. Never perform that synchronous work on a UI executor.
    public static func open(databaseURL: URL, readOnly: Bool = false) async throws -> MetadataStore {
        let opening = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let store = try MetadataStore(databaseURL: databaseURL, readOnly: readOnly)
            try Task.checkCancellation()
            return store
        }
        return try await withTaskCancellationHandler {
            try await opening.value
        } onCancel: {
            opening.cancel()
        }
    }

    /// Presentation readers use a separate WAL connection and never run schema
    /// migrations or queue behind the writer actor's imports/download commits.
    public init(databaseURL: URL, readOnly: Bool = false) throws {
        var database: OpaquePointer?
        let result = sqlite3_open_v2(
            databaseURL.path,
            &database,
            (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE) | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard result == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            if let database { sqlite3_close(database) }
            throw MetadataStoreError.sqlite(message)
        }
        do {
            let registered = sqlite3_create_function_v2(database, "bindrive_finder_metadata", 1,
                SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, values in
                    guard let value = values?[0], let text = sqlite3_value_text(value) else {
                        sqlite3_result_int(context, 0); return
                    }
                    let name = (String(cString: text) as NSString).lastPathComponent
                    sqlite3_result_int(context, NASUploadPolicy.keepsLocalOnly(name: name, isFolder: false) ? 1 : 0)
                }, nil, nil, nil)
            guard registered == SQLITE_OK else { throw MetadataStoreError.sqlite(String(cString: sqlite3_errmsg(database))) }
            if readOnly {
                sqlite3_busy_timeout(database, 5_000)
                try Self.checkSchemaRevision(Self.schemaVersion(database))
            } else {
                try Self.configure(database)
                try Self.migrateSchemaIfNeeded(database)
                // Additive performance indexes do not change the data format;
                // keep older local rollback builds able to open the journal.
                try Self.execute(database, sql: "CREATE INDEX IF NOT EXISTS client_index_priority ON client_index_queue(CASE status WHEN 'queued' THEN 0 ELSE 1 END, depth, relative_path COLLATE NOCASE)")
                try Self.execute(database, sql: "CREATE INDEX IF NOT EXISTS remote_items_local_summary ON remote_items(id,size) WHERE is_folder=0")
                try Self.execute(database, sql: "CREATE INDEX IF NOT EXISTS remote_items_pinned_summary ON remote_items(parent_id,id,size) WHERE availability_policy='keep_downloaded' AND is_folder=0")
                try Self.execute(database, sql: "CREATE INDEX IF NOT EXISTS local_materialized_kind ON local_materialized_items(remote_id,is_folder)")
            }
        } catch {
            sqlite3_close(database)
            throw error
        }
        self.database = SQLiteConnection(raw: database)
        self.isReadOnly = readOnly
    }

    /// Changes committed by other connections, including the menu app, must
    /// invalidate presentation caches before a change anchor is acknowledged.
    public func externalDataVersion() throws -> Int64 {
        let statement = try prepare("PRAGMA data_version")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
        return sqlite3_column_int64(statement, 0)
    }

    public func beginRefresh(copyCurrentSnapshot: Bool) throws {
        try requireLegacyCatalogWriter()
        try execute("BEGIN IMMEDIATE")
        do {
            try requireLegacyCatalogWriter()
            try execute("DELETE FROM remote_items_staging")
            if copyCurrentSnapshot {
                try execute("INSERT INTO remote_items_staging SELECT * FROM remote_items")
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func ingestIntoStaging(_ items: [RemoteDriveItem]) throws {
        try requireLegacyCatalogWriter()
        try execute("BEGIN IMMEDIATE")
        do {
            try requireLegacyCatalogWriter()
            let upsert = try prepare(
                """
                INSERT INTO remote_items_staging(
                    id, parent_id, name, relative_path, is_folder, is_root, size,
                    modified_at, etag, ctag, quickxor, availability_policy
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    parent_id=excluded.parent_id,
                    name=excluded.name,
                    relative_path=excluded.relative_path,
                    is_folder=excluded.is_folder,
                    is_root=excluded.is_root,
                    size=excluded.size,
                    modified_at=excluded.modified_at,
                    etag=excluded.etag,
                    ctag=excluded.ctag,
                    quickxor=excluded.quickxor,
                    availability_policy=excluded.availability_policy
                """
            )
            defer { sqlite3_finalize(upsert) }
            let remove = try prepare("DELETE FROM remote_items_staging WHERE id = ?")
            defer { sqlite3_finalize(remove) }
            let recordCreation = try prepare("""
                INSERT INTO remote_item_created_at(remote_id, created_at)
                VALUES (?, ?)
                ON CONFLICT(remote_id) DO UPDATE SET created_at = excluded.created_at
                """)
            defer { sqlite3_finalize(recordCreation) }
            let recordPermissions = try prepare("""
                INSERT INTO remote_item_permissions(
                    remote_id, can_read, can_write, can_delete, can_append, can_execute
                ) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(remote_id) DO UPDATE SET
                    can_read=excluded.can_read, can_write=excluded.can_write,
                    can_delete=excluded.can_delete, can_append=excluded.can_append,
                    can_execute=excluded.can_execute
                """)
            defer { sqlite3_finalize(recordPermissions) }

            for item in items {
                if item.isDeleted {
                    sqlite3_reset(remove)
                    sqlite3_clear_bindings(remove)
                    bind(item.id, to: 1, in: remove)
                    try stepDone(remove)
                    continue
                }
                sqlite3_reset(upsert)
                sqlite3_clear_bindings(upsert)
                bind(item.id, to: 1, in: upsert)
                bind(item.parentID, to: 2, in: upsert)
                bind(item.name, to: 3, in: upsert)
                bind(item.relativePath, to: 4, in: upsert)
                sqlite3_bind_int(upsert, 5, item.isFolder ? 1 : 0)
                sqlite3_bind_int(upsert, 6, item.isRoot ? 1 : 0)
                sqlite3_bind_int64(upsert, 7, item.size)
                if let modifiedAt = item.modifiedAt {
                    sqlite3_bind_double(upsert, 8, modifiedAt.timeIntervalSince1970)
                } else {
                    sqlite3_bind_null(upsert, 8)
                }
                bind(item.eTag, to: 9, in: upsert)
                bind(item.cTag, to: 10, in: upsert)
                bind(item.quickXorHash, to: 11, in: upsert)
                bind(item.availabilityPolicy.rawValue, to: 12, in: upsert)
                try stepDone(upsert)
                if let createdAt = item.createdAt {
                    sqlite3_reset(recordCreation)
                    sqlite3_clear_bindings(recordCreation)
                    bind(item.id, to: 1, in: recordCreation)
                    sqlite3_bind_double(recordCreation, 2, createdAt.timeIntervalSince1970)
                    try stepDone(recordCreation)
                }
                if let permissions = item.permissions {
                    sqlite3_reset(recordPermissions)
                    sqlite3_clear_bindings(recordPermissions)
                    bind(item.id, to: 1, in: recordPermissions)
                    sqlite3_bind_int(recordPermissions, 2, permissions.canRead ? 1 : 0)
                    sqlite3_bind_int(recordPermissions, 3, permissions.canWrite ? 1 : 0)
                    sqlite3_bind_int(recordPermissions, 4, permissions.canDelete ? 1 : 0)
                    sqlite3_bind_int(recordPermissions, 5, permissions.canAppend ? 1 : 0)
                    sqlite3_bind_int(recordPermissions, 6, permissions.canExecute ? 1 : 0)
                    try stepDone(recordPermissions)
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func commitRefresh(
        deltaLink: URL,
        rootID: String?,
        changedItems: [RemoteDriveItem] = [],
        completedAt: Date = Date()
    ) throws -> Int {
        try requireLegacyCatalogWriter()
        try execute("BEGIN IMMEDIATE")
        do {
            try requireLegacyCatalogWriter()
            try execute("DELETE FROM remote_items")
            try execute("INSERT INTO remote_items SELECT * FROM remote_items_staging")
            try execute("DELETE FROM remote_items_staging")
            try applyUserAvailabilityOverrides()
            try setMetadata("delta_link", value: deltaLink.absoluteString)
            try setMetadata("last_sync_at", value: String(completedAt.timeIntervalSince1970))
            // A full replacement may have no changedItems journal. Invalidate
            // summaries across every process even for that legacy call path.
            try setMetadata("materialized-summary-full-refresh", value: UUID().uuidString)
            if let rootID { try setMetadata("root_id", value: rootID) }
            let count = try itemCount(table: "remote_items")
            try setMetadata("item_count", value: String(count))
            if !changedItems.isEmpty {
                try appendRemoteChanges(changedItems)
            }
            try execute("COMMIT")
            return count
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// 同步根（sharePath）变更后的本地重建：条目 ID 由远端路径派生，换根后
    /// 全部失效，这里清空所有按旧根派生的条目、队列与覆盖，保留传输历史和
    /// 恢复副本等用户记录。调用方随后移除并重建 FP 域、重新 bootstrap。
    public func resetForSyncRootChange() throws {
        let tables = [
            "remote_items", "remote_items_staging", "remote_item_totals",
            "remote_change_log", "availability_overrides", "availability_action_retry",
            "availability_action_progress", "release_issues", "release_work_items", "release_work_actions", "pending_keep_downloaded_actions",
            "pending_release_space_actions", "folder_content_version_migrations",
            "hydration_queue", "local_materialized_items", "local_observations", "transfer_current", "directory_discovery_queue",
            "directory_refresh_state", "client_index_queue", "nas_operation_locks", "nas_creation_receipts", "metadata"
        ]
        try execute("BEGIN IMMEDIATE")
        do {
            for table in tables { try execute("DELETE FROM \(table)") }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func commitIncrementalRefresh(
        deltaLink: URL,
        rootID: String?,
        changedItems: [RemoteDriveItem],
        completedAt: Date = Date(),
        nasManifestState: NASManifestState? = nil,
        expectedRevision: Int? = nil
    ) throws -> Int {
        try requireLegacyCatalogWriter()
        try execute("BEGIN IMMEDIATE")
        do {
            try requireLegacyCatalogWriter()
            if let expectedRevision, try changeRevision() != expectedRevision { throw MetadataStoreError.staleDirectorySnapshot }
            if let nasManifestState { try validateNASSnapshotAge(nasManifestState.generatedAt.timeIntervalSince1970) }
            try captureCanonicalFailedDownloads()
            let upsert = try prepare(
                """
                INSERT INTO remote_items(
                    id, parent_id, name, relative_path, is_folder, is_root, size,
                    modified_at, etag, ctag, quickxor, availability_policy
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    parent_id=excluded.parent_id,
                    name=excluded.name,
                    relative_path=excluded.relative_path,
                    is_folder=excluded.is_folder,
                    is_root=excluded.is_root,
                    size=excluded.size,
                    modified_at=excluded.modified_at,
                    etag=excluded.etag,
                    ctag=excluded.ctag,
                    quickxor=excluded.quickxor,
                    availability_policy=excluded.availability_policy
                """
            )
            defer { sqlite3_finalize(upsert) }
            let updateDescendants = try prepare(
                """
                UPDATE remote_items
                   SET relative_path = ? || substr(relative_path, length(?) + 1)
                 WHERE substr(relative_path, 1, length(?)) = ?
                """
            )
            defer { sqlite3_finalize(updateDescendants) }
            let deleteQueueSubtree = try prepare(
                "DELETE FROM hydration_queue WHERE remote_id IN (SELECT id FROM remote_items WHERE id = ? OR substr(relative_path, 1, length(?)) = ?)"
            )
            defer { sqlite3_finalize(deleteQueueSubtree) }
            let deleteDirectorySubtree = try prepare(
                "DELETE FROM directory_discovery_queue WHERE remote_id IN (SELECT id FROM remote_items WHERE id = ? OR substr(relative_path, 1, length(?)) = ?)"
            )
            defer { sqlite3_finalize(deleteDirectorySubtree) }
            let deleteOverrideSubtree = try prepare(
                "DELETE FROM availability_overrides WHERE remote_id IN (SELECT id FROM remote_items WHERE id = ? OR substr(relative_path, 1, length(?)) = ?)"
            )
            defer { sqlite3_finalize(deleteOverrideSubtree) }
            let deleteRemoteSubtree = try prepare(
                "DELETE FROM remote_items WHERE id = ? OR substr(relative_path, 1, length(?)) = ?"
            )
            defer { sqlite3_finalize(deleteRemoteSubtree) }

            var previousParentIDs = Set<String>()
            var requiresSubtreePolicyRefresh = false
            for item in changedItems {
                let previous = try self.item(id: item.id)
                if !item.isDeleted, item.isFolder, let previous,
                   previous.parentID != item.parentID || previous.relativePath != item.relativePath {
                    requiresSubtreePolicyRefresh = true
                }
                if previous?.parentID != item.parentID,
                   let previousParentID = previous?.parentID {
                    previousParentIDs.insert(previousParentID)
                }
                if item.isDeleted {
                    let path = previous?.relativePath ?? item.relativePath
                    guard !path.isEmpty else { continue }
                    let prefix = path + "/"
                    for statement in [deleteQueueSubtree, deleteDirectorySubtree, deleteOverrideSubtree, deleteRemoteSubtree] {
                        sqlite3_reset(statement)
                        sqlite3_clear_bindings(statement)
                        bind(item.id, to: 1, in: statement)
                        bind(prefix, to: 2, in: statement)
                        bind(prefix, to: 3, in: statement)
                        try stepDone(statement)
                    }
                    continue
                }

                if let previous,
                   item.isFolder,
                   previous.relativePath != item.relativePath {
                    sqlite3_reset(updateDescendants)
                    sqlite3_clear_bindings(updateDescendants)
                    let oldPrefix = previous.relativePath + "/"
                    bind(item.relativePath, to: 1, in: updateDescendants)
                    bind(previous.relativePath, to: 2, in: updateDescendants)
                    bind(oldPrefix, to: 3, in: updateDescendants)
                    bind(oldPrefix, to: 4, in: updateDescendants)
                    try stepDone(updateDescendants)
                    try refreshFolderVersionsBelow(item.relativePath + "/", in: "remote_items")
                }

                sqlite3_reset(upsert)
                sqlite3_clear_bindings(upsert)
                bind(item.id, to: 1, in: upsert)
                bind(item.parentID, to: 2, in: upsert)
                bind(item.name, to: 3, in: upsert)
                bind(item.relativePath, to: 4, in: upsert)
                sqlite3_bind_int(upsert, 5, item.isFolder ? 1 : 0)
                sqlite3_bind_int(upsert, 6, item.isRoot ? 1 : 0)
                sqlite3_bind_int64(upsert, 7, item.size)
                if let modifiedAt = item.modifiedAt {
                    sqlite3_bind_double(upsert, 8, modifiedAt.timeIntervalSince1970)
                } else {
                    sqlite3_bind_null(upsert, 8)
                }
                bind(item.eTag, to: 9, in: upsert)
                bind(item.cTag, to: 10, in: upsert)
                bind(item.quickXorHash, to: 11, in: upsert)
                bind(item.availabilityPolicy.rawValue, to: 12, in: upsert)
                try stepDone(upsert)
                try recordCreationDate(item)
                try recordPermissions(item)
            }

            // A directory listing normally changes only a few rows. Replaying
            // recursive root rules here rewrote the entire NAS under a writer
            // lock, blocking working-set acknowledgements and release commits.
            if requiresSubtreePolicyRefresh {
                try applyUserAvailabilityOverrides()
            } else {
                for item in changedItems where !item.isDeleted {
                    try applyUserAvailabilityOverrides(to: item.id)
                }
            }
            try setMetadata("delta_link", value: deltaLink.absoluteString)
            try setMetadata("last_sync_at", value: String(completedAt.timeIntervalSince1970))
            if let rootID { try setMetadata("root_id", value: rootID) }
            let count = try itemCount(table: "remote_items")
            if let nasManifestState, count != nasManifestState.itemCount {
                throw MetadataStoreError.sqlite(
                    "NAS 差量应用后项目数不一致：应有 \(nasManifestState.itemCount)，当前 \(count)"
                )
            }
            try setMetadata("item_count", value: String(count))
            if let nasManifestState {
                try setMetadata("nas_manifest_generation", value: nasManifestState.generation)
                try setMetadata(
                    "nas_manifest_generated_at",
                    value: String(nasManifestState.generatedAt.timeIntervalSince1970)
                )
                try setMetadata("nas_manifest_item_count", value: String(nasManifestState.itemCount))
            }
            if !changedItems.isEmpty {
                var journalItems = changedItems
                for parentID in previousParentIDs {
                    if let parent = try item(id: parentID) {
                        journalItems.append(parent)
                    }
                }
                try appendRemoteChanges(journalItems)
            }
            try retireDeletedCanonicalFailedDownloads()
            try execute("COMMIT")
            return count
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func deltaLink() throws -> URL? {
        try metadataValue("delta_link").flatMap(URL.init(string:))
    }

    public func currentSnapshot() throws -> (items: Int, lastSync: Date?) {
        let statement = try prepare("SELECT item_count FROM remote_item_totals WHERE singleton=1")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
        let count = Int(sqlite3_column_int64(statement, 0))
        let lastSync = try metadataValue("last_sync_at")
            .flatMap(TimeInterval.init)
            .map(Date.init(timeIntervalSince1970:))
        return (count, lastSync)
    }


    func setMetadata(_ key: String, value: String) throws {
        let statement = try prepare(
            "INSERT INTO metadata(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
        )
        defer { sqlite3_finalize(statement) }
        bind(key, to: 1, in: statement)
        bind(value, to: 2, in: statement)
        try stepDone(statement)
    }

    func metadataValue(_ key: String) throws -> String? {
        let statement = try prepare("SELECT value FROM metadata WHERE key = ?")
        defer { sqlite3_finalize(statement) }
        bind(key, to: 1, in: statement)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw sqliteError() }
        guard let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)

    }

    func itemCount(table: String) throws -> Int {
        // The transactional counter is maintained by insert/delete triggers.
        // Recounting the entire catalog for every commit serializes uploads
        // behind hundreds of thousands of unrelated records.
        let sql = table == "remote_items"
            ? "SELECT item_count FROM remote_item_totals WHERE singleton=1"
            : "SELECT COUNT(*) FROM \(table)"
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func decodeItem(_ statement: OpaquePointer, offset: Int32 = 0) throws -> RemoteDriveItem {
        guard let policyText = textColumn(statement, index: offset + 11),
              let policy = AvailabilityPolicy(rawValue: policyText),
              let id = textColumn(statement, index: offset),
              let name = textColumn(statement, index: offset + 2),
              let path = textColumn(statement, index: offset + 3) else {
            throw MetadataStoreError.sqlite("元数据库项目字段无效")
        }
        let modifiedAt = sqlite3_column_type(statement, offset + 7) == SQLITE_NULL
            ? nil
            : Date(timeIntervalSince1970: sqlite3_column_double(statement, offset + 7))
        return RemoteDriveItem(
            id: id,
            parentID: textColumn(statement, index: offset + 1),
            name: name,
            relativePath: path,
            isFolder: sqlite3_column_int(statement, offset + 4) != 0,
            isRoot: sqlite3_column_int(statement, offset + 5) != 0,
            isDeleted: false,
            size: sqlite3_column_int64(statement, offset + 6),
            modifiedAt: modifiedAt,
            eTag: textColumn(statement, index: offset + 8),
            cTag: textColumn(statement, index: offset + 9),
            quickXorHash: textColumn(statement, index: offset + 10),
            availabilityPolicy: policy,
            contentFingerprint: try contentFingerprint(itemID: id, eTag: textColumn(statement, index: offset + 8),
                cTag: textColumn(statement, index: offset + 9), size: sqlite3_column_int64(statement, offset + 6))
        )
    }

    func textColumn(_ statement: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let text = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: text)
    }

    static func normalizedPathKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    func execute(_ sql: String) throws {
        try Self.execute(connection, sql: sql)
    }

    static func execute(_ database: OpaquePointer, sql: String) throws {
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            if elapsed >= 0.1 {
                // Only the SQL verb, never file names, bound values or SQL text.
                NSLog("BinDrive db-stage verb=%@ elapsed=%.3f", String(sql.prefix(while: { $0.isLetter })), elapsed)
            }
        }
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) }
                ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(errorMessage)
            throw MetadataStoreError.sqlite(message)
        }
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw sqliteError()
        }
        return statement
    }

    func bind(_ value: String?, to index: Int32, in statement: OpaquePointer) {
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }
        sqlite3_bind_text(statement, index, value, -1, Self.transientDestructor)
    }

    func stepDone(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw sqliteError() }
    }

    public func stagingItemCount() throws -> Int {
        try itemCount(table: "remote_items_staging")
    }

    public func clearIdleStaging() throws -> Int {
        try execute("BEGIN IMMEDIATE")
        do {
            let before = try itemCount(table: "remote_items_staging")
            if before > 0 {
                try execute("DELETE FROM remote_items_staging")
            }
            try execute("COMMIT")
            return before
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    @discardableResult
    public func vacuumAndVerify() throws -> String {
        try execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try execute("VACUUM")
        try execute("PRAGMA wal_checkpoint(TRUNCATE)")
        let statement = try prepare("PRAGMA integrity_check")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let cString = sqlite3_column_text(statement, 0) else {
            throw sqliteError()
        }
        let result = String(cString: cString)
        guard result == "ok" else {
            throw MetadataStoreError.sqlite("integrity_check failed: \(result)")
        }
        return result
    }

    func activeRemoteItemTables() throws -> [String] {
        let statement = try prepare("SELECT 1 FROM remote_items_staging LIMIT 1")
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW
            ? ["remote_items", "remote_items_staging"]
            : ["remote_items"]
    }

    func sqliteError() -> MetadataStoreError {
        .sqlite(String(cString: sqlite3_errmsg(connection)))
    }

    static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}

private final class SQLiteConnection: @unchecked Sendable {
    let raw: OpaquePointer

    init(raw: OpaquePointer) {
        self.raw = raw
    }

    deinit {
        sqlite3_close(raw)
    }
}

public struct RemoteChangeBatch: Sendable {
    public let updated: [RemoteDriveItem]
    public let deletedIDs: [String]
    public let count: Int
}

public enum MetadataStoreError: LocalizedError {
    case sqlite(String)
    case unsupportedSchemaVersion(found: Int, supported: Int)
    case operationBusy
    case expiredSyncAnchor
    case staleDirectorySnapshot

    public var isTransientContention: Bool {
        guard case let .sqlite(message) = self else { return false }
        let normalized = message.lowercased()
        return normalized.contains("database is locked")
            || normalized.contains("database table is locked")
            || normalized.contains("database schema is locked")
    }

    public var errorDescription: String? {
        switch self {
        case let .sqlite(message): "元数据库错误：\(message)"
        case let .unsupportedSchemaVersion(found, supported): "元数据库版本 \(found) 较新或不受支持，当前版本仅支持至 \(supported)；请升级 BinDrive"
        case .operationBusy: "该文件仍有操作正在执行，请稍后重试"
        case .expiredSyncAnchor: "同步游标已过期，需要重新枚举"
        case .staleDirectorySnapshot: "目录读取期间发生变更，将重新校准"
        }
    }
}

extension RemoteDriveItem {
    /// Replaces the path-derived version without touching identity or content.
    func withRemoteVersion(_ version: String) -> RemoteDriveItem {
        RemoteDriveItem(
            id: id, parentID: parentID, name: name, relativePath: relativePath,
            isFolder: isFolder, isRoot: isRoot, isDeleted: isDeleted, size: size,
            modifiedAt: modifiedAt, eTag: version, cTag: version, quickXorHash: quickXorHash,
            availabilityPolicy: availabilityPolicy, contentFingerprint: contentFingerprint,
            createdAt: createdAt, permissions: permissions
        )
    }
}
