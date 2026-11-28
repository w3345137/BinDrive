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

private struct RebuildLocalCandidateCursor: Codable {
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
private struct StoredRebuildNativeResponse: Codable {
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
    private let isReadOnly: Bool
    private var connection: OpaquePointer { database.raw }
    private var pendingSummaryCache: (revision: String, value: PendingTransferSummary)?
    private var pendingRetainedCacheRevision: String?
    private var pinnedProgressCache: (revision: String, value: PinnedDownloadProgress)?
    private var localMaterializedSummaryCache: (changeRevision: Int, observationRevision: Int64, fullRefresh: String, at: Date, value: LocalMaterializedSummary)?
    private var totalIndexedFileBytesCache: (changeRevision: Int, at: Date, bytes: Int64)?
    private var discoveryPreparedAt: Date?
    private var discoveryPreparedRevision: Int?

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
    public func deferAvailabilityAction(itemID: String, kind: String, token: Double, failed: Bool) throws {
        guard kind == "keep" || kind == "release" else { return }
        let query = try prepare("""
            INSERT INTO availability_action_retry(kind,remote_id,token,last_attempt,next_attempt,attempts)
            VALUES(?,?,?,strftime('%s','now'),strftime('%s','now')+?,?)
            ON CONFLICT(kind,remote_id) DO UPDATE SET token=excluded.token,last_attempt=excluded.last_attempt,
                attempts=CASE WHEN token=excluded.token THEN MIN(6,attempts+excluded.attempts) ELSE excluded.attempts END,
                next_attempt=excluded.last_attempt+CASE WHEN excluded.attempts=0 THEN 2
                    ELSE MIN(900,30*(1 << CASE WHEN token=excluded.token THEN MIN(attempts,5) ELSE 0 END)) END
            """)
        defer { sqlite3_finalize(query) }
        bind(kind, to: 1, in: query); bind(itemID, to: 2, in: query); sqlite3_bind_double(query, 3, token)
        sqlite3_bind_int(query, 4, failed ? 30 : 2); sqlite3_bind_int(query, 5, failed ? 1 : 0)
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
                WITH RECURSIVE subtree(id,is_folder,availability_policy) AS (
                    SELECT id,is_folder,availability_policy FROM remote_items WHERE id=?
                    UNION ALL
                    SELECT child.id,child.is_folder,child.availability_policy
                    FROM remote_items child JOIN subtree parent ON child.parent_id=parent.id
                )
                SELECT 1 FROM subtree item
                LEFT JOIN local_materialized_items local ON local.remote_id=item.id AND local.is_folder=0
                LEFT JOIN directory_discovery_queue discovery ON discovery.remote_id=item.id
                WHERE (item.is_folder=0 AND item.availability_policy='keep_downloaded' AND local.remote_id IS NULL)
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
    private func prepareReleaseQueue(itemID: String, token: Double) throws {
        let snapshotKey = "release-resident-snapshot:" + itemID
        let stamp = String(token)
        if try metadataValue(snapshotKey) == stamp { return }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try availabilityActionToken(itemID: itemID, kind: "release") == token else { throw CancellationError() }
            if try metadataValue(snapshotKey) == stamp { try execute("COMMIT"); return }
            let scope = try item(id: itemID)
            // A pre-upload intent has no scope yet and must be retried after publication.
            // Carry existing protection and retry rows across a legacy queue conversion.
            let clear = try prepare("DELETE FROM release_work_items WHERE action_id=? AND (token!=? OR state NOT IN (1,3))")
            defer { sqlite3_finalize(clear) }
            bind(itemID, to: 1, in: clear); sqlite3_bind_double(clear, 2, token); try stepDone(clear)
            let action = try prepare("INSERT OR REPLACE INTO release_work_actions(action_id,token) VALUES(?,?)")
            defer { sqlite3_finalize(action) }
            bind(itemID, to: 1, in: action); sqlite3_bind_double(action, 2, token); try stepDone(action)
            if let scope {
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
            }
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

    private func releaseIntentIsCurrent(_ issue: ReleaseIssue) throws -> Bool {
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

    private func restoreReleaseAction(_ issue: ReleaseIssue) throws {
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
        // A queued-before-upload intent has no item yet. An empty work queue
        // must not be mistaken for a completed release.
        guard try item(id: itemID) != nil else { return false }
        try prepareReleaseQueue(itemID: itemID, token: token)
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

    public func finishReleaseSpaceAction(itemID: String, token: Double, failureCount: Int) throws {
        try execute("BEGIN IMMEDIATE")
        do {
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
                     WHERE id = ? AND kind = 'release_space' AND status = 'active'
                    """)
                let now = Date().timeIntervalSince1970
                bind(failureCount == 0 ? "completed" : "failed", to: 1, in: activity)
                sqlite3_bind_double(activity, 2, now)
                sqlite3_bind_double(activity, 3, now)
                bind(failureCount == 0 ? nil : "\(failureCount) 个项目多次释放失败", to: 4, in: activity)
                bind("release:" + itemID, to: 5, in: activity)
                try stepDone(activity)
                sqlite3_finalize(activity)
            }
            try execute("COMMIT")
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

    private func validRebuildCursorPath(_ path: String) -> Bool {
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

    private func validPreparedNativeResponse(_ value: PreparedRebuildNativeResponse) -> Bool {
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
               AND item.availability_policy = 'keep_downloaded'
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
                } else {
                    sqlite3_reset(removeHydrationSubtree)
                    sqlite3_clear_bindings(removeHydrationSubtree)
                    bind(itemID, to: 1, in: removeHydrationSubtree)
                    try stepDone(removeHydrationSubtree)

                    if policy == .cloudOnly {
                        sqlite3_reset(upsertPendingRelease)
                        sqlite3_clear_bindings(upsertPendingRelease)
                        bind(itemID, to: 1, in: upsertPendingRelease)
                        sqlite3_bind_double(
                            upsertPendingRelease,
                            2,
                            updatedAt.timeIntervalSince1970
                        )
                        try stepDone(upsertPendingRelease)

                        let activity = try prepare("""
                            INSERT INTO namespace_activity_history(
                                id, kind, relative_path, previous_path, status,
                                started_at, updated_at, completed_at, error_message, owner_pid
                            ) VALUES (?, 'release_space', ?, NULL, 'active', ?, ?, NULL, NULL, 0)
                            ON CONFLICT(id) DO UPDATE SET relative_path=excluded.relative_path,
                                status='active', started_at=excluded.started_at,
                                updated_at=excluded.updated_at, completed_at=NULL, error_message=NULL
                            """)
                        bind("release:" + itemID, to: 1, in: activity)
                        bind(relativePath, to: 2, in: activity)
                        sqlite3_bind_double(activity, 3, updatedAt.timeIntervalSince1970)
                        sqlite3_bind_double(activity, 4, updatedAt.timeIntervalSince1970)
                        try stepDone(activity)
                        sqlite3_finalize(activity)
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
                for table in ["remote_items", "remote_items_staging"] {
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

            let pending = try prepare("""
                INSERT INTO pending_release_space_actions(remote_id, updated_at)
                VALUES (?, ?)
                ON CONFLICT(remote_id) DO UPDATE SET updated_at=excluded.updated_at
                """)
            defer { sqlite3_finalize(pending) }
            bind(itemID, to: 1, in: pending)
            sqlite3_bind_double(pending, 2, token)
            try stepDone(pending)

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

    public func item(id: String) throws -> RemoteDriveItem? {
        let statement = try prepare(
            """
            SELECT id, parent_id, name, relative_path, is_folder, is_root, size,
                   modified_at, etag, ctag, quickxor, availability_policy
              FROM remote_items WHERE id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(id, to: 1, in: statement)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw sqliteError() }
        return try decodeItem(statement)
    }

    public func ancestorIdentifiers(startingAt identifiers: [String]) throws -> Set<String> {
        var result = Set<String>()
        for identifier in identifiers {
            var current: String? = identifier
            while let id = current, result.insert(id).inserted {
                current = try item(id: id)?.parentID
            }
        }
        return result
    }

    /// Discovery can prune known files in one indexed parent query before
    /// creating hundreds of thousands of redundant per-file observations.
    /// Directories remain candidates so local additions below them are found.
    public func knownChildFileNameKeys(parentID: String) throws -> Set<String> {
        let query = try prepare("SELECT name FROM remote_items WHERE parent_id=? AND is_folder=0")
        defer { sqlite3_finalize(query) }; bind(parentID, to: 1, in: query)
        var result = Set<String>()
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw sqliteError() }
            if let raw = sqlite3_column_text(query, 0) {
                result.insert(String(cString: raw).precomposedStringWithCanonicalMapping.lowercased())
            }
        }
    }

    public func item(relativePath: String) throws -> RemoteDriveItem? {
        let statement = try prepare(
            """
            SELECT id, parent_id, name, relative_path, is_folder, is_root, size,
                   modified_at, etag, ctag, quickxor, availability_policy
              FROM remote_items
             WHERE relative_path = ? COLLATE NOCASE
             LIMIT 1
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(relativePath, to: 1, in: statement)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw sqliteError() }
        return try decodeItem(statement)
    }

    public func item(parentID: String, name: String) throws -> RemoteDriveItem? {
        let statement = try prepare(
            """
            SELECT id, parent_id, name, relative_path, is_folder, is_root, size,
                   modified_at, etag, ctag, quickxor, availability_policy
              FROM remote_items
             WHERE parent_id = ? AND name = ? COLLATE NOCASE
             LIMIT 1
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(parentID, to: 1, in: statement)
        bind(name, to: 2, in: statement)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw sqliteError() }
        return try decodeItem(statement)
    }

    /// Searches only catalog metadata. It deliberately does not hydrate files or
    /// inspect contents, so launcher queries cannot affect sync or NAS traffic.
    public func searchRemoteNames(_ query: String, limit: Int = 40) throws -> [RemoteNameSearchResult] {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }
        let escaped = normalized
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let contains = "%\(escaped)%"
        let prefix = "\(escaped)%"
        let statement = try prepare(
            """
            SELECT id, name, relative_path, is_folder, size
              FROM remote_items
             WHERE is_root = 0
               AND (name LIKE ? ESCAPE '\\' COLLATE NOCASE
                    OR relative_path LIKE ? ESCAPE '\\' COLLATE NOCASE)
             ORDER BY CASE
                        WHEN name = ? COLLATE NOCASE THEN 0
                        WHEN name LIKE ? ESCAPE '\\' COLLATE NOCASE THEN 1
                        ELSE 2
                      END,
                      length(relative_path), relative_path COLLATE NOCASE
             LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(contains, to: 1, in: statement)
        bind(contains, to: 2, in: statement)
        bind(normalized, to: 3, in: statement)
        bind(prefix, to: 4, in: statement)
        sqlite3_bind_int64(statement, 5, Int64(max(1, min(limit, 200))))
        var results: [RemoteNameSearchResult] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return results }
            guard result == SQLITE_ROW,
                  let id = textColumn(statement, index: 0),
                  let name = textColumn(statement, index: 1),
                  let path = textColumn(statement, index: 2) else { throw sqliteError() }
            results.append(RemoteNameSearchResult(
                id: id,
                name: name,
                relativePath: path,
                isFolder: sqlite3_column_int(statement, 3) != 0,
                size: sqlite3_column_int64(statement, 4)
            ))
        }
    }

    public func changeRevision() throws -> Int {
        try metadataValue("change_revision").flatMap(Int.init) ?? 0
    }

    /// Advances the database revision once for a File Provider presentation
    /// schema. Keeping this marker beside the catalog revision guarantees that
    /// an extension upgrade re-emits affected items even when fileproviderd
    /// asks for `currentSyncAnchor` before the app signals an enumerator.
    @discardableResult
    public func ensureFileProviderPresentationRevision(_ targetRevision: Int) throws -> Bool {
        guard targetRevision > 0 else { return false }
        let key = "file_provider_presentation_revision"
        let current = try metadataValue(key).flatMap(Int.init) ?? 0
        guard current < targetRevision else { return false }
        try execute("BEGIN IMMEDIATE")
        do {
            let changeRevision = (try metadataValue("change_revision").flatMap(Int.init) ?? 0) + 1
            try setMetadata(key, value: String(targetRevision))
            try setMetadata("change_revision", value: String(changeRevision))
            try setMetadata("file_provider_global_presentation_revision", value: String(changeRevision))
            try execute("COMMIT")
            return true
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Repairs denormalized availability values after items are created under
    /// a recursively pinned folder. The recursive override remains the source
    /// of truth; only affected rows are compared and published to File Provider.
    public func reconcileRecursiveAvailabilityPolicies() throws -> [String] {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("DROP TABLE IF EXISTS temp.availability_policy_before")
            try execute(
                """
                CREATE TEMP TABLE availability_policy_before(
                    id TEXT PRIMARY KEY NOT NULL,
                    availability_policy TEXT NOT NULL
                )
                """
            )
            // Resolve overlapping rules before updating. Applying each parent
            // then child independently rewrites a large subtree twice even if
            // its final value is already correct. Preserve the same rule order
            // (path depth, timestamp, ID) while visiting each affected table
            // and updating each item's final value at most once.
            try execute("DROP TABLE IF EXISTS temp.availability_policy_target")
            try execute("CREATE TEMP TABLE availability_policy_target(id TEXT PRIMARY KEY NOT NULL, policy TEXT NOT NULL)")
            for table in ["remote_items", "remote_items_staging"] {
                try execute("DELETE FROM temp.availability_policy_target")
                try execute("""
                    INSERT INTO temp.availability_policy_target(id, policy)
                    WITH RECURSIVE rules AS (
                        SELECT rule.remote_id, rule.policy, rule.recursive,
                               ROW_NUMBER() OVER (ORDER BY length(item.relative_path), rule.updated_at, rule.remote_id) AS priority
                          FROM availability_overrides rule
                          JOIN remote_items item ON item.id = rule.remote_id
                    ), affected(id, policy, recursive, priority) AS (
                        SELECT remote_id, policy, recursive, priority FROM rules
                        UNION
                        SELECT child.id, affected.policy, affected.recursive, affected.priority
                          FROM \(table) child JOIN affected ON child.parent_id = affected.id
                         WHERE affected.recursive = 1
                           AND NOT EXISTS (
                               SELECT 1 FROM rules nested
                                WHERE nested.remote_id = child.id AND nested.recursive = 1
                                  AND nested.priority > affected.priority
                           )
                    ), ranked AS (
                        SELECT id, policy, ROW_NUMBER() OVER (PARTITION BY id ORDER BY priority DESC) AS rank
                          FROM affected
                    )
                    SELECT id, policy FROM ranked WHERE rank = 1
                    """)
                if table == "remote_items" {
                    try execute("""
                        INSERT INTO temp.availability_policy_before(id, availability_policy)
                        SELECT item.id, item.availability_policy FROM remote_items item
                        JOIN temp.availability_policy_target target ON target.id = item.id
                        WHERE item.availability_policy != target.policy
                        """)
                }
                try execute("""
                    UPDATE \(table) SET availability_policy = (
                        SELECT target.policy FROM temp.availability_policy_target target WHERE target.id = \(table).id
                    ) WHERE id IN (
                        SELECT item.id FROM \(table) item
                        JOIN temp.availability_policy_target target ON target.id = item.id
                        WHERE item.availability_policy != target.policy
                    )
                    """)
            }

            let changed = try prepare(
                """
                SELECT item.id
                  FROM remote_items item
                  JOIN availability_policy_before old ON old.id = item.id
                 WHERE old.availability_policy != item.availability_policy
                 ORDER BY item.relative_path COLLATE NOCASE
                """
            )
            defer { sqlite3_finalize(changed) }
            var changedItems: [RemoteDriveItem] = []
            while true {
                let result = sqlite3_step(changed)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW,
                      let itemID = textColumn(changed, index: 0),
                      let item = try item(id: itemID) else {
                    throw sqliteError()
                }
                changedItems.append(item)
            }
            if !changedItems.isEmpty {
                try appendRemoteChanges(changedItems)
            }
            try execute("DROP TABLE temp.availability_policy_before")
            try execute("DROP TABLE temp.availability_policy_target")
            try execute("COMMIT")
            return changedItems.map(\.id)
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func recordRemoteChangeIDs(_ itemIDs: [String]) throws -> Int {
        guard !itemIDs.isEmpty else { return 0 }
        // Acquire the writer before reading. Upgrading a live WAL read snapshot
        // after another connection writes fails with BUSY_SNAPSHOT immediately,
        // even with a busy timeout configured.
        try execute("BEGIN IMMEDIATE")
        do {
            var items: [RemoteDriveItem] = []
            for itemID in Set(itemIDs) {
                if let item = try item(id: itemID) {
                    items.append(item)
                }
            }
            try appendRemoteChanges(items)
            try execute("COMMIT")
            return items.count
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private struct ContentFingerprintEvidence: Codable {
        let schema: Int
        let eTag: String?
        let cTag: String?
        let size: Int64
        let hash: String
    }

    public func recordContentFingerprint(for expected: RemoteDriveItem, hash: String) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            guard !hash.isEmpty, let current = try item(id: expected.id), !current.isFolder,
                  current.relativePath == expected.relativePath, current.size == expected.size,
                  current.eTag == expected.eTag, current.cTag == expected.cTag else {
                throw MetadataStoreError.staleDirectorySnapshot
            }
            try storeContentFingerprint(for: current, hash: hash)
            // This is local integrity evidence, not a remote change. Publishing
            // it expires anchors during a bulk rehydration although neither
            // contentVersion nor metadataVersion changes.
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Preserve source compatibility, but incomplete version inputs cannot be
    /// promoted to full-version integrity evidence on behalf of an old caller.
    @available(*, deprecated, message: "Pass the verified RemoteDriveItem snapshot")
    public func recordContentFingerprint(itemID: String, eTag: String, hash: String) throws {
        throw MetadataStoreError.staleDirectorySnapshot
    }

    private func storeContentFingerprint(for item: RemoteDriveItem, hash: String) throws {
        let evidence = ContentFingerprintEvidence(schema: 2, eTag: item.eTag, cTag: item.cTag,
            size: item.size, hash: hash)
        let value = String(decoding: try JSONEncoder().encode(evidence), as: UTF8.self)
        try setMetadata("content-fingerprint:" + item.id, value: value)
    }

    private func contentFingerprint(itemID: String, eTag: String?, cTag: String?, size: Int64) throws -> String? {
        // Legacy "etag|hash" values have neither cTag nor size. Matching an
        // eTag alone cannot prove their content version, so reverify them.
        guard let value = try metadataValue("content-fingerprint:" + itemID),
              let evidence = try? JSONDecoder().decode(ContentFingerprintEvidence.self, from: Data(value.utf8)),
              evidence.schema == 2, evidence.eTag == eTag, evidence.cTag == cTag,
              evidence.size == size, !evidence.hash.isEmpty else { return nil }
        return evidence.hash
    }

    public func fileGenerationRecord(scopeID: String, relativePath: String) throws -> NASFileGenerationRecord? {
        let key = NASFileGenerationRecord.storageKey(scopeID: scopeID, relativePath: relativePath)
        guard let value = try metadataValue(key) else { return nil }
        let record = try JSONDecoder().decode(NASFileGenerationRecord.self, from: Data(value.utf8))
        guard record.schema == 1, record.scopeID == scopeID, record.relativePath == relativePath else {
            throw MetadataStoreError.sqlite("文件代际记录不匹配，已保留待核对")
        }
        return record
    }

    /// Preserve the complete previous receipt before rebinding an equivalent
    /// native creation to a newly observed local identity. Call only under the
    /// common name lease after verifying both local and remote contents.
    public func archiveEquivalentGeneration(_ old: NASFileGenerationRecord,
                                            replacement: NASFileGenerationRecord) throws {
        guard old.scopeID == replacement.scopeID, old.relativePath == replacement.relativePath,
              let pending = old.pending,
              try fileGenerationRecord(scopeID: old.scopeID, relativePath: old.relativePath) == old else {
            throw MetadataStoreError.staleDirectorySnapshot
        }
        let archiveKey = "file-generation-archive-v1:" + NASFileGenerationRecord.storageKey(
            scopeID: old.scopeID, relativePath: old.relativePath + "\0" + old.localIdentity + "\0" + pending.sourceGeneration)
        if let raw = try metadataValue(archiveKey) {
            guard try JSONDecoder().decode(NASFileGenerationRecord.self, from: Data(raw.utf8)) == old else {
                throw MetadataStoreError.staleDirectorySnapshot
            }
        } else {
            try setMetadata(archiveKey, value: String(decoding: try JSONEncoder().encode(old), as: UTF8.self))
        }
        // If the process stops between these writes, the original is still
        // current and the archive is harmless; neither NAS nor local bytes are changed.
        try saveFileGenerationRecord(replacement)
    }

    public func archivedEquivalentGeneration(_ old: NASFileGenerationRecord) throws -> NASFileGenerationRecord? {
        guard let pending = old.pending else { return nil }
        let key = "file-generation-archive-v1:" + NASFileGenerationRecord.storageKey(
            scopeID: old.scopeID, relativePath: old.relativePath + "\0" + old.localIdentity + "\0" + pending.sourceGeneration)
        guard let raw = try metadataValue(key) else { return nil }
        return try JSONDecoder().decode(NASFileGenerationRecord.self, from: Data(raw.utf8))
    }

    /// Caller holds the common namespace lease until both the positive receipt
    /// and its catalog projection are durable. Network writes are not rolled
    /// back by SQLite; projectionPending makes that boundary explicit.
    public func saveFileGenerationRecord(_ record: NASFileGenerationRecord) throws {
        guard record.schema == 1, !record.scopeID.isEmpty, !record.relativePath.isEmpty,
              !record.rootIdentity.isEmpty, !record.localIdentity.isEmpty,
              record.baseline?.remote.relativePath == nil || record.baseline?.remote.relativePath == record.relativePath else {
            throw MetadataStoreError.sqlite("文件代际记录无效")
        }
        let value = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        try setMetadata(NASFileGenerationRecord.storageKey(scopeID: record.scopeID, relativePath: record.relativePath), value: value)
    }

    public func needsNativeContentConfirmation(scopeID: String, item: RemoteDriveItem) throws -> Bool {
        try nativeContentConfirmationPendingItemIDs(scopeID: scopeID, items: [item]).contains(item.id)
    }

    public func nativeContentConfirmationPendingItemIDs(scopeID: String, items: [RemoteDriveItem]) throws -> Set<String> {
        var pending = Set<String>()
        let files = items.filter { !$0.isFolder }
        for offset in stride(from: 0, to: files.count, by: 400) {
            let page = files[offset..<min(offset + 400, files.count)]
            let byKey = Dictionary(page.map { (NativeContentConfirmation.storageKey(scopeID: scopeID, itemID: $0.id), $0) }, uniquingKeysWith: { first, _ in first })
            let keys = Array(byKey.keys)
            let query = try prepare("SELECT key,value FROM metadata WHERE key IN (\(keys.map { _ in "?" }.joined(separator: ",")))")
            defer { sqlite3_finalize(query) }
            for (index, key) in keys.enumerated() { bind(key, to: Int32(index + 1), in: query) }
            while true {
                let step = sqlite3_step(query)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, let key = textColumn(query, index: 0), let item = byKey[key] else { throw sqliteError() }
                guard let raw = textColumn(query, index: 1),
                      let fact = try? JSONDecoder().decode(NativeContentConfirmation.self, from: Data(raw.utf8)), fact.scopeID == scopeID else {
                    // Corrupt evidence holds this item only. It must neither
                    // publish uploaded=true nor prevent the directory loading.
                    pending.insert(item.id)
                    continue
                }
                // A later remote-only revision is not a new local edit.
                // Local commits atomically install their own deferred fact;
                // an already answered fact must not hold every future download.
                if fact.contentsDeferred, try !isDeferredNamespaceBaseline(fact, for: item) {
                    pending.insert(item.id)
                }
            }
        }
        return pending
    }

    private func isDeferredNamespaceBaseline(_ fact: NativeContentConfirmation, for item: RemoteDriveItem) throws -> Bool {
        guard let tag = item.cTag, fact.sourceGeneration == "namespace:" + tag,
              fact.matches(item), let state = try? kernelObject(itemID: item.id),
              state.owner.scopeID == fact.scopeID, state.isCloudNamespaceBaseline,
              state.generation == fact.sourceGeneration, fact.matches(state.item),
              state.item.contentFingerprint == fact.md5 else { return false }
        // Older catalogs stored a deferred upload for these already-proven
        // remote placeholders. Keep that record, but do not publish it as
        // a pending native write for the exact baseline generation.
        return true
    }

    /// Reissue presentation updates for exact legacy cloud baselines. This
    /// appends a notification without changing any saved confirmation or item.
    public func republishCloudBaselinePresentation(scopeID: String, itemIDs: [String]) throws -> Set<String> {
        guard (1...64).contains(itemIDs.count), Set(itemIDs).count == itemIDs.count else {
            throw KernelCatalogError.invalidEvidence
        }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try kernelCatalogOwner()?.scopeID == scopeID else { throw KernelCatalogError.wrongOwner }
            var items: [RemoteDriveItem] = []
            for id in itemIDs {
                let key = NativeContentConfirmation.storageKey(scopeID: scopeID, itemID: id)
                guard let item = try item(id: id), !item.isDeleted, !item.isFolder,
                      let raw = try metadataValue(key),
                      let fact = try? JSONDecoder().decode(NativeContentConfirmation.self, from: Data(raw.utf8)),
                      fact.scopeID == scopeID, fact.contentsDeferred,
                      try isDeferredNamespaceBaseline(fact, for: item) else { continue }
                items.append(item)
            }
            try appendRemoteChanges(items)
            try execute("COMMIT")
            return Set(items.compactMap(\.parentID))
        } catch { try? execute("ROLLBACK"); throw error }
    }

    private func requireNativeContentConfirmation(_ fact: NativeContentConfirmation, itemID: String) throws -> Bool {
        let key = NativeContentConfirmation.storageKey(scopeID: fact.scopeID, itemID: itemID)
        if let raw = try metadataValue(key),
           let existing = try? JSONDecoder().decode(NativeContentConfirmation.self, from: Data(raw.utf8)),
           existing.sameGeneration(as: fact) { return false } // Never reset an already answered generation on engine replay.
        try setMetadata(key, value: String(decoding: try JSONEncoder().encode(fact), as: UTF8.self))
        return true
    }

    public func recordNativeContentResponse(itemID: String, fact: NativeContentConfirmation) throws {
        try requireLegacyCatalogWriter()
        try execute("BEGIN IMMEDIATE")
        do {
            try requireLegacyCatalogWriter()
            let key = NativeContentConfirmation.storageKey(scopeID: fact.scopeID, itemID: itemID)
            guard let item = try item(id: itemID), fact.matches(item), let raw = try metadataValue(key),
                  let required = try? JSONDecoder().decode(NativeContentConfirmation.self, from: Data(raw.utf8)),
                  required.sameGeneration(as: fact) else { throw MetadataStoreError.staleDirectorySnapshot }
            if required != fact {
                try setMetadata(key, value: String(decoding: try JSONEncoder().encode(fact), as: UTF8.self))
                try appendRemoteChanges([item])
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Records callback delivery, not independent acceptance by File Provider.
    /// Only the exact kernel projection may clear its deferred-content marker.
    public func recordKernelContentResponse(projection: KernelCatalogProjection, permit: SyncWriterPermit) throws {
        guard permit.state.mode == .kernel else { throw KernelCatalogError.wrongOwner }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try kernelCatalogOwner() == projection.owner,
                  try kernelCatalogProjection(itemID: projection.publishedID) == projection,
                  let item = try item(id: projection.publishedID), let md5 = projection.md5 else { throw KernelCatalogError.invalidEvidence }
            try projection.validate(item: item)
            let fact = NativeContentConfirmation(scopeID: projection.owner.scopeID, sourceGeneration: projection.generation,
                md5: md5, remote: item, contentsDeferred: false)
            let key = NativeContentConfirmation.storageKey(scopeID: fact.scopeID, itemID: item.id)
            guard let raw = try metadataValue(key), let old = try? JSONDecoder().decode(NativeContentConfirmation.self, from: Data(raw.utf8)),
                  old.sameGeneration(as: fact) else { throw KernelCatalogError.invalidEvidence }
            if old != fact {
                try setMetadata(key, value: String(decoding: try JSONEncoder().encode(fact), as: UTF8.self))
                try appendRemoteChanges([item])
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func withOperationLease<T: Sendable>(itemID: String, operation: @Sendable () async throws -> T) async throws -> T {
        let owner = UUID().uuidString
        try execute("BEGIN IMMEDIATE")
        do {
            try requireLegacyCatalogWriter()
            let query = try prepare("SELECT owner_pid FROM nas_operation_locks WHERE item_id = ?")
            bind(itemID, to: 1, in: query)
            let step = sqlite3_step(query)
            let pid = step == SQLITE_ROW ? Int32(sqlite3_column_int(query, 0)) : nil
            sqlite3_finalize(query)
            guard step == SQLITE_ROW || step == SQLITE_DONE else { throw sqliteError() }
            if let pid, kill(pid, 0) == 0 || errno == EPERM { throw MetadataStoreError.operationBusy }
            let insert = try prepare("INSERT OR REPLACE INTO nas_operation_locks(item_id,owner,owner_pid) VALUES(?,?,?)")
            bind(itemID, to: 1, in: insert); bind(owner, to: 2, in: insert); sqlite3_bind_int(insert, 3, getpid())
            do { try stepDone(insert); sqlite3_finalize(insert) } catch { sqlite3_finalize(insert); throw error }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
        do {
            let result = try await operation()
            try releaseOperationLease(itemID: itemID, owner: owner)
            return result
        } catch {
            try? releaseOperationLease(itemID: itemID, owner: owner)
            throw error
        }
    }

    private func releaseOperationLease(itemID: String, owner: String) throws {
        let query = try prepare("DELETE FROM nas_operation_locks WHERE item_id=? AND owner=?")
        defer { sqlite3_finalize(query) }
        bind(itemID, to: 1, in: query); bind(owner, to: 2, in: query); try stepDone(query)
    }

    public func hasUnresolvedLegacyMutation(itemID: String) throws -> Bool {
        if try namespaceOperation(itemID: itemID) != nil || contentReplacement(itemID: itemID) != nil { return true }
        let statement = try prepare("SELECT 1 FROM nas_operation_locks WHERE item_id=?")
        defer { sqlite3_finalize(statement) }; bind(itemID, to: 1, in: statement)
        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW || step == SQLITE_DONE else { throw sqliteError() }
        return step == SQLITE_ROW
    }

    public func pendingContentReplacements() throws -> [NASContentReplacement] {
        let query = try prepare("SELECT value FROM metadata WHERE key GLOB 'content-replacement:*'")
        defer { sqlite3_finalize(query) }
        var result: [NASContentReplacement] = []
        while sqlite3_step(query) == SQLITE_ROW {
            if let value = textColumn(query, index: 0) {
                result.append(try JSONDecoder().decode(NASContentReplacement.self, from: Data(value.utf8)))
            }
        }
        return result
    }

    public func pendingNamespaceOperations() throws -> [NASNamespaceOperation] {
        let query = try prepare("SELECT value FROM metadata WHERE key GLOB 'namespace-operation:*'")
        defer { sqlite3_finalize(query) }
        var operations: [NASNamespaceOperation] = []
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return operations }
            guard step == SQLITE_ROW, let value = textColumn(query, index: 0) else { throw sqliteError() }
                let operation = try JSONDecoder().decode(NASNamespaceOperation.self, from: Data(value.utf8))
                if operation.recoveryBlockedReason == nil { operations.append(operation) }
        }
    }

    public func pendingMutationPaths() throws -> Set<String> {
        var paths = Set(try pendingContentReplacements().map(\.sourcePath))
        for operation in try pendingNamespaceOperations() {
            paths.insert(operation.original.relativePath)
            paths.insert(operation.current.relativePath)
            if let target = operation.stepTargetPath { paths.insert(target) }
        }
        return paths
    }

    public func contentReplacement(itemID: String) throws -> NASContentReplacement? {
        guard let value = try metadataValue("content-replacement:" + itemID) else { return nil }
        return try JSONDecoder().decode(NASContentReplacement.self, from: Data(value.utf8))
    }

    public func saveContentReplacement(_ operation: NASContentReplacement) throws {
        try setMetadata("content-replacement:" + operation.itemID,
            value: String(decoding: JSONEncoder().encode(operation), as: UTF8.self))
    }

    public func clearContentReplacement(itemID: String) throws {
        let query = try prepare("DELETE FROM metadata WHERE key = ?")
        defer { sqlite3_finalize(query) }
        bind("content-replacement:" + itemID, to: 1, in: query)
        try stepDone(query)
    }

    public func namespaceOperation(itemID: String) throws -> NASNamespaceOperation? {
        guard let value = try metadataValue("namespace-operation:" + itemID) else { return nil }
        return try JSONDecoder().decode(NASNamespaceOperation.self, from: Data(value.utf8))
    }

    public func saveNamespaceOperation(_ operation: NASNamespaceOperation) throws {
        try setMetadata("namespace-operation:" + operation.original.id,
            value: String(decoding: JSONEncoder().encode(operation), as: UTF8.self))
    }

    public func clearNamespaceOperation(itemID: String) throws {
        let query = try prepare("DELETE FROM metadata WHERE key = ?")
        defer { sqlite3_finalize(query) }
        bind("namespace-operation:" + itemID, to: 1, in: query)
        try stepDone(query)
    }

    /// Both paths were independently observed to exist. Retire the recovery
    /// step; a rich collision error lets the system choose a distinct name.
    public func recordNamespaceCollision(_ operation: NASNamespaceOperation) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try setMetadata("namespace-collision:" + operation.original.id,
                value: String(decoding: JSONEncoder().encode(operation), as: UTF8.self))
            try clearNamespaceOperation(itemID: operation.original.id)
            var updates: [RemoteDriveItem] = []
            if let current = try item(id: operation.original.id) { updates.append(current) }
            if let path = operation.stepTargetPath, let target = try item(relativePath: path) { updates.append(target) }
            try appendRemoteChanges(updates)
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Called only after a successful namespace callback, including acceptance
    /// of the incumbent's unchanged name. Never infer success from a UI read.
    public func acknowledgeNamespaceCollision(itemID: String, confirmedPath: String) throws {
        guard let value = try metadataValue("namespace-collision:" + itemID),
              try namespaceOperation(itemID: itemID) == nil,
              let current = try item(id: itemID), current.relativePath == confirmedPath else { return }
        let operation = try JSONDecoder().decode(NASNamespaceOperation.self, from: Data(value.utf8))
        try execute("BEGIN IMMEDIATE")
        do {
            let retire = try prepare("""
                UPDATE namespace_activity_history SET status='cancelled',
                    error_message='同名冲突已处理，已保留副本', completed_at=COALESCE(completed_at,?)
                WHERE kind='rename' AND status='failed' AND
                    (id=? OR relative_path IN (?,?) OR previous_path IN (?,?))
                """)
            defer { sqlite3_finalize(retire) }
            sqlite3_bind_double(retire, 1, Date().timeIntervalSince1970)
            bind("rename:" + itemID, to: 2, in: retire)
            for index in [3, 5] { bind(operation.original.relativePath, to: Int32(index), in: retire) }
            for index in [4, 6] { bind(operation.current.relativePath, to: Int32(index), in: retire) }
            try stepDone(retire)
            let clear = try prepare("DELETE FROM metadata WHERE key=?")
            defer { sqlite3_finalize(clear) }; bind("namespace-collision:" + itemID, to: 1, in: clear); try stepDone(clear)
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func applyRemoteMutation(
        _ item: RemoteDriveItem,
        replacing previous: RemoteDriveItem
    ) throws {
        try requireLegacyCatalogWriter()
        guard item.id == previous.id,
              item.isFolder == previous.isFolder,
              !item.isDeleted else {
            throw MetadataStoreError.sqlite("远端变更结果与原项目不一致")
        }
        let renamed = item.applying(policy: previous.availabilityPolicy)
        try execute("BEGIN IMMEDIATE")
        do {
            try requireLegacyCatalogWriter()
            try setMetadata("nas_local_namespace_changed_at", value: String(Date().timeIntervalSince1970))
            if previous.relativePath != renamed.relativePath {
                let newPrefix = renamed.relativePath + "/"
                let conflicts = try prepare(
                    """
                    SELECT id
                      FROM remote_items
                     WHERE id != ?
                       AND (
                            relative_path = ? COLLATE NOCASE
                            OR (? = 1 AND substr(relative_path, 1, length(?)) = ? COLLATE NOCASE)
                       )
                    """
                )
                bind(renamed.id, to: 1, in: conflicts)
                bind(renamed.relativePath, to: 2, in: conflicts)
                sqlite3_bind_int(conflicts, 3, renamed.isFolder ? 1 : 0)
                bind(newPrefix, to: 4, in: conflicts)
                bind(newPrefix, to: 5, in: conflicts)
                var conflictIDs: [String] = []
                while sqlite3_step(conflicts) == SQLITE_ROW {
                    if let id = textColumn(conflicts, index: 0) {
                        conflictIDs.append(id)
                    }
                }
                sqlite3_finalize(conflicts)

                for conflictID in conflictIDs {
                    for table in [
                        "hydration_queue",
                        "directory_discovery_queue",
                        "availability_overrides",
                        "pending_keep_downloaded_actions",
                        "pending_release_space_actions"
                    ] {
                        let deleteSupport = try prepare("DELETE FROM \(table) WHERE remote_id = ?")
                        bind(conflictID, to: 1, in: deleteSupport)
                        try stepDone(deleteSupport)
                        sqlite3_finalize(deleteSupport)
                    }
                    for table in ["remote_items", "remote_items_staging"] {
                        let deleteItem = try prepare("DELETE FROM \(table) WHERE id = ?")
                        bind(conflictID, to: 1, in: deleteItem)
                        try stepDone(deleteItem)
                        sqlite3_finalize(deleteItem)
                    }
                }
            }

            for table in ["remote_items", "remote_items_staging"] {
                let update = try prepare(
                    """
                    UPDATE \(table)
                       SET parent_id = ?, name = ?, relative_path = ?, is_folder = ?,
                           is_root = ?, size = ?, modified_at = ?, etag = ?, ctag = ?,
                           quickxor = ?, availability_policy = ?
                     WHERE id = ?
                    """
                )
                defer { sqlite3_finalize(update) }
                bind(renamed.parentID, to: 1, in: update)
                bind(renamed.name, to: 2, in: update)
                bind(renamed.relativePath, to: 3, in: update)
                sqlite3_bind_int(update, 4, renamed.isFolder ? 1 : 0)
                sqlite3_bind_int(update, 5, renamed.isRoot ? 1 : 0)
                sqlite3_bind_int64(update, 6, renamed.size)
                if let modifiedAt = renamed.modifiedAt {
                    sqlite3_bind_double(update, 7, modifiedAt.timeIntervalSince1970)
                } else {
                    sqlite3_bind_null(update, 7)
                }
                bind(renamed.eTag, to: 8, in: update)
                bind(renamed.cTag, to: 9, in: update)
                bind(renamed.quickXorHash, to: 10, in: update)
                bind(renamed.availabilityPolicy.rawValue, to: 11, in: update)
                bind(renamed.id, to: 12, in: update)
                try stepDone(update)

                if renamed.isFolder, previous.relativePath != renamed.relativePath {
                    let descendants = try prepare(
                        """
                        UPDATE \(table)
                           SET relative_path = ? || substr(relative_path, length(?) + 1)
                         WHERE substr(relative_path, 1, length(?)) = ?
                        """
                    )
                    defer { sqlite3_finalize(descendants) }
                    let oldPrefix = previous.relativePath + "/"
                    bind(renamed.relativePath, to: 1, in: descendants)
                    bind(previous.relativePath, to: 2, in: descendants)
                    bind(oldPrefix, to: 3, in: descendants)
                    bind(oldPrefix, to: 4, in: descendants)
                    try stepDone(descendants)
                    try refreshFolderVersionsBelow(renamed.relativePath + "/", in: table)
                }
            }
            try recordCreationDate(id: renamed.id, createdAt: renamed.createdAt ?? previous.createdAt)
            try recordPermissions(id: renamed.id, permissions: renamed.permissions ?? previous.permissions)
            if previous.relativePath != renamed.relativePath {
                // Transfers begun before a namespace change finish by record ID.
                // Keep their paths attached to the renamed item, so a successful
                // retry at the new path supersedes an earlier failure.
                for transferTable in ["transfer_history", "transfer_current"] {
                let updateTransfers = try prepare("""
                    UPDATE \(transferTable)
                       SET relative_path = ? || substr(relative_path, length(?) + 1)
                     WHERE relative_path = ?
                        OR (? = 1 AND substr(relative_path, 1, length(?)) = ?)
                    """)
                defer { sqlite3_finalize(updateTransfers) }
                bind(renamed.relativePath, to: 1, in: updateTransfers)
                bind(previous.relativePath, to: 2, in: updateTransfers)
                bind(previous.relativePath, to: 3, in: updateTransfers)
                sqlite3_bind_int(updateTransfers, 4, renamed.isFolder ? 1 : 0)
                bind(previous.relativePath + "/", to: 5, in: updateTransfers)
                bind(previous.relativePath + "/", to: 6, in: updateTransfers)
                try stepDone(updateTransfers)
                }
            }
            if let fingerprint = renamed.contentFingerprint,
               previous.eTag == renamed.eTag, previous.cTag == renamed.cTag, previous.size == renamed.size {
                try storeContentFingerprint(for: renamed, hash: fingerprint)
            }
            var changedItems = [renamed]
            if previous.parentID != renamed.parentID,
               let oldParentID = previous.parentID,
               let oldParent = try self.item(id: oldParentID) {
                changedItems.append(oldParent)
            }
            try appendRemoteChanges(changedItems)
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// The NAS share that relative paths resolve against. A folder's remote
    /// version is the canonical remote path (see `NASRemoteVersion`), so a
    /// subtree move cannot refresh descendant versions without this prefix.
    public func setRemoteRootPath(_ path: String) throws {
        let normalized = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        try setMetadata(Self.remoteRootPathKey, value: normalized)
    }

    public func remoteRootPath() throws -> String? {
        try metadataValue(Self.remoteRootPathKey)
    }

    /// Mirrors `SynologyNASService.remotePath(for:)` so a subtree that moved can
    /// restamp itself without going back through the service.
    static func folderVersion(remoteRootPath root: String, relativePath: String) -> String {
        NASRemoteVersion.make(
            remotePath: relativePath.isEmpty ? root : root + "/" + relativePath,
            isFolder: true, modifiedTime: nil, size: 0)
    }

    /// Aligns every folder below `prefix` with the version its new path implies.
    /// Only folders need this: a file version is mtime+size, not a path hash.
    private func refreshFolderVersionsBelow(_ prefix: String, in table: String) throws {
        guard let root = try remoteRootPath(), !root.isEmpty else { return }
        let statement = try prepare(
            """
            SELECT id, relative_path FROM \(table)
             WHERE is_folder = 1 AND is_root = 0 AND substr(relative_path, 1, length(?)) = ?
            """
        )
        var rows: [(id: String, path: String)] = []
        do {
            defer { sqlite3_finalize(statement) }
            bind(prefix, to: 1, in: statement)
            bind(prefix, to: 2, in: statement)
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, let id = textColumn(statement, index: 0),
                      let path = textColumn(statement, index: 1) else { throw sqliteError() }
                rows.append((id, path))
            }
        }
        guard !rows.isEmpty else { return }
        let update = try prepare("UPDATE \(table) SET etag = ?, ctag = ? WHERE id = ?")
        defer { sqlite3_finalize(update) }
        for row in rows {
            let version = Self.folderVersion(remoteRootPath: root, relativePath: row.path)
            sqlite3_reset(update)
            sqlite3_clear_bindings(update)
            bind(version, to: 1, in: update)
            bind(version, to: 2, in: update)
            bind(row.id, to: 3, in: update)
            try stepDone(update)
        }
    }

    /// One-shot repair for indexes written by builds that rewrote subtree paths
    /// without refreshing descendant versions. Those rows compare their stale
    /// stamp against the current path forever, so every later rename, move or
    /// delete of such a folder fails its optimistic preflight.
    public func repairFolderVersionStamps() throws -> [String] {
        try requireLegacyCatalogWriter()
        guard let root = try remoteRootPath(), !root.isEmpty,
              try metadataValue(Self.folderVersionRepairKey) == nil else { return [] }
        let statement = try prepare(
            "SELECT id, relative_path, etag FROM remote_items WHERE is_folder = 1 AND is_root = 0")
        var stale: [(id: String, version: String)] = []
        do {
            defer { sqlite3_finalize(statement) }
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, let id = textColumn(statement, index: 0),
                      let path = textColumn(statement, index: 1) else { throw sqliteError() }
                let version = Self.folderVersion(remoteRootPath: root, relativePath: path)
                if textColumn(statement, index: 2) != version {
                    stale.append((id, version))
                }
            }
        }
        try execute("BEGIN IMMEDIATE")
        do {
            try requireLegacyCatalogWriter()
            let update = try prepare("UPDATE remote_items SET etag = ?, ctag = ? WHERE id = ?")
            do {
                defer { sqlite3_finalize(update) }
                for row in stale {
                    sqlite3_reset(update)
                    sqlite3_clear_bindings(update)
                    bind(row.version, to: 1, in: update)
                    bind(row.version, to: 2, in: update)
                    bind(row.id, to: 3, in: update)
                    try stepDone(update)
                }
            }
            // A queued namespace operation embeds a snapshot of the item it
            // targets. Restamping the row alone would leave that snapshot stale,
            // so the operation would fail its preflight and retire unanswered.
            try restampPendingNamespaceOperations(versions: Dictionary(
                uniqueKeysWithValues: stale.map { ($0.id, $0.version) }))
            try setMetadata(Self.folderVersionRepairKey, value: "1")
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        return stale.map(\.id)
    }

    private func restampPendingNamespaceOperations(versions: [String: String]) throws {
        guard !versions.isEmpty else { return }
        let statement = try prepare(
            "SELECT key, value FROM metadata WHERE key GLOB 'namespace-operation:*'")
        var rewritten: [(String, String)] = []
        do {
            defer { sqlite3_finalize(statement) }
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, let key = textColumn(statement, index: 0),
                      let value = textColumn(statement, index: 1) else { throw sqliteError() }
                guard var operation = try? JSONDecoder().decode(
                    NASNamespaceOperation.self, from: Data(value.utf8)),
                      let version = versions[operation.current.id] else { continue }
                operation.current = operation.current.withRemoteVersion(version)
                let encoded = try JSONEncoder().encode(operation)
                rewritten.append((key, String(decoding: encoded, as: UTF8.self)))
            }
        }
        for (key, value) in rewritten {
            try setMetadata(key, value: value)
        }
    }

    public func creationReceipt(requestID: String) throws -> String? {
        let query = try prepare("SELECT remote_id FROM nas_creation_receipts WHERE request_id=?")
        defer { sqlite3_finalize(query) }
        bind(requestID, to: 1, in: query)
        let step = sqlite3_step(query)
        guard step == SQLITE_ROW || step == SQLITE_DONE else { throw sqliteError() }
        return step == SQLITE_ROW ? textColumn(query, index: 0) : nil
    }

    public func applyRemoteCreation(_ item: RemoteDriveItem, completingTransferID: String? = nil,
                                    creationRequestID: String? = nil,
                                    pendingUploadID: String? = nil,
                                    nativeConfirmation: NativeContentConfirmation? = nil,
                                    requireFreshNativeIdentity: Bool = false) throws {
        try requireLegacyCatalogWriter()
        try applyRemoteCreationOwned(item, completingTransferID: completingTransferID, creationRequestID: creationRequestID,
            pendingUploadID: pendingUploadID, nativeConfirmation: nativeConfirmation, requireFreshNativeIdentity: requireFreshNativeIdentity)
    }

    private func applyRemoteCreationOwned(_ item: RemoteDriveItem, completingTransferID: String? = nil,
                                    creationRequestID: String? = nil, pendingUploadID: String? = nil,
                                    nativeConfirmation: NativeContentConfirmation? = nil,
                                    requireFreshNativeIdentity: Bool = false,
                                    kernelProjection: KernelCatalogProjection? = nil) throws {
        guard !item.isRoot, !item.isDeleted, item.parentID != nil else {
            throw MetadataStoreError.sqlite("远端创建结果无效")
        }
        try execute("BEGIN IMMEDIATE")
        do {
            if let kernelProjection {
                try validateKernelProjection(kernelProjection, item: item)
            } else { try requireLegacyCatalogWriter() }
            let previous = try self.item(id: item.id)
            if let occupied = previous, occupied.relativePath != item.relativePath {
                throw MetadataStoreError.sqlite("创建项目的编号已由其他路径占用")
            }
            if requireFreshNativeIdentity {
                guard let request=creationRequestID,!request.isEmpty,request.utf8.count<=1024,
                      !request.contains("\0"),!item.isFolder,let parent=item.parentID else {
                    throw MetadataStoreError.sqlite("系统创建请求身份无效")
                }
                let receipt=try creationReceipt(requestID:request)
                guard receipt == nil || receipt == item.id else {
                    throw MetadataStoreError.sqlite("系统创建请求已绑定其他项目")
                }
                if let occupied=try self.item(parentID:parent,name:item.name),occupied.id != item.id {
                    throw MetadataStoreError.sqlite("系统创建目标已由其他项目占用")
                }
                // An identifier already visible in the catalog might already
                // exist in the native domain. Reusing it can merge or replace
                // disk items; only an earlier receipt for this exact request
                // permits an idempotent response.
                if previous != nil && receipt != item.id {
                    throw MetadataStoreError.sqlite("已有项目未能证明属于此系统创建请求")
                }
            }
            let creationDateChanged = try item.createdAt.map {
                try creationDates(itemIDs: [item.id])[item.id] != $0
            } ?? false
            let permissionsChanged = try item.permissions.map {
                try itemPermissions(itemIDs: [item.id])[item.id] != $0
            } ?? false
            let item = item.applying(policy: try item.parentID.flatMap { try self.item(id: $0)?.availabilityPolicy } ?? item.availabilityPolicy)
            for table in ["remote_items", "remote_items_staging"] {
                let statement = try prepare(
                    """
                    INSERT INTO \(table)
                        (id, parent_id, name, relative_path, is_folder, is_root, size,
                         modified_at, etag, ctag, quickxor, availability_policy)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET parent_id=excluded.parent_id,
                        name=excluded.name, relative_path=excluded.relative_path,
                        is_folder=excluded.is_folder, is_root=excluded.is_root,
                        size=excluded.size, modified_at=excluded.modified_at,
                        etag=excluded.etag, ctag=excluded.ctag, quickxor=excluded.quickxor,
                        availability_policy=excluded.availability_policy
                    WHERE parent_id IS NOT excluded.parent_id OR name IS NOT excluded.name
                       OR relative_path IS NOT excluded.relative_path OR is_folder IS NOT excluded.is_folder
                       OR is_root IS NOT excluded.is_root OR size IS NOT excluded.size
                       OR modified_at IS NOT excluded.modified_at OR etag IS NOT excluded.etag
                       OR ctag IS NOT excluded.ctag OR quickxor IS NOT excluded.quickxor
                       OR availability_policy IS NOT excluded.availability_policy
                    """
                )
                defer { sqlite3_finalize(statement) }
                bind(item.id, to: 1, in: statement)
                bind(item.parentID, to: 2, in: statement)
                bind(item.name, to: 3, in: statement)
                bind(item.relativePath, to: 4, in: statement)
                sqlite3_bind_int(statement, 5, item.isFolder ? 1 : 0)
                sqlite3_bind_int(statement, 6, 0)
                sqlite3_bind_int64(statement, 7, item.size)
                if let modifiedAt = item.modifiedAt {
                    sqlite3_bind_double(statement, 8, modifiedAt.timeIntervalSince1970)
                } else {
                    sqlite3_bind_null(statement, 8)
                }
                bind(item.eTag, to: 9, in: statement)
                bind(item.cTag, to: 10, in: statement)
                bind(item.quickXorHash, to: 11, in: statement)
                bind(item.availabilityPolicy.rawValue, to: 12, in: statement)
                try stepDone(statement)
            }
            if creationDateChanged { try recordCreationDate(item) }
            if permissionsChanged { try recordPermissions(item) }
            try applyUserAvailabilityOverrides(to: item.id)
            if let kernelProjection, let md5 = kernelProjection.md5 {
                try storeContentFingerprint(for: item, hash: md5)
            }
            guard let effectiveItem = try self.item(id: item.id) else {
                throw MetadataStoreError.sqlite("无法读取创建后的有效保留状态")
            }
            var nativeConfirmationChanged = false
            if let nativeConfirmation {
                guard nativeConfirmation.matches(effectiveItem) else { throw MetadataStoreError.staleDirectorySnapshot }
                nativeConfirmationChanged = try requireNativeContentConfirmation(nativeConfirmation, itemID: effectiveItem.id)
            }
            // A successful system replay is a receipt, not a fresh NAS write.
            // Publishing identical rows here keeps invalidating folder/change
            // anchors and falsely makes every existing NAS snapshot too old.
            let remoteChanged = previous != effectiveItem || creationDateChanged || permissionsChanged
            if remoteChanged {
                try setMetadata("nas_local_namespace_changed_at", value: String(Date().timeIntervalSince1970))
            }
            if previous == nil {
                try setMetadata("item_count", value: String(try itemCount(table: "remote_items")))
            }
            var transferProjectionChanged = false
            if let completingTransferID {
                try completeTransfer(id: completingTransferID, transferredBytes: effectiveItem.size)
                transferProjectionChanged = sqlite3_changes(connection) > 0
            }
            if let creationRequestID {
                let receipt = try prepare("INSERT INTO nas_creation_receipts(request_id,remote_id) VALUES(?,?) ON CONFLICT(request_id) DO UPDATE SET remote_id=excluded.remote_id WHERE remote_id IS NOT excluded.remote_id")
                defer { sqlite3_finalize(receipt) }
                bind(creationRequestID, to: 1, in: receipt)
                bind(effectiveItem.id, to: 2, in: receipt)
                try stepDone(receipt)
            }
            if let pendingUploadID {
                // Promotion is atomic with the remote index row: a crash can
                // leave the pending record, but never a completed remote item
                // plus a second local "still uploading" record.
                let delete = try prepare("DELETE FROM pending_uploads WHERE id = ?")
                defer { sqlite3_finalize(delete) }
                bind(pendingUploadID, to: 1, in: delete)
                try stepDone(delete)
                transferProjectionChanged = (sqlite3_changes(connection) > 0) || transferProjectionChanged
            }
            if remoteChanged || transferProjectionChanged || nativeConfirmationChanged {
                try appendRemoteChanges([effectiveItem])
            }
            if let kernelProjection {
                try setMetadata("kernel-projection:" + item.id, value: String(decoding: try JSONEncoder().encode(kernelProjection), as: UTF8.self))
                try setMetadata("kernel-remote-object:" + kernelProjection.remoteID, value: item.id)
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Adds or refreshes one authoritative directory listing without removing
    /// local-only children that may still be uploading. This is the bulk path
    /// used by the host app while it recursively discovers the NAS namespace.
    /// Keeping the merge in one transaction makes a large placeholder index
    /// practical while preserving stable File Provider item identifiers.
    private func listingMetadataMatches(_ candidate: RemoteDriveItem, existing: RemoteDriveItem,
                                        createdAt: Date?, permissions: NASItemPermissions?) -> Bool {
        candidate.replacingAuxiliaryMetadata(createdAt: candidate.createdAt ?? createdAt,
            permissions: candidate.permissions ?? permissions)
            == existing.replacingAuxiliaryMetadata(createdAt: createdAt, permissions: permissions)
    }

    public func mergeRemoteChildrenForDiscovery(
        _ discoveredChildren: [RemoteDriveItem],
        parentID: String
    ) throws -> Int {
        try requireLegacyCatalogWriter()
        var localChildren: [RemoteDriveItem] = []
        var offset = 0
        repeat {
            let page = try children(parentID: parentID, offset: offset, limit: 1_000)
            localChildren.append(contentsOf: page)
            offset += page.count
            if page.count < 1_000 { break }
        } while true

        let localByID = Dictionary(uniqueKeysWithValues: localChildren.map { ($0.id, $0) })
        let knownCreationDates = try creationDates(itemIDs: localChildren.map(\.id))
        let knownPermissions = try itemPermissions(itemIDs: localChildren.map(\.id))
        var localByPath: [String: [RemoteDriveItem]] = [:]
        for item in localChildren {
            let key = item.relativePath.precomposedStringWithCanonicalMapping.lowercased()
            localByPath[key, default: []].append(item)
        }

        var changedItems: [RemoteDriveItem] = []
        changedItems.reserveCapacity(discoveredChildren.count)
        for discovered in discoveredChildren {
            let remote = try resolvingNASIdentity(discovered.rebased(parentID: parentID))
            let pathKey = remote.relativePath.precomposedStringWithCanonicalMapping.lowercased()
            let pathMatches = localByPath[pathKey] ?? []
            if let existing = pathMatches.first(where: { $0.id != remote.id })
                ?? localByID[remote.id]
                ?? pathMatches.first {
                let effective = remote.rebased(
                    id: existing.id,
                    parentID: parentID,
                    policy: existing.availabilityPolicy,
                    fingerprint: existing.eTag == remote.eTag && existing.cTag == remote.cTag && existing.size == remote.size
                        ? existing.contentFingerprint : nil
                )
                if !listingMetadataMatches(effective, existing: existing,
                    createdAt: knownCreationDates[existing.id], permissions: knownPermissions[existing.id]) {
                    changedItems.append(effective)
                }
            } else {
                changedItems.append(remote)
            }
        }
        guard !changedItems.isEmpty else { return 0 }

        // Ordinary child listings only change the listed records. A moved
        // existing folder can change inheritance for its cached descendants.
        let needsSubtreePolicyRefresh = try changedItems.contains { changed in
            guard changed.isFolder, let old = try item(id: changed.id) else { return false }
            return old.parentID != changed.parentID || old.relativePath != changed.relativePath
        }

        try execute("BEGIN IMMEDIATE")
        do {
            try requireLegacyCatalogWriter()
            for table in ["remote_items", "remote_items_staging"] {
                let upsert = try prepare(
                    """
                    INSERT INTO \(table)(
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
                for item in changedItems {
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
                }
            }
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
            for item in changedItems {
                guard let createdAt = item.createdAt else { continue }
                sqlite3_reset(recordCreation)
                sqlite3_clear_bindings(recordCreation)
                bind(item.id, to: 1, in: recordCreation)
                sqlite3_bind_double(recordCreation, 2, createdAt.timeIntervalSince1970)
                try stepDone(recordCreation)
            }
            for item in changedItems {
                guard let permissions = item.permissions else { continue }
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
            if needsSubtreePolicyRefresh {
                try applyUserAvailabilityOverrides()
            } else {
                for changed in changedItems { try applyUserAvailabilityOverrides(to: changed.id) }
            }
            let effectiveChangedItems = try changedItems.compactMap { changed in
                try item(id: changed.id)
            }
            try appendRemoteChanges(effectiveChangedItems)
            try setMetadata("item_count", value: String(try itemCount(table: "remote_items")))
            try execute("COMMIT")
            return changedItems.count
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// The DSM-side manifest is optional. This queue lets an ordinary NAS
    /// account index folders gradually through File Station without installing
    /// a binary or privileged scheduled task on the NAS.
    public func seedClientIndexQueue() throws {
        try execute(
            """
            INSERT OR IGNORE INTO client_index_queue(remote_id, relative_path, depth, status)
            SELECT id, relative_path,
                   length(relative_path) - length(replace(relative_path, '/', '')),
                   'queued'
              FROM remote_items WHERE is_folder = 1
            """
        )
        try execute("UPDATE client_index_queue SET status = 'queued' WHERE status = 'working' AND last_attempt_at < \(Date().addingTimeInterval(-600).timeIntervalSince1970)")
    }

    public func enqueueClientIndexFolders(_ items: [RemoteDriveItem]) throws {
        let statement = try prepare(
            """
            INSERT INTO client_index_queue(remote_id, relative_path, depth, status)
            VALUES (?, ?, ?, 'queued')
            ON CONFLICT(remote_id) DO UPDATE SET
                relative_path=excluded.relative_path,
                depth=excluded.depth
            """
        )
        defer { sqlite3_finalize(statement) }
        for item in items where item.isFolder {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            bind(item.id, to: 1, in: statement)
            bind(item.relativePath, to: 2, in: statement)
            sqlite3_bind_int64(statement, 3, Int64(item.relativePath.split(separator: "/").count))
            try stepDone(statement)
        }
    }

    public func reserveClientIndexCandidate(now: Date = Date()) throws -> ClientIndexCandidate? {
        try execute("BEGIN IMMEDIATE")
        do {
            let select = try prepare(
                """
                SELECT q.remote_id, q.relative_path
                  FROM client_index_queue q INDEXED BY client_index_priority
                  JOIN remote_items r ON r.id = q.remote_id AND r.is_folder = 1
                 WHERE q.status = 'queued'
                    OR (q.status = 'failed' AND q.last_attempt_at < ?)
                    OR (q.status = 'completed' AND q.completed_at < ?)
                    OR (q.status = 'working' AND q.last_attempt_at < ?)
                 ORDER BY CASE q.status WHEN 'queued' THEN 0 ELSE 1 END,
                          q.depth, q.relative_path COLLATE NOCASE
                 LIMIT 1
                """
            )
            defer { sqlite3_finalize(select) }
            sqlite3_bind_double(select, 1, now.addingTimeInterval(-15 * 60).timeIntervalSince1970)
            sqlite3_bind_double(select, 2, now.addingTimeInterval(-24 * 60 * 60).timeIntervalSince1970)
            sqlite3_bind_double(select, 3, now.addingTimeInterval(-10 * 60).timeIntervalSince1970)
            guard sqlite3_step(select) == SQLITE_ROW,
                  let id = textColumn(select, index: 0),
                  let path = textColumn(select, index: 1) else {
                try execute("COMMIT")
                return nil
            }
            let update = try prepare("UPDATE client_index_queue SET status = 'working', last_attempt_at = ? WHERE remote_id = ?")
            defer { sqlite3_finalize(update) }
            sqlite3_bind_double(update, 1, now.timeIntervalSince1970)
            bind(id, to: 2, in: update)
            try stepDone(update)
            try execute("COMMIT")
            return ClientIndexCandidate(remoteID: id, relativePath: path)
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func finishClientIndexCandidate(remoteID: String, error: String? = nil, now: Date = Date()) throws {
        let statement = try prepare(
            """
            UPDATE client_index_queue
               SET status = ?, completed_at = CASE WHEN ? IS NULL THEN ? ELSE completed_at END,
                   last_error = ?
             WHERE remote_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(error == nil ? "completed" : "failed", to: 1, in: statement)
        bind(error, to: 2, in: statement)
        sqlite3_bind_double(statement, 3, now.timeIntervalSince1970)
        bind(error.map { String($0.prefix(500)) }, to: 4, in: statement)
        bind(remoteID, to: 5, in: statement)
        try stepDone(statement)
    }

    public func deferClientIndexCandidate(remoteID: String, now: Date = Date()) throws {
        let statement = try prepare(
            "UPDATE client_index_queue SET status = 'failed', last_attempt_at = ?, last_error = NULL WHERE remote_id = ?"
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.addingTimeInterval(-14 * 60).timeIntervalSince1970)
        bind(remoteID, to: 2, in: statement)
        try stepDone(statement)
    }

    public func clientIndexProgress() throws -> (completed: Int, total: Int) {
        let statement = try prepare(
            "SELECT COUNT(*), SUM(CASE WHEN status = 'completed' THEN 1 ELSE 0 END) FROM client_index_queue"
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
        return (Int(sqlite3_column_int64(statement, 1)), Int(sqlite3_column_int64(statement, 0)))
    }

    public func pruneClientIndexQueue() throws {
        try execute(
            """
            DELETE FROM client_index_queue
             WHERE NOT EXISTS (
                SELECT 1 FROM remote_items r
                 WHERE r.id = client_index_queue.remote_id AND r.is_folder = 1
             )
            """
        )
    }

    /// Reserves one direct-child refresh. Finder can create several enumerators
    /// for the same directory in quick succession, so the SQLite lease is the
    /// cross-process/coalescing boundary shared by the app and extension.
    public func directoryMutationToken() throws -> String {
        try metadataValue("nas_local_namespace_changed_at") ?? "initial"
    }

    public func directoryWasRecentlyRefreshed(parentID: String, within interval: TimeInterval, now: Date = Date()) throws -> Bool {
        let statement = try prepare("SELECT last_success_at FROM directory_refresh_state WHERE parent_id = ?")
        defer { sqlite3_finalize(statement) }
        bind(parentID, to: 1, in: statement)
        guard sqlite3_step(statement) == SQLITE_ROW,
              sqlite3_column_type(statement, 0) != SQLITE_NULL else { return false }
        return now.timeIntervalSince1970 - sqlite3_column_double(statement, 0) < interval
    }

    public func reserveDirectoryRefresh(
        parentID: String,
        minInterval: TimeInterval,
        retryInterval: TimeInterval = 5 * 60,
        leaseDuration: TimeInterval = 2 * 60,
        now: Date = Date()
    ) throws -> Bool {
        try execute("BEGIN IMMEDIATE")
        defer { try? execute("ROLLBACK") }
        let statement = try prepare(
            """
            SELECT last_attempt_at, last_success_at, lease_until, last_error
              FROM directory_refresh_state
             WHERE parent_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(parentID, to: 1, in: statement)
        var lastAttempt: TimeInterval?
        var lastSuccess: TimeInterval?
        var leaseUntil: TimeInterval?
        var lastError: String?
        if sqlite3_step(statement) == SQLITE_ROW {
            if sqlite3_column_type(statement, 0) != SQLITE_NULL {
                lastAttempt = sqlite3_column_double(statement, 0)
            }
            if sqlite3_column_type(statement, 1) != SQLITE_NULL {
                lastSuccess = sqlite3_column_double(statement, 1)
            }
            if sqlite3_column_type(statement, 2) != SQLITE_NULL {
                leaseUntil = sqlite3_column_double(statement, 2)
            }
            lastError = textColumn(statement, index: 3)
        }

        let timestamp = now.timeIntervalSince1970
        if let leaseUntil, leaseUntil > timestamp { return false }
        let manifestGeneratedAt = try metadataValue("nas_manifest_generated_at").flatMap(TimeInterval.init)
        let effectiveSuccess = max(lastSuccess ?? 0, manifestGeneratedAt ?? 0)
        if effectiveSuccess > 0, timestamp - effectiveSuccess < minInterval { return false }
        if lastError != nil,
           let lastAttempt,
           timestamp - lastAttempt < retryInterval { return false }

        let reserve = try prepare(
            """
            INSERT INTO directory_refresh_state(
                parent_id, last_attempt_at, last_success_at, lease_until, last_error
            ) VALUES (?, ?, NULL, ?, NULL)
            ON CONFLICT(parent_id) DO UPDATE SET
                last_attempt_at=excluded.last_attempt_at,
                lease_until=excluded.lease_until,
                last_error=NULL
            """
        )
        defer { sqlite3_finalize(reserve) }
        bind(parentID, to: 1, in: reserve)
        sqlite3_bind_double(reserve, 2, timestamp)
        sqlite3_bind_double(reserve, 3, timestamp + leaseDuration)
        try stepDone(reserve)
        try execute("COMMIT")
        return true
    }

    public func finishDirectoryRefresh(
        parentID: String,
        error: String? = nil,
        now: Date = Date()
    ) throws {
        let statement = try prepare(
            """
            UPDATE directory_refresh_state
               SET last_success_at = CASE WHEN ? IS NULL THEN ? ELSE last_success_at END,
                   lease_until = NULL,
                   last_error = ?
             WHERE parent_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(error, to: 1, in: statement)
        sqlite3_bind_double(statement, 2, now.timeIntervalSince1970)
        bind(error, to: 3, in: statement)
        bind(parentID, to: 4, in: statement)
        try stepDone(statement)
    }

    /// Reconciles one authoritative NAS directory listing in one transaction.
    /// Active upload paths are retained until their remote commit is visible,
    /// preventing a concurrent Finder refresh from deleting an optimistic item.
    public func reconcileRemoteChildrenSnapshot(
        _ discoveredChildren: [RemoteDriveItem],
        parentID: String,
        protectedPaths: Set<String> = [],
        listingMutationToken: String? = nil
    ) throws -> Int {
        try requireLegacyCatalogWriter()
        let revision = try changeRevision()
        if let listingMutationToken, try directoryMutationToken() != listingMutationToken {
            throw MetadataStoreError.staleDirectorySnapshot
        }
        let protectedPaths = try protectedPaths.union(pendingMutationPaths())
        var localChildren: [RemoteDriveItem] = []
        var offset = 0
        repeat {
            let page = try children(parentID: parentID, offset: offset, limit: 1_000)
            localChildren.append(contentsOf: page)
            offset += page.count
            if page.count < 1_000 { break }
        } while true

        let localByID = Dictionary(uniqueKeysWithValues: localChildren.map { ($0.id, $0) })
        let knownCreationDates = try creationDates(itemIDs: localChildren.map(\.id))
        let knownPermissions = try itemPermissions(itemIDs: localChildren.map(\.id))
        var localByPath: [String: [RemoteDriveItem]] = [:]
        for item in localChildren {
            localByPath[Self.normalizedPathKey(item.relativePath), default: []].append(item)
        }

        var retainedLocalIDs = Set<String>()
        var changedItems: [RemoteDriveItem] = []
        changedItems.reserveCapacity(discoveredChildren.count)
        for discovered in discoveredChildren {
            let remote = try resolvingNASIdentity(discovered.rebased(parentID: parentID))
            let pathMatches = localByPath[Self.normalizedPathKey(remote.relativePath)] ?? []
            if protectedPaths.contains(where: { remote.relativePath == $0 || remote.relativePath.hasPrefix($0 + "/") }) {
                retainedLocalIDs.formUnion(pathMatches.map(\.id))
                retainedLocalIDs.insert(remote.id)
                continue
            }
            if let existing = pathMatches.first(where: { $0.id != remote.id })
                ?? localByID[remote.id]
                ?? pathMatches.first {
                retainedLocalIDs.insert(existing.id)
                let effective = remote.rebased(
                    id: existing.id,
                    parentID: parentID,
                    policy: existing.availabilityPolicy,
                    fingerprint: existing.eTag == remote.eTag && existing.cTag == remote.cTag && existing.size == remote.size
                        ? existing.contentFingerprint : nil
                )
                if !listingMetadataMatches(effective, existing: existing,
                    createdAt: knownCreationDates[existing.id], permissions: knownPermissions[existing.id]) {
                    changedItems.append(effective)
                }
            } else {
                retainedLocalIDs.insert(remote.id)
                changedItems.append(remote)
            }
        }

        for stale in localChildren where !retainedLocalIDs.contains(stale.id) {
            let isProtected = protectedPaths.contains {
                stale.relativePath == $0 || $0.hasPrefix(stale.relativePath + "/") || stale.relativePath.hasPrefix($0 + "/")
            }
            if isProtected { continue }
            changedItems.append(RemoteDriveItem(
                id: stale.id,
                parentID: stale.parentID,
                name: stale.name,
                relativePath: stale.relativePath,
                isFolder: stale.isFolder,
                isRoot: false,
                isDeleted: true,
                size: stale.size,
                modifiedAt: stale.modifiedAt,
                eTag: stale.eTag,
                cTag: stale.cTag,
                quickXorHash: stale.quickXorHash,
                availabilityPolicy: stale.availabilityPolicy
            ))
        }
        guard !changedItems.isEmpty else { return 0 }
        _ = try commitIncrementalRefresh(
            deltaLink: URL(string: "bindrive-nas://directory/\(Date().timeIntervalSince1970)")!,
            rootID: nil,
            changedItems: changedItems,
            expectedRevision: revision
        )
        return changedItems.count
    }

    public func applyRemoteRename(
        _ item: RemoteDriveItem,
        replacing previous: RemoteDriveItem
    ) throws {
        try applyRemoteMutation(item, replacing: previous)
    }

    public func applyRemoteDeletion(of item: RemoteDriveItem) throws {
        try requireLegacyCatalogWriter()
        guard !item.isRoot else {
            throw MetadataStoreError.sqlite("不能删除云盘根目录")
        }
        let deleted = RemoteDriveItem(
            id: item.id,
            parentID: item.parentID,
            name: item.name,
            relativePath: item.relativePath,
            isFolder: item.isFolder,
            isRoot: false,
            isDeleted: true,
            size: item.size,
            modifiedAt: item.modifiedAt,
            eTag: item.eTag,
            cTag: item.cTag,
            quickXorHash: item.quickXorHash,
            availabilityPolicy: item.availabilityPolicy
        )
        let prefix = item.relativePath + "/"
        try execute("BEGIN IMMEDIATE")
        do {
            try requireLegacyCatalogWriter()
            try setMetadata("nas_local_namespace_changed_at", value: String(Date().timeIntervalSince1970))
            try appendRemoteChanges([deleted])
            for table in ["hydration_queue", "directory_discovery_queue", "availability_overrides"] {
                let statement = try prepare(
                    "DELETE FROM \(table) WHERE remote_id IN (SELECT id FROM remote_items WHERE id = ? OR substr(relative_path, 1, length(?)) = ?)"
                )
                defer { sqlite3_finalize(statement) }
                bind(item.id, to: 1, in: statement)
                bind(prefix, to: 2, in: statement)
                bind(prefix, to: 3, in: statement)
                try stepDone(statement)
            }
            let clearState = try prepare("DELETE FROM transfer_current WHERE relative_path = ? OR substr(relative_path, 1, length(?)) = ?")
            defer { sqlite3_finalize(clearState) }
            bind(item.relativePath, to: 1, in: clearState)
            bind(prefix, to: 2, in: clearState)
            bind(prefix, to: 3, in: clearState)
            try stepDone(clearState)
            let clearCreation = try prepare("""
                DELETE FROM remote_item_created_at
                 WHERE remote_id = ?
                    OR remote_id IN (
                        SELECT id FROM remote_items
                         WHERE substr(relative_path, 1, length(?)) = ?
                    )
                """)
            defer { sqlite3_finalize(clearCreation) }
            bind(item.id, to: 1, in: clearCreation)
            bind(prefix, to: 2, in: clearCreation)
            bind(prefix, to: 3, in: clearCreation)
            try stepDone(clearCreation)
            let clearPermissions = try prepare("""
                DELETE FROM remote_item_permissions
                 WHERE remote_id = ?
                    OR remote_id IN (
                        SELECT id FROM remote_items
                         WHERE substr(relative_path, 1, length(?)) = ?
                    )
                """)
            defer { sqlite3_finalize(clearPermissions) }
            bind(item.id, to: 1, in: clearPermissions)
            bind(prefix, to: 2, in: clearPermissions)
            bind(prefix, to: 3, in: clearPermissions)
            try stepDone(clearPermissions)
            for table in ["remote_items", "remote_items_staging"] {
                let statement = try prepare(
                    "DELETE FROM \(table) WHERE id = ? OR substr(relative_path, 1, length(?)) = ?"
                )
                defer { sqlite3_finalize(statement) }
                bind(item.id, to: 1, in: statement)
                bind(prefix, to: 2, in: statement)
                bind(prefix, to: 3, in: statement)
                try stepDone(statement)
            }
            try setMetadata("item_count", value: String(try itemCount(table: "remote_items")))
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func validateChangeRevision(_ revision: Int) throws {
        let current = try changeRevision()
        let floor = try metadataValue("change_revision_floor").flatMap(Int.init) ?? max(current - 101, 0)
        guard revision >= floor, revision <= current else { throw MetadataStoreError.expiredSyncAnchor }
    }

    /// Directory enumerators only need to rescan when that directory's own
    /// children or presentation changed. Their anchors can outlive the bounded
    /// working-set change log without forcing every old folder to restart.
    public func containerHasRemoteChanges(containerID: String, after revision: Int) throws -> Bool {
        let current = try changeRevision()
        guard revision <= current else { throw MetadataStoreError.expiredSyncAnchor }
        let trackingStart = try metadataValue("directory_change_tracking_started_revision").flatMap(Int.init) ?? current
        if revision < trackingStart { return true } // One conservative rescan after migration.
        let presentation = try metadataValue("file_provider_global_presentation_revision").flatMap(Int.init) ?? 0
        if presentation > revision { return true }
        let query = try prepare("SELECT revision FROM directory_change_revisions WHERE container_id=?")
        defer { sqlite3_finalize(query) }
        bind(containerID, to: 1, in: query)
        let result = sqlite3_step(query)
        if result == SQLITE_DONE { return false }
        guard result == SQLITE_ROW else { throw sqliteError() }
        return sqlite3_column_int64(query, 0) > revision
    }

    /// Keep the history needed by an in-flight system enumeration across app
    /// restarts. The lease prevents abandoned domains retaining history forever.
    public func pinWorkingSetRevision(_ requested: Int? = nil, now: Date = Date()) throws -> Int {
        try execute("BEGIN IMMEDIATE")
        do {
            let revision = try requested ?? changeRevision()
            try validateChangeRevision(revision)
            let floor = try metadataValue("change_revision_floor").flatMap(Int.init) ?? 0
            let old = try metadataValue("working_set_retained_revision").flatMap(Int.init)
            let expiry = try metadataValue("working_set_retention_until").flatMap(Double.init) ?? 0
            let retained = expiry > now.timeIntervalSince1970 && (old ?? -1) >= floor
                ? min(old ?? revision, revision) : revision
            try setMetadata("working_set_retained_revision", value: String(retained))
            try setMetadata("working_set_retention_until", value: String(now.addingTimeInterval(24 * 60 * 60).timeIntervalSince1970))
            try execute("COMMIT")
            return revision
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func acknowledgeWorkingSetRevision(_ revision: Int) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try validateChangeRevision(revision)
            try setMetadata("working_set_retained_revision", value: String(revision))
            try setMetadata("working_set_retention_until", value: String(Date().addingTimeInterval(24 * 60 * 60).timeIntervalSince1970))
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    private func pruneRemoteChanges(through revision: Int) throws {
        var firstRetained = max(revision - 100, 0)
        let expiry = try metadataValue("working_set_retention_until").flatMap(Double.init) ?? 0
        if expiry > Date().timeIntervalSince1970,
           let retained = try metadataValue("working_set_retained_revision").flatMap(Int.init) {
            firstRetained = min(firstRetained, retained + 1)
        }
        // Never claim that history already pruned by an older process exists.
        let previousFloor = try metadataValue("change_revision_floor").flatMap(Int.init) ?? 0
        firstRetained = max(firstRetained, previousFloor + 1)
        try execute("DELETE FROM remote_change_log WHERE revision < \(firstRetained)")
        try setMetadata("change_revision_floor", value: String(max(firstRetained - 1, 0)))
    }

    public func remoteChanges(
        after revision: Int,
        through currentRevision: Int,
        offset: Int,
        limit: Int
    ) throws -> RemoteChangeBatch {
        try execute("BEGIN DEFERRED")
        defer { try? execute("ROLLBACK") }
        try validateChangeRevision(revision)
        let statement = try prepare(
            """
            WITH latest AS (
                SELECT item_id, MAX(revision) AS revision
                  FROM remote_change_log
                 WHERE revision > ? AND revision <= ?
                 GROUP BY item_id
            )
            SELECT log.item_id, log.is_deleted,
                   item.id, item.parent_id, item.name, item.relative_path,
                   item.is_folder, item.is_root, item.size, item.modified_at,
                   item.etag, item.ctag, item.quickxor, item.availability_policy
              FROM latest
              JOIN remote_change_log log
                ON log.item_id = latest.item_id AND log.revision = latest.revision
              LEFT JOIN remote_items item ON item.id = latest.item_id
             ORDER BY latest.revision, latest.item_id
             LIMIT ? OFFSET ?
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(revision))
        sqlite3_bind_int64(statement, 2, Int64(currentRevision))
        sqlite3_bind_int64(statement, 3, Int64(limit))
        sqlite3_bind_int64(statement, 4, Int64(offset))
        var updated: [RemoteDriveItem] = []
        var deleted: [String] = []
        var count = 0
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW, let itemID = textColumn(statement, index: 0) else {
                throw sqliteError()
            }
            count += 1
            if sqlite3_column_int(statement, 1) != 0 || sqlite3_column_type(statement, 2) == SQLITE_NULL {
                deleted.append(itemID)
            } else {
                updated.append(try decodeItem(statement, offset: 2))
            }
        }
        return RemoteChangeBatch(updated: updated, deletedIDs: deleted, count: count)
    }

    /// The complete working set must survive change-log pruning. We publish
    /// all indexed items, matching the scope of remoteChanges. A keyset cursor
    /// prevents deletion or insertion before the current page from shifting
    /// the next page; changes during enumeration are replayed from its anchor.
    public func workingSetItems(afterID: String? = nil, limit: Int, activeOnly: Bool = false) throws -> [RemoteDriveItem] {
        // The full namespace remains available through directoryPage. A fresh
        // kernel domain must not eagerly materialize half a million cloud rows
        // into File Provider's background working set before new changes flow.
        let membership = activeOnly ? """
            WITH active(id) AS (
                SELECT remote_id FROM local_materialized_items
                UNION SELECT id FROM remote_items WHERE availability_policy='keep_downloaded'
                UNION SELECT substr(key,length('kernel-object:')+1) FROM metadata WHERE key GLOB 'kernel-object:*'
                UNION SELECT substr(key,length('kernel-projection:')+1) FROM metadata WHERE key GLOB 'kernel-projection:*'
            )
            """ : ""
        let restriction = activeOnly ? " AND item.id IN (SELECT id FROM active)" : ""
        let statement = try prepare(membership +
            """
            SELECT item.id, item.parent_id, item.name, item.relative_path,
                   item.is_folder, item.is_root, item.size, item.modified_at,
                   item.etag, item.ctag, item.quickxor, item.availability_policy
              FROM remote_items item
             WHERE item.is_root = 0 AND item.id > ?\(restriction)
             ORDER BY item.id
             LIMIT ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(afterID ?? "", to: 1, in: statement)
        sqlite3_bind_int64(statement, 2, Int64(max(0, limit)))
        var items: [RemoteDriveItem] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return items }
            guard result == SQLITE_ROW else { throw sqliteError() }
            items.append(try decodeItem(statement))
        }
    }

    public func recentFolderPollingCandidates(limit: Int) throws -> [RemoteDriveItem] {
        guard limit > 0 else { return [] }
        let statement = try prepare(
            """
            WITH recent AS (
                SELECT item_id, MAX(revision) AS revision
                  FROM remote_change_log
                 GROUP BY item_id
                 ORDER BY revision DESC
                 LIMIT 512
            ), candidates AS (
                SELECT CASE WHEN item.is_folder = 1 THEN item.id ELSE item.parent_id END AS folder_id,
                       recent.revision AS revision
                  FROM recent
                  JOIN remote_items item ON item.id = recent.item_id
            ), ranked AS (
                SELECT candidate.folder_id, MAX(candidate.revision) AS revision
                  FROM candidates candidate
                  JOIN remote_items eligible ON eligible.id=candidate.folder_id
                 WHERE eligible.is_folder=1 AND eligible.is_root=0
                 GROUP BY candidate.folder_id
                 ORDER BY revision DESC, candidate.folder_id
                 LIMIT ?
            )
            SELECT folder.id, folder.parent_id, folder.name, folder.relative_path,
                   folder.is_folder, folder.is_root, folder.size, folder.modified_at,
                   folder.etag, folder.ctag, folder.quickxor, folder.availability_policy
              FROM ranked
              JOIN remote_items folder ON folder.id = ranked.folder_id
             WHERE folder.is_folder = 1 AND folder.is_root = 0
             ORDER BY ranked.revision DESC, folder.id
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(limit))
        var folders: [RemoteDriveItem] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return folders }
            guard result == SQLITE_ROW else { throw sqliteError() }
            folders.append(try decodeItem(statement))
        }
    }

    public func children(parentID: String, offset: Int, limit: Int) throws -> [RemoteDriveItem] {
        let statement = try prepare(
            """
            SELECT id, parent_id, name, relative_path, is_folder, is_root, size,
                   modified_at, etag, ctag, quickxor, availability_policy
              FROM remote_items
             WHERE parent_id = ?
             ORDER BY name COLLATE NOCASE, id
             LIMIT ? OFFSET ?
            """
        )
        defer { sqlite3_finalize(statement) }
        bind(parentID, to: 1, in: statement)
        sqlite3_bind_int64(statement, 2, Int64(limit))
        sqlite3_bind_int64(statement, 3, Int64(offset))
        var result: [RemoteDriveItem] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw sqliteError() }
            result.append(try decodeItem(statement))
        }
    }

    /// A page and its namespace revision come from one WAL read snapshot.
    /// Changes in this container expire the continuation explicitly; unrelated
    /// directory changes cannot silently shift the next page.
    public func directoryPage(parentID: String, afterName: String? = nil,
                              afterID: String? = nil, revision: Int? = nil,
                              limit: Int) throws -> (items: [RemoteDriveItem], revision: Int) {
        guard limit > 0, limit <= 5_000, (afterName == nil) == (afterID == nil),
              revision == nil || revision! >= 0,
              afterID == nil || (revision != nil && !afterID!.isEmpty) else {
            throw MetadataStoreError.expiredSyncAnchor
        }
        try execute("BEGIN DEFERRED")
        defer { try? execute("ROLLBACK") }
        let revisionQuery = try prepare("SELECT revision FROM directory_listing_revisions WHERE container_id=?")
        defer { sqlite3_finalize(revisionQuery) }
        bind(parentID, to: 1, in: revisionQuery)
        let revisionStep = sqlite3_step(revisionQuery)
        guard revisionStep == SQLITE_ROW || revisionStep == SQLITE_DONE else { throw sqliteError() }
        let current = revisionStep == SQLITE_ROW ? Int(sqlite3_column_int64(revisionQuery, 0)) : 0
        if let revision, revision != current { throw MetadataStoreError.expiredSyncAnchor }
        if let afterID, let afterName {
            let key = try prepare("SELECT 1 FROM remote_items WHERE id=? AND parent_id=? AND name=? COLLATE BINARY")
            defer { sqlite3_finalize(key) }
            bind(afterID, to: 1, in: key)
            bind(parentID, to: 2, in: key)
            bind(afterName, to: 3, in: key)
            let step = sqlite3_step(key)
            if step == SQLITE_DONE { throw MetadataStoreError.expiredSyncAnchor }
            guard step == SQLITE_ROW else { throw sqliteError() }
        }
        let statement = try prepare("""
            SELECT id,parent_id,name,relative_path,is_folder,is_root,size,
                   modified_at,etag,ctag,quickxor,availability_policy
              FROM remote_items
             WHERE parent_id = ?
               AND (? IS NULL OR name > ? COLLATE NOCASE
                    OR (name = ? COLLATE NOCASE AND id > ?))
             ORDER BY name COLLATE NOCASE,id LIMIT ?
            """)
        defer { sqlite3_finalize(statement) }
        bind(parentID, to: 1, in: statement)
        bind(afterName, to: 2, in: statement)
        bind(afterName, to: 3, in: statement)
        bind(afterName, to: 4, in: statement)
        bind(afterID, to: 5, in: statement)
        sqlite3_bind_int64(statement, 6, Int64(limit))
        var result: [RemoteDriveItem] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return (result, revision ?? current) }
            guard step == SQLITE_ROW else { throw sqliteError() }
            result.append(try decodeItem(statement))
        }
    }

