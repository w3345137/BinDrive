@preconcurrency import FileProvider
import CryptoKit
import Foundation
import OSLog
import BinDriveAuth
import BinDriveCore
import BinDriveSyncKernel

/// Late failures/cancellation after a successful native response must not
/// deliver a second completion for the same system request.
final class FileProviderWriteCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var replied = false
    private let callback: (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    init(_ callback: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) { self.callback = callback }
    var hasReplied: Bool { lock.withLock { replied } }
    @discardableResult
    func value(_ item: NSFileProviderItem?, _ fields: NSFileProviderItemFields, _ fetch: Bool, _ error: Error?) -> Bool {
        let first = lock.withLock { () -> Bool in if replied { return false }; replied = true; return true }
        if first { callback(item, fields, fetch, error) }
        return first
    }
}

/// Atomic once-guard for `fetchContents` completion callbacks (OneDrive
/// `completeFetchOnceWithURL:error:source:` parity) so cancellation, timeout,
/// and success can never invoke the system completion handler twice.
final class FileProviderFetchCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var replied = false
    private let callback: (URL?, NSFileProviderItem?, Error?) -> Void
    init(_ callback: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) { self.callback = callback }
    var hasReplied: Bool { lock.withLock { replied } }
    @discardableResult
    func value(_ url: URL?, _ item: NSFileProviderItem?, _ error: Error?) -> Bool {
        let first = lock.withLock { () -> Bool in if replied { return false }; replied = true; return true }
        if first { callback(url, item, error) }
        return first
    }
}

/// Coalesces overlapping `fetchContents` requests for the exact same
/// `(itemID, version)` (e.g. QuickLook + Spotlight + app open) so NAS is only
/// downloaded once; each follower receives its own independent APFS copy.
actor FileProviderFetchFlightCoordinator {
    static let shared = FileProviderFetchFlightCoordinator()

    struct Key: Hashable, Sendable {
        let itemID: String
        let versionKey: String

        static func forRequest(_ record: RemoteDriveItem, rootID: String, requested: Data?, requestID: UUID) throws -> Self {
            let available = FileProviderItem.remote(record, rootID: rootID).itemVersion.contentVersion
            if let requested, requested != available {
                throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.versionNoLongerAvailable.rawValue)
            }
            let tag = record.cTag ?? record.eTag
            return Self(itemID: record.id, versionKey: tag.flatMap { $0.isEmpty ? nil : $0 } ?? requestID.uuidString)
        }
    }

    struct Delivery: Sendable {
        let url: URL
        let outcome: Outcome
    }

    /// One body can serve several Finder requests. Settle it exactly once on
    /// the first accepted delivery, or defer it if every request was cancelled.
    actor Outcome {
        private var remaining: Int
        private let settle: @Sendable (Bool) async -> Void
        init(requests: Int, settle: @escaping @Sendable (Bool) async -> Void) {
            remaining = requests
            self.settle = settle
        }
        func delivered(_ accepted: Bool) async {
            guard remaining > 0 else { return }
            remaining = accepted ? 0 : remaining - 1
            if remaining == 0 { await settle(accepted) }
        }
    }

    struct Waiter {
        let destinationURL: URL
        let continuation: CheckedContinuation<Delivery, Error>
    }

    enum Role {
        case leader
        case follower(Delivery)
    }

    private struct Flight {
        let owner: UUID
        var waiters: [UUID: Waiter] = [:]
        var cancelWhenUnused: (@Sendable () -> Void)?
    }
    private var inFlight: [Key: Flight] = [:]

    func join(key: Key, destinationURL: URL, requestID: UUID = UUID()) async throws -> Role {
        try Task.checkCancellation()
        guard inFlight[key] != nil else {
            inFlight[key] = Flight(owner: requestID)
            return .leader
        }
        let delivery: Delivery = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                inFlight[key]?.waiters[requestID] = Waiter(destinationURL: destinationURL, continuation: continuation)
            }
        } onCancel: {
            Task { await self.removeWaiter(requestID, key: key) }
        }
        return .follower(delivery)
    }

    private func removeWaiter(_ id: UUID, key: Key) {
        guard let waiter = inFlight[key]?.waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: CancellationError())
        if let flight = inFlight[key], flight.waiters.isEmpty { flight.cancelWhenUnused?() }
    }

    func cancelRequest(_ id: UUID, cancelTask: @escaping @Sendable () -> Void) {
        if let key = inFlight.first(where: { $0.value.owner == id && !$0.value.waiters.isEmpty })?.key {
            inFlight[key]?.cancelWhenUnused = cancelTask
        } else {
            cancelTask()
        }
    }

    func finishSuccess(key: Key, sourceURL: URL, settle: @escaping @Sendable (Bool) async -> Void) -> Outcome {
        var copies: [Waiter] = []
        if let flight = inFlight.removeValue(forKey: key) {
            for waiter in flight.waiters.values {
                do {
                    try FileManager.default.copyItem(at: sourceURL, to: waiter.destinationURL)
                    copies.append(waiter)
                } catch {
                    waiter.continuation.resume(throwing: error)
                }
            }
        }
        let outcome = Outcome(requests: 1 + copies.count, settle: settle)
        for waiter in copies {
            waiter.continuation.resume(returning: Delivery(url: waiter.destinationURL, outcome: outcome))
        }
        return outcome
    }

    func finishFailure(key: Key, error: Error) {
        guard let flight = inFlight.removeValue(forKey: key) else { return }
        for waiter in flight.waiters.values {
            waiter.continuation.resume(throwing: error)
        }
    }
}

/// A system lookup can outlive the create callback that requested it. Keep a
/// bounded set of real outstanding calls and retain their evidence for a
/// retry; a timeout must not pretend that an underlying call was cancelled.
final class RebuildSourceResolver: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        let domain, rootPath, parentID, parentPath, ownerRequestID, lookupID: String
    }
    enum Decision {
        case launch(UUID)
        case waiting
        case unavailable
        case ready(RebuildResolvedSource)
    }
    private enum State {
        case pending(UUID)
        case ready(RebuildResolvedSource, TimeInterval)
        case failed(TimeInterval)
    }
    private struct ParentKey: Hashable {
        let domain, rootPath, parentID: String
        init(_ key: Key) { domain = key.domain; rootPath = key.rootPath; parentID = key.parentID }
    }
    private let lock = NSLock()
    private let maximumPending: Int
    private let maximumPerParent: Int
    private let maximumReady: Int
    private let failureTTL: TimeInterval
    private var states: [Key: State] = [:]
    private var pendingCount = 0
    private var pendingByParent: [ParentKey: Int] = [:]
    private var eventCounts: [String: Int] = [:]

    init(maximumPending: Int = 8, maximumReady: Int = 1024, failureTTL: TimeInterval = 2, maximumPerParent: Int? = nil) {
        let perParent = maximumPerParent ?? maximumPending
        precondition(maximumPending > 0 && maximumReady > 0 && failureTTL > 0 && perParent > 0 && perParent <= maximumPending)
        self.maximumPending = maximumPending; self.maximumPerParent = perParent; self.maximumReady = maximumReady; self.failureTTL = failureTTL
    }

    func prepare(_ key: Key, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Decision {
        lock.withLock {
            states = states.filter { _, state in
                switch state { case .pending: return true; case .ready(_, let until), .failed(let until): return until > now }
            }
            if let state = states[key] {
                switch state {
                case .pending: return .waiting
                case .failed: return .unavailable
                case .ready(let proof, _): return .ready(proof)
                }
            }
            let parent = ParentKey(key)
            guard pendingCount < maximumPending, pendingByParent[parent, default: 0] < maximumPerParent else { return .waiting }
            let token = UUID(); states[key] = .pending(token); pendingCount += 1
            pendingByParent[parent, default: 0] += 1
            return .launch(token)
        }
    }

    func finish(_ key: Key, token: UUID, proof: RebuildResolvedSource?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            guard case .pending(let current) = states[key], current == token else { return }
            pendingCount -= 1
            let parent = ParentKey(key), remaining = pendingByParent[parent, default: 0] - 1
            if remaining == 0 { pendingByParent.removeValue(forKey: parent) } else { pendingByParent[parent] = remaining }
            let settled = states.compactMap { (key, state) -> (Key, TimeInterval)? in
                switch state { case .ready(_, let until), .failed(let until): return (key, until); case .pending: return nil }
            }
            if settled.count >= maximumReady, let oldest = settled.min(by: { $0.1 < $1.1 }) { states.removeValue(forKey: oldest.0) }
            if let proof, proof.requestID == key.lookupID, proof.parentID == key.parentID {
                states[key] = .ready(proof, now + 300)
            } else { states[key] = .failed(now + failureTTL) }
        }
    }

    func invalidateReady(_ key: Key) {
        lock.withLock { if case .ready = states[key] { states.removeValue(forKey: key) } }
    }

    /// Aggregate diagnostics without recording filenames or flooding logs
    /// during a large import.
    func sampledCount(_ event: String) -> Int? {
        lock.withLock {
            let count = eventCounts[event, default: 0] + 1; eventCounts[event] = count
            return count <= 8 || count.isMultiple(of: 1000) ? count : nil
        }
    }
}

