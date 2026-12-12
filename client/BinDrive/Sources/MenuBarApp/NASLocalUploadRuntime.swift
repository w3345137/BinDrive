@preconcurrency import FileProvider
import Foundation
import OSLog
import BinDriveCore
import BinDriveAuth

/// Background kernel lanes that stop making progress are a reconciliation
/// hold, not a failed transfer: no local body is waiting to reach the NAS.
/// Reporting them through the transfer error channel ignored that difference
/// and pinned the menu bar to "unresolved transfer problem" indefinitely.
struct KernelLaneIssue: LocalizedError {
    let reasons: [String: String]
    var errorDescription: String? {
        let names = ["projections": "Finder 状态更新", "remote": "远端变更", "discovery": "目录发现", "dispatch": "操作派发",
                     "local": "本地变更", "baselines": "基线核对", "conflicts": "冲突核对",
                     "provisionalObservation": "临时文件检查", "provisionalBinding": "临时文件绑定",
                     "provisionalLocal": "临时文件处理", "provisionalRetirement": "临时文件收尾"]
        let details = reasons.keys.sorted().map { "\(names[$0] ?? $0) · \(reasons[$0] ?? "")" }
        return details.joined(separator: "，") + "。后台正在重试"
    }
}

/// Owns the security scope, asynchronous start and joined shutdown of the
/// local engine. UI/index refreshes are notifications, never upload gates.
@MainActor final class NASLocalUploadRuntime {
    private let manager: NSFileProviderManager
    private let service: SynologyNASService
    private let store: MetadataStore
    private let failed: @MainActor (Error?) -> Void
    private var coordinator: LocalUploadCoordinator?
    func heldDeletionIDs(_ candidates: [String]) async throws -> Set<String> {
        try await kernelCoordinator?.heldDeletionIDs(candidates) ?? []
    }
    func archivedOperationIDs(_ candidates: [String]) async throws -> Set<String> {
        try await kernelCoordinator?.archivedOperationIDs(candidates) ?? []
    }

    private var kernelCoordinator: NASKernelSession?
    private var rebuildImportScheduler: NASRebuildImportScheduler?
    private var startup: Task<Void, Never>?
    private var transition: Task<Void, Never>?
    private var root: URL?
    private var holdsSecurityScope = false
    private var stopped = false
    private var generation = UUID()
    private var pendingParents = Set<String>()
    private var signalTask: Task<Void, Never>?
    private var pendingWorkingSet = false
    private var signalRetryDelay: Double = 0.5
    private static let signalLog = Logger(subsystem: "com.workbuddy.bindrive", category: "LocalUploadSignals")
    private var directoryConflictReported = false

    init(manager: NSFileProviderManager, service: SynologyNASService, store: MetadataStore,
         failed: @escaping @MainActor (Error?) -> Void) {
        self.manager = manager; self.service = service; self.store = store; self.failed = failed
    }