    public func childCount(parentID: String) throws -> Int {
        let statement = try prepare("SELECT COUNT(*) FROM remote_items WHERE parent_id = ?")
        defer { sqlite3_finalize(statement) }
        bind(parentID, to: 1, in: statement)
        guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
        return Int(sqlite3_column_int64(statement, 0))
    }

    public func smallestDownloadCandidate(maximumSize: Int64) throws -> RemoteDriveItem? {
        let statement = try prepare(
            """
            SELECT id, parent_id, name, relative_path, is_folder, is_root, size,
                   modified_at, etag, ctag, quickxor, availability_policy
              FROM remote_items
             WHERE is_folder = 0 AND is_root = 0 AND size > 0 AND size <= ?
             ORDER BY size, id
             LIMIT 1
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, maximumSize)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw sqliteError() }
        return try decodeItem(statement)
    }

    public func prepareHydrationQueue(now: Date = Date()) throws -> HydrationProgress {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute(
                """
                UPDATE hydration_queue
                   SET status = 'queued'
                 WHERE status IN ('requested', 'downloading')
                   AND COALESCE(last_attempt_at, 0) < \(now.addingTimeInterval(-900).timeIntervalSince1970)
                """
            )

            let select = try prepare(
                """
                SELECT id, relative_path, size, etag, ctag
                  FROM remote_items
                 WHERE is_folder = 0 AND is_root = 0
                   AND availability_policy = 'keep_downloaded'
                """
            )
            defer { sqlite3_finalize(select) }
            let upsert = try prepare(
                """
                INSERT INTO hydration_queue(
                    remote_id, relative_path, expected_size, expected_etag, expected_ctag, status,
                    attempt_count, last_attempt_at, completed_at, downloaded_bytes, last_error
                ) VALUES (?, ?, ?, ?, ?, 'queued', 0, NULL, NULL, 0, NULL)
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
            defer { sqlite3_finalize(upsert) }

            while true {
                let step = sqlite3_step(select)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW,
                      let id = textColumn(select, index: 0),
                      let path = textColumn(select, index: 1) else {
                    throw sqliteError()
                }
                sqlite3_reset(upsert)
                sqlite3_clear_bindings(upsert)
                bind(id, to: 1, in: upsert)
                bind(path, to: 2, in: upsert)
                sqlite3_bind_int64(upsert, 3, sqlite3_column_int64(select, 2))
                bind(textColumn(select, index: 3), to: 4, in: upsert)
                bind(textColumn(select, index: 4), to: 5, in: upsert)
                try stepDone(upsert)
            }

            try execute(
                """
                DELETE FROM hydration_queue
                 WHERE remote_id NOT IN (
                    SELECT id FROM remote_items
                     WHERE is_folder = 0 AND is_root = 0
                       AND availability_policy = 'keep_downloaded'
                 )
                """
            )
            try execute("COMMIT")
            return try hydrationProgress()
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Coalesce catalog changes while downloads are active. Unchanged catalogs
    /// only need the ten-minute recovery pass for abandoned discovery claims.
    public func prepareDirectoryDiscoveryQueueIfNeeded(now: Date = Date()) throws -> Bool {
        if let preparedAt = discoveryPreparedAt, now.timeIntervalSince(preparedAt) < 30 { return false }
        let revision = try changeRevision()
        if let preparedAt = discoveryPreparedAt,
           discoveryPreparedRevision == revision,
           now.timeIntervalSince(preparedAt) < 600 { return false }
        _ = try prepareDirectoryDiscoveryQueue(now: now)
        discoveryPreparedAt = now
        discoveryPreparedRevision = revision
        return true
    }

    public func prepareDirectoryDiscoveryQueue(now: Date = Date()) throws -> DirectoryDiscoveryProgress {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute(
                """
                UPDATE directory_discovery_queue
                   SET status = 'queued'
                 WHERE status = 'discovering'
                   AND last_attempt_at < \(now.addingTimeInterval(-600).timeIntervalSince1970)
                """
            )
            let select = try prepare(
                """
                WITH RECURSIVE required(id, parent_id, relative_path) AS (
                    SELECT parent.id, parent.parent_id, parent.relative_path
                      FROM (SELECT DISTINCT parent_id FROM remote_items INDEXED BY remote_items_pinned_summary
                           WHERE is_folder=0 AND availability_policy='keep_downloaded') file
                     JOIN remote_items parent ON parent.id = file.parent_id
                     WHERE parent.is_root = 0
                    UNION
                    SELECT parent.id, parent.parent_id, parent.relative_path
                      FROM required child
                      JOIN remote_items parent ON parent.id = child.parent_id
                     WHERE parent.is_folder = 1 AND parent.is_root = 0
                )
                SELECT id, parent_id, relative_path FROM required
                """
            )
            defer { sqlite3_finalize(select) }
            let upsert = try prepare(
                """
                INSERT INTO directory_discovery_queue(
                    remote_id, parent_id, relative_path, depth, status,
                    attempt_count, last_attempt_at, completed_at, last_error
                ) VALUES (?, ?, ?, ?, 'queued', 0, NULL, NULL, NULL)
                ON CONFLICT(remote_id) DO UPDATE SET
                    parent_id=excluded.parent_id,
                    relative_path=excluded.relative_path,
                    depth=excluded.depth
                """
            )
            defer { sqlite3_finalize(upsert) }
            while true {
                let step = sqlite3_step(select)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW,
                      let id = textColumn(select, index: 0),
                      let path = textColumn(select, index: 2) else {
                    throw sqliteError()
                }
                sqlite3_reset(upsert)
                sqlite3_clear_bindings(upsert)
                bind(id, to: 1, in: upsert)
                bind(textColumn(select, index: 1), to: 2, in: upsert)
                bind(path, to: 3, in: upsert)
                let depth = path.split(separator: "/", omittingEmptySubsequences: true).count
                sqlite3_bind_int64(upsert, 4, Int64(depth))
                try stepDone(upsert)
            }
            try execute(
                """
                WITH RECURSIVE required(id, parent_id) AS (
                    SELECT parent.id, parent.parent_id
                      FROM remote_items file
                      JOIN remote_items parent ON parent.id = file.parent_id
                     WHERE file.is_folder = 0
                       AND file.availability_policy = 'keep_downloaded'
                       AND parent.is_root = 0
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
            try execute("COMMIT")
            return try directoryDiscoveryProgress()
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func nasManifestState() throws -> NASManifestState? {
        guard let generation = try metadataValue("nas_manifest_generation"),
              let generatedAtText = try metadataValue("nas_manifest_generated_at"),
              let generatedAt = TimeInterval(generatedAtText),
              let countText = try metadataValue("nas_manifest_item_count"),
              let count = Int(countText) else {
            return nil
        }
        return NASManifestState(
            generation: generation,
            generatedAt: Date(timeIntervalSince1970: generatedAt),
            itemCount: count
        )
    }

    /// The namespace stored here owns File Provider identity. NAS path hashes
    /// are lookup hints, never replacements for identities already published
    /// to Finder. A vacated path can be reused without stealing its old ID.
    public func resolvingNASIdentity(_ remote: RemoteDriveItem) throws -> RemoteDriveItem {
        if let existing = try nasIdentityItem(relativePath: remote.relativePath),
           existing.isFolder == remote.isFolder {
            return remote.rebased(id: existing.id, policy: existing.availabilityPolicy)
        }
        if try item(id: remote.id) != nil {
            return remote.rebased(id: "nas-local-" + UUID().uuidString.lowercased())
        }
        return remote
    }

    private func nasIdentityItem(relativePath: String) throws -> RemoteDriveItem? {
        let select = try prepare("""
            SELECT id, parent_id, name, relative_path, is_folder, is_root, size,
                   modified_at, etag, ctag, quickxor, availability_policy
              FROM remote_items WHERE relative_path = ? COLLATE BINARY
            """)
        defer { sqlite3_finalize(select) }
        bind(relativePath, to: 1, in: select)
        let result = sqlite3_step(select)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw sqliteError() }
        let record = try decodeItem(select)
        guard sqlite3_step(select) == SQLITE_DONE else {
            throw MetadataStoreError.sqlite("NAS 路径存在多个本地身份：\(relativePath)")
        }
        return record
    }

    public func kernelCatalogLegacyFacts() throws -> KernelCatalogLegacyFacts {
        try execute("BEGIN")
        do {
            let facts = try readKernelCatalogLegacyFacts()
            try execute("COMMIT"); return facts
        } catch { try? execute("ROLLBACK"); throw error }
    }
    private func readKernelCatalogLegacyFacts() throws -> KernelCatalogLegacyFacts {
            var metadata: [String: Data] = [:]
            let statement = try prepare("SELECT key,value FROM metadata WHERE key GLOB 'namespace-operation:*' OR key GLOB 'content-replacement:*' OR key GLOB 'file-generation-v1:*' OR key GLOB 'file-generation-archive-v1:*' ORDER BY key")
            defer { sqlite3_finalize(statement) }
            var step = sqlite3_step(statement)
            while step == SQLITE_ROW {
                guard let keyBytes = sqlite3_column_text(statement, 0), let valueBytes = sqlite3_column_text(statement, 1) else { throw KernelCatalogError.invalidEvidence }
                let key = String(cString: keyBytes)
                let bytes = Data(bytes: valueBytes, count: Int(sqlite3_column_bytes(statement, 1)))
                if key.hasPrefix("file-generation-") {
                    let record = try JSONDecoder().decode(NASFileGenerationRecord.self, from: bytes)
                    if record.pending != nil || record.projectionPending { metadata[key] = bytes }
                } else { metadata[key] = bytes }
                step = sqlite3_step(statement)
            }
            guard step == SQLITE_DONE else { throw sqliteError() }
            var locks: [KernelCatalogLegacyFacts.Lock] = []
            let query = try prepare("SELECT item_id,owner,owner_pid FROM nas_operation_locks ORDER BY item_id")
            defer { sqlite3_finalize(query) }
            step = sqlite3_step(query)
            while step == SQLITE_ROW {
                guard let id = sqlite3_column_text(query, 0), let owner = sqlite3_column_text(query, 1) else { throw KernelCatalogError.invalidEvidence }
                locks.append(.init(itemID: String(cString: id), owner: String(cString: owner), ownerPID: sqlite3_column_int64(query, 2)))
                step = sqlite3_step(query)
            }
            guard step == SQLITE_DONE else { throw sqliteError() }
        return .init(metadata: metadata, locks: locks)
    }

    /// The caller must first join all pre-fence binaries, recheck remote jobs,
    /// and verify the journal/captures. Exact catalog comparison and ownership
    /// publication are one transaction; historical rows are never erased.
    /// A crash before commit leaves no owner. A crash after commit replays this
    /// same receipt. The kernel fence already excludes all cooperating legacy
    /// writers, even when the owner has not yet been published.
    public func activateQuarantinedKernelCatalog(_ handoff: KernelCatalogHandoff,
                                                 facts: KernelCatalogLegacyFacts,
                                                 permit: SyncWriterPermit) throws {
        try handoff.validate(facts: facts, permit: permit)
        try execute("BEGIN IMMEDIATE")
        do {
            if let owner = try kernelCatalogOwner() {
                guard owner == handoff.owner,
                      let raw = try metadataValue("kernel-catalog-handoff"),
                      try JSONDecoder().decode(KernelCatalogHandoff.self, from: Data(raw.utf8)) == handoff else { throw KernelCatalogError.wrongOwner }
            } else {
                guard try readKernelCatalogLegacyFacts() == facts else { throw KernelCatalogError.conflictingProjection }
                try setMetadata("kernel-catalog-handoff", value: String(decoding: try JSONEncoder().encode(handoff), as: UTF8.self))
                try setMetadata("kernel-catalog-owner", value: String(decoding: try JSONEncoder().encode(handoff.owner), as: UTF8.self))
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func kernelCatalogOwner() throws -> KernelCatalogOwner? {
        guard let raw = try metadataValue("kernel-catalog-owner") else { return nil }
        guard let owner = try? JSONDecoder().decode(KernelCatalogOwner.self, from: Data(raw.utf8)) else {
            throw KernelCatalogError.wrongOwner
        }
        try owner.validate()
        return owner
    }

    /// Cutover only, after all old processes and remote namespace tasks have
    /// been externally drained. A permit fences cooperating code, not Build710.
    /// This does not import existing files, clear queues or grant a baseline.
    public func activateKernelCatalog(_ owner: KernelCatalogOwner, permit: SyncWriterPermit) throws {
        try owner.validate()
        guard permit.state.mode == .kernel else { throw KernelCatalogError.wrongOwner }
        try execute("BEGIN IMMEDIATE")
        do {
            if let existing = try kernelCatalogOwner() {
                guard existing == owner else { throw KernelCatalogError.wrongOwner }
            } else {
                let query = try prepare("SELECT COUNT(*) FROM nas_operation_locks")
                defer { sqlite3_finalize(query) }
                guard sqlite3_step(query) == SQLITE_ROW, sqlite3_column_int64(query, 0) == 0 else { throw KernelCatalogError.wrongOwner }
                let pending = try prepare("SELECT COUNT(*) FROM metadata WHERE key GLOB 'namespace-operation:*'")
                defer { sqlite3_finalize(pending) }
                guard sqlite3_step(pending) == SQLITE_ROW, sqlite3_column_int64(pending, 0) == 0 else { throw KernelCatalogError.wrongOwner }
                try setMetadata("kernel-catalog-owner", value: String(decoding: try JSONEncoder().encode(owner), as: UTF8.self))
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    private func requireLegacyCatalogWriter() throws {
        guard try kernelCatalogOwner() == nil else { throw KernelCatalogError.legacyWriterDisabled }
    }

    public func kernelObject(itemID: String) throws -> KernelCatalogObject? {
        guard let raw = try metadataValue("kernel-object:" + itemID) else { return nil }
        let result = try JSONDecoder().decode(KernelCatalogObject.self, from: Data(raw.utf8))
        try result.validate(); return result
    }
    private func saveKernelObject(_ state: KernelCatalogObject) throws {
        try state.validate()
        try setMetadata("kernel-object:" + state.item.id, value: String(decoding: try JSONEncoder().encode(state), as: UTF8.self))
        try setMetadata("kernel-remote-object:" + state.remoteID, value: state.item.id)
    }
    private func validateKernelObjectParent(_ state: KernelCatalogObject) throws {
        guard try kernelCatalogOwner() == state.owner else { throw KernelCatalogError.wrongOwner }
        if let published = try metadataValue("kernel-remote-object:" + state.remoteID), published != state.item.id { throw KernelCatalogError.conflictingProjection }
        if state.item.isRoot { return }
        guard let parentID = state.item.parentID, let parent = try item(id: parentID), parent.isFolder, !parent.isDeleted,
              let parentState = try kernelObject(itemID: parentID), parentState.owner == state.owner, !parentState.item.isDeleted,
              [parent.relativePath, state.item.name].filter({ !$0.isEmpty }).joined(separator: "/") == state.item.relativePath else { throw KernelCatalogError.parentChanged }
        if !state.item.isDeleted {
            if let occupied = try nasIdentityItem(relativePath: state.item.relativePath), occupied.id != state.item.id { throw KernelCatalogError.conflictingProjection }
            if let occupied = try item(parentID: parentID, name: state.item.name), occupied.id != state.item.id { throw KernelCatalogError.conflictingProjection }
        }
    }
    private func writeKernelItem(_ item: RemoteDriveItem) throws {
        for table in ["remote_items", "remote_items_staging"] {
            let statement = try prepare("""
                INSERT INTO \(table)(id,parent_id,name,relative_path,is_folder,is_root,size,modified_at,etag,ctag,quickxor,availability_policy)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET parent_id=excluded.parent_id,name=excluded.name,
                relative_path=excluded.relative_path,is_folder=excluded.is_folder,is_root=excluded.is_root,size=excluded.size,
                modified_at=excluded.modified_at,etag=excluded.etag,ctag=excluded.ctag,quickxor=excluded.quickxor,availability_policy=excluded.availability_policy
                """)
            defer { sqlite3_finalize(statement) }
            bind(item.id, to: 1, in: statement); bind(item.parentID, to: 2, in: statement)
            bind(item.name, to: 3, in: statement); bind(item.relativePath, to: 4, in: statement)
            sqlite3_bind_int(statement, 5, item.isFolder ? 1 : 0); sqlite3_bind_int(statement, 6, item.isRoot ? 1 : 0)
            sqlite3_bind_int64(statement, 7, item.size)
            if let date = item.modifiedAt { sqlite3_bind_double(statement, 8, date.timeIntervalSince1970) } else { sqlite3_bind_null(statement, 8) }
            bind(item.eTag, to: 9, in: statement); bind(item.cTag, to: 10, in: statement)
            bind(item.quickXorHash, to: 11, in: statement); bind(item.availabilityPolicy.rawValue, to: 12, in: statement)
            try stepDone(statement)
        }
        if let hash = item.contentFingerprint { try storeContentFingerprint(for: item, hash: hash) }
        try recordCreationDate(item); try recordPermissions(item)
    }
    private func kernelSubtreeItems(_ item: RemoteDriveItem) throws -> [RemoteDriveItem] {
        if !item.isFolder { return [item] }
        // '/' and '0' are adjacent in binary order, so this range contains
        // exactly the descendants. The caller has already read the folder.
        let query = try prepare("""
            SELECT id, parent_id, name, relative_path, is_folder, is_root, size,
                   modified_at, etag, ctag, quickxor, availability_policy
              FROM remote_items
             WHERE relative_path COLLATE BINARY >= ? AND relative_path COLLATE BINARY < ?
             ORDER BY relative_path COLLATE BINARY
            """)
        defer { sqlite3_finalize(query) }
        bind(item.relativePath + "/", to: 1, in: query)
        bind(item.relativePath + "0", to: 2, in: query)
        var rows = [item]
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return rows }
            guard step == SQLITE_ROW else { throw sqliteError() }
            rows.append(try decodeItem(query))
        }
    }
    public func deletionProjectionRows(nativeID: String) throws -> [RemoteDriveItem] {
        guard let root = try item(id: nativeID), root.isFolder, !root.isRoot else { throw KernelCatalogError.invalidEvidence }
        return try kernelSubtreeItems(root)
    }

    public func kernelDeletionClosure(itemID: String, owner: KernelCatalogOwner) throws -> Set<String> {
        guard try kernelCatalogOwner() == owner, let item = try item(id: itemID), !item.isRoot else { throw KernelCatalogError.wrongOwner }
        let rows = try kernelSubtreeItems(item)
        for row in rows {
            guard let state = try kernelObject(itemID: row.id), state.owner == owner, !state.item.isDeleted,
                  state.item.eTag == row.eTag, state.item.relativePath == row.relativePath else { throw KernelCatalogError.conflictingProjection }
        }
        return Set(rows.map(\.id))
    }

    /// Read the live subtree in parent-first order. An installed catalog row
    /// and a matching ledger revision allow the caller to skip baseline work.
    public func kernelDeletionBaselineCandidates(itemID: String, revisions: [String: String]) throws -> [String] {
        guard let item = try item(id: itemID), item.isFolder, !item.isRoot, !item.isDeleted else {
            throw KernelCatalogError.conflictingProjection
        }
        let query = try prepare("""
            SELECT r.id, r.etag, m.key FROM remote_items r
            LEFT JOIN metadata m ON m.key = 'kernel-object:' || r.id
            WHERE r.relative_path COLLATE BINARY >= ? AND r.relative_path COLLATE BINARY < ?
            ORDER BY r.relative_path COLLATE BINARY
            """)
        defer { sqlite3_finalize(query) }
        bind(item.relativePath + "/", to: 1, in: query)
        bind(item.relativePath + "0", to: 2, in: query)
        var missing: [String] = []
        while true {
            let result = sqlite3_step(query)
            if result == SQLITE_DONE { return missing }
            guard result == SQLITE_ROW, let id = textColumn(query, index: 0) else { throw sqliteError() }
            let revision = textColumn(query, index: 1)
            let installed = textColumn(query, index: 2) != nil
            if !installed || revision == nil || revisions[id] != revision {
                missing.append(id)
            }
        }
    }
    /// Exact original row CAS plus a verified import. This changes version
    /// metadata, not native identity, filesystem contents or old queue state.
    public func installKernelBaseline(_ state: KernelCatalogObject, expected: RemoteDriveItem, permit: SyncWriterPermit) throws -> RemoteDriveItem {
        try installKernelBaselines([(state, expected)], permit: permit)[0]
    }

    public func installKernelBaselines(_ baselines: [(state: KernelCatalogObject, expected: RemoteDriveItem)],
                                       permit: SyncWriterPermit) throws -> [RemoteDriveItem] {
        guard (1...64).contains(baselines.count),
              Set(baselines.map { $0.state.item.id }).count == baselines.count else { throw KernelCatalogError.invalidEvidence }
        try execute("BEGIN IMMEDIATE")
        do {
            var items: [RemoteDriveItem] = []
            var changes: [RemoteDriveItem] = []
            for (state, expected) in baselines {
                let (item, changed) = try installKernelBaselineInTransaction(state, expected: expected, permit: permit)
                items.append(item)
                if changed { changes.append(item) }
            }
            if !changes.isEmpty { try appendRemoteChanges(changes) }
            try execute("COMMIT")
            return items
        } catch { try? execute("ROLLBACK"); throw error }
    }

    private func installKernelBaselineInTransaction(_ state: KernelCatalogObject, expected: RemoteDriveItem,
                                                    permit: SyncWriterPermit) throws -> (RemoteDriveItem, Bool) {
        guard permit.state.mode == .kernel, state.sequence == 0, !state.item.isDeleted,
              state.item.id == expected.id, state.item.parentID == expected.parentID,
              state.item.name == expected.name, state.item.relativePath == expected.relativePath,
              state.item.isFolder == expected.isFolder, state.item.isRoot == expected.isRoot else { throw KernelCatalogError.invalidEvidence }
        try state.validate()
        try validateKernelObjectParent(state)
        if let old = try kernelObject(itemID: state.item.id) {
            guard old.sameReceipt(as: state), let current = try item(id: state.item.id) else { throw KernelCatalogError.conflictingProjection }
            return (current, false)
        }
        guard try item(id: expected.id) == expected else { throw KernelCatalogError.conflictingProjection }
        let effective = state.item.applying(policy: expected.availabilityPolicy)
            .replacingAuxiliaryMetadata(createdAt: expected.createdAt, permissions: expected.permissions)
        try writeKernelItem(effective); try saveKernelObject(state.replacing(item: effective))
        if !state.isCloudNamespaceBaseline, let md5 = effective.contentFingerprint {
            _ = try requireNativeContentConfirmation(.init(scopeID: state.owner.scopeID, sourceGeneration: state.generation,
                md5: md5, remote: effective, contentsDeferred: true), itemID: effective.id)
        }
        return (effective, true)
    }

    public func applyKernelObject(_ state: KernelCatalogObject, expectedRevision: String?, deletedIDs: Set<String> = [],
                                  deletionBaselines: [(state: KernelCatalogObject, expected: RemoteDriveItem)] = [],
                                  permit: SyncWriterPermit, rebuildHidden: RebuildCatalogContext? = nil) throws -> RemoteDriveItem {
        guard permit.state.mode == .kernel, state.sequence > 0, !state.item.isRoot else { throw KernelCatalogError.invalidEvidence }
        try state.validate(); try execute("BEGIN IMMEDIATE")
        do {
            guard try kernelCatalogOwner() == state.owner else { throw KernelCatalogError.wrongOwner }
            if !deletionBaselines.isEmpty {
                // Verified pre-delete heads and their tombstones become visible together.
                // A failed subtree check rolls back every baseline installation.
                guard state.item.isDeleted, rebuildHidden == nil,
                      deletionBaselines.count == deletedIDs.count,
                      Set(deletionBaselines.map { $0.expected.id }) == deletedIDs,
                      let root = deletionBaselines.first, root.expected.id == state.item.id,
                      root.state.remoteID == state.remoteID, root.state.item.eTag == expectedRevision else {
                    throw KernelCatalogError.invalidEvidence
                }
                if let applied = try kernelObject(itemID: state.item.id), applied.item.isDeleted {
                    guard applied.sameReceipt(as: state), try item(id: state.item.id) == nil else {
                        throw KernelCatalogError.conflictingProjection
                    }
                    for baseline in deletionBaselines {
                        guard baseline.state.owner == state.owner, baseline.state.item.id == baseline.expected.id,
                              let child = try kernelObject(itemID: baseline.expected.id), child.owner == state.owner,
                              child.remoteID == baseline.state.remoteID, child.item.isDeleted,
                              child.sequence == state.sequence, child.operationID == state.operationID,
                              child.item.eTag == state.item.eTag, child.item.relativePath == baseline.expected.relativePath,
                              try item(id: baseline.expected.id) == nil else { throw KernelCatalogError.conflictingProjection }
                    }
                    try execute("COMMIT")
                    return applied.item
                }
                let pending = try prepare("""
                    SELECT 1 FROM pending_uploads
                     WHERE status != 'cancelled' AND (relative_path = ? COLLATE BINARY
                        OR (relative_path COLLATE BINARY >= ? AND relative_path COLLATE BINARY < ?)
                        OR parent_id = ?
                        OR parent_id IN (SELECT id FROM remote_items WHERE relative_path COLLATE BINARY >= ? AND relative_path COLLATE BINARY < ?))
                     LIMIT 1
                    """)
                defer { sqlite3_finalize(pending) }
                let path = state.item.relativePath
                for (offset, value) in [path, path + "/", path + "0", state.item.id, path + "/", path + "0"].enumerated() {
                    bind(value, to: Int32(offset + 1), in: pending)
                }
                let result = sqlite3_step(pending)
                if result == SQLITE_ROW { throw KernelCatalogError.conflictingProjection }
                guard result == SQLITE_DONE else { throw sqliteError() }
                for baseline in deletionBaselines {
                    guard baseline.state.owner == state.owner,
                          baseline.state.item.size == baseline.expected.size,
                          baseline.expected.id == state.item.id || baseline.expected.relativePath.hasPrefix(state.item.relativePath + "/") else {
                        throw KernelCatalogError.conflictingProjection
                    }
                    _ = try installKernelBaselineInTransaction(baseline.state, expected: baseline.expected, permit: permit)
                }
            }
            let previous = try item(id: state.item.id), old = try kernelObject(itemID: state.item.id)
            if let old {
                guard old.owner == state.owner, old.remoteID == state.remoteID else { throw KernelCatalogError.wrongOwner }
                if old.sequence >= state.sequence {
                    guard old.sequence > state.sequence || old.sameReceipt(as: state) else { throw KernelCatalogError.conflictingProjection }
                    try execute("COMMIT"); return previous ?? old.item
                }
                guard !old.item.isDeleted, old.item.eTag == expectedRevision, previous?.eTag == expectedRevision,
                      previous?.relativePath == old.item.relativePath, previous?.isFolder == state.item.isFolder else { throw KernelCatalogError.conflictingProjection }
            } else { guard expectedRevision == nil, previous == nil, !state.item.isDeleted else { throw KernelCatalogError.conflictingProjection } }
            try validateKernelObjectParent(state)
            if let rebuildHidden {
                guard try rebuildCatalogContext() == rebuildHidden, expectedRevision == nil,
                      previous == nil, !state.item.isDeleted else { throw KernelCatalogError.conflictingProjection }
                let hidden = try prepare("INSERT INTO rebuild_imports(item_id,epoch,path,claimed) VALUES(?,?,?,0)")
                defer { sqlite3_finalize(hidden) }
                bind(state.item.id, to: 1, in: hidden); bind(rebuildHidden.epoch, to: 2, in: hidden)
                bind(state.item.relativePath, to: 3, in: hidden); try stepDone(hidden)
            }
            let effective = state.item.applying(policy: previous?.availabilityPolicy ?? state.item.availabilityPolicy)
                .replacingAuxiliaryMetadata(createdAt: previous?.createdAt ?? state.item.createdAt, permissions: previous?.permissions ?? state.item.permissions)
            if effective.isDeleted {
                guard let previous, previous.relativePath == effective.relativePath else { throw KernelCatalogError.conflictingProjection }
                let subtree = try kernelSubtreeItems(previous)
                guard Set(subtree.map(\.id)) == deletedIDs else { throw KernelCatalogError.conflictingProjection }
                var removed: [RemoteDriveItem] = []
                for row in subtree {
                    guard let identity = try kernelObject(itemID: row.id), identity.owner == state.owner, !identity.item.isDeleted else { throw KernelCatalogError.conflictingProjection }
                    let tombstone = RemoteDriveItem(id: row.id, parentID: row.parentID, name: row.name, relativePath: row.relativePath,
                        isFolder: row.isFolder, isRoot: false, isDeleted: true, size: row.size, modifiedAt: row.modifiedAt,
                        eTag: effective.eTag, cTag: row.isFolder ? effective.eTag : identity.sha256, quickXorHash: row.quickXorHash, availabilityPolicy: row.availabilityPolicy,
                        contentFingerprint: row.contentFingerprint, createdAt: row.createdAt, permissions: row.permissions)
                    try saveKernelObject(.init(owner: state.owner, sequence: state.sequence, operationID: state.operationID,
                        generation: row.id == state.item.id ? state.generation : identity.generation, remoteID: identity.remoteID,
                        sha256: identity.sha256, item: tombstone, digestVersion: identity.digestVersion))
                    for table in ["remote_items", "remote_items_staging"] {
                        let statement = try prepare("DELETE FROM \(table) WHERE id=?"); defer { sqlite3_finalize(statement) }
                        bind(row.id, to: 1, in: statement); try stepDone(statement)
                    }
                    removed.append(tombstone)
                }
                try appendRemoteChanges(removed)
            } else {
                if let previous, previous.isFolder, previous.relativePath != effective.relativePath {
                    guard !effective.relativePath.hasPrefix(previous.relativePath + "/") else { throw KernelCatalogError.parentChanged }
                    let subtree = try kernelSubtreeItems(previous)
                    for row in subtree where row.id != previous.id {
                        let path = effective.relativePath + row.relativePath.dropFirst(previous.relativePath.count)
                        if let occupied = try nasIdentityItem(relativePath: path), occupied.id != row.id { throw KernelCatalogError.conflictingProjection }
                        let moved = RemoteDriveItem(id: row.id, parentID: row.parentID, name: row.name, relativePath: path,
                            isFolder: row.isFolder, isRoot: false, isDeleted: false, size: row.size, modifiedAt: row.modifiedAt,
                            eTag: row.eTag, cTag: row.cTag, quickXorHash: row.quickXorHash, availabilityPolicy: row.availabilityPolicy,
                            contentFingerprint: row.contentFingerprint, createdAt: row.createdAt, permissions: row.permissions)
                        try writeKernelItem(moved)
                        if let identity = try kernelObject(itemID: row.id) {
                            guard identity.owner == state.owner else { throw KernelCatalogError.wrongOwner }
                            try saveKernelObject(identity.replacing(item: moved))
                            let key = NativeContentConfirmation.storageKey(scopeID: state.owner.scopeID, itemID: row.id)
                            if let raw = try metadataValue(key), let fact = try? JSONDecoder().decode(NativeContentConfirmation.self, from: Data(raw.utf8)), fact.matches(row) {
                                let relocated = NativeContentConfirmation(scopeID: fact.scopeID, sourceGeneration: fact.sourceGeneration,
                                    md5: fact.md5, remote: moved, contentsDeferred: fact.contentsDeferred)
                                try setMetadata(key, value: String(decoding: try JSONEncoder().encode(relocated), as: UTF8.self))
                            }
                        }
                    }
                }
                try writeKernelItem(effective); try applyUserAvailabilityOverrides(to: effective.id)
                guard let current = try item(id: effective.id) else { throw KernelCatalogError.invalidEvidence }
                try saveKernelObject(state.replacing(item: current))
                if let md5 = current.contentFingerprint {
                    _ = try requireNativeContentConfirmation(.init(scopeID: state.owner.scopeID, sourceGeneration: state.generation,
                        md5: md5, remote: current, contentsDeferred: true), itemID: current.id)
                }
                var changes = [current]
                if let previous, previous.parentID != current.parentID, let parentID = previous.parentID, let parent = try item(id: parentID) { changes.append(parent) }
                try appendRemoteChanges(changes)
            }
            try setMetadata("item_count", value: String(try itemCount(table: "remote_items")))
            try execute("COMMIT"); return try item(id: effective.id) ?? effective
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func recordKernelObjectResponse(_ state: KernelCatalogObject, permit: SyncWriterPermit) throws {
        guard permit.state.mode == .kernel, !state.item.isDeleted, !state.item.isFolder else { throw KernelCatalogError.invalidEvidence }
        try execute("BEGIN IMMEDIATE")
        do {
            guard try kernelCatalogOwner() == state.owner, let current = try kernelObject(itemID: state.item.id), current.sameReceipt(as: state),
                  let item = try item(id: state.item.id), item.eTag == state.item.eTag, item.contentFingerprint == state.item.contentFingerprint else { throw KernelCatalogError.conflictingProjection }
            let key = NativeContentConfirmation.storageKey(scopeID: state.owner.scopeID, itemID: item.id)
            let raw = try metadataValue(key)
            if raw == nil, state.isCloudNamespaceBaseline || state.digestVersion == 2 {
                try execute("COMMIT"); return
            }
            guard let md5 = item.contentFingerprint else { throw KernelCatalogError.conflictingProjection }
            let next = NativeContentConfirmation(scopeID: state.owner.scopeID, sourceGeneration: state.generation, md5: md5, remote: item, contentsDeferred: false)
            guard let raw, let old = try? JSONDecoder().decode(NativeContentConfirmation.self, from: Data(raw.utf8)),
                  old.sameGeneration(as: next) else { throw KernelCatalogError.invalidEvidence }
            if old != next { try setMetadata(key, value: String(decoding: try JSONEncoder().encode(next), as: UTF8.self)); try appendRemoteChanges([item]) }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func kernelCatalogProjection(itemID: String) throws -> KernelCatalogProjection? {
        guard let raw = try metadataValue("kernel-projection:" + itemID) else { return nil }
        guard let result = try? JSONDecoder().decode(KernelCatalogProjection.self, from: Data(raw.utf8)) else {
            throw KernelCatalogError.invalidEvidence
        }
        return result
    }

    private func validateKernelProjection(_ projection: KernelCatalogProjection, item: RemoteDriveItem) throws {
        try projection.validate(item: item)
        guard try kernelCatalogOwner() == projection.owner else { throw KernelCatalogError.wrongOwner }
        guard let parent = try self.item(id: projection.parentID), parent.isFolder, !parent.isDeleted,
              [parent.isRoot ? "" : parent.relativePath, item.name].filter({ !$0.isEmpty }).joined(separator: "/") == item.relativePath else {
            throw KernelCatalogError.parentChanged
        }
        if let occupied = try nasIdentityItem(relativePath: item.relativePath), occupied.id != item.id {
            throw KernelCatalogError.conflictingProjection
        }
        if let occupied = try self.item(parentID: projection.parentID, name: item.name), occupied.id != item.id {
            throw KernelCatalogError.conflictingProjection
        }
        if let publishedID = try metadataValue("kernel-remote-object:" + projection.remoteID), publishedID != item.id {
            throw KernelCatalogError.conflictingProjection
        }
        if let previous = try kernelCatalogProjection(itemID: item.id) {
            guard previous.owner == projection.owner, previous.remoteID == projection.remoteID,
                  previous.sequence <= projection.sequence,
                  previous.sequence != projection.sequence || previous == projection else { throw KernelCatalogError.conflictingProjection }
        } else if try self.item(id: item.id) != nil {
            // Neither an equal path nor an existing catalog ID is an imported
            // service baseline. Migration must establish that proof separately.
            throw KernelCatalogError.conflictingProjection
        }
    }

    /// Catalog row, durable delivery receipt and deferred native confirmation
    /// commit together. A crash before kernel outbox ack safely replays this.
    public func applyKernelCreation(_ item: RemoteDriveItem, projection: KernelCatalogProjection,
                                    permit: SyncWriterPermit) throws -> RemoteDriveItem {
        guard permit.state.mode == .kernel else { throw KernelCatalogError.wrongOwner }
        try projection.validate(item: item)
        guard try kernelCatalogOwner() == projection.owner else { throw KernelCatalogError.wrongOwner }
        if let old = try kernelCatalogProjection(itemID: item.id), old.owner == projection.owner, old.sequence > projection.sequence {
            guard let current = try self.item(id: item.id) else { throw KernelCatalogError.conflictingProjection }
            return current // A late outbox delivery cannot regress a newer projection.
        }
        let fact = projection.md5.map { NativeContentConfirmation(scopeID: projection.owner.scopeID,
            sourceGeneration: projection.generation, md5: $0, remote: item, contentsDeferred: true) }
        try applyRemoteCreationOwned(item, nativeConfirmation: fact, kernelProjection: projection)
        guard let effective = try self.item(id: item.id) else { throw KernelCatalogError.invalidEvidence }
        return effective
    }

    public func applyNASCreation(_ remote: RemoteDriveItem, completingTransferID: String? = nil,
                                 creationRequestID: String? = nil,
                                 pendingUploadID: String? = nil,
                                 nativeConfirmation: NativeContentConfirmation? = nil) throws -> RemoteDriveItem {
        let resolved = try resolvingNASIdentity(remote)
        try applyRemoteCreation(resolved, completingTransferID: completingTransferID,
                                creationRequestID: creationRequestID,
                                pendingUploadID: pendingUploadID, nativeConfirmation: nativeConfirmation)
        return try item(id: resolved.id) ?? resolved
    }

    /// Only for a verified service-created file and the exact native request.
    /// The caller must still validate bytes, remote identity and native domain.
    public func applyNASServiceNativeCreation(_ remote:RemoteDriveItem,requestID:String,
                                              nativeConfirmation:NativeContentConfirmation) throws -> RemoteDriveItem {
        let resolved=try resolvingNASIdentity(remote)
        try applyRemoteCreation(resolved,creationRequestID:requestID,nativeConfirmation:nativeConfirmation,
                                requireFreshNativeIdentity:true)
        guard let effective=try item(id:resolved.id) else {throw MetadataStoreError.sqlite("无法读取系统创建项目")}
        return effective
    }

    // MARK: Pending uploads

    public func createPendingUpload(
        id: String,
        parentID: String,
        name: String,
        relativePath: String,
        size: Int64,
        intent: String? = nil,
        now: Date = Date()
    ) throws {
        let statement = try prepare("""
            INSERT OR REPLACE INTO pending_uploads(
                id, parent_id, name, relative_path, size, transferred_bytes,
                status, intent, error_message, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, 0, 'active', ?, NULL, ?, ?)
            """)
        defer { sqlite3_finalize(statement) }
        bind(id, to: 1, in: statement)
        bind(parentID, to: 2, in: statement)
        bind(name, to: 3, in: statement)
        bind(relativePath, to: 4, in: statement)
        sqlite3_bind_int64(statement, 5, max(size, 0))
        bind(intent, to: 6, in: statement)
        sqlite3_bind_double(statement, 7, now.timeIntervalSince1970)
        sqlite3_bind_double(statement, 8, now.timeIntervalSince1970)
        try stepDone(statement)
    }

    public func updatePendingUpload(
        id: String,
        transferredBytes: Int64,
        totalBytes: Int64? = nil,
        now: Date = Date()
    ) throws {
        let statement = try prepare("""
            UPDATE pending_uploads
               SET transferred_bytes = max(transferred_bytes, ?),
                   size = CASE WHEN ? IS NULL THEN size ELSE max(size, ?) END,
                   updated_at = ?
             WHERE id = ? AND status = 'active'
            """)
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

    public func failPendingUpload(id: String, error: String, now: Date = Date()) throws {
        let statement = try prepare("""
            UPDATE pending_uploads
               SET status = 'failed', error_message = ?, updated_at = ?
             WHERE id = ? AND status = 'active'
            """)
        defer { sqlite3_finalize(statement) }
        bind(String(error.prefix(500)), to: 1, in: statement)
        sqlite3_bind_double(statement, 2, now.timeIntervalSince1970)
        bind(id, to: 3, in: statement)
        try stepDone(statement)
    }

    public func cancelPendingUpload(id: String, now: Date = Date()) throws {
        let statement = try prepare("""
            UPDATE pending_uploads
               SET status = 'cancelled', updated_at = ?
             WHERE id = ? AND status = 'active'
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
        bind(id, to: 2, in: statement)
        try stepDone(statement)
    }

    public func pendingUpload(id: String) throws -> PendingUpload? {
        let statement = try prepare("""
            SELECT id, parent_id, name, relative_path, size, transferred_bytes,
                   status, intent, error_message, created_at, updated_at
              FROM pending_uploads WHERE id = ?
            """)
        defer { sqlite3_finalize(statement) }
        bind(id, to: 1, in: statement)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return decodePendingUpload(statement)
    }

    public func pendingUploads(parentID: String? = nil, limit: Int = 256) throws -> [PendingUpload] {
        guard limit > 0 else { return [] }
        let statement = try prepare("""
            SELECT id, parent_id, name, relative_path, size, transferred_bytes,
                   status, intent, error_message, created_at, updated_at
              FROM pending_uploads
             WHERE (? IS NULL OR parent_id = ?)
             ORDER BY updated_at DESC, id LIMIT ?
            """)
        defer { sqlite3_finalize(statement) }
        bind(parentID, to: 1, in: statement)
        bind(parentID, to: 2, in: statement)
        sqlite3_bind_int64(statement, 3, Int64(limit))
        var result: [PendingUpload] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let upload = decodePendingUpload(statement) { result.append(upload) }
        }
        return result
    }

    @discardableResult
    public func prunePendingUploads(
        olderThan cutoff: Date = Date().addingTimeInterval(-7 * 24 * 60 * 60)
    ) throws -> Int {
        let statement = try prepare("""
            DELETE FROM pending_uploads
             WHERE status != 'active' AND updated_at < ?
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, cutoff.timeIntervalSince1970)
        try stepDone(statement)
        return Int(sqlite3_changes(connection))
    }

    /// A createItem task cannot survive a process exit. Mark abandoned active
    /// rows as failures instead of leaving them "uploading" forever.
    @discardableResult
    public func reconcileStalePendingUploads(
        olderThan cutoff: Date = Date().addingTimeInterval(-24 * 60 * 60),
        now: Date = Date()
    ) throws -> Int {
        let statement = try prepare("""
            UPDATE pending_uploads
               SET status = 'failed',
                   error_message = '上传进程已中断，可重新尝试',
                   updated_at = ?
             WHERE status = 'active' AND updated_at < ?
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, cutoff.timeIntervalSince1970)
        try stepDone(statement)
        return Int(sqlite3_changes(connection))
    }

    private func decodePendingUpload(_ statement: OpaquePointer) -> PendingUpload? {
        guard let id = textColumn(statement, index: 0),
              let parentID = textColumn(statement, index: 1),
              let name = textColumn(statement, index: 2),
              let relativePath = textColumn(statement, index: 3),
              let statusValue = textColumn(statement, index: 6) else { return nil }
        return PendingUpload(
            id: id,
            parentID: parentID,
            name: name,
            relativePath: relativePath,
            size: sqlite3_column_int64(statement, 4),
            transferredBytes: sqlite3_column_int64(statement, 5),
            status: PendingUploadStatus(rawValue: statusValue) ?? .failed,
            intent: textColumn(statement, index: 7),
            errorMessage: textColumn(statement, index: 8),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 9)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 10))
        )
    }

