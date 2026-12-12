import Foundation
import SQLite3
import Darwin

extension MetadataStore {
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
            for table in try activeRemoteItemTables() {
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

    struct ContentFingerprintEvidence: Codable {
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

    func storeContentFingerprint(for item: RemoteDriveItem, hash: String) throws {
        let evidence = ContentFingerprintEvidence(schema: 2, eTag: item.eTag, cTag: item.cTag,
            size: item.size, hash: hash)
        let value = String(decoding: try JSONEncoder().encode(evidence), as: UTF8.self)
        try setMetadata("content-fingerprint:" + item.id, value: value)
    }

    func contentFingerprint(itemID: String, eTag: String?, cTag: String?, size: Int64) throws -> String? {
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

    func isDeferredNamespaceBaseline(_ fact: NativeContentConfirmation, for item: RemoteDriveItem) throws -> Bool {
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

    func requireNativeContentConfirmation(_ fact: NativeContentConfirmation, itemID: String) throws -> Bool {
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

    func releaseOperationLease(itemID: String, owner: String) throws {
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
                    for table in try activeRemoteItemTables() {
                        let deleteItem = try prepare("DELETE FROM \(table) WHERE id = ?")
                        bind(conflictID, to: 1, in: deleteItem)
                        try stepDone(deleteItem)
                        sqlite3_finalize(deleteItem)
                    }
                }
            }

            for table in try activeRemoteItemTables() {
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
    func refreshFolderVersionsBelow(_ prefix: String, in table: String) throws {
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

    func restampPendingNamespaceOperations(versions: [String: String]) throws {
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
                                    requireFreshNativeIdentity: Bool = false,
                                    autoReleaseUploadedInCloudOnlyFolders: Bool = LocalAvailabilityPreferences.autoReleaseUploadedInCloudOnlyFolders) throws {
        try requireLegacyCatalogWriter()
        try applyRemoteCreationOwned(item, completingTransferID: completingTransferID, creationRequestID: creationRequestID,
            pendingUploadID: pendingUploadID, nativeConfirmation: nativeConfirmation,
            requireFreshNativeIdentity: requireFreshNativeIdentity,
            autoReleaseUploadedInCloudOnlyFolders: autoReleaseUploadedInCloudOnlyFolders)
    }

    func applyRemoteCreationOwned(_ item: RemoteDriveItem, completingTransferID: String? = nil,
                                    creationRequestID: String? = nil, pendingUploadID: String? = nil,
                                    nativeConfirmation: NativeContentConfirmation? = nil,
                                    requireFreshNativeIdentity: Bool = false,
                                    kernelProjection: KernelCatalogProjection? = nil,
                                    autoReleaseUploadedInCloudOnlyFolders: Bool = LocalAvailabilityPreferences.autoReleaseUploadedInCloudOnlyFolders) throws {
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
            let parentPolicy = try item.parentID.flatMap { try self.item(id: $0)?.availabilityPolicy }
            let inheritedPolicy: AvailabilityPolicy = parentPolicy == .keepDownloaded ? .keepDownloaded : item.availabilityPolicy
            let item = item.applying(policy: inheritedPolicy)
            for table in try activeRemoteItemTables() {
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
                try resolveFinderCreationFailure(requestID: creationRequestID)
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
            var queuedAutoRelease = false
            let isLocalUpload = nativeConfirmation != nil || completingTransferID != nil || kernelProjection != nil
            if previous == nil, !effectiveItem.isFolder, isLocalUpload,
               effectiveItem.availabilityPolicy != .keepDownloaded,
               autoReleaseUploadedInCloudOnlyFolders {
                try enqueueReleaseActionInTransaction(
                    itemID: effectiveItem.id,
                    relativePath: effectiveItem.relativePath,
                    recursive: false,
                    exists: true,
                    token: Date().timeIntervalSince1970,
                    initialDelaySeconds: 30,
                    recordActivity: false
                )
                queuedAutoRelease = true
            }
            try execute("COMMIT")
            if queuedAutoRelease {
                BinDriveDarwinSignal.post(.availabilityChanged)
            }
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
    func listingMetadataMatches(_ candidate: RemoteDriveItem, existing: RemoteDriveItem,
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
            for table in try activeRemoteItemTables() {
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
            for table in try activeRemoteItemTables() {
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

    func pruneRemoteChanges(through revision: Int) throws {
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
                   AND availability_policy = 'keep_downloaded' AND \(NASUploadPolicy.syncableFileSQL("name"))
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

    func nasIdentityItem(relativePath: String) throws -> RemoteDriveItem? {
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
    func readKernelCatalogLegacyFacts() throws -> KernelCatalogLegacyFacts {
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

    func requireLegacyCatalogWriter() throws {
        guard try kernelCatalogOwner() == nil else { throw KernelCatalogError.legacyWriterDisabled }
    }

    public func kernelObject(itemID: String) throws -> KernelCatalogObject? {
        guard let raw = try metadataValue("kernel-object:" + itemID) else { return nil }
        let result = try JSONDecoder().decode(KernelCatalogObject.self, from: Data(raw.utf8))
        try result.validate(); return result
    }
    public func hasCommittedDeletion(itemID: String) throws -> Bool {
        guard let state = try kernelObject(itemID: itemID), state.item.id == itemID,
              state.item.isDeleted, state.operationID != nil, state.sequence > 0 else { return false }
        return try state.owner == kernelCatalogOwner()
    }
    func saveKernelObject(_ state: KernelCatalogObject) throws {
        try state.validate()
        try setMetadata("kernel-object:" + state.item.id, value: String(decoding: try JSONEncoder().encode(state), as: UTF8.self))
        try setMetadata("kernel-remote-object:" + state.remoteID, value: state.item.id)
    }
    func validateKernelObjectParent(_ state: KernelCatalogObject) throws {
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
    func writeKernelItem(_ item: RemoteDriveItem) throws {
        for table in try activeRemoteItemTables() {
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
    func kernelSubtreeItems(_ item: RemoteDriveItem) throws -> [RemoteDriveItem] {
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

    func installKernelBaselineInTransaction(_ state: KernelCatalogObject, expected: RemoteDriveItem,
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
                                  permit: SyncWriterPermit, rebuildHidden: RebuildCatalogContext? = nil,
                                  isLocalFileCreation: Bool = false, finderCreationRequestID: String? = nil,
                                  autoReleaseUploadedInCloudOnlyFolders: Bool = LocalAvailabilityPreferences.autoReleaseUploadedInCloudOnlyFolders) throws -> RemoteDriveItem {
        guard permit.state.mode == .kernel, state.sequence > 0, !state.item.isRoot else { throw KernelCatalogError.invalidEvidence }
        try state.validate(); try execute("BEGIN IMMEDIATE")
        do {
            guard try kernelCatalogOwner() == state.owner else { throw KernelCatalogError.wrongOwner }
            if let finderCreationRequestID {
                try resolveFinderCreationFailure(requestID: finderCreationRequestID)
            }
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
            let parentPolicy = try state.item.parentID.flatMap { try self.item(id: $0)?.availabilityPolicy }
            let inheritedPolicy: AvailabilityPolicy = previous?.availabilityPolicy
                ?? (parentPolicy == .keepDownloaded ? .keepDownloaded : state.item.availabilityPolicy)
            let effective = state.item.applying(policy: inheritedPolicy)
                .replacingAuxiliaryMetadata(createdAt: previous?.createdAt ?? state.item.createdAt, permissions: previous?.permissions ?? state.item.permissions)
            var queuedAutoRelease = false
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
                    for table in try activeRemoteItemTables() {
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
                if isLocalFileCreation, previous == nil, !current.isFolder, !current.isDeleted,
                   current.availabilityPolicy != .keepDownloaded,
                   autoReleaseUploadedInCloudOnlyFolders {
                    try enqueueReleaseActionInTransaction(
                        itemID: current.id,
                        relativePath: current.relativePath,
                        recursive: false,
                        exists: true,
                        token: Date().timeIntervalSince1970,
                        initialDelaySeconds: 30,
                        recordActivity: false
                    )
                    queuedAutoRelease = true
                }
            }
            try setMetadata("item_count", value: String(try itemCount(table: "remote_items")))
            try execute("COMMIT")
            if queuedAutoRelease {
                BinDriveDarwinSignal.post(.availabilityChanged)
            }
            return try item(id: effective.id) ?? effective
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

    func validateKernelProjection(_ projection: KernelCatalogProjection, item: RemoteDriveItem) throws {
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

    func decodePendingUpload(_ statement: OpaquePointer) -> PendingUpload? {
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

    func recordCreationDate(_ item: RemoteDriveItem) throws {
        try recordCreationDate(id: item.id, createdAt: item.createdAt)
    }

    func recordCreationDate(id: String, createdAt: Date?) throws {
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

    func recordPermissions(_ item: RemoteDriveItem) throws {
        try recordPermissions(id: item.id, permissions: item.permissions)
    }

    func recordPermissions(id: String, permissions: NASItemPermissions?) throws {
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

    func validateNASSnapshotAge(_ generatedAt: TimeInterval) throws {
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
            for table in try activeRemoteItemTables() {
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

}