    func start() {
        guard startup == nil, coordinator == nil, kernelCoordinator == nil, !stopped else { return }
        let token = generation
        startup = Task { [weak self] in
            guard let self else { return }
            defer { if generation == token { startup = nil } }
            while !Task.isCancelled, !stopped, generation == token {
                var candidate: LocalUploadCoordinator?
                var visibleRoot: URL?
                var scoped = false
                do {
                    try writeState("starting")
                    let location: URL = try await BoundedValueCallback<URL>.wait(seconds: 5) { [self] completion in
                        self.manager.getUserVisibleURL(for: .rootContainer, completionHandler: completion)
                    }
                    visibleRoot = location; scoped = location.startAccessingSecurityScopedResource()
                    try Task.checkCancellation()
                    let expectedScope = service.newFileScopeID
                    guard let configuration = try SharedNASConfigurationStore.loadConfiguration(),
                          (SynologyNASService.kernelScopeIdentifier() ?? configuration.localUploadScopeID) == expectedScope else { throw LocalUploadExecutionIssue.scopeChanged }
                    let storage = try BinDrivePaths.localUploadDirectoryURL()
                    let writer = try await NASKernelSession.activeWriter(catalog: store)
                    if writer.state.mode == .kernel {
                        let engine = try await NASKernelSession.open(catalog: store, scopeID: expectedScope, role: .background, root: location, writer: writer)
                        try Task.checkCancellation()
                        guard !stopped, generation == token else { throw CancellationError() }
                        try writeState("running-kernel")
                        await engine.start(committed: { [weak self] item in
                            Task { @MainActor [weak self] in self?.scheduleSignals(parentID: item.parentID) }
                        }, failed: { _ in
                            // Lane detail travels through laneHealth so it is
                            // reported as a reconciliation hold and clears as
                            // soon as the lane makes progress again.
                        }, laneHealth: { [weak self] failing in
                            Task { @MainActor [weak self] in
                                guard let self, self.generation == token, !self.stopped else { return }
                                if failing.isEmpty { self.failed(nil) }
                                else { self.failed(KernelLaneIssue(reasons: failing)) }
                            }
                        })
                        guard !stopped, generation == token, !Task.isCancelled else {
                            await engine.stop()
                            throw CancellationError()
                        }
                        kernelCoordinator = engine; root = location; holdsSecurityScope = scoped
                        visibleRoot = nil
                        let marker = storage.appendingPathComponent("Kernel/reimport-epoch.json")
                        if engine.hasRebuildImportPlan, FileManager.default.fileExists(atPath: marker.path) {
                            let scheduler = NASRebuildImportScheduler(store: store, root: location, scope: expectedScope)
                            rebuildImportScheduler = scheduler
                            scheduler.start()
                        }
                        failed(nil); scheduleSignals(parentID: nil)
                        return
                    }
                    let engine = try await LocalUploadCoordinator(backend: service, store: store, root: location, storage: storage,
                        reconciliationRequest: UserDefaults.standard.string(forKey: "LocalSyncReconciliationRequest"),
                        mayRun: { !SyncPauseState.isPaused }, committed: { [weak self] item in
                            Task { @MainActor [weak self] in self?.scheduleSignals(parentID: item.isRoot ? item.id : item.parentID) }
                        }, failure: { [weak self] domain, code in
                            Task { @MainActor [weak self] in
                                if domain == "BinDrive.LocalDirectoryConflict" { self?.reportDirectoryConflict() }
                                else { self?.failed(NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: "本地上传控制层等待恢复（\(domain) / \(code)）"])) }
                            }
                        })
                    candidate = engine
                    try Task.checkCancellation()
                    guard !stopped, generation == token else { throw CancellationError() }
                    try await engine.start()
                    let heldDirectories = try await engine.blockingDirectoryCount()
                    try Task.checkCancellation()
                    guard !stopped, generation == token else { throw CancellationError() }
                    try writeState("running")
                    coordinator = engine; root = location; holdsSecurityScope = scoped
                    candidate = nil; visibleRoot = nil
                    if heldDirectories > 0 { reportDirectoryConflict() } else { failed(nil) }
                    scheduleSignals(parentID: nil)
                    return
                } catch {
                    if let candidate { await candidate.stop() }
                    if scoped, let visibleRoot { visibleRoot.stopAccessingSecurityScopedResource() }
                    if error is CancellationError || Task.isCancelled { return }
                    failed(error)
                    try? writeState("waiting")
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                }
            }
        }
    }

    /// Serialize pause/resume transitions. The shared pause bit prevents new
    /// writes immediately; this task then cancels and joins in-flight work.
    func setPaused(_ paused: Bool) {
        let previous = transition
        transition = Task { [weak self] in
            await previous?.value
            guard let self, !stopped else { return }
            if paused { await stopWorkers() }
            else { start() }
        }
    }

    func authenticatedTransportRecovered() async {
        await coordinator?.authenticatedTransportRecovered()
        await kernelCoordinator?.wakeLanes()
    }

    func confirmedFileMove(from old: RemoteDriveItem, to new: RemoteDriveItem) async {
        do { _ = try await coordinator?.confirmedFileMove(from: old, to: new) }
        catch { NSLog("BinDrive recovered file move identity reconciliation deferred") }
    }

    func stop() async {
        stopped = true
        await transition?.value
        transition = nil
        await stopWorkers()
    }

    private func stopWorkers() async {
        generation = UUID()
        let starting = startup; startup = nil; starting?.cancel()
        await starting?.value
        if let rebuildImportScheduler { await rebuildImportScheduler.stop() }
        rebuildImportScheduler = nil
        if let coordinator { await coordinator.stop() }
        coordinator = nil
        if let kernelCoordinator { await kernelCoordinator.stop() }
        kernelCoordinator = nil
        let signal = signalTask; signalTask = nil; signal?.cancel(); pendingParents.removeAll()
        await signal?.value
        pendingWorkingSet = false; signalRetryDelay = 0.5
        if holdsSecurityScope { root?.stopAccessingSecurityScopedResource() }
        holdsSecurityScope = false; root = nil
        try? writeState("stopped")
    }

    private func scheduleSignals(parentID: String?) {
        guard !stopped, !Task.isCancelled else { return }
        if let parentID { pendingParents.insert(parentID) }
        pendingWorkingSet = true
        startSignalDrain()
    }

    private func startSignalDrain() {
        guard signalTask == nil, !stopped,
              pendingWorkingSet || !pendingParents.isEmpty else { return }
        let token = generation
        signalTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == token {
                    signalTask = nil
                    if !Task.isCancelled, !stopped { startSignalDrain() }
                }
            }
            do { try await Task.sleep(for: .seconds(signalRetryDelay)) } catch { return }
            guard !Task.isCancelled, !stopped, generation == token else { return }
            let parents = Array(pendingParents.prefix(8))
            // Remove before awaiting, so a newer commit to the same parent
            // remains dirty. Failed deliveries are merged back, never dropped.
            pendingParents.subtract(parents)
            var unacknowledged = Set(parents)
            do {
                let rootID = try await store.rootID()
                for parent in parents {
                    try Task.checkCancellation()
                    try await BoundedCallback.wait(seconds: 5) { [manager] completion in
                        manager.signalEnumerator(for: parent == rootID ? .rootContainer : .init(parent),
                                                 completionHandler: completion)
                    }
                    unacknowledged.remove(parent)
                }
                try Task.checkCancellation()
                if pendingWorkingSet {
                    pendingWorkingSet = false
                    do {
                        try await BoundedCallback.wait(seconds: 5) { [manager] completion in
                            manager.signalEnumerator(for: .workingSet, completionHandler: completion)
                        }
                    } catch {
                        pendingWorkingSet = true
                        throw error
                    }
                }
                signalRetryDelay = 0.5
                if directoryConflictReported, let coordinator,
                   (try? await coordinator.blockingDirectoryCount()) == 0 {
                    directoryConflictReported = false; failed(nil)
                }
            } catch {
                guard generation == token, !Task.isCancelled, !stopped else { return }
                pendingParents.formUnion(unacknowledged)
                signalRetryDelay = min(30, max(2, signalRetryDelay * 2))
                let failure = error as NSError
                Self.signalLog.notice("Finder refresh deferred; parents=\(self.pendingParents.count) workingSet=\(self.pendingWorkingSet) retrySeconds=\(self.signalRetryDelay) error=\(failure.domain, privacy: .public)/\(failure.code)")
            }
        }
    }

    private func writeState(_ phase: String) throws {
        let directory = try BinDrivePaths.localUploadDirectoryURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let state: [String: Any] = ["schema": 1, "pid": ProcessInfo.processInfo.processIdentifier,
            "phase": phase, "scope": service.newFileScopeID, "updatedAt": Date().timeIntervalSince1970,
            "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"]
        let url = directory.appendingPathComponent("runtime-state.json")
        try JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func reportDirectoryConflict() {
        directoryConflictReported = true
        let token = generation
        Task { [weak self] in
            guard let self, let coordinator else { return }
            let detail = (try? await coordinator.directoryHoldDescription()) ?? "本地目录状态需要核对"
            guard generation == token, !stopped else { return }
            if detail.isEmpty { directoryConflictReported = false; failed(nil); return }
            failed(NSError(domain: "BinDrive.LocalDirectoryConflict", code: 409, userInfo: [NSLocalizedDescriptionKey:
                detail + "；其他文件继续同步，原件和待处理记录均保留。" ]))
        }
    }
}
