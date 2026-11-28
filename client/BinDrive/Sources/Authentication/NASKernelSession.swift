import Foundation
import CryptoKit
import Darwin
import FileProvider
import BinDriveCore
import BinDriveSyncKernel
import os

enum RebuildSourceWait: Error { case systemIdentityUnavailable }

/// An unavailable native lookup is not evidence of an identity mismatch.
/// Keep true mismatches held, while allowing a timed-out/unassigned system
/// identity to be retried without manufacturing a permanent conflict.
enum KernelNativeIdentityCheck {
    static func modificationGeneration(_ local: LocalInventoryResult, namespaceOnly: Bool) -> String? {
        if local.kind == .directory { return local.identity }
        guard local.kind == .file else { return nil }
        return namespaceOnly ? local.identity.map { "namespace:" + $0 } : local.generation
    }

    static func requireMatch(status: String, actual: String?, expected: String, mismatch: Error) throws {
        guard status == "nativeIdentityObserved" else { throw KernelError.notReady }
        guard actual == expected else { throw mismatch }
    }
}

/// Opens an explicitly migrated ledger. Opening the app never changes writer
/// ownership, imports a path as identity, or resets the legacy queue.
protocol NASKernelTransport: NASFileTransport, NASDirectoryTransport, NASFileContentTransport, NASObjectTransport, NASObjectContentTransport, NASObjectRefreshTransport, NASDirectoryInventoryTransport, NASDirectoryDiscoveryTransport {
    func health(scopeID: String, clientID: String, expectedServiceID: String) async throws -> NASServiceHealth
    func downloadObject(_ expected: NASObjectRecord, scope: String, client: String, to destination: URL, progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> NASObjectRecord
    func downloadFile(_ operation: NASFileRequest, revision: String, to destination: URL, progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> NASFileReceipt
}
extension NASServiceClient: NASKernelTransport {}
extension NASKernelTransport {
    func downloadObject(_ expected: NASObjectRecord, scope: String, client: String, to destination: URL, progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> NASObjectRecord {
        try await downloadObject(expected, scope: scope, client: client, to: destination)
    }
    func downloadFile(_ operation: NASFileRequest, revision: String, to destination: URL, progress: (@Sendable (Int64, Int64) -> Void)?) async throws -> NASFileReceipt {
        try await downloadFile(operation, revision: revision, to: destination)
    }
    func refreshObject(_ request: NASObjectRefresh) async throws -> NASObjectRefreshReceipt { throw KernelError.notReady }
    func objectChanges(scope: String, client: String, after: Int64, limit: Int) async throws -> NASObjectChangePage { throw KernelError.notReady }
    func inventoryDirectory(scope: String, client: String, path: String, snapshot: String, offset: Int, limit: Int) async throws -> NASDirectoryInventoryPage { throw KernelError.notReady }
    func discoveryChanges(scope: String, client: String, after: Int64, limit: Int) async throws -> NASDirectoryDiscoveryPage { throw KernelError.notReady }
    func observeObject(scope: String, client: String, path: String) async throws -> NASObjectObservation { throw KernelError.notReady }
    func importBaseline(_ request: NASBaselineImport) async throws -> NASBaselineReceipt { throw KernelError.notReady }
    func applyObjectMutation(_ request: NASObjectMutation, snapshot: NASFileSnapshot?) async throws -> NASObjectMutationReceipt { throw KernelError.notReady }
    func objectMutationStatus(_ request: NASObjectMutation) async throws -> NASObjectMutationStatus { throw KernelError.notReady }
    func downloadObject(_ expected: NASObjectRecord, scope: String, client: String, to destination: URL) async throws -> NASObjectRecord { throw KernelError.notReady }
}

/// Reads an absence proof through the authenticated NAS transport. The caller
/// must independently bind `ancestor` to the active catalog and rebuild epoch;
/// the result is evidence only and cannot acknowledge a native request.
enum NASKernelRecoveryAncestor {
    static func read(targetPath: String, ancestor: NASObjectObservation, scope: String, clientID: String,
                     transport: any NASKernelTransport) async throws -> NASMissingDescendantProof? {
        guard ancestor.kind == "directory", let physical = ancestor.physical_id,
              physical.count == 64, physical.allSatisfy({ $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }) else {
            throw KernelError.notReady
        }
        let fresh = try await transport.observeObject(scope: scope, client: clientID, path: ancestor.path)
        guard fresh.kind == "directory", fresh.path.utf8.elementsEqual(ancestor.path.utf8),
              fresh.device == ancestor.device, fresh.inode == ancestor.inode, fresh.physical_id == physical else { throw KernelError.conflict }
        let proof = try await NASDirectoryManifest.readMissingDescendantProof(scope: scope, client: clientID,
            ancestorPath: ancestor.path, targetPath: targetPath, expectedAncestor: fresh, transport: transport)
        let final = try await transport.observeObject(scope: scope, client: clientID, path: ancestor.path)
        guard final == fresh else { throw KernelError.conflict }
        return proof
    }
}


public struct NASKernelCallbackReady: Sendable {
    public let item: RemoteDriveItem
    let response: KernelNativeResponse
}
public struct NASKernelDownloadReady: Sendable {
    public let item: RemoteDriveItem
    let state: KernelCatalogObject?
    let projection: KernelCatalogProjection?
}
struct NASKernelObservedRebuildClaim: Sendable {
    let item: RemoteDriveItem
    let context: RebuildCatalogContext
    let root: URL
    let rootIdentity, identity, generation: String
    let isFolder: Bool
}
public struct NASKernelReimportReady: Sendable {
    public let item: RemoteDriveItem?
    public let hasLocalBody: Bool
    let existing: KernelCatalogObject?
    let creation: NASKernelCallbackReady?
    var observedClaim: NASKernelObservedRebuildClaim? = nil
    var preparedExistingRoot: URL? = nil
    var preparedExistingRequestID: String? = nil
}

/// Finder callbacks use the object ledger and prepared namespace. Only the
/// long-lived background worker consumes remote discovery and its large index.
public enum NASKernelSessionRole: Sendable {
    case nativeCallback
    case background

    func loadForBackground<T>(_ load: () throws -> T) rethrows -> T? {
        guard self == .background else { return nil }
        return try load()
    }
}

/// Coalesce public identity queries while counting each real system
/// call until it completes. A timed-out waiter is removed; it does not cancel
/// or free the underlying call, and it cannot accumulate indefinitely.
final class NativeIdentityQueryCoordinator: @unchecked Sendable {
    static let sharedParent = NativeIdentityQueryCoordinator(maximumPending: 4)
    static let sharedItem = NativeIdentityQueryCoordinator(maximumPending: 8)
    static let sharedRoot = NativeIdentityQueryCoordinator(maximumPending: 2)
    struct Key: Hashable, Sendable { let rootPath, parentPath, parentIdentity, domain: String }
    struct Identity: Sendable { let item, domain: String }
    typealias Completion = @Sendable (Identity?, Error?) -> Void
    struct Pending { let token: UUID; var waiters: [UUID: Completion] }
    let lock = NSLock()
    var pending: [Key: Pending] = [:]
    let maximumPending: Int
    init(maximumPending: Int = 8) { precondition(maximumPending > 0); self.maximumPending = maximumPending }

    @MainActor func resolve(key: Key, url: URL, seconds: Double = 5,
                            start: ((@escaping Completion) -> Void)? = nil) async throws -> Identity {
        let waiter = UUID()
        defer { removeWaiter(key: key, waiter: waiter) }
        return try await BoundedValueCallback.wait(seconds: seconds) { completion in
            var launch: UUID?, rejected = false
            lock.withLock {
                if var existing = pending[key] {
                    if existing.waiters.count >= 64 { rejected = true }
                    else { existing.waiters[waiter] = completion; pending[key] = existing }
                } else if pending.count >= maximumPending { rejected = true }
                else {
                    let token = UUID()
                    pending[key] = Pending(token: token, waiters: [waiter: completion])
                    launch = token
                }
            }
            if rejected { completion(nil, KernelError.notReady); return }
            if let token = launch {
                let finish: Completion = { identity, error in
                    let callbacks: [Completion] = self.lock.withLock {
                        guard let current = self.pending[key], current.token == token else { return [] }
                        self.pending.removeValue(forKey: key)
                        return Array(current.waiters.values)
                    }
                    for callback in callbacks { callback(identity, error) }
                }
                if let start { start(finish) }
                else {
                    NSFileProviderManager.getIdentifierForUserVisibleFile(at: url) { item, domain, error in
                        let identity = item.flatMap { item in domain.map { Identity(item: item.rawValue, domain: $0.rawValue) } }
                        finish(identity, error)
                    }
                }
            }
        }
    }

    func removeWaiter(key: Key, waiter: UUID) {
        lock.withLock {
            guard var existing = pending[key] else { return }
            existing.waiters.removeValue(forKey: waiter)
            pending[key] = existing
        }
    }
}

enum RebuildDirectoryIdentity {
    static func matches(_ expected: LocalFileMetadata, _ current: LocalFileMetadata) -> Bool {
        expected.kind == .directory && current.kind == .directory && !expected.isDataless && !current.isDataless && expected.identity == current.identity
    }
}

/// Finder opens a ledger session per callback. Share the authenticated read
/// across concurrent callbacks while each session validates its own receipt.
actor BaselineRootMountVerification {
    struct Key: Equatable, Sendable {
        let owner: KernelCatalogOwner
        let serviceID, rootPath, identity, receiptDigest: String
        let volume: UUID
    }

    var pending: (key: Key, token: UUID, task: Task<NASObjectRecord, Error>)?
    var verified: (key: Key, record: NASObjectRecord, expires: TimeInterval)?

    func verify(_ key: Key, read: @escaping @Sendable () async throws -> NASObjectRecord) async throws -> NASObjectRecord {
        if let verified, verified.key == key, verified.expires > ProcessInfo.processInfo.systemUptime { return verified.record }
        if let pending {
            guard pending.key == key else { throw KernelError.notReady }
            return try await pending.task.value
        }
        let token = UUID()
        let task = Task { try await read() }
        pending = (key, token, task)
        defer { if pending?.token == token { pending = nil } }
        let record = try await task.value
        verified = (key, record, ProcessInfo.processInfo.systemUptime + 300)
        return record
    }
}

/// Coalesce metadata-only lookup for frozen, unchanged reviewed files. Every
/// hit is rechecked against the inode and document ID before use.
actor RebuildOrphanDocumentIndex {
    struct Key: Hashable, Sendable {
        let rootPath, rootIdentity, parentID, parentPath, parentIdentity, epoch, planHash: String
        let includeExisting: Bool
    }
    struct Snapshot: Sendable {
        let paths: [UInt32: String]
        let ambiguous: Set<UInt32>
    }
    struct Pending { let token: UUID; let task: Task<Snapshot, Error> }
    var building: [Key: Pending] = [:]
    var cached: [Key: (Snapshot, TimeInterval)] = [:]

    func lookup(_ documentID: UInt32, key: Key, root: URL, parent: LocalFileMetadata,
                plan: RebuildImportPlan, mayRun: @escaping @Sendable () -> Bool) async throws -> String? {
        let now = ProcessInfo.processInfo.systemUptime
        cached = cached.filter { $0.value.1 > now }
        if let saved = cached[key]?.0 { return saved.ambiguous.contains(documentID) ? nil : saved.paths[documentID] }
        let pending: Pending
        if let existing = building[key] { pending = existing }
        else {
            let task = Task.detached(priority: .utility) {
                let candidates = try await plan.reviewedFileCandidates(parentPath: key.parentPath, includeExisting: key.includeExisting)
                var paths: [UInt32: String] = [:], ambiguous: Set<UInt32> = []
                for (index, candidate) in candidates.enumerated() {
                    if index.isMultiple(of: 256) { try Task.checkCancellation(); guard mayRun() else { throw CancellationError() } }
                    guard let previous = candidate.local else { throw KernelError.invalidInput }
                    let local = LocalInventory.inspect(root: root, relativePath: previous.path)
                    if local.status == "absent" { continue }
                    guard local.status == "present", local.rootIdentity == key.rootIdentity else { continue }
                    guard local.kind == .file, local.presence == previous.presence, local.identity == previous.identity else { continue }
                    do {
                        let metadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: previous.path)
                        guard metadata.kind == .file, metadata.isDataless == (local.presence == .placeholder), metadata.identity == local.identity,
                              metadata.generation == local.generation else { continue }
                        guard let id = try LocalUploadSnapshotter.documentIdentifier(root: root, relativePath: previous.path, expected: metadata) else { continue }
                        if let prior = paths[id], prior != previous.path { ambiguous.insert(id) }
                        else { paths[id] = previous.path }
                    } catch is CancellationError { throw CancellationError() }
                    catch { continue } // Hold only the raced/unreadable child.
                }
                let parentAfter = try LocalUploadSnapshotter.metadata(root: root, relativePath: key.parentPath)
                guard mayRun(), try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == key.rootIdentity,
                      RebuildDirectoryIdentity.matches(parent, parentAfter) else { throw KernelError.conflict }
                return Snapshot(paths: paths, ambiguous: ambiguous)
            }
            pending = Pending(token: UUID(), task: task)
            building[key] = pending
        }
        do {
            let snapshot = try await pending.task.value
            if building[key]?.token == pending.token {
                building.removeValue(forKey: key)
                if cached.count >= 2, let oldest = cached.min(by: { $0.value.1 < $1.value.1 }) { cached.removeValue(forKey: oldest.key) }
                cached[key] = (snapshot, ProcessInfo.processInfo.systemUptime + 30)
            }
            return snapshot.ambiguous.contains(documentID) ? nil : snapshot.paths[documentID]
        } catch { if building[key]?.token == pending.token { building.removeValue(forKey: key) }; throw error }
    }
}

/// Each lane has at most one active pass. A slow system or network callback in
/// one lane must not prevent independent ledger work from making progress.
private enum KernelLaneStop: Error { case ownerReleased }
actor KernelLaneSupervisor {
    var workers: (id: UUID, tasks: [Task<Void, Never>])?
    static let log = Logger(subsystem: "com.workbuddy.bindrive", category: "KernelLane")

    func start(lanes: [@Sendable () async throws -> Void], interval: Duration = .seconds(3),
               failed: @escaping @Sendable (Error) -> Void) {
        start(labeledLanes: lanes.map { (label: "", run: $0) }, interval: interval, failed: failed,
              recovered: { _ in }, health: { _ in })
    }

    /// A lane failure is reported with the lane that produced it. Without the
    /// label the caller can only see "a kernel worker failed", which is not
    /// enough to tell a projection conflict from an unreachable transport.
    ///
    /// `health` carries the set of lanes that are currently failing, so the
    /// caller can clear a transient failure once the lane makes progress
    /// again. Without it one early failure pinned the caller's error state for
    /// the rest of the session even though every later cycle succeeded.
    func start(labeledLanes: [(label: String, run: @Sendable () async throws -> Void)],
               interval: Duration = .seconds(3),
               failed: @escaping @Sendable (Error) -> Void,
               recovered: @escaping @Sendable (String) -> Void,
               health: @escaping @Sendable (Set<String>) -> Void) {
        guard workers == nil else { return }
        let tasks = labeledLanes.map { lane in
            Task { [weak self] in
                var consecutiveFailures = 0
                while !Task.isCancelled {
                    do {
                        try await lane.run()
                        if consecutiveFailures > 0 {
                            consecutiveFailures = 0
                            Self.log.notice("lane=\(lane.label, privacy: .public) recovered")
                            recovered(lane.label)
                            if let snapshot = await self?.noteRecovered(lane.label) {
                                health(snapshot)
                            }
                        }
                    }
                    catch KernelLaneStop.ownerReleased { return }
                    catch is CancellationError { if Task.isCancelled { return } }
                    catch {
                        if !Task.isCancelled {
                            consecutiveFailures += 1
                            if consecutiveFailures == 1 || consecutiveFailures.isMultiple(of: 20) {
                                let failure = error as NSError
                                Self.log.error("lane=\(lane.label, privacy: .public) consecutive=\(consecutiveFailures) domain=\(failure.domain, privacy: .public) code=\(failure.code) message=\(failure.localizedDescription, privacy: .public)")
                            }
                            failed(error)
                            if let snapshot = await self?.noteFailed(lane.label) {
                                health(snapshot)
                            }
                        }
                    }
                    do { try await Task.sleep(for: interval) } catch { return }
                }
            }
        }
        workers = (UUID(), tasks)
    }

    var failing: Set<String> = []

    /// The snapshot is returned only when the set changed, so callers publish
    /// health on a real transition instead of on every retry.
    func noteFailed(_ label: String) -> Set<String>? {
        failing.insert(label).inserted ? failing : nil
    }

    func noteRecovered(_ label: String) -> Set<String>? {
        failing.remove(label) != nil ? failing : nil
    }

    func stop() async {
        guard let group = workers else { return }
        for task in group.tasks { task.cancel() }
        for task in group.tasks { await task.value }
        if workers?.id == group.id { workers = nil }
    }
}

public actor NASKernelSession {
    /// Kept off until slot retirement, complete enumeration/change handling,
    /// policy restoration and real-domain acceptance are implemented.
    public nonisolated static let provisionalReimportEnabled = false
    // This handoff path remains disabled until crash recovery and real
    // File Provider acceptance have been validated for the active domain.
    static let verifiedExistingReimportHandoffEnabled = false
    static let reimportDomainQuery = OutstandingSystemRequestCoordinator<Data>(maximumPending: 1)
    static let provisionalURLQuery = OutstandingSystemRequestCoordinator<URL>(maximumPending: 4)
    static let orphanDocumentIndex = RebuildOrphanDocumentIndex()
    static let parentIdentityResolver = NativeIdentityQueryCoordinator.sharedParent
    static let orphanLog = Logger(subsystem: "com.workbuddy.bindrive", category: "OrphanResolution")
    static let namespaceLog = Logger(subsystem: "com.workbuddy.bindrive", category: "NamespaceValidation")
    let ledger: SyncKernelStore
    let catalog: MetadataStore
    let permit: SyncWriterPermit
    let client: any NASKernelTransport
    let profile: NASServicePairingProfile
    let captures: URL
    let processOwner: String
    let workerSupervisor = KernelLaneSupervisor()
    let mayRun: @Sendable () -> Bool
    var projectionCursor: Int64 = 0
    var incomingCursor: Int64 = 0
    var observationCursor = ""
    var nextDiscoveryWitnessScan: TimeInterval = 0
    var nextDiscoveryPruneAt: TimeInterval = 0
    var nextBaselinePruneAt: TimeInterval = 0
    var discoveryWitnesses: [Int64: Int64] = [:]
    var discoveryScanCursor: Int64 = 0
    var nextKeptDirectoryCheck: TimeInterval = 0
    var keptDirectoryCursor = ""
    var nextCaptureReclaimAt: TimeInterval = 0
    var captureReclaimSkippedNames = Set<String>()
    var discoveryRecoveryCursor: Int64 = 0
    var rebuildConflictCursor: Int64 = 0
    var rebuildConflictRetryAfter: [String: Date] = [:]
    var rebuildBaselineCursor = ""
    var rebuildBaselineRetryAfter: [String: Date] = [:]
    var rebuildBaselinePreparedCount = 0
    var rebuildBaselineDeferredCount = 0
    var provisionalObservationCursor = ""
    var provisionalObservationRetryAfter: [String: Date] = [:]
    var provisionalObservationDeferredCount = 0
    var provisionalBindingCursor = ""
    var provisionalBindingRetryAfter: [String: Date] = [:]
    var provisionalBindingDeferredCount = 0
    var provisionalRetirementRetryAfter: [String: Date] = [:]
    var provisionalRetirementDeferredCount = 0
    var provisionalLocalCursor = ""
    var provisionalLocalRetryAfter: [String: Date] = [:]
    var provisionalLocalDeferredCount = 0
    let observationRoot: URL?
    let namespace: PreparedNamespaceStore?
    let discoveryIndex: PreparedNamespaceIdentityIndex?
    let historicalIdentityReview: RebuildHistoricalIdentityReview?
    static let baselineLog = Logger(subsystem: "com.workbuddy.bindrive", category: "RebuildBaselines")
    public nonisolated let hasRebuildImportPlan: Bool

    struct RebuildReadSource: Decodable {
        let scope, domain, epoch, rootIdentity, sourceNamespaceSHA256, sourceReconciliationSHA256: String
    }

    public static func open(catalog: MetadataStore, scopeID: String, role: NASKernelSessionRole, root: URL? = nil) async throws -> NASKernelSession {
        let permit = try SyncWriterFence.production().acquire(.kernel)
        guard let owner = try await catalog.kernelCatalogOwner(), owner.scopeID == scopeID,
              owner.domainID == BinDrivePaths.nasDomainIdentifier else { throw KernelCatalogError.wrongOwner }
        guard let pairing = try NASServicePairingStore.load(scopeID: scopeID) else { throw NASServiceError.unauthorized }
        let runtime: BinDriveTailscaleRuntime?
        if pairing.profile.transport == "lan" { runtime = nil }
        else { runtime = try requireStartupRuntime(BinDriveTailscaleRuntimeStore.load()) }
        let directory = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel", isDirectory: true)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: scopeID, domainID: owner.domainID)
        guard await ledger.ledgerID == owner.ledgerID else { throw KernelCatalogError.wrongOwner }
        let hasSource = FileManager.default.fileExists(atPath: directory.appendingPathComponent("rebuild-source.json").path)
        guard hasSource == FileManager.default.fileExists(atPath: directory.appendingPathComponent("namespace.sqlite").path) else { throw KernelError.notReady }
        let namespace = hasSource ? try PreparedNamespaceStore(directory: directory, scope: scopeID, domain: owner.domainID, client: pairing.profile.clientID) : nil
        if let namespace, let plan = namespace.importPlan {
            guard try await catalog.rebuildCatalogContext() == RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256) else { throw KernelError.notReady }
        }
        let indexURL = directory.appendingPathComponent("namespace-identity-index.sqlite")
        let index: PreparedNamespaceIdentityIndex?
        if let namespace, root != nil, FileManager.default.fileExists(atPath: indexURL.path) {
            index = try role.loadForBackground {
                try PreparedNamespaceIdentityIndex(url: indexURL, sourceSHA256: namespace.sourceSHA256, scope: scopeID, epoch: namespace.epoch)
            }
        } else { index = nil }
        return try NASKernelSession(ledger: ledger, catalog: catalog, permit: permit,
            client: await NASServiceConnectionPool.shared.client(material: pairing, runtime: runtime, expectedScope: scopeID), profile: pairing.profile,
            captures: directory.appendingPathComponent("Captures", isDirectory: true), root: root, namespace: namespace, discoveryIndex: index)
    }

    /// The extension can receive callbacks while the main app is starting its
    /// tsnet helper. Absence of that short-lived runtime is a transport wait,
    /// not evidence that the durable catalog belongs to another writer.
    static func requireStartupRuntime(_ runtime: BinDriveTailscaleRuntime?) throws -> BinDriveTailscaleRuntime {
        guard let runtime else { throw NASServiceError.retry }
        return runtime
    }

    init(ledger: SyncKernelStore, catalog: MetadataStore, permit: SyncWriterPermit,
         client: any NASKernelTransport, profile: NASServicePairingProfile, captures: URL, root: URL? = nil,
         namespace: PreparedNamespaceStore? = nil, discoveryIndex: PreparedNamespaceIdentityIndex? = nil,
         historicalIdentityReview: RebuildHistoricalIdentityReview? = nil,
         mayRun: @escaping @Sendable () -> Bool = { !SyncPauseState.isPaused }) throws {
        guard permit.state.mode == .kernel else { throw KernelCatalogError.wrongOwner }
        self.ledger = ledger; self.catalog = catalog; self.permit = permit
        self.client = client; self.profile = profile; self.captures = captures; self.mayRun = mayRun; observationRoot = root
        self.namespace = namespace; self.discoveryIndex = discoveryIndex
        self.historicalIdentityReview = namespace?.historicalIdentityReview ?? historicalIdentityReview
        hasRebuildImportPlan = namespace?.importPlan != nil
        processOwner = try KernelProcessOwner.current()
    }

    public func heldDeletionIDs(_ candidates: [String]) async throws -> Set<String> {
        try await ledger.heldDeletionIDs(candidates)
    }

    public func archivedOperationIDs(_ candidates: [String]) async throws -> Set<String> {
        try await ledger.archivedOperationIDs(candidates)
    }

    enum WorkLane: CaseIterable, Sendable { case projections, remote, discovery, local, baselines, conflicts, provisionalObservation, provisionalBinding, provisionalLocal, provisionalRetirement, dispatch }

    public func start(committed: @escaping @Sendable (RemoteDriveItem) -> Void,
                      failed: @escaping @Sendable (Error) -> Void,
                      recovered: @escaping @Sendable (String) -> Void = { _ in },
                      laneHealth: @escaping @Sendable (Set<String>) -> Void = { _ in }) async {
        // A fresh namespace never schedules legacy import/reconciliation workers.
        // Disabled provisional lanes are omitted instead of spawning idle tasks.
        let activeLanes: [WorkLane]
        if namespace?.isFreshRemoteNamespace == true {
            activeLanes = [.projections, .remote, .discovery, .dispatch]
        } else if Self.provisionalReimportEnabled {
            activeLanes = WorkLane.allCases
        } else {
            activeLanes = [.projections, .remote, .discovery, .local, .baselines, .conflicts, .dispatch]
        }
        let lanes: [(label: String, run: @Sendable () async throws -> Void)] = activeLanes.map { lane in
            (label: "\(lane)", run: { [weak self] in
                guard let self else { throw KernelLaneStop.ownerReleased }
                try await self.runLane(lane, committed: committed)
            })
        }
        await workerSupervisor.start(labeledLanes: lanes, failed: failed, recovered: recovered, health: laneHealth)
    }
    public func stop() async {
        await workerSupervisor.stop()
    }

    func runLane(_ lane: WorkLane, committed: @Sendable (RemoteDriveItem) -> Void) async throws {
        try Task.checkCancellation(); guard mayRun() else { return }
        if Self.provisionalReimportEnabled && hasRebuildImportPlan {
            switch lane {
            case .provisionalObservation, .provisionalBinding, .provisionalLocal, .provisionalRetirement: break
            default: return
            }
        }
        switch lane {
        case .projections: try await drainProjections(committed: committed)
        case .remote:
            if let root = observationRoot { try await drainRemote(root: root, committed: committed) }
        case .discovery:
            if let root = observationRoot, discoveryIndex != nil { try await drainDiscovery(root: root, committed: committed) }
        case .local:
            if let root = observationRoot { try await drainRebuildLocal(root: root) }
        case .baselines:
            if let root = observationRoot { try await drainReservedRebuildBaselines(root: root, committed: committed) }
        case .conflicts:
            if let root = observationRoot { try await drainRebuildConflictHandoffs(root: root, committed: committed) }
        case .provisionalObservation:
            if Self.provisionalReimportEnabled, let root = observationRoot { try await drainProvisionalObservations(root: root) }
        case .provisionalBinding:
            if Self.provisionalReimportEnabled, let root = observationRoot { try await drainProvisionalBindings(root: root) }
        case .provisionalLocal:
            if Self.provisionalReimportEnabled, let root = observationRoot { try await drainProvisionalLocal(root: root) }
        case .provisionalRetirement:
            if Self.provisionalReimportEnabled, let root = observationRoot { try await drainProvisionalRetirements(root: root) }
        case .dispatch: try await drainDispatch(committed: committed)
        }
    }


    func recoverOwners() async throws {
        for owner in try await ledger.activeOwners() {
            if let evidence = try? KernelProcessOwner.verifyExit(of: owner) {
                try await ledger.recoverExitedOwner(evidence)
            }
        }
    }

    func usesObjectProtocol() async throws -> Bool {
        guard let root = try await catalog.rootID() else { throw KernelError.notReady }
        let version = try await ledger.objectVersion(root)
        if namespace?.isFreshRemoteNamespace == true {
            // The new-volume catalog has a single write authority, including after restart.
            guard let record = version?.record, !record.deleted, record.native_id == root,
                  record.client == profile.clientID, record.observation.kind == "directory",
                  record.observation.path.isEmpty else { throw KernelError.notReady }
            return true
        }
        return version != nil
    }

    func writableHealth() async throws {
        let health = try await client.health(scopeID: profile.scope, clientID: profile.clientID, expectedServiceID: profile.serviceID)
        let objectMode = try await usesObjectProtocol()
        let required = objectMode ? ["object-baselines", "conditional-object-mutations", "operation-status-v2", "object-versioned-content"] : ["create-file", "create-directory", "operation-status", "versioned-content"]
        guard health.writeEnabled, Set(required).isSubset(of: Set(health.capabilities)) else { throw NASServiceError.retry }
        try Task.checkCancellation()
        guard mayRun() else { throw CancellationError() }
    }

    func drain(committed: @Sendable (RemoteDriveItem) -> Void) async throws {
        if Self.provisionalReimportEnabled && hasRebuildImportPlan {
            guard let root = observationRoot else { throw KernelError.notReady }
            try await drainProvisionalObservations(root: root)
            try await drainProvisionalBindings(root: root)
            try await drainProvisionalLocal(root: root)
            try await drainProvisionalRetirements(root: root)
            return
        }
        var failure: Error?
        do { try await drainProjections(committed: committed) } catch { failure = error }
        if let root = observationRoot {
            do { try await drainRemote(root: root, committed: committed) } catch { failure = error }
            if discoveryIndex != nil {
                do { try await drainDiscovery(root: root, committed: committed) } catch { failure = error }
            }
            do { try await drainRebuildLocal(root: root) } catch { failure = error }
            do { try await drainReservedRebuildBaselines(root: root, committed: committed) } catch { failure = error }
            do { try await drainRebuildConflictHandoffs(root: root, committed: committed) } catch { failure = error }
        }
        try await drainDispatch(committed: committed)
        if let failure { throw failure }
    }

    func drainProjections(committed: @Sendable (RemoteDriveItem) -> Void) async throws {
        // Receipt replay is independent of network health and never reuploads.
        var failure: Error?
        let pending = try await ledger.pendingProjections(limit: 32, afterSequence: projectionCursor)
        projectionCursor = pending.last?.sequence ?? 0
        for projection in pending {
            if projection.operation.id.hasPrefix("rebuild-local-"),
               try await !ledger.hasObservedCreationCallback(operationID: projection.operation.id) {
                // Legacy observations did not retain a system request ID.
                // They can become remote-only only with a fresh absence proof.
                if projection.operation.sourceNativeID == nil, projection.operation.action == .uploadNew {
                    do { committed(try await projectVanishedRebuildSource(projection.operation)) }
                    catch { failure = error }
                }
                continue
            }
            do { committed(try await projectPending(projection.operation.id)) }
            catch { failure = error } // A held projection must not block unrelated objects.
        }
        if let failure { throw failure }
    }

    func drainDispatch(committed: @Sendable (RemoteDriveItem) -> Void) async throws {
        try await recoverOwners()
        var failure: Error?
        try await writableHealth()
        for change in try await ledger.pendingNativeChanges(dispatchAt: Date()) {
            do { committed(try await resumeNativeChange(change)) } catch { failure = error }
        }
        // Alternate status recovery and new work so a missing reply cannot
        // indefinitely starve independent new operations.
        for _ in 0..<8 {
            try Task.checkCancellation()
            guard mayRun() else { return }
            let recovery = try await ledger.claimUncertain(owner: processOwner)
            if let recovery { do { try await execute(recovery, recovery: true, committed: committed) } catch { failure = error } }
            let ready = try await ledger.claim(owner: processOwner)
            if let ready { do { try await execute(ready, recovery: false, committed: committed) } catch { failure = error } }
            if recovery == nil && ready == nil { break }
        }
        if failure == nil, mayRun() {
            await reclaimCommittedCapturesIfDue()
            await pruneSettledBaselinesIfDue()
        }
        if let failure { throw failure }
    }

    /// Periodically trims settled baseline import receipts and intents once
    /// objects live in `object_versions` (always keeping the root `path=''` row).
    func pruneSettledBaselinesIfDue() async {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        guard nowUptime >= nextBaselinePruneAt else { return }
        nextBaselinePruneAt = nowUptime + 3_600
        do {
            let report = try await ledger.pruneSettledBaselines(batchLimit: 5_000)
            if report.importedPruned >= 5_000 || report.intentsPruned >= 5_000 {
                nextBaselinePruneAt = nowUptime + 30
            }
            if report.importedPruned > 0 || report.intentsPruned > 0 {
                Self.baselineLog.info("settled baselines pruned imported=\(report.importedPruned) intents=\(report.intentsPruned)")
            }
        } catch {
            if !Task.isCancelled {
                Self.baselineLog.error("settled baselines prune error=\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Periodically reclaims committed, receipt-verified on-disk captures older
    /// than 7 days in small bounded batches so `Captures/` cannot grow without
    /// bound while keeping recent uploads and all unbound captures intact.
    func reclaimCommittedCapturesIfDue() async {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        guard nowUptime >= nextCaptureReclaimAt else { return }
        nextCaptureReclaimAt = nowUptime + 3_600
        do {
            let result = try await NASKernelNativeAdapter.reclaimCommittedCaptures(
                storage: captures,
                ledger: ledger,
                permit: permit,
                minimumAge: 7 * 86_400,
                limit: 256,
                scanLimit: 4_096,
                dryRun: false,
                skipNames: captureReclaimSkippedNames
            )
            if captureReclaimSkippedNames.count < 16_384 {
                captureReclaimSkippedNames.formUnion(result.unsafeNames)
            }
            if result.report.reclaimed > 0 {
                // More aged committed captures may remain; run again sooner
                // while keeping each pass small and low-impact.
                nextCaptureReclaimAt = nowUptime + 300
                NSLog("BinDrive reclaimed %ld committed captures (%lld bytes)", result.report.reclaimed, result.report.reclaimedBytes)
            }
        } catch {
            NSLog("BinDrive capture GC deferred: %@", error.localizedDescription)
        }
    }

    /// Cleanup decisions are a hold, never a deletion or an acknowledgement.
    /// Ancestors are included because moving a directory also moves its held
    /// descendants. The empty root itself is not an operation target.
    func requireCleanupClear(paths: [String]) async throws {
        guard let namespace else { return }
        if namespace.isFreshRemoteNamespace { return }
        guard let plan = namespace.importPlan else { throw KernelError.notReady }
        try plan.requireCleanupSnapshot()
        guard plan.hasCleanupHolds else { return }
        for path in paths where !path.isEmpty {
            guard try await !plan.overlapsCleanupHold(path: path) else { throw KernelError.notReady }
            let presentation = RemoteDriveItem.presentationPath(relativePath: path, isFolder: false)
            if presentation != path {
                guard try await !plan.overlapsCleanupHold(path: presentation) else { throw KernelError.notReady }
            }
        }
    }

    func requireCleanupClear(operation: KernelOperation) async throws {
        guard let namespace else { return }
        if namespace.isFreshRemoteNamespace { return }
        guard let plan = namespace.importPlan else { throw KernelError.notReady }
        try plan.requireCleanupSnapshot()
        guard plan.hasCleanupHolds else { return }
        var paths: [String] = []
        let context = try await ledger.publicationContext(operationID: operation.id)
        let item = try await catalog.item(id: operation.objectID)
        let version = try await ledger.objectVersion(operation.objectID)
        let intent = try await ledger.nativeChange(operationID: operation.id)
        if let context { paths.append(context.relativePath) }
        if let item { paths.append(item.relativePath) }
        if let version { paths.append(version.record.observation.path) }
        if let intent {
            guard intent.original.record.native_id == operation.objectID else { throw KernelError.conflict }
            paths.append(contentsOf: [intent.original.record.observation.path, intent.relativePath])
        }
        var destination = context?.relativePath
        if let parent = try await catalog.item(id: operation.parentID), parent.isFolder, !parent.isDeleted {
            let target = [parent.isRoot ? "" : parent.relativePath, operation.name].filter { !$0.isEmpty }.joined(separator: "/")
            destination = target
            paths.append(target)
        }
        if operation.action == .moveRemote, intent == nil {
            // A post-commit object may already have its destination path. If
            // no durable native intent or older catalog path identifies the
            // source, it is unsafe to infer that the source was unheld.
            guard let destination, [item?.relativePath, version?.record.observation.path]
                .compactMap({ $0 }).contains(where: { !$0.isEmpty && $0 != destination }) else { throw KernelError.notReady }
        }
        guard !paths.isEmpty else { throw KernelError.notReady }
        try await requireCleanupClear(paths: paths)
    }
}

public struct NASKernelModificationReady: Sendable {
    public let item: RemoteDriveItem
    public let contentResponse: NASKernelCallbackReady?
    let metadataResponse: KernelCatalogObject?
    var confirmedCurrentContents = false
    public var hasContentResponse: Bool { contentResponse != nil || confirmedCurrentContents }
}
