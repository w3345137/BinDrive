@preconcurrency import FileProvider
import BinDriveAuth
import BinDriveCore
import Foundation

final class GuardedEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    private let containerIdentifier: NSFileProviderItemIdentifier
    private let store: MetadataStore
    private let readStore: MetadataStore
    private let nasService: SynologyNASService?
    private let manager: NSFileProviderManager?
    private let supportsWriting: Bool
    private let nativeScopeID: String?
    private let rebuildBackingStoreIdentity: Data?
    private var maximumPageSize: Int { containerIdentifier == .workingSet ? 5_000 : 500 }
    private func batchSize(suggested: Int?, maximum: Int) -> Int {
        // System hints vary by UI/background load. Forcing a 5,000-item
        // reconciliation when the system asks for a small page can monopolize
        // its serial catalog queue and delay discovery of local creations.
        guard let suggested, suggested > 0 else { return maximum }
        return min(suggested, maximum)
    }
    private let taskLock = NSRecursiveLock()
    private var trackedTasks: Set<Task<Void, Never>> = []
    private var isInvalidated = false

    init(
        containerIdentifier: NSFileProviderItemIdentifier,
        store: MetadataStore,
        readStore: MetadataStore? = nil,
        nasService: SynologyNASService? = nil,
        manager: NSFileProviderManager? = nil,
        supportsWriting: Bool = true,
        nativeScopeID: String? = nil,
        rebuildBackingStoreIdentity: Data? = nil
    ) {
        self.containerIdentifier = containerIdentifier
        self.store = store
        self.readStore = readStore ?? store
        self.nasService = nasService
        self.manager = manager
        self.supportsWriting = supportsWriting
        self.nativeScopeID = nativeScopeID ?? nasService?.newFileScopeID
        self.rebuildBackingStoreIdentity = rebuildBackingStoreIdentity
    }

    private func pendingNativeContents(_ items: [RemoteDriveItem]) async throws -> Set<String> {
        guard let nativeScopeID else { return [] }
        return try await readStore.nativeContentConfirmationPendingItemIDs(scopeID: nativeScopeID, items: items)
    }

    /// ACLs live in a side table so snapshot replacement stays cheap. Enrich
    /// one page before projecting it; absent rows keep the permissive default.
    private func enrichingPermissions(_ items: [RemoteDriveItem], rebuildActive: Bool) async throws -> [RemoteDriveItem] {
        guard !items.isEmpty else { return items }
        let unclaimed: Set<String> = rebuildActive ? try await readStore.unclaimedRebuildItemIDs(items.map(\.id)) : []
        let visible = items.filter { !unclaimed.contains($0.id) && !NASUploadPolicy.keepsLocalOnly(name: $0.name, isFolder: $0.isFolder) }
        let permissions = try await readStore.itemPermissions(itemIDs: visible.map(\.id))
        return visible.map { item in
            guard let value = permissions[item.id] else { return item }
            return item.replacingPermissions(value)
        }
    }

    /// The system calls this when Finder leaves the directory. In-flight
    /// tasks must stop before touching the now-torn-down observer; an empty
    /// implementation left network and store work running, which later called
    /// didEnumerate/finishEnumerating on a dead observer and kept the
    /// enumerator alive for the whole slow refresh.
    func invalidate() {
        taskLock.lock()
        isInvalidated = true
        let tasks = trackedTasks
        trackedTasks.removeAll()
        taskLock.unlock()
        for task in tasks { task.cancel() }
    }

    private var canContinue: Bool {
        taskLock.withLock { !isInvalidated && !Task.isCancelled }
    }

    /// Once invalidate acquires the lock, no observer message can start. The
    /// lock is recursive because a terminal observer callback may synchronously
    /// release/invalidate this enumerator on the same thread.
    @discardableResult
    private func deliver(_ operation: () -> Void) -> Bool {
        taskLock.withLock {
            guard !isInvalidated, !Task.isCancelled else { return false }
            operation()
            return true
        }
    }

    private func track(_ task: Task<Void, Never>) {
        taskLock.lock()
        if isInvalidated {
            taskLock.unlock()
            task.cancel()
            return
        }
        trackedTasks.insert(task)
        taskLock.unlock()
        Task { [weak self] in
            _ = await task.result
            guard let self else { return }
            self.taskLock.withLock {
                _ = self.trackedTasks.remove(task)
            }
        }
    }

    func enumerateItems(
        for observer: NSFileProviderEnumerationObserver,
        startingAt page: NSFileProviderPage
    ) {
        let task = Task { [weak self] in
            guard let self else { return }
            guard self.canContinue else { return }
            let started = Date()
            let pageSize = self.batchSize(suggested: observer.suggestedPageSize, maximum: self.maximumPageSize)
            NSLog("BinDrive enumerateItems start %@ limit=%ld suggested=%ld", self.containerIdentifier.rawValue,
                  pageSize, observer.suggestedPageSize ?? 0)
            defer { NSLog("BinDrive enumerateItems finish %@ %.3fs cancelled=%d",
                          self.containerIdentifier.rawValue, Date().timeIntervalSince(started), Task.isCancelled ? 1 : 0) }
            do {
                let rebuildActive = try await self.readStore.rebuildCatalogContext() != nil
                if rebuildActive {
                    try await NASKernelSession.requireCurrentRebuild(catalog: self.readStore, scopeID: self.nativeScopeID, backingStoreIdentity: self.rebuildBackingStoreIdentity)
                }
                if self.containerIdentifier == .trashContainer {
                    self.deliver { observer.didEnumerate([]) }
                    self.deliver { observer.finishEnumerating(upTo: nil) }
                    return
                }
                guard let rootID = try await self.readStore.rootID() else {
                    throw self.providerError(.notAuthenticated)
                }
                let records: [RemoteDriveItem]
                let isInitialPage: Bool
                let directoryRevision: Int?
                if self.containerIdentifier == .workingSet {
                    let cursor: String?
                    if page.rawValue == NSFileProviderPage.initialPageSortedByDate as Data
                        || page.rawValue == NSFileProviderPage.initialPageSortedByName as Data {
                        cursor = nil
                        isInitialPage = true
                        _ = try await self.store.pinWorkingSetRevision()
                    } else if let value = String(data: page.rawValue, encoding: .utf8),
                              value.hasPrefix("working-set-v1:") {
                        cursor = String(value.dropFirst("working-set-v1:".count))
                        isInitialPage = false
                    } else {
                        throw self.providerError(.pageExpired)
                    }
                    let kernelOwned = try await self.readStore.kernelCatalogOwner() != nil
                    records = try await self.readStore.workingSetItems(afterID: cursor, limit: pageSize,
                        activeOnly: kernelOwned && !rebuildActive)
                    directoryRevision = nil
                } else {
                    let cursor = try DirectoryEnumerationPage.decode(page, container: self.containerIdentifier)
                    isInitialPage = cursor == nil
                    let parentID = self.containerIdentifier == .rootContainer
                        ? rootID
                        : self.containerIdentifier.rawValue
                    let result = try await self.readStore.directoryPage(
                        parentID: parentID,
                        afterName: cursor?.lastName,
                        afterID: cursor?.lastID,
                        revision: cursor?.revision,
                        limit: pageSize
                    )
                    records = result.items
                    directoryRevision = result.revision
                }
                NSLog("BinDrive enumerateItems page %@ count=%ld elapsed=%.3fs", self.containerIdentifier.rawValue,
                      records.count, Date().timeIntervalSince(started))
                let activity = try await BadgeStateCache.shared.activity(store: self.readStore,
                    revision: try await self.readStore.transferActivityRevision())
                guard self.canContinue else { return }
                let activityIndex = activity.index
                let locallyComplete = try await BadgeStateCache.shared.locallyCompleteItemIDs(
                    itemIDs: records.map(\.id),
                    store: self.readStore
                )
                let creationDates = try await self.readStore.creationDates(itemIDs: records.map(\.id))
                let enrichedRecords = try await self.enrichingPermissions(records, rebuildActive: rebuildActive)
                let pendingNative = try await self.pendingNativeContents(enrichedRecords)
                guard self.canContinue else { return }
                self.deliver { observer.didEnumerate(enrichedRecords.filter { !$0.isRoot }.map {
                    FileProviderItem.remote(
                        $0,
                        rootID: rootID,
                        supportsWriting: self.supportsWriting,
                        activity: activityIndex.resolve(relativePath: $0.relativePath, isFolder: $0.isFolder),
                        nativeContentsPending: pendingNative.contains($0.id),
                        isLocallyComplete: locallyComplete.contains($0.id),
                        createdAt: creationDates[$0.id]
                    )
                }) }
                let nextPage: NSFileProviderPage?
                if records.count == pageSize, let last = records.last {
                    if self.containerIdentifier == .workingSet {
                        nextPage = NSFileProviderPage(Data("working-set-v1:\(last.id)".utf8))
                    } else if let directoryRevision {
                        nextPage = try DirectoryEnumerationPage.encode(.init(
                            container: self.containerIdentifier.rawValue,
                            revision: directoryRevision,
                            lastName: last.name,
                            lastID: last.id
                        ))
                    } else { nextPage = nil }
                } else { nextPage = nil }
                self.deliver { observer.finishEnumerating(upTo: nextPage) }
                // Publish the local page before initiating any network work.
                if isInitialPage { self.scheduleNASRefresh() }
            } catch MetadataStoreError.expiredSyncAnchor {
                self.deliver { observer.finishEnumeratingWithError(self.providerError(
                    self.containerIdentifier == .workingSet ? .syncAnchorExpired : .pageExpired
                )) }
            } catch {
                self.deliver { observer.finishEnumeratingWithError(fileProviderErrorForExtension(error)) }
            }
        }
        track(task)
    }

    func enumerateChanges(
        for observer: NSFileProviderChangeObserver,
        from anchor: NSFileProviderSyncAnchor
    ) {
        let task = Task { [weak self] in
            guard let self else { return }
            guard self.canContinue else { return }
            let started = Date()
            let changePageSize = self.batchSize(suggested: observer.suggestedBatchSize, maximum: 5_000)
            let directoryPageSize = min(changePageSize, self.maximumPageSize)
            NSLog("BinDrive enumerateChanges start %@ limit=%ld suggested=%ld", self.containerIdentifier.rawValue,
                  changePageSize, observer.suggestedBatchSize ?? 0)
            defer { NSLog("BinDrive enumerateChanges finish %@ %.3fs cancelled=%d",
                          self.containerIdentifier.rawValue, Date().timeIntervalSince(started), Task.isCancelled ? 1 : 0) }
            do {
                let rebuildActive = try await self.readStore.rebuildCatalogContext() != nil
                if rebuildActive {
                    try await NASKernelSession.requireCurrentRebuild(catalog: self.readStore, scopeID: self.nativeScopeID, backingStoreIdentity: self.rebuildBackingStoreIdentity)
                }
                if self.containerIdentifier == .trashContainer {
                    self.deliver { observer.finishEnumeratingChanges(
                        upTo: Self.emptyTrashAnchor,
                        moreComing: false
                    ) }
                    return
                }
                guard let rootID = try await self.readStore.rootID() else {
                    throw self.providerError(.notAuthenticated)
                }
                let snapshot = try await self.readStore.currentSnapshot()
                let revision = try await self.readStore.changeRevision()
                let transferActivityRevision = try await self.readStore.transferActivityRevision()
                let current = ChangeAnchor(
                    capabilityRevision: self.anchorCapabilityRevision,
                    itemCount: snapshot.items,
                    lastSync: snapshot.lastSync?.timeIntervalSince1970 ?? 0,
                    revision: revision,
                    offset: 0,
                    targetRevision: nil,
                    transferActivityRevision: transferActivityRevision,
                    directoryContainer: self.containerIdentifier == .workingSet ? nil : self.containerIdentifier.rawValue
                )
                let previous = Self.decodeChangeAnchor(anchor)
                guard let decoded = previous, decoded.capabilityRevision == current.capabilityRevision else {
                    throw self.providerError(.syncAnchorExpired)
                }
                if self.containerIdentifier == .workingSet {
                    do { _ = try await self.store.pinWorkingSetRevision(decoded.revision) }
                    catch MetadataStoreError.expiredSyncAnchor { throw self.providerError(.syncAnchorExpired) }
                }
                // Read after the revision: never acknowledge a newer lifecycle
                // watermark using an older cached badge snapshot.
                let activity = try await BadgeStateCache.shared.activity(store: self.readStore, revision: transferActivityRevision)
                guard self.canContinue else { return }
                let activityIndex = activity.index
                let activityDelta = try await self.readStore.transferActivityDelta(
                    after: previous?.transferActivityRevision, through: transferActivityRevision)
                guard case let .paths(changedPaths) = activityDelta else {
                    // Legacy/expired history must reset through SDK pagination;
                    // replaying only extant transfer rows misses deleted branches.
                    throw self.providerError(.syncAnchorExpired)
                }
                if self.containerIdentifier == .workingSet {
                    let fromRevision = previous?.revision ?? 0
                    let offset = previous?.offset ?? 0
                    let targetRevision = offset > 0
                        ? previous?.targetRevision ?? current.revision
                        : current.revision
                    if previous?.capabilityRevision == current.capabilityRevision,
                       previous?.transferActivityRevision == current.transferActivityRevision,
                       fromRevision == current.revision, offset == 0 {
                        let finished = self.deliver { observer.finishEnumeratingChanges(
                            upTo: Self.encodeChangeAnchor(current),
                            moreComing: false
                        ) }
                        if finished { try? await self.store.acknowledgeWorkingSetRevision(current.revision) }
                        return
                    }
                    if previous?.capabilityRevision == current.capabilityRevision,
                       fromRevision == current.revision, offset == 0 {
                        // Only badge-affecting transfer activity changed. The
                        // remote-changes query below cannot see it, so
                        // re-publish just the touched items and their ancestor
                        // folders to refresh badges without a full pass.
                        let affected = try await self.transferAffectedItems(paths: changedPaths)
                        if !affected.isEmpty {
                            let locallyComplete = try await BadgeStateCache.shared
                                .locallyCompleteItemIDs(
                                    itemIDs: affected.map(\.id),
                                    store: self.readStore
                                )
                            let creationDates = try await self.readStore.creationDates(itemIDs: affected.map(\.id))
                            let enriched = try await self.enrichingPermissions(affected, rebuildActive: rebuildActive)
                            let pendingNative = try await self.pendingNativeContents(enriched)
                            guard self.canContinue else { return }
                            self.deliver { observer.didUpdate(enriched.map {
                                FileProviderItem.remote(
                                    $0,
                                    rootID: rootID,
                                    supportsWriting: self.supportsWriting,
                                    activity: activityIndex.resolve(relativePath: $0.relativePath, isFolder: $0.isFolder),
                                    nativeContentsPending: pendingNative.contains($0.id),
                                    isLocallyComplete: locallyComplete.contains($0.id),
                                    createdAt: creationDates[$0.id]
                                )
                            }) }
                        }
                        let finished = self.deliver { observer.finishEnumeratingChanges(
                            upTo: Self.encodeChangeAnchor(current),
                            moreComing: false
                        ) }
                        if finished { try? await self.store.acknowledgeWorkingSetRevision(current.revision) }
                        return
                    }
                    let changes = try await self.readStore.remoteChanges(
                        after: fromRevision,
                        through: targetRevision,
                        offset: offset,
                        limit: changePageSize
                    )
                    guard self.canContinue else { return }
                    if !changes.updated.isEmpty {
                        let locallyComplete = try await BadgeStateCache.shared
                            .locallyCompleteItemIDs(
                                itemIDs: changes.updated.map(\.id),
                                store: self.readStore
                            )
                        let creationDates = try await self.readStore.creationDates(itemIDs: changes.updated.map(\.id))
                        let enriched = try await self.enrichingPermissions(changes.updated, rebuildActive: rebuildActive)
                        let pendingNative = try await self.pendingNativeContents(enriched)
                        self.deliver { observer.didUpdate(enriched.filter { !$0.isRoot }.map {
                            FileProviderItem.remote(
                                $0,
                                rootID: rootID,
                                supportsWriting: self.supportsWriting,
                                activity: activityIndex.resolve(relativePath: $0.relativePath, isFolder: $0.isFolder),
                                nativeContentsPending: pendingNative.contains($0.id),
                                isLocallyComplete: locallyComplete.contains($0.id),
                                createdAt: creationDates[$0.id]
                            )
                        }) }
                    }
                    let moreComing = changes.count == changePageSize
                    if !moreComing, !changedPaths.isEmpty {
                        let updatedIDs = Set(changes.updated.map(\.id))
                        let deletedIDs = Set(changes.deletedIDs)
                        let activityItems = try await self.transferAffectedItems(paths: changedPaths)
                            .filter { !updatedIDs.contains($0.id) && !deletedIDs.contains($0.id) }
                        let complete = try await self.readStore.locallyCompleteItemIDs(itemIDs: activityItems.map(\.id))
                        let creationDates = try await self.readStore.creationDates(itemIDs: activityItems.map(\.id))
                        let enriched = try await self.enrichingPermissions(activityItems, rebuildActive: rebuildActive)
                        let pendingNative = try await self.pendingNativeContents(enriched)
                        self.deliver { observer.didUpdate(enriched.map {
                            FileProviderItem.remote($0, rootID: rootID, supportsWriting: self.supportsWriting,
                                activity: activityIndex.resolve(relativePath: $0.relativePath, isFolder: $0.isFolder),
                                nativeContentsPending: pendingNative.contains($0.id),
                                isLocallyComplete: complete.contains($0.id),
                                createdAt: creationDates[$0.id])
                        }) }
                    }
                    if !changes.deletedIDs.isEmpty {
                        let visibleDeletedIDs: [String]
                        if rebuildActive {
                            let unclaimed = try await self.readStore.unclaimedRebuildItemIDs(changes.deletedIDs)
                            let released = try await self.readStore.releasedHiddenRebuildDeletionIDs(changes.deletedIDs)
                            visibleDeletedIDs = changes.deletedIDs.filter { !unclaimed.contains($0) || released.contains($0) }
                        } else {
                            visibleDeletedIDs = changes.deletedIDs
                        }
                        self.deliver { observer.didDeleteItems(
                            withIdentifiers: visibleDeletedIDs.map { NSFileProviderItemIdentifier($0) }
                        ) }
                    }
                    let next = ChangeAnchor(
                        capabilityRevision: current.capabilityRevision,
                        itemCount: current.itemCount,
                        lastSync: current.lastSync,
                        revision: moreComing ? fromRevision : targetRevision,
                        offset: moreComing ? offset + changes.count : 0,
                        targetRevision: moreComing ? targetRevision : nil,
                        transferActivityRevision: moreComing ? decoded.transferActivityRevision : current.transferActivityRevision
                    )
                    let finished = self.deliver { observer.finishEnumeratingChanges(
                        upTo: Self.encodeChangeAnchor(next),
                        moreComing: moreComing
                    ) }
                    // A synchronous invalidation inside finish does not undo
                    // delivery: the observer has already received that anchor.
                    // If invalidation prevented finish from starting, retain
                    // the history needed by the system's actual previous anchor.
                    if finished && !moreComing { try? await self.store.acknowledgeWorkingSetRevision(targetRevision) }
                    return
                }
                let parentID = self.containerIdentifier == .rootContainer
                    ? rootID : self.containerIdentifier.rawValue
                if let container = decoded.directoryContainer,
                   container != self.containerIdentifier.rawValue {
                    throw self.providerError(.syncAnchorExpired)
                }
                let continuingDirectoryPage = decoded.offset > 0
                guard decoded.offset >= 0 else { throw self.providerError(.syncAnchorExpired) }
                if continuingDirectoryPage,
                   (decoded.directoryPageRevision == nil || (decoded.directoryPageRevision ?? -1) < 0
                    || decoded.directoryLastName?.isEmpty != false || decoded.directoryLastID?.isEmpty != false) {
                    // Old OFFSET continuations have no stable ordering key.
                    // Restart them explicitly instead of silently skipping rows.
                    throw self.providerError(.syncAnchorExpired)
                }
                let containerChanged = try await self.readStore.containerHasRemoteChanges(
                    containerID: parentID, after: decoded.revision
                )
                if !containerChanged,
                   previous?.transferActivityRevision == current.transferActivityRevision,
                   previous?.offset == 0 {
                    self.deliver { observer.finishEnumeratingChanges(
                        upTo: Self.encodeChangeAnchor(current),
                        moreComing: false
                    ) }
                    return
                }

                if !containerChanged, previous?.offset == 0 {
                    // Only badge-affecting transfer activity changed.
                    // Re-publish just the children touched by recent transfers
                    // instead of every record in the container; re-listing the
                    // whole page per transfer event made badges in open
                    // folders visibly churn during bulk syncs.
                    let badgeParentID = self.containerIdentifier == .rootContainer
                        ? rootID
                        : self.containerIdentifier.rawValue
                    let affected = try await self.transferAffectedChildren(
                        parentID: badgeParentID, paths: changedPaths
                    )
                    if !affected.isEmpty {
                        let locallyComplete = try await BadgeStateCache.shared
                            .locallyCompleteItemIDs(
                                itemIDs: affected.map(\.id),
                                store: self.readStore
                            )
                        let creationDates = try await self.readStore.creationDates(itemIDs: affected.map(\.id))
                        let enriched = try await self.enrichingPermissions(affected, rebuildActive: rebuildActive)
                        let pendingNative = try await self.pendingNativeContents(enriched)
                        guard self.canContinue else { return }
                        self.deliver { observer.didUpdate(enriched.map {
                            FileProviderItem.remote(
                                $0,
                                rootID: rootID,
                                supportsWriting: self.supportsWriting,
                                activity: activityIndex.resolve(relativePath: $0.relativePath, isFolder: $0.isFolder),
                                nativeContentsPending: pendingNative.contains($0.id),
                                isLocallyComplete: locallyComplete.contains($0.id),
                                createdAt: creationDates[$0.id]
                            )
                        }) }
                    }
                    self.deliver { observer.finishEnumeratingChanges(
                        upTo: Self.encodeChangeAnchor(current),
                        moreComing: false
                    ) }
                    return
                }

                // A presentation update can change the directory's change-log
                // revision while this pass is in flight. Keep traversing the
                // keyset; only a membership/order change expires its cursor.
                let targetRevision = continuingDirectoryPage
                    ? decoded.targetRevision ?? decoded.revision : current.revision
                let page = try await self.readStore.directoryPage(
                    parentID: parentID,
                    afterName: continuingDirectoryPage ? decoded.directoryLastName : nil,
                    afterID: continuingDirectoryPage ? decoded.directoryLastID : nil,
                    revision: continuingDirectoryPage ? decoded.directoryPageRevision : nil,
                    limit: directoryPageSize
                )
                let records = page.items
                guard self.canContinue else { return }
                if !records.isEmpty {
                    let locallyComplete = try await BadgeStateCache.shared.locallyCompleteItemIDs(
                        itemIDs: records.map(\.id),
                        store: self.readStore
                    )
                    let creationDates = try await self.readStore.creationDates(itemIDs: records.map(\.id))
                    let enriched = try await self.enrichingPermissions(records, rebuildActive: rebuildActive)
                    let pendingNative = try await self.pendingNativeContents(enriched)
                    self.deliver { observer.didUpdate(enriched.filter { !$0.isRoot }.map {
                        FileProviderItem.remote(
                            $0,
                            rootID: rootID,
                            supportsWriting: self.supportsWriting,
                            activity: activityIndex.resolve(relativePath: $0.relativePath, isFolder: $0.isFolder),
                            nativeContentsPending: pendingNative.contains($0.id),
                            isLocallyComplete: locallyComplete.contains($0.id),
                            createdAt: creationDates[$0.id]
                        )
                    }) }
                }
                let moreComing = records.count == directoryPageSize
                if !moreComing, !changedPaths.isEmpty {
                    // A transfer can touch an item from an earlier page. Deliver
                    // those final activity states before acknowledging its
                    // watermark, just as the working-set path does.
                    let currentIDs = Set(records.map(\.id))
                    let affected = try await self.transferAffectedChildren(
                        parentID: parentID, paths: changedPaths
                    ).filter { !currentIDs.contains($0.id) }
                    if !affected.isEmpty {
                        let complete = try await BadgeStateCache.shared.locallyCompleteItemIDs(
                            itemIDs: affected.map(\.id), store: self.readStore
                        )
                        let creationDates = try await self.readStore.creationDates(itemIDs: affected.map(\.id))
                        let enriched = try await self.enrichingPermissions(affected, rebuildActive: rebuildActive)
                        let pendingNative = try await self.pendingNativeContents(enriched)
                        guard self.canContinue else { return }
                        self.deliver { observer.didUpdate(enriched.map {
                            FileProviderItem.remote($0, rootID: rootID, supportsWriting: self.supportsWriting,
                                activity: activityIndex.resolve(relativePath: $0.relativePath, isFolder: $0.isFolder),
                                nativeContentsPending: pendingNative.contains($0.id),
                                isLocallyComplete: complete.contains($0.id),
                                createdAt: creationDates[$0.id])
                        }) }
                    }
                }
                let next = ChangeAnchor(
                    capabilityRevision: current.capabilityRevision,
                    itemCount: current.itemCount,
                    lastSync: current.lastSync,
                    revision: moreComing ? decoded.revision : targetRevision,
                    offset: moreComing ? decoded.offset + records.count : 0,
                    targetRevision: moreComing ? targetRevision : nil,
                    transferActivityRevision: moreComing ? decoded.transferActivityRevision : current.transferActivityRevision,
                    directoryContainer: self.containerIdentifier.rawValue,
                    directoryPageRevision: moreComing ? page.revision : nil,
                    directoryLastName: moreComing ? records.last?.name : nil,
                    directoryLastID: moreComing ? records.last?.id : nil
                )
                self.deliver { observer.finishEnumeratingChanges(
                    upTo: Self.encodeChangeAnchor(next),
                    moreComing: moreComing
                ) }
            } catch MetadataStoreError.expiredSyncAnchor {
                self.deliver { observer.finishEnumeratingWithError(self.providerError(.syncAnchorExpired)) }
            } catch {
                self.deliver { observer.finishEnumeratingWithError(fileProviderErrorForExtension(error)) }
            }
        }
        track(task)
    }

    private static let capabilityRevision = 22

    // Only the working-set membership changed. Do not expire every folder's
    // anchor and force another domain-wide directory rescan on this upgrade.
    private var anchorCapabilityRevision: Int {
        containerIdentifier == .workingSet ? 24 : Self.capabilityRevision
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        let completion = UncheckedSendableBox(completionHandler)
        let task = Task { [weak self] in
            guard let self else { completion.value(nil); return }
            guard self.canContinue else { completion.value(nil); return }
            do { try await NASKernelSession.requireCurrentRebuild(catalog: self.readStore, scopeID: self.nativeScopeID, backingStoreIdentity: self.rebuildBackingStoreIdentity) }
            catch { completion.value(nil); return }
            let snapshot = try? await readStore.currentSnapshot()
            guard self.canContinue else { completion.value(nil); return }
            let revision: Int
            do {
                if containerIdentifier == .workingSet {
                    revision = try await store.pinWorkingSetRevision()
                } else { revision = try await readStore.changeRevision() }
            } catch {
                completion.value(nil)
                return
            }
            let transferActivityRevision = try? await readStore.transferActivityRevision()
            let anchor = Self.encodeChangeAnchor(
                ChangeAnchor(
                    capabilityRevision: self.anchorCapabilityRevision,
                    itemCount: snapshot?.items ?? 0,
                    lastSync: snapshot?.lastSync?.timeIntervalSince1970 ?? 0,
                    revision: revision,
                    offset: 0,
                    targetRevision: nil,
                    transferActivityRevision: transferActivityRevision,
                    directoryContainer: self.containerIdentifier == .workingSet ? nil : self.containerIdentifier.rawValue
                )
            )
            // Unlike an invalidated enumeration observer, this completion is
            // still owed to File Provider. Only its non-nil value is gated.
            taskLock.withLock {
                completion.value(!isInvalidated && !Task.isCancelled ? anchor : nil)
            }
        }
        track(task)
    }

    private static func encodeChangeAnchor(_ value: ChangeAnchor) -> NSFileProviderSyncAnchor {
        let data = (try? JSONEncoder().encode(value)) ?? Data()
        return NSFileProviderSyncAnchor(data)
    }

    private static func decodeChangeAnchor(_ anchor: NSFileProviderSyncAnchor) -> ChangeAnchor? {
        try? JSONDecoder().decode(ChangeAnchor.self, from: anchor.rawValue)
    }

    private static let emptyTrashAnchor = NSFileProviderSyncAnchor(Data("bindrive-trash-v1".utf8))

    private struct ChangeAnchor: Codable {
        let capabilityRevision: Int
        let itemCount: Int
        let lastSync: TimeInterval
        let revision: Int
        let offset: Int
        let targetRevision: Int?
        let transferActivityRevision: String?
        let directoryContainer: String?
        let directoryPageRevision: Int?
        let directoryLastName: String?
        let directoryLastID: String?

        init(capabilityRevision: Int, itemCount: Int, lastSync: TimeInterval, revision: Int,
             offset: Int, targetRevision: Int?, transferActivityRevision: String?,
             directoryContainer: String? = nil, directoryPageRevision: Int? = nil,
             directoryLastName: String? = nil, directoryLastID: String? = nil) {
            self.capabilityRevision = capabilityRevision
            self.itemCount = itemCount
            self.lastSync = lastSync
            self.revision = revision
            self.offset = offset
            self.targetRevision = targetRevision
            self.transferActivityRevision = transferActivityRevision
            self.directoryContainer = directoryContainer
            self.directoryPageRevision = directoryPageRevision
            self.directoryLastName = directoryLastName
            self.directoryLastID = directoryLastID
        }
    }

    /// First path component below `containerPath` for every recent transfer,
    /// i.e. the direct children of this container whose own or aggregated
    /// badge state the transfers can change.
    private static func transferAffectedChildNames(
        containerPath: String,
        paths: [String]
    ) -> [String] {
        let prefix = containerPath.isEmpty ? "" : containerPath + "/"
        var names = Set<String>()
        for path in paths {
            guard path.count > prefix.count, path.hasPrefix(prefix) else { continue }
            if let name = path.dropFirst(prefix.count).split(
                separator: "/",
                maxSplits: 1
            ).first {
                names.insert(String(name))
            }
        }
        return names.sorted()
    }

    private func transferAffectedChildren(parentID: String, paths: [String]) async throws -> [RemoteDriveItem] {
        let containerPath = containerIdentifier == .rootContainer
            ? "" : (try await readStore.item(id: parentID)?.relativePath ?? "")
        let names = Self.transferAffectedChildNames(containerPath: containerPath, paths: paths)
        var result: [RemoteDriveItem] = []
        for name in names {
            if let item = try await readStore.item(parentID: parentID, name: name), !item.isRoot {
                result.append(item)
            }
        }
        return result
    }

    /// Every transferred path plus its ancestor folders: the working set shows
    /// items from any container, and a folder aggregates descendant activity.
    private func transferAffectedItems(
        paths: [String]
    ) async throws -> [RemoteDriveItem] {
        var items: [RemoteDriveItem] = []
        for path in TransferActivityDelta.pathsIncludingAncestors(paths) {
            if let record = try await readStore.item(relativePath: path), !record.isRoot {
                items.append(record)
            }
        }
        return items
    }

    private func scheduleNASRefresh() {
        // Finder commonly invalidates the enumerator as soon as the local
        // page is delivered. A refresh belongs to the container, not to that
        // observer: cancelling it here left directories permanently stale.
        let identifier = containerIdentifier.rawValue
        Task { await DirectoryRefreshQueue.shared.enqueue(identifier: identifier) { [self] in
            do {
                if try await refreshNASContainerIfNeeded() {
                    try? await manager?.signalEnumerator(for: containerIdentifier)
                    try? await manager?.signalEnumerator(for: .workingSet)
                }
            } catch {
                // Enumeration remains available from the last complete local
                // snapshot while the NAS or encrypted route is offline.
            }
        } }
    }

    private func refreshNASContainerIfNeeded() async throws -> Bool {
        // Kernel-owned catalogs are advanced by the sync service's change
        // feed. A File Station listing cannot commit to this catalog and
        // would compete with on-demand directory materialization.
        guard let nasService,
              containerIdentifier != .workingSet,
              containerIdentifier != .trashContainer,
              try await store.kernelCatalogOwner() == nil else { return false }

        // The pause action disconnects the File Provider domain; a background
        // refresh that raced with it would still talk to the NAS and write
        // the store while the domain is being torn down. Every other
        // network-touching entry checks the unified pause bit — this one
        // must too.
        // The extension can keep running after the menu-bar app exits. Refresh
        // the entitlement here instead of trusting a possibly stale pause bit,
        // otherwise the first Finder enumeration after expiry may still reach
        // the NAS before the app has had a chance to mark the domain paused.
        guard SyncPauseState.refreshLicenseAccess(), !SyncPauseState.isPaused else {
            return false
        }
        if try await store.rootID() == nil {
            let bootstrap = try await nasService.bootstrapItems()
            try await store.beginRefresh(copyCurrentSnapshot: false)
            try await store.ingestIntoStaging(bootstrap)
            _ = try await store.commitRefresh(
                deltaLink: URL(string: "bindrive-nas://snapshot/\(Date().timeIntervalSince1970)")!,
                rootID: SynologyNASService.rootID,
                changedItems: bootstrap
            )
            return true
        }

        let folder: RemoteDriveItem?
        let parentID: String
        if containerIdentifier == .rootContainer {
            folder = nil
            parentID = SynologyNASService.rootID
        } else {
            guard let record = try await store.item(id: containerIdentifier.rawValue),
                  record.isFolder else {
                throw providerError(.noSuchItem)
            }
            folder = record
            parentID = record.id
        }

        let refreshInterval: TimeInterval = containerIdentifier == .rootContainer
            ? 30 * 60
            : 6 * 60 * 60
        guard try await store.reserveDirectoryRefresh(
            parentID: parentID,
            minInterval: refreshInterval
        ) else { return false }

        do {
            let listingToken = try await store.directoryMutationToken()
            let remoteChildren = try await nasService.listChildren(of: folder).filter {
                !$0.name.contains(".bindrive-partial-") &&
                !$0.name.contains(".bindrive-resumable-")
            }
            let activeTransfers = try await store.activeTransfers(limit: 512)
            let protectedPaths = Set(
                activeTransfers.filter { $0.direction == .upload }.map(\.relativePath)
            )
            let changed = try await store.reconcileRemoteChildrenSnapshot(
                remoteChildren,
                parentID: parentID,
                protectedPaths: protectedPaths,
                listingMutationToken: listingToken
            )
            try await store.finishDirectoryRefresh(parentID: parentID)
            return changed > 0
        } catch {
            try? await store.finishDirectoryRefresh(
                parentID: parentID,
                error: error.localizedDescription
            )
            throw error
        }
    }

    private func providerError(_ code: NSFileProviderError.Code) -> Error {
        NSError(domain: NSFileProviderErrorDomain, code: code.rawValue)
    }
}

/// Keeps Finder navigation responsive while allowing a started directory
/// refresh to finish after Finder releases its enumeration observer.
private actor DirectoryRefreshQueue {
    static let shared = DirectoryRefreshQueue()
    private var running = Set<String>()
    private var queued: [(String, @Sendable () async -> Void)] = []
    private let maximumConcurrent = 2
    private let maximumQueued = 32

    func enqueue(identifier: String, operation: @escaping @Sendable () async -> Void) {
        guard !running.contains(identifier),
              !queued.contains(where: { $0.0 == identifier }),
              queued.count < maximumQueued else { return }
        queued.append((identifier, operation))
        startAvailable()
    }

    private func startAvailable() {
        while running.count < maximumConcurrent, !queued.isEmpty {
            let (identifier, operation) = queued.removeFirst()
            running.insert(identifier)
            Task {
                await operation()
                running.remove(identifier)
                startAvailable()
            }
        }
    }
}
