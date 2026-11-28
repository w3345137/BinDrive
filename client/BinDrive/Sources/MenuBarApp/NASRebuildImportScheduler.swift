@preconcurrency import FileProvider
import Foundation
import OSLog
import BinDriveCore
import BinDriveAuth
import BinDriveSyncKernel

/// Advances an existing File Provider disk import from claimed parents. It
/// only schedules system coordination: the native callback remains the sole
/// authority that can claim a child or submit its protected contents.
@MainActor final class NASRebuildImportScheduler {
    private let store: MetadataStore
    private let root: URL
    private let scope: String
    // Pause/resume can replace the scheduler while File Provider is still
    // finishing a cancelled request; keep the actual slot process-wide.
    private static let coordinator = RebuildDirectoryCoordinator()
    // A stuck orphan traversal must never consume the regular import slot.
    // Both coordinators retain their own slot until the system really returns.
    private static let orphanCoordinator = RebuildDirectoryCoordinator()
    private static let domainQuery = OutstandingSystemRequestCoordinator<Data>(maximumPending: 1)
    private var worker: Task<Void, Never>?
    private var orphanWorker: Task<Void, Never>?
    private static let log = Logger(subsystem: "com.workbuddy.bindrive", category: "RebuildImportScheduler")

    init(store: MetadataStore, root: URL, scope: String) {
        self.store = store; self.root = root; self.scope = scope
    }

    func start() {
        guard worker == nil, orphanWorker == nil else { return }
        worker = Task { [weak self] in await self?.run() }
        orphanWorker = Task { [weak self] in await self?.runOrphanParents() }
    }

    func stop() async {
        let task = worker, orphanTask = orphanWorker
        worker = nil; orphanWorker = nil
        task?.cancel(); orphanTask?.cancel()
        await task?.value; await orphanTask?.value
    }

