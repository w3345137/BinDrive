import Foundation
import BinDriveCore

/// Reuses transfer rows only while the underlying read connection is unchanged.
/// Materialization is read afresh: a TTL cache can acknowledge a menu-app change
/// using pre-download state and permanently lose the only badge notification.
actor BadgeStateCache {
    static let shared = BadgeStateCache()
    private let ttl: TimeInterval = 1.5
    private var transfersSnapshot: (store: MetadataStore, version: Int64, capturedAt: Date, records: [TransferRecord])?

    func transfers(store: MetadataStore) async throws -> [TransferRecord] {
        let version = try await store.externalDataVersion()
        if let snapshot = transfersSnapshot,
           snapshot.store === store, snapshot.version == version,
           Date().timeIntervalSince(snapshot.capturedAt) < ttl {
            return snapshot.records
        }
        let records = try await store.transfersForFileProviderBadges(includeCompleted: false)
        transfersSnapshot = (store, version, Date(), records)
        return records
    }

    private var activitySnapshot: (store: MetadataStore, revision: String, records: [TransferRecord], index: FileProviderActivityIndex)?

    func activity(store: MetadataStore, revision: String) async throws -> (records: [TransferRecord], index: FileProviderActivityIndex) {
        if let value = activitySnapshot, value.store === store, value.revision == revision {
            return (value.records, value.index)
        }
        // transfer_current already keeps one latest row per direction/path.
        // Completed rows cannot mask an older failure here and project to idle;
        // completion invalidations come from the durable activity delta. Do not
        // rebuild a dictionary of the entire transfer history on every change.
        let snapshot = try await store.transferActivitySnapshot(includeCompleted: false)
        let index = FileProviderActivityIndex(transfers: snapshot.records)
        activitySnapshot = (store, snapshot.revision, snapshot.records, index)
        return (snapshot.records, index)
    }

    func locallyCompleteItemIDs(itemIDs: [String], store: MetadataStore) async throws -> Set<String> {
        try await store.locallyCompleteItemIDs(itemIDs: itemIDs)
    }

    func invalidate() { transfersSnapshot = nil; activitySnapshot = nil }
}

/// Merges the burst of ancestor-chain enumerator signals emitted while Finder
/// creates, modifies or downloads many items in quick succession. Each unique
/// parent chain is walked at most once per window instead of once per
/// transfer record update.
actor TransferSignalGate {
    private var pending = Set<String>()
    private var flushScheduled = false

    /// Records a parent chain (empty string represents the root) and returns
    /// true for the caller that must schedule the delayed flush.
    func add(_ parentID: String?) -> Bool {
        pending.insert(parentID ?? "")
        guard !flushScheduled else { return false }
        flushScheduled = true
        return true
    }

    func drain() -> Set<String> {
        defer {
            pending.removeAll()
            flushScheduled = false
        }
        return pending
    }
}