    private func recordCreationDate(_ item: RemoteDriveItem) throws {
        try recordCreationDate(id: item.id, createdAt: item.createdAt)
    }

    private func recordCreationDate(id: String, createdAt: Date?) throws {
        guard let createdAt else { return }
        let statement = try prepare("""
            INSERT INTO remote_item_created_at(remote_id, created_at)
            VALUES (?, ?)
            ON CONFLICT(remote_id) DO UPDATE SET created_at = excluded.created_at
            """)
        defer { sqlite3_finalize(statement) }
        bind(id, to: 1, in: statement)
        sqlite3_bind_double(statement, 2, createdAt.timeIntervalSince1970)
        try stepDone(statement)
    }

    /// Batch lookup for one Finder page. Kept separate from remote_items so a
    /// full snapshot replacement does not have to rewrite every item row.
    public func creationDates(itemIDs: [String]) throws -> [String: Date] {
        guard !itemIDs.isEmpty else { return [:] }
        let unique = Array(Set(itemIDs))
        var result: [String: Date] = [:]
        var start = 0
        while start < unique.count {
            let end = min(start + 500, unique.count)
            let chunk = Array(unique[start..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let statement = try prepare("""
                SELECT remote_id, created_at FROM remote_item_created_at
                 WHERE remote_id IN (\(placeholders))
                """)
            defer { sqlite3_finalize(statement) }
            for (index, id) in chunk.enumerated() {
                bind(id, to: Int32(index + 1), in: statement)
            }
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let id = textColumn(statement, index: 0) else { continue }
                result[id] = Date(timeIntervalSince1970: sqlite3_column_double(statement, 1))
            }
            start = end
        }
        return result
    }

    private func recordPermissions(_ item: RemoteDriveItem) throws {
        try recordPermissions(id: item.id, permissions: item.permissions)
    }

    private func recordPermissions(id: String, permissions: NASItemPermissions?) throws {
        guard let permissions else { return }
        let statement = try prepare("""
            INSERT INTO remote_item_permissions(
                remote_id, can_read, can_write, can_delete, can_append, can_execute
            ) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(remote_id) DO UPDATE SET
                can_read=excluded.can_read, can_write=excluded.can_write,
                can_delete=excluded.can_delete, can_append=excluded.can_append,
                can_execute=excluded.can_execute
            """)
        defer { sqlite3_finalize(statement) }
        bind(id, to: 1, in: statement)
        sqlite3_bind_int(statement, 2, permissions.canRead ? 1 : 0)
        sqlite3_bind_int(statement, 3, permissions.canWrite ? 1 : 0)
        sqlite3_bind_int(statement, 4, permissions.canDelete ? 1 : 0)
        sqlite3_bind_int(statement, 5, permissions.canAppend ? 1 : 0)
        sqlite3_bind_int(statement, 6, permissions.canExecute ? 1 : 0)
        try stepDone(statement)
    }

    /// Batch lookup for one Finder page. Missing rows mean the NAS did not
    /// report ACLs; callers must keep the historical permissive defaults.
    public func itemPermissions(itemIDs: [String]) throws -> [String: NASItemPermissions] {
        guard !itemIDs.isEmpty else { return [:] }
        let unique = Array(Set(itemIDs))
        var result: [String: NASItemPermissions] = [:]
        var start = 0
        while start < unique.count {
            let end = min(start + 500, unique.count)
            let chunk = Array(unique[start..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let statement = try prepare("""
                SELECT remote_id, can_read, can_write, can_delete, can_append, can_execute
                  FROM remote_item_permissions WHERE remote_id IN (\(placeholders))
                """)
            defer { sqlite3_finalize(statement) }
            for (index, id) in chunk.enumerated() {
                bind(id, to: Int32(index + 1), in: statement)
            }
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let id = textColumn(statement, index: 0) else { continue }
                result[id] = NASItemPermissions(
                    canRead: sqlite3_column_int(statement, 1) != 0,
                    canWrite: sqlite3_column_int(statement, 2) != 0,
                    canDelete: sqlite3_column_int(statement, 3) != 0,
                    canAppend: sqlite3_column_int(statement, 4) != 0,
                    canExecute: sqlite3_column_int(statement, 5) != 0)
            }
            start = end
        }
        return result
    }

    /// Reject an inapplicable advertised publication before downloading its
    /// potentially large payload. Importers still repeat the authoritative
    /// age/pending-write checks after opening that payload.
    public func validateNASPublicationBeforeDownload(generatedAt: TimeInterval) throws {
        try validateNASSnapshotAge(generatedAt)
    }

    private func validateNASSnapshotAge(_ generatedAt: TimeInterval) throws {
        guard try pendingMutationPaths().isEmpty else {
            throw MetadataStoreError.sqlite("有文件操作正在等待恢复，暂缓全量索引替换")
        }
        if let changedAt = try metadataValue("nas_local_namespace_changed_at").flatMap(TimeInterval.init),
           generatedAt < changedAt {
            throw MetadataStoreError.sqlite("NAS 索引早于本机最近一次目录变更，等待新索引")
        }
    }

    /// Explicit recovery for a previously published identity lost by an old
    /// manifest importer. Caller must verify the published ID in File Provider
    /// and preserve pending local contents first. This never touches NAS data.
    public func restorePublishedNASIdentity(
        relativePath: String, expectedCurrentID: String, publishedID: String
    ) throws {
        try requireLegacyCatalogWriter()
        guard !relativePath.isEmpty, !publishedID.isEmpty,
              publishedID != "nas-root", publishedID != expectedCurrentID else {
            throw MetadataStoreError.sqlite("身份恢复参数无效")
        }
        try execute("BEGIN IMMEDIATE")
        do {
            try requireLegacyCatalogWriter()
            guard let current = try nasIdentityItem(relativePath: relativePath),
                  current.id == expectedCurrentID, !current.isRoot,
                  try item(id: publishedID) == nil else {
                throw MetadataStoreError.sqlite("身份恢复前置状态已变化，停止操作")
            }
            // Stored operations bind to IDs as well as paths. Remapping the
            // catalog must not silently orphan an in-flight or held request.
            // Include blocked records: pendingNamespaceOperations filters them
            // out, but they still carry unresolved user intent and evidence.
            let recoveringIDs = Set([expectedCurrentID, publishedID])
            let lock = try prepare("SELECT COUNT(*) FROM nas_operation_locks WHERE item_id IN (?,?)")
            bind(expectedCurrentID, to: 1, in: lock); bind(publishedID, to: 2, in: lock)
            let lockStep = sqlite3_step(lock)
            let locked = lockStep == SQLITE_ROW && sqlite3_column_int64(lock, 0) > 0
            sqlite3_finalize(lock)
            guard lockStep == SQLITE_ROW else { throw sqliteError() }
            guard !locked else { throw MetadataStoreError.operationBusy }
            let pending = try prepare("SELECT value FROM metadata WHERE key GLOB 'namespace-operation:*'")
            defer { sqlite3_finalize(pending) }
            while true {
                let step = sqlite3_step(pending)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, let raw = textColumn(pending, index: 0) else { throw sqliteError() }
                let operation = try JSONDecoder().decode(NASNamespaceOperation.self, from: Data(raw.utf8))
                let references = [operation.original.id, operation.original.parentID, operation.current.id,
                    operation.current.parentID, operation.desiredParentID, operation.stepParentID].compactMap { $0 }
                guard recoveringIDs.isDisjoint(with: references) else { throw MetadataStoreError.operationBusy }
            }
            guard try pendingContentReplacements().allSatisfy({ !recoveringIDs.contains($0.itemID) }) else {
                throw MetadataStoreError.operationBusy
            }
            func remap(_ table: String, column: String, discardCollision: Bool = false) throws {
                let update = try prepare("UPDATE OR IGNORE \(table) SET \(column) = ? WHERE \(column) = ?")
                defer { sqlite3_finalize(update) }
                bind(publishedID, to: 1, in: update)
                bind(expectedCurrentID, to: 2, in: update)
                try stepDone(update)
                if discardCollision {
                    let cleanup = try prepare("DELETE FROM \(table) WHERE \(column) = ?")
                    defer { sqlite3_finalize(cleanup) }
                    bind(expectedCurrentID, to: 1, in: cleanup)
                    try stepDone(cleanup)
                }
            }
            for table in ["remote_items", "remote_items_staging"] {
                try remap(table, column: "id")
                try remap(table, column: "parent_id")
            }
            for table in ["hydration_queue", "directory_discovery_queue", "availability_overrides",
                          "pending_keep_downloaded_actions", "pending_release_space_actions",
                          "local_materialized_items", "remote_item_created_at",
                          "remote_item_permissions"] {
                try remap(table, column: "remote_id", discardCollision: true)
            }
            try remap("directory_discovery_queue", column: "parent_id")
            try remap("directory_refresh_state", column: "parent_id", discardCollision: true)
            let removed = RemoteDriveItem(id: current.id, parentID: current.parentID, name: current.name,
                relativePath: current.relativePath, isFolder: current.isFolder, isRoot: false,
                isDeleted: true, size: current.size, modifiedAt: current.modifiedAt,
                eTag: current.eTag, cTag: current.cTag, quickXorHash: current.quickXorHash,
                availabilityPolicy: current.availabilityPolicy)
            try appendRemoteChanges([removed, current.rebased(id: publishedID)])
            let descendants = try children(parentID: publishedID, offset: 0, limit: Int.max)
            if !descendants.isEmpty { try appendRemoteChanges(descendants) }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Imports a NAS-built metadata manifest in one local transaction. The
    /// manifest contains names, hierarchy, sizes and mtimes only; file content
    /// is never read. Availability choices stay local and are re-applied after
    /// replacing the authoritative namespace snapshot.
    public func importNASManifest(at manifestURL: URL, expectedGeneration: String? = nil) throws -> NASManifestImportResult {
        try requireLegacyCatalogWriter()
        let attach = try prepare("ATTACH DATABASE ? AS nas_manifest")
        bind(manifestURL.path, to: 1, in: attach)
        do {
            try stepDone(attach)
            sqlite3_finalize(attach)
        } catch {
            sqlite3_finalize(attach)
            throw error
        }
        var attached = true
        defer {
            if attached { try? execute("DETACH DATABASE nas_manifest") }
        }

        do {
            let quickCheck = try prepare("PRAGMA nas_manifest.quick_check")
            defer { sqlite3_finalize(quickCheck) }
            guard sqlite3_step(quickCheck) == SQLITE_ROW,
                  textColumn(quickCheck, index: 0) == "ok" else {
                throw MetadataStoreError.sqlite("NAS 索引完整性检查失败")
            }
        }

        func manifestMetadata(_ key: String) throws -> String {
            let statement = try prepare("SELECT value FROM nas_manifest.metadata WHERE key = ?")
            defer { sqlite3_finalize(statement) }
            bind(key, to: 1, in: statement)
            guard sqlite3_step(statement) == SQLITE_ROW,
                  let value = textColumn(statement, index: 0) else {
                throw MetadataStoreError.sqlite("NAS 索引缺少字段：\(key)")
            }
            return value
        }

        guard try manifestMetadata("schema_version") == "1" else {
            throw MetadataStoreError.sqlite("NAS 索引版本不受支持")
        }
        let generation = try manifestMetadata("generation")
        if let expectedGeneration, generation != expectedGeneration { throw MetadataStoreError.staleDirectorySnapshot }
        guard let generatedAt = TimeInterval(try manifestMetadata("generated_at")),
              let expectedCount = Int(try manifestMetadata("item_count")),
              expectedCount > 0 else {
            throw MetadataStoreError.sqlite("NAS 索引统计字段无效")
        }
        do {
            let countStatement = try prepare("SELECT COUNT(*) FROM nas_manifest.items")
            defer { sqlite3_finalize(countStatement) }
            guard sqlite3_step(countStatement) == SQLITE_ROW,
                  Int(sqlite3_column_int64(countStatement, 0)) == expectedCount else {
                throw MetadataStoreError.sqlite("NAS 索引项目数不一致")
            }
        }
        do {
            let rootStatement = try prepare(
                "SELECT 1 FROM nas_manifest.items WHERE id = 'nas-root' AND is_root = 1 LIMIT 1"
            )
            defer { sqlite3_finalize(rootStatement) }
            guard sqlite3_step(rootStatement) == SQLITE_ROW else {
                throw MetadataStoreError.sqlite("NAS 索引缺少根目录")
            }
        }

        try execute("BEGIN IMMEDIATE")
        do {
            try requireLegacyCatalogWriter()
            try validateNASSnapshotAge(generatedAt)
            try captureCanonicalFailedDownloads()
            try execute("DROP TABLE IF EXISTS temp.nas_identity_map")
            try execute("DROP TABLE IF EXISTS temp.resolved_nas_manifest")
            try execute("""
                CREATE TEMP TABLE nas_identity_map(
                    source_id TEXT PRIMARY KEY NOT NULL,
                    stable_id TEXT UNIQUE NOT NULL
                );
                INSERT INTO nas_identity_map
                SELECT manifest.id,
                       CASE WHEN current.id IS NOT NULL THEN current.id
                            WHEN collision.id IS NOT NULL THEN 'nas-local-' || lower(hex(randomblob(16)))
                            ELSE manifest.id END
                  FROM nas_manifest.items manifest
                  LEFT JOIN remote_items current
                    ON current.relative_path = manifest.relative_path COLLATE BINARY
                   AND current.is_folder = manifest.is_folder
                  LEFT JOIN remote_items collision ON collision.id = manifest.id;
                CREATE TEMP TABLE resolved_nas_manifest AS
                SELECT identity.stable_id AS id, parent.stable_id AS parent_id,
                       manifest.name, manifest.relative_path, manifest.is_folder,
                       manifest.is_root, manifest.size, manifest.modified_at,
                       manifest.etag, manifest.ctag
                  FROM nas_manifest.items manifest
                  JOIN nas_identity_map identity ON identity.source_id = manifest.id
                  LEFT JOIN nas_identity_map parent ON parent.source_id = manifest.parent_id;
                CREATE UNIQUE INDEX resolved_nas_manifest_id ON resolved_nas_manifest(id);
                CREATE UNIQUE INDEX resolved_nas_manifest_path ON resolved_nas_manifest(relative_path);
                """)
            try execute("DROP TABLE IF EXISTS temp.nas_manifest_changed_parents")
            try execute(
                "CREATE TEMP TABLE nas_manifest_changed_parents(id TEXT PRIMARY KEY NOT NULL)"
            )
            try execute(
                """
                INSERT OR IGNORE INTO nas_manifest_changed_parents(id)
                SELECT candidate.parent_id
                  FROM (
                    SELECT manifest.parent_id
                      FROM resolved_nas_manifest manifest
                      LEFT JOIN remote_items current ON current.id = manifest.id
                     WHERE manifest.parent_id IS NOT NULL
                       AND (
                         current.id IS NULL OR current.parent_id IS NOT manifest.parent_id OR
                         current.name IS NOT manifest.name OR
                         current.relative_path IS NOT manifest.relative_path OR
                         current.is_folder != manifest.is_folder OR
                         current.size != manifest.size OR
                         current.modified_at IS NOT manifest.modified_at OR
                         current.etag IS NOT manifest.etag
                       )
                    UNION ALL
                    SELECT current.parent_id
                      FROM remote_items current
                      JOIN resolved_nas_manifest manifest ON manifest.id = current.id
                     WHERE current.parent_id IS NOT manifest.parent_id
                       AND current.parent_id IS NOT NULL
                    UNION ALL
                    SELECT current.parent_id
                      FROM remote_items current
                      LEFT JOIN resolved_nas_manifest manifest ON manifest.id = current.id
                     WHERE manifest.id IS NULL AND current.parent_id IS NOT NULL
                  ) candidate
                 WHERE candidate.parent_id IS NOT NULL
                """
            )
            // Keep old and new ancestor branches before replacing canonical
            // rows. UNION bounds cycles and avoids repeating work per child.
            try execute("""
                WITH RECURSIVE edges(id,parent_id,is_root) AS (
                    SELECT id,parent_id,is_root FROM remote_items
                    UNION SELECT id,parent_id,is_root FROM resolved_nas_manifest
                ), ancestors(id) AS (
                    SELECT id FROM nas_manifest_changed_parents
                    UNION
                    SELECT edge.parent_id FROM edges edge
                    JOIN ancestors child ON child.id=edge.id
                    WHERE edge.is_root=0 AND edge.parent_id IS NOT NULL
                )
                INSERT OR IGNORE INTO nas_manifest_changed_parents SELECT id FROM ancestors;
                """)
            try execute("DROP TABLE IF EXISTS temp.nas_manifest_policies")
            try execute(
                """
                CREATE TEMP TABLE nas_manifest_policies AS
                SELECT id, availability_policy FROM remote_items
                """
            )
            try execute("CREATE UNIQUE INDEX nas_manifest_policies_id ON nas_manifest_policies(id)")
            try execute("DROP TABLE IF EXISTS temp.nas_manifest_changes")
            try execute("""
                CREATE TEMP TABLE nas_manifest_changes(item_id TEXT PRIMARY KEY, is_deleted INTEGER NOT NULL);
                INSERT INTO nas_manifest_changes
                SELECT old.id, 1 FROM remote_items old
                LEFT JOIN resolved_nas_manifest new ON old.id = new.id WHERE new.id IS NULL;
                INSERT OR REPLACE INTO nas_manifest_changes
                SELECT new.id, 0 FROM resolved_nas_manifest new LEFT JOIN remote_items old ON old.id = new.id
                WHERE old.id IS NULL OR old.parent_id IS NOT new.parent_id OR old.name IS NOT new.name
                   OR old.relative_path IS NOT new.relative_path OR old.is_folder != new.is_folder
                   OR old.size != new.size OR old.modified_at IS NOT new.modified_at
                   OR old.etag IS NOT new.etag OR old.ctag IS NOT new.ctag;
                INSERT OR IGNORE INTO nas_manifest_changes
                SELECT id, 0 FROM nas_manifest_changed_parents WHERE id IN (SELECT id FROM resolved_nas_manifest);
                """)
            try execute("DELETE FROM remote_items")
            try execute(
                """
                INSERT INTO remote_items(
                    id, parent_id, name, relative_path, is_folder, is_root, size,
                    modified_at, etag, ctag, quickxor, availability_policy
                )
                SELECT manifest.id, manifest.parent_id, manifest.name,
                       manifest.relative_path, manifest.is_folder, manifest.is_root,
                       manifest.size, manifest.modified_at, manifest.etag, manifest.ctag,
                       NULL, COALESCE(policy.availability_policy, 'cloud_only')
                  FROM resolved_nas_manifest manifest
                  LEFT JOIN nas_manifest_policies policy ON policy.id = manifest.id
                """
            )
            try applyUserAvailabilityOverrides()
            try execute("DELETE FROM remote_items_staging")
            try execute("INSERT INTO remote_items_staging SELECT * FROM remote_items")
            try retireDeletedCanonicalFailedDownloads()
            try execute(
                "DELETE FROM hydration_queue WHERE remote_id NOT IN (SELECT id FROM remote_items)"
            )
            try execute(
                "DELETE FROM directory_discovery_queue WHERE remote_id NOT IN (SELECT id FROM remote_items WHERE is_folder = 1 AND is_root = 0)"
            )
            try execute(
                """
                UPDATE directory_discovery_queue
                   SET status = 'queued', attempt_count = 0,
                       last_attempt_at = NULL, completed_at = NULL, last_error = NULL
                 WHERE remote_id IN (SELECT id FROM nas_manifest_changed_parents)
                """
            )
            let revision = (try metadataValue("change_revision").flatMap(Int.init) ?? 0) + 1
            try execute(
                "INSERT OR REPLACE INTO remote_change_log(revision, item_id, is_deleted) SELECT \(revision), item_id, is_deleted FROM nas_manifest_changes"
            )
            try execute("""
                INSERT OR REPLACE INTO directory_change_revisions(container_id, revision)
                SELECT item.id, \(revision) FROM nas_manifest_changes changes
                JOIN remote_items item ON item.id=changes.item_id
                WHERE item.is_folder=1
                """)
            try execute("""
                INSERT OR REPLACE INTO directory_change_revisions(container_id, revision)
                SELECT id, \(revision) FROM nas_manifest_changed_parents
                """)
            try setMetadata("change_revision", value: String(revision))
            try pruneRemoteChanges(through: revision)
            try setMetadata("root_id", value: "nas-root")
            try setMetadata("item_count", value: String(expectedCount))
            try setMetadata("last_sync_at", value: String(Date().timeIntervalSince1970))
            try setMetadata("nas_manifest_generation", value: generation)
            try setMetadata("nas_manifest_generated_at", value: String(generatedAt))
            try setMetadata("nas_manifest_item_count", value: String(expectedCount))
            let changedParents = try itemCount(table: "nas_manifest_changed_parents")
            try execute("DROP TABLE nas_manifest_changes")
            try execute("DROP TABLE nas_manifest_policies")
            try execute("DROP TABLE nas_manifest_changed_parents")
            try execute("DROP TABLE resolved_nas_manifest")
            try execute("DROP TABLE nas_identity_map")
            try execute("COMMIT")
            try execute("DETACH DATABASE nas_manifest")
            attached = false
            return NASManifestImportResult(
                state: NASManifestState(
                    generation: generation,
                    generatedAt: Date(timeIntervalSince1970: generatedAt),
                    itemCount: expectedCount
                ),
                changedParents: changedParents
            )
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Applies one NAS-published delta only when it continues the exact local
    /// generation. Any missing link is rejected so the caller can safely fall
    /// back to the complete manifest.
    public func importNASDelta(at deltaURL: URL) throws -> NASDeltaImportResult {
        try requireLegacyCatalogWriter()
        let attach = try prepare("ATTACH DATABASE ? AS nas_delta")
        bind(deltaURL.path, to: 1, in: attach)
        do {
            try stepDone(attach)
            sqlite3_finalize(attach)
        } catch {
            sqlite3_finalize(attach)
            throw error
        }
        defer { try? execute("DETACH DATABASE nas_delta") }

        do {
            let quickCheck = try prepare("PRAGMA nas_delta.quick_check")
            defer { sqlite3_finalize(quickCheck) }
            guard sqlite3_step(quickCheck) == SQLITE_ROW,
                  textColumn(quickCheck, index: 0) == "ok" else {
                throw MetadataStoreError.sqlite("NAS 差量索引完整性检查失败")
            }
        }
        func deltaMetadata(_ key: String) throws -> String {
            let statement = try prepare("SELECT value FROM nas_delta.metadata WHERE key = ?")
            defer { sqlite3_finalize(statement) }
            bind(key, to: 1, in: statement)
            guard sqlite3_step(statement) == SQLITE_ROW,
                  let value = textColumn(statement, index: 0) else {
                throw MetadataStoreError.sqlite("NAS 差量索引缺少字段：\(key)")
            }
            return value
        }

        guard try deltaMetadata("schema_version") == "1" else {
            throw MetadataStoreError.sqlite("NAS 差量索引版本不受支持")
        }
        let baseGeneration = try deltaMetadata("base_generation")
        guard let localState = try nasManifestState(),
              localState.generation == baseGeneration else {
            throw MetadataStoreError.sqlite("NAS 差量索引与本地基线不连续")
        }
        let generation = try deltaMetadata("generation")
        guard let generatedAt = TimeInterval(try deltaMetadata("generated_at")),
              let itemCount = Int(try deltaMetadata("item_count")),
              let expectedChangeCount = Int(try deltaMetadata("change_count")) else {
            throw MetadataStoreError.sqlite("NAS 差量索引统计字段无效")
        }
        let state = NASManifestState(
            generation: generation,
            generatedAt: Date(timeIntervalSince1970: generatedAt),
            itemCount: itemCount
        )
        try validateNASSnapshotAge(generatedAt)
        let select = try prepare(
            """
            SELECT id, parent_id, name, relative_path, is_folder, is_root,
                   size, modified_at, etag, ctag, is_deleted
              FROM nas_delta.changes
             ORDER BY is_deleted, relative_path
            """
        )
        defer { sqlite3_finalize(select) }
        var changes: [RemoteDriveItem] = []
        var changedParentIDs = Set<String>()
        while true {
            let result = sqlite3_step(select)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  let id = textColumn(select, index: 0),
                  let name = textColumn(select, index: 2),
                  let path = textColumn(select, index: 3) else {
                throw MetadataStoreError.sqlite("NAS 差量索引项目字段无效")
            }
            let parentID = textColumn(select, index: 1)
            let previous = try item(id: id)
            if let previousParent = previous?.parentID { changedParentIDs.insert(previousParent) }
            if let parentID { changedParentIDs.insert(parentID) }
            let modifiedAt = sqlite3_column_type(select, 7) == SQLITE_NULL
                ? nil
                : Date(timeIntervalSince1970: sqlite3_column_double(select, 7))
            changes.append(RemoteDriveItem(
                id: id,
                parentID: parentID,
                name: name,
                relativePath: path,
                isFolder: sqlite3_column_int(select, 4) != 0,
                isRoot: sqlite3_column_int(select, 5) != 0,
                isDeleted: sqlite3_column_int(select, 10) != 0,
                size: sqlite3_column_int64(select, 6),
                modifiedAt: modifiedAt,
                eTag: textColumn(select, index: 8),
                cTag: textColumn(select, index: 9),
                quickXorHash: nil,
                availabilityPolicy: previous?.availabilityPolicy ?? .cloudOnly
            ))
        }
        guard changes.count == expectedChangeCount else {
            throw MetadataStoreError.sqlite("NAS 差量索引项目数不一致")
        }
        // Resolve tombstones by their old path, so a rename's old path hash
        // can never delete the same stable identity at its new location.
        var resolved: [RemoteDriveItem] = []
        var byPath: [String: RemoteDriveItem] = [:]
        changedParentIDs.removeAll()
        for change in changes where change.isDeleted {
            if let previous = try nasIdentityItem(relativePath: change.relativePath),
               previous.isFolder == change.isFolder {
                resolved.append(change.rebased(id: previous.id, parentID: previous.parentID))
                if let parentID = previous.parentID { changedParentIDs.insert(parentID) }
            }
        }
        for change in changes where !change.isDeleted {
            var effective = try resolvingNASIdentity(change)
            if let previousParentID = try item(id: effective.id)?.parentID {
                changedParentIDs.insert(previousParentID)
            }
            if !change.isRoot {
                let parentPath = (change.relativePath as NSString).deletingLastPathComponent
                guard let parent = try byPath[parentPath] ?? nasIdentityItem(relativePath: parentPath),
                      parent.isFolder else {
                    throw MetadataStoreError.sqlite("NAS 差量索引的父目录无法解析：\(parentPath)")
                }
                effective = effective.rebased(parentID: parent.id)
                changedParentIDs.insert(parent.id)
            }
            byPath[change.relativePath] = effective
            resolved.append(effective)
        }
        _ = try commitIncrementalRefresh(
            deltaLink: URL(string: "bindrive-nas://delta/\(generation)")!,
            rootID: "nas-root",
            changedItems: resolved,
            completedAt: state.generatedAt,
            nasManifestState: state
        )
        return NASDeltaImportResult(
            state: state,
            changedParentIDs: changedParentIDs.sorted(),
            changedItemCount: changes.count
        )
    }

    public func directoryDiscoveryProgress() throws -> DirectoryDiscoveryProgress {
        let statement = try prepare(
            """
            SELECT COUNT(*),
                   SUM(CASE WHEN status = 'completed' THEN 1 ELSE 0 END),
                   SUM(CASE WHEN status = 'discovering' THEN 1 ELSE 0 END),
                   SUM(CASE WHEN status = 'failed' THEN 1 ELSE 0 END)
              FROM directory_discovery_queue
            """
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw sqliteError() }
        return DirectoryDiscoveryProgress(
            total: Int(sqlite3_column_int64(statement, 0)),
            completed: Int(sqlite3_column_int64(statement, 1)),
            active: Int(sqlite3_column_int64(statement, 2)),
            failed: Int(sqlite3_column_int64(statement, 3))
        )
    }

    public func reserveDirectoryDiscoveryCandidates(limit: Int, now: Date = Date()) throws -> [DirectoryDiscoveryCandidate] {
        guard limit > 0, let rootID = try rootID() else { return [] }
        try execute("BEGIN IMMEDIATE")
        do {
            let select = try prepare(
                """
                SELECT remote_id, relative_path
                  FROM directory_discovery_queue
                 WHERE (status = 'queued' OR status = 'failed')
                   AND NOT EXISTS (SELECT 1 FROM rebuild_imports held
                       WHERE held.item_id = directory_discovery_queue.remote_id AND held.claimed = 0)
                   AND (parent_id = ? OR parent_id IN (
                        SELECT remote_id FROM directory_discovery_queue WHERE status = 'completed'
                   ))
                   AND COALESCE(last_attempt_at, 0) +
                       CASE WHEN status = 'failed'
                            THEN MIN(900, 15 * (1 << MIN(MAX(attempt_count - 1, 0), 6)))
                            ELSE 15 END <= ?
                 ORDER BY depth, relative_path COLLATE NOCASE
                 LIMIT ?
                """
            )
            defer { sqlite3_finalize(select) }
            bind(rootID, to: 1, in: select)
            sqlite3_bind_double(select, 2, now.timeIntervalSince1970)
            sqlite3_bind_int64(select, 3, Int64(limit))
            var candidates: [DirectoryDiscoveryCandidate] = []
            while true {
                let step = sqlite3_step(select)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW,
                      let id = textColumn(select, index: 0),
                      let path = textColumn(select, index: 1) else {
                    throw sqliteError()
                }
                candidates.append(DirectoryDiscoveryCandidate(remoteID: id, relativePath: path))
            }
            let update = try prepare(
                """
                UPDATE directory_discovery_queue
                   SET status = 'discovering', attempt_count = attempt_count + 1,
                       last_attempt_at = ?, last_error = NULL
                 WHERE remote_id = ?
                """
            )
            defer { sqlite3_finalize(update) }
            for candidate in candidates {
                sqlite3_reset(update)
                sqlite3_clear_bindings(update)
                sqlite3_bind_double(update, 1, now.timeIntervalSince1970)
                bind(candidate.remoteID, to: 2, in: update)
                try stepDone(update)
            }
            try execute("COMMIT")
            return candidates
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func markDirectoryDiscoveryCompleted(remoteID: String, now: Date = Date()) throws {
        let statement = try prepare(
            """
            UPDATE directory_discovery_queue
               SET status = 'completed', completed_at = ?, last_error = NULL
             WHERE remote_id = ?
            """
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
        bind(remoteID, to: 2, in: statement)
        try stepDone(statement)
    }

    public func markDirectoryDiscoveryFailed(remoteID: String, error: String) throws {
        let statement = try prepare(
            "UPDATE directory_discovery_queue SET status = 'failed', last_error = ? WHERE remote_id = ?"
        )
        defer { sqlite3_finalize(statement) }
        bind(String(error.prefix(1_000)), to: 1, in: statement)
        bind(remoteID, to: 2, in: statement)
        try stepDone(statement)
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
              FROM hydration_queue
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
                WHERE item.availability_policy='keep_downloaded' AND item.is_folder=0 AND local.remote_id IS NULL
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
                WHERE current.status IN ('active','failed')
                  AND NOT (current.status='failed' AND (
                        coalesce(current.error_message,'') LIKE '%CancellationError%'
                     OR coalesce(current.error_message,'') LIKE '%-999%'
                     OR coalesce(current.error_message,'') LIKE '%已取消%'))
                  -- A completed on-demand read attempt has no background job
                  -- of its own. A current pin still owns its outstanding work.
                  AND NOT (current.direction='download' AND current.status='failed'
                    AND EXISTS (SELECT 1 FROM transfer_request_context ctx WHERE ctx.transfer_id=current.id
                                AND ctx.source IN ('fileViewer','application'))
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
                FROM ranked WHERE rank=1 AND status IN ('active','failed')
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
            WHERE item.availability_policy = 'keep_downloaded' AND item.is_folder = 0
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
    public func replaceLocalMaterializedSet(
        fileIDs: [String],
        directoryIDs: [String],
        observedAt: Date = Date(),
        observationRevision: Int64? = nil,
        recentGraceInterval: TimeInterval = 0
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
                  current.availabilityPolicy == .keepDownloaded,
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

    private func recordVerifiedLocalPresence(_ identifiers: [String], present: Bool, now: Date) throws -> [String] {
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
                    WITH RECURSIVE descendants(id, is_folder) AS (
                        SELECT child.id, child.is_folder
                          FROM remote_items child WHERE child.parent_id = item.id
                        UNION ALL
                        SELECT child.id, child.is_folder
                          FROM remote_items child
                          JOIN descendants parent ON child.parent_id = parent.id
                         WHERE parent.is_folder = 1
                    )
                    SELECT 1 FROM descendants descendant
                     WHERE descendant.is_folder = 0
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
                 WHERE item.availability_policy = 'keep_downloaded' AND item.is_folder = 0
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
            let active = try prepare("SELECT COUNT(*) FROM hydration_queue WHERE (status='requested' AND COALESCE(last_attempt_at, 0) > ? - 900) OR (status='downloading' AND COALESCE(last_attempt_at, 0) > ? - 900)")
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
                 WHERE status = 'queued'
                    OR (status = 'failed'
                        AND COALESCE(last_attempt_at, 0) <= ? -
                            CASE
                                WHEN attempt_count >= 3 THEN 120
                                ELSE 15 * (1 << attempt_count)
                            END)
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
             WHERE queue.status = 'queued'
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
             WHERE status IN ('requested', 'downloading')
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
            _ = try recordVerifiedLocalPresence([attempt.remoteID], present: true, now: now)
            try execute("COMMIT")
            return true
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// One SQL statement fences the attempt, queue version and canonical item.
    /// Completed/failed attempts cannot be reopened by their late progress.
    private func updateHydrationAttempt(_ attempt: HydrationAttempt, status: String,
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
        let statement = try prepare("""
            UPDATE transfer_history SET status='completed', transferred_bytes=total_bytes,
                updated_at=?, completed_at=?, error_message=NULL WHERE id=? AND status='failed'
            """)
        defer { sqlite3_finalize(statement) }
        let now = Date().timeIntervalSince1970
        sqlite3_bind_double(statement, 1, now)
        sqlite3_bind_double(statement, 2, now)
        bind("kernel:finder-create:" + requestID, to: 3, in: statement)
        try stepDone(statement)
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

    public func recentTransfers(direction: TransferDirection, limit: Int) throws -> [TransferRecord] {
        guard limit > 0 else { return [] }
        if !isReadOnly { try reconcileInterruptedTransfers() }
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
            SELECT id, direction, relative_path, total_bytes, transferred_bytes,
                   status, started_at, updated_at, completed_at, error_message,
                   (SELECT source FROM transfer_request_context WHERE transfer_id=ranked.id)
              FROM ranked
             WHERE path_rank = 1
             ORDER BY (status='active') DESC, updated_at DESC, started_at DESC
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
                OR (direction='download' AND error_message LIKE '下载前版本校验失败：%'
               AND (error_message LIKE '%无法连接服务器%'
                 OR error_message LIKE '%局域网和 Tailscale 均无法连接 NAS%'
                 OR error_message LIKE '%NAS 链路正在重建%'
                 OR error_message LIKE '%发生SSL错误，无法建立到该服务器的安全连接%'
                 OR error_message LIKE '%NSURLErrorDomain错误-1001%')))
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, recoveryStartedAt.timeIntervalSince1970)
        try stepDone(statement)
        return Int(sqlite3_changes(connection))
    }

    /// Maintenance belongs to a background writer, never to presentation reads.
    public func reconcileActivityState() throws {
        guard !isReadOnly else { throw MetadataStoreError.sqlite("只读连接不能执行活动维护") }
        try reconcileInterruptedTransfers()
        _ = try reconcileStalePendingUploads()
        _ = try prunePendingUploads()
        try maintainNamespaceActivityState()
    }

    private func maintainNamespaceActivityState() throws {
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
            status IN ('active','failed') AND NOT (status='failed' AND direction='download' AND updated_at < ?
                AND EXISTS (SELECT 1 FROM transfer_request_context c WHERE c.transfer_id=transfer_current.id
                            AND c.source IN ('fileViewer','application'))
                AND NOT EXISTS (SELECT 1 FROM remote_items i WHERE i.relative_path=transfer_current.relative_path COLLATE NOCASE
                                AND i.availability_policy='keep_downloaded'))
            """
        let statement = try prepare(
            """
            SELECT id, direction, relative_path, total_bytes, transferred_bytes,
                   status, started_at, updated_at, completed_at, error_message,
                   (SELECT source FROM transfer_request_context WHERE transfer_id=transfer_current.id)
              FROM transfer_current
             WHERE \(includeCompleted ? "1" : unfinished)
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
    private func captureCanonicalFailedDownloads() throws {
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
    private func retireDeletedCanonicalFailedDownloads() throws {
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

    private func pruneTransferHistory(maximumRows: Int = 200) throws {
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

    private func pruneNamespaceActivityHistory(maximumRows: Int = 200) throws {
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

    private func updateHydration(remoteID: String, sql: String) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(remoteID, to: 1, in: statement)
        try stepDone(statement)
    }

    private static func configure(_ database: OpaquePointer) throws {
        sqlite3_busy_timeout(database, 15_000)
        // Refuse an unknown format before any persistent configuration write.
        try checkSchemaRevision(schemaVersion(database))
        try enableWALIfNeeded(database)
        try execute(database, sql: "PRAGMA synchronous=FULL")
        try execute(database, sql: "PRAGMA foreign_keys=ON")
    }

    private static func enableWALIfNeeded(_ database: OpaquePointer) throws {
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

    private static func pragmaValue(_ database: OpaquePointer, sql: String) throws -> String {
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

    private static func schemaVersion(_ database: OpaquePointer) throws -> Int {
        guard let version = Int(try pragmaValue(database, sql: "PRAGMA user_version")) else {
            throw MetadataStoreError.sqlite("元数据库 schema 版本无效")
        }
        return version
    }

    private static func checkSchemaRevision(_ version: Int) throws {
        guard (0...schemaRevision).contains(version) else {
            throw MetadataStoreError.unsupportedSchemaVersion(found: version, supported: schemaRevision)
        }
    }

    private static func migrateSchemaIfNeeded(_ database: OpaquePointer) throws {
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

    private static func createSchema(_ database: OpaquePointer) throws {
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
    private func applyUserAvailabilityOverrides(to remoteID: String) throws {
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

    private func applyUserAvailabilityOverrides() throws {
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

    private func appendRemoteChanges(_ items: [RemoteDriveItem]) throws {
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

    private func setMetadata(_ key: String, value: String) throws {
        let statement = try prepare(
            "INSERT INTO metadata(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
        )
        defer { sqlite3_finalize(statement) }
        bind(key, to: 1, in: statement)
        bind(value, to: 2, in: statement)
        try stepDone(statement)
    }

    private func metadataValue(_ key: String) throws -> String? {
        let statement = try prepare("SELECT value FROM metadata WHERE key = ?")
        defer { sqlite3_finalize(statement) }
        bind(key, to: 1, in: statement)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw sqliteError() }
        guard let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)

    }

    private func itemCount(table: String) throws -> Int {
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

    private func decodeItem(_ statement: OpaquePointer, offset: Int32 = 0) throws -> RemoteDriveItem {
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

    private func textColumn(_ statement: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let text = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: text)
    }

    private static func normalizedPathKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    private func execute(_ sql: String) throws {
        try Self.execute(connection, sql: sql)
    }

    private static func execute(_ database: OpaquePointer, sql: String) throws {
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

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw sqliteError()
        }
        return statement
    }

    private func bind(_ value: String?, to index: Int32, in statement: OpaquePointer) {
        guard let value else {
            sqlite3_bind_null(statement, index)
            return
        }
        sqlite3_bind_text(statement, index, value, -1, Self.transientDestructor)
    }

    private func stepDone(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw sqliteError() }
    }

    private func sqliteError() -> MetadataStoreError {
        .sqlite(String(cString: sqlite3_errmsg(connection)))
    }

    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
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

private extension RemoteDriveItem {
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
