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
final class KernelLaneWakeSignal: @unchecked Sendable {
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

private enum KernelLaneStop: Error { case ownerReleased }
actor KernelLaneSupervisor {
    var workers: (id: UUID, tasks: [Task<Void, Never>], wakes: [KernelLaneWakeSignal])?
    static let log = Logger(subsystem: "com.workbuddy.bindrive", category: "KernelLane")

    func start(lanes: [@Sendable () async throws -> Void], interval: Duration = .seconds(3),
               failed: @escaping @Sendable (Error) -> Void) {
        startAdaptive(
            labeledLanes: lanes.map { lane in (label: "", idleMaxInterval: interval, run: { try await lane(); return true }) },
            interval: interval, failed: failed, recovered: { _ in }, health: { _ in }
        )
    }

    /// A lane failure is reported with the lane that produced it. Without the
    /// label the caller can only see "a kernel worker failed", which is not
    /// enough to tell a projection conflict from an unreachable transport.
    ///
    /// `health` carries the current reasons by failing lane, so the
    /// caller can clear a transient failure once the lane makes progress
    /// again. Without it one early failure pinned the caller's error state for
    /// the rest of the session even though every later cycle succeeded.
    func start(labeledLanes: [(label: String, run: @Sendable () async throws -> Void)],
               interval: Duration = .seconds(3),
               failed: @escaping @Sendable (Error) -> Void,
               recovered: @escaping @Sendable (String) -> Void,
               health: @escaping @Sendable ([String: String]) -> Void) {
        startAdaptive(
            labeledLanes: labeledLanes.map { lane in (label: lane.label, idleMaxInterval: interval, run: { try await lane.run(); return true }) },
            interval: interval, failed: failed, recovered: recovered, health: health
        )
    }

    /// Runs each lane independently and backs off smoothly when a lane reports
    /// `didWork == false`, while waking immediately on `wakeAll()`.
    func startAdaptive(labeledLanes: [(label: String, idleMaxInterval: Duration, run: @Sendable () async throws -> Bool)],
                       interval: Duration = .seconds(3),
                       failed: @escaping @Sendable (Error) -> Void,
                       recovered: @escaping @Sendable (String) -> Void,
                       health: @escaping @Sendable ([String: String]) -> Void) {
        guard workers == nil else { return }
        var wakes: [KernelLaneWakeSignal] = []
        let tasks = labeledLanes.map { lane in
            let wake = KernelLaneWakeSignal()
            wakes.append(wake)
            return Task { [weak self] in
                var consecutiveFailures = 0
                var currentInterval = interval
                while !Task.isCancelled {
                    var didWork = false
                    do {
                        didWork = try await lane.run()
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
                            if let snapshot = await self?.noteFailed(lane.label, error: error) {
                                health(snapshot)
                            }
                        }
                    }
                    if didWork {
                        currentInterval = interval
                    } else if consecutiveFailures > 0 {
                        let next = currentInterval * 2
                        currentInterval = min(next, max(lane.idleMaxInterval, .seconds(30)))
                    } else {
                        let next = currentInterval * 2
                        currentInterval = min(next, lane.idleMaxInterval)
                    }
                    do { try await wake.sleep(for: currentInterval) } catch { return }
                }
            }
        }
        workers = (UUID(), tasks, wakes)
    }

    func wakeAll() {
        guard let group = workers else { return }
        for wake in group.wakes { wake.signal() }
    }

    private var failing: [String: String] = [:]

    // Preserve the reason per lane without passing raw URLs, paths or tokens
    // to diagnostics. Repeated retries of the same error do not redraw the UI.
    func noteFailed(_ label: String, error: Error) -> [String: String]? {
        let reason: String
        if let issue = error as? KernelError {
            switch issue {
            case .notReady: reason = "等待对象或依赖就绪"
            case .busy: reason = "同步账本正忙"
            case .inFlight: reason = "上一步操作尚未完成"
            case .conflict: reason = "本地与远端版本冲突"
            case .unverifiedReceipt: reason = "远端回执尚未确认"
            case .wrongScope: reason = "同步空间不匹配"
            default: reason = "同步内核 · \(issue)"
            }
        } else {
            let failure = error as NSError
            reason = failure.domain == NSURLErrorDomain
                ? "网络连接异常（\(failure.code)）" : "\(failure.domain)（\(failure.code)）"
        }
        guard failing.updateValue(reason, forKey: label) != reason else { return nil }
        return failing
    }