/// The internal temporary-ID spelling is not a public contract. General
/// existing-file use is enabled only after two distinct system URL answers in
/// this process corroborate it; any contradiction fences the entire scope.
final class RebuildTemporaryIDCorrelation<Value: Hashable & Sendable>: @unchecked Sendable {
    struct Key: Hashable, Sendable { let domain, rootPath: String }
    private struct Evidence { var matched = Set<Value>(); var contradicted = false }
    private let lock = NSLock()
    private var scopes: [Key: Evidence] = [:]
    func record(key: Key, requestID: Value, actualID: Value) {
        lock.withLock {
            if scopes[key] == nil, scopes.count >= 16 { return }
            var value = scopes[key] ?? Evidence()
            if requestID == actualID { if value.matched.count < 8 { value.matched.insert(requestID) } }
            else { value.contradicted = true }
            scopes[key] = value
        }
    }
    func allowsExisting(key: Key) -> Bool {
        lock.withLock { guard let value = scopes[key] else { return false }; return !value.contradicted && value.matched.count >= 2 }
    }
}
typealias RebuildDocumentIDCorrelation = RebuildTemporaryIDCorrelation<UInt32>
typealias RebuildDirectoryIDCorrelation = RebuildTemporaryIDCorrelation<UInt64>

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderIncrementalContentFetching, NSFileProviderCustomAction, @unchecked Sendable {
    private static let reconciliationLog = Logger(subsystem: "com.workbuddy.bindrive", category: "Reconciliation")
    private static let rebuildSourceResolver = RebuildSourceResolver(maximumPerParent: 2)
    // Local reviewed-orphan evidence must not compete with system calls that
    // cannot be cancelled and may never call back. Both pools remain bounded.
    private static let rebuildReviewedOrphanResolver = RebuildSourceResolver(maximumPending: 8, maximumReady: 4096, failureTTL: 30)
    private static let rebuildDocumentCorrelation = RebuildDocumentIDCorrelation()
    private static let rebuildDirectoryCorrelation = RebuildDirectoryIDCorrelation()
    private let domain: NSFileProviderDomain
    private let store: MetadataStore?
    private let presentationStore: MetadataStore?
    private let workingSetStore: MetadataStore?
    private let rootPresentationStore: MetadataStore?
    private let nasService: SynologyNASService?
    private let manager: NSFileProviderManager?
    private let transferSignalGate = TransferSignalGate()
    private let localRootLock = NSLock()
    private var cachedLocalRoot: URL?
    private var cachedRootActivity: FileProviderActivityState = .idle
    private var refreshingRootActivity = false
    private var rootActivityRefreshedAt = Date.distantPast

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        store = try? MetadataStore(databaseURL: BinDrivePaths.metadataDatabaseURL(
            domainIdentifier: BinDrivePaths.nasDomainIdentifier
        ))
        let databaseURL = try? BinDrivePaths.metadataDatabaseURL()
        presentationStore = databaseURL.flatMap { try? MetadataStore(databaseURL: $0, readOnly: true) }
        workingSetStore = databaseURL.flatMap { try? MetadataStore(databaseURL: $0, readOnly: true) }
        rootPresentationStore = databaseURL.flatMap { try? MetadataStore(databaseURL: $0, readOnly: true) }
        nasService = try? SynologyNASService.makeConfigured()
        manager = NSFileProviderManager(for: domain)
        super.init()
        Self.reconciliationLog.notice("provider initialized writer=\(self.store != nil) presentation=\(self.presentationStore != nil) workingSet=\(self.workingSetStore != nil) service=\(self.nasService != nil)")
    }

    func invalidate() {}

    func importDidFinish(completionHandler: @escaping () -> Void) {
        let completion = UncheckedSendableBox(completionHandler)
        Task {
            defer {
                BinDriveDarwinSignal.post(.materializedChanged)
                completion.value()
            }
            guard let store else { return }
            do {
                try await NASKernelSession.noteReimportFinished(catalog: store, scopeID: nasService?.newFileScopeID, backingStoreIdentity: domain.backingStoreIdentity)
            } catch {
                Self.reconciliationLog.error("reimport completion remains unrecorded: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func materializedItemsDidChange(completionHandler: @escaping () -> Void) {
        BinDriveDarwinSignal.post(.materializedChanged)
        completionHandler()
    }

    func pendingItemsDidChange(completionHandler: @escaping () -> Void) {
        BinDriveDarwinSignal.post(.pendingChanged)
        completionHandler()
    }

    private func missingIndexedItemError(store: MetadataStore, identifier: String) async throws -> Error {
        let rebuildActive = try await store.rebuildCatalogContext() != nil
        let verifiedDeletion = try await store.hasCommittedDeletion(itemID: identifier)
        return NASProviderErrorPolicy.missingCatalogItem(rebuildActive: rebuildActive, hasVerifiedTombstone: verifiedDeletion)
    }

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let completion = UncheckedSendableBox(completionHandler)
        if identifier == .rootContainer {
            // Finder's domain discovery has a short root-item deadline. Never
            // queue the domain identity behind per-file presentation or sync
            // work: a timeout removes the entire cloud UI, not just one badge.
            let activity = localRootLock.withLock { cachedRootActivity }
            completion.value(FileProviderItem.root(domainName: domain.displayName, activity: activity), nil)
            progress.completedUnitCount = 1
            refreshRootActivity()
            return progress
        } else if identifier == .trashContainer {
            completion.value(FileProviderItem.trash(), nil)
            progress.completedUnitCount = 1
        } else {
            guard let store = presentationStore ?? store else {
                completion.value(nil, providerError(.notAuthenticated))
                return progress
            }
            let task = Task {
                do {
                    try await NASKernelSession.requireCurrentRebuild(catalog: store, scopeID: nasService?.newFileScopeID, backingStoreIdentity: domain.backingStoreIdentity)
                    if identifier.rawValue.hasPrefix(RebuildProvisionalStore.providerIDPrefix) {
                        do {
                            let journal = try await NASKernelSession.openProvisionalJournal(catalog: store, scopeID: nasService?.newFileScopeID,
                                domainID: domain.identifier.rawValue, backingStoreIdentity: domain.backingStoreIdentity)
                            guard let reserved = try await journal.reservation(provisionalID: identifier.rawValue) else {
                                throw KernelError.notReady
                            }
                            let item = try RebuildProvisionalItem(reservation: reserved)
                            try await journal.preparePresentation(requestID: reserved.requestID,
                                contentVersion: item.itemVersion.contentVersion, metadataVersion: item.itemVersion.metadataVersion)
                            completion.value(item, nil)
                            progress.completedUnitCount = 1
                            return
                        } catch let error as KernelError where error == .busy || error == .notReady {
                            // Missing or temporarily locked rebuild state is not
                            // proof that Finder should delete the local item.
                            throw NASProviderErrorPolicy.missingCatalogItem(rebuildActive: true)
                        }
                    }
                    guard let rootID = try await store.rootID() else { throw NASProviderErrorPolicy.map(KernelError.notReady) }
                    guard let record = try await store.item(id: identifier.rawValue) else {
                        if let count = Self.rebuildSourceResolver.sampledCount("itemMetadataMissing") {
                            Self.reconciliationLog.notice("item lookup event=missing count=\(count, privacy: .public)")
                        }
                        throw try await self.missingIndexedItemError(store: store, identifier: identifier.rawValue)
                    }
                    if try await store.unclaimedRebuildItemIDs([record.id]).isEmpty == false {
                        // A response already prepared for this exact catalog
                        // owner may be queried directly by File Provider while
                        // it accepts the callback. Enumeration still hides it
                        // until a later system identity observation confirms it.
                        let owner = try await store.kernelCatalogOwner()
                        let context = try await store.rebuildCatalogContext()
                        let prepared: PreparedRebuildNativeResponse?
                        if let owner, let context, owner.domainID == domain.identifier.rawValue,
                           owner.scopeID == nasService?.newFileScopeID {
                            prepared = try await store.preparedRebuildNativeResponse(itemID: record.id, context: context, owner: owner)
                        } else { prepared = nil }
                        guard prepared?.itemID == record.id, prepared?.isFolder == record.isFolder else {
                            if let count = Self.rebuildSourceResolver.sampledCount("itemMetadataUnclaimed") {
                                Self.reconciliationLog.notice("item lookup event=unclaimed count=\(count, privacy: .public) folder=\(record.isFolder, privacy: .public)")
                            }
                            throw NASProviderErrorPolicy.map(KernelError.notReady)
                        }
                    }
                    let revision = try await store.transferActivityRevision()
                    let activity = try await BadgeStateCache.shared.activity(store: store, revision: revision)
                    let locallyComplete = try await BadgeStateCache.shared.locallyCompleteItemIDs(
                            itemIDs: [record.id],
                            store: store
                        ).contains(record.id)
                    let createdAt = (try? await store.creationDates(itemIDs: [record.id]))?[record.id]
                    let permissions = (try? await store.itemPermissions(itemIDs: [record.id]))?[record.id]
                    let nativePending: Bool
                    if let nasService {
                        nativePending = try await store.needsNativeContentConfirmation(scopeID: nasService.newFileScopeID, item: record)
                    } else { nativePending = false }
                    completion.value(
                        FileProviderItem.remote(
                            record,
                            rootID: rootID,
                            activity: activity.index.resolve(relativePath: record.relativePath, isFolder: record.isFolder),
                            nativeContentsPending: nativePending,
                            isLocallyComplete: locallyComplete,
                            createdAt: createdAt,
                            permissions: permissions
                        ),
                        nil
                    )
                    progress.completedUnitCount = 1
                } catch {
                    completion.value(nil, error)
                }
            }
            progress.cancellationHandler = { task.cancel() }
            return progress
        }
        return progress
    }

    private func refreshRootActivity() {
        guard let rootPresentationStore else { return }
        let admitted = localRootLock.withLock {
            guard !refreshingRootActivity,
                  Date().timeIntervalSince(rootActivityRefreshedAt) >= 1 else { return false }
            refreshingRootActivity = true
            return true
        }
        guard admitted else { return }
        Task { [self] in
            defer {
                localRootLock.withLock {
                    refreshingRootActivity = false
                    rootActivityRefreshedAt = Date()
                }
            }
            do {
                let snapshot = try await rootPresentationStore.transferActivitySnapshot(includeCompleted: false)
                let activity = FileProviderActivityIndex(transfers: snapshot.records)
                    .resolve(relativePath: "", isFolder: true)
                let changed = localRootLock.withLock {
                    let changed = cachedRootActivity != activity
                    cachedRootActivity = activity
                    return changed
                }
                if changed { manager?.signalEnumerator(for: .rootContainer, completionHandler: { _ in }) }
            } catch {
                Self.reconciliationLog.error("root activity refresh deferred; domain identity remains available")
            }
        }
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        fetchContent(for: itemIdentifier, version: requestedVersion,
                     existingContents: nil, existingVersion: nil,
                     request: request, completionHandler: completionHandler)
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        usingExistingContentsAt existingContents: URL,
        existingVersion: NSFileProviderItemVersion,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        fetchContent(for: itemIdentifier, version: requestedVersion,
                     existingContents: existingContents, existingVersion: existingVersion,
                     request: request, completionHandler: completionHandler)
    }

    static let kernelSessionOpenRetryDelays: [Duration] = [
        .milliseconds(500), .milliseconds(1_500), .milliseconds(3_000), .milliseconds(5_000)
    ]

    private static func openKernelSessionForDownload(
        store: MetadataStore,
        scopeID: String
    ) async throws -> NASKernelSession {
        let retryDelays = kernelSessionOpenRetryDelays
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await NASKernelSession.open(catalog: store, scopeID: scopeID, role: .nativeCallback)
            } catch NASServiceError.retry where attempt < retryDelays.count {
                let delay = retryDelays[attempt]
                attempt += 1
                NSLog("BinDrive kernel session open transient retry=%d", attempt)
                try await Task.sleep(for: delay)
            }
        }
    }

    private func fetchContent(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        existingContents: URL?, existingVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        FileOperationProgress.configureDownload(progress, totalBytes: 1)
        let progressBox = UncheckedSendableBox(progress)
        let completion = FileProviderFetchCompletion(completionHandler)
        guard let store else {
            completion.value(nil, nil, providerError(.notAuthenticated))
            return progress
        }
        let fetchRequestID = UUID()
        let requestedContentVersion = requestedVersion?.contentVersion
        let existingContentVersion = existingVersion?.contentVersion
        let task = Task {
            var destination: URL?
            var flightKey: FileProviderFetchFlightCoordinator.Key?
            var isFlightLeader = false
            var kernelDownload: NASKernelDownloadReady?
            var kernelDownloadSession: NASKernelSession?
            var admissionAcquired = false
            var transferID: String?
            var hydrationAttempt: HydrationAttempt?
            var stage = "准备下载"
            let requestStarted = Date()
            var requestSource = DownloadRequestSource.unknown
            do {
                try await requireReadAccess()
                guard let rootID = try await store.rootID() else { throw NASProviderErrorPolicy.map(KernelError.notReady) }
                guard let indexedRecord = try await store.item(id: itemIdentifier.rawValue) else {
                    throw try await self.missingIndexedItemError(store: store, identifier: itemIdentifier.rawValue)
                }
                guard !indexedRecord.isFolder else { throw providerError(.cannotSynchronize) }
                // Cached system requests can outlive the enumeration that hid these files.
                if NASUploadPolicy.keepsLocalOnly(name: indexedRecord.name, isFolder: false) {
                    completion.value(nil, nil, providerError(.excludedFromSync))
                    return
                }
                guard try await store.unclaimedRebuildItemIDs([indexedRecord.id]).isEmpty else {
                    throw NASProviderErrorPolicy.map(KernelError.notReady)
                }
                requestSource = DownloadRequestSource.classify(isSystem: request.isSystemRequest,
                    isFileViewer: request.isFileViewerRequest, keepDownloaded: indexedRecord.availabilityPolicy == .keepDownloaded)
                stage = "准备对象版本"
                var openedKernelSession: NASKernelSession?
                let record: RemoteDriveItem
                if indexedRecord.eTag?.hasPrefix("nas-observed-") == true,
                   try SyncWriterFence.production().state().mode == .kernel {
                    guard let nasService else { throw providerError(.notAuthenticated) }
                    if let requestedContentVersion {
                        guard requestedContentVersion == FileProviderItem.remote(indexedRecord, rootID: rootID).itemVersion.contentVersion else {
                            throw providerError(.versionNoLongerAvailable)
                        }
                    }
                    let root = try await localGenerationRoot()
                    let scoped = root.startAccessingSecurityScopedResource()
                    defer { if scoped { root.stopAccessingSecurityScopedResource() } }
                    let kernel = try await Self.openKernelSessionForDownload(store: store, scopeID: nasService.newFileScopeID)
                    openedKernelSession = kernel
                    let verified = try await kernel.prepareNamespaceObject(nativeID: indexedRecord.id, root: root)
                    await signalTransferState(for: verified)
                    record = verified
                } else {
                    record = indexedRecord
                }
                guard let manager else { throw providerError(.notAuthenticated) }
                // A cosmetic URL lookup must not hold a download slot forever
                // while fileproviderd is itself waiting for this fetch callback.
                stage = "查询显示路径"
                let visibleURL: URL? = try? await BoundedValueCallback<URL>.wait(seconds: 2) {
                    manager.getUserVisibleURL(for: itemIdentifier, completionHandler: $0)
                }
                try Task.checkCancellation()
                if visibleURL == nil { NSLog("BinDrive download continues without optional visible URL item=%@", record.id) }
                // Stale package-clone placeholders (a local directory standing in
                // for a remote `.pkgf` tar file) can never be satisfied; purge the
                // placeholder instead of downloading bytes macOS cannot use.
                if let visibleURL,
                   ZombieCloneRepair.shouldPurgePlaceholder(
                       remoteIsFolder: record.isFolder,
                       localIsDirectory: ZombieCloneRepair.localIsDirectory(visibleURL)
                   ) {
                    NSLog(
                        "BinDrive purging stale package-clone placeholder for %@",
                        record.relativePath
                    )
                    throw providerError(.noSuchItem)
                }
                requestSource = DownloadRequestSource.classify(
                    isSystem: request.isSystemRequest,
                    isFileViewer: request.isFileViewerRequest,
                    keepDownloaded: record.availabilityPolicy == .keepDownloaded
                )
                NSLog("BinDrive fetch request item=%@ source=%@ system=%d viewer=%d executable=%@",
                      record.id, requestSource.rawValue, request.isSystemRequest ? 1 : 0,
                      request.isFileViewerRequest ? 1 : 0,
                      request.requestingExecutable?.lastPathComponent ?? "unknown")
                stage = "等待下载名额"
                FileOperationProgress.configureDownload(
                    progress,
                    totalBytes: record.size,
                    fileURL: visibleURL
                )
                let temporary = try manager.temporaryDirectoryURL()
                    .appendingPathComponent("bindrive-\(UUID().uuidString)")
                destination = temporary
                try Task.checkCancellation()
                let contentVersion = FileProviderItem.remote(record, rootID: rootID).itemVersion.contentVersion
                // Finder gets the same current catalog metadata as directory enumeration.
                // A kernel receipt authenticates the bytes, not the current local pin policy.
                func deliveryItem(nativeResponseReady: Bool) async throws -> FileProviderItem {
                    guard let current = try await store.item(id: record.id), !current.isDeleted else {
                        throw try await self.missingIndexedItemError(store: store, identifier: record.id)
                    }
                    let item = try await self.makeFileProviderItem(current, rootID: rootID, nativeResponseReady: nativeResponseReady)
                    guard item.itemVersion.contentVersion == contentVersion else { throw providerError(.versionNoLongerAvailable) }
                    return item
                }
                let key = try FileProviderFetchFlightCoordinator.Key.forRequest(record, rootID: rootID, requested: requestedContentVersion, requestID: fetchRequestID)
                let role = try await FileProviderFetchFlightCoordinator.shared.join(key: key, destinationURL: temporary, requestID: fetchRequestID)
                if case .follower(let delivery) = role {
                    do {
                        try Task.checkCancellation()
                        let item = try await deliveryItem(nativeResponseReady: false)
                        let accepted = completion.value(delivery.url, item, nil)
                        if accepted { FileOperationProgress.completeDownload(progress, totalBytes: record.size) }
                        else { try? FileManager.default.removeItem(at: delivery.url) }
                        await delivery.outcome.delivered(accepted)
                    } catch {
                        await delivery.outcome.delivered(false)
                        throw error
                    }
                    return
                }
                flightKey = key
                isFlightLeader = true
                stage = "等待下载名额"
                NSLog("BinDrive download admission item=%@ source=%@", record.id, requestSource.rawValue)
                try await DownloadAdmissionController.shared.acquire(userInitiated:
                    DownloadRequestSource.isForeground(isSystem: request.isSystemRequest,
                        isFileViewer: request.isFileViewerRequest,
                        keepDownloaded: record.availabilityPolicy == .keepDownloaded,
                        executable: request.requestingExecutable?.lastPathComponent),
                    deferBackgroundWhenBusy: true)
                admissionAcquired = true
                var stageStart = Date()
                var stages: [String] = []
                func markStage(_ name: String) {
                    let end = Date()
                    stages.append("\(name)=\(String(format: "%.3f", end.timeIntervalSince(stageStart)))")
                    stageStart = end
                }
                transferID = try? await store.startTransfer(
                    direction: .download,
                    relativePath: record.relativePath,
                    totalBytes: record.size,
                    requestSource: requestSource
                )
                let activeTransferID = transferID
                hydrationAttempt = try await store.beginHydrationAttempt(for: record)
                let activeHydrationAttempt = hydrationAttempt
                if let activeHydrationAttempt {
                    await HydrationProgressCoalescer.shared.begin(attempt: activeHydrationAttempt)
                }
                let progressGate = TransferProgressGate()
                let reportProgress: @Sendable (Int64, Int64) -> Void = { completedBytes, totalBytes in
                    guard progressGate.shouldReport(bytes: completedBytes, total: record.size) else { return }
                    FileOperationProgress.updateDownload(
                        progressBox.value,
                        completedBytes: completedBytes,
                        totalBytes: totalBytes > 0 ? totalBytes : record.size
                    )
                    Task {
                        if let activeHydrationAttempt {
                            await HydrationProgressCoalescer.shared.report(
                                attempt: activeHydrationAttempt, bytes: completedBytes, store: store)
                        }
                        if let transferID = activeTransferID {
                            try? await store.updateTransfer(
                                id: transferID,
                                transferredBytes: completedBytes,
                                totalBytes: record.size
                            )
                        }
                    }
                }
                markStage("state")
                guard let nasService else { throw providerError(.notAuthenticated) }
                var reused = false
                let kernelProjection = try await store.kernelCatalogProjection(itemID: record.id)
                let kernelObject = try await store.kernelObject(itemID: record.id)
                if kernelProjection != nil || kernelObject != nil {
                    stage = "内核指定版本下载"
                    let kernel: NASKernelSession
                    if let existing = openedKernelSession {
                        kernel = existing
                    } else {
                        kernel = try await Self.openKernelSessionForDownload(store: store, scopeID: nasService.newFileScopeID)
                    }
                    kernelDownload = try await NASContentDownloadAdmission.$foreground.withValue(
                        DownloadRequestSource.isForeground(isSystem: request.isSystemRequest,
                            isFileViewer: request.isFileViewerRequest,
                            keepDownloaded: record.availabilityPolicy == .keepDownloaded,
                            executable: request.requestingExecutable?.lastPathComponent)) {
                        try await NASContentDownloadAdmission.$deferBackgroundWhenBusy.withValue(record.availabilityPolicy == .keepDownloaded) {
                            try await kernel.downloadResponse(record, to: temporary, progress: reportProgress)
                        }
                    }
                    kernelDownloadSession = kernel
                    reportProgress(record.size, record.size)
                    markStage("kernelVerifiedContent")
                } else {
                stage = "下载前版本校验"
                guard let fresh = try await nasService.itemAtExactPath(relativePath: record.relativePath) else {
                    throw providerError(.noSuchItem)
                }
                guard fresh.hasSameRemoteVersion(as: record), fresh.cTag == record.cTag,
                      fresh.size == record.size else { throw providerError(.versionNoLongerAvailable) }
                markStage("preflight")
                stage = "传输文件正文"
                if let existingContents, let existingContentVersion, record.contentFingerprint != nil,
                   let size = try? existingContents.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                   let hash = try? SynologyNASService.fileMD5(existingContents) {
                    let currentVersion = FileProviderItem.remote(record, rootID: rootID).itemVersion.contentVersion
                    if FileProviderItem.canReuseExistingContent(
                        existingVersion: existingContentVersion, currentVersion: currentVersion,
                        expectedMD5: record.contentFingerprint, actualMD5: hash,
                        expectedSize: record.size, actualSize: Int64(size)
                    ) {
                        // The framework owns its supplied URL. Return a separate
                        // temporary copy and run the same server-hash verification
                        // below as a network download before accepting the bytes.
                        try FileManager.default.copyItem(at: existingContents, to: temporary)
                        reportProgress(record.size, record.size)
                        reused = true
                        NSLog("BinDrive verified existing content candidate %@", record.id)
                    }
                }
                if !reused {
                    try await nasService.download(item: record, to: temporary, progressHandler: reportProgress)
                }
                markStage("body")
                stage = "本地完整性校验"
                let values = try temporary.resourceValues(forKeys: [.fileSizeKey])
                guard Int64(values.fileSize ?? -1) == record.size else {
                    throw FileProviderRuntimeError.downloadSizeMismatch(
                        expected: record.size,
                        actual: Int64(values.fileSize ?? -1)
                    )
                }
                let downloadedHash = try SynologyNASService.fileMD5(temporary)
                markStage("localHash")
                stage = "远端哈希校验"
                let serverHash = try await nasService.serverMD5(item: fresh)
                markStage("serverHash")
                stage = "下载后版本校验"
                guard downloadedHash == serverHash,
                      let afterDownload = try await nasService.itemAtExactPath(relativePath: record.relativePath),
                      afterDownload.hasSameRemoteVersion(as: fresh), afterDownload.cTag == fresh.cTag,
                      afterDownload.size == fresh.size else { throw providerError(.versionNoLongerAvailable) }
                markStage("postflight")
                stage = "提交下载状态"
                try await store.recordContentFingerprint(for: record, hash: downloadedHash)
                if requestedContentVersion != nil, let expectedHash = record.contentFingerprint, expectedHash != downloadedHash {
                    await signalTransferState(for: record)
                    throw providerError(.versionNoLongerAvailable)
                }
                }
                try Task.checkCancellation()
                stage = "向 Finder 交付文件"
                let deliveredItem = try await deliveryItem(nativeResponseReady: kernelDownload != nil)
                try Task.checkCancellation()
                await DownloadAdmissionController.shared.finish(error: nil)
                admissionAcquired = false
                markStage("ready")
                NSLog("BinDrive download timing bytes=%lld reused=%d %@", record.size, reused ? 1 : 0, stages.joined(separator: " "))
                let result = await FileProviderFetchFlightCoordinator.shared.finishSuccess(key: key, sourceURL: temporary) {
                    [kernelDownload, kernelDownloadSession, size = record.size] accepted in
                    if accepted {
                        if let activeHydrationAttempt {
                            await HydrationProgressCoalescer.shared.complete(attempt: activeHydrationAttempt, bytes: size, store: store)
                        }
                        if let activeTransferID { try? await store.completeTransfer(id: activeTransferID, transferredBytes: size) }
                        if let kernelDownload, let kernelDownloadSession { try? await kernelDownloadSession.delivered(kernelDownload) }
                    } else {
                        if let activeHydrationAttempt { await HydrationProgressCoalescer.shared.deferAttempt(activeHydrationAttempt, store: store) }
                        if let activeTransferID { try? await store.failTransfer(id: activeTransferID, error: CancellationError()) }
                    }
                }
                isFlightLeader = false
                let accepted = completion.value(temporary, deliveredItem, nil)
                if accepted { FileOperationProgress.completeDownload(progress, totalBytes: record.size) }
                else { try? FileManager.default.removeItem(at: temporary) }
                await result.delivered(accepted)
            } catch {
                if isFlightLeader, let flightKey {
                    await FileProviderFetchFlightCoordinator.shared.finishFailure(key: flightKey, error: error)
                    isFlightLeader = false
                }
                if error is NASBackgroundDownloadDeferred || error is DownloadAdmissionDeferred {
                    if error is DownloadAdmissionDeferred { try? await Task.sleep(for: .milliseconds(250)) }
                    // Yield the system fetch job. A healthy but occupied body
                    // lane is not a failed file or a disconnected NAS.
                    if admissionAcquired { await DownloadAdmissionController.shared.finish(error: CancellationError()) }
                    if let destination { try? FileManager.default.removeItem(at: destination) }
                    if let hydrationAttempt { await HydrationProgressCoalescer.shared.deferAttempt(hydrationAttempt, store: store) }
                    if let transferID { try? await store.failTransfer(id: transferID, error: CancellationError()) }
                    NSLog("BinDrive background content deferred before HTTP; system fetch job released")
                    completion.value(nil, nil, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                    return
                }
                let failure = error as NSError
                NSLog("BinDrive fetch failed transfer=%@ source=%@ stage=%@ domain=%@ code=%ld elapsed=%.3f",
                      transferID ?? "not-started", requestSource.rawValue, stage,
                      failure.domain, failure.code, Date().timeIntervalSince(requestStarted))
                if admissionAcquired {
                    await DownloadAdmissionController.shared.finish(error: error)
                    admissionAcquired = false
                }
                if let destination { try? FileManager.default.removeItem(at: destination) }
                let mapped = fileProviderErrorForExtension(error) as NSError
                let waiting = NASProviderErrorPolicy.downloadWaitsForConnection(mapped)
                let cancelled = NASProviderErrorPolicy.downloadWasCancelled(mapped)
                if let hydrationAttempt {
                    if waiting || cancelled {
                        await HydrationProgressCoalescer.shared.deferAttempt(hydrationAttempt, store: store)
                    } else {
                        await HydrationProgressCoalescer.shared.fail(attempt: hydrationAttempt, error: error.localizedDescription, store: store)
                    }
                }
                if let transferID {
                    if waiting {
                        try? await store.deferDownloadTransfer(id: transferID, reason: error.localizedDescription)
                    } else if cancelled {
                        try? await store.failTransfer(id: transferID, error: mapped)
                    } else {
                        try? await store.failTransfer(id: transferID, error: "\(stage)失败：\(error.localizedDescription)")
                    }
                }
                if !waiting && !cancelled, let record = try? await store.item(id: itemIdentifier.rawValue) {
                    await signalTransferState(for: record)
                }
                if case SynologyNASError.versionConflict = error {
                    completion.value(nil, nil, providerError(.versionNoLongerAvailable))
                } else {
                    completion.value(nil, nil, fileProviderErrorForExtension(error))
                }
            }
        }
        progress.cancellationHandler = {
            guard completion.value(nil, nil, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)) else { return }
            Task { await FileProviderFetchFlightCoordinator.shared.cancelRequest(fetchRequestID) { task.cancel() } }
        }
        return progress
    }

    /// End the native callback before asking File Provider to resolve its
    /// request ID. The actual system call remains counted until its callback
    /// arrives, even if Finder retries or the system takes a long time.
    private func rebuildResolvedSource(manager: NSFileProviderManager, root: URL, parentID: String, parentPath: String,
                                       ownerRequestID: String, lookupID: String, fields: NSFileProviderItemFields,
                                       completion: FileProviderWriteCompletion, kernel: NASKernelSession,
                                       allowReviewedOrphanFallback: Bool = false, hasContents: Bool = false,
                                       reviewedDirectoryName: String? = nil) async -> RebuildResolvedSource? {
        let key = RebuildSourceResolver.Key(domain: domain.identifier.rawValue, rootPath: root.standardizedFileURL.path,
            parentID: parentID, parentPath: parentPath, ownerRequestID: ownerRequestID, lookupID: lookupID)
        if let name = reviewedDirectoryName, lookupID == ownerRequestID {
            let correlationKey = RebuildDirectoryIDCorrelation.Key(domain: key.domain, rootPath: key.rootPath)
            if Self.rebuildDirectoryCorrelation.allowsExisting(key: correlationKey),
               let proof = try? await kernel.resolveApprovedExistingDirectory(requestID: lookupID, parentID: parentID, expectedName: name, root: root),
               Self.rebuildDirectoryCorrelation.allowsExisting(key: correlationKey) { return proof }
        }
        let documentCorrelationKey = RebuildDocumentIDCorrelation.Key(domain: key.domain, rootPath: key.rootPath)
        if allowReviewedOrphanFallback, lookupID == ownerRequestID,
           !hasContents || Self.rebuildDocumentCorrelation.allowsExisting(key: documentCorrelationKey) {
            let reviewed = Self.rebuildReviewedOrphanResolver
            var decision = reviewed.prepare(key)
            if case .ready(let proof) = decision {
                let current = LocalInventory.inspect(root: root, relativePath: proof.local.path)
                if proof.matches(requestID: lookupID, parentID: parentID, root: root, relativePath: proof.local.path, current: current) {
                    if let count = reviewed.sampledCount("orphanCacheHit") {
                        Self.reconciliationLog.notice("deferred source event=orphanCacheHit count=\(count, privacy: .public)")
                    }
                    return proof
                }
                reviewed.invalidateReady(key)
                decision = reviewed.prepare(key)
            }
            if case .launch(let token) = decision {
                // The local scan does not need the system to resolve the
                // request's own URL. Keep this genuine callback open while a
                // bounded lookup independently verifies the claimed parent.
                let proof: RebuildResolvedSource?
                do {
                    let correlationKey = RebuildDocumentIDCorrelation.Key(domain: key.domain, rootPath: key.rootPath)
                    proof = try await kernel.resolveApprovedOrphanDocument(requestID: lookupID, parentID: parentID, root: root,
                        allowExisting: Self.rebuildDocumentCorrelation.allowsExisting(key: correlationKey), hasContents: hasContents)
                    if proof == nil, let count = reviewed.sampledCount("orphanDocumentMiss") {
                        Self.reconciliationLog.notice("deferred source event=orphanDocumentMiss count=\(count, privacy: .public)")
                    }
                } catch {
                    proof = nil
                    if let count = reviewed.sampledCount("orphanDocumentError") {
                        let failure = error as NSError
                        Self.reconciliationLog.notice("deferred source event=orphanDocumentError count=\(count, privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                    }
                }
                reviewed.finish(key, token: token, proof: proof)
                if let proof {
                    if let count = reviewed.sampledCount("orphanDocumentResolved") {
                        Self.reconciliationLog.notice("deferred source event=orphanDocumentResolved count=\(count, privacy: .public)")
                    }
                    return proof
                }
            } else if case .waiting = decision {
                completion.value(nil, fields, false, fileProviderErrorForExtension(KernelError.notReady))
                return nil
            }
        }
        let resolver = Self.rebuildSourceResolver
        var decision = resolver.prepare(key)
        if case .ready(let proof) = decision {
            let current = LocalInventory.inspect(root: root, relativePath: proof.local.path)
            if proof.matches(requestID: lookupID, parentID: parentID, root: root, relativePath: proof.local.path, current: current) {
                if let count = resolver.sampledCount("cacheHit") {
                    Self.reconciliationLog.notice("deferred source event=cacheHit count=\(count, privacy: .public)")
                }
                return proof
            }
            resolver.invalidateReady(key)
            decision = resolver.prepare(key)
        }
        completion.value(nil, fields, false, fileProviderErrorForExtension(KernelError.notReady))
        if case .launch(let token) = decision {
            if let count = resolver.sampledCount("launch") {
                Self.reconciliationLog.notice("deferred source event=launch count=\(count, privacy: .public)")
            }
            // The system must first receive the transient completion; some
            // File Provider requests cannot resolve while that callback is in flight.
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) {
                manager.getUserVisibleURL(for: NSFileProviderItemIdentifier(lookupID)) { url, error in
                    let scoped = root.startAccessingSecurityScopedResource()
                    defer { if scoped { root.stopAccessingSecurityScopedResource() } }
                    let proof = error == nil ? url.flatMap { RebuildResolvedSource(requestID: lookupID, parentID: parentID,
                        root: root, parentRelativePath: parentPath, sourceURL: $0) } : nil
                    if lookupID == ownerRequestID, let proof, proof.local.kind == .file,
                       let expected = RebuildSourceIdentity.temporaryDocumentID(lookupID),
                       let metadata = try? LocalUploadSnapshotter.metadata(root: root, relativePath: proof.local.path),
                       metadata.identity == proof.local.identity, metadata.generation == proof.local.generation,
                       let actual = try? LocalUploadSnapshotter.documentIdentifier(root: root, relativePath: proof.local.path, expected: metadata) {
                        let correlationKey = RebuildDocumentIDCorrelation.Key(domain: key.domain, rootPath: key.rootPath)
                        Self.rebuildDocumentCorrelation.record(key: correlationKey, requestID: expected, actualID: actual)
                        let event = expected != actual ? "documentIDContradicted" : (Self.rebuildDocumentCorrelation.allowsExisting(key: correlationKey) ? "documentIDCorroborated" : "documentIDObserved")
                        if let count = resolver.sampledCount(event) {
                            Self.reconciliationLog.notice("deferred source event=\(event, privacy: .public) count=\(count, privacy: .public)")
                        }
                    }
                    if lookupID == ownerRequestID, let proof, proof.local.kind == .directory,
                       let expected = RebuildSourceIdentity.temporaryDirectoryFileID(lookupID),
                       let identity = proof.local.identity, let actual = RebuildSourceIdentity.inode(fromLocalIdentity: identity) {
                        let correlationKey = RebuildDirectoryIDCorrelation.Key(domain: key.domain, rootPath: key.rootPath)
                        Self.rebuildDirectoryCorrelation.record(key: correlationKey, requestID: expected, actualID: actual)
                        let event = expected != actual ? "directoryIDContradicted" : (Self.rebuildDirectoryCorrelation.allowsExisting(key: correlationKey) ? "directoryIDCorroborated" : "directoryIDObserved")
                        if let count = resolver.sampledCount(event) {
                            Self.reconciliationLog.notice("deferred source event=\(event, privacy: .public) count=\(count, privacy: .public)")
                        }
                    }
                    resolver.finish(key, token: token, proof: proof)
                    let outcome = error != nil ? "error" : (proof == nil ? "unusable" : "resolved")
                    if let count = resolver.sampledCount(outcome) {
                        if let error {
                            let failure = error as NSError
                            Self.reconciliationLog.notice("deferred source event=error count=\(count, privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                        } else if proof == nil {
                            let name = url.flatMap { RebuildSourceIdentity.callbackSourceName(root: root, parentRelativePath: parentPath, source: $0) }
                            let status = name.map { LocalInventory.inspect(root: root, relativePath: [parentPath, $0].filter { !$0.isEmpty }.joined(separator: "/")).status } ?? "missingOrWrongParent"
                            Self.reconciliationLog.notice("deferred source event=unusable count=\(count, privacy: .public) status=\(status, privacy: .public)")
                        } else {
                            Self.reconciliationLog.notice("deferred source event=\(outcome, privacy: .public) count=\(count, privacy: .public)")
                        }
                    }
                }
            }
        } else if let count = resolver.sampledCount("waiting") {
            Self.reconciliationLog.notice("deferred source event=waiting count=\(count, privacy: .public)")
        }
        return nil
    }

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let completion = FileProviderWriteCompletion(completionHandler)
        let progressBox = UncheckedSendableBox(progress)
        let trace = UUID().uuidString
        Self.reconciliationLog.notice("create stage=entry trace=\(trace, privacy: .public) writer=\(self.store != nil)")
        Self.reconciliationLog.notice("create fields=\(fields.rawValue) folder=\(itemTemplate.contentType == .folder) hasContents=\(url != nil) options=\(options.rawValue)")
        // Finder view metadata stays local. DSM rejects this reserved name;
        // a normal upload would retry indefinitely. Never return nil success,
        // which instructs File Provider to delete the local source.
        if NASUploadPolicy.keepsLocalOnly(name: itemTemplate.filename, isFolder: itemTemplate.contentType == .folder) {
            progress.completedUnitCount = 1
            completion.value(nil, fields, false, providerError(.excludedFromSync))
            return progress
        }
        guard let store else {
            completion.value(nil, fields, false, providerError(.notAuthenticated))
            return progress
        }
        let task = Task {
            var transferID: String?
            var transferParentID: String?
            var creationRootID: String?
            var creationParentID: String?
            var pendingUploadID: String?
            var missingParentNeedsCreation = false
            var kernelStage = "setup"
            do {
                Self.reconciliationLog.notice("create stage=license trace=\(trace, privacy: .public)")
                let writer = try await mutationWriter(store)
                defer { withExtendedLifetime(writer) {} }
                if writer.state.mode == .kernel {
                    guard let nasService, let rootID = try await store.rootID() else { throw providerError(.notAuthenticated) }
                    if itemTemplate.parentItemIdentifier == .trashContainer, itemTemplate.contentType == .folder, url == nil {
                        let requestID = itemTemplate.itemIdentifier.rawValue
                        guard RebuildSourceIdentity.temporaryDirectoryFileID(requestID) != nil else { throw KernelError.notReady }
                        let prior = try await NASKernelSession.priorDirectoryCreation(requestID: requestID, scopeID: nasService.newFileScopeID, catalog: store)
                        switch prior {
                        case .published(let item):
                            let response = try await makeFileProviderItem(item, rootID: rootID)
                            try await store.resolveFinderCreationFailure(requestID: requestID)
                            completion.value(response, [], false, nil)
                        case .unknown, .deleted:
                            if case .unknown = prior, options.contains(.mayAlreadyExist) || options.contains(.deletionConflicted) {
                                throw KernelError.notReady
                            }
                            try await store.resolveFinderCreationFailure(requestID: requestID)
                            completion.value(nil, fields, false, providerError(.excludedFromSync))
                        }
                        progressBox.value.completedUnitCount = 1
                        return
                    }
                    let parentID = itemTemplate.parentItemIdentifier == .rootContainer ? rootID : itemTemplate.parentItemIdentifier.rawValue
                    if itemTemplate.itemIdentifier.rawValue.hasPrefix("__fp/fs/"),
                       itemTemplate.contentType?.conforms(to: .symbolicLink) == true,
                       let parent = try await store.item(id: parentID),
                       parent.relativePath.split(separator: "/").suffix(2).elementsEqual(["node_modules", ".bin"]) {
                        completion.value(nil, fields, false, providerError(.excludedFromSync))
                        return
                    }
                    guard let manager = NSFileProviderManager(for: domain) else { throw providerError(.notAuthenticated) }
                    kernelStage = "rootURL"
                    let root = try await localGenerationRoot()
                    let scoped = root.startAccessingSecurityScopedResource()
                    defer { if scoped { root.stopAccessingSecurityScopedResource() } }
                    kernelStage = "openKernel"
                    let kernel = try await NASKernelSession.open(catalog: store, scopeID: nasService.newFileScopeID, role: .nativeCallback, root: root, writer: writer)
                    if kernel.hasRebuildImportPlan {
                        try await reconcileImportCreation(kernel: kernel, store: store, manager: manager, nasService: nasService,
                            root: root, rootID: rootID, parentID: parentID, itemTemplate: itemTemplate, fields: fields, url: url,
                            options: options, completion: completion, progressBox: progressBox, kernelStage: &kernelStage,
                            missingParentNeedsCreation: &missingParentNeedsCreation)
                        return
                    }
                    let recoveryURL = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel/system-import-recovery.json")
                    let recoveryPermit = (try? Data(contentsOf: recoveryURL)).flatMap { try? JSONDecoder().decode(SystemImportRecoveryPermit.self, from: $0) }
                    let incidentRecovery = recoveryPermit?.allows(scope: nasService.newFileScopeID, domain: domain.identifier.rawValue,
                        backingStoreIdentity: domain.backingStoreIdentity,
                        rootIdentity: (try? LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity) ?? "") == true
                    if (options.contains(.mayAlreadyExist) || incidentRecovery), !options.contains(.deletionConflicted) {
                        kernelStage = "systemRecovery"
                        if let existing = try await kernel.verifiedSystemRecoveryItem(parentID: parentID,
                            name: itemTemplate.filename, isFolder: itemTemplate.contentType == .folder) {
                            // Returning an ID already associated with another OS
                            // record can bounce its local file, even when bytes match.
                            // Do not reassign identities without a separate native
                            // ownership proof. Remote equality alone is insufficient.
                            guard itemTemplate.itemIdentifier.rawValue == existing.id else {
                                throw providerError(.cannotSynchronize)
                            }
                            var recovered = existing
                            if url != nil, !existing.isFolder, existing.contentFingerprint == nil {
                                // Obtain the existing NAS object's authenticated digest;
                                // this imports a baseline, never the local file body.
                                recovered = try await kernel.prepareNamespaceObject(nativeID: existing.id, root: root)
                                guard recovered.id == existing.id, recovered.parentID == existing.parentID,
                                      recovered.name == existing.name else { throw providerError(.cannotSynchronize) }
                            }
                            let response = try await makeFileProviderItem(recovered, rootID: rootID)
                            if existing.isFolder {
                                guard url == nil else { throw providerError(.cannotSynchronize) }
                            } else if let url {
                                // Never acknowledge a different local body as synchronized.
                                guard let expected = recovered.contentFingerprint, !expected.isEmpty,
                                      try SynologyNASService.fileMD5(url) == expected else { throw providerError(.cannotSynchronize) }
                            } else {
                                Self.reconciliationLog.notice("create systemRecovery placeholder versionBytes=\(itemTemplate.itemVersion?.contentVersion.count ?? -1) expectedBytes=\(response.itemVersion.contentVersion.count) sizeMatches=\((itemTemplate.documentSize ?? nil)?.int64Value == existing.size)")
                                guard let version = itemTemplate.itemVersion,
                                      !version.contentVersion.isEmpty,
                                      version.contentVersion == response.itemVersion.contentVersion,
                                      (itemTemplate.documentSize ?? nil)?.int64Value == existing.size else {
                                    throw providerError(.cannotSynchronize)
                                }
                            }
                            progressBox.value.completedUnitCount = 1
                            Self.reconciliationLog.notice("create systemRecovery verifiedExisting=true resident=\(url != nil) folder=\(existing.isFolder)")
                            completion.value(response, [], false, nil)
                            return
                        }
                        // Incident recovery never admits unknown sources as new
                        // remote objects. Keep their local bodies for review.
                        if incidentRecovery { throw providerError(.cannotSynchronize) }
                        // A bodyless missing item is not a new empty file.
                        if itemTemplate.contentType != .folder, url == nil { throw providerError(.cannotSynchronize) }
                    }
                    kernelStage = "nativeCreation"
                    if itemTemplate.contentType == .folder {
                        guard url == nil else { throw providerError(.cannotSynchronize) }
                        let requestID = itemTemplate.itemIdentifier.rawValue
                        let prior: NASKernelSession.PriorDirectoryCreation
                        if options.isEmpty, RebuildSourceIdentity.temporaryDirectoryFileID(requestID) != nil {
                            prior = try await kernel.priorFinderDirectoryCreation(requestID: requestID)
                        } else { prior = .unknown }
                        let item: RemoteDriveItem
                        switch prior {
                        case .published(let current): item = current
                        case .deleted:
                            try await store.resolveFinderCreationFailure(requestID: requestID)
                            completion.value(nil, fields, false, providerError(.excludedFromSync))
                            return
                        case .unknown:
                            item = try await kernel.createCallbackDirectory(requestID: requestID, parentID: parentID, name: itemTemplate.filename, root: root)
                        }
                        let response = try await makeFileProviderItem(item, rootID: rootID)
                        try await store.resolveFinderCreationFailure(requestID: requestID)
                        completion.value(response, [], false, nil)
                        progressBox.value.completedUnitCount = 1
                        await signalTransferState(parentID: parentID)
                        return
                    }
                    guard let url else { throw providerError(.cannotSynchronize) }
                    let requestID = itemTemplate.itemIdentifier.rawValue
                    let ready: NASKernelCallbackReady
                    do {
                        ready = try await kernel.createCallbackFile(contents: url, requestID: requestID,
                            parentID: parentID, name: itemTemplate.filename, root: root)
                    } catch KernelCatalogError.conflictingProjection {
                        guard let occupied = try await kernel.confirmedCreationCollision(requestID: requestID,
                            parentID: parentID, name: itemTemplate.filename) else { throw KernelCatalogError.conflictingProjection }
                        let existing = try await makeFileProviderItem(occupied, rootID: rootID)
                        throw CreationConflictResolution.collision(with: existing)
                    }
                    let result = try await makeFileProviderItem(ready.item, rootID: rootID, activity: .idle, nativeResponseReady: true)
                    FileOperationProgress.completeUpload(progressBox.value, totalBytes: max(ready.item.size, 1))
                    try await store.resolveFinderCreationFailure(requestID: requestID)
                    guard completion.value(result, [], false, nil) else { return }
                    try? await kernel.delivered(ready)
                    await signalTransferState(parentID: parentID)
                    return
                }
                Self.reconciliationLog.notice("create stage=rootLookup trace=\(trace, privacy: .public)")
                guard let rootID = try await store.rootID() else {
                    throw providerError(.noSuchItem)
                }
                let parentID = itemTemplate.parentItemIdentifier == .rootContainer
                    ? rootID
                    : itemTemplate.parentItemIdentifier.rawValue
                creationRootID = rootID
                creationParentID = parentID
                Self.reconciliationLog.notice("create stage=parentLookup trace=\(trace, privacy: .public)")
                if parentID != rootID {
                    guard let parent = try await store.item(id: parentID), parent.isFolder else {
                        throw providerError(.noSuchItem)
                    }
                }
                let requestedName = SynologyNASService.fileStationSafeName(itemTemplate.filename)
                // 传播型创建（.mayAlreadyExist）表示“这个条目可能已经在本地存在”。
                // 如果直接尝试创建，本地会报 EEXIST，系统就会为每次重试生成一份
                // “名称 2 / 名称 3”的冲突副本——曾一次性堆出 72 个空目录。
                // 这里先认领已有条目并回执，冲突副本就不会产生。
                if options.contains(.mayAlreadyExist),
                   let existing = try await collisionCandidate(parentID: parentID, name: itemTemplate.filename,
                                                               store: store, rootID: rootID) {
                    let reused = try await reconcileExistingCreation(existing, template: itemTemplate,
                        contents: url, options: options, store: store, rootID: rootID)
                    let effective = try await store.applyNASCreation(reused,
                        creationRequestID: itemTemplate.itemIdentifier.rawValue)
                    completion.value(try await makeFileProviderItem(effective, rootID: rootID), [], false, nil)
                    Self.reconciliationLog.notice("create adopted existing item id=\(effective.id, privacy: .public)")
                    return
                }
                if itemTemplate.contentType != .folder, let url {
                    let nativeParent = parentID == rootID ? nil : try await store.item(id: parentID)
                    if try await commitNativeGenerationIfAvailable(parent: nativeParent, name: itemTemplate.filename,
                        contents: url, requestID: itemTemplate.itemIdentifier.rawValue,
                        modification: nil, rootID: rootID, store: store, progress: progressBox.value, completion: completion) {
                        return
                    }
                }
                Self.reconciliationLog.notice("create stage=siblingLookup trace=\(trace, privacy: .public)")
                if let existing = try await store.item(parentID: parentID, name: requestedName) {
                    Self.reconciliationLog.notice("create stage=existingVerification trace=\(trace, privacy: .public)")
                    let reused = try await reconcileExistingCreation(existing, template: itemTemplate,
                        contents: url, options: options, store: store, rootID: rootID)
                    let effective = try await store.applyNASCreation(reused,
                        creationRequestID: itemTemplate.itemIdentifier.rawValue)
                    if effective.isFolder { await notifyLocalDirectoryAvailable(effective.relativePath) }
                    FileOperationProgress.completeUpload(progress, totalBytes: max(effective.size, 1))
                    completion.value(try await makeFileProviderItem(effective, rootID: rootID), [], false, nil)
                    Self.reconciliationLog.notice("create stage=existingReplied trace=\(trace, privacy: .public)")
                    await signalTransferState(parentID: parentID)
                    return
                }
                let parentRecord = parentID == rootID ? nil : try await store.item(id: parentID)
                Self.reconciliationLog.notice("create stage=prepared trace=\(trace, privacy: .public)")
                let created: RemoteDriveItem
                if itemTemplate.contentType == .folder {
                    guard url == nil else { throw unsupportedError() }
                    guard let nasService else { throw providerError(.notAuthenticated) }
                    let path = [parentRecord?.relativePath ?? "", requestedName].filter { !$0.isEmpty }.joined(separator: "/")
                    // Without the physical identity we cannot distinguish a
                    // genuine creation from a replay under another filename.
                    // Hold the request rather than bypassing the identity fence.
                    guard let context = try? await localDirectoryContext(relativePath: path),
                          let journal = try localDirectoryJournal(create: true) else {
                        throw NSError(domain: NSFileProviderErrorDomain,
                            code: NSFileProviderError.cannotSynchronize.rawValue,
                            userInfo: [NSLocalizedDescriptionKey: "本地目录身份尚未确认，已保留内容等待核对"])
                    }
                    created = try await NASDirectoryCommitter.commit(backend: nasService, store: store,
                        journal: journal, parent: parentRecord, name: itemTemplate.filename,
                        context: context).rebased(parentID: parentID, policy: parentRecord?.availabilityPolicy ?? .cloudOnly)
                } else {
                    guard let url else { throw unsupportedError() }
                    let size = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                    Self.reconciliationLog.notice("create stage=payloadMetadata trace=\(trace, privacy: .public)")
                    FileOperationProgress.configureUpload(progress, totalBytes: size, fileURL: url)
                    let parentPath = parentID == rootID
                        ? ""
                        : (try await store.item(id: parentID)?.relativePath ?? "")
                    let relativePath = parentPath.isEmpty
                        ? itemTemplate.filename
                        : parentPath + "/" + itemTemplate.filename
                    let newPendingID = UUID().uuidString
                    pendingUploadID = newPendingID
                    try? await store.createPendingUpload(
                        id: newPendingID,
                        parentID: parentID,
                        name: itemTemplate.filename,
                        relativePath: relativePath,
                        size: size
                    )
                    transferID = try? await store.startTransfer(
                        direction: .upload,
                        relativePath: relativePath,
                        totalBytes: size
                    )
                    transferParentID = parentID
                    await signalTransferState(parentID: parentID)
                    let activeTransferID = transferID
                    let reportProgress: @Sendable (Int64, Int64) -> Void = { completedBytes, totalBytes in
                        FileOperationProgress.updateUpload(
                            progressBox.value,
                            completedBytes: completedBytes,
                            totalBytes: totalBytes > 0 ? totalBytes : size
                        )
                        Task {
                            try? await store.updatePendingUpload(
                                id: newPendingID,
                                transferredBytes: completedBytes,
                                totalBytes: totalBytes
                            )
                            if let transferID = activeTransferID {
                                try? await store.updateTransfer(
                                    id: transferID,
                                    transferredBytes: completedBytes,
                                    totalBytes: totalBytes
                                )
                            }
                        }
                    }
                    guard let nasService else { throw providerError(.notAuthenticated) }
                    Self.reconciliationLog.notice("create stage=networkUpload trace=\(trace, privacy: .public)")
                    let commit = try await NASNewFileCommitter.commit(backend: nasService, store: store,
                        parent: parentRecord, name: itemTemplate.filename, contents: url, progress: reportProgress)
                    created = commit.item.rebased(parentID: parentID, policy: parentRecord?.availabilityPolicy ?? .cloudOnly)
                }
                // Upload success includes durable namespace registration. A failed
                // registration must not leave a falsely completed transfer.
                let effectiveCreated = try await store.applyNASCreation(created, completingTransferID: transferID,
                    creationRequestID: itemTemplate.itemIdentifier.rawValue,
                    pendingUploadID: pendingUploadID)
                if effectiveCreated.isFolder { await notifyLocalDirectoryAvailable(effectiveCreated.relativePath) }
                Self.reconciliationLog.notice("create stage=committed trace=\(trace, privacy: .public)")
                await signalTransferState(parentID: parentID)
                FileOperationProgress.completeUpload(progress, totalBytes: max(effectiveCreated.size, 1))
                completion.value(
                    try await makeFileProviderItem(effectiveCreated, rootID: rootID),
                    [],
                    false,
                    nil
                )
                Self.reconciliationLog.notice("create replied id=\(effectiveCreated.id, privacy: .public)")
                Self.reconciliationLog.notice("create stage=replied trace=\(trace, privacy: .public)")
            } catch {
                if completion.hasReplied { return }
                Self.reconciliationLog.notice("create kernel-stage=\(kernelStage, privacy: .public) trace=\(trace, privacy: .public)")
                Self.reconciliationLog.error("create failed trace=\(trace, privacy: .public) stage=\(kernelStage, privacy: .public)")
                // Record the internal class before mapping it to the much
                // coarser system error. Never log filenames, paths or payloads.
                let category: String
                if let value = error as? KernelError { category = "kernel.\(value)" }
                else if let value = error as? KernelCatalogError { category = "catalog.\(value)" }
                else if let value = error as? NASServiceError { category = "service.\(value)" }
                else if let value = error as? SyncWriterFenceError { category = "fence.\(value)" }
                else if let value = error as? MetadataStoreError { category = value.isTransientContention ? "metadata.contention" : "metadata.other" }
                else if error is CancellationError { category = "cancelled" }
                else { category = "other" }
                if let count = Self.rebuildSourceResolver.sampledCount("backend-\(kernelStage)-\(category)") {
                    Self.reconciliationLog.notice("create cause=\(category, privacy: .public) stage=\(kernelStage, privacy: .public) count=\(count, privacy: .public)")
                }
                // An access failure is not an instruction to exclude a user
                // file. excludedFromSync can make the system issue a delete
                // callback to the provider. Hold this one operation instead;
                // the native source and any captured bodies stay untouched.
                if case let LocalUploadCaptureError.system(code) = error, code == EPERM || code == EACCES {
                    let held = NSError(domain: NSFileProviderErrorDomain,
                        code: NSFileProviderError.cannotSynchronize.rawValue,
                        userInfo: [NSLocalizedDescriptionKey: "本地文件访问受限，内容已保留，等待权限与同步状态核对"])
                    completion.value(nil, fields, false, held)
                    return
                }
                // A create error cannot be turned into a successful response
                // carrying the system's request template: its identifier is
                // not a provider object ID and no remote receipt is proven.
                // Report the error so the local source remains retryable.
                var reportedError = fileProviderErrorForExtension(error)
                // DSM 的 408（父路径暂未就绪）会被映射成 noSuchItem。对创建/修改
                // 回执这个错误，系统会认定条目已消失，从而给本地内容另存一份
                // “名称 2/3…”副本。改为可重试错误，避免边清理边新增。
                if let mapped = reportedError as NSError?,
                   mapped.domain == NSFileProviderErrorDomain,
                   mapped.code == NSFileProviderError.Code.noSuchItem.rawValue,
                   !missingParentNeedsCreation {
                    Self.reconciliationLog.notice("reply converted noSuchItem to serverUnreachable")
                    reportedError = providerError(.serverUnreachable)
                }
                let mapped = reportedError as NSError
                if mapped.domain == NSFileProviderErrorDomain,
                   mapped.code == NSFileProviderError.Code.filenameCollision.rawValue,
                   mapped.userInfo[NSFileProviderErrorItemKey] == nil,
                   let rootID = creationRootID, let parentID = creationParentID {
                    do {
                        if let existing = try await collisionCandidate(parentID: parentID,
                            name: itemTemplate.filename, store: store, rootID: rootID) {
                            let reused = try await reconcileExistingCreation(existing, template: itemTemplate,
                                contents: url, options: options, store: store, rootID: rootID)
                            let effective = try await store.applyNASCreation(reused,
                                completingTransferID: transferID,
                                creationRequestID: itemTemplate.itemIdentifier.rawValue,
                                pendingUploadID: pendingUploadID)
                            await signalTransferState(parentID: parentID)
                            completion.value(try await makeFileProviderItem(effective, rootID: rootID), [], false, nil)
                            FileOperationProgress.completeUpload(progress, totalBytes: max(effective.size, 1))
                            return
                        }
                    } catch { reportedError = fileProviderErrorForExtension(error) }
                }
                if let transferID {
                    try? await store.failTransfer(id: transferID, error: error)
                }
                if let pendingUploadID {
                    let ns = error as NSError
                    if error is CancellationError || ns.code == NSURLErrorCancelled {
                        // Cancellation is a user decision, not an upload
                        // failure. Keep the terminal row for a short audit
                        // window instead of turning it into a retryable error.
                        try? await store.cancelPendingUpload(id: pendingUploadID)
                    } else {
                        try? await store.failPendingUpload(
                            id: pendingUploadID,
                            error: error.localizedDescription
                        )
                    }
                }
                if let transferParentID {
                    await signalTransferState(parentID: transferParentID)
                }
                let failure = reportedError as NSError
                if kernelStage == "nativeCreation", failure.domain == NSFileProviderErrorDomain,
                   failure.code == NSFileProviderError.cannotSynchronize.rawValue {
                    let parent = try? await store.item(id: itemTemplate.parentItemIdentifier.rawValue)
                    let path = [parent?.relativePath ?? "", itemTemplate.filename].filter { !$0.isEmpty }.joined(separator: "/")
                    let cause: String
                    if (error as? KernelError) == .conflict {
                        cause = "本地文件的身份或正文与已有创建记录不一致，已保留两端内容"
                    } else if error is KernelCatalogError {
                        cause = "本机目录索引与创建记录不一致"
                    } else {
                        cause = failure.localizedDescription
                    }
                    if let id = try? await store.startTransfer(direction: .upload, relativePath: path,
                        totalBytes: (itemTemplate.documentSize ?? nil)?.int64Value ?? 0,
                        operationID: "finder-create:" + itemTemplate.itemIdentifier.rawValue) {
                        try? await store.failTransfer(id: id, error: "Finder 创建受阻 · " + cause)
                    }
                }
                Self.reconciliationLog.notice("create stage=failed trace=\(trace, privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                Self.reconciliationLog.notice("create failed domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                completion.value(nil, fields, false, reportedError)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let completion = FileProviderWriteCompletion(completionHandler)
        let progressBox = UncheckedSendableBox(progress)
        NSLog(
            "BinDrive modifyItem id=%@ fields=%llu parent=%@",
            item.itemIdentifier.rawValue,
            changedFields.rawValue,
            item.parentItemIdentifier.rawValue
        )
        guard let store else {
            completion.value(nil, changedFields, false, unsupportedError())
            return progress
        }

        let task = Task {
            var transferID: String?
            var transferRecord: RemoteDriveItem?
            var namespaceActivityID: String?
            do {
                if NASUploadPolicy.keepsLocalOnly(name: item.filename, isFolder: item.contentType == .folder) {
                    // Never turn a rename of a business file into a remote
                    // delete through the system's exclusion callback.
                    guard let original = try await store.item(id: item.itemIdentifier.rawValue),
                          NASUploadPolicy.keepsLocalOnly(name: original.name, isFolder: original.isFolder) else {
                        throw providerError(.cannotSynchronize)
                    }
                    progress.completedUnitCount = 1
                    completion.value(nil, changedFields, false, providerError(.excludedFromSync))
                    return
                }
                let writer = try await mutationWriter(store)
                defer { withExtendedLifetime(writer) {} }
                if writer.state.mode == .kernel {
                    guard let nasService, let manager else { throw providerError(.notAuthenticated) }
                    // Finder owns last-used time. An unchanged set of unsupported fields
                    // leaves those values on disk and completes this metadata request.
                    if newContents == nil, FileProviderItem.areLocalDateFields(changedFields),
                       let rootID = try await store.rootID(), let record = try await store.item(id: item.itemIdentifier.rawValue),
                       !record.isDeleted {
                        let current = try await makeFileProviderItem(record, rootID: rootID)
                        guard FileProviderItem.hasSameNamespace(requested: item, current: current) else {
                            throw KernelError.conflict
                        }
                        progressBox.value.completedUnitCount = 1
                        completion.value(current, changedFields, false, nil)
                        return
                    }
                    let root = try await localGenerationRoot()
                    let scoped = root.startAccessingSecurityScopedResource()
                    defer { if scoped { root.stopAccessingSecurityScopedResource() } }
                    let kernel = try await NASKernelSession.open(catalog: store, scopeID: nasService.newFileScopeID, role: .nativeCallback, root: root, writer: writer)
                    let payload = try await kernel.protectModificationContents(newContents, nativeID: item.itemIdentifier.rawValue, root: root)
                    guard let rootID = try await store.rootID(), let record = try await store.item(id: item.itemIdentifier.rawValue) else {
                        throw providerError(.cannotSynchronize)
                    }
                    let current = try await makeFileProviderItem(record, rootID: rootID)
                    guard !changedFields.contains(.contents) || payload != nil else { throw providerError(.cannotSynchronize) }
                    if FileProviderItem.canAcknowledgeUnchangedFileNamespace(
                        requested: item, current: current, changedFields: changedFields, hasNewContents: newContents != nil
                    ) {
                        try await kernel.confirmUnchangedFileNamespace(record)
                        progressBox.value.completedUnitCount = 1
                        completion.value(current, [], false, nil)
                        return
                    }
                    if FileProviderItem.canAcknowledgeFolderTimestamp(requested: item, current: current,
                        changedFields: changedFields, hasNewContents: newContents != nil) {
                        progressBox.value.completedUnitCount = 1
                        guard completion.value(current, [], false, nil) else { return }
                        NSLog("BinDrive acknowledged directory timestamp notification without remote mutation")
                        await signalTransferState(for: record)
                        return
                    }
                    if changedFields.contains(.parentItemIdentifier), item.parentItemIdentifier == .trashContainer {
                        guard payload == nil, !changedFields.contains(.contents) else { throw providerError(.cannotSynchronize) }
                        if record.isFolder, try await kernel.shouldRestoreKeptDirectory(nativeID: record.id, baseToken: FileProviderItem.kernelBaseToken(version, isFolder: true)) {
                            throw NSError.fileProviderErrorForRejectedDeletion(of: current)
                        }
                        let deleted = try await kernel.delete(nativeID: record.id,
                            baseToken: FileProviderItem.kernelBaseToken(version, isFolder: record.isFolder),
                            matchesCurrentVersion: current.matchesRemoteVersionForDeletion(version),
                            recursive: true, root: root, systemTrashPath: ".Trash/" + item.filename)
                        progressBox.value.completedUnitCount = 1
                        guard completion.value(nil, [], false, nil) else { return }
                        await signalTransferState(for: deleted)
                        return
                    }
                    let parentID = changedFields.contains(.parentItemIdentifier)
                        ? (item.parentItemIdentifier == .rootContainer ? rootID : item.parentItemIdentifier.rawValue)
                        : (record.parentID ?? rootID)
                    let name = changedFields.contains(.filename) ? FileProviderItem.remoteFilename(fromPresentedName: item.filename, original: record) : record.name
                    // Preserve content response ordering: the date is returned
                    // as still pending with a content callback, then handled as
                    // its own version-conditional operation on the next call.
                    var requestedMTimeNS: Int64?
                    if changedFields.contains(.contentModificationDate), !record.isFolder, payload == nil {
                        guard let date = item.contentModificationDate ?? nil else { throw providerError(.cannotSynchronize) }
                        let micros = (date.timeIntervalSince1970 * 1_000_000).rounded()
                        guard micros.isFinite, micros > Double(Int64.min / 1_000), micros < Double(Int64.max / 1_000) else { throw providerError(.cannotSynchronize) }
                        requestedMTimeNS = Int64(micros) * 1_000
                    }
                    let ready = try await kernel.modify(nativeID: record.id,
                        baseToken: FileProviderItem.kernelBaseToken(version, isFolder: record.isFolder),
                        matchesCurrentVersion: current.matchesRemoteVersionForDeletion(version), parentID: parentID, name: name,
                        payload: payload, root: root, requestedMTimeNS: requestedMTimeNS,
                        metadataToken: version.metadataVersion.base64EncodedString(),
                        allowsFirstSyncFolderRename: parentID == record.parentID && FileProviderItem.canRebaseUnsyncedFolderNamespace(
                            requested: item, current: current, base: version, fields: changedFields, hasNewContents: newContents != nil),
                        contentOnlyRetry: changedFields.contains(.contents) && changedFields.subtracting([.contents, .contentModificationDate]).isEmpty
                            && FileProviderItem.hasSameNamespace(requested: item, current: current),
                        namespaceOnly: newContents == nil && !changedFields.isEmpty
                            && changedFields.subtracting([.filename, .parentItemIdentifier, .contentModificationDate]).isEmpty)
                    let result = try await makeFileProviderItem(ready.item, rootID: rootID, activity: .idle, nativeResponseReady: ready.hasNativeResponse)
                    var handled: NSFileProviderItemFields = [.contents, .filename, .parentItemIdentifier]
                    if requestedMTimeNS != nil { handled.insert(.contentModificationDate) }
                    progressBox.value.completedUnitCount = 1
                    guard completion.value(result, changedFields.subtracting(handled), false, nil) else { return }
                    try? await kernel.delivered(ready)
                    await signalTransferState(for: ready.item)
                    return
                }
                guard let rootID = try await store.rootID(),
                      let record = try await store.item(id: item.itemIdentifier.rawValue) else {
                    throw providerError(.noSuchItem)
                }
                transferRecord = record
                Self.reconciliationLog.notice("modify id=\(record.id, privacy: .public) fields=\(changedFields.rawValue) folder=\(record.isFolder) sameName=\(item.filename == record.name) sameParent=\(item.parentItemIdentifier.rawValue == (record.parentID == rootID ? NSFileProviderItemIdentifier.rootContainer.rawValue : (record.parentID ?? rootID))) baseContentBytes=\(version.contentVersion.count) baseMetadataBytes=\(version.metadataVersion.count)")
                if let pending = try await store.namespaceOperation(itemID: record.id) {
                    let requestedParent = item.parentItemIdentifier == .rootContainer ? rootID : item.parentItemIdentifier.rawValue
                    let requestedName = FileProviderItem.remoteFilename(
                        fromPresentedName: item.filename,
                        original: record
                    )
                    guard pending.desiredName == SynologyNASService.fileStationSafeName(requestedName),
                          pending.desiredParentID == requestedParent,
                          (record.isFolder
                            ? (pending.baseVersion == version.metadataVersion || FileProviderItem.sameRemoteFolderMetadata(pending.baseVersion, version.metadataVersion))
                            : pending.baseVersion == version.contentVersion),
                          let nasService else {
                        throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.cannotSynchronize.rawValue,
                            userInfo: [NSLocalizedDescriptionKey: "已有命名事务与本次请求不一致，已保留原文件等待核对"])
                    }
                    if pending.desiredName != pending.original.name {
                        namespaceActivityID = try? await store.startNamespaceActivity(
                            kind: .rename,
                            relativePath: pending.current.relativePath,
                            previousPath: pending.original.relativePath, itemID: record.id
                        )
                    }
                    let recovered = try await nasService.executeNamespaceOperation(pending, recoveryStore: store, rootID: rootID)
                    await rebindFileIdentityAfterConfirmedMove(from: pending.original, to: recovered)
                    if let namespaceActivityID {
                        try? await store.completeNamespaceActivity(
                            id: namespaceActivityID,
                            relativePath: recovered.relativePath
                        )
                    }
                    try await store.acknowledgeNamespaceCollision(itemID: record.id, confirmedPath: recovered.relativePath)
                    completion.value(try await makeFileProviderItem(recovered, rootID: rootID), [], false, nil)
                    progress.completedUnitCount = 1
                    await signalTransferState(for: recovered)
                    return
                }
                // After identity recovery macOS may replay *all* folder fields
                // (including .contents), even though directories have no byte
                // stream. Acknowledge an unchanged namespace before checking a
                // stale presentation version. Real renames/moves still take
                // the normal conflict-checked write path below.
                var folderMetadataPayload = newContents == nil
                if record.isFolder, let newContents {
                    folderMetadataPayload = try newContents.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                }
                if record.isFolder,
                   item.filename == record.name,
                   item.parentItemIdentifier == (record.parentID == rootID
                       ? .rootContainer : NSFileProviderItemIdentifier(record.parentID ?? rootID)),
                   folderMetadataPayload {
                    progress.completedUnitCount = 1
                    completion.value(
                        try await makeFileProviderItem(record, rootID: rootID),
                        [],
                        false,
                        nil
                    )
                    return
                }
                let currentItem = try await makeFileProviderItem(record, rootID: rootID)
                // Multiple local names can resolve to the same native item.
                // Never turn a hard-link alias observation into a remote move,
                // rename or deletion of the indexed original.
                if !record.isFolder, !FileProviderItem.hasSameNamespace(requested: item, current: currentItem),
                   let manager {
                    let rootURL = try await manager.getUserVisibleURL(for: .rootContainer)
                    if let protection = try ReleaseTargetValidator.protection(root: rootURL, relativePath: record.relativePath) {
                        throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                            userInfo: [NSLocalizedDescriptionKey: protection.localizedDescription])
                    }
                }
                if !record.isFolder, changedFields.contains(.contents), let newContents,
                   FileProviderItem.hasSameNamespace(requested: item, current: currentItem) {
                    let nativeParent = record.parentID == rootID ? nil : try await store.item(id: record.parentID ?? rootID)
                    let requestID = "modify:" + item.itemIdentifier.rawValue
                    let authorization = NASNativeModificationAuthorization(item: record,
                        baseVersionMatches: version.contentVersion == currentItem.itemVersion.contentVersion,
                        requestID: requestID)
                    do {
                        if try await commitNativeGenerationIfAvailable(parent: nativeParent, name: record.name,
                            contents: newContents, requestID: requestID, modification: authorization,
                            rootID: rootID, store: store, progress: progressBox.value, completion: completion) {
                            return
                        }
                    } catch SynologyNASError.versionConflict {
                        // The existing conflict-preservation path below keeps
                        // an independently changed remote and the local edit.
                    }
                }
                if FileProviderItem.canAcknowledgeUnchangedFileNamespace(
                    requested: item, current: currentItem, changedFields: changedFields,
                    hasNewContents: newContents != nil
                ), try await store.contentReplacement(itemID: record.id) == nil {
                    // Only acknowledge an independently verified namespace. An
                    // old/beforeFirstSync content baseline must not deadlock a
                    // filename replay that changes no remote field.
                    guard let nasService else { throw providerError(.notAuthenticated) }
                    guard let remote = try await nasService.itemAtExactPath(relativePath: record.relativePath),
                          remote.hasSameRemoteVersion(as: record), remote.size == record.size,
                          let latest = try await store.item(id: record.id),
                          latest.relativePath == record.relativePath,
                          latest.hasSameRemoteVersion(as: record),
                          try await store.namespaceOperation(itemID: record.id) == nil,
                          try await store.contentReplacement(itemID: record.id) == nil else {
                        throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                            userInfo: [NSLocalizedDescriptionKey: "远端或命名状态已变化，等待重新核对"])
                    }
                    try await store.acknowledgeNamespaceCollision(itemID: record.id, confirmedPath: record.relativePath)
                    _ = try await store.recordRemoteChangeIDs([record.id])
                    NSLog("BinDrive unchanged file namespace replay acknowledged id=%@ fields=%llu", record.id, changedFields.rawValue)
                    completion.value(try await makeFileProviderItem(latest, rootID: rootID), [], false, nil)
                    progress.completedUnitCount = 1
                    await signalTransferState(for: latest)
                    return
                }
                let currentVersion = currentItem.itemVersion
                var baseVersionMatches = record.isFolder
                    ? FileProviderItem.sameRemoteFolderMetadata(version.metadataVersion, currentVersion.metadataVersion)
                    : version.contentVersion == currentVersion.contentVersion
                let hasNewContents = changedFields.contains(.contents)
                if !baseVersionMatches,
                   FileProviderItem.canRebaseUnsyncedFolderNamespace(requested: item, current: currentItem,
                       base: version, fields: changedFields, hasNewContents: newContents != nil),
                   let nasService,
                   let remote = try await nasService.itemAtExactPath(relativePath: record.relativePath),
                   remote.isFolder, remote.hasSameRemoteVersion(as: record),
                   let latest = try await store.item(id: record.id),
                   latest.relativePath == record.relativePath, latest.hasSameRemoteVersion(as: record),
                   try await store.namespaceOperation(itemID: record.id) == nil {
                    // The normal journal still verifies source and destination,
                    // never overwrites, and preserves every child. Do not apply
                    // this recovery to a trash/delete or to file contents.
                    baseVersionMatches = true
                    Self.reconciliationLog.notice("first-sync folder namespace verified id=\(record.id, privacy: .public)")
                }
                if !baseVersionMatches, hasNewContents, let newContents, !record.isFolder,
                   let nasService {
                    do {
                        baseVersionMatches = try await nasService.canRebaseStaleContents(of: record, with: newContents)
                        if baseVersionMatches { NSLog("BinDrive stale content version safely rebased id=%@", record.id) }
                    } catch SynologyNASError.versionConflict {
                        // A real remote change still takes the preservation path.
                    }
                }
                if !baseVersionMatches {
                    if hasNewContents, let newContents, !record.isFolder {
                        guard let nasService else { throw providerError(.notAuthenticated) }
                        let current: RemoteDriveItem
                        do {
                            current = try await preserveNASConflictCopy(
                                original: record,
                                contents: newContents,
                                service: nasService,
                                store: store
                            )
                        } catch {
                            let nsError = error as NSError
                            NSLog(
                                "BinDrive NAS conflict preservation failed id=%@ domain=%@ code=%ld message=%@",
                                record.id,
                                nsError.domain,
                                nsError.code,
                                nsError.localizedDescription
                            )
                            throw error
                        }
                        progress.completedUnitCount = 1
                        completion.value(try await makeFileProviderItem(current, rootID: rootID), [], false, nil)
                        scheduleNASConflictLocalReconciliation(for: record)
                        return
                    }
                    if changedFields.contains(.parentItemIdentifier), item.parentItemIdentifier == .trashContainer {
                        throw rejectedNASDeletion(of: currentItem)
                    }
                    throw NSError(domain: NSFileProviderErrorDomain,
                        code: NSFileProviderError.cannotSynchronize.rawValue,
                        userInfo: [NSLocalizedDescriptionKey: "远端版本已变化，已保留原文件；请核对本地改名或移动操作",
                                   NSFileProviderErrorItemKey: currentItem])
                }
                let isMovingToTrash = changedFields.contains(.parentItemIdentifier)
                    && item.parentItemIdentifier == .trashContainer
                if isMovingToTrash {
                    guard let nasService else { throw providerError(.notAuthenticated) }
                    namespaceActivityID = try? await store.startNamespaceActivity(
                        kind: .delete,
                        relativePath: record.relativePath
                    )
                    try await nasService.delete(item: record, recursive: true)
                    try await store.applyRemoteDeletion(of: record)
                    if let namespaceActivityID {
                        try? await store.completeNamespaceActivity(id: namespaceActivityID)
                    }
                    progress.completedUnitCount = 1
                    completion.value(nil, [], false, nil)
                    await signalTransferState(for: record)
                    return
                }
                guard hasNewContents == (newContents != nil),
                      !record.isFolder || !hasNewContents else {
                    throw unsupportedError()
                }
                let requestedRemoteName = FileProviderItem.remoteFilename(
                    fromPresentedName: item.filename,
                    original: record
                )
                let isRename = changedFields.contains(.filename) && requestedRemoteName != record.name
                let currentParentIdentifier = try await makeFileProviderItem(
                    record,
                    rootID: rootID
                ).parentItemIdentifier
                let isMove = changedFields.contains(.parentItemIdentifier)
                    && item.parentItemIdentifier != currentParentIdentifier
                var result = record
                if let newContents {
                    let size = Int64(try newContents.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                    FileOperationProgress.configureUpload(progress, totalBytes: size, fileURL: newContents)
                    transferID = try? await store.startTransfer(
                        direction: .upload,
                        relativePath: record.relativePath,
                        totalBytes: size
                    )
                    await signalTransferState(for: record)
                    let activeTransferID = transferID
                    let reportProgress: @Sendable (Int64, Int64) -> Void = { completedBytes, totalBytes in
                        FileOperationProgress.updateUpload(
                            progressBox.value,
                            completedBytes: completedBytes,
                            totalBytes: totalBytes > 0 ? totalBytes : size
                        )
                        guard let transferID = activeTransferID else { return }
                        Task {
                            try? await store.updateTransfer(
                                id: transferID,
                                transferredBytes: completedBytes,
                                totalBytes: totalBytes
                            )
                        }
                    }
                    guard let nasService else { throw providerError(.notAuthenticated) }
                    do {
                            result = try await nasService.replaceContents(
                                of: result,
                                with: newContents,
                                recoveryStore: store,
                                progressHandler: reportProgress
                            ).rebased(
                                id: result.id,
                                parentID: result.parentID,
                                policy: record.availabilityPolicy
                            )
                        } catch SynologyNASError.versionConflict {
                            if let transferID {
                                try? await store.failTransfer(
                                    id: transferID,
                                    error: "远端已更改，本地内容已保存为冲突副本"
                                )
                            }
                            transferID = nil
                            let current = try await preserveNASConflictCopy(
                                original: record,
                                contents: newContents,
                                service: nasService,
                                store: store
                            )
                            FileOperationProgress.completeUpload(progress, totalBytes: max(size, 1))
                            completion.value(
                                try await makeFileProviderItem(current, rootID: rootID),
                                [],
                                false,
                                nil
                            )
                            scheduleNASConflictLocalReconciliation(for: record)
                            return
                    }
                    try await store.applyRemoteMutation(result, replacing: record)
                    try await store.recordContentFingerprint(for: result, hash: SynologyNASService.fileMD5(newContents))
                    if let transferID {
                        try? await store.completeTransfer(id: transferID, transferredBytes: size)
                    }
                    FileOperationProgress.completeUpload(progress, totalBytes: max(size, 1))
                    await signalTransferState(for: result)
                }
                if isRename || isMove {
                    let destinationParentID: String? = isMove
                        ? (item.parentItemIdentifier == .rootContainer
                            ? rootID
                            : item.parentItemIdentifier.rawValue)
                        : nil
                    if let destinationParentID, destinationParentID != rootID {
                        guard let destination = try await store.item(id: destinationParentID),
                              destination.isFolder else {
                            throw providerError(.noSuchItem)
                        }
                    }
                    guard let nasService else { throw providerError(.notAuthenticated) }
                    if isRename {
                        namespaceActivityID = try? await store.startNamespaceActivity(
                            kind: .rename,
                            relativePath: result.relativePath,
                            previousPath: result.relativePath, itemID: record.id
                        )
                    }
                    let operation = NASNamespaceOperation(original: result,
                        desiredName: isRename ? SynologyNASService.fileStationSafeName(requestedRemoteName) : result.name,
                        desiredParentID: destinationParentID ?? result.parentID ?? rootID,
                        baseVersion: record.isFolder ? version.metadataVersion : version.contentVersion)
                    result = try await nasService.executeNamespaceOperation(operation, recoveryStore: store, rootID: rootID)
                    await rebindFileIdentityAfterConfirmedMove(from: operation.original, to: result)
                    if let namespaceActivityID {
                        try? await store.completeNamespaceActivity(
                            id: namespaceActivityID,
                            relativePath: result.relativePath
                        )
                    }

                }
                if changedFields.contains(.filename) || isMove {
                    try await store.acknowledgeNamespaceCollision(itemID: record.id, confirmedPath: result.relativePath)
                }
                progress.completedUnitCount = 1
                completion.value(
                    try await makeFileProviderItem(result, rootID: rootID),
                    [],
                    false,
                    nil
                )
                Self.reconciliationLog.notice("modify replied id=\(result.id, privacy: .public)")
                if hasNewContents || isRename || isMove { await signalTransferState(for: result) }
            } catch {
                if completion.hasReplied { return }
                if let transferID {
                    try? await store.failTransfer(id: transferID, error: error)
                }
                if let namespaceActivityID {
                    try? await store.failNamespaceActivity(
                        id: namespaceActivityID,
                        error: error.localizedDescription
                    )
                }
                if let transferRecord {
                    await signalTransferState(for: transferRecord)
                }
                // 系统尚未交付正文时，以 pending 回执代替错误：返回条目并把
                // contents 标记为待交付，系统会稍后重试，而不是把本地内容另存成
                // “名称 2/3…”副本（这类副本曾占全部新增的七成以上）。
                if let ns = error as NSError?, ns.domain == NSCocoaErrorDomain,
                   ns.code == NSFileReadUnknownError, item.contentType != .folder {
                    completion.value(item, [.contents], false, nil)
                    return
                }
                var reportedError = fileProviderErrorForExtension(error)
                if error as? KernelError == .conflict {
                    let fields: [(NSFileProviderItemFields, String)] = [
                        (.contents, "正文"), (.filename, "名称"), (.parentItemIdentifier, "位置"),
                        (.contentModificationDate, "修改时间"), (.lastUsedDate, "上次使用时间")
                    ]
                    let names = fields.compactMap { changedFields.contains($0.0) ? $0.1 : nil }
                    let operation = names.isEmpty ? "元数据" : names.joined(separator: "、")
                    reportedError = NSError(domain: NSFileProviderErrorDomain,
                        code: NSFileProviderError.cannotSynchronize.rawValue,
                        userInfo: [NSLocalizedDescriptionKey: "Finder 的" + operation + "变更与当前对象记录冲突",
                                   NSUnderlyingErrorKey: error])
                }
                // DSM 的 408（父路径暂未就绪）会被映射成 noSuchItem。对创建/修改
                // 回执这个错误，系统会认定条目已消失，从而给本地内容另存一份
                // “名称 2/3…”副本。改为可重试错误，避免边清理边新增。
                if let mapped = reportedError as NSError?,
                   mapped.domain == NSFileProviderErrorDomain,
                   mapped.code == NSFileProviderError.Code.noSuchItem.rawValue {
                    Self.reconciliationLog.notice("reply converted noSuchItem to serverUnreachable")
                    reportedError = providerError(.serverUnreachable)
                }
                let mapped = reportedError as NSError
                if mapped.domain == NSFileProviderErrorDomain,
                   mapped.code == NSFileProviderError.Code.filenameCollision.rawValue,
                   let rootID = try? await store.rootID() {
                    let parentID = item.parentItemIdentifier == .rootContainer ? rootID : item.parentItemIdentifier.rawValue
                    if let existing = try? await collisionCandidate(parentID: parentID, name: item.filename,
                        store: store, rootID: rootID),
                       let providerItem = try? await makeFileProviderItem(existing, rootID: rootID) {
                        reportedError = CreationConflictResolution.collision(with: providerItem, underlying: error)
                    }
                }
                let failure = reportedError as NSError
                if let kernelError = error as? KernelError {
                    Self.reconciliationLog.notice("modify kernel cause id=\(item.itemIdentifier.rawValue, privacy: .public) error=\(String(describing: kernelError), privacy: .public)")
                }
                Self.reconciliationLog.notice("modify failed id=\(item.itemIdentifier.rawValue, privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                completion.value(nil, changedFields, false, reportedError)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    /// Resolves an optimistic-concurrency failure without discarding either
    /// side. The remote item keeps its current contents and the local edit is
    /// uploaded once under a deterministic conflict name. Returning the
    /// refreshed original item acknowledges the File Provider write and stops
    /// macOS from retrying the stale edit forever.
    private func preserveNASConflictCopy(
        original: RemoteDriveItem,
        contents: URL,
        service: SynologyNASService,
        store: MetadataStore
    ) async throws -> RemoteDriveItem {
        let parent: RemoteDriveItem?
        if let parentID = original.parentID,
           parentID != SynologyNASService.rootID {
            parent = try await store.item(id: parentID)
        } else {
            parent = nil
        }
        let fingerprint = try contentFingerprint(of: contents)
        let expectedMD5 = try await LocalFileWork.run { try SynologyNASService.fileMD5(contents) }
        NSLog("BinDrive NAS conflict preservation started id=%@ fingerprint=%@", original.id, fingerprint)
        let conflictName = Self.conflictFilename(
            originalName: original.name,
            fingerprint: fingerprint
        )
        let remoteChildren = try await service.listChildren(of: parent)
        NSLog("BinDrive NAS conflict parent listed id=%@ count=%ld", original.id, remoteChildren.count)
        let size = Int64(try contents.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let conflictPath = parent.map { "\($0.relativePath)/\(conflictName)" } ?? conflictName
        let needsUpload = !remoteChildren.contains(where: { $0.name == conflictName })
        let transferID = needsUpload ? try? await store.startTransfer(
            direction: .upload, relativePath: conflictPath, totalBytes: size
        ) : nil
        let conflictRemote: RemoteDriveItem
        do {
            await signalTransferState(parentID: original.parentID)
            let reportProgress: @Sendable (Int64, Int64) -> Void = { completed, total in
                guard let transferID else { return }
                Task {
                    try? await store.updateTransfer(
                        id: transferID,
                        transferredBytes: completed,
                        totalBytes: total
                    )
                }
            }
            // A short fingerprint in the name is only a routing hint. It is
            // not proof of equality: the existing or newly uploaded body must
            // pass full MD5 and stable-version readback before acknowledging
            // the original system write or allowing its local eviction.
            let verified = try await NASNewFileCommitter.commit(
                backend: service, store: store, parent: parent, name: conflictName,
                contents: contents, expectedMD5: expectedMD5, progress: reportProgress
            )
            let currentMD5 = try await LocalFileWork.run { try SynologyNASService.fileMD5(contents) }
            guard currentMD5 == expectedMD5 else { throw NASNewFileCommitError.capturedBodyChanged }
            conflictRemote = verified.item
            if needsUpload {
                NSLog("BinDrive NAS conflict copy uploaded id=%@ copy=%@", original.id, conflictName)
            }
            if let transferID { try? await store.completeTransfer(id: transferID, transferredBytes: size) }
            await signalTransferState(parentID: original.parentID)
        } catch {
            if let transferID { try? await store.failTransfer(id: transferID, error: error) }
            await signalTransferState(parentID: original.parentID)
            throw error
        }

        let parentID = original.parentID ?? SynologyNASService.rootID
        let effectiveConflict = conflictRemote.rebased(
            parentID: parentID,
            policy: .keepDownloaded
        )
        if try await store.item(id: effectiveConflict.id) == nil {
            try await store.applyRemoteCreation(effectiveConflict)
        }

        let refreshedChildren = try await service.listChildren(of: parent)
        guard let currentOriginal = refreshedChildren.first(where: { $0.name == original.name }),
              !currentOriginal.isFolder, currentOriginal.relativePath == original.relativePath,
              try await store.resolvingNASIdentity(currentOriginal).id == original.id else {
            throw SynologyNASError.remoteItemMissing
        }
        let refreshedOriginal = currentOriginal.rebased(
                id: original.id,
                parentID: parentID,
                policy: original.availabilityPolicy
            )
        if refreshedOriginal != original {
            try await store.applyRemoteMutation(refreshedOriginal, replacing: original)
        }
        await signalTransferState(parentID: parentID)
        return refreshedOriginal
    }

    private func scheduleNASConflictLocalReconciliation(for original: RemoteDriveItem) {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        let identifier = NSFileProviderItemIdentifier(original.id)
        let parentID = original.parentID ?? SynologyNASService.rootID
        let parentIdentifier: NSFileProviderItemIdentifier = parentID == SynologyNASService.rootID
            ? .rootContainer
            : NSFileProviderItemIdentifier(parentID)
        Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .seconds(1))
                guard try await evictAfterPolicyRefresh(
                    identifier,
                    manager: manager,
                    refreshParents: [parentIdentifier], expected: original
                ) else { return }
                if original.availabilityPolicy == .keepDownloaded {
                    _ = try await requestDownloadAfterPolicyRefresh(
                        identifier,
                        manager: manager,
                        refreshParents: [parentIdentifier], expected: original
                    )
                }
            } catch {
                NSLog(
                    "BinDrive NAS conflict local reconciliation failed id=%@ message=%@",
                    original.id,
                    error.localizedDescription
                )
            }
        }
    }

    private func contentFingerprint(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private static func conflictFilename(originalName: String, fingerprint: String) -> String {
        let source = originalName as NSString
        let fileExtension = source.pathExtension
        let basename = fileExtension.isEmpty ? originalName : source.deletingPathExtension
        let suffix = " (BinDrive 冲突 \(fingerprint))"
        return fileExtension.isEmpty
            ? basename + suffix
            : basename + suffix + "." + fileExtension
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let completion = UncheckedSendableBox(completionHandler)
        NSLog(
            "BinDrive deleteItem id=%@ options=%llu",
            identifier.rawValue,
            options.rawValue
        )
        guard identifier != .rootContainer, let store else {
            completion.value(providerError(.noSuchItem))
            return progress
        }
        let task = Task {
            var namespaceActivityID: String?
            do {
                // excludedFromSync leads to a system delete callback. Remove
                // only the provider association; never delete the NAS copy.
                if let localOnly = try await store.item(id: identifier.rawValue),
                   NASUploadPolicy.keepsLocalOnly(name: localOnly.name, isFolder: localOnly.isFolder) {
                    progress.completedUnitCount = 1
                    completion.value(nil)
                    return
                }
                let writer = try await mutationWriter(store)
                defer { withExtendedLifetime(writer) {} }
                if writer.state.mode == .kernel {
                    guard let nasService, let manager, let rootID = try await store.rootID() else { throw providerError(.cannotSynchronize) }
                    let root = try await localGenerationRoot()
                    let scoped = root.startAccessingSecurityScopedResource()
                    defer { if scoped { root.stopAccessingSecurityScopedResource() } }
                    let kernel = try await NASKernelSession.open(catalog: store, scopeID: nasService.newFileScopeID, role: .nativeCallback, root: root, writer: writer)
                    if let deleted = try await kernel.committedDeletion(nativeID: identifier.rawValue) {
                        progress.completedUnitCount = 1
                        completion.value(nil)
                        await signalTransferState(for: deleted)
                        return
                    }
                    guard let record = try await store.item(id: identifier.rawValue) else { throw providerError(.cannotSynchronize) }
                    let current = try await makeFileProviderItem(record, rootID: rootID)
                    if record.isFolder, try await kernel.shouldRestoreKeptDirectory(nativeID: record.id, baseToken: FileProviderItem.kernelBaseToken(version, isFolder: true)) {
                        throw NSError.fileProviderErrorForRejectedDeletion(of: current)
                    }
                    let base = FileProviderItem.kernelBaseToken(version, isFolder: record.isFolder)
                    let matches = !record.isDeleted && current.matchesRemoteVersionForDeletion(version)
                    if try await kernel.shouldRejectSupersededDeletion(record, root: root, baseToken: base, matchesCurrentVersion: matches) {
                        throw rejectedNASDeletion(of: current, message: "删除请求与当前文件状态不一致。NAS 原件已保留，已请求 Finder 恢复此项目。")
                    }
                    let deleted = try await kernel.delete(nativeID: identifier.rawValue,
                        baseToken: base, matchesCurrentVersion: matches,
                        recursive: options.contains(.recursive), root: root)
                    progress.completedUnitCount = 1
                    completion.value(nil)
                    await signalTransferState(for: deleted)
                    return
                }
                guard !SyncPauseState.legacyExclusionDeleteHold else {
                    throw NSError(domain: NSFileProviderErrorDomain,
                        code: NSFileProviderError.cannotSynchronize.rawValue,
                        userInfo: [NSLocalizedDescriptionKey: "正在核对旧版排除同步状态，删除请求已保留等待确认"])
                }
                guard let record = try await store.item(id: identifier.rawValue) else {
                    progress.completedUnitCount = 1
                    completion.value(nil) // Apple's delete contract: already absent is success.
                    return
                }
                guard let rootID = try await store.rootID() else {
                    throw providerError(.noSuchItem)
                }
                guard let nasService else { throw providerError(.notAuthenticated) }
                if try await nasService.itemAtExactPath(relativePath: record.relativePath) == nil {
                    try await store.applyRemoteDeletion(of: record)
                    progress.completedUnitCount = 1
                    completion.value(nil)
                    await signalTransferState(for: record)
                    return
                }
                let currentItem = try await makeFileProviderItem(record, rootID: rootID)
                guard currentItem.matchesRemoteVersionForDeletion(version) else {
                    // Reject a stale deletion so macOS restores the original.
                    // -2009 is for strict content fetches and leaves deletes retrying.
                    Self.reconciliationLog.notice("deleteRejected id=\(record.id, privacy: .public) baseContentBytes=\(version.contentVersion.count) baseMetadataBytes=\(version.metadataVersion.count)")
                    throw rejectedNASDeletion(of: currentItem)
                }
                if record.isFolder, !options.contains(.recursive),
                   !(try await nasService.listChildren(of: record)).isEmpty {
                    throw providerError(.directoryNotEmpty)
                }
                namespaceActivityID = try? await store.startNamespaceActivity(
                    kind: .delete,
                    relativePath: record.relativePath
                )
                do {
                    try await nasService.delete(item: record, recursive: options.contains(.recursive))
                } catch SynologyNASError.versionConflict {
                    throw rejectedNASDeletion(of: currentItem)
                }
                try await store.applyRemoteDeletion(of: record)
                if let namespaceActivityID {
                    try? await store.completeNamespaceActivity(id: namespaceActivityID)
                }
                progress.completedUnitCount = 1
                completion.value(nil)
                Self.reconciliationLog.notice("delete replied id=\(record.id, privacy: .public)")
                await signalTransferState(for: record)
            } catch {
                if let namespaceActivityID {
                    try? await store.failNamespaceActivity(
                        id: namespaceActivityID,
                        error: error.localizedDescription
                    )
                }
                completion.value(fileProviderErrorForExtension(error))
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    private func requireReadAccess() async throws {
        guard SyncPauseState.refreshLicenseAccess() else { throw providerError(.notAuthenticated) }
        guard !SyncPauseState.isReadRestricted else {
            throw NSError(domain: "com.workbuddy.bindrive.FileProvider", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "连接配置正在更新，请稍后重试"])
        }
        if let store {
            try await NASKernelSession.requireCurrentRebuild(catalog: store, scopeID: nasService?.newFileScopeID, backingStoreIdentity: domain.backingStoreIdentity)
        }
    }

    private func mutationWriter(_ store: MetadataStore) async throws -> SyncWriterPermit {
        if !SyncPauseState.refreshLicenseAccess() {
            throw providerError(.notAuthenticated)
        }
        if SyncPauseState.isPaused {
            // The error policy maps this temporary state to a recoverable
            // system throttle while retaining the explicit pause message.
            throw NSError(
                domain: "com.workbuddy.bindrive.FileProvider",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "同步已暂停，请先在菜单栏继续同步"]
            )
        }
        let permit = try await NASKernelSession.activeWriter(catalog: store)
        try await NASKernelSession.requireCurrentRebuild(catalog: store, scopeID: nasService?.newFileScopeID, backingStoreIdentity: domain.backingStoreIdentity)
        if permit.state.mode == .kernel { return permit }
        do {
            let path=try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("uploads.sqlite")
            guard try LocalUploadIntentJournal.engineForNativeMutation(databaseURL:path) == .legacy else {
                throw LocalUploadJournalError.engineMismatch
            }
            return permit
        } catch {
            // Keep native changes queued while the new engine owns writes;
            // neither pretend success nor generate a permanent collision.
            throw NSError(domain:NSFileProviderErrorDomain,code:NSFileProviderError.serverUnreachable.rawValue,
                          userInfo:[NSLocalizedDescriptionKey:"同步引擎正在核对此操作，文件已保留"])
        }
    }

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        guard let store else {
            throw providerError(.notAuthenticated)
        }
        NSLog("BinDrive enumerator requested %@ finder=%d system=%d",
              containerItemIdentifier.rawValue, request.isFileViewerRequest ? 1 : 0,
              request.isSystemRequest ? 1 : 0)
        return GuardedEnumerator(
            containerIdentifier: containerItemIdentifier,
            store: store,
            readStore: containerItemIdentifier == .workingSet ? workingSetStore : presentationStore,
            nasService: nasService,
            manager: manager,
            supportsWriting: true,
            rebuildBackingStoreIdentity: domain.backingStoreIdentity
        )
    }

    private func signalTransferState(for item: RemoteDriveItem) async {
        await signalTransferState(parentID: item.parentID)
    }

    /// Coalesces the burst of transfer-state signals emitted while Finder
    /// creates, modifies or downloads many items in quick succession. Each
    /// affected ancestor chain is walked and signaled at most once per short
    /// window instead of once per transfer record update, which keeps open
    /// folders from re-enumerating continuously during bulk transfers.
    private func signalTransferState(parentID initialParentID: String?) async {
        guard store != nil, manager != nil else { return }
        guard await transferSignalGate.add(initialParentID) else { return }
        // Lifecycle callbacks must not hold a download slot while waiting for
        // a cosmetic refresh. Every batch shares one ancestor set and one
        // working-set signal, including files in different sibling folders.
        Task {
            try? await Task.sleep(for: .seconds(2))
            let batch = await transferSignalGate.drain()
            guard let store, let manager, let rootID = try? await store.rootID() else { return }
            await BadgeStateCache.shared.invalidate()
            do {
                let ancestors = try await store.ancestorIdentifiers(
                    startingAt: batch.map { $0.isEmpty ? rootID : $0 }
                )
                for identifier in ancestors.sorted() {
                    try? await manager.signalEnumerator(for: identifier == rootID ? .rootContainer : .init(identifier))
                }
            } catch {
                NSLog("BinDrive transfer ancestor refresh failed: %@", error.localizedDescription)
            }
            try? await manager.signalEnumerator(for: .workingSet)
        }
    }

    func performAction(
        identifier: NSFileProviderExtensionActionIdentifier,
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: Int64(max(itemIdentifiers.count, 1)))
        let completion = UncheckedSendableBox(completionHandler)
        guard let store,
              !itemIdentifiers.isEmpty,
              !itemIdentifiers.contains(.rootContainer) else {
            completion.value(providerError(.noSuchItem))
            return progress
        }

        let requestedPolicy: AvailabilityPolicy
        switch identifier.rawValue {
        case "com.workbuddy.bindrive.FileProviderActions.DownloadNow":
            requestedPolicy = .availableEvictable
        case "com.workbuddy.bindrive.FileProviderActions.KeepDownloaded":
            requestedPolicy = .keepDownloaded
        case "com.workbuddy.bindrive.FileProviderActions.ReleaseSpace":
            requestedPolicy = .cloudOnly
        default:
            completion.value(unsupportedError())
            return progress
        }

        let task = Task {
            do {
                guard let rootID = try await store.rootID() else {
                    throw providerError(.noSuchItem)
                }
                var records: [RemoteDriveItem] = []
                for itemIdentifier in itemIdentifiers {
                    guard let record = try await store.item(id: itemIdentifier.rawValue) else {
                        throw providerError(.noSuchItem)
                    }
                    // The Finder activation rule is a presentation hint; the
                    // action must not silently run after a state change such
                    // as an upload starting or the item becoming cloud-only.
                    let current = try await makeFileProviderItem(record, rootID: rootID)
                    let eligibility = current.availabilityEligibility
                    let allowed: Bool
                    let rejectionReason: String?
                    let alreadySatisfied: Bool
                    switch requestedPolicy {
                    case .availableEvictable:
                        allowed = eligibility.canDownload
                        rejectionReason = eligibility.downloadReason
                        alreadySatisfied = !current.isInTrash && !current.isUploading
                            && (record.availabilityPolicy == .keepDownloaded || (!record.isFolder && current.isDownloaded))
                    case .keepDownloaded:
                        allowed = eligibility.canKeep
                        rejectionReason = eligibility.keepReason
                        alreadySatisfied = record.availabilityPolicy == .keepDownloaded && !current.isInTrash
                    case .cloudOnly:
                        allowed = eligibility.canRelease
                        rejectionReason = eligibility.releaseReason
                        alreadySatisfied = record.availabilityPolicy == .cloudOnly
                            && !current.isInTrash
                            && eligibility.releaseReason == "已在云端且没有本地内容"
                    }
                    guard allowed || alreadySatisfied else {
                        throw NSError(
                            domain: NSFileProviderErrorDomain,
                            code: NSFileProviderError.Code.cannotSynchronize.rawValue,
                            userInfo: [NSLocalizedDescriptionKey: rejectionReason ?? "当前项目不支持此操作"]
                        )
                    }
                    records.append(record)
                }

                try await store.setUserAvailabilityPolicy(
                    itemIDs: itemIdentifiers.map(\.rawValue),
                    policy: requestedPolicy
                )
                BinDriveDarwinSignal.post(.availabilityChanged)

                guard let manager = NSFileProviderManager(for: domain) else {
                    throw providerError(.providerNotFound)
                }
                // For NAS, publishing keepDownloaded lets fileproviderd start
                // materialization. A second explicit file request here races
                // the system request and downloads the same bytes twice. The
                // menu app provides a delayed persistent fallback for stalls.

                let parents = Set(records.map { record in
                    record.parentID == rootID
                        ? NSFileProviderItemIdentifier.rootContainer
                        : NSFileProviderItemIdentifier(record.parentID ?? rootID)
                })
                let subtreeItems = try await store.itemIdentifiers(
                    inSubtrees: itemIdentifiers.map(\.rawValue)
                )
                _ = try await store.recordRemoteChangeIDs(subtreeItems)
                // Complete the custom action before waking enumerators. File
                // Provider serializes the action with metadata enumeration;
                // signaling while it is still active can acknowledge the
                // signal without consuming the changed content policy.
                completion.value(nil)
                progress.completedUnitCount = progress.totalUnitCount
                for parent in parents {
                    do {
                        try await manager.signalEnumerator(for: parent)
                    } catch {
                        NSLog("BinDrive availability parent refresh failed: %@", String(reflecting: error))
                    }
                }
                do {
                    try await manager.signalEnumerator(for: .workingSet)
                } catch {
                    NSLog("BinDrive availability working set refresh failed: %@", String(reflecting: error))
                }
            } catch is CancellationError {
                completion.value(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            } catch {
                NSLog("BinDrive action %@ failed: %@", identifier.rawValue, String(reflecting: error))
                completion.value(fileProviderErrorForExtension(error))
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    private func collisionCandidate(parentID: String, name: String,
                                    store: MetadataStore, rootID: String) async throws -> RemoteDriveItem? {
        let safeName = SynologyNASService.fileStationSafeName(name)
        if let indexed = try await store.item(parentID: parentID, name: safeName) { return indexed }
        guard let nasService else { return nil }
        let parent = parentID == rootID ? nil : try await store.item(id: parentID)
        guard parentID == rootID || parent?.isFolder == true else { return nil }
        let path = [parent?.relativePath ?? "", safeName].filter { !$0.isEmpty }.joined(separator: "/")
        guard let remote = try await nasService.itemAtExactPath(relativePath: path) else { return nil }
        return try await store.applyNASCreation(remote.rebased(parentID: parentID))
    }

    private func reconcileExistingCreation(_ existing: RemoteDriveItem, template: NSFileProviderItem,
                                          contents: URL?, options: NSFileProviderCreateItemOptions,
                                          store: MetadataStore, rootID: String) async throws -> RemoteDriveItem {
        let sameKind = existing.isFolder == (template.contentType == .folder)
        let receipt = try await store.creationReceipt(requestID: template.itemIdentifier.rawValue)
        // Do not repeatedly hash large bodies or contact the NAS for a file
        // which has no positive ownership evidence. Equal bytes cannot make
        // an unowned system identifier safe to reuse.
        var ownedBaseline: NASFileGenerationReceipt?
        if sameKind, !existing.isFolder {
            guard receipt == existing.id, let nasService,
                  let generation = try await store.fileGenerationRecord(scopeID:nasService.newFileScopeID,relativePath:existing.relativePath),
                  let baseline = generation.baseline, baseline.hasMutationAuthority,
                  baseline.remote.id == existing.id, baseline.remote.relativePath == existing.relativePath else {
                throw CreationConflictResolution.ownershipHold()
            }
            ownedBaseline = baseline
        }
        var verified = false
        var verifiedHash: String?
        var resolved = existing
        if sameKind, !existing.isFolder, let contents, let nasService {
            Self.reconciliationLog.notice("existingCreate stage=payloadMetadata id=\(existing.id, privacy: .public)")
            let size = Int64(try contents.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1)
            if size == existing.size {
                Self.reconciliationLog.notice("existingCreate stage=remoteExact id=\(existing.id, privacy: .public)")
                guard let incumbent = try await nasService.itemAtExactPath(relativePath: existing.relativePath),
                      !incumbent.isFolder else { throw providerError(.noSuchItem) }
                // Read the captured creation payload, never hydrate the visible
                // incumbent just to resolve a collision. Bound remote hashing.
                Self.reconciliationLog.notice("existingCreate stage=localHash id=\(existing.id, privacy: .public)")
                let localHash = try await Task.detached(priority: .utility) {
                    try SynologyNASService.fileMD5(contents)
                }.value
                do {
                    Self.reconciliationLog.notice("existingCreate stage=remoteHash id=\(existing.id, privacy: .public)")
                    let hash = try await withThrowingTaskGroup(of: String.self) { group in
                        group.addTask { try await nasService.serverMD5(item: incumbent) }
                        group.addTask { try await Task.sleep(for: .seconds(10)); throw URLError(.timedOut) }
                        defer { group.cancelAll() }
                        return try await group.next()!
                    }
                    if hash == localHash, let current = try await nasService.itemAtExactPath(relativePath: existing.relativePath),
                       !current.isFolder, current.size == existing.size,
                       current.eTag == incumbent.eTag, current.cTag == incumbent.cTag {
                        verified = true
                        verifiedHash = hash
                        resolved = current.rebased(id: existing.id, parentID: existing.parentID,
                            policy: existing.availabilityPolicy)
                    }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    let failure = error as NSError
                    NSLog("BinDrive create verification unavailable id=%@ domain=%@ code=%ld", existing.id, failure.domain, failure.code)
                    throw error // Unknown content is not a demonstrated conflict.
                }
            }
        }
        Self.reconciliationLog.notice("existingCreate stage=receipt id=\(existing.id, privacy: .public)")
        var ownedFile = false
        if let ownedBaseline,let verifiedHash,ownedBaseline.md5 == verifiedHash {
            ownedFile = true
        }
        var ownedDirectory = false
        if sameKind, existing.isFolder, contents == nil, receipt != existing.id,
           let owned = try await reconcileEngineDirectory(existing) {
            ownedDirectory = true
            resolved = owned.rebased(id: existing.id, parentID: existing.parentID, policy: existing.availabilityPolicy)
        }
        if sameKind, existing.isFolder, contents == nil,
           !options.contains(.mayAlreadyExist), receipt != existing.id, !ownedDirectory {
            return try await preserveDirectoryCreation(existing: existing,
                requestID: template.itemIdentifier.rawValue, receipt: receipt, store: store, rootID: rootID)
        }
        guard CreationConflictResolution.canReuseExisting(sameKind: sameKind,
            mayAlreadyExist: options.contains(.mayAlreadyExist), hasContents: contents != nil,
            completedRequest: existing.isFolder ? (receipt == existing.id || ownedDirectory) : ownedFile,
            verifiedIdenticalContents: verified) else {
            NSLog("BinDrive create collision existing=%@ import=%d payload=%d kindMatches=%d",
                  existing.id, options.contains(.mayAlreadyExist) ? 1 : 0, contents != nil ? 1 : 0, sameKind ? 1 : 0)
            throw CreationConflictResolution.ownershipHold()
        }
        NSLog("BinDrive create reconciled existing=%@ verifiedPayload=%d replay=%d", existing.id, verified ? 1 : 0, receipt == existing.id ? 1 : 0)
        return resolved
    }

    private func localDirectoryJournal(create: Bool) throws -> LocalUploadIntentJournal? {
        guard let nasService else { throw providerError(.notAuthenticated) }
        let directory = try BinDrivePaths.localUploadDirectoryURL()
        let database = directory.appendingPathComponent("uploads.sqlite")
        if !create, !FileManager.default.fileExists(atPath: database.path) { return nil }
        if create {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        return try LocalUploadIntentJournal(databaseURL: database, scopeID: nasService.newFileScopeID)
    }

    private func localDirectoryContext(relativePath: String) async throws -> LocalDirectoryContext {
        let root = try await localGenerationRoot()
        let access = NASLocalRootAccess(root)
        return try await LocalFileWork.run {
            let rootMetadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: "")
            let directory = try LocalUploadSnapshotter.metadata(root: root, relativePath: relativePath)
            guard rootMetadata.kind == .directory, directory.kind == .directory, !directory.isDataless else {
                throw NASDirectoryCommitError.localDirectoryChanged
            }
            return LocalDirectoryContext(root: root, rootKey: rootMetadata.identity,
                relativePath: relativePath, localIdentity: directory.identity, access: access)
        }
    }

    private func localGenerationRoot() async throws -> URL {
        let root: URL
        if let cached = localRootLock.withLock({ cachedLocalRoot }) { root = cached }
        else {
            guard manager != nil else { throw providerError(.serverUnreachable) }
            root = try await BoundedValueCallback<URL>.wait(seconds: 3) { [self] completion in
                self.manager?.getUserVisibleURL(for: .rootContainer, completionHandler: completion)
            }
            localRootLock.withLock { cachedLocalRoot = root }
        }
        return root
    }

    /// A confirmed native namespace operation can move a file already owned
    /// by the upload fence. Rebind only if the old local path is truly absent,
    /// the new one has a single physical link and retains the claimed identity.
    /// An ambiguous move leaves the claim and captured bodies untouched.
    private func rebindFileIdentityAfterConfirmedMove(from old: RemoteDriveItem, to new: RemoteDriveItem) async {
        guard !old.isFolder, !new.isFolder, old.id == new.id,
              old.relativePath != new.relativePath else { return }
        do {
            guard let journal = try localDirectoryJournal(create: false) else { return }
            let root = try await localGenerationRoot()
            let access = NASLocalRootAccess(root)
            defer { withExtendedLifetime(access) { } }
            if try await NASConfirmedFileMove.reconcile(root: root, journal: journal, from: old, to: new) {
                NSLog("BinDrive rearmed confirmed file move identity")
            }
        } catch {
            // A failed metadata check is not evidence of a safe move.
            NSLog("BinDrive file move identity reconciliation deferred")
        }
    }

    private func commitNativeGenerationIfAvailable(parent: RemoteDriveItem?, name: String, contents: URL,
                                                   requestID: String, modification: NASNativeModificationAuthorization?,
                                                   rootID: String, store: MetadataStore, progress: Progress,
                                                   completion: FileProviderWriteCompletion) async throws -> Bool {
        guard let nasService else { throw providerError(.notAuthenticated) }
        let path = [parent?.relativePath ?? "", name].filter { !$0.isEmpty }.joined(separator: "/")
        let root = try await localGenerationRoot()
        let access = NASLocalRootAccess(root)
        defer { withExtendedLifetime(access) { } }
        func holdUnidentifiedCreation() -> NSError {
            NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.cannotSynchronize.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "本地文件身份尚未确认，已保留内容等待路径核对"])
        }
        let local: LocalFileMetadata
        do { local = try await LocalFileWork.run { try LocalUploadSnapshotter.metadata(root: root, relativePath: path) } }
        catch LocalUploadCaptureError.system(ENOENT) {
            if try await store.fileGenerationRecord(scopeID: nasService.newFileScopeID, relativePath: path) != nil {
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                    userInfo: [NSLocalizedDescriptionKey: "等待系统交付已保护文件的当前路径，未启动另一条写入通道"])
            }
            if modification == nil { throw holdUnidentifiedCreation() }
            return false
        }
        catch {
            // New creations without physical identity must wait: the legacy
            // path cannot distinguish a real file from a numbered replay.
            NSLog("BinDrive nativeGenSkip path=%@ error=%@", path, String(describing: error))
            if modification == nil { throw holdUnidentifiedCreation() }
            return false
        }
        guard local.kind == .file, !local.isDataless else {
            if try await store.fileGenerationRecord(scopeID: nasService.newFileScopeID, relativePath: path) != nil {
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                    userInfo: [NSLocalizedDescriptionKey: "等待系统交付最新本地正文，已保护已有上传代际"])
            }
            if modification == nil { throw holdUnidentifiedCreation() }
            return false
        }
        guard let journal = try localDirectoryJournal(create: true) else {
            if modification == nil { throw holdUnidentifiedCreation() }
            return false
        }
        let storage = try BinDrivePaths.localUploadDirectoryURL()
        let progressBox = UncheckedSendableBox(progress)
        let size = Int64(try contents.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        FileOperationProgress.configureUpload(progress, totalBytes: size, fileURL: contents)
        _ = try await NASNativeFileIngress.commit(backend: nasService, store: store, journal: journal,
            root: root, storage: storage, parent: parent, name: name, requestID: requestID, contents: contents,
            modification: modification,
            progress: { done, total in FileOperationProgress.updateUpload(progressBox.value, completedBytes: done, totalBytes: total) },
            response: { [self] result in
                let item = try await makeFileProviderItem(result.item, rootID: rootID,
                    activity: result.contentsDeferred ? .uploading : .idle)
                FileOperationProgress.completeUpload(progressBox.value, totalBytes: max(result.item.size, 1))
                completion.value(item, result.contentsDeferred ? [.contents] : [], false, nil)
            })
        await signalTransferState(parentID: parent?.id ?? rootID)
        return true
    }

    private func reconcileEngineDirectory(_ existing: RemoteDriveItem) async throws -> RemoteDriveItem? {
        guard let journal = try localDirectoryJournal(create: false),
              try await journal.hasDirectoryCreation(relativePath: existing.relativePath) else { return nil }
        let context = try await localDirectoryContext(relativePath: existing.relativePath)
        guard let receipt = try await journal.directoryCreation(rootKey: context.rootKey,
            relativePath: existing.relativePath, localIdentity: context.localIdentity) else { return nil }
        guard let nasService, let current = try await nasService.itemAtExactPath(relativePath: existing.relativePath),
              NASDirectoryCommitter.matchesOwnedDirectory(current, receipt: receipt) else {
            throw NASDirectoryCommitError.ownershipUncertain
        }
        return current
    }

    private func notifyLocalDirectoryAvailable(_ path: String) async {
        guard localRootLock.withLock({ cachedLocalRoot != nil }) else { return }
        do {
            guard let journal = try localDirectoryJournal(create: false) else { return }
            let context = try await localDirectoryContext(relativePath: path)
            try await journal.parentDirectoryAvailable(rootKey: context.rootKey, relativePath: path)
        } catch {
            let ns = error as NSError
            Self.reconciliationLog.notice("directory dependency notification deferred domain=\(ns.domain, privacy: .public) code=\(ns.code)")
        }
    }

    private func preserveDirectoryCreation(existing: RemoteDriveItem, requestID: String,
                                           receipt: String?, store: MetadataStore,
                                           rootID: String) async throws -> RemoteDriveItem {
        guard let nasService, let parentID = existing.parentID else { throw providerError(.notAuthenticated) }
        // The returned identity/name is the provider's conflict resolution.
        // Replay must return that same identity instead of creating copy #2.
        if let receipt, let previous = try await store.item(id: receipt), previous.isFolder,
           previous.parentID == parentID,
           let current = try await nasService.itemAtExactPath(relativePath: previous.relativePath), current.isFolder {
            return current.rebased(id: previous.id, parentID: parentID, policy: previous.availabilityPolicy)
        }
        // A fresh request ID does not prove that a different local directory
        // exists: File Provider can replay the same creation with a new ID.
        // Do not manufacture a remote copy or tell the system to rename it.
        // Keep its pending local data for explicit identity reconciliation.
        throw NSError(domain: NSFileProviderErrorDomain,
                      code: NSFileProviderError.cannotSynchronize.rawValue,
                      userInfo: [NSLocalizedDescriptionKey: "同名目录的归属尚未确认；已保留本地和 NAS 内容，等待核对"])
    }

    private func evictAfterPolicyRefresh(
        _ itemIdentifier: NSFileProviderItemIdentifier,
        manager: NSFileProviderManager,
        refreshParents: Set<NSFileProviderItemIdentifier>,
        expected: RemoteDriveItem
    ) async throws -> Bool {
        for attempt in 0..<12 {
            try Task.checkCancellation()
            guard try await conflictWorkIsCurrent(expected) else { return false }
            do {
                try await manager.evictItem(identifier: itemIdentifier)
                return true
            } catch {
                let nsError = error as NSError
                let refreshableCodes = [
                    NSFileProviderError.Code.nonEvictable.rawValue,
                    NSFileProviderError.Code.nonEvictableChildren.rawValue
                ]
                guard nsError.domain == NSFileProviderErrorDomain,
                      refreshableCodes.contains(nsError.code),
                      attempt < 11 else {
                    throw error
                }
                for parent in refreshParents {
                    try? await manager.signalEnumerator(for: parent)
                }
                try? await manager.signalEnumerator(for: .workingSet)
                try await Task.sleep(for: .milliseconds(attempt < 3 ? 200 : 500))
            }
        }
        return false
    }

    private func requestDownloadAfterPolicyRefresh(
        _ itemIdentifier: NSFileProviderItemIdentifier,
        manager: NSFileProviderManager,
        refreshParents: Set<NSFileProviderItemIdentifier>,
        expected: RemoteDriveItem
    ) async throws -> Bool {
        for attempt in 0..<12 {
            try Task.checkCancellation()
            guard try await conflictWorkIsCurrent(expected) else { return false }
            do {
                try await manager.requestDownloadForItem(withIdentifier: itemIdentifier)
                return true
            } catch {
                let nsError = error as NSError
                guard nsError.domain == NSFileProviderErrorDomain,
                      attempt < 11 else {
                    throw error
                }
                for parent in refreshParents {
                    try? await manager.signalEnumerator(for: parent)
                }
                try? await manager.signalEnumerator(for: .workingSet)
                try await Task.sleep(for: .milliseconds(attempt < 3 ? 200 : 500))
            }
        }
        return false
    }

    private func conflictWorkIsCurrent(_ expected: RemoteDriveItem) async throws -> Bool {
        guard let store, let current = try await store.item(id: expected.id) else { return false }
        return !current.isDeleted && !current.isFolder
            && current.relativePath == expected.relativePath && current.eTag == expected.eTag
            && current.cTag == expected.cTag
            && current.size == expected.size && current.availabilityPolicy == expected.availabilityPolicy
    }

    private func unsupportedError() -> Error {
        NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
    }

    private func providerError(_ code: NSFileProviderError.Code) -> Error {
        NSError(domain: NSFileProviderErrorDomain, code: code.rawValue)
    }

    private func makeFileProviderItem(
        _ record: RemoteDriveItem,
        rootID: String,
        activity: FileProviderActivityState? = nil,
        nativeResponseReady: Bool = false,
        locallyCompleteOverride: Bool? = nil
    ) async throws -> FileProviderItem {
        guard let store = presentationStore ?? store else { throw providerError(.notAuthenticated) }
        var resolvedActivity: FileProviderActivityState
        if let activity { resolvedActivity = activity }
        else {
            let revision = try await store.transferActivityRevision()
            let snapshot = try await BadgeStateCache.shared.activity(store: store, revision: revision)
            resolvedActivity = snapshot.index.resolve(relativePath: record.relativePath, isFolder: record.isFolder)
        }
        if !nativeResponseReady, resolvedActivity == .idle, let nasService,
           try await store.needsNativeContentConfirmation(scopeID: nasService.newFileScopeID, item: record) {
            resolvedActivity = .uploading
        }
        let observedComplete = try await BadgeStateCache.shared.locallyCompleteItemIDs(
                itemIDs: [record.id],
                store: store
            ).contains(record.id)
        let persistedCreatedAt: Date?
        if let createdAt = record.createdAt {
            persistedCreatedAt = createdAt
        } else {
            persistedCreatedAt = (try? await store.creationDates(itemIDs: [record.id]))?[record.id]
        }
        let persistedPermissions: NASItemPermissions?
        if let permissions = record.permissions {
            persistedPermissions = permissions
        } else {
            persistedPermissions = (try? await store.itemPermissions(itemIDs: [record.id]))?[record.id]
        }
        return FileProviderItem.remote(
            record,
            rootID: rootID,
            activity: resolvedActivity,
            isLocallyComplete: locallyCompleteOverride ?? observedComplete,
            createdAt: persistedCreatedAt,
            permissions: persistedPermissions
        )
    }

}

/// File Provider callbacks may only return errors from system-supported domains.
/// Keep backend-specific diagnostics in the provider logs and translate their
/// user-facing result into the closest File Provider recovery category.
func fileProviderErrorForExtension(_ error: Error) -> Error {
    NASProviderErrorPolicy.map(error)
}

/// Retain Apple's recovery item so Finder can restore the local entry, while
/// explaining the actual safety hold instead of showing only error -1006.
func rejectedNASDeletion(of item: NSFileProviderItem, message: String = "删除未同步：无法确认删除基准与当前远端版本一致，远端原件已保留；请等待 Finder 恢复后核对并重新删除") -> NSError {
    let system = NSError.fileProviderErrorForRejectedDeletion(of: item)
    var info = system.userInfo
    info[NSLocalizedDescriptionKey] = message
    return NSError(domain: system.domain, code: system.code, userInfo: info)
}

private actor HydrationProgressCoalescer {
    static let shared = HydrationProgressCoalescer()

    private var lastReportedAt: [String: Date] = [:]
    func begin(attempt: HydrationAttempt) {
        lastReportedAt[attempt.token] = .distantPast
    }

    func report(attempt: HydrationAttempt, bytes: Int64, store: MetadataStore) async {
        guard let previous = lastReportedAt[attempt.token] else { return }
        let now = Date()
        if now.timeIntervalSince(previous) < 0.25 {
            return
        }
        lastReportedAt[attempt.token] = now
        try? await store.markHydrationProgress(attempt: attempt, bytes: bytes)
    }

    func complete(attempt: HydrationAttempt, bytes: Int64, store: MetadataStore) async {
        lastReportedAt.removeValue(forKey: attempt.token)
        try? await store.markHydrationCompleted(attempt: attempt, bytes: bytes)
    }

    func deferAttempt(_ attempt: HydrationAttempt, store: MetadataStore) async {
        lastReportedAt.removeValue(forKey: attempt.token)
        _ = try? await store.deferHydrationAttempt(attempt)
    }

    func fail(attempt: HydrationAttempt, error: String, store: MetadataStore) async {
        lastReportedAt.removeValue(forKey: attempt.token)
        try? await store.markHydrationFailed(attempt: attempt, error: error)
    }
}

private enum FileProviderRuntimeError: LocalizedError {
    case downloadSizeMismatch(expected: Int64, actual: Int64)

    var errorDescription: String? {
        switch self {
        case let .downloadSizeMismatch(expected, actual):
            "下载大小校验失败：应为 \(expected)，实际为 \(actual)"
        }
    }
}

// MARK: - Historical domain import (never entered by normal creation)
private extension FileProviderExtension {
    func reconcileImportCreation(kernel: NASKernelSession, store: MetadataStore, manager: NSFileProviderManager,
                                 nasService: SynologyNASService, root: URL, rootID: String, parentID: String,
                                 itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, url: URL?,
                                 options: NSFileProviderCreateItemOptions, completion: FileProviderWriteCompletion,
                                 progressBox: UncheckedSendableBox<Progress>, kernelStage: inout String,
                                 missingParentNeedsCreation: inout Bool) async throws {
        if NASKernelSession.provisionalReimportEnabled,
           options.contains(.mayAlreadyExist) {
            kernelStage = "provisionalPreflight"
            guard !options.contains(.deletionConflicted),
                  itemTemplate.parentItemIdentifier != .trashContainer,
                  itemTemplate.parentItemIdentifier != .workingSet,
                  !(itemTemplate.parentItemIdentifier == .rootContainer && itemTemplate.filename == ".Trash") else { throw KernelError.notReady }
            let requestID = itemTemplate.itemIdentifier.rawValue
            let body: RebuildProvisionalReservation.Body = itemTemplate.contentType == .folder ? .directory : (url == nil ? .dataless : .protectedFile)
            if body == .directory, url != nil { throw KernelError.conflict }
            // Validate the entire system template before consuming
            // a capture slot. The real payload is captured below.
            let dummy: KernelNativePayload? = body == .protectedFile ? .init(id: "preflight", requestID: requestID,
                captureID: "preflight", sha256: String(repeating: "0", count: 64), md5: String(repeating: "0", count: 32),
                byteCount: (itemTemplate.documentSize ?? nil)?.int64Value ?? 0) : nil
            _ = try RebuildProvisionalTemplate.capture(itemTemplate, fields: fields, body: body, payload: dummy, policy: nil)
            let journal = try await NASKernelSession.openProvisionalJournal(catalog: store, scopeID: nasService.newFileScopeID,
                domainID: domain.identifier.rawValue, backingStoreIdentity: domain.backingStoreIdentity)
            let requestLock = try await journal.acquireRequestLock(requestID: requestID)
            defer { withExtendedLifetime(requestLock) {} }
            let parent = itemTemplate.parentItemIdentifier.rawValue
            if itemTemplate.parentItemIdentifier != .rootContainer {
                if parent.hasPrefix(RebuildProvisionalStore.providerIDPrefix) {
                    guard let reservedParent = try await journal.reservation(provisionalID: parent), reservedParent.body == .directory else { throw KernelError.notReady }
                } else {
                    guard let currentParent = try await store.item(id: parent), currentParent.isFolder, !currentParent.isDeleted,
                          try await store.unclaimedRebuildItemIDs([parent]).isEmpty else { throw KernelError.notReady }
                }
            }
            let payload: KernelNativePayload?
            if let url {
                kernelStage = "provisionalCapture"
                payload = try await kernel.protectProvisional(contents: url, requestID: requestID, journal: journal,
                    root: root, backingStoreIdentity: domain.backingStoreIdentity, lock: requestLock)
            } else { payload = nil }
            let template = try RebuildProvisionalTemplate.capture(itemTemplate, fields: fields, body: body, payload: payload, policy: nil)
            let reservation = try await kernel.reserveProvisional(requestID: requestID, parentID: parent,
                name: itemTemplate.filename, body: body, payload: payload, template: template.encoded(), journal: journal,
                root: root, backingStoreIdentity: domain.backingStoreIdentity, lock: requestLock)
            let item = try RebuildProvisionalItem(reservation: reservation)
            try await journal.preparePresentation(requestID: requestID, contentVersion: item.itemVersion.contentVersion,
                                                  metadataVersion: item.itemVersion.metadataVersion)
            try Task.checkCancellation()
            let replied = try requestLock.withVerifiedLock(requestID: requestID) {
                completion.value(item, item.pendingFields, false, nil)
            }
            if replied { progressBox.value.completedUnitCount = 1 }
            return
        }
        let allowRemoval = options.contains(.mayAlreadyExist)
        do {
            kernelStage = "lookupParent"
            guard let parent = try await store.item(id: parentID) else {
                let systemContainer = itemTemplate.parentItemIdentifier == .rootContainer ||
                    itemTemplate.parentItemIdentifier == .trashContainer ||
                    itemTemplate.parentItemIdentifier == .workingSet
                let known: Bool
                do { known = try await kernel.isKnownRebuildParent(parentID) }
                catch {
                    if let count = Self.rebuildSourceResolver.sampledCount("missingParentLookupFailed") {
                        let failure = error as NSError
                        Self.reconciliationLog.notice("missing parent event=lookupFailed count=\(count, privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                    }
                    throw error
                }
                let reason: String
                if itemTemplate.parentItemIdentifier == .trashContainer { reason = "trash" }
                else if itemTemplate.parentItemIdentifier == .rootContainer { reason = "root" }
                else if itemTemplate.parentItemIdentifier == .workingSet { reason = "workingSet" }
                else { reason = known ? "known" : "unknown" }
                if let count = Self.rebuildSourceResolver.sampledCount("missingParent-" + reason) {
                    Self.reconciliationLog.notice("missing parent event=\(reason, privacy: .public) count=\(count, privacy: .public)")
                }
                if !systemContainer, !known, allowRemoval, itemTemplate.contentType != .folder, url == nil {
                    let documentKey = RebuildDocumentIDCorrelation.Key(domain: domain.identifier.rawValue, rootPath: root.standardizedFileURL.path)
                    let directoryKey = RebuildDirectoryIDCorrelation.Key(domain: domain.identifier.rawValue, rootPath: root.standardizedFileURL.path)
                    let correlationValid: @Sendable () -> Bool = {
                        Self.rebuildDocumentCorrelation.allowsExisting(key: documentKey) &&
                        Self.rebuildDirectoryCorrelation.allowsExisting(key: directoryKey)
                    }
                    if correlationValid(), let source = try await kernel.resolveApprovedOrphanInMissingParent(
                        requestID: itemTemplate.itemIdentifier.rawValue, parentID: parentID, root: root, correlationValid: correlationValid) {
                        kernelStage = "missingParentRecovery"
                        try await kernel.recoverApprovedOrphanInMissingParent(sourceProof: source,
                            requestID: itemTemplate.itemIdentifier.rawValue, parentID: parentID, root: root,
                            backingStoreIdentity: domain.backingStoreIdentity,
                            tagData: fields.contains(.tagData) ? (itemTemplate.tagData ?? nil) : nil,
                            correlationValid: correlationValid)
                        completion.value(nil, [], false, nil)
                        progressBox.value.completedUnitCount = 1
                        return
                    }
                }
                if RebuildMissingParentRoute.shouldRequestParentCreation(isSystemContainer: systemContainer, knownToRebuild: known) {
                    // In the create callback this asks the system to
                    // create the missing parent before retrying the child.
                    missingParentNeedsCreation = true
                    throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemTemplate.parentItemIdentifier)
                }
                throw KernelError.notReady
            }
            guard parent.isFolder, !parent.isDeleted else { throw KernelError.conflict }
            let hintedPath = [parent.isRoot ? "" : parent.relativePath, itemTemplate.filename]
                .filter { !$0.isEmpty }.joined(separator: "/")
            if RebuildSourceIdentity.isSystemTrashPath(hintedPath) {
                // Do not occupy a scarce unresolved system URL
                // slot for the separate system trash namespace.
                // The kernel independently rechecks the real path.
                kernelStage = "systemTrashBoundary"
                throw KernelError.notReady
            }
            // A collision can make the template's intended name
            // differ from the actual source on disk. Resolve the
            // native request itself after the native callback has
            // returned, then recheck its physical generation.
            kernelStage = "sourceURL"
            let requestID = itemTemplate.itemIdentifier.rawValue
            guard let sourceProof = await rebuildResolvedSource(manager: manager, root: root, parentID: parentID,
                parentPath: parent.relativePath, ownerRequestID: requestID, lookupID: requestID, fields: fields, completion: completion,
                kernel: kernel, allowReviewedOrphanFallback: itemTemplate.contentType != .folder && (allowRemoval || url != nil), hasContents: url != nil,
                reviewedDirectoryName: allowRemoval && itemTemplate.contentType == .folder && url == nil ? itemTemplate.filename : nil) else { return }
            if sourceProof.documentIDRequiresCorrelation {
                let correlationKey = RebuildDocumentIDCorrelation.Key(domain: domain.identifier.rawValue, rootPath: root.standardizedFileURL.path)
                guard Self.rebuildDocumentCorrelation.allowsExisting(key: correlationKey) else { throw KernelError.notReady }
            }
            if sourceProof.verifiedDirectoryFileID != nil {
                let correlationKey = RebuildDirectoryIDCorrelation.Key(domain: domain.identifier.rawValue, rootPath: root.standardizedFileURL.path)
                guard Self.rebuildDirectoryCorrelation.allowsExisting(key: correlationKey) else { throw KernelError.notReady }
            }
            let sourceURL = sourceProof.sourceURL
            guard let effectiveName = RebuildSourceIdentity.callbackSourceName(root: root, parentRelativePath: parent.relativePath, source: sourceURL) else { throw KernelError.conflict }
            if NASUploadPolicy.keepsLocalOnly(name: effectiveName, isFolder: itemTemplate.contentType == .folder) {
                throw providerError(.excludedFromSync)
            }
            var existingCandidateURL: URL?
            kernelStage = "candidateURL"
            if let candidate = try await store.item(parentID: parentID, name: effectiveName),
               try await kernel.requiresReimportCandidateURL(parentID: parentID, name: effectiveName, root: root) {
                // A previously claimed ID may only be adopted if
                // both system URLs resolve to this same source.
                guard let existingProof = await rebuildResolvedSource(manager: manager, root: root, parentID: parentID,
                    parentPath: parent.relativePath, ownerRequestID: requestID, lookupID: candidate.id, fields: fields, completion: completion, kernel: kernel) else { return }
                existingCandidateURL = existingProof.sourceURL
            }
            kernelStage = "reimport"
            let ready = try await kernel.reimportCallback(contents: url, sourceURL: sourceURL, sourceProof: sourceProof, existingCandidateURL: existingCandidateURL, requestID: requestID,
                parentID: parentID, name: effectiveName, isFolder: itemTemplate.contentType == .folder,
                root: root, backingStoreIdentity: domain.backingStoreIdentity, allowMissingPlaceholderRemoval: allowRemoval,
                tagData: fields.contains(.tagData) ? (itemTemplate.tagData ?? nil) : nil,
                isDocumentCorrelationValid: { Self.rebuildDocumentCorrelation.allowsExisting(key: .init(domain: self.domain.identifier.rawValue, rootPath: root.standardizedFileURL.path)) },
                isDirectoryCorrelationValid: { Self.rebuildDirectoryCorrelation.allowsExisting(key: .init(domain: self.domain.identifier.rawValue, rootPath: root.standardizedFileURL.path)) })
            let replied: Bool
            if let item = ready.item {
                replied = completion.value(try await makeFileProviderItem(item, rootID: rootID, activity: .idle,
                    nativeResponseReady: true, locallyCompleteOverride: ready.hasLocalBody), [], false, nil)
            } else {
                replied = completion.value(nil, [], false, nil)
            }
            guard replied else { return }
            progressBox.value.completedUnitCount = 1
            try? await kernel.deliveredReimport(ready)
            await signalTransferState(parentID: parentID)
            return
        }
    }
}