    private func currentBackingIdentity(domainID: String) async throws -> Data {
        try await Self.domainQuery.request(key: domainID, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domainID })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
    }

    private func run() async {
        var cursor = ""
        while !Task.isCancelled {
            do {
                guard !SyncPauseState.isPaused, try SyncWriterFence.production().state().mode == .kernel,
                      let owner = try await store.kernelCatalogOwner(), owner.scopeID == scope,
                      owner.domainID == BinDrivePaths.nasDomainIdentifier,
                      let context = try await store.rebuildCatalogContext() else { throw KernelError.notReady }
                let kernel = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel")
                let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: Data(contentsOf: kernel.appendingPathComponent("reimport-epoch.json")))
                let plan = try RebuildImportPlan(url: kernel.appendingPathComponent("reconciliation.sqlite"), scope: scope,
                                                 rootIdentity: marker.rootIdentity, sourceSHA256: context.sourceSHA256)
                let backingIdentity = try await currentBackingIdentity(domainID: owner.domainID)
                try marker.validate(epoch: context.epoch, scope: scope, domain: owner.domainID, rootIdentity: plan.rootIdentity,
                                    namespaceSHA256: marker.namespaceSHA256, reconciliationSHA256: context.sourceSHA256,
                                    backingStoreIdentity: backingIdentity)
                let candidates = try await store.rebuildDirectoriesNeedingImport(context: context, afterID: cursor)
                if candidates.isEmpty {
                    cursor = ""
                    try await Task.sleep(for: .seconds(60))
                    continue
                }
                for item in candidates {
                    try Task.checkCancellation()
                    cursor = item.id
                    do {
                        try await coordinate(item: item, marker: marker, context: context, plan: plan, domainID: owner.domainID,
                                             coordinator: Self.coordinator)
                        Self.log.notice("Coordinated one verified rebuild directory")
                        try await Task.sleep(for: .seconds(2))
                    } catch is CancellationError { throw CancellationError() }
                    catch RebuildDirectoryCoordinator.AdmissionError.busy {
                        // A previous timed-out system coordination remains active.
                        try await Task.sleep(for: .seconds(30))
                    } catch {
                        // No name or identifier in the log. A mismatch is not
                        // a claim and does not block other parent directories.
                        let failure = error as NSError
                        Self.log.notice("Rebuild directory deferred domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                        try await Task.sleep(for: .milliseconds(250))
                    }
                }
            } catch is CancellationError { return }
            catch {
                let failure = error as NSError
                Self.log.notice("Rebuild scheduler waiting domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }

    private func coordinate(item: RemoteDriveItem, marker: RebuildImportEpoch, context: RebuildCatalogContext,
                            plan: RebuildImportPlan, domainID: String, coordinator: RebuildDirectoryCoordinator) async throws {
        guard !SyncPauseState.isPaused, item.isFolder, !item.isDeleted,
              try await store.item(id: item.id) == item,
              try await store.rebuildCatalogContext() == context else { throw KernelError.notReady }
        let observedRoot = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domainID)
        guard observedRoot == marker.rootIdentity else { throw KernelError.wrongScope }
        let path = item.isRoot ? "" : item.fileProviderRelativePath
        let expectedIdentity: String
        if item.isRoot {
            guard try await store.rootID() == item.id else { throw KernelError.conflict }
            expectedIdentity = marker.rootIdentity
        } else {
            guard try await store.isClaimedRebuildItem(id: item.id, epoch: context.epoch, path: item.relativePath),
                  let original = try await plan.entry(path: item.relativePath)?.local,
                  original.kind == .directory, original.rootIdentity == marker.rootIdentity,
                  let frozenIdentity = original.identity else { throw KernelError.notReady }
            let observations = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: domainID)
            guard let observed = observations.first, observed.status == "nativeIdentityObserved", observed.nativeID == item.id,
                  observed.local.rootIdentity == marker.rootIdentity, let identity = observed.local.identity,
                  (identity == frozenIdentity || RebuildSourceIdentity.permitsZeroBirthParentRecheck(frozen: frozenIdentity, current: identity)),
                  observed.local.kind == .directory, observed.local.presence == .materialized else { throw KernelError.conflict }
            expectedIdentity = identity
        }
        try Task.checkCancellation()
        guard !SyncPauseState.isPaused, try await store.item(id: item.id) == item,
              try await store.rebuildCatalogContext() == context else { throw KernelError.notReady }
        let backingIdentity = try await currentBackingIdentity(domainID: domainID)
        try marker.validate(epoch: context.epoch, scope: scope, domain: domainID, rootIdentity: plan.rootIdentity,
                            namespaceSHA256: marker.namespaceSHA256, reconciliationSHA256: context.sourceSHA256,
                            backingStoreIdentity: backingIdentity)
        try Task.checkCancellation()
        guard !SyncPauseState.isPaused else { throw KernelError.notReady }
        let current = try LocalUploadSnapshotter.metadata(root: root, relativePath: path)
        guard current.kind == .directory, !current.isDataless, current.identity == expectedIdentity else { throw KernelError.conflict }
        let target = path.isEmpty ? root : root.appendingPathComponent(path)
        let expectedRoot = marker.rootIdentity, capturedRoot = root
        try await coordinator.coordinate(url: target) { coordinated in
            let currentRoot = try LocalUploadSnapshotter.metadata(root: capturedRoot, relativePath: "")
            let currentTarget = try LocalUploadSnapshotter.metadata(root: capturedRoot, relativePath: path)
            guard coordinated.standardizedFileURL == target.standardizedFileURL,
                  currentRoot.kind == .directory, !currentRoot.isDataless, currentRoot.identity == expectedRoot,
                  currentTarget.kind == .directory, !currentTarget.isDataless, currentTarget.identity == expectedIdentity else { throw KernelError.conflict }
        }
    }

    /// The disk import can stall when an approved dataless child is under a
    /// frozen local-only folder which has no catalog ID yet. Coordination is
    /// a read-only request to the system, not a claim, delete or callback.
    private func runOrphanParents() async {
        var cursor = ""
        var coordinatedAt: [String: Date] = [:]
        while !Task.isCancelled {
            do {
                guard !SyncPauseState.isPaused, try SyncWriterFence.production().state().mode == .kernel,
                      let owner = try await store.kernelCatalogOwner(), owner.scopeID == scope,
                      owner.domainID == BinDrivePaths.nasDomainIdentifier,
                      let context = try await store.rebuildCatalogContext() else { throw KernelError.notReady }
                let directory = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel")
                let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: Data(contentsOf: directory.appendingPathComponent("reimport-epoch.json")))
                let plan = try RebuildImportPlan(url: directory.appendingPathComponent("reconciliation.sqlite"), scope: scope,
                                                 rootIdentity: marker.rootIdentity, sourceSHA256: context.sourceSHA256)
                let backing = try await currentBackingIdentity(domainID: owner.domainID)
                try marker.validate(epoch: context.epoch, scope: scope, domain: owner.domainID, rootIdentity: plan.rootIdentity,
                                    namespaceSHA256: marker.namespaceSHA256, reconciliationSHA256: context.sourceSHA256,
                                    backingStoreIdentity: backing)
                let candidates = try await plan.orphanParentCandidates(afterPath: cursor, limit: 32)
                if candidates.isEmpty {
                    cursor = ""; coordinatedAt = coordinatedAt.filter { Date().timeIntervalSince($0.value) < 300 }
                    try await Task.sleep(for: .seconds(60)); continue
                }
                for entry in candidates {
                    try Task.checkCancellation()
                    do {
                        guard let frozen = entry.local, frozen.kind == .directory, frozen.presence == .materialized,
                              frozen.rootIdentity == marker.rootIdentity, let identity = frozen.identity,
                              try await store.item(relativePath: entry.path) == nil else { cursor = entry.path; continue }
                        let ancestorPath = (entry.path as NSString).deletingLastPathComponent
                        guard let ancestor = try await store.item(relativePath: ancestorPath), ancestor.isFolder, !ancestor.isDeleted,
                              ancestor.relativePath.utf8.elementsEqual(ancestorPath.utf8) else { cursor = entry.path; continue }
                        if let prior = coordinatedAt[ancestor.id], Date().timeIntervalSince(prior) < 300 { cursor = entry.path; continue }
                        if !ancestor.isRoot {
                            guard try await store.isClaimedRebuildItem(id: ancestor.id, epoch: context.epoch, path: ancestorPath) else { cursor = entry.path; continue }
                        }
                        let current = LocalInventory.inspect(root: root, relativePath: entry.path)
                        guard current.status == "present", current.kind == .directory, current.presence == .materialized,
                              current.rootIdentity == marker.rootIdentity, current.identity == identity,
                              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: owner.domainID) == marker.rootIdentity,
                              try await store.rebuildCatalogContext() == context, !SyncPauseState.isPaused else { cursor = entry.path; continue }
                        // The orphan itself has no catalog/native ownership yet.
                        // Coordinate only its already-claimed ancestor, using a
                        // separate bounded slot, and let the system request any
                        // children through its normal import callbacks.
                        try await coordinate(item: ancestor, marker: marker, context: context, plan: plan,
                                             domainID: owner.domainID, coordinator: Self.orphanCoordinator)
                        coordinatedAt[ancestor.id] = Date(); cursor = entry.path
                        Self.log.notice("Coordinated one verified orphan parent")
                        try await Task.sleep(for: .seconds(2))
                    } catch is CancellationError { throw CancellationError() }
                    catch RebuildDirectoryCoordinator.AdmissionError.busy {
                        try await Task.sleep(for: .seconds(10)); break
                    } catch {
                        cursor = entry.path
                        let failure = error as NSError
                        Self.log.notice("Orphan parent deferred domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                    }
                }
                try await Task.sleep(for: .milliseconds(250))
            } catch is CancellationError { return }
            catch {
                let failure = error as NSError
                Self.log.notice("Orphan parent scheduler waiting domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }
}