    func noteRecovered(_ label: String) -> [String: String]? {
        failing.removeValue(forKey: label) != nil ? failing : nil
    }

    func stop() async {
        guard let group = workers else { return }
        for task in group.tasks { task.cancel() }
        for task in group.tasks { await task.value }
        if workers?.id == group.id { workers = nil; failing.removeAll() }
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
    var nextRemoteObservationAt: TimeInterval = 0
    let remoteObservationInterval: TimeInterval
    var cachedServiceHealth: (value: NASServiceHealth, observedAt: TimeInterval)?
    var nextDiscoveryWitnessScan: TimeInterval = 0
    var nextDiscoveryPruneAt: TimeInterval = 0
    var nextBaselinePruneAt: TimeInterval = 0
    var discoveryWitnesses: [Int64: Int64] = [:]
    var discoveryScanCursor: Int64 = 0
    var nextKeptDirectoryCheck: TimeInterval = 0
    var keptDirectoryCursor = ""
    var nextCaptureReclaimAt: TimeInterval = 0
    var captureReclaimSkippedUntil: [String: TimeInterval] = [:]
    var discoveryRecoveryCursor: Int64 = 0
    var rebuildConflictCursor: Int64 = 0
    var rebuildConflictRetryAfter: [String: Date] = [:]
    var rebuildBaselineCursor = ""
    var baselineConnectionRetryAt = Date.distantPast
    var baselineConnectionDelay: TimeInterval = 0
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

    static func openOwnedLedger(catalog: MetadataStore, scopeID: String) async throws -> SyncKernelStore {
        guard let owner = try await catalog.kernelCatalogOwner(), owner.scopeID == scopeID,
              owner.domainID == BinDrivePaths.nasDomainIdentifier else { throw KernelCatalogError.wrongOwner }
        let directory = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel", isDirectory: true)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: scopeID, domainID: owner.domainID)
        guard await ledger.ledgerID == owner.ledgerID else { throw KernelCatalogError.wrongOwner }
        return ledger
    }

    /// The engine decision and the lease cannot straddle an epoch change.
    /// Losing the fence file must never silently reactivate a legacy writer.
    public static func activeWriter(catalog: MetadataStore) async throws -> SyncWriterPermit {
        let permit = try SyncWriterFence.production().acquireCurrent()
        if permit.state.mode == .legacy, try await catalog.kernelCatalogOwner() != nil {
            throw KernelCatalogError.wrongOwner
        }
        return permit
    }

    public static func open(catalog: MetadataStore, scopeID: String, role: NASKernelSessionRole, root: URL? = nil,
                            writer: SyncWriterPermit? = nil) async throws -> NASKernelSession {
        let permit = try writer ?? SyncWriterFence.production().acquire(.kernel)
        guard permit.state.mode == .kernel else { throw SyncWriterFenceError.wrongOwner }
        guard let pairing = try NASServicePairingStore.load(scopeID: scopeID) else { throw NASServiceError.unauthorized }
        let runtime: BinDriveTunnelRuntime?
        if pairing.profile.transport == "lan" { runtime = nil }
        else { runtime = try requireStartupRuntime(BinDriveTunnelRuntimeStore.load()) }
        let ledger = try await openOwnedLedger(catalog: catalog, scopeID: scopeID)
        let directory = ledger.databaseURL.deletingLastPathComponent()
        let hasSource = FileManager.default.fileExists(atPath: directory.appendingPathComponent("rebuild-source.json").path)
        guard hasSource == FileManager.default.fileExists(atPath: directory.appendingPathComponent("namespace.sqlite").path) else { throw KernelError.notReady }
        let namespace = hasSource ? try PreparedNamespaceStore(directory: directory, scope: scopeID, domain: BinDrivePaths.nasDomainIdentifier, client: pairing.profile.clientID) : nil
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
        let observationInterval: TimeInterval = role == .background ? (index != nil ? 180 : 30) : 0
        return try NASKernelSession(ledger: ledger, catalog: catalog, permit: permit,
            client: await NASServiceConnectionPool.shared.client(material: pairing, runtime: runtime, expectedScope: scopeID), profile: pairing.profile,
            captures: directory.appendingPathComponent("Captures", isDirectory: true), root: root, namespace: namespace, discoveryIndex: index,
            remoteObservationInterval: observationInterval)
    }

    /// The extension can receive callbacks while the main app is starting its
    /// tsnet helper. Absence of that short-lived runtime is a transport wait,
    /// not evidence that the durable catalog belongs to another writer.
    static func requireStartupRuntime(_ runtime: BinDriveTunnelRuntime?) throws -> BinDriveTunnelRuntime {
        guard let runtime else { throw NASServiceError.retry }
        return runtime
    }

    init(ledger: SyncKernelStore, catalog: MetadataStore, permit: SyncWriterPermit,
         client: any NASKernelTransport, profile: NASServicePairingProfile, captures: URL, root: URL? = nil,
         namespace: PreparedNamespaceStore? = nil, discoveryIndex: PreparedNamespaceIdentityIndex? = nil,
         historicalIdentityReview: RebuildHistoricalIdentityReview? = nil,
         remoteObservationInterval: TimeInterval = 0,
         mayRun: @escaping @Sendable () -> Bool = { !SyncPauseState.isPaused }) throws {
        guard permit.state.mode == .kernel else { throw KernelCatalogError.wrongOwner }
        self.ledger = ledger; self.catalog = catalog; self.permit = permit
        self.client = client; self.profile = profile; self.captures = captures; self.mayRun = mayRun; observationRoot = root
        self.namespace = namespace; self.discoveryIndex = discoveryIndex
        self.historicalIdentityReview = namespace?.historicalIdentityReview ?? historicalIdentityReview
        self.remoteObservationInterval = remoteObservationInterval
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

    // The single-pass recovery runner and production workers must process
    // exactly the same lanes. Ordinary domains never start migration workers.
    var activeLanes: [WorkLane] {
        if Self.provisionalReimportEnabled && hasRebuildImportPlan {
            return [.provisionalObservation, .provisionalBinding, .provisionalLocal, .provisionalRetirement]
        }
        if hasRebuildImportPlan {
            return [.projections, .remote, .discovery, .local, .baselines, .conflicts, .dispatch]
        }
        return [.projections, .remote, .discovery, .dispatch]
    }

    public func start(committed: @escaping @Sendable (RemoteDriveItem) -> Void,
                      failed: @escaping @Sendable (Error) -> Void,
                      recovered: @escaping @Sendable (String) -> Void = { _ in },
                      laneHealth: @escaping @Sendable ([String: String]) -> Void = { _ in }) async {
        let lanes: [(label: String, idleMaxInterval: Duration, run: @Sendable () async throws -> Bool)] = activeLanes.map { lane in
            let maxIdle: Duration = switch lane {
            case .remote, .discovery: .seconds(20)
            case .projections, .dispatch: .seconds(30)
            default: .seconds(30)
            }
            return (label: "\(lane)", idleMaxInterval: maxIdle, run: { [weak self] in
                guard let self else { throw KernelLaneStop.ownerReleased }
                return try await self.runLane(lane, committed: committed)
            })
        }
        await workerSupervisor.startAdaptive(labeledLanes: lanes, failed: failed, recovered: recovered, health: laneHealth)
    }
    public func wakeLanes() async {
        await workerSupervisor.wakeAll()
    }
    public func stop() async {
        await workerSupervisor.stop()
    }

    @discardableResult
    func runLane(_ lane: WorkLane, committed: @Sendable (RemoteDriveItem) -> Void) async throws -> Bool {
        try Task.checkCancellation(); guard mayRun() else { return false }
        switch lane {
        case .projections: return try await drainProjections(committed: committed)
        case .remote:
            if let root = observationRoot { return try await drainRemote(root: root, committed: committed) }
            return false
        case .discovery:
            if let root = observationRoot, discoveryIndex != nil { return try await drainDiscovery(root: root, committed: committed) }
            return false
        case .local:
            if let root = observationRoot { try await drainRebuildLocal(root: root) }
            return false
        case .baselines:
            if let root = observationRoot { try await drainReservedRebuildBaselines(root: root, committed: committed) }
            return false
        case .conflicts:
            if let root = observationRoot { try await drainRebuildConflictHandoffs(root: root, committed: committed) }
            return false
        case .provisionalObservation:
            if Self.provisionalReimportEnabled, let root = observationRoot { try await drainProvisionalObservations(root: root) }
            return false
        case .provisionalBinding:
            if Self.provisionalReimportEnabled, let root = observationRoot { try await drainProvisionalBindings(root: root) }
            return false
        case .provisionalLocal:
            if Self.provisionalReimportEnabled, let root = observationRoot { try await drainProvisionalLocal(root: root) }
            return false
        case .provisionalRetirement:
            if Self.provisionalReimportEnabled, let root = observationRoot { try await drainProvisionalRetirements(root: root) }
            return false
        case .dispatch: return try await drainDispatch(committed: committed)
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

    func cachedHealth(maxAge: TimeInterval) async throws -> NASServiceHealth {
        let now = ProcessInfo.processInfo.systemUptime
        if maxAge > 0, let cached = cachedServiceHealth, now - cached.observedAt < maxAge {
            return cached.value
        }
        do {
            let health = try await client.health(scopeID: profile.scope, clientID: profile.clientID, expectedServiceID: profile.serviceID)
            cachedServiceHealth = (health, now)
            return health
        } catch {
            cachedServiceHealth = nil
            throw error
        }
    }

    func invalidateHealthCache() {
        cachedServiceHealth = nil
    }

    func writableHealth(maxCacheAge: TimeInterval = 0) async throws {
        let health = try await cachedHealth(maxAge: maxCacheAge)
        let objectMode = try await usesObjectProtocol()
        let required = objectMode ? ["object-baselines", "conditional-object-mutations", "operation-status-v2", "object-versioned-content"] : ["create-file", "create-directory", "operation-status", "versioned-content"]
        guard health.writeEnabled, Set(required).isSubset(of: Set(health.capabilities)) else {
            cachedServiceHealth = nil
            throw NASServiceError.retry
        }
        try Task.checkCancellation()
        guard mayRun() else { throw CancellationError() }
    }

    func drain(committed: @Sendable (RemoteDriveItem) -> Void) async throws {
        var failure: Error?
        for lane in activeLanes {
            do { _ = try await runLane(lane, committed: committed) }
            catch { failure = error }
        }
        if let failure { throw failure }
    }

    @discardableResult
    func drainProjections(committed: @Sendable (RemoteDriveItem) -> Void) async throws -> Bool {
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
        return !pending.isEmpty
    }

    @discardableResult
    func drainDispatch(committed: @Sendable (RemoteDriveItem) -> Void) async throws -> Bool {
        try await recoverOwners()
        var failure: Error?
        var didWork = false
        let pendingChanges = try await ledger.pendingNativeChanges(dispatchAt: Date())
        try await writableHealth(maxCacheAge: pendingChanges.isEmpty ? 15 : 0)
        if !pendingChanges.isEmpty { didWork = true }
        for change in pendingChanges {
            do { committed(try await resumeNativeChange(change)) } catch { invalidateHealthCache(); failure = error }
        }
        // Alternate status recovery and new work so a missing reply cannot
        // indefinitely starve independent new operations.
        for _ in 0..<8 {
            try Task.checkCancellation()
            guard mayRun() else { return didWork }
            let recovery = try await ledger.claimUncertain(owner: processOwner)
            if let recovery {
                didWork = true
                do { try await execute(recovery, recovery: true, committed: committed) } catch { invalidateHealthCache(); failure = error }
            }
            let ready = try await ledger.claim(owner: processOwner)
            if let ready {
                didWork = true
                do { try await execute(ready, recovery: false, committed: committed) } catch { invalidateHealthCache(); failure = error }
            }
            if recovery == nil && ready == nil { break }
        }
        if failure == nil, mayRun() {
            await reclaimCommittedCapturesIfDue()
            await pruneSettledBaselinesIfDue()
        }
        if let failure { throw failure }
        return didWork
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
        // Expire previous unsafe-name skips after 6 hours so captures whose
        // operations later committed are fairly re-evaluated.
        captureReclaimSkippedUntil = captureReclaimSkippedUntil.filter { $0.value > nowUptime }
        do {
            let result = try await NASKernelNativeAdapter.reclaimCommittedCaptures(
                storage: captures,
                ledger: ledger,
                permit: permit,
                minimumAge: 7 * 86_400,
                limit: 256,
                scanLimit: 4_096,
                dryRun: false,
                skipNames: Set(captureReclaimSkippedUntil.keys)
            )
            let expiry = nowUptime + 21_600
            for name in result.unsafeNames where captureReclaimSkippedUntil.count < 16_384 {
                captureReclaimSkippedUntil[name] = expiry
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
    public var hasNativeResponse: Bool { hasContentResponse || metadataResponse != nil }
}
