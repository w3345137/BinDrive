import AppKit
import CFNetwork
import Darwin
@preconcurrency import FileProvider
import Foundation
import Observation
import OSLog
import BinDriveAuth
import BinDriveCore
import BinDriveSyncKernel

/// Lightweight wakeup primitive backed by a lock so background loops can stay
/// asleep for long idle fallback intervals while waking in <1ms on Darwin signals.
final class AvailabilityWakeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    private var waiter: CheckedContinuation<Void, Never>?

    func signal() {
        let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
            if let waiter {
                self.waiter = nil
                return waiter
            }
            pending = true
            return nil
        }
        continuation?.resume()
    }

    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        let alreadyPending = lock.withLock { () -> Bool in
            if pending { pending = false; return true }
            return false
        }
        if alreadyPending { return }
        let timeoutTask = Task {
            do {
                try await Task.sleep(for: duration)
                self.signal()
            } catch {}
        }
        defer { timeoutTask.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResumeNow = lock.withLock { () -> Bool in
                    if pending {
                        pending = false
                        return true
                    }
                    self.waiter = continuation
                    return false
                }
                if shouldResumeNow {
                    continuation.resume()
                }
            }
        } onCancel: {
            self.signal()
        }
        try Task.checkCancellation()
    }
}

extension AppModel {
    /// Materializes only directories required by an explicit "keep downloaded"
    /// policy. Ordinary Finder navigation enumerates the imported NAS manifest
    /// directly from local SQLite and never enters this worker.
    func startAvailabilityActions(store: MetadataStore, service: SynologyNASService) {
        guard availabilityActionTask == nil, let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        startNASHealthMonitoring(store: store, service: service)
        Task { [weak self] in
            await self?.refreshPinnedBadgeMigration(store: store)
        }
        remoteRecoveryTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    // The sealed migration retains these journals for the
                    // kernel. Do not repeatedly traverse/replay them through
                    // the retired FileStation writer after ownership changes.
                    if try SyncWriterFence.production().state().mode == .kernel { return }
                    if SyncPauseState.isPaused {
                        try await Task.sleep(for: .seconds(10))
                        continue
                    }
                    do { try await service.recoverContentReplacements(store: store,
                        shouldStartOperation: { !SyncPauseState.isPaused }) }
                    catch is CancellationError { return }
                    catch { self?.reportTelemetryFailure(error, source: "contentRecovery") }
                    for operation in try await store.pendingNamespaceOperations() {
                        guard !SyncPauseState.isPaused else { break }
                        do {
                            let recovered = try await service.executeNamespaceOperation(operation, recoveryStore: store,
                                rootID: SynologyNASService.rootID, shouldStartOperation: { !SyncPauseState.isPaused })
                            await self?.localUploadRuntime?.confirmedFileMove(from: operation.original, to: recovered)
                            try? await manager.signalEnumerator(for: .workingSet)
                        } catch NASRecoveryControlError.paused { break }
                        catch MetadataStoreError.operationBusy { continue }
                        catch SynologyNASError.api(414) {
                            try? await manager.signalEnumerator(for: .workingSet)
                        }
                        catch is CancellationError { return }
                        catch { self?.reportTelemetryFailure(error, source: "namespaceRecovery") }
                    }
                    if !SyncPauseState.isPaused {
                        try await service.confirmRecoveredNamespaceActivities(store: store)
                    }
                } catch { self?.reportTelemetryFailure(error, source: "remoteRecovery") }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
        startPinnedFileRepair(manager: manager)
        keepDownloadActionTask = Task { [weak self] in
            let wake = AvailabilityWakeSignal()
            let darwinToken = BinDriveDarwinSignal.observe(.availabilityChanged) { wake.signal() }
            defer { _ = darwinToken }
            while !Task.isCancelled {
                do {
                    let pins = try await store.pendingKeepDownloadedActionIDs()
                    for id in pins {
                        try Task.checkCancellation()
                        guard let token = try await store.availabilityActionToken(itemID: id, kind: "keep") else { continue }
                        do {
                            guard let item = try await store.item(id: id),
                                  !NASUploadPolicy.keepsLocalOnly(name: item.name, isFolder: item.isFolder),
                                  item.availabilityPolicy == .keepDownloaded || item.availabilityPolicy == .availableEvictable else {
                                try await store.completeKeepDownloadedAction(itemID: id, token: token); continue
                            }
                            let requestedPolicy = item.availabilityPolicy
                            try await BoundedCallback.wait { manager.signalEnumerator(for: .workingSet, completionHandler: $0) }
                            if item.isFolder {
                                if requestedPolicy == .keepDownloaded {
                                    guard try await store.availabilityWorkIsCurrent(item, actionID: id, kind: "keep", token: token) else { continue }
                                    try await BoundedCallback.wait { manager.requestDownloadForItem(withIdentifier: .init(id), completionHandler: $0) }
                                    if try await !store.completeVerifiedFolderDownload(itemID: id, token: token) {
                                        try await store.deferKeepDownloadVerification(itemID: id, token: token)
                                    }
                                } else {
                                    // One-shot "立即下载" on a folder: request temporary download
                                    // without creating a permanent pin rule.
                                    try await BoundedCallback.wait { manager.requestDownloadForItem(withIdentifier: .init(id), completionHandler: $0) }
                                    try await store.completeKeepDownloadedAction(itemID: id, token: token)
                                }
                            } else {
                                // Explicit user intent must not wait for the global
                                // materialized-set snapshot or discretionary background
                                // repair. A coordinated read also verifies the real file,
                                // rather than trusting a snapshot taken before eviction.
                                guard try await store.availabilityActionToken(itemID: id, kind: "keep") == token,
                                      try await store.item(id: id)?.availabilityPolicy == requestedPolicy else { continue }
                                let url = try await manager.boundedUserVisibleURL(for: .init(id))
                                try await PinnedFileMaterializer(url: url, expectedSize: item.size).materialize()
                                try Task.checkCancellation()
                                guard try await store.recordVerifiedLocalFileIfCurrent(item, keepActionToken: token) else { continue }
                                try await Self.signalLocalPresenceChanges([id], store: store, manager: manager)
                            }
                        } catch is CancellationError { return }
                        catch {
                            try await store.deferAvailabilityAction(itemID: id, kind: "keep", token: token, failed: true)
                            self?.availabilityActionMessage = "本地下载请求待重试：" + error.localizedDescription
                        }
                    }
                    try await wake.sleep(for: .seconds(pins.isEmpty ? 30 : 1))
                } catch is CancellationError { return }
                catch {
                    self?.reportTelemetryFailure(error, source: "downloadActions")
                    do { try await wake.sleep(for: .seconds(10)) } catch { return }
                }
            }
        }
        availabilityActionTask = Task { [weak self] in
            let wake = AvailabilityWakeSignal()
            let darwinToken = BinDriveDarwinSignal.observe(.availabilityChanged) { wake.signal() }
            defer { _ = darwinToken }
            while !Task.isCancelled {
                do {
                    await self?.importPendingReleaseIntents(store: store)
                    let releases = try await store.pendingReleaseSpaceActionIDs()
                    for id in releases {
                        guard let batch = try await store.releaseSpaceBatch(itemID: id, limit: 32) else { continue }
                        let releaseScope = try await store.item(id: id)
                        if releaseScope == nil && batch.ids.isEmpty,
                           try await store.finishReleaseSpaceAction(itemID: id, token: batch.token, failureCount: 0, onlyIfDeleted: true) {
                            continue
                        }
                        self?.availabilityActionMessage = "正在释放空间，进度已保存"
                        let rootURL = try await manager.boundedUserVisibleURL(for: .rootContainer)
                        let observationRevision = try await store.localObservationRevision()
                        let batchStarted = ContinuousClock.now
                        var released: [String] = []
                        var observedEvicted: [String] = []
                        var verifiedPaths: [String: String] = [:]
                        var verifiedItems: [String: RemoteDriveItem] = [:]
                        for (batchIndex, fileID) in batch.ids.enumerated() {
                            // Commit observations before another slow system operation.
                            // Remaining rows stay pending and are picked up next pass.
                            if batchIndex > 0 && batchStarted.duration(to: .now) >= .seconds(1) { break }
                            try Task.checkCancellation()
                            guard try await store.availabilityActionToken(itemID: id, kind: "release") == batch.token else { break }
                            guard let file = try await store.item(id: fileID), file.availabilityPolicy == .cloudOnly else {
                                released.append(fileID); continue
                            }
                            do {
                                // Releasing storage preserves the directory namespace. Apple's
                                // directory eviction discards its listing and forces a new
                                // enumeration on next access; OneDrive's eligible-item path
                                // likewise limits content eviction to ordinary files.
                                if releaseScope?.containsReleaseTarget(file) != true {
                                    released.append(fileID); continue
                                }
                                if let protection = try ReleaseTargetValidator.protection(root: rootURL, relativePath: file.relativePath) {
                                    throw protection
                                }
                                let alreadyEvicted = try await Task.detached(priority: .utility) {
                                    try EvictionCompletionVerifier.isAlreadyEvicted(root: rootURL, relativePath: file.relativePath)
                                }.value
                                if alreadyEvicted != true {
                                    guard let self else { throw CancellationError() }
                                    if self.systemPendingObservedAt.map({ Date().timeIntervalSince($0) < Self.systemPendingFreshnessInterval }) == true,
                                       self.systemUploadPendingIdentifiers?.contains(fileID) == true {
                                        try await store.waitForSystemReleaseConfirmation(ReleaseIssue(actionID: id, itemID: fileID,
                                            token: batch.token, relativePath: file.relativePath, reason: .uploadConfirmation)
                                            .withSystemStatus(self.systemUploadStatusDetails[fileID] ?? "仍有待确认的元数据或正文"))
                                        continue
                                    }
                                    try await self.evictAfterPolicyRefresh(file, actionID: id, token: batch.token, store: store, manager: manager, rootURL: rootURL)
                                    let visibleURL = try await manager.boundedUserVisibleURL(for: .init(file.id))
                                    if let protection = try ReleaseTargetValidator.protection(root: rootURL, relativePath: file.relativePath, visibleURL: visibleURL) { throw protection }
                                    try await EvictionCompletionVerifier.waitUntilEvicted {
                                        try await Task.detached(priority: .utility) {
                                            try EvictionCompletionVerifier.isDataless(at: visibleURL)
                                        }.value
                                    }
                                }
                                guard try await store.availabilityActionToken(itemID: id, kind: "release") == batch.token,
                                      try await store.item(id: fileID)?.availabilityPolicy == .cloudOnly else { continue }
                                observedEvicted.append(fileID)
                                verifiedPaths[fileID] = file.relativePath
                                verifiedItems[fileID] = file
                                released.append(fileID)
                            } catch AvailabilityWorkError.stale { continue }
                            catch is CancellationError { throw CancellationError() }
                            catch let protection as ReleaseTargetProtection {
                                let issue = ReleaseIssue(actionID: id, itemID: fileID, token: batch.token,
                                    relativePath: file.relativePath, reason: protection.reason, detail: protection.detail)
                                    .withSystemStatus(self?.systemUploadPendingIdentifiers?.contains(fileID) == true
                                        ? (self?.systemUploadStatusDetails[fileID] ?? "仍有待确认的元数据或正文") : nil)
                                try await store.holdReleaseForProtection(issue)
                            }
                            catch {
                                let path = rootURL.appendingPathComponent(file.relativePath)
                                let links = ReleaseFailureClassifier.linkCount(at: path)
                                let (reason, failure) = ReleaseFailureClassifier.classify(error, linkCount: links)
                                let issue = ReleaseIssue(actionID: id, itemID: fileID, token: batch.token,
                                    relativePath: file.relativePath, reason: reason, errorDomain: failure.domain,
                                    errorCode: failure.code, detail: failure.localizedDescription
                                        + (links > 1 ? "；检测到 \(links) 个硬链接，未断开链接" : ""))
                                if reason == .uploadConfirmation {
                                    try await store.waitForSystemReleaseConfirmation(issue)
                                } else {
                                    try await store.recordReleaseFailure(actionID: id, itemID: fileID, token: batch.token, error: String(reflecting: error))
                                    try await store.recordReleaseIssue(issue)
                                }
                            }
                        }
                        // One local observation transaction and one reliable
                        // change signal per batch, not a working-set burst for
                        // every already-cloud-only entry in the NAS manifest.
                        if try await store.availabilityActionToken(itemID: id, kind: "release") == batch.token {
                            let verifiedSet = Set(observedEvicted)
                            let changed = try await store.recordReleaseBatch(actionID: id, token: batch.token,
                                verifiedIDs: observedEvicted, skippedIDs: released.filter { !verifiedSet.contains($0) },
                                observationRevision: observationRevision, verifiedPaths: verifiedPaths, verifiedItems: verifiedItems)
                            if !changed.isEmpty {
                                try await Self.signalLocalPresenceChanges(changed, store: store, manager: manager)
                            }
                        }
                        if try await store.releaseSpaceIsComplete(itemID: id, token: batch.token) {
                            let failures = try await store.releaseSpaceTerminalFailureCount(actionID: id, token: batch.token)
                            try await store.finishReleaseSpaceAction(itemID: id, token: batch.token, failureCount: failures)
                            if failures > 0 {
                                let text = "其余空间已释放，\(failures) 项未释放"
                                self?.releaseCompletionNote = (text, Date().addingTimeInterval(60))
                            }
                        } else {
                            let progress = try await store.releaseProgress(actionID: id)
                            self?.availabilityActionMessage = progress?.statusText
                            if batch.ids.isEmpty {
                                try await store.deferAvailabilityAction(itemID: id, kind: "release", token: batch.token, failed: false, idleDelay: releaseScope == nil ? 60 : 2)
                            }
                        }
                    }
                    if releases.isEmpty {
                        if let note = self?.releaseCompletionNote, Date() < note.until {
                            self?.availabilityActionMessage = note.text
                        } else { self?.availabilityActionMessage = nil }
                    }
                    // Small scheduling yield while making progress. When idle,
                    // wait on Darwin availability signals with a 15s fallback
                    // (which also services 30s post-upload auto-release timers).
                    try await wake.sleep(for: .milliseconds(releases.isEmpty ? 15_000 : 250))
                } catch is CancellationError { return }
                catch {
                    self?.availabilityActionMessage = "空间操作等待恢复：" + error.localizedDescription
                    do { try await wake.sleep(for: .seconds(30)) } catch { return }
                }
            }
        }
    }

    /// A working-set notification alone may leave an already open Finder
    /// directory displaying its cached item. Publish verified presence to the
    /// visible directory chain as well, after its durable journal commit.
    /// Finder Quick Actions cannot take the database writer lock while the
    /// menu app or File Provider is busy. They leave small intent files; this
    /// loop imports them on its next pass and retries if the writer is busy.
    func importPendingReleaseIntents(store: MetadataStore) async {
        do {
            let (intents, malformed) = try ReleaseIntentQueue.pending()
            for url in malformed { ReleaseIntentQueue.remove(url) }
            for entry in intents {
                do {
                    _ = try await store.queueReleaseAfterUpload(
                        itemID: entry.intent.itemID,
                        relativePath: entry.intent.relativePath,
                        now: entry.intent.createdAt
                    )
                    _ = try? await store.recordRemoteChangeIDs([entry.intent.itemID])
                    if let manager = NSFileProviderManager(for: Self.nasDomain) {
                        manager.signalEnumerator(for: .workingSet) { _ in }
                    }
                    ReleaseIntentQueue.remove(entry.url)
                } catch {
                    NSLog("BinDrive release intent import deferred: %@", error.localizedDescription)
                }
            }
        } catch {
            NSLog("BinDrive release intent scan failed: %@", error.localizedDescription)
        }
    }

    static func signalLocalPresenceChanges(
        _ identifiers: [String], store: MetadataStore, manager: NSFileProviderManager
    ) async throws {
        let rootID = try await store.rootID()
        var parents = Set<String>()
        for id in identifiers {
            var parent = try await store.item(id: id)?.parentID
            while let current = parent, parents.insert(current).inserted {
                if current == rootID { break }
                parent = try await store.item(id: current)?.parentID
            }
        }
        var failure: Error?
        for parent in parents.sorted() {
            let target: NSFileProviderItemIdentifier = parent == rootID ? .rootContainer : .init(parent)
            do { try await BoundedCallback.wait { manager.signalEnumerator(for: target, completionHandler: $0) } }
            catch { if failure == nil { failure = error } }
        }
        do { try await BoundedCallback.wait { manager.signalEnumerator(for: .workingSet, completionHandler: $0) } }
        catch { if failure == nil { failure = error } }
        if let failure { throw failure }
    }

    enum AvailabilityWorkError: Error { case stale }

    func evictAfterPolicyRefresh(
        _ file: RemoteDriveItem,
        actionID: String,
        token: Double,
        store: MetadataStore,
        manager: NSFileProviderManager,
        rootURL: URL
    ) async throws {
        let identifier = NSFileProviderItemIdentifier(file.id)
        let rootID = try await store.rootID()
        let parent: NSFileProviderItemIdentifier = file.parentID == rootID
            ? .rootContainer : .init(file.parentID ?? rootID ?? "")
        try await PolicyRefreshEviction.perform(refresh: {
            // Publish the updated cloud-only contentPolicy to File Provider's
            // change log before signaling; without a change entry, fileproviderd
            // keeps the old pinned contentPolicy and rejects evictItem with -2008.
            _ = try await store.recordRemoteChangeIDs([file.id])
            try await BoundedCallback.wait { manager.signalEnumerator(for: parent, completionHandler: $0) }
            try await BoundedCallback.wait { manager.signalEnumerator(for: .workingSet, completionHandler: $0) }
        }, evict: {
            try Task.checkCancellation()
            guard try await store.availabilityWorkIsCurrent(file, actionID: actionID, kind: "release", token: token) else {
                throw AvailabilityWorkError.stale
            }
            let visibleURL = try await manager.boundedUserVisibleURL(for: identifier)
            if let protection = try ReleaseTargetValidator.protection(root: rootURL, relativePath: file.relativePath, visibleURL: visibleURL) { throw protection }
            try await BoundedCallback.wait { manager.evictItem(identifier: identifier, completionHandler: $0) }
        })
    }

    func startPinnedFileRepair(manager: NSFileProviderManager) {
        guard pinnedFileRepairTasks.isEmpty else { return }
        let pinStoreProvider = PinnedRepairStoreProvider()
        // Pipeline native scheduling in pairs, but perform at most one forced
        // coordinated read. Leave native callbacks available for Finder opens.
        pinnedFileRepairTasks = (0..<1).map { _ in
            Task { [weak self] in
                let wake = AvailabilityWakeSignal()
                let darwinToken = BinDriveDarwinSignal.observe(.availabilityChanged) { wake.signal() }
                defer { _ = darwinToken }
                var pendingSignals: [String] = []
                var lastSignalFlush = Date.distantPast
                while !Task.isCancelled {
                    do {
                        guard self?.isPaused == false, self?.transportReady == true,
                              self?.materializedSnapshotReady == true else {
                            if !pendingSignals.isEmpty, let pinStore = try? await pinStoreProvider.store() {
                                try? await Self.signalLocalPresenceChanges(pendingSignals, store: pinStore, manager: manager)
                                pendingSignals.removeAll()
                                lastSignalFlush = Date()
                            }
                            try await wake.sleep(for: .seconds(15)); continue
                        }
                        let pinStore = try await pinStoreProvider.store()
                        let candidates = try await pinStore.reserveMissingPinnedFiles(limit: 2)
                        let scheduled = candidates.map { candidate in
                            Task { () throws -> URL? in
                                try Task.checkCancellation()
                                guard let expected = try await pinStore.item(id: candidate.remoteID),
                                      expected.availabilityPolicy == .keepDownloaded,
                                      expected.relativePath == candidate.relativePath, expected.size == candidate.expectedSize,
                                      expected.eTag == candidate.expectedETag, expected.cTag == candidate.attempt?.expectedCTag
                                else { return nil }
                                let id = NSFileProviderItemIdentifier(candidate.remoteID)
                                return try await Self.pinnedRepairRequests.request(key: candidate.remoteID, maximumForCaller: 2) { completion in
                                    PinnedSystemDownload.start(download: { @Sendable callback in
                                        manager.requestDownloadForItem(withIdentifier: id, completionHandler: callback)
                                    }, resolve: { @Sendable callback in
                                        manager.getUserVisibleURL(for: id, completionHandler: callback)
                                    }, completion: completion)
                                }
                            }
                        }
                        defer { scheduled.forEach { $0.cancel() } }
                        for (candidate, request) in zip(candidates, scheduled) {
                            do {
                                try Task.checkCancellation()
                                guard let url = try await request.value,
                                      try await pinStore.item(id: candidate.remoteID)?.availabilityPolicy == .keepDownloaded else { continue }
                                try await PinnedFileMaterializer(url: url, expectedSize: candidate.expectedSize).materialize()
                                try Task.checkCancellation()
                                if let attempt = candidate.attempt,
                                   try await pinStore.recordVerifiedHydration(attempt: attempt, bytes: candidate.expectedSize) {
                                    pendingSignals.append(candidate.remoteID)
                                    if pendingSignals.count >= 16 || Date().timeIntervalSince(lastSignalFlush) >= 2 {
                                        try await Self.signalLocalPresenceChanges(pendingSignals, store: pinStore, manager: manager)
                                        pendingSignals.removeAll()
                                        lastSignalFlush = Date()
                                    }
                                } else if try await pinStore.item(id: candidate.remoteID)?.availabilityPolicy == .cloudOnly {
                                    // Policy was reversed to cloud-only while this file was
                                    // downloading; queue silent eviction so bytes don't stay orphaned.
                                    if (try? await pinStore.enqueueIdleAutoRelease(itemID: candidate.remoteID, relativePath: candidate.relativePath)) == true {
                                        BinDriveDarwinSignal.post(.availabilityChanged)
                                    }
                                }
                            } catch is CancellationError { return }
                            catch is OutstandingSystemRequestCoordinator<URL>.AdmissionError {
                                if let attempt = candidate.attempt { _ = try? await pinStore.deferHydrationAttempt(attempt) }
                                // System backpressure is not a file failure; avoid cycling
                                // every queued item while an OS callback is outstanding.
                                try? await wake.sleep(for: .seconds(15))
                            }
                            catch {
                                if let attempt = candidate.attempt {
                                    let mapped = NASProviderErrorPolicy.map(error) as NSError
                                    if NASProviderErrorPolicy.downloadWaitsForConnection(mapped) || NASProviderErrorPolicy.downloadWasCancelled(mapped) {
                                        _ = try? await pinStore.deferHydrationAttempt(attempt)
                                    } else {
                                        _ = try? await pinStore.markHydrationFailed(attempt: attempt, error: error.localizedDescription)
                                    }
                                }
                            }
                        }
                        if candidates.isEmpty && !pendingSignals.isEmpty {
                            try await Self.signalLocalPresenceChanges(pendingSignals, store: pinStore, manager: manager)
                            pendingSignals.removeAll()
                            lastSignalFlush = Date()
                        }
                        try await wake.sleep(for: candidates.isEmpty ? .seconds(60) : .milliseconds(50))
                    } catch is CancellationError { return }
                    catch {
                        self?.reportTelemetryFailure(error, source: "本地保留补下载")
                        do { try await wake.sleep(for: .seconds(15)) } catch { return }
                    }
                }
            }
        }
    }

    func startKeepDownloadedDiscovery(service: SynologyNASService, store: MetadataStore) {
        startAvailabilityActions(store: store, service: service)
        guard keepDownloadedDiscoveryTask == nil,
              nasIndexBuildInProgress == false,
              let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        keepDownloadedDiscoveryTask = Task { [weak self] in
            guard let self else { return }
            let wake = AvailabilityWakeSignal()
            let darwinToken = BinDriveDarwinSignal.observe(.availabilityChanged) { wake.signal() }
            defer {
                _ = darwinToken
                self.keepDownloadedDiscoveryTask = nil
                self.keepDownloadedDiscoveryInProgress = false
            }
            do {
                try await manager.signalEnumerator(for: .rootContainer)
                while !Task.isCancelled {
                    if self.isPaused {
                        try await wake.sleep(for: .seconds(5))
                        continue
                    }
                    _ = try await store.prepareDirectoryDiscoveryQueueIfNeeded()
                    let candidates = try await store.reserveDirectoryDiscoveryCandidates(limit: 6)
                    if candidates.isEmpty {
                        self.keepDownloadedDiscoveryInProgress = false
                        // Woken immediately on new pin via Darwin signal; 30s idle fallback.
                        try await wake.sleep(for: .seconds(30))
                        continue
                    }
                    self.keepDownloadedDiscoveryInProgress = true
                    await self.materializeKeepDownloadedDirectories(
                        candidates,
                        manager: manager,
                        service: service,
                        store: store
                    )
                    self.keepDownloadedDiscoveryInProgress = false
                }
            } catch {
                // The local index remains usable. Hydration failures surface in
                // transfer state and must not replace the directory-index status.
            }
        }
    }

    func startMaterializedTelemetry() {
        // Per-item verification runs independently of potentially slow full scans.
        localPresenceTask = Task { [weak self] in
            var store: MetadataStore?
            var lastActivityMaintenance = Date.distantPast
            var lastIdleAutoRelease = Date.distantPast
            while !Task.isCancelled {
                do {
                    if store == nil { store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(domainIdentifier: BinDrivePaths.nasDomainIdentifier)) }
                    if let store, let manager = NSFileProviderManager(for: Self.nasDomain) {
                        // Activity maintenance takes a database write lock and
                        // handles stale records measured in hours or days. It
                        // need not compete with uploads every verification tick.
                        if Date().timeIntervalSince(lastActivityMaintenance) >= 60 {
                            try await store.reconcileActivityState()
                            if let runtime = self?.localUploadRuntime {
                                let activities = try await store.recentNamespaceActivities(limit: 50)
                                let prefix = "kernel:"
                                let failedDeleteIDs = activities
                                    .filter { $0.kind == .delete && $0.status == .failed && $0.id.hasPrefix(prefix) }
                                    .map { String($0.id.dropFirst(prefix.count)) }
                                if !failedDeleteIDs.isEmpty,
                                   let archived = try? await runtime.archivedOperationIDs(failedDeleteIDs),
                                   !archived.isEmpty {
                                    for opID in archived {
                                        try? await store.cancelNamespaceActivity(id: prefix + opID, note: "已按要求保留目录")
                                    }
                                }
                            }
                            lastActivityMaintenance = Date()
                        }
                        if self?.isPaused == false,
                           Date().timeIntervalSince(lastIdleAutoRelease) >= 1_800 {
                            await self?.runIdleTemporaryAutoReleasePass(store: store, manager: manager)
                            lastIdleAutoRelease = Date()
                        }
                        try await self?.verifyRecentLocalPresence(store: store, manager: manager)
                    }
                } catch {
                    if Task.isCancelled { break }
                    store = nil
                }
                let interval: Duration = self?.hasActiveFileTransfer == true ? .seconds(3) : .seconds(15)
                do { try await Task.sleep(for: interval) } catch { break }
            }
        }

        // A single buffered consumer prevents overlapping snapshots from
        // restoring stale local state after an eviction or download.
        let (updates, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        materializedUpdates = continuation
        materializedNotificationObserver = NotificationCenter.default.addObserver(
            forName: .fileProviderMaterializedSetDidChange, object: nil, queue: nil
        ) { _ in continuation.yield(()) }
        materializedPollTask = Task {
            let darwinToken = BinDriveDarwinSignal.observe(.materializedChanged) { continuation.yield(()) }
            defer { _ = darwinToken }
            // Register for system materialization notifications even while NAS
            // configuration is retrying. Periodic reconciliation is a long fallback.
            _ = await Self.domains()
            continuation.yield(())
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(300)) } catch { break }
                continuation.yield(())
            }
        }
        materializedTelemetryTask = Task { [weak self] in
            var store: MetadataStore?
            var tracker: MaterializedSetTracker?
            var enumerationRetryDelay: Double = 0
            // Domain registration/root resolution and the upload controller
            // must get a startup window before optional whole-set telemetry.
            var nextRead = ContinuousClock.now.advanced(by: .seconds(15))
            for await _ in updates {
                if Task.isCancelled { break }
                do {
                    try await Task.sleep(until: nextRead, clock: .continuous)
                    nextRead = ContinuousClock.now.advanced(by: .seconds(self?.hasActiveFileTransfer == true ? 15 : 30))
                    guard let manager = NSFileProviderManager(for: Self.nasDomain) else { continue }
                    if store == nil {
                        store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(
                            domainIdentifier: BinDrivePaths.nasDomainIdentifier
                        ))
                    }
                    guard let store else { continue }
                    if tracker == nil {
                        let persisted = try? await store.persistedMaterializedSetState()
                        let initialAnchor = persisted?.anchorData.map { NSFileProviderSyncAnchor($0) }
                        let initialSnapshot = persisted.map {
                            MaterializedSetSnapshot(fileIdentifiers: $0.fileIDs, directoryIdentifiers: $0.directoryIDs)
                        }
                        tracker = MaterializedSetTracker(
                            factory: { manager.enumeratorForMaterializedItems() },
                            initialAnchor: initialAnchor,
                            initialSnapshot: initialAnchor == nil ? nil : initialSnapshot
                        )
                    }
                    guard let tracker else { continue }
                    // A very large File Provider domain can delay the system's
                    // whole-set callback. Verify completed downloads through
                    // macOS's public per-URL status so their Finder badges do
                    // not wait for that scan to recover.
                    let observationRevision = try await store.localObservationRevision()
                    let snapshot = try await tracker.read()
                    if tracker.didResetExpiredAnchor {
                        try? await store.clearPersistedMaterializedAnchor()
                    }
                    enumerationRetryDelay = 0
                    // Migrate cached directory permissions through the provider
                    // change stream. Do this locally even when NAS is offline.
                    // Retry after failure; only acknowledge after signalling.
                    let permissionMigrationKey = "BinDrive.NAS.directoryTraverse.v1"
                    if !UserDefaults.standard.bool(forKey: permissionMigrationKey),
                       !snapshot.directoryIdentifiers.isEmpty {
                        let directoryIDs = Array(Set(snapshot.directoryIdentifiers)).filter {
                            $0 != NSFileProviderItemIdentifier.rootContainer.rawValue
                        }
                        for start in stride(from: 0, to: directoryIDs.count, by: 2_000) {
                            let end = min(start + 2_000, directoryIDs.count)
                            _ = try await store.recordRemoteChangeIDs(Array(directoryIDs[start..<end]))
                        }
                        try await manager.signalEnumerator(for: .workingSet)
                        UserDefaults.standard.set(true, forKey: permissionMigrationKey)
                    }
                    guard let retained = await self?.residentFilesMissingFromSnapshot(
                        snapshot, store: store, manager: manager) else { continue }
                    var changedIDs = try await store.replaceLocalMaterializedSet(
                        fileIDs: Array(Set(snapshot.fileIdentifiers).union(retained)),
                        directoryIDs: snapshot.directoryIdentifiers,
                        observationRevision: observationRevision,
                        recentGraceInterval: 60,
                        anchorData: tracker.currentAnchorData
                    )
                    self?.materializedSnapshotReady = true
                    let badgeMigrationKey = "BinDrive.NAS.badgeArtwork.v1"
                    let migrateBadges = !UserDefaults.standard.bool(forKey: badgeMigrationKey)
                    if migrateBadges {
                        changedIDs = Array(Set(changedIDs + snapshot.fileIdentifiers + snapshot.directoryIdentifiers))
                    }
                    // Ordinary materialization changes are journaled atomically
                    // by the store; only the one-off artwork migration needs replay.
                    if migrateBadges {
                        for start in stride(from: 0, to: changedIDs.count, by: 2_000) {
                            let end = min(start + 2_000, changedIDs.count)
                            _ = try await store.recordRemoteChangeIDs(Array(changedIDs[start..<end]))
                        }
                    }
                    if !changedIDs.isEmpty {
                        try await manager.signalEnumerator(for: .workingSet)
                        // Refresh containing directories for actually changed metadata.
                        // The first artwork migration uses workingSet to avoid a global folder storm.
                        if !migrateBadges {
                            var parents = Set<String>()
                            for id in changedIDs {
                                if let parent = try await store.item(id: id)?.parentID { parents.insert(parent) }
                            }
                            let rootID = try await store.rootID()
                            for parent in parents {
                                try await manager.signalEnumerator(for: parent == rootID ? .rootContainer : .init(parent))
                            }
                        }
                    }
                    if migrateBadges { UserDefaults.standard.set(true, forKey: badgeMigrationKey) }
                    let summary = try await store.currentLocalMaterializedSummary()
                    self?.nasIndexedItemCount = try await store.currentSnapshot().items
                    self?.localDownloadedFileCount = summary.fileCount
                    self?.localDownloadedBytes = summary.totalBytes
                    self?.overallDownloadProgress = try await store.pinnedDownloadProgress()
                    self?.telemetryErrors.removeValue(forKey: "本地副本统计")
                } catch {
                    if Task.isCancelled { break }
                    enumerationRetryDelay = min(300, max(30, enumerationRetryDelay * 2))
                    nextRead = ContinuousClock.now.advanced(by: .seconds(enumerationRetryDelay))
                    store = nil
                    self?.reportTelemetryFailure(error, source: "本地副本统计")
                }
            }
        }
    }

    /// macOS can answer the materialized-items enumeration with a near-empty set
    /// after fileproviderd loses its replica. The files are still on the volume,
    /// so residency has to be re-proven from the filesystem rather than deleted
    /// along with the snapshot. Without this the dashboard reported 0 of 450
    /// downloaded files and hydration re-queued content that was already here.
    func residentFilesMissingFromSnapshot(
        _ snapshot: MaterializedSetSnapshot,
        store: MetadataStore,
        manager: NSFileProviderManager
    ) async -> [String]? {
        // An unreadable stored set is not evidence that nothing was downloaded.
        // Returning nil makes the caller skip the replacement for this cycle.
        guard let stored = try? await store.localMaterializedFileRows() else { return nil }
        // Rows can already be gone when the replica reset happened earlier in
        // this session. Nothing is left to retain, so rebuild residency from the
        // volume instead of accepting the empty snapshot as the truth.
        if stored.isEmpty {
            await restoreResidencyFromDisk(store: store, manager: manager)
            return nil
        }
        let incoming = Set(snapshot.fileIdentifiers)
        let dropped = stored.filter { !incoming.contains($0.id) && !$0.relativePath.isEmpty }
        guard !dropped.isEmpty else { return [] }
        let verifyLimit = 2_000
        guard let root = try? await BoundedValueCallback<URL>.wait(seconds: 5, start: { completion in
            manager.getUserVisibleURL(for: .rootContainer, completionHandler: completion)
        }) else {
            // No root to check against: keep the rows rather than assert eviction.
            return dropped.map(\.id)
        }
        var retained: [String] = []
        for (offset, row) in dropped.enumerated() {
            if Task.isCancelled { break }
            // Beyond the ceiling keep the row unverified. Retaining a stale row
            // is recoverable; deleting a row for a real local file is not.
            if offset >= verifyLimit { retained.append(row.id); continue }
            let observed = LocalInventory.inspect(root: root, relativePath: row.relativePath)
            if observed.status == "present", observed.presence == LocalPresence.materialized {
                retained.append(row.id)
            }
        }
        if !retained.isEmpty {
            _ = try? await store.markResidentItemsHydrated(retained)
            NSLog("BinDrive materialized set shrank to %ld files; kept %ld verified on disk",
                  incoming.count, retained.count)
        }
        return retained
    }

    /// Rebuild the physically-present set from the volume after the system lost
    /// its own bookkeeping. Only items the app already treats as keep-downloaded
    /// (or whose hydration completed) are considered, and each one is checked
    /// without requesting content, so this never triggers a download.
    func restoreResidencyFromDisk(store: MetadataStore, manager: NSFileProviderManager) async {
        guard Date().timeIntervalSince(lastResidencyRepairAt) >= 300 else { return }
        lastResidencyRepairAt = Date()
        guard let identifiers = try? await store.localStatusVerificationCandidates(
            limit: 2_000, offset: residencyRepairOffset, recentOnly: false), !identifiers.isEmpty else {
            residencyRepairOffset = 0
            return
        }
        residencyRepairOffset = identifiers.count < 2_000 ? 0 : residencyRepairOffset + identifiers.count
        guard let root = try? await BoundedValueCallback<URL>.wait(seconds: 5, start: { completion in
            manager.getUserVisibleURL(for: .rootContainer, completionHandler: completion)
        }) else { return }
        var confirmed: [RemoteDriveItem] = []
        for identifier in identifiers {
            if Task.isCancelled { break }
            guard let item = try? await store.item(id: identifier), !item.isFolder else { continue }
            let observed = LocalInventory.inspect(root: root, relativePath: item.fileProviderRelativePath)
            if observed.status == "present", observed.presence == LocalPresence.materialized {
                confirmed.append(item)
            }
        }
        guard !confirmed.isEmpty, let revision = try? await store.localObservationRevision() else { return }
        let recorded = (try? await store.recordVerifiedLocalFilesIfCurrent(confirmed, observationRevision: revision)) ?? []
        if !recorded.isEmpty {
            _ = try? await store.markResidentItemsHydrated(recorded)
            NSLog("BinDrive residency restored from disk: %ld of %ld checked", recorded.count, identifiers.count)
            try? await manager.signalEnumerator(for: .workingSet)
        }
    }

    func verifyRecentLocalPresence(
        store: MetadataStore,
        manager: NSFileProviderManager
    ) async throws {
        let candidates = try await store.localStatusVerificationCandidates(limit: 32, offset: localPresenceOffset, recentOnly: true)
        guard !candidates.isEmpty else { localPresenceOffset = 0; return }
        let observationRevision = try await store.localObservationRevision()
        var confirmed: [RemoteDriveItem] = []
        for identifier in candidates {
            try Task.checkCancellation()
            guard let expected = try await store.item(id: identifier), !expected.isFolder,
                let url = try? await manager.boundedUserVisibleURL(
                for: NSFileProviderItemIdentifier(identifier)
            ) else { continue }
            // URL resource values can synchronously call fileproviderd. This
            // observation must not block the menu/UI actor or its lifecycle.
            let currentLocalBody = try? await LocalFileWork.run {
                let values = try url.resourceValues(forKeys: [
                    .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
                ])
                guard values.isUbiquitousItem == true,
                      values.ubiquitousItemDownloadingStatus == .current else { return false }
                return try EvictionCompletionVerifier.hasLocalBody(at: url)
            }
            guard currentLocalBody == true else { continue }
            confirmed.append(expected)
        }
        let changed = try await store.recordVerifiedLocalFilesIfCurrent(
            confirmed, observationRevision: observationRevision
        )
        // Successful items leave the candidate list; advance only past the
        // ones still in it so large batches cannot skip their next page.
        let accepted = Set(changed).intersection(candidates).count
        localPresenceOffset = candidates.count < 32 ? 0 : localPresenceOffset + candidates.count - accepted
        guard !changed.isEmpty else { return }
        let summary = try await store.currentLocalMaterializedSummary()
        localDownloadedFileCount = summary.fileCount
        localDownloadedBytes = summary.totalBytes
        overallDownloadProgress = try await store.pinnedDownloadProgress()
        try await manager.signalEnumerator(for: .workingSet)
        let rootID = try await store.rootID()
        var parents = Set<String>()
        for identifier in changed {
            if let parent = try await store.item(id: identifier)?.parentID { parents.insert(parent) }
        }
        for parent in parents {
            try? await manager.signalEnumerator(
                for: parent == rootID ? .rootContainer : .init(parent)
            )
        }
    }

    /// A new manifest may change a small set of already-open Finder folders.
    /// Refresh those parents; a full 40k-directory signal storm would delay
    /// normal navigation more than the index import itself.
    func refreshChangedMaterializedDirectories(
        store: MetadataStore, after revision: Int
    ) async {
        guard let manager = NSFileProviderManager(for: Self.nasDomain),
              let identifiers = try? await store.changedMaterializedDirectoryIDs(
                after: revision, limit: 512
              ) else { return }
        for identifier in identifiers {
            try? await manager.signalEnumerator(for: .init(identifier))
        }
        try? await manager.signalEnumerator(for: .workingSet)
    }

    /// Re-publish incomplete pinned files and migrate only materialized pinned
    /// folders to the lazy folder policy. A working-set delta updates their
    /// metadata without opening every parent directory in Finder.
    func refreshCloudOnlyDownloadPolicy(store: MetadataStore) async {
        let key = "BinDrive.NAS.cloudOnlyEvictOnRemoteUpdate.v1"
        guard !UserDefaults.standard.bool(forKey: key),
              let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        do {
            let ids = try await store.cloudOnlyDownloadPolicyMigrationCandidates()
            for start in stride(from: 0, to: ids.count, by: 200) {
                _ = try await store.recordRemoteChangeIDs(Array(ids[start..<min(start + 200, ids.count)]))
            }
            try await manager.signalEnumerator(for: .workingSet)
            UserDefaults.standard.set(true, forKey: key)
            NSLog("BinDrive cloud-only content policy migrated %ld downloaded items", ids.count)
        } catch {
            NSLog("BinDrive cloud-only content policy migration deferred: %@", error.localizedDescription)
        }
    }

    /// One-time migration after introducing distinct solid (`v5.pinned`) vs
    /// hollow (`v4.local`) badges: replay every `keep_downloaded` item through
    /// the working set and its parent directories so fileproviderd replaces
    /// stale pre-Build-937 `v4.local` decorations with the solid pinned badge.
    func refreshPinnedBadgeMigration(store: MetadataStore) async {
        let key = "BinDrive.NAS.pinnedBadgeMigration.v1"
        guard !UserDefaults.standard.bool(forKey: key),
              let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        do {
            let ids = try await store.allKeepDownloadedItemIDs()
            guard !ids.isEmpty else {
                UserDefaults.standard.set(true, forKey: key)
                return
            }
            for start in stride(from: 0, to: ids.count, by: 500) {
                _ = try await store.recordRemoteChangeIDs(Array(ids[start..<min(start + 500, ids.count)]))
            }
            try await manager.signalEnumerator(for: .workingSet)
            if let rootID = try await store.rootID() {
                var parents = Set<NSFileProviderItemIdentifier>()
                for id in ids {
                    if let parentID = try? await store.item(id: id)?.parentID {
                        parents.insert(parentID == rootID ? .rootContainer : .init(parentID))
                    }
                }
                for parent in parents {
                    try? await manager.signalEnumerator(for: parent)
                }
            }
            UserDefaults.standard.set(true, forKey: key)
            NSLog("BinDrive pinned badge migration replayed %ld keep_downloaded items", ids.count)
        } catch {
            NSLog("BinDrive pinned badge migration deferred: %@", error.localizedDescription)
        }
    }

    func refreshIncompletePinnedContentPolicies(store: MetadataStore) async {
        guard let manager = NSFileProviderManager(for: Self.nasDomain),
              var identifiers = try? await store.localStatusVerificationCandidates() else { return }
        let migrationKey = "BinDrive.NAS.folderLazyPolicy.v1"
        let migrateFolders = !UserDefaults.standard.bool(forKey: migrationKey)
        if migrateFolders,
           let folders = try? await store.materializedPinnedFolderIDs() {
            identifiers.append(contentsOf: folders)
        }
        identifiers = Array(Set(identifiers))
        guard !identifiers.isEmpty else { return }
        do {
            for start in stride(from: 0, to: identifiers.count, by: 2_000) {
                _ = try await store.recordRemoteChangeIDs(
                    Array(identifiers[start..<min(start + 2_000, identifiers.count)])
                )
            }
            try await manager.signalEnumerator(for: .workingSet)
            if migrateFolders { UserDefaults.standard.set(true, forKey: migrationKey) }
        } catch {
            // Keep the migration pending so a later reconnect can retry.
        }
    }

    func materializeKeepDownloadedDirectories(
        _ candidates: [DirectoryDiscoveryCandidate],
        manager: NSFileProviderManager,
        service: SynologyNASService,
        store: MetadataStore
    ) async {
        let manifestIsAvailable: Bool
        if (try? SyncWriterFence.production().state().mode) == .kernel {
            // Kernel owns the authenticated NAS namespace. The availability
            // worker only exposes its claimed catalog through system APIs.
            manifestIsAvailable = true
        } else {
            manifestIsAvailable = (try? await hasFreshNASIndex(store: store)) == true
        }
        await withTaskGroup(of: Void.self) { group in
            for candidate in candidates {
                group.addTask {
                    do {
                        guard let folder = try await store.item(id: candidate.remoteID),
                              folder.isFolder else {
                            throw NASAppError.missingPlaceholderDirectory(candidate.relativePath)
                        }
                        if !manifestIsAvailable {
                            let remoteChildren = try await service.listChildren(of: folder).filter {
                                !$0.name.contains(".bindrive-partial-") &&
                                !$0.name.contains(".bindrive-resumable-")
                            }
                            _ = try await store.mergeRemoteChildrenForDiscovery(
                                remoteChildren,
                                parentID: candidate.remoteID
                            )
                        }
                        let identifier = NSFileProviderItemIdentifier(candidate.remoteID)
                        let url = try await manager.boundedUserVisibleURL(for: identifier)
                        let expectedNames = Set(try await store.children(
                            parentID: candidate.remoteID, offset: 0, limit: Int.max
                        ).map(\.name))
                        let expectedChildren = expectedNames.count
                        var visibleChildren = -1
                        for attempt in 0..<5 {
                            try await manager.signalEnumerator(for: identifier)
                            try await Task.sleep(for: .milliseconds(100 * (attempt + 1)))
                            visibleChildren = try await Task.detached(priority: .utility) {
                                let accessed = url.startAccessingSecurityScopedResource()
                                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                                return try Self.visibleExpectedChildCount(at: url, expectedNames: expectedNames)
                            }.value
                            if visibleChildren == expectedChildren { break }
                        }
                        guard visibleChildren == expectedChildren else {
                            throw NASAppError.incompletePlaceholderEnumeration(
                                path: candidate.relativePath,
                                expected: expectedChildren,
                                visible: visibleChildren
                            )
                        }
                        try await store.markDirectoryDiscoveryCompleted(remoteID: candidate.remoteID)
                    } catch SynologyNASError.api(let code) where code == 408 {
                        // One failed listing is not a deletion receipt. A move,
                        // transient NAS failure, or stale parent can all make
                        // this path temporarily unavailable. Preserve the
                        // namespace and retry through the discovery queue.
                        try? await store.markDirectoryDiscoveryFailed(
                            remoteID: candidate.remoteID,
                            error: "NAS 目录暂不可用，已保留目录并等待核对"
                        )
                    } catch {
                        try? await store.markDirectoryDiscoveryFailed(
                            remoteID: candidate.remoteID,
                            error: error.localizedDescription
                        )
                    }
                }
            }
        }
    }

    nonisolated static func visibleExpectedChildCount(at url: URL, expectedNames: Set<String>) throws -> Int {
        let visibleNames = Set(try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil, options: []
        ).map(\.lastPathComponent))
        // Finder creates .DS_Store and local uploads may precede the NAS index.
        // Extra entries must not block descendants, or hide a missing expected item.
        return expectedNames.intersection(visibleNames).count
    }

    /// Frees temporary local copies (double-click or right-click "立即下载")
    /// that have not been accessed for the configured idle period. Never touches
    /// `keepDownloaded` ("始终保留在此设备上") items.
    func runIdleTemporaryAutoReleasePass(store: MetadataStore, manager: NSFileProviderManager) async {
        let days = LocalAvailabilityPreferences.temporaryDownloadAutoReleaseDays
        guard days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        guard let rootURL = try? await manager.boundedUserVisibleURL(for: .rootContainer),
              let candidates = try? await store.idleTemporaryLocalCandidates(olderThan: cutoff, limit: 16),
              !candidates.isEmpty else { return }
        var queued = 0
        for candidate in candidates {
            guard !Task.isCancelled else { return }
            let fileURL = rootURL.appendingPathComponent(candidate.relativePath)
            let lastActivity: Date? = await Task.detached(priority: .utility) {
                var info = stat()
                guard lstat(fileURL.path, &info) == 0 else { return nil }
                if info.st_flags & UInt32(SF_DATALESS) != 0 { return nil }
                let atime = Date(timeIntervalSince1970: Double(info.st_atimespec.tv_sec))
                let mtime = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
                let ctime = Date(timeIntervalSince1970: Double(info.st_ctimespec.tv_sec))
                return max(max(atime, mtime), max(ctime, candidate.observedAt))
            }.value
            guard let lastActivity else { continue }
            if lastActivity > cutoff {
                try? await store.touchLocalMaterializedObservedAt(itemID: candidate.id, observedAt: lastActivity)
                continue
            }
            if (try? await store.enqueueIdleAutoRelease(itemID: candidate.id, relativePath: candidate.relativePath)) == true {
                queued += 1
            }
        }
        if queued > 0 {
            NSLog("BinDrive idle auto-release queued %ld temporary file(s) older than %ldd", queued, days)
            BinDriveDarwinSignal.post(.availabilityChanged)
        }
    }

    func startSystemSyncTelemetry() {
        systemSyncTelemetryTask = Task { [weak self] in
            // Coalesce notifications with a bounded fallback. No per-file timer
            // or subtree walk; only structured waiting rows are reconsidered.
            let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let observer = NotificationCenter.default.addObserver(forName: .fileProviderPendingSetDidChange,
                object: nil, queue: nil) { _ in continuation.yield(()) }
            let darwinToken = BinDriveDarwinSignal.observe(.pendingChanged) { continuation.yield(()) }
            let timer = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    continuation.yield(())
                }
            }
            defer {
                _ = darwinToken
                timer.cancel(); continuation.finish()
                NotificationCenter.default.removeObserver(observer)
            }
            // Apple's pending-set notification starts after domain discovery.
            _ = await Self.domains()
            continuation.yield(())
            var store: MetadataStore?
            var pollSchedule = NASPendingSetPollSchedule()
            var pendingTracker: PendingSetTracker?
            for await _ in events {
                if Task.isCancelled { break }
                do {
                    // Enumeration itself can emit another pending-set event.
                    // A buffered stream alone does not prevent a feedback loop:
                    // the next event can otherwise start a full query 80 ms later.
                    let delay = pollSchedule.delay(at: ProcessInfo.processInfo.systemUptime)
                    if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                    try Task.checkCancellation()
                    pollSchedule.didStart(at: ProcessInfo.processInfo.systemUptime)
                    defer { pollSchedule.didFinish(at: ProcessInfo.processInfo.systemUptime) }
                    guard self?.nasDomainEnabled == true,
                          let manager = NSFileProviderManager(for: Self.nasDomain) else {
                        pendingTracker = nil
                        self?.systemPendingCount = nil
                        self?.systemPendingIdentifiers = nil
                        self?.systemUploadPendingIdentifiers = nil
                        self?.systemUploadStatusDetails = [:]
                        self?.systemPendingObservedAt = nil
                        self?.systemDownloadProgress = nil
                        self?.systemUploadProgress = nil
                        continue
                    }
                    if self?.systemDownloadProgress == nil {
                        self?.systemDownloadProgress = manager.globalProgress(for: .downloading)
                        self?.systemUploadProgress = manager.globalProgress(for: .uploading)
                    }
                    if pendingTracker == nil { pendingTracker = PendingSetTracker { manager.enumeratorForPendingItems() } }
                    guard let pendingTracker else { continue }
                    let reader = try await pendingTracker.read(timeoutSeconds: 20)
                    pollSchedule.didSucceed(isCapped: reader.isMaximumSizeReached, isEmpty: reader.snapshot.identifiers.isEmpty)
                    let identifiers = Set(reader.snapshot.identifiers)
                    try Task.checkCancellation()
                    self?.systemPendingCount = identifiers.count
                    self?.systemPendingIdentifiers = identifiers
                    self?.systemUploadPendingIdentifiers = reader.knownUploadingIdentifiers
                    self?.systemUploadStatusDetails = reader.uploadStatusDetails
                    self?.systemPendingCountIsLimited = reader.isMaximumSizeReached
                    self?.systemPendingObservedAt = Date()
                    if store == nil { store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL()) }
                    if let store {
                        // Retire old child/parent intents even while the same
                        // native item remains pending; no local-absence publish.
                        _ = try await store.retireSupersededReleaseIssues()
                        for old in try await store.legacyReleaseIssues() {
                            _ = try await store.recordReleaseIssue(old)
                        }
                        let rootURL = try await manager.boundedUserVisibleURL(for: .rootContainer)
                        for issue in try await store.releaseIssues(limit: Int(Int32.max)) {
                            var protection = try ReleaseTargetValidator.protection(root: rootURL, relativePath: issue.relativePath)
                            if protection == nil {
                                let visibleURL = try await manager.boundedUserVisibleURL(for: .init(issue.itemID))
                                protection = try ReleaseTargetValidator.protection(root: rootURL, relativePath: issue.relativePath, visibleURL: visibleURL)
                            }
                            let status = reader.knownUploadingIdentifiers.contains(issue.itemID)
                                ? (reader.uploadStatusDetails[issue.itemID] ?? "仍有待确认的元数据或正文") : nil
                            if let protection {
                                try await store.holdReleaseForProtection(ReleaseIssue(actionID: issue.actionID,
                                    itemID: issue.itemID, token: issue.token, relativePath: issue.relativePath,
                                    reason: protection.reason, detail: protection.detail).withSystemStatus(status))
                            } else if reader.knownUploadingIdentifiers.contains(issue.itemID) {
                                try await store.waitForSystemReleaseConfirmation(ReleaseIssue(actionID: issue.actionID,
                                    itemID: issue.itemID, token: issue.token, relativePath: issue.relativePath,
                                    reason: .uploadConfirmation, errorDomain: issue.errorDomain,
                                    errorCode: issue.errorCode, detail: issue.detail).withSystemStatus(status))
                            } else if !reader.isMaximumSizeReached,
                                      issue.reason == .hardLinksObserved || issue.reason == .pathIdentityMismatch {
                                try await store.resumeProtectedRelease(issue)
                            }
                        }
                        let resumed = try await store.resumeSystemConfirmedReleases(pendingIDs: reader.uploadConfirmationPendingIdentifiers,
                            snapshotIsComplete: !reader.isMaximumSizeReached)
                        if resumed > 0 { NSLog("BinDrive release resumed after native sync confirmation: %ld item(s)", resumed) }
                    }
                    self?.clearTelemetryFailure(source: "系统同步状态")
                } catch {
                    if Task.isCancelled { break }
                    pollSchedule.didFail(at: ProcessInfo.processInfo.systemUptime)
                    store = nil
                    self?.systemPendingCount = nil
                    self?.systemPendingIdentifiers = nil
                        self?.systemUploadPendingIdentifiers = nil
                        self?.systemUploadStatusDetails = [:]
                    self?.systemPendingObservedAt = nil
                    self?.reportTelemetryFailure(error, source: "系统同步状态")
                }
            }
        }
    }

    func startTelemetry() {
        telemetryTask = Task { [weak self] in
            var previous: [String: (Int64, Date)] = [:]
            var lastProgressRefresh = Date.distantPast
            var lastActivityRevision: String?
            var lastLocalRevision: Int64?
            let wake = self?.telemetryWake ?? AvailabilityWakeSignal()
            let availToken = BinDriveDarwinSignal.observe(.availabilityChanged) { wake.signal() }
            let pendingToken = BinDriveDarwinSignal.observe(.pendingChanged) { wake.signal() }
            let matToken = BinDriveDarwinSignal.observe(.materializedChanged) { wake.signal() }
            defer { _ = (availToken, pendingToken, matToken) }
            // Opening the SQLite store used to happen once per second here.
            // Reuse one handle and rebuild it only after a failure.
            var store: MetadataStore?
            while !Task.isCancelled {
                do {
                    if store == nil {
                        store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(
                            domainIdentifier: BinDrivePaths.nasDomainIdentifier
                        ), readOnly: true)
                    }
                    guard let store else { continue }
                    let now = Date()
                    let popoverOpen = self?.isMenuPopoverOpen == true
                    self?.systemTransferInProgress = [self?.systemDownloadProgress, self?.systemUploadProgress]
                        .compactMap { $0 }.contains {
                            ($0.totalUnitCount > 0 || ($0.fileTotalCount ?? 0) > 0) && !$0.isFinished && !$0.isCancelled
                        }
                    let activityRev = try await store.transferActivityRevision()
                    let localRev = try await store.localObservationRevision()
                    let summaryIdle = (self?.pendingTransferSummary?.totalFiles ?? 1) == 0
                        && (self?.currentTransfers.isEmpty ?? false)
                        && (self?.nasDownloadBytesPerSecond ?? 0) == 0
                        && (self?.nasUploadBytesPerSecond ?? 0) == 0
                    let revisionsUnchanged = lastActivityRevision == activityRev && lastLocalRevision == localRev
                    let progressRefreshInterval: TimeInterval = (popoverOpen || !summaryIdle) ? 10 : 60
                    let shouldRefreshProgress = now.timeIntervalSince(lastProgressRefresh) >= progressRefreshInterval

                    if popoverOpen || !revisionsUnchanged || !summaryIdle || shouldRefreshProgress {
                        if popoverOpen || !revisionsUnchanged || !summaryIdle {
                            let downloads = try await store.recentTransfers(direction: .download, limit: 30, reconcileRetiredStatus: true)
                            let uploads = try await store.recentTransfers(direction: .upload, limit: 30, reconcileRetiredStatus: true)
                            let current = try await store.transfersForFileProviderBadges(includeCompleted: false)
                            self?.currentTransfers = current
                            var summary = try await store.pendingTransferSummary()
                            // The backlog scan touches the journal database; recompute
                            // it once a minute instead of on every dashboard tick.
                            if now.timeIntervalSince(self?.lastBacklogRead ?? .distantPast) >= 60,
                               let storage = try? BinDrivePaths.localUploadDirectoryURL(),
                               let backlog = LocalUploadBacklog.summary(storageDirectory: storage) {
                                self?.lastBacklogRead = now
                                self?.cachedBacklog = backlog
                            }
                            if let backlog = self?.cachedBacklog {
                                // The journal holds files macOS already handed us but
                                // no lane has started; without them the dashboard hides
                                // most of the real backlog.
                                summary = summary.addingQueuedUploads(files: backlog.files, bytes: backlog.bytes)
                            }
                            self?.pendingTransferSummary = summary
                            var namespaceActivities = try await store.recentNamespaceActivities(limit: 30)
                            let prefix = "kernel:"
                            let ids = namespaceActivities.filter { $0.kind == .delete && $0.status == .failed && $0.id.hasPrefix(prefix) }
                                .map { String($0.id.dropFirst(prefix.count)) }
                            if !ids.isEmpty, let held = try? await self?.localUploadRuntime?.heldDeletionIDs(ids) {
                                for index in namespaceActivities.indices where namespaceActivities[index].kind == .delete {
                                    let id = namespaceActivities[index].id
                                    namespaceActivities[index].isHeldForReview = id.hasPrefix(prefix) && held.contains(String(id.dropFirst(prefix.count)))
                                }
                            }
                            func activeSpeed(_ records: [TransferRecord]) -> Int64 {
                                records.filter { $0.status == .active }.reduce(0) { total, record in
                                    guard let old = previous[record.id] else { return total }
                                    let seconds = max(now.timeIntervalSince(old.1), 0.1)
                                    return total + max(Int64(Double(record.transferredBytes - old.0) / seconds), 0)
                                }
                            }
                            // 小文件在两次采样之间就传完了，只看“进行中”的增量会长期显示 0 KB/s；
                            // 用最近窗口内已完成字节数兜底，两者取较大值。
                            let windowStart = now.addingTimeInterval(-20)
                            let finished = (try? await store.completedTransferBytes(since: windowStart)) ?? (upload: 0, download: 0)
                            let windowSeconds = 20.0
                            let finishedUploadRate = Int64(Double(finished.upload) / windowSeconds)
                            let finishedDownloadRate = Int64(Double(finished.download) / windowSeconds)
                            self?.nasDownloadBytesPerSecond = max(activeSpeed(current.filter { $0.direction == .download }), finishedDownloadRate)
                            self?.nasUploadBytesPerSecond = max(activeSpeed(current.filter { $0.direction == .upload }), finishedUploadRate)
                            self?.nasDownloadTransfers = downloads
                            self?.nasUploadTransfers = uploads
                            self?.nasNamespaceActivities = namespaceActivities
                            self?.hasRecentTransferFailure = current.contains { $0.requiresAttention }
                            if let summary = try? await store.retainedRecoveryCopySummary() {
                                self?.recoveryCopyMessage = "已记录 \(summary.count) 份 · \(ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file))（不含旧版本副本）"
                            }
                            for record in current { previous[record.id] = (record.transferredBytes, now) }
                            let currentIDs = Set(current.map(\.id))
                            previous = previous.filter { currentIDs.contains($0.key) }
                            lastActivityRevision = activityRev
                            lastLocalRevision = localRev
                        }
                        // 看板数字直接读数据库，不再等“物化集合枚举”。那个枚举在
                        // 几十万项时会超时，导致「保留本地 / 目录索引 / 本地已下载」
                        // 永远停在核对中。
                        if shouldRefreshProgress {
                            self?.overallDownloadProgress = try await store.pinnedDownloadProgress()
                            self?.nasIndexedItemCount = try await store.currentSnapshot().items
                            self?.nasIndexedTotalBytes = try? await store.totalIndexedFileBytes()
                            let materialized = try await store.currentLocalMaterializedSummary()
                            self?.localDownloadedFileCount = materialized.fileCount
                            self?.localDownloadedBytes = materialized.totalBytes
                            lastProgressRefresh = now
                        }
                    }
                    self?.telemetryErrors.removeValue(forKey: "传输状态")
                } catch {
                    if Task.isCancelled { break }
                    store = nil
                    lastActivityRevision = nil
                    lastLocalRevision = nil
                    self?.reportTelemetryFailure(error, source: "传输状态")
                }
                let activeNow = (self?.isMenuPopoverOpen == true)
                    || (self?.hasActiveFileTransfer == true)
                    || ((self?.pendingTransferSummary?.totalFiles ?? 0) > 0)
                    || ((self?.nasDownloadBytesPerSecond ?? 0) > 0)
                    || ((self?.nasUploadBytesPerSecond ?? 0) > 0)
                do { try await wake.sleep(for: activeNow ? .seconds(1) : .seconds(15)) } catch { break }
            }
        }
    }

}
