import AppKit
import CFNetwork
@preconcurrency import FileProvider
import Foundation
import Observation
import OSLog
import BinDriveAuth
import BinDriveCore
import BinDriveSyncKernel

extension AppModel {
    func startNASManifestRefresh(service: SynologyNASService, store: MetadataStore) {
        guard nasManifestRefreshTask == nil else { return }
        nasManifestRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer { self.nasManifestRefreshTask = nil }
            while !Task.isCancelled {
                let interval = NASIndexMaintenancePolicy.pollInterval(
                    building: self.nasIndexBuildInProgress, hasIndex: self.lastPublishedNASIndexDate != nil)
                do { try await Task.sleep(for: .seconds(interval)) } catch { break }
                guard !self.isPaused else { continue }
                if self.hasActiveFileTransfer {
                    self.placeholderIndexMessage = "文件传输中，目录索引将在空闲后更新"
                    continue
                }
                await self.importPublishedNASManifest(service: service, store: store)
                let key = "NASIndexMaintenance.lastRebuildAttempt"
                if NASIndexMaintenancePolicy.shouldRequestRebuild(
                    publishedAt: self.lastPublishedNASIndexDate,
                    lastAttempt: UserDefaults.standard.object(forKey: key) as? Date) {
                    UserDefaults.standard.set(Date(), forKey: key)
                    do {
                        try await service.requestScheduledIndexBuild()
                        self.placeholderIndexMessage = "已请求 NAS 校准目录索引"
                        self.telemetryErrors.removeValue(forKey: "NAS 索引维护")
                    } catch SynologyNASError.indexTaskUnavailable {
                        // Other people's NAS installations do not have our
                        // optional DSM task. The client-side crawler handles
                        // their index without repeated error notifications.
                        self.clearTelemetryFailure(source: "NAS 索引维护")
                    } catch {
                        self.reportTelemetryFailure(error, source: "NAS 索引维护")
                    }
                }
                self.startKeepDownloadedDiscovery(service: service, store: store)
            }
        }
    }

    func hasFreshNASIndex(store: MetadataStore) async throws -> Bool {
        let state = try await store.nasManifestState()
        return NASIndexMaintenancePolicy.hasFreshIndex(publishedAt: state?.generatedAt)
    }

    /// Fallback for a normal DSM account with no NAS-side indexer. One folder
    /// at a time and only while transfers are idle; progress survives restarts
    /// in SQLite and Finder keeps its own on-demand refresh path.
    func startClientIndexDiscovery(service: SynologyNASService, store: MetadataStore) {
        guard clientIndexDiscoveryTask == nil else { return }
        clientIndexDiscoveryTask = Task { [weak self] in
            guard let self else { return }
            defer { self.clientIndexDiscoveryTask = nil }
            do {
                try await store.seedClientIndexQueue()
            }
            catch {
                self.reportTelemetryFailure(error, source: "客户端目录索引")
                return
            }
            var scannedSinceSignal = 0
            var usedPublishedIndex = false
            var nextProgressUpdate = Date.distantPast
            while !Task.isCancelled {
                do {
                    let manifestAvailable = try await self.hasFreshNASIndex(store: store)
                    if manifestAvailable { usedPublishedIndex = true }
                    if self.isPaused || self.hasActiveFileTransfer || manifestAvailable || self.nasManifestImportInProgress {
                        try await Task.sleep(for: .seconds(manifestAvailable ? 60 : 5))
                        continue
                    }
                    if usedPublishedIndex {
                        try await store.seedClientIndexQueue()
                        usedPublishedIndex = false
                    }
                    guard let candidate = try await store.reserveClientIndexCandidate() else {
                        try await store.pruneClientIndexQueue()
                        let progress = try await store.clientIndexProgress()
                        self.placeholderIndexMessage = progress.completed == progress.total
                            ? "客户端目录索引已扫描 · \(progress.total.formatted()) 个目录"
                            : "客户端目录索引 · \(progress.completed.formatted())/\(progress.total.formatted()) 个目录，失败项待重试"
                        try await Task.sleep(for: .seconds(30))
                        continue
                    }
                    do {
                        guard let folder = try await store.item(id: candidate.remoteID), folder.isFolder else {
                            throw NASAppError.missingPlaceholderDirectory(candidate.relativePath)
                        }
                        let reserved = try await store.reserveDirectoryRefresh(
                            parentID: folder.id, minInterval: 24 * 60 * 60
                        )
                        if reserved {
                            do {
                                let mutationToken = try await store.directoryMutationToken()
                                let remoteChildren = try await service.listChildren(of: folder.isRoot ? nil : folder)
                                let protected = Set(try await store.activeTransfers(limit: 512)
                                    .filter { $0.direction == .upload }.map(\.relativePath))
                                let changed = try await store.reconcileRemoteChildrenSnapshot(
                                    remoteChildren, parentID: folder.id,
                                    protectedPaths: protected, listingMutationToken: mutationToken
                                )
                                try await store.finishDirectoryRefresh(parentID: folder.id)
                                let children = try await store.children(parentID: folder.id, offset: 0, limit: Int.max)
                                try await store.enqueueClientIndexFolders(children)
                                if changed > 0 {
                                    scannedSinceSignal += 1
                                    if folder.isRoot || scannedSinceSignal >= 20 {
                                        if let manager = NSFileProviderManager(for: Self.nasDomain) {
                                            try? await manager.signalEnumerator(for: folder.isRoot ? .rootContainer : .workingSet)
                                        }
                                        scannedSinceSignal = 0
                                    }
                                }
                            } catch {
                                try? await store.finishDirectoryRefresh(parentID: folder.id, error: error.localizedDescription)
                                throw error
                            }
                        } else {
                            // Finder may own an active refresh lease. Queue any
                            // children already present, but do not count this
                            // folder as scanned until its listing commits.
                            let children = try await store.children(parentID: folder.id, offset: 0, limit: Int.max)
                            try await store.enqueueClientIndexFolders(children)
                            if !(try await store.directoryWasRecentlyRefreshed(parentID: folder.id, within: 24 * 60 * 60)) {
                                try await store.deferClientIndexCandidate(remoteID: candidate.remoteID)
                                try await Task.sleep(for: .seconds(5))
                                continue
                            }
                        }
                        try await store.finishClientIndexCandidate(remoteID: candidate.remoteID)
                        if Date() >= nextProgressUpdate {
                            let progress = try await store.clientIndexProgress()
                            self.placeholderIndexMessage = "客户端目录索引 · \(progress.completed.formatted())/\(progress.total.formatted()) 个目录"
                            nextProgressUpdate = Date().addingTimeInterval(30)
                        }
                        self.clearTelemetryFailure(source: "客户端目录索引")
                        try await Task.sleep(for: .milliseconds(250))
                    } catch is CancellationError { return }
                    catch {
                        try? await store.finishClientIndexCandidate(
                            remoteID: candidate.remoteID, error: error.localizedDescription
                        )
                        self.reportTelemetryFailure(error, source: "客户端目录索引")
                        try await Task.sleep(for: .seconds(3))
                    }
                } catch is CancellationError { return }
                catch {
                    self.reportTelemetryFailure(error, source: "客户端目录索引")
                    try? await Task.sleep(for: .seconds(15))
                }
            }
        }
    }

    func importPublishedNASManifest(
        service: SynologyNASService,
        store: MetadataStore
    ) async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bindrive-nas-index-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let statusURL = directory.appendingPathComponent("status.json")
            _ = try await service.downloadExactFile(
                relativePath: ".bindrive-system/index/status.json",
                to: statusURL
            )
            let status = try JSONDecoder().decode(
                NASIndexPublicationStatus.self,
                from: Data(contentsOf: statusURL)
            )
            if status.state == "building" {
                nasIndexBuildInProgress = true
                placeholderIndexMessage = "NAS 正在低优先级更新目录索引"
                clearTelemetryFailure(source: "NAS 索引导入")
                return
            }
            nasIndexBuildInProgress = false
            let itemCount = status.itemCount ?? 0
            guard [1, 2].contains(status.schemaVersion),
                  status.state == "ready",
                  let generation = status.generation,
                  itemCount > 0 else {
                clearTelemetryFailure(source: "NAS 索引导入")
                return
            }
            // Track the server publication even if a newer local mutation
            // defers its import. A stale local generation must not force scans.
            if let generatedAt = status.generatedAt {
                lastPublishedNASIndexDate = Date(timeIntervalSince1970: generatedAt)
            }
            let localState = try await store.nasManifestState()
            if localState?.generation == generation {
                placeholderIndexMessage = NASIndexMaintenancePolicy.hasFreshIndex(publishedAt: lastPublishedNASIndexDate)
                    ? "NAS 目录索引已同步 · \(itemCount.formatted()) 项"
                    : "NAS 索引已过期，客户端正在接管扫描"
                clearTelemetryFailure(source: "NAS 索引导入")
                return
            }
            // The status timestamp is an early rejection hint, not authority
            // to import. The manifest/delta importer repeats the same gate
            // against its own payload and the then-current local mutations.
            if let generatedAt = status.generatedAt {
                do { try await store.validateNASPublicationBeforeDownload(generatedAt: generatedAt) }
                catch {
                    placeholderIndexMessage = "NAS 索引暂不适用，保留本地目录并逐目录核对"
                    clearTelemetryFailure(source: "NAS 索引导入")
                    NSLog("BinDrive NAS stale/inapplicable publication skipped before payload download")
                    return
                }
            }
            nasManifestImportInProgress = true
            defer { nasManifestImportInProgress = false }

            if status.schemaVersion >= 2,
               let localGeneration = localState?.generation,
               let deltaChain = status.deltaChain(from: localGeneration, to: generation),
               !deltaChain.isEmpty {
                do {
                    var changedParents = Set<String>()
                    var changedItems = 0
                    for (offset, delta) in deltaChain.enumerated() {
                        placeholderIndexMessage = "正在接收 NAS 增量索引 · \(offset + 1)/\(deltaChain.count)"
                        let deltaURL = directory.appendingPathComponent("delta-\(offset).sqlite")
                        let remote = try await service.downloadExactFile(
                            relativePath: ".bindrive-system/index/\(delta.relativePath)",
                            to: deltaURL
                        )
                        guard remote.size == delta.bytes else {
                            throw NASAppError.incompleteNASManifestDownload(
                                expected: delta.bytes,
                                actual: remote.size
                            )
                        }
                        let result = try await store.importNASDelta(at: deltaURL)
                        changedParents.formUnion(result.changedParentIDs)
                        changedItems += result.changedItemCount
                    }
                    await signalChangedNASParents(changedParents)
                    placeholderIndexMessage = "NAS 增量索引已同步 · \(changedItems.formatted()) 项变化"
                    clearTelemetryFailure(source: "NAS 索引导入")
                    return
                } catch {
                    NSLog("BinDrive NAS delta import fell back to full manifest: %@", error.localizedDescription)
                }
            }

            placeholderIndexMessage = "正在接收 NAS 目录索引 · \(itemCount.formatted()) 项"
            let manifestURL = directory.appendingPathComponent("current.sqlite")
            let remote = try await service.downloadExactFile(
                relativePath: ".bindrive-system/index/current.sqlite",
                to: manifestURL
            )
            let manifestBytes = status.manifestBytes ?? 0
            guard remote.size == manifestBytes else {
                throw NASAppError.incompleteNASManifestDownload(
                    expected: manifestBytes,
                    actual: remote.size
                )
            }
            let previousRevision = try await store.changeRevision()
            let result = try await store.importNASManifest(at: manifestURL, expectedGeneration: generation)
            try await NSFileProviderManager(for: Self.nasDomain)?.signalEnumerator(for: .rootContainer)
            if result.changedParents > 0 {
                await refreshChangedMaterializedDirectories(store: store, after: previousRevision)
            }
            placeholderIndexMessage = "NAS 目录索引已同步 · \(result.state.itemCount.formatted()) 项"
            clearTelemetryFailure(source: "NAS 索引导入")
        } catch SynologyNASError.remoteItemMissing {
            placeholderIndexMessage = "正在逐目录建立 NAS 索引"
            clearTelemetryFailure(source: "NAS 索引导入")
        } catch SynologyNASError.api(408) {
            // A normal DSM share has no optional .bindrive-system manifest.
            // The client crawler is the intended path, not an error state.
            placeholderIndexMessage = "正在逐目录建立 NAS 索引"
            clearTelemetryFailure(source: "NAS 索引导入")
        } catch {
            if (try? await store.nasManifestState()) == nil {
                placeholderIndexMessage = "NAS 索引暂不可用，使用逐目录索引"
            } else {
                placeholderIndexMessage = "NAS 链路短暂中断，已保留本地目录索引并自动重试"
            }
            reportTelemetryFailure(error, source: "NAS 索引导入")
        }
    }

    func signalChangedNASParents(_ parentIDs: Set<String>) async {
        guard let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        for parentID in parentIDs {
            let identifier: NSFileProviderItemIdentifier = parentID == SynologyNASService.rootID
                ? .rootContainer
                : NSFileProviderItemIdentifier(parentID)
            try? await manager.signalEnumerator(for: identifier)
        }
        try? await manager.signalEnumerator(for: .workingSet)
    }

    /// Re-publishes only items that macOS has already materialized. This makes
    /// a decoration schema upgrade visible immediately without emitting all
    /// 463k NAS catalog entries as changes.
    func republishMaterializedFileProviderItems(store: MetadataStore, foldersOnly: Bool = false) async {
        guard let manager = NSFileProviderManager(for: Self.nasDomain),
              let snapshot = try? await MaterializedSetReader(manager: manager).read() else {
            return
        }
        let identifiers = Array(Set(
            (foldersOnly ? [] : snapshot.fileIdentifiers) + snapshot.directoryIdentifiers
        )).filter {
            $0 != NSFileProviderItemIdentifier.rootContainer.rawValue
        }
        for start in stride(from: 0, to: identifiers.count, by: 2_000) {
            let end = min(start + 2_000, identifiers.count)
            _ = try? await store.recordRemoteChangeIDs(Array(identifiers[start..<end]))
        }
        try? await manager.signalEnumerator(for: .workingSet)
    }

    /// One bounded pass per service lifetime. Keep the finished handle until
    /// account/share reset so health flaps cannot enqueue duplicate passes.
    func startLegacyNamespaceReplay(store: MetadataStore, manager: NSFileProviderManager) {
        guard legacyNamespaceReplayTask == nil else { return }
        legacyNamespaceReplayTask = Task {
            do {
                // -2009 is not accepted by signalErrorResolved. Apple's
                // modification API replays only the selected namespace fields.
                let legacy = PendingSetReader(manager: manager)
                _ = try await legacy.read()
                var replayed = 0
                for id in legacy.legacyVersionErrorIdentifiers
                    .intersection(legacy.knownUploadingIdentifiers).sorted().prefix(32) {
                    try Task.checkCancellation()
                    guard let record = try await store.item(id: id), record.isFolder else { continue }
                    do {
                        try await BoundedCallback.wait {
                            manager.requestModification(of: [.filename, .parentItemIdentifier],
                                forItemWithIdentifier: .init(id), options: [], completionHandler: $0)
                        }
                        replayed += 1
                    } catch is CancellationError { return }
                    catch {
                        let failure = error as NSError
                        NSLog("BinDrive namespace replay request failed domain=%@ code=%ld", failure.domain, failure.code)
                    }
                }
                if replayed > 0 { NSLog("BinDrive namespace metadata replay requested for %ld legacy item(s)", replayed) }
            } catch is CancellationError { return }
            catch {
                let failure = error as NSError
                NSLog("BinDrive historical namespace replay unavailable domain=%@ code=%ld", failure.domain, failure.code)
            }
        }
    }

    /// Connectivity recovery is independent of optional catalog downloads,
    /// badge refresh acknowledgements and historical namespace replays.
    /// transfer_current 的历史行会拖慢待传输汇总；启动后每小时清一次。
    func startTransferHistoryPrune(store: MetadataStore) {
        guard transferPruneTask == nil else { return }
        transferPruneTask = Task { [weak self] in
            defer { self?.transferPruneTask = nil }
            while !Task.isCancelled {
                try? await store.pruneTransferCurrent()
                do { try await Task.sleep(for: .seconds(3600)) } catch { return }
            }
        }
    }

    func startLocalUploadRuntime(store: MetadataStore, service: SynologyNASService) {
        guard localUploadRuntime == nil, let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        let runtime = NASLocalUploadRuntime(manager: manager, service: service, store: store) { [weak self] error in
            guard let self else { return }
            // A held reconciliation lane has no pending local body, so it is
            // surfaced as its own dashboard reason instead of a transfer
            // failure. Nothing is moving and nothing was lost.
            if let issue = error as? KernelLaneIssue {
                kernelLaneIssue = issue.errorDescription
                return
            }
            if let error { reportTelemetryFailure(error, source: "本地上传控制层") }
            else {
                clearTelemetryFailure(source: "本地上传控制层")
                kernelLaneIssue = nil
            }
        }
        localUploadRuntime = runtime
        // Do not start a coordinator during boot while sync is paused. The
        // normal resume transition starts this retained runtime when allowed.
        if !SyncPauseState.isPaused { runtime.start() }
    }

    func startNASHealthMonitoring(store: MetadataStore, service: SynologyNASService) {
        guard nasHealthTask == nil, let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        nasHealthTask = Task { [weak self] in
            // Also release throttling left by a previous host run after the
            // first authenticated success, not just an in-process transition.
            var recoverySignalled = false
            var nextTransportRecoverySignal = ContinuousClock.now
            var nextCertificateInspection = Date.distantPast
            var lastVolumeSpaceRefresh = Date.distantPast
            while !Task.isCancelled {
                do {
                    let recoveryStartedAt = Date()
                    let kernelOwned = try SyncWriterFence.production().state().mode == .kernel
                    let reachable: Bool
                    if kernelOwned {
                        // Recovery must test the same authenticated channel as
                        // the active writer, independently of FileStation.
                        guard let material = try NASServicePairingStore.load(scopeID: service.newFileScopeID) else {
                            throw NASServiceError.invalidConfiguration
                        }
                        let runtime = material.profile.transport == "lan" ? nil : try BinDriveTunnelRuntimeStore.load()
                        let client = try material.routedClient(runtime: runtime, expectedScope: service.newFileScopeID)
                        let health = try await client.health(scopeID: service.newFileScopeID,
                            clientID: material.profile.clientID, expectedServiceID: material.profile.serviceID)
                        guard health.writeEnabled else { throw NASServiceError.retry }
                        reachable = true
                    } else {
                        reachable = try await service.itemAtExactPath(relativePath: "") != nil
                    }
                    self?.transportReady = reachable
                    if reachable {
                        await self?.localUploadRuntime?.authenticatedTransportRecovered()
                        self?.nasCertificateChange = nil
                        self?.clearTelemetryFailure(source: "NAS 连接")
                        if kernelOwned {
                            self?.nasConnectionMessage = "NAS 同步服务已连接 · 正在同步"
                        } else {
                            let local = (await service.connectedEndpoint)?.host == (await service.configuredLocalBaseURL).host
                            self?.nasConnectionMessage = "\(local ? "局域网" : "公网")已连接 · \(await service.configuredSharePath)"
                        }
                        if Date().timeIntervalSince(lastVolumeSpaceRefresh) >= 300 {
                            if let space = try? await service.fetchConfiguredShareVolumeSpace() {
                                self?.nasVolumeSpace = space
                                lastVolumeSpaceRefresh = Date()
                            }
                        }
                    }
                    var recovered = 0
                    if reachable && !SyncPauseState.isPaused {
                        do {
                            recovered = try await store.reconcileRecoveredTransportPresentation(before: recoveryStartedAt)
                            self?.clearTelemetryFailure(source: "传输状态维护")
                        } catch {
                            // Local presentation maintenance cannot invalidate an
                            // authenticated channel or suppress download workers.
                            self?.reportTelemetryFailure(error, source: "传输状态维护")
                        }
                    }
                    if recovered > 0 {
                        recoverySignalled = false
                        NSLog("BinDrive retired %ld authenticated transport failure presentations; history retained", recovered)
                        manager.enqueueFinderRefresh(.workingSet)
                    }
                    if SyncPauseState.isPaused {
                        // A healthy connection is not permission to wake the
                        // system's upload queue while the user/installer has
                        // paused sync. Preserve pending operations and let the
                        // next authenticated check publish recovery on resume.
                        recoverySignalled = false
                    } else if reachable && !recoverySignalled {
                        // cannotSynchronize includes legacy transport errors from
                        // builds before 382. Retry once per confirmed recovery;
                        // real item conflicts still fail and remain visible.
                        do {
                            for code: NSFileProviderError.Code in [.serverUnreachable, .notAuthenticated, .cannotSynchronize] {
                                guard !SyncPauseState.isPaused else { break }
                                let error = NSError(domain: NSFileProviderErrorDomain, code: code.rawValue)
                                try await BoundedCallback.wait { manager.signalErrorResolved(error, completionHandler: $0) }
                            }
                            guard !SyncPauseState.isPaused else { continue }
                            // The system may keep this cosmetic acknowledgement
                            // pending while reconciling a large directory. It
                            // must not hold the transport recovery loop.
                            manager.enqueueFinderRefresh(.rootContainer, .workingSet)
                            // Historical metadata replay has its own task. Up to
                            // 32 system callbacks can each wait ten seconds;
                            // they must never occupy this health/retry loop.
                            if !kernelOwned { self?.startLegacyNamespaceReplay(store: store, manager: manager) }
                            recoverySignalled = true
                            nextTransportRecoverySignal = ContinuousClock.now.advanced(by: .seconds(60))
                            self?.clearTelemetryFailure(source: "系统同步恢复")
                            NSLog("BinDrive NAS recovery: authenticated health restored; File Provider retries released")
                        } catch {
                            // A scheduler callback failure does not make a
                            // successfully authenticated NAS unreachable.
                            self?.reportTelemetryFailure(error, source: "系统同步恢复")
                        }
                    } else if reachable, ContinuousClock.now >= nextTransportRecoverySignal {
                        // A body stream can fail while authenticated metadata
                        // remains healthy. The provider's serverUnreachable
                        // throttle still needs a recovery signal in that case;
                        // waiting for health to become false deadlocks recovery.
                        // Resolve ONLY transport throttling, never item conflicts.
                        nextTransportRecoverySignal = ContinuousClock.now.advanced(by: .seconds(60))
                        do {
                            guard !SyncPauseState.isPaused else { continue }
                            try await BoundedCallback.wait {
                                manager.signalErrorResolved(NSError(domain: NSFileProviderErrorDomain,
                                    code: NSFileProviderError.serverUnreachable.rawValue), completionHandler: $0)
                            }
                            NSLog("BinDrive NAS recovery: authenticated transport retry window refreshed")
                        } catch { self?.reportTelemetryFailure(error, source: "系统同步恢复") }
                    } else if !reachable { recoverySignalled = false }
                } catch is CancellationError { return }
                catch SynologyNASError.otpRequired {
                    self?.transportReady = false
                    self?.nasNeedsOTP = true
                    self?.nasConnectionMessage = "NAS 需要两步验证，请点连接设置重新输入验证码"
                    return // Resume with a new service after the user's authorization.
                }
                catch {
                    self?.transportReady = false
                    recoverySignalled = false
                    self?.nasConnectionMessage = "NAS 连接暂不可用"
                    self?.reportTelemetryFailure(error, source: "NAS 连接")
                    if NASCertificateTrustChange.needsInspection(after: error), Date() >= nextCertificateInspection {
                        nextCertificateInspection = Date().addingTimeInterval(60)
                        if let change = await Self.detectCertificateChange() {
                            self?.nasCertificateChange = change
                        }
                    }
                    if self?.nasCertificateChange != nil {
                        self?.nasConnectionMessage = "NAS 证书已变更，请核对指纹后重新信任"
                    }
                }
                // 健康时 60 秒一查；不可达时 5 秒快查，让菜单栏图标和 File Provider
                // 恢复信号紧跟实际链路，而不是等下一个整分钟。
                let delay = self?.transportReady == true || self?.nasCertificateChange != nil ? 60.0 : 5.0
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

}

// Best-effort display notifications have no bearing on a committed operation.
// Send them without holding the transfer, recovery or CLI task open.
extension NSFileProviderManager {
    func enqueueFinderRefresh(_ identifiers: NSFileProviderItemIdentifier...) {
        for identifier in identifiers {
            signalEnumerator(for: identifier) { error in
                if let failure = error as NSError? {
                    NSLog("BinDrive Finder refresh deferred domain=%@ code=%ld", failure.domain, failure.code)
                }
            }
        }
    }
}
