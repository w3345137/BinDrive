import Foundation
import CryptoKit
import Darwin
import FileProvider
import BinDriveCore
import BinDriveSyncKernel
import os

private enum RebuildSourceWait: Error { case systemIdentityUnavailable }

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
    fileprivate let response: KernelNativeResponse
}
public struct NASKernelDownloadReady: Sendable {
    public let item: RemoteDriveItem
    fileprivate let state: KernelCatalogObject?
    fileprivate let projection: KernelCatalogProjection?
}
fileprivate struct NASKernelObservedRebuildClaim: Sendable {
    let item: RemoteDriveItem
    let context: RebuildCatalogContext
    let root: URL
    let rootIdentity, identity, generation: String
    let isFolder: Bool
}
public struct NASKernelReimportReady: Sendable {
    public let item: RemoteDriveItem?
    public let hasLocalBody: Bool
    fileprivate let existing: KernelCatalogObject?
    fileprivate let creation: NASKernelCallbackReady?
    fileprivate var observedClaim: NASKernelObservedRebuildClaim? = nil
    fileprivate var preparedExistingRoot: URL? = nil
    fileprivate var preparedExistingRequestID: String? = nil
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
    private struct Pending { let token: UUID; var waiters: [UUID: Completion] }
    private let lock = NSLock()
    private var pending: [Key: Pending] = [:]
    private let maximumPending: Int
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

    private func removeWaiter(key: Key, waiter: UUID) {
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
private actor BaselineRootMountVerification {
    struct Key: Equatable, Sendable {
        let owner: KernelCatalogOwner
        let serviceID, rootPath, identity, receiptDigest: String
        let volume: UUID
    }

    private var pending: (key: Key, token: UUID, task: Task<NASObjectRecord, Error>)?
    private var verified: (key: Key, record: NASObjectRecord, expires: TimeInterval)?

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
private actor RebuildOrphanDocumentIndex {
    struct Key: Hashable, Sendable {
        let rootPath, rootIdentity, parentID, parentPath, parentIdentity, epoch, planHash: String
        let includeExisting: Bool
    }
    struct Snapshot: Sendable {
        let paths: [UInt32: String]
        let ambiguous: Set<UInt32>
    }
    private struct Pending { let token: UUID; let task: Task<Snapshot, Error> }
    private var building: [Key: Pending] = [:]
    private var cached: [Key: (Snapshot, TimeInterval)] = [:]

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
    private var workers: (id: UUID, tasks: [Task<Void, Never>])?
    private static let log = Logger(subsystem: "com.workbuddy.bindrive", category: "KernelLane")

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

    private var failing: Set<String> = []

    /// The snapshot is returned only when the set changed, so callers publish
    /// health on a real transition instead of on every retry.
    private func noteFailed(_ label: String) -> Set<String>? {
        failing.insert(label).inserted ? failing : nil
    }

    private func noteRecovered(_ label: String) -> Set<String>? {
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
    private static let verifiedExistingReimportHandoffEnabled = false
    private static let reimportDomainQuery = OutstandingSystemRequestCoordinator<Data>(maximumPending: 1)
    private static let provisionalURLQuery = OutstandingSystemRequestCoordinator<URL>(maximumPending: 4)
    private static let orphanDocumentIndex = RebuildOrphanDocumentIndex()
    private static let parentIdentityResolver = NativeIdentityQueryCoordinator.sharedParent
    private static let orphanLog = Logger(subsystem: "com.workbuddy.bindrive", category: "OrphanResolution")
    private static let namespaceLog = Logger(subsystem: "com.workbuddy.bindrive", category: "NamespaceValidation")
    private let ledger: SyncKernelStore
    private let catalog: MetadataStore
    private let permit: SyncWriterPermit
    private let client: any NASKernelTransport
    private let profile: NASServicePairingProfile
    private let captures: URL
    private let processOwner: String
    private let workerSupervisor = KernelLaneSupervisor()
    private let mayRun: @Sendable () -> Bool
    private var projectionCursor: Int64 = 0
    private var incomingCursor: Int64 = 0
    private var observationCursor = ""
    private var nextDiscoveryWitnessScan: TimeInterval = 0
    private var discoveryWitnesses: [Int64: Int64] = [:]
    private var discoveryScanCursor: Int64 = 0
    private var nextKeptDirectoryCheck: TimeInterval = 0
    private var keptDirectoryCursor = ""
    private var nextCaptureReclaimAt: TimeInterval = 0
    private var captureReclaimSkippedNames = Set<String>()
    private var discoveryRecoveryCursor: Int64 = 0
    private var rebuildConflictCursor: Int64 = 0
    private var rebuildConflictRetryAfter: [String: Date] = [:]
    private var rebuildBaselineCursor = ""
    private var rebuildBaselineRetryAfter: [String: Date] = [:]
    private var rebuildBaselinePreparedCount = 0
    private var rebuildBaselineDeferredCount = 0
    private var provisionalObservationCursor = ""
    private var provisionalObservationRetryAfter: [String: Date] = [:]
    private var provisionalObservationDeferredCount = 0
    private var provisionalBindingCursor = ""
    private var provisionalBindingRetryAfter: [String: Date] = [:]
    private var provisionalBindingDeferredCount = 0
    private var provisionalRetirementRetryAfter: [String: Date] = [:]
    private var provisionalRetirementDeferredCount = 0
    private var provisionalLocalCursor = ""
    private var provisionalLocalRetryAfter: [String: Date] = [:]
    private var provisionalLocalDeferredCount = 0
    private let observationRoot: URL?
    private let namespace: PreparedNamespaceStore?
    private let discoveryIndex: PreparedNamespaceIdentityIndex?
    private let historicalIdentityReview: RebuildHistoricalIdentityReview?
    private static let baselineLog = Logger(subsystem: "com.workbuddy.bindrive", category: "RebuildBaselines")
    public nonisolated let hasRebuildImportPlan: Bool

    private struct RebuildReadSource: Decodable {
        let scope, domain, epoch, rootIdentity, sourceNamespaceSHA256, sourceReconciliationSHA256: String
    }
    /// Between the catalog swap and root reimport, old backing-store requests
    /// must get a retry, never an empty/new namespace or noSuchItem response.
    public static func requireCurrentRebuild(catalog: MetadataStore, scopeID: String?, backingStoreIdentity: Data?) async throws {
        guard let context = try await catalog.rebuildCatalogContext() else { return }
        let directory = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel")
        guard let sourceData = try? Data(contentsOf: directory.appendingPathComponent("rebuild-source.json")),
              let markerData = try? Data(contentsOf: directory.appendingPathComponent("reimport-epoch.json")),
              sourceData.count <= 65_536, markerData.count <= 16_384 else { throw KernelError.notReady }
        let source = try JSONDecoder().decode(RebuildReadSource.self, from: sourceData)
        let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: markerData)
        guard source.scope == scopeID, source.domain == BinDrivePaths.nasDomainIdentifier,
              source.epoch == context.epoch, source.sourceReconciliationSHA256 == context.sourceSHA256 else { throw KernelError.wrongScope }
        try marker.validate(epoch: source.epoch, scope: source.scope, domain: source.domain, rootIdentity: source.rootIdentity,
            namespaceSHA256: source.sourceNamespaceSHA256, reconciliationSHA256: source.sourceReconciliationSHA256, backingStoreIdentity: backingStoreIdentity)
    }

    /// Open the existing epoch-bound provisional view without a live NAS
    /// transport. This is used for Finder metadata queries, not admission or
    /// publication, and never upgrades an older production ledger.
    public static func openProvisionalJournal(catalog: MetadataStore, scopeID: String?, domainID: String,
                                              backingStoreIdentity: Data?) async throws -> RebuildProvisionalStore {
        guard let scopeID, let backingStoreIdentity, !backingStoreIdentity.isEmpty,
              domainID == BinDrivePaths.nasDomainIdentifier,
              let context = try await catalog.rebuildCatalogContext(),
              let owner = try await catalog.kernelCatalogOwner(), owner.scopeID == scopeID, owner.domainID == domainID else {
            throw KernelError.notReady
        }
        try await requireCurrentRebuild(catalog: catalog, scopeID: scopeID, backingStoreIdentity: backingStoreIdentity)
        let directory = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel", isDirectory: true)
        let data = try Data(contentsOf: directory.appendingPathComponent("reimport-epoch.json"))
        guard data.count <= 16_384 else { throw KernelError.invalidInput }
        let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: data)
        guard marker.epoch == context.epoch, marker.reconciliationSHA256 == context.sourceSHA256,
              marker.scope == scopeID, marker.domain == domainID else { throw KernelError.wrongScope }
        try marker.validate(epoch: context.epoch, scope: scopeID, domain: domainID, rootIdentity: marker.rootIdentity,
                            namespaceSHA256: marker.namespaceSHA256, reconciliationSHA256: context.sourceSHA256,
                            backingStoreIdentity: backingStoreIdentity)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: scopeID, domainID: domainID)
        guard await ledger.ledgerID == owner.ledgerID else { throw KernelError.wrongScope }
        let hash = SHA256.hash(data: backingStoreIdentity).map { String(format: "%02x", $0) }.joined()
        let journal = try await RebuildProvisionalStore(ledger: ledger, epoch: context.epoch, rootIdentity: marker.rootIdentity,
                                                        backingSHA256: hash, planSHA256: context.sourceSHA256)
        guard try await catalog.rebuildCatalogContext() == context, try await catalog.kernelCatalogOwner() == owner,
              try Data(contentsOf: directory.appendingPathComponent("reimport-epoch.json")) == data else { throw KernelError.conflict }
        try await requireCurrentRebuild(catalog: catalog, scopeID: scopeID, backingStoreIdentity: backingStoreIdentity)
        return journal
    }

    private func requireProvisionalContext(journal: RebuildProvisionalStore, root: URL,
                                            backingStoreIdentity: Data?) async throws {
        guard mayRun(), permit.state.mode == .kernel, let namespace, let plan = namespace.importPlan,
              let backingStoreIdentity, !backingStoreIdentity.isEmpty else { throw KernelError.notReady }
        try plan.requireCleanupSnapshot()
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        let hash = SHA256.hash(data: backingStoreIdentity).map { String(format: "%02x", $0) }.joined()
        guard await journal.matchesRebuild(scope: scope, domain: domain, ledgerID: ledgerID, epoch: namespace.epoch,
                                           rootIdentity: plan.rootIdentity, backingSHA256: hash, planSHA256: plan.sourceSHA256),
              try await catalog.kernelCatalogOwner() == KernelCatalogOwner(scopeID: scope, domainID: domain, ledgerID: ledgerID) else { throw KernelError.wrongScope }
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: scope, backingStoreIdentity: backingStoreIdentity)
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == plan.rootIdentity,
              mayRun() else { throw KernelError.notReady }
    }

    public func protectProvisional(contents: URL, requestID: String, journal: RebuildProvisionalStore,
                                   root: URL, backingStoreIdentity: Data?, lock: RebuildProvisionalRequestLock) async throws -> KernelNativePayload {
        try lock.verify(requestID: requestID)
        try await requireProvisionalContext(journal: journal, root: root, backingStoreIdentity: backingStoreIdentity)
        return try await NASKernelNativeAdapter.protectBudgetedProvisional(contents: contents, requestID: requestID, root: root,
            storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock,
            windowBytes: 8 * 1_024 * 1_024 * 1_024, freeSpaceFloor: 5 * 1_024 * 1_024 * 1_024)
    }

    public func reserveProvisional(requestID: String, parentID: String, name: String,
                                   body: RebuildProvisionalReservation.Body, payload: KernelNativePayload?, template: Data,
                                   journal: RebuildProvisionalStore, root: URL, backingStoreIdentity: Data?,
                                   lock: RebuildProvisionalRequestLock) async throws -> RebuildProvisionalReservation {
        try lock.verify(requestID: requestID)
        try await requireProvisionalContext(journal: journal, root: root, backingStoreIdentity: backingStoreIdentity)
        // Provisional parents can lack a stable path. Do not enable this lane
        // for cleanup migrations until that path is independently bound.
        if namespace?.importPlan?.hasCleanupHolds == true { throw KernelError.notReady }
        return try await NASKernelNativeAdapter.reserveBudgetedProvisional(requestID: requestID, parentID: parentID, name: name,
            body: body, payload: payload, template: template, storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock)
    }

    /// This records Apple's traversal completion, not that every item synced.
    public static func noteReimportFinished(catalog: MetadataStore, scopeID: String?, backingStoreIdentity: Data?) async throws {
        guard try await catalog.rebuildCatalogContext() != nil else { return }
        try await requireCurrentRebuild(catalog: catalog, scopeID: scopeID, backingStoreIdentity: backingStoreIdentity)
        guard let backingStoreIdentity else { throw KernelError.notReady }
        let permit = try SyncWriterFence.production().acquire(.kernel)
        defer { withExtendedLifetime(permit) {} }
        let markerURL = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel/reimport-epoch.json")
        let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: Data(contentsOf: markerURL))
        let finished = try marker.markingImportFinished(backingStoreIdentity: backingStoreIdentity)
        try JSONEncoder().encode(finished).write(to: markerURL, options: .atomic)
        let fd = try FileHandle(forReadingFrom: markerURL); defer { try? fd.close() }; try fd.synchronize()
        try SyncFileDurability.synchronizeDirectory(markerURL.deletingLastPathComponent())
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

    private enum WorkLane: CaseIterable, Sendable { case projections, remote, discovery, local, baselines, conflicts, provisionalObservation, provisionalBinding, provisionalLocal, provisionalRetirement, dispatch }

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

    private func runLane(_ lane: WorkLane, committed: @Sendable (RemoteDriveItem) -> Void) async throws {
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

    /// Process independent candidates fairly. A delayed system callback does
    /// not prove failure or acceptance, and must not block the other lanes.
    private func drainProvisionalObservations(root: URL) async throws {
        guard hasRebuildImportPlan else { return }
        let domain = await ledger.domainID
        let backing = try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        let journal = try await Self.openProvisionalJournal(catalog: catalog, scopeID: ledger.scopeID, domainID: domain, backingStoreIdentity: backing)
        let candidates = try await journal.reservationsNeedingObservation(afterID: provisionalObservationCursor, limit: 16)
        if candidates.isEmpty { provisionalObservationCursor = ""; return }
        let now = Date()
        provisionalObservationRetryAfter = provisionalObservationRetryAfter.filter { $0.value > now }
        var attempted = 0
        for candidate in candidates {
            try Task.checkCancellation()
            guard mayRun() else { return }
            provisionalObservationCursor = candidate.provisionalID
            guard provisionalObservationRetryAfter[candidate.requestID] == nil else { continue }
            do {
                try await observeProvisionalIdentity(requestID: candidate.requestID, journal: journal, root: root, backingStoreIdentity: backing)
            } catch is CancellationError { throw CancellationError() }
            catch {
                // A timeout has no cancellation handle; the bounded system
                // coordinator retains the real outstanding request.
                provisionalObservationRetryAfter[candidate.requestID] = Date().addingTimeInterval(60)
                provisionalObservationDeferredCount += 1
                if provisionalObservationDeferredCount <= 8 || provisionalObservationDeferredCount.isMultiple(of: 100) {
                    let failure = error as NSError
                    Self.baselineLog.notice("Deferred provisional identity count=\(self.provisionalObservationDeferredCount) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                }
            }
            attempted += 1
            if attempted == 4 { break }
        }
    }

    /// Only candidates classified by the frozen plan as potentially existing
    /// can enter the existing-object path. This lane records an ID translation,
    /// not a claim, upload, deletion or permission to publish a remote item.
    private func drainProvisionalBindings(root: URL) async throws {
        guard let namespace, let plan = namespace.importPlan else { return }
        let domain = await ledger.domainID
        let backing = try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        let journal = try await Self.openProvisionalJournal(catalog: catalog, scopeID: ledger.scopeID, domainID: domain, backingStoreIdentity: backing)
        let candidates = try await journal.observedReservationsNeedingBinding(afterID: provisionalBindingCursor, limit: 32)
        if candidates.isEmpty { provisionalBindingCursor = ""; return }
        let now = Date()
        provisionalBindingRetryAfter = provisionalBindingRetryAfter.filter { $0.value > now }
        for candidate in candidates {
            try Task.checkCancellation()
            guard mayRun() else { return }
            provisionalBindingCursor = candidate.provisionalID
            guard provisionalBindingRetryAfter[candidate.requestID] == nil,
                  let observation = try await journal.observation(requestID: candidate.requestID),
                  let entry = try await plan.entry(path: observation.path), entry.mayMatchExisting else { continue }
            do {
                _ = try await prepareProvisionalExistingBinding(requestID: candidate.requestID, journal: journal, root: root, backingStoreIdentity: backing)
            } catch is CancellationError { throw CancellationError() }
            catch {
                provisionalBindingRetryAfter[candidate.requestID] = Date().addingTimeInterval(60)
                provisionalBindingDeferredCount += 1
                if provisionalBindingDeferredCount <= 8 || provisionalBindingDeferredCount.isMultiple(of: 100) {
                    let failure = error as NSError
                    Self.baselineLog.notice("Deferred provisional binding count=\(self.provisionalBindingDeferredCount) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                }
            }
            // The current NAS observation hashes the body. Limit this lane to
            // one candidate per pass until a conditional metadata API exists.
            break
        }
    }

    private func drainProvisionalRetirements(root: URL) async throws {
        guard hasRebuildImportPlan else { return }
        let domain = await ledger.domainID
        let backing = try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        let journal = try await Self.openProvisionalJournal(catalog: catalog, scopeID: ledger.scopeID, domainID: domain, backingStoreIdentity: backing)
        let pending = try await journal.pendingCaptureRetirements(limit: 128)
        let candidates = try await journal.captureRetirementCandidates(limit: 128)
        let now = Date()
        provisionalRetirementRetryAfter = provisionalRetirementRetryAfter.filter { $0.value > now }
        func deferred(_ name: String, _ error: Error) {
            provisionalRetirementRetryAfter[name] = Date().addingTimeInterval(60)
            provisionalRetirementDeferredCount += 1
            if provisionalRetirementDeferredCount <= 8 || provisionalRetirementDeferredCount.isMultiple(of: 100) {
                let failure = error as NSError
                Self.baselineLog.notice("Deferred provisional retirement count=\(self.provisionalRetirementDeferredCount) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
            }
        }
        for item in pending where provisionalRetirementRetryAfter[item.captureName] == nil {
            try Task.checkCancellation()
            guard mayRun() else { return }
            do { _ = try await resumeProvisionalRetirement(captureName: item.captureName, journal: journal, root: root, backingStoreIdentity: backing) }
            catch is CancellationError { throw CancellationError() }
            catch { deferred(item.captureName, error) }
            return
        }
        for item in candidates where provisionalRetirementRetryAfter[item.captureName] == nil {
            try Task.checkCancellation()
            guard mayRun() else { return }
            do {
                _ = try await retireProvisionalCapture(providerID: item.providerID, contentVersion: item.contentVersion,
                    metadataVersion: item.metadataVersion, journal: journal, root: root, backingStoreIdentity: backing)
            } catch is CancellationError { throw CancellationError() }
            catch { deferred(item.captureName, error) }
            return
        }
    }

    /// Prepare local-only files or directories without sending. Existing and
    /// ambiguous objects are handled by their own reconciliation paths.
    private func drainProvisionalLocal(root: URL) async throws {
        guard let namespace, let plan = namespace.importPlan else { return }
        let domain = await ledger.domainID
        let backing = try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        let journal = try await Self.openProvisionalJournal(catalog: catalog, scopeID: ledger.scopeID, domainID: domain, backingStoreIdentity: backing)
        let candidates = try await journal.observedReservationsNeedingLocalCreation(afterID: provisionalLocalCursor, limit: 32)
        if candidates.isEmpty { provisionalLocalCursor = ""; return }
        let now = Date()
        provisionalLocalRetryAfter = provisionalLocalRetryAfter.filter { $0.value > now }
        for candidate in candidates {
            try Task.checkCancellation()
            guard mayRun() else { return }
            provisionalLocalCursor = candidate.provisionalID
            guard candidate.body != .dataless, provisionalLocalRetryAfter[candidate.requestID] == nil,
                  let observation = try await journal.observation(requestID: candidate.requestID),
                  let entry = try await plan.entry(path: observation.path), entry.mayCreateLocalOnly else { continue }
            do { _ = try await prepareProvisionalLocalCreation(requestID: candidate.requestID, journal: journal, root: root, backingStoreIdentity: backing) }
            catch is CancellationError { throw CancellationError() }
            catch {
                provisionalLocalRetryAfter[candidate.requestID] = Date().addingTimeInterval(60)
                provisionalLocalDeferredCount += 1
                if provisionalLocalDeferredCount <= 8 || provisionalLocalDeferredCount.isMultiple(of: 100) {
                    let failure = error as NSError
                    Self.baselineLog.notice("Deferred provisional local create count=\(self.provisionalLocalDeferredCount) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                }
            }
            return
        }
    }

    /// Prepare only remote baselines for existing objects whose native create
    /// callback has already reserved an identity. Network work need not keep
    /// the system callback open; the normal callback still owns the claim,
    /// body comparison, conflict handling and final native response.
    func drainReservedRebuildBaselines(root: URL,
        prepare: (@Sendable (RemoteDriveItem) async throws -> Void)? = nil,
        committed: @Sendable (RemoteDriveItem) -> Void = { _ in }) async throws {
        guard let namespace, let plan = namespace.importPlan else { return }
        let context = RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256)
        guard try await catalog.rebuildCatalogContext() == context else { throw KernelError.wrongScope }
        let candidates = try await catalog.reservedRebuildItemsNeedingBaseline(context: context, afterID: rebuildBaselineCursor, limit: 16)
        if candidates.isEmpty { rebuildBaselineCursor = ""; return }
        let now = Date()
        rebuildBaselineRetryAfter = rebuildBaselineRetryAfter.filter { $0.value > now }
        var processed = 0
        for item in candidates {
            try Task.checkCancellation()
            guard mayRun() else { return }
            rebuildBaselineCursor = item.id
            guard rebuildBaselineRetryAfter[item.id] == nil,
                  try await catalog.unclaimedRebuildItemIDs([item.id]).contains(item.id),
                  let entry = try await plan.entry(path: item.relativePath), entry.mayMatchExisting else { continue }
            do {
                let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
                if prepare == nil, try await catalog.deliveredRebuildNativeResponse(itemID: item.id, context: context, owner: owner) != nil {
                    let confirmed = try await confirmExistingReimport(itemID: item.id, root: root)
                    committed(confirmed)
                } else if let version = try await ledger.objectVersion(item.id),
                          let state = try await catalog.kernelObject(itemID: item.id),
                          state.remoteID == version.record.id, state.item.eTag == version.record.revision { continue }
                else if let prepare { try await prepare(item) }
                else { _ = try await prepareNamespaceObject(nativeID: item.id, root: root) }
                rebuildBaselinePreparedCount += 1
                if rebuildBaselinePreparedCount <= 8 || rebuildBaselinePreparedCount.isMultiple(of: 100) {
                    Self.baselineLog.notice("Prepared reserved remote baseline count=\(self.rebuildBaselinePreparedCount)")
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                // A stale NAS version, contention or transport failure never
                // becomes an automatic claim. Back off this item so other
                // genuine callbacks continue to receive service.
                rebuildBaselineRetryAfter[item.id] = Date().addingTimeInterval(60)
                rebuildBaselineDeferredCount += 1
                if rebuildBaselineDeferredCount <= 8 || rebuildBaselineDeferredCount.isMultiple(of: 100) {
                    let failure = error as NSError
                    Self.baselineLog.notice("Deferred reserved remote baseline count=\(self.rebuildBaselineDeferredCount) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                }
            }
            processed += 1
            if processed == 4 { break }
        }
    }

    private func recoverOwners() async throws {
        for owner in try await ledger.activeOwners() {
            if let evidence = try? KernelProcessOwner.verifyExit(of: owner) {
                try await ledger.recoverExitedOwner(evidence)
            }
        }
    }

    private func usesObjectProtocol() async throws -> Bool {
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

    private func writableHealth() async throws {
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

    private func drainProjections(committed: @Sendable (RemoteDriveItem) -> Void) async throws {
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

    private func drainDispatch(committed: @Sendable (RemoteDriveItem) -> Void) async throws {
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
        }
        if let failure { throw failure }
    }

    /// Periodically reclaims committed, receipt-verified on-disk captures older
    /// than 7 days in small bounded batches so `Captures/` cannot grow without
    /// bound while keeping recent uploads and all unbound captures intact.
    private func reclaimCommittedCapturesIfDue() async {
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

    public func keepHeldDirectory(operationID: String, root: URL, publishToFinder: Bool = false) async throws -> String {
        guard let request = try await ledger.boundObjectMutation(operationID: operationID),
              request.scope == profile.scope, request.client == profile.clientID,
              let item = try await catalog.item(id: request.native_id), item.isFolder, !item.isDeleted,
              let parent = item.parentID else { throw KernelError.conflict }
        let status = try await client.objectMutationStatus(request)
        guard status.confirmsNoDeleteApplied else { throw KernelError.conflict }
        let head = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: request.object_id)
        guard item.relativePath.utf8.elementsEqual(head.observation.path.utf8) else { throw KernelError.conflict }
        var restored: String?
        if try await ledger.shouldRestoreKeptDirectory(nativeID: item.id, baseToken: "") {
            let domain = await ledger.domainID
            let identity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
            try await requireBaselineRoot(root: root, identity: identity)
            let entry = try await NASNativeIdentityInventory.inspect(root: root, paths: [item.fileProviderRelativePath], domainID: domain)[0]
            if entry.status == "nativeIdentityObserved" {
                guard entry.nativeID == item.id, entry.local.kind == .directory,
                      entry.local.rootIdentity == identity else { throw KernelError.conflict }
                restored = entry.nativeID
            }
        }
        try await ledger.keepHeldDirectory(operationID: operationID, status: status, head: head, restoredNativeID: restored)
        if publishToFinder && restored == nil {
            _ = try await catalog.recordRemoteChangeIDs([item.id])
        }
        return parent
    }

    public func shouldRestoreKeptDirectory(nativeID: String, baseToken: String) async throws -> Bool {
        try await ledger.shouldRestoreKeptDirectory(nativeID: nativeID, baseToken: baseToken)
    }

    /// Receive an existing NAS commit; this entry point has no mutation transport call.
    public func receiveDirectoryDeletion(_ request: NASObjectMutation, root: URL) async throws -> String {
        guard request.scope == profile.scope, request.client == profile.clientID, request.action == "delete",
              let namespace, let rootEntry = try await namespace.entry(nativeID: request.native_id),
              let parentPath = rootEntry.parentPath, !rootEntry.path.isEmpty else { throw KernelError.conflict }
        try await requireCleanupClear(paths: [rootEntry.path])
        let status = try await client.objectMutationStatus(request)
        guard status.state == "committed", let receipt = status.receipt else { throw KernelError.notReady }
        try receipt.validate(for: request)
        guard try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: receipt.object.id) == receipt.object else {
            throw KernelError.conflict
        }
        if try await ledger.objectMutationReceipt(operationID: request.operation) == nil {
            let rows = try await catalog.deletionProjectionRows(nativeID: request.native_id)
            guard let top = rows.first, top.relativePath == rootEntry.path, let parentID = top.parentID,
                  let parent = try await catalog.item(id: parentID), parent.relativePath == parentPath else { throw KernelError.conflict }
            var prior: [NASObjectRecord] = []
            for row in rows {
                guard let entry = try await namespace.entry(nativeID: row.id), let record = entry.nasReference,
                      entry.matches(record.observation), row.relativePath == entry.path, row.eTag == entry.versionHint,
                      row.cTag == entry.versionHint, row.size == record.observation.size else { throw KernelError.conflict }
                prior.append(record)
            }
            let identity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID)
            try await requireBaselineRoot(root: root, identity: identity)
            let current = LocalInventory.inspect(root: root, relativePath: top.fileProviderRelativePath)
            guard current.status == "absent", current.rootIdentity == identity else { throw KernelError.conflict }
            try await ledger.receiveCommittedDirectoryDeletion(request: request, receipt: receipt, prior: prior,
                parentID: parentID, rootIdentity: identity)
        } else {
            guard try await ledger.objectMutationReceipt(operationID: request.operation) == receipt,
                  try await ledger.boundObjectMutation(operationID: request.operation) == request else { throw KernelError.conflict }
        }
        let item = try await projectPending(request.operation)
        guard item.isDeleted, let parentID = item.parentID else { throw KernelError.conflict }
        return parentID
    }

    private func projectPending(_ operationID: String) async throws -> RemoteDriveItem {
        if let incoming = try await ledger.discoveryPublication(operationID: operationID) {
            try await requireCleanupClear(paths: [incoming.receipt.object.observation.path])
            guard let publication = try await ledger.publication(operationID: operationID) else { throw KernelError.notReady }
            let previous = try await catalog.kernelObject(itemID: incoming.receipt.object.native_id)
            if previous == nil || previous!.sequence < publication.projection.sequence {
                guard let root = observationRoot else { throw KernelError.notReady }
                try await verifyDiscoveryProjection(incoming, root: root)
            }
            return try await NASKernelObjectAdapter.projectDiscovery(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit)
        }
        if let remote = try await ledger.remotePublication(operationID: operationID) {
            try await requireCleanupClear(paths: [remote.before.observation.path, remote.after.observation.path])
            guard let publication = try await ledger.publication(operationID: operationID) else { throw KernelError.notReady }
            let published = try await catalog.kernelObject(itemID: remote.after.native_id)
            if published == nil || published!.sequence < publication.projection.sequence {
                guard let root = observationRoot else { throw KernelError.notReady }
                _ = try await observeRemoteLocal(remote.before, destination: remote.after.observation.path, root: root, retained: remote.local)
            }
            return try await NASKernelObjectAdapter.projectRemote(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit)
        }
        if let operation = try await ledger.operation(operationID), operation.action == .deleteRemote,
           operation.generation.hasPrefix("remote:") {
            try await requireCleanupClear(operation: operation)
            guard let root = observationRoot, let context = try await ledger.publicationContext(operationID: operationID) else {
                throw KernelError.notReady
            }
            let domain = await ledger.domainID
            let verifiedRoot = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
            let path = RemoteDriveItem.presentationPath(relativePath: context.relativePath, isFolder: true)
            return try await NASKernelObjectAdapter.project(operationID: operationID, ledger: ledger, catalog: catalog,
                permit: permit, deletionNamespace: namespace, verifyDeletionAbsence: {
                    let current = LocalInventory.inspect(root: root, relativePath: path)
                    guard current.status == "absent", current.rootIdentity == verifiedRoot else { throw KernelError.conflict }
                })
        }
        if operationID.hasPrefix("rebuild-local-") || operationID.hasPrefix("rebuild-conflict-") { return try await projectObjectOperation(operationID) }
        if let operation = try await ledger.operation(operationID) { try await requireCleanupClear(operation: operation) }
        return try await NASKernelNativeAdapter.project(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit)
    }

    private func projectObjectOperation(_ operationID: String,
                                        directSourceProof: (@Sendable () async throws -> Void)? = nil) async throws -> RemoteDriveItem {
        if let operation = try await ledger.operation(operationID) { try await requireCleanupClear(operation: operation) }
        if operationID.hasPrefix("rebuild-conflict-") {
            guard let namespace, let plan = namespace.importPlan,
                  let operation = try await ledger.operation(operationID), operation.action == .uploadNew,
                  let context = try await ledger.publicationContext(operationID: operationID), let conflict = context.rebuildConflict,
                  conflict.epoch == namespace.epoch, conflict.planSHA256 == plan.sourceSHA256,
                  let entry = try await plan.entry(path: conflict.sourcePath), entry.mayMatchExisting else { throw KernelError.notReady }
            if let head = try await ledger.objectState(operation.objectID), !head.pendingProjection {
                guard head.currentOperation == operationID, head.remoteConfirmed,
                      let version = try await ledger.objectVersion(operation.objectID), version.operationID == operationID,
                      let current = try await catalog.kernelObject(itemID: operation.objectID), current.operationID == operationID,
                      current.item.eTag == version.record.revision else { throw KernelError.notReady }
                return current.item
            }
            if let directSourceProof { try await directSourceProof() }
            else { try await verifyRebuildConflictBeforeSend(operation) }
            let rebuildContext = RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256)
            return try await NASKernelObjectAdapter.project(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit,
                rebuildHidden: rebuildContext, beforeAcknowledge: { [self] item in
                    if let directSourceProof { try await directSourceProof() }
                    else { try await self.verifyRebuildConflictBeforeSend(operation) }
                    guard let policy = AvailabilityPolicy(rawValue: entry.policy) else { throw KernelError.invalidInput }
                    let sourceRule = try await plan.availabilityRule(path: conflict.sourcePath)
                    let rule = sourceRule.map { PreparedAvailabilityRule(remoteID: item.id, expectedPath: item.relativePath,
                        policy: policy, recursive: false, updatedAt: $0.updatedAt) }
                    let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
                    return try await catalog.restoreRebuildCreatedPolicy(item, policy: policy, rule: rule,
                        context: rebuildContext, owner: owner, permit: permit, resident: true)
                })
        }
        guard operationID.hasPrefix("rebuild-local-") else {
            return try await NASKernelObjectAdapter.project(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit)
        }
        guard let namespace, let plan = namespace.importPlan,
              let operation = try await ledger.operation(operationID),
              [.uploadNew, .createDirectory].contains(operation.action),
              let sourceNativeID = operation.sourceNativeID,
              let context = try await ledger.publicationContext(operationID: operationID),
              let entry = try await plan.entry(path: context.relativePath), entry.mayCreateLocalOnly,
              let root = observationRoot else { throw KernelError.notReady }
        guard let frozenLocal = entry.local else { throw KernelError.notReady }
        try requireNoHistoricalIdentityConflict(frozenLocal)
        guard try await ledger.hasObservedCreationCallback(operationID: operationID) else { throw KernelError.notReady }
        if let directSourceProof { try await directSourceProof() }
        if let head = try await ledger.objectState(operation.objectID), !head.pendingProjection {
            guard head.currentOperation == operationID, head.remoteConfirmed,
                  let version = try await ledger.objectVersion(operation.objectID), version.operationID == operationID,
                  let current = try await catalog.kernelObject(itemID: operation.objectID), current.operationID == operationID,
                  current.item.eTag == version.record.revision else { throw KernelError.notReady }
            // The original policy was restored before acknowledging this
            // projection. Do not overwrite a later user policy change.
            return current.item
        }
        if let directSourceProof { try await directSourceProof() }
        else { try await verifyRebuildSourceBeforeSend(operation) }
        let rebuildContext = RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256)
        return try await NASKernelObjectAdapter.project(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit, rebuildHidden: rebuildContext,
            beforeAcknowledge: { [self] item in
                let path = RemoteDriveItem.presentationPath(relativePath: context.relativePath, isFolder: operation.action == .createDirectory)
                let local = LocalInventory.inspect(root: root, relativePath: path)
                guard local.status == "present", local.rootIdentity == plan.rootIdentity, let identity = local.identity,
                      (operation.action == .createDirectory ? local.identity : local.generation) == operation.generation,
                      try await ledger.nativeIdentityOwner(rootIdentity: plan.rootIdentity, localIdentity: identity) == operation.objectID else { throw KernelError.conflict }
                if let directSourceProof { try await directSourceProof() }
                else {
                    let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: ledger.domainID)[0]
                    let checked = try await self.requireNewRebuildSource(observed, isFolder: operation.action == .createDirectory,
                        rootIdentity: plan.rootIdentity, localIdentity: identity, generation: operation.generation, namespace: namespace)
                    guard checked == sourceNativeID else { throw KernelError.conflict }
                }
                return try await self.restoreReimportPolicy(item, entry: entry, namespace: namespace, plan: plan)
            })
    }

    /// A legacy local observation may already have a durable NAS receipt but
    /// no Finder callback and no surviving source inode. Reuse that exact NAS
    /// object as a placeholder; do not synthesize a native acknowledgement.
    private func projectVanishedRebuildSource(_ operation: KernelOperation) async throws -> RemoteDriveItem {
        try await requireCleanupClear(operation: operation)
        guard operation.id.hasPrefix("rebuild-local-"), operation.action == .uploadNew,
              operation.sourceNativeID == nil, let root = observationRoot,
              let namespace, let plan = namespace.importPlan,
              let context = try await ledger.publicationContext(operationID: operation.id),
              let entry = try await plan.entry(path: context.relativePath), entry.action == "uploadLocalOnlyCandidate",
              let original = entry.local, original.presence == .materialized, original.kind == .file,
              original.rootIdentity == plan.rootIdentity, let identity = original.identity,
              original.generation == operation.generation,
              let receipt = try await ledger.objectMutationReceipt(operationID: operation.id),
              let request = try await ledger.boundObjectMutation(operationID: operation.id) else { throw KernelError.notReady }
        try requireNoHistoricalIdentityConflict(original)
        try receipt.validate(for: request)
        let record = receipt.object
        guard record.native_id == operation.objectID, record.observation.path == context.relativePath,
              record.observation.kind == "file", !record.deleted,
              record.observation.physical_id != nil,
              let parent = try await catalog.item(id: operation.parentID), parent.isFolder, !parent.isDeleted else { throw KernelError.conflict }
        let rebuildContext = RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256)
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        let verify: @Sendable () async throws -> Void = { [self] in
            try Task.checkCancellation(); guard mayRun(),
                  try await !ledger.hasObservedCreationCallback(operationID: operation.id),
                  try await ledger.nativeIdentityOwner(rootIdentity: plan.rootIdentity, localIdentity: identity) == operation.objectID,
                  let head = try await ledger.objectState(operation.objectID), head.currentOperation == operation.id, head.remoteConfirmed,
                  let version = try await ledger.objectVersion(operation.objectID), version.operationID == operation.id, version.record == record,
                  let currentParent = try await catalog.item(id: parent.id), currentParent == parent else { throw KernelError.conflict }
            let (local, rootID, _) = try await discoveryLocal(path: context.relativePath, parent: parent, root: root)
            guard local.status == "absent", rootID == plan.rootIdentity,
                  LocalInventory.confirmsMissingInode(root: root, expectedRootIdentity: plan.rootIdentity, localIdentity: identity),
                  try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: record.id) == record,
                  try await client.observeObject(scope: profile.scope, client: profile.clientID, path: context.relativePath) == record.observation else { throw KernelError.conflict }
            let (finalLocal, finalRoot, _) = try await discoveryLocal(path: context.relativePath, parent: parent, root: root)
            guard finalLocal.status == "absent", finalRoot == plan.rootIdentity,
                  LocalInventory.confirmsMissingInode(root: root, expectedRootIdentity: plan.rootIdentity, localIdentity: identity),
                  try await !ledger.hasObservedCreationCallback(operationID: operation.id), mayRun() else { throw KernelError.conflict }
            try Task.checkCancellation()
        }
        return try await NASKernelObjectAdapter.projectMissingRebuildSource(operationID: operation.id, record: record,
            ledger: ledger, catalog: catalog, permit: permit, context: rebuildContext, owner: owner, verify: verify,
            restore: { [self] item in try await restoreReimportPolicy(item, entry: entry, namespace: namespace, plan: plan, resident: false) })
    }

    private func verifyDiscoveryProjection(_ incoming: KernelDiscoveryPublication, root: URL) async throws {
        let evidence = incoming.intent.evidence, record = incoming.receipt.object
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID) == evidence.rootIdentity,
              let parent = try await catalog.item(id: evidence.parentID), parent.isFolder, !parent.isDeleted,
              [parent.isRoot ? "" : parent.relativePath, (evidence.path as NSString).lastPathComponent].filter({ !$0.isEmpty }).joined(separator: "/") == evidence.path else { throw KernelError.conflict }
        if parent.isRoot { guard evidence.parentLocalIdentity == evidence.rootIdentity else { throw KernelError.conflict } }
        else {
            let current = try await NASNativeIdentityInventory.inspect(root: root, paths: [parent.fileProviderRelativePath], domainID: ledger.domainID)[0]
            guard current.status == "nativeIdentityObserved", current.nativeID == parent.id,
                  current.local.rootIdentity == evidence.rootIdentity, current.local.identity == evidence.parentLocalIdentity,
                  current.local.kind == .directory else { throw KernelError.conflict }
        }
        let local = LocalInventory.inspect(root: root, relativePath: evidence.path)
        guard local.status == "absent", local.rootIdentity == evidence.rootIdentity,
              try await client.observeObject(scope: profile.scope, client: profile.clientID, path: evidence.path) == record.observation else { throw KernelError.conflict }
        // A local file can appear while NAS is being observed; repeat the
        // metadata-only check immediately before the catalog CAS.
        let final = LocalInventory.inspect(root: root, relativePath: evidence.path)
        guard final.status == "absent", final.rootIdentity == evidence.rootIdentity else { throw KernelError.conflict }
    }

    private func observeRemoteLocal(_ before: NASObjectRecord, destination: String, root: URL,
                                    retained: KernelRemoteLocalEvidence? = nil) async throws -> KernelRemoteLocalEvidence {
        let domain = await ledger.domainID, scope = await ledger.scopeID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        // Remote publication walks the imported parent chain. Restore this
        // session's root proof after a remount before admitting its receipt.
        try await requireBaselineRoot(root: root, identity: rootIdentity)
        guard let item = try await catalog.item(id: before.native_id), item.eTag == before.revision,
              item.relativePath == before.observation.path || item.relativePath == destination,
              let state = try await catalog.kernelObject(itemID: item.id), state.owner.ledgerID == (await ledger.ledgerID) else { throw KernelError.conflict }
        let expectedHead = try await ledger.objectState(item.id)?.currentOperation
        let folder = before.observation.kind == "directory"
        let oldPath = RemoteDriveItem.presentationPath(relativePath: before.observation.path, isFolder: folder)
        var paths = [item.fileProviderRelativePath]
        if oldPath != paths[0] { paths.append(oldPath) }
        var selected: NASNativeIdentityObservation?
        for path in paths {
            let value = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: domain)[0]
            if value.status == "absent" { continue }
            guard value.status == "nativeIdentityObserved", value.nativeID == before.native_id else { throw KernelError.notReady }
            selected = value; break
        }
        guard let first = selected, first.local.rootIdentity == rootIdentity,
              let presence = first.local.presence, let kind = first.local.kind,
              kind == (folder ? .directory : .file),
              let generation = folder ? first.local.identity : first.local.generation else { throw KernelError.notReady }
        var protected: String?
        if !folder, presence == .materialized {
            if let retained, retained.generation == generation, retained.rootIdentity == rootIdentity,
               let bodyID = retained.protectedPayloadID, let body = try await ledger.nativePayload(bodyID),
               before.observation.matchesBody(sha256: body.sha256, size: body.byteCount, md5: body.md5) {
                protected = bodyID
            } else {
                let storage = captures, path = first.path
                let body = try await LocalFileWork.run { try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: path, storage: storage, expectedRootIdentity: rootIdentity) }
                let payload = try await NASKernelNativeAdapter.retain(body, requestID: "remote-observation:" + before.native_id,
                    origin: .localObservation, storage: storage, ledger: ledger)
                guard body.sourceGeneration == generation, before.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5) else { throw KernelError.conflict }
                protected = payload.id
            }
        }
        let final = try await NASNativeIdentityInventory.inspect(root: root, paths: [first.path], domainID: domain)[0]
        guard final.status == "nativeIdentityObserved", final.nativeID == before.native_id, final.local.rootIdentity == rootIdentity,
              (folder ? final.local.identity : final.local.generation) == generation else { throw KernelError.conflict }
        return .init(domainID: domain, rootIdentity: rootIdentity, nativeID: before.native_id, path: before.observation.path,
            generation: generation, presence: presence, kind: kind, protectedPayloadID: protected, expectedCurrentOperationID: expectedHead)
    }

    /// Apply one already received directory timestamp refresh using the normal
    /// publication and writer fences. This entry point never dispatches deletes.
    public func applyDirectoryRefresh(sequence: Int64, root: URL) async throws -> RemoteDriveItem {
        guard sequence > 0, let event = try await ledger.pendingRemoteChanges(clientID: profile.clientID,
            afterSequence: sequence - 1, limit: 1).first, event.sequence == sequence,
            event.before.count == 1, event.after.count == 1 else { throw KernelError.notReady }
        try event.validate()
        let old = event.before[0], new = event.after[0]
        guard old.parent == new.parent, old.id == new.id, old.native_id == new.native_id,
              old.observation.isSameDirectoryIgnoringTimes(as: new.observation),
              !old.deleted, !new.deleted, !old.observation.path.isEmpty,
              try await catalog.unclaimedRebuildItemIDs([old.native_id]).isEmpty,
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: new.id) == new
        else { throw KernelError.conflict }
        try await requireCleanupClear(paths: [old.observation.path])
        let evidence = try await observeRemoteLocal(old, destination: new.observation.path, root: root)
        let operations = try await ledger.admitRemoteChange(event, local: [evidence])
        guard operations.count == 1 else { throw KernelError.notReady }
        return try await projectPending(operations[0])
    }

    private func fetchRemoteChanges() async throws {
        let cursor = try await ledger.remoteCursor(clientID: profile.clientID)
        let page: NASObjectChangePage
        do {
            page = try await client.objectChanges(scope: profile.scope, client: profile.clientID, after: cursor, limit: 16)
        } catch {
            let failure = error as NSError
            Self.baselineLog.error("remote fetch failed cursor=\(cursor) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
            throw error
        }
        do {
            try await ledger.receiveRemoteChanges(page, clientID: profile.clientID, limit: 16)
        } catch {
            // The page position is the only evidence that tells a stale cursor
            // apart from a rebuilt remote log; keep it without leaking payloads.
            let failure = error as NSError
            Self.baselineLog.error("remote ingress refused cursor=\(cursor) after=\(page.after) next=\(page.next) events=\(page.events.count) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
            throw error
        }
    }

    private func discoveryLocal(path: String, parent: RemoteDriveItem, root: URL) async throws -> (LocalInventoryResult, String, String) {
        let domain = await ledger.domainID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        let parentIdentity: String
        if parent.isRoot { parentIdentity = rootIdentity }
        else {
            let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [parent.fileProviderRelativePath], domainID: domain)[0]
            guard observed.status == "nativeIdentityObserved", observed.nativeID == parent.id,
                  observed.local.rootIdentity == rootIdentity, observed.local.kind == .directory,
                  let identity = observed.local.identity else { throw KernelError.notReady }
            parentIdentity = identity
        }
        let local = LocalInventory.inspect(root: root, relativePath: path)
        guard local.status == "absent", local.rootIdentity == rootIdentity else { throw KernelError.conflict }
        return (local, rootIdentity, parentIdentity)
    }

    private func resumeDiscoveryImport(_ intent: KernelDiscoveryImportIntent, root: URL,
                                       committed: @Sendable (RemoteDriveItem) -> Void) async throws {
        let e = intent.evidence, r = intent.request
        try await requireCleanupClear(paths: [e.path])
        guard let parent = try await catalog.item(id: e.parentID), parent.isFolder, !parent.isDeleted else { throw KernelError.notReady }
        let (_, rootIdentity, parentIdentity) = try await discoveryLocal(path: e.path, parent: parent, root: root)
        guard rootIdentity == e.rootIdentity, parentIdentity == e.parentLocalIdentity else { throw KernelError.conflict }
        let receipt = try await client.importBaseline(r)
        try receipt.validate(for: r)
        let current = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: e.path)
        let (local, finalRoot, finalParent) = try await discoveryLocal(path: e.path, parent: parent, root: root)
        guard finalRoot == rootIdentity, finalParent == parentIdentity else { throw KernelError.conflict }
        let operation = try await ledger.confirmDiscoveryImport(intent, receipt: receipt, local: local,
            parentLocalIdentity: finalParent, currentRemote: current)
        committed(try await projectPending(operation))
    }

    private func drainDiscovery(root: URL, committed: @Sendable (RemoteDriveItem) -> Void) async throws {
        var stage = "enter"
        do {
            stage = "guard"
            guard let namespace, let index = discoveryIndex else { return }
            try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
            stage = "health"
            let health = try await client.health(scopeID: profile.scope, clientID: profile.clientID, expectedServiceID: profile.serviceID)
            guard health.writeEnabled, Set(["directory-discovery", "remote-only-baseline-v1"]).isSubset(of: Set(health.capabilities)) else { throw NASServiceError.retry }
            stage = "receive"
            _ = try await NASDirectoryDiscoveryReceiver.receiveNext(scope: profile.scope, client: profile.clientID, limit: 32, ledger: ledger, transport: client)
            var failure: (stage: String, error: Error)?
            stage = "imports"
            var recovery = try await ledger.pendingDiscoveryImports(clientID: profile.clientID, afterSequence: discoveryRecoveryCursor, limit: 4)
            if recovery.isEmpty, discoveryRecoveryCursor > 0 {
                recovery = try await ledger.pendingDiscoveryImports(clientID: profile.clientID, limit: 4)
            }
            discoveryRecoveryCursor = recovery.last?.evidence.eventSequence ?? 0
            for intent in recovery {
                do { try await resumeDiscoveryImport(intent, root: root, committed: committed) }
                catch is CancellationError { throw CancellationError() }
                catch { failure = ("imports:\(intent.evidence.eventSequence)", error) }
            }
            stage = "changes"
            // An empty tail can still leave an older failed hint. Wrap in
            // this pass so the supervisor doesn't announce a false recovery.
            var events = try await ledger.pendingDiscoveryChanges(clientID: profile.clientID,
                afterSequence: discoveryScanCursor, limit: 8, wrapAround: true)
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextDiscoveryWitnessScan, let first = events.first,
               discoveryScanCursor == 0 || first.sequence <= discoveryScanCursor {
                if try await ledger.coalesceSettledFileHints(clientID: profile.clientID) > 0 {
                    events = try await ledger.pendingDiscoveryChanges(clientID: profile.clientID, afterSequence: discoveryScanCursor, limit: 8, wrapAround: true)
                }
                discoveryWitnesses = try await ledger.laterDiscoveryResolutions(clientID: profile.clientID)
                nextDiscoveryWitnessScan = now + 300
            }
            discoveryScanCursor = events.last?.sequence ?? 0
            for event in events {
                do {
                    try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
                    stage = "changes:\(event.kind):\(event.sequence)"
                    try await requireCleanupClear(paths: [[event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")])
                    if try await ledger.resolveReplacedGeneration(event, clientID: profile.clientID) { continue }
                    let hint = event.kind == "missing" ? event.before : event.after
                    if hint?.kind == "file", hint?.links == 1 {
                        let oldPath = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
                        if let candidate = try await ledger.movedFileHead(from: oldPath, clientID: profile.clientID),
                           let absence = try await discoveryAppearanceAbsence(oldPath),
                           try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: candidate.id) == candidate,
                           try await ledger.resolveHistoricalFileMove(event, head: candidate, absence: absence) { continue }
                    }
                    if event.kind == "missing" {
                        if let witness = discoveryWitnesses.removeValue(forKey: event.sequence) {
                            let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
                            if let version = try await ledger.liveObjectVersion(path: path), version.record.client == profile.clientID,
                               let item = try await catalog.item(id: version.record.native_id), item.relativePath == path,
                               item.eTag == version.record.revision, try await catalog.unclaimedRebuildItemIDs([item.id]).isEmpty,
                               try await ledger.resolveSupersededDiscovery(event, through: witness, head: version.record) { continue }
                        }
                        do { try await ledger.resolveDiscoveryCommittedDeletion(event, clientID: profile.clientID) }
                        catch KernelError.notReady {
                            try await ledger.resolveDiscoveryCommittedMove(event, clientID: profile.clientID)
                        }
                        continue
                    }
                    guard event.kind == "appeared" || event.kind == "changed" else { continue }
                    guard try await ledger.discoveryImport(clientID: profile.clientID, sequence: event.sequence) == nil,
                          let entry = event.after, ["file", "directory"].contains(entry.kind) else { continue }
                    let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
                    if try await catalog.item(relativePath: path) != nil {
                        // An appearance may arrive after an existing object's
                        // baseline was imported, then its metadata changes again.
                        // Use the same authenticated refresh/receipt path as a
                        // changed hint instead of waiting for the old version to
                        // become current again.
                        try await reconcileDiscoveredChange(event)
                        continue
                    }
                    // A background rebuild create can already be committed on the
                    // NAS while its native callback has not yet allowed projection.
                    // Never reimport that same object as a remote-only creation.
                    if try await ledger.liveObjectVersion(path: path) != nil {
                        if event.kind == "changed" { throw KernelError.notReady }
                        continue
                    }
                    let hasDeletion = try await ledger.hasDiscoveryTombstone(path: path, clientID: profile.clientID)
                    let hasMove = event.kind == "appeared" ? try await ledger.hasDiscoveryCommittedMove(from: path, clientID: profile.clientID) : false
                    if hasDeletion || hasMove, let absence = try await discoveryAppearanceAbsence(path) {
                        if hasDeletion {
                            do {
                                try await ledger.resolveDiscoveryCommittedDeletion(event, clientID: profile.clientID, authoritativeAbsence: absence)
                                continue
                            } catch KernelError.notReady { }
                        }
                        if hasMove {
                            try await ledger.resolveDiscoveryCommittedMove(event, clientID: profile.clientID, authoritativeAbsence: absence)
                            continue
                        }
                    }
                    // A change to an absent path can be covered by an exact later deletion.
                    // Only an appearance may start a remote-only baseline import.
                    guard event.kind == "appeared" else { throw KernelError.notReady }
                    let parentID: String
                    if event.directory.isEmpty { guard let id = try await catalog.rootID() else { throw KernelError.notReady }; parentID = id }
                    else { guard let row = try await catalog.item(relativePath: event.directory), row.isFolder, !row.isDeleted else { throw KernelError.notReady }; parentID = row.id }
                    try await ensureDirectoryBaseline(nativeID: parentID, root: root)
                    guard let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted,
                          let remoteParent = try await ledger.objectVersion(parentID) else { throw KernelError.notReady }
                    let (_, rootIdentity, parentIdentity) = try await discoveryLocal(path: path, parent: parent, root: root)
                    let remote = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: path)
                    try await namespace.requireUnownedRemoteCandidate(remote, index: index)
                    let (local, finalRoot, finalParent) = try await discoveryLocal(path: path, parent: parent, root: root)
                    guard finalRoot == rootIdentity, finalParent == parentIdentity,
                          try await catalog.item(relativePath: path) == nil else { throw KernelError.conflict }
                    let evidence = KernelDiscoveryImportEvidence(domainID: await ledger.domainID, rootIdentity: rootIdentity,
                        parentID: parentID, parentLocalIdentity: parentIdentity, namespaceSHA256: namespace.sourceSHA256,
                        namespaceEpoch: namespace.epoch, path: path, eventSequence: event.sequence)
                    let key = Data((profile.scope + "\0" + profile.clientID + "\0" + String(event.sequence)).utf8)
                    let identifier = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
                    let request = NASBaselineImport(scope: profile.scope, client: profile.clientID, decision: "discovery-" + identifier,
                        nativeID: "nas-discovered-" + identifier, parent: remoteParent.record.id,
                        localGeneration: "absence:" + (try evidence.digest()), localPresence: "absent", localSHA256: "",
                        evidenceDigest: try evidence.digest(), expected: remote)
                    let intent = KernelDiscoveryImportIntent(evidence: evidence, request: request)
                    try await ledger.prepareDiscoveryImport(intent, local: local, index: index)
                    try await resumeDiscoveryImport(intent, root: root, committed: committed)
                } catch is CancellationError { throw CancellationError() }
                catch { failure = (stage, error) }
            }
            if let failure {
                stage = failure.stage
                throw failure.error
            }
        } catch {
            let failure = error as NSError
            Self.baselineLog.error("discovery stage=\(stage, privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code) cancelled=\(Task.isCancelled)")
            throw error
        }
    }

    private func discoveryAppearanceAbsence(_ path: String) async throws -> NASMissingDescendantProof? {
        var ancestorPath = (path as NSString).deletingLastPathComponent
        while true {
            let ancestor: RemoteDriveItem?
            if ancestorPath.isEmpty, let root = try await catalog.rootID() {
                ancestor = try await catalog.item(id: root)
            } else {
                ancestor = try await catalog.item(relativePath: ancestorPath)
            }
            if let ancestor, ancestor.isFolder, !ancestor.isDeleted,
               let version = try await ledger.objectVersion(ancestor.id), !version.record.deleted,
               version.record.observation.path == ancestorPath,
               ancestor.eTag == version.record.revision {
                return try await NASKernelRecoveryAncestor.read(targetPath: path, ancestor: version.record.observation,
                    scope: profile.scope, clientID: profile.clientID, transport: client)
            }
            guard !ancestorPath.isEmpty else { return nil }
            ancestorPath = (ancestorPath as NSString).deletingLastPathComponent
        }
    }

    /// A hint only selects a known object for a fresh authenticated read.
    /// Replaced inodes, unknown identities, or an incomplete receipt remain
    /// pending instead of being turned into a move, create, or deletion.
    func reconcileDiscoveredChange(_ event: NASDirectoryDiscoveryEvent) async throws {
        guard ["appeared", "changed"].contains(event.kind), let after = event.after,
              let before = event.before ?? (event.kind == "appeared" ? after : nil) else { throw KernelError.conflict }
        let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
        try await requireCleanupClear(paths: [path])
        guard let item = try await catalog.item(relativePath: path), !item.isDeleted,
              try await catalog.unclaimedRebuildItemIDs([item.id]).isEmpty,
              let version = try await ledger.objectVersion(item.id), !version.record.deleted,
              version.record.observation.path == path, let parentID = version.parentID,
              let parent = try await ledger.objectVersion(parentID) else { throw KernelError.notReady }
        let old = version.record.observation
        if let witness = discoveryWitnesses.removeValue(forKey: event.sequence),
           version.record.client == profile.clientID, item.eTag == version.record.revision,
           try await ledger.resolveSupersededDiscovery(event, through: witness, head: version.record) { return }
        let replacement = before.kind != after.kind || before.device != after.device || before.inode != after.inode
        guard !replacement || (old.kind == "file" && item.eTag == version.record.revision),
              old.kind == after.kind, old.device == after.device, old.inode == after.inode,
              let physical = old.physical_id else { throw KernelError.conflict }
        let state = try await ledger.objectState(item.id)
        guard state == nil || (state!.remoteConfirmed && !state!.pendingProjection) else { throw KernelError.inFlight }
        let fresh = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: path)
        guard fresh.path == path, fresh.kind == old.kind, fresh.device == old.device,
              fresh.inode == old.inode, fresh.physical_id == physical else { throw KernelError.conflict }
        if replacement || (fresh != old && fresh.receiptFormat(of: old) == old) {
            // An older discovery hint may already be represented by an issued
            // head. Verify its live body and the exact head before consuming
            // the hint; a mismatch must never generate a refresh or a rebind.
            guard fresh.receiptFormat(of: old) == old else { throw KernelError.conflict }
            let head = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id)
            guard head == version.record else { throw KernelError.conflict }
            try await ledger.resolveDiscoveryAlreadyCurrent(event, clientID: profile.clientID, nativeID: item.id,
                                                             current: old, confirmedHead: head)
            return
        }
        if fresh == old {
            try await ledger.resolveDiscoveryAlreadyCurrent(event, clientID: profile.clientID, nativeID: item.id, current: fresh)
            return
        }
        if fresh.isSameDirectoryIgnoringTimes(as: old) {
            let head = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id)
            guard head == version.record else { throw KernelError.conflict }
            try await ledger.resolveDiscoveryAlreadyCurrent(event, clientID: profile.clientID, nativeID: item.id,
                                                             current: fresh, confirmedHead: head)
            return
        }
        try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
        let draft = NASObjectRefresh(scope: profile.scope, client: profile.clientID, operation: "scheduled-observation",
            objectID: version.record.id, expectedRevision: version.record.revision, parent: parent.record.id, expected: fresh)
        let request = NASObjectRefresh(scope: draft.scope, client: draft.client, operation: "observe-" + (try draft.requestDigest()),
            objectID: draft.object_id, expectedRevision: draft.expected_revision, parent: draft.parent, expected: fresh)
        let receipt = try await client.refreshObject(request)
        try await fetchRemoteChanges()
        try await ledger.resolveDiscoveryChange(event, clientID: profile.clientID, receipt: receipt)
    }

    private func reconcileRestoredDirectory(root: URL) async throws {
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= nextKeptDirectoryCheck else { return }
        nextKeptDirectoryCheck = now + 30
        guard let pending = try await ledger.nextKeptDirectoryAwaitingFinder(after: keptDirectoryCursor) else { return }
        keptDirectoryCursor = pending.id
        guard let item = try await catalog.item(id: pending.nativeID), item.isFolder, !item.isDeleted,
              LocalInventory.inspect(root: root, relativePath: item.fileProviderRelativePath).status == "present" else { return }
        _ = try await keepHeldDirectory(operationID: pending.id, root: root)
    }

    private func drainRemote(root: URL, committed: @Sendable (RemoteDriveItem) -> Void) async throws {
        try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
        try await fetchRemoteChanges()
        var failure: Error?
        // Metadata manifests are a cheap change hint. Full observation/hash is
        // requested only for changed metadata, identity enrichment, or a move
        // candidate. A dev/inode match only chooses a candidate; the NAS refresh
        // still requires its durable physical identity before accepting a move.
        let candidates = try await ledger.remoteObservationCandidates(clientID: profile.clientID, afterID: observationCursor, limit: 4)
        observationCursor = candidates.last?.record.native_id ?? ""
        let unclaimed = try await catalog.unclaimedRebuildItemIDs(candidates.map { $0.record.native_id })
        let heldObservations = try await ledger.objectsUnderHeldDeletion(candidates.map { $0.record.native_id })
        var manifests: [String: NASDirectoryManifest] = [:]
        for version in candidates {
            if heldObservations.contains(version.record.native_id) || unclaimed.contains(version.record.native_id) { continue }
            do {
                try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
                try await requireCleanupClear(paths: [version.record.observation.path])
                let state = try await ledger.objectState(version.record.native_id)
                guard state == nil || (state!.remoteConfirmed && !state!.pendingProjection), let parentID = version.parentID,
                      let parent = try await ledger.objectVersion(parentID) else { continue }
                let old = version.record.observation, parentPath = parent.record.observation.path
                let manifest: NASDirectoryManifest
                if let cached = manifests[parentPath] { manifest = cached }
                else { manifest = try await NASDirectoryManifest.read(scope: profile.scope, client: profile.clientID, path: parentPath, transport: client); manifests[parentPath] = manifest }
                let exact = manifest.entries.first { $0.name == (old.path as NSString).lastPathComponent }
                let matches = manifest.entries.filter { $0.kind == old.kind && $0.device == old.device && $0.inode == old.inode }
                guard let entry = exact ?? (matches.count == 1 ? matches[0] : nil) else { continue }
                let candidatePath = [parentPath, entry.name].filter { !$0.isEmpty }.joined(separator: "/")
                try await requireCleanupClear(paths: [candidatePath])
                if old.physical_id != nil, candidatePath == old.path, entry.device == old.device, entry.inode == old.inode,
                   entry.kind == old.kind, old.kind == "directory" || (entry.size == old.size && entry.mtime_ns == old.mtime_ns && entry.ctime_ns == old.ctime_ns) { continue }
                let fresh = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: candidatePath)
                guard fresh != old, fresh.physical_id != nil else { continue }
                let draft = NASObjectRefresh(scope: profile.scope, client: profile.clientID, operation: "scheduled-observation", objectID: version.record.id,
                    expectedRevision: version.record.revision, parent: parent.record.id, expected: fresh)
                let request = NASObjectRefresh(scope: profile.scope, client: profile.clientID, operation: "observe-" + (try draft.requestDigest()),
                    objectID: draft.object_id, expectedRevision: draft.expected_revision, parent: draft.parent, expected: fresh)
                _ = try await client.refreshObject(request)
            } catch { failure = error }
        }
        // Includes a successfully committed refresh whose response was lost.
        try await fetchRemoteChanges()
        let events = try await ledger.pendingRemoteChanges(clientID: profile.clientID, afterSequence: incomingCursor, limit: 8)
        incomingCursor = events.last?.sequence ?? 0
        let timestamps = events.filter(\.updatesOnlyDirectoryTimes)
        let heldTimestamps = try await ledger.objectsUnderHeldDeletion(timestamps.map { $0.before[0].native_id })
        for event in events {
            if event.updatesOnlyDirectoryTimes && heldTimestamps.contains(event.before[0].native_id) { continue }
            if !(try await catalog.unclaimedRebuildItemIDs(event.before.map(\.native_id))).isEmpty { continue }
            do {
                try await requireCleanupClear(paths: event.before.map(\.observation.path) + event.after.map(\.observation.path))
                if event.after.count == 1, let after = event.after.first,
                   let item = try await catalog.item(id: after.native_id),
                   !item.isDeleted, item.eTag == after.revision, item.relativePath == after.observation.path,
                   let state = try await catalog.kernelObject(itemID: item.id),
                   state.owner.ledgerID == (await ledger.ledgerID),
                   try await ledger.resolveRemoteCoveredByBaseline(event) { continue }
                var local: [KernelRemoteLocalEvidence] = []
                for (old, new) in zip(event.before, event.after) {
                    try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
                    local.append(try await observeRemoteLocal(old, destination: new.observation.path, root: root))
                }
                let operations = try await ledger.admitRemoteChange(event, local: local)
                for operation in operations { committed(try await projectPending(operation)) }
            } catch { failure = error }
        }
        try await reconcileRestoredDirectory(root: root)
        if let failure { throw failure }
    }

    private func execute(_ lease: KernelLease, recovery: Bool,
                         committed: @Sendable (RemoteDriveItem) -> Void,
                         directSourceProof: (@Sendable () async throws -> Void)? = nil) async throws {
        let operation = lease.operation
        let activityID = await beginMutationActivity(operation)
        do {
            if lease.operation.action.mutatesRemote { try await requireCleanupClear(operation: lease.operation) }
            if lease.operation.action.mutatesRemote, let plan = namespace?.importPlan, plan.hasCleanupHolds {
                guard let parent = try await catalog.item(id: lease.operation.parentID), parent.isFolder, !parent.isDeleted else { throw KernelError.notReady }
                let path = [parent.isRoot ? "" : parent.relativePath, lease.operation.name].filter { !$0.isEmpty }.joined(separator: "/")
                guard try await !plan.isCleanupHeld(path: path) else { throw KernelError.notReady }
            }
            if try await ledger.boundObjectMutation(operationID: lease.operation.id) != nil {
                let mayRun = self.mayRun
                let operation = lease.operation
                let check: @Sendable () async throws -> Void = { [self] in
                    try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
                    try await self.requireCleanupClear(operation: operation)
                    if operation.id.hasPrefix("rebuild-conflict-") {
                        if let directSourceProof { try await directSourceProof() }
                        else { try await self.verifyRebuildConflictBeforeSend(operation) }
                    }
                    if operation.id.hasPrefix("rebuild-local-") {
                        if let directSourceProof { try await directSourceProof() }
                        else { try await self.verifyRebuildSourceBeforeSend(operation) }
                    }
                    if operation.action == .deleteRemote,
                       let change = try await self.ledger.nativeDeletionChange(operationID: operation.id) {
                        guard change.original.record.native_id == operation.objectID,
                              let root = self.observationRoot,
                              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: self.ledger.domainID) == change.rootIdentity else {
                            throw KernelError.notReady
                        }
                        NSLog("BinDrive deletion replay root verified")
                        let kind: ObjectKind = change.original.record.observation.kind == "directory" ? .directory : .file
                        // Re-establish the same native Trash proof at every send/replay.
                        // Never persist a boolean exemption: Finder may restore or replace
                        // the item while this durable operation is waiting.
                        let trashPath = ".Trash/" + (change.original.record.observation.path as NSString).lastPathComponent
                        let trash = try await NASNativeIdentityInventory.inspect(root: root, paths: [trashPath], domainID: self.ledger.domainID)[0]
                        let trashIdentity: String? = trash.status == "nativeIdentityObserved"
                            && trash.nativeID == operation.objectID
                            && trash.local.rootIdentity == change.rootIdentity
                            && trash.local.kind == kind ? trash.local.identity : nil
                        try await self.verifyDeletionSources(root: root, expectedRootIdentity: change.rootIdentity,
                            originalPath: RemoteDriveItem.presentationPath(relativePath: change.original.record.observation.path, isFolder: kind == .directory), kind: kind,
                            nativeID: operation.objectID,
                            verifiedTrashIdentity: trashIdentity)
                        NSLog("BinDrive deletion replay source verified trash=%d", trashIdentity != nil)
                    }
                }
                let body: URL?
                if let capture = lease.operation.captureID {
                    guard !capture.contains("/"), capture != ".", capture != ".." else { throw KernelError.invalidInput }
                    body = captures.appendingPathComponent(capture)
                } else { body = nil }
                let progress: (@Sendable (Int64) -> Void)?
                if let activityID, body != nil {
                    progress = { [catalog] bytes in
                        Task { try? await catalog.updateTransfer(id: activityID, transferredBytes: bytes) }
                    }
                } else { progress = nil }
                if recovery {
                    try await NASObjectExecution.recover(lease, store: ledger, transport: client, protectedBody: body,
                        progress: progress, checkWriterFence: check)
                } else {
                    try await NASObjectExecution.run(lease, store: ledger, protectedBody: body, transport: client,
                        progress: progress, checkWriterFence: check)
                }
                await completeMutationActivity(operation, id: activityID)
                var canPublish = true
                if lease.operation.id.hasPrefix("rebuild-local-") { canPublish = try await ledger.hasObservedCreationCallback(operationID: lease.operation.id) }
                if canPublish {
                    committed(try await projectObjectOperation(lease.operation.id, directSourceProof: directSourceProof))
                }
                return
            }
            if namespace?.isFreshRemoteNamespace == true {
                if !recovery { try await ledger.holdConflict(lease, reason: "missing-object-mutation") }
                throw KernelError.notReady
            }
            if recovery {
                switch lease.operation.action {
                case .uploadNew: try await NASFileExecution.recover(lease, store: ledger, transport: client)
                case .createDirectory: try await NASDirectoryExecution.recover(lease, store: ledger, transport: client)
                default: throw KernelError.notReady
                }
            } else {
                guard let parent = try await catalog.item(id: lease.operation.parentID), parent.isFolder, !parent.isDeleted else { throw KernelCatalogError.parentChanged }
                guard let context = try await ledger.publicationContext(operationID: lease.operation.id),
                      [parent.isRoot ? "" : parent.relativePath, lease.operation.name].filter({ !$0.isEmpty }).joined(separator: "/") == context.relativePath else {
                    try await ledger.holdConflict(lease, reason: "parent publication context changed")
                    throw KernelCatalogError.parentChanged
                }
                let remoteParent: String
                if parent.isRoot { remoteParent = "nas-root" }
                else {
                    guard let projection = try await catalog.kernelCatalogProjection(itemID: parent.id), projection.isFolder,
                          projection.owner.ledgerID == (await ledger.ledgerID) else { throw KernelCatalogError.parentChanged }
                    try projection.validate(item: parent)
                    remoteParent = projection.remoteID
                }
                let mayRun = self.mayRun
                let check: @Sendable () async throws -> Void = {
                    try Task.checkCancellation()
                    guard mayRun() else { throw CancellationError() }
                }
                switch lease.operation.action {
                case .uploadNew:
                    guard let capture = lease.operation.captureID, !capture.contains("/"), capture != ".", capture != ".." else { throw KernelError.invalidInput }
                    try await NASFileExecution.run(lease, store: ledger, clientID: profile.clientID, remoteParentID: remoteParent,
                        captureID: capture, protectedBody: captures.appendingPathComponent(capture), transport: client, checkWriterFence: check)
                case .createDirectory:
                    try await NASDirectoryExecution.run(lease, store: ledger, clientID: profile.clientID, remoteParentID: remoteParent,
                        transport: client, checkWriterFence: check)
                default: throw KernelError.notReady
                }
            }
            await completeMutationActivity(operation, id: activityID)
            committed(try await NASKernelNativeAdapter.project(operationID: lease.operation.id, ledger: ledger, catalog: catalog, permit: permit))
        } catch {
            try? await ledger.requestFailed(lease)
            try? await ledger.deferRetry(operationID: lease.operation.id, waitingForSourceIdentity: error is RebuildSourceWait)
            if let activityID {
                let message = mutationActivityError(error)
                if operation.action == .uploadNew || operation.action == .uploadChange {
                    try? await catalog.failTransfer(id: activityID, error: message)
                } else {
                    try? await catalog.failNamespaceActivity(id: activityID, error: message)
                }
            }
            throw error
        }
    }

    private func beginMutationActivity(_ operation: KernelOperation) async -> String? {
        switch operation.action {
        case .uploadNew, .uploadChange:
            guard let context = try? await ledger.publicationContext(operationID: operation.id) else { return nil }
            return try? await catalog.startTransfer(direction: .upload, relativePath: context.relativePath,
                totalBytes: context.byteCount, operationID: operation.id)
        case .deleteRemote, .moveRemote:
            guard let context = try? await ledger.publicationContext(operationID: operation.id) else { return nil }
            let change = try? await ledger.nativeChange(operationID: operation.id)
            let kind: NamespaceActivityKind
            if operation.action == .deleteRemote { kind = .delete }
            else if let change, change.original.parentID != operation.parentID { kind = .move }
            else { kind = .rename }
            return try? await catalog.startNamespaceActivity(kind: kind, relativePath: context.relativePath,
                previousPath: kind == .delete ? nil : change?.original.record.observation.path, operationID: operation.id)
        default:
            return nil
        }
    }

    private func completeMutationActivity(_ operation: KernelOperation, id: String?) async {
        guard let id else { return }
        if operation.action == .uploadNew || operation.action == .uploadChange {
            guard let context = try? await ledger.publicationContext(operationID: operation.id) else { return }
            try? await catalog.completeTransfer(id: id, transferredBytes: context.byteCount)
        } else {
            try? await catalog.completeNamespaceActivity(id: id)
        }
    }

    private func mutationActivityError(_ error: Error) -> String {
        let mapped = NASProviderErrorPolicy.map(error) as NSError
        if error is CancellationError || (error as? KernelError) == .staleLease || error is RebuildSourceWait
            || (mapped.domain == NSCocoaErrorDomain && [NSFileWriteUnknownError, NSUserCancelledError].contains(mapped.code))
            || (mapped.domain == NSFileProviderErrorDomain && mapped.code == NSFileProviderError.serverUnreachable.rawValue) {
            return NASActivityMessage.waitingForRetry + " · " + mapped.localizedDescription
        }
        return mapped.localizedDescription
    }

    /// The callback body is retained before any identity/parent lookup. Failed
    /// admission leaves a recoverable payload, not an invented successful item.
    private func createCallback(requestID: String, parentID: String, name: String, isFolder: Bool,
                                payload: KernelNativePayload?, root: URL,
                                expectedLocal: LocalInventoryResult? = nil, preserved: KernelObjectVersion? = nil) async throws -> (RemoteDriveItem, String, String) {
        guard let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted else { throw KernelError.notReady }
        let path = [parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        guard !RebuildSourceIdentity.isSystemTrashPath(path) else { throw KernelError.notReady }
        let sourcePath = RemoteDriveItem.presentationPath(relativePath: path, isFolder: isFolder)
        if let plan = namespace?.importPlan, plan.hasCleanupHolds {
            guard try await !plan.isCleanupHeld(path: path), try await !plan.isCleanupHeld(path: sourcePath) else { throw KernelError.notReady }
        }
        let local = LocalInventory.inspect(root: root, relativePath: sourcePath)
        guard local.status == "present", local.kind == (isFolder ? .directory : .file),
              let physicalRoot = local.rootIdentity, let identity = local.identity else { throw KernelError.notReady }
        try requireNoHistoricalIdentityConflict(local)
        if let expectedLocal {
            guard local.rootIdentity == expectedLocal.rootIdentity, local.identity == expectedLocal.identity,
                  local.generation == expectedLocal.generation, local.presence == expectedLocal.presence else { throw KernelError.conflict }
        }
        let creationKey = preserved.map { "preserved-version:" + $0.record.native_id } ?? requestID
        let objectID = try await NASKernelNativeAdapter.creationObjectID(scope: ledger.scopeID, domain: ledger.domainID, requestID: creationKey)
        var successorAlias: String?
        var retiredOwner: String?
        var binding: KernelNativeIdentityBinding? = .init(rootIdentity: physicalRoot, localIdentity: identity, nativeID: objectID)
        if let owner = try await ledger.nativeIdentityOwner(rootIdentity: physicalRoot, localIdentity: identity), owner != objectID {
            guard !isFolder, local.presence == .materialized, let generation = local.generation,
                  let payload, payload.origin == .nativeCallback, payload.requestID == requestID,
                  let old = try await ledger.objectVersion(owner), old.record.observation.kind == "file"
            else { throw KernelError.conflict }
            if old.record.deleted || old == preserved {
                retiredOwner = owner
            } else {
                guard old.parentID == parentID, old.record.observation.path != path,
                      LocalInventory.inspect(root: root, relativePath: RemoteDriveItem.presentationPath(relativePath: old.record.observation.path, isFolder: false)).status == "absent",
                      try await ledger.hasRejectedDeletionBody(objectID: owner, sha256: payload.sha256, size: payload.byteCount)
                else { throw KernelError.conflict }
            }
            let storage = captures
            let digest = try await LocalFileWork.run {
                try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: sourcePath,
                    rootIdentity: physicalRoot, expectedGeneration: generation, storage: storage)
            }
            guard digest == payload.sha256 else { throw KernelError.conflict }
            // Create-only admission protects both versions. Leave the old binding in
            // place until Finder and the NAS independently confirm the new object.
            Self.namespaceLog.notice("create secured successor for retained object id=\(owner, privacy: .public)")
            successorAlias = try SyncKernelStore.successorAlias(prior: owner, root: physicalRoot, path: sourcePath, generation: generation)
            binding = nil
        }
        if namespace != nil, let rootID = try await catalog.rootID(), try await ledger.objectVersion(rootID) == nil {
            _ = try await prepareNamespaceObject(nativeID: rootID, root: root)
        }
        try await requireBaselineRoot(root: root, identity: physicalRoot)
        try await ensureDirectoryBaseline(nativeID: parentID, root: root)
        let after = LocalInventory.inspect(root: root, relativePath: sourcePath)
        guard after.status == "present", after.rootIdentity == physicalRoot, after.identity == identity,
              isFolder || after.generation == local.generation else { throw KernelError.notReady }
        var committedName = name
        if let payload, let version = try await ledger.objectVersion(objectID), let opID = version.operationID,
           let op = try await ledger.operation(opID), op.name != name {
            // Finder may renumber the local item before receiving our reply.
            // Resume only the same committed request with exactly the same bytes.
            guard expectedLocal != nil, op.action == .uploadNew, op.parentID == parentID,
                  op.generation == "creation-request:" + objectID, !version.record.deleted,
                  let captureID = op.captureID, let original = try await ledger.nativePayload(captureID),
                  original.requestID == requestID, original.origin == .nativeCallback,
                  original.byteCount == payload.byteCount, original.sha256 == payload.sha256,
                  version.record.observation.sha256 == payload.sha256 else { throw KernelError.conflict }
            committedName = op.name
        }
        let admitted = try await NASKernelNativeAdapter.admitCreationRequest(requestID: requestID, parentID: parentID,
            name: committedName, isFolder: isFolder, payload: payload, clientID: profile.clientID, ledger: ledger, catalog: catalog,
            nativeIdentity: binding, successorAlias: successorAlias, creationKey: creationKey)
        if try await ledger.operationState(admitted.id) != "committed" {
            try await writableHealth()
            if let recovery = try await ledger.claimUncertain(owner: processOwner, operationID: admitted.id) {
                try await execute(recovery, recovery: true, committed: { _ in })
            } else if let ready = try await ledger.claim(owner: processOwner, operationID: admitted.id) {
                try await execute(ready, recovery: false, committed: { _ in })
            }
        }
        let item = try await projectObjectOperation(admitted.id)
        if let retiredOwner {
            guard let version = try await ledger.objectVersion(objectID), version.operationID == admitted.id,
                  version.record.observation.path == [parent.relativePath, committedName].filter { !$0.isEmpty }.joined(separator: "/"), version.record.observation.sha256 == payload?.sha256,
                  LocalInventory.inspect(root: root, relativePath: sourcePath).generation == local.generation else { throw KernelError.conflict }
            try await ledger.adoptConfirmedFileBinding(root: physicalRoot, identity: identity, prior: retiredOwner, successor: version, preserved: preserved)
        }
        return (item, admitted.objectID, admitted.generation)
    }
    /// OS database recovery may reimport the current domain without a legacy
    /// migration plan. Reuse only an authenticated, unchanged remote identity;
    /// this path never creates, renames, deletes, or uploads remote content.
    public func verifiedSystemRecoveryItem(parentID: String, name: String, isFolder: Bool) async throws -> RemoteDriveItem? {
        guard namespace?.isFreshRemoteNamespace == true,
              let item = try await catalog.item(parentID: parentID, name: name) else { return nil }
        guard !item.isDeleted, item.isFolder == isFolder,
              let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted else { throw KernelError.conflict }
        if let state = try await catalog.kernelObject(itemID: item.id),
           let version = try await ledger.objectVersion(item.id) {
            guard state.item == item, state.owner.ledgerID == (await ledger.ledgerID),
                  state.remoteID == version.record.id else { throw KernelError.conflict }
            let remote = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: state.remoteID)
            try remote.validateReference(scope: profile.scope, client: profile.clientID, objectID: state.remoteID)
            guard remote == version.record, !remote.deleted else { throw KernelError.conflict }
        } else {
            try await verifyReimportMetadata(item, parent: parent, requireUniquePresentation: true)
        }
        guard try await catalog.item(id: item.id) == item else { throw KernelError.conflict }
        return item
    }

    /// Only a different, published object occupying this exact name is a Finder
    /// collision. Ownership and revision mismatches must keep their original error.
    public func confirmedCreationCollision(requestID: String, parentID: String, name: String) async throws -> RemoteDriveItem? {
        let requestedID = try await NASKernelNativeAdapter.creationObjectID(scope: ledger.scopeID, domain: ledger.domainID, requestID: requestID)
        guard let item = try await catalog.item(parentID: parentID, name: name),
              item.id != requestedID, item.id != requestID,
              let version = try await ledger.objectVersion(item.id), !version.record.deleted,
              version.parentID == parentID, version.record.observation.path == item.relativePath,
              version.record.revision == item.eTag else { return nil }
        return item
    }

    public func createCallbackFile(contents: URL, requestID: String, parentID: String, name: String, root: URL) async throws -> NASKernelCallbackReady {
        do {
            try await NASKernelNativeAdapter.preflightCreationRequest(requestID: requestID, parentID: parentID, name: name, ledger: ledger, catalog: catalog)
        } catch KernelCatalogError.conflictingProjection {
            // Finder can keep submitting the pre-collision name after it has
            // already renamed the local document. Admit its actual name only
            // when both the document ID and the callback bytes agree.
            guard let docID = RebuildSourceIdentity.temporaryDocumentID(requestID),
                  let occupied = try await confirmedCreationCollision(requestID: requestID, parentID: parentID, name: name),
                  let local = try await LocalFileWork.run({
                      try Self.bouncedDocument(root: root, occupiedPath: occupied.relativePath, documentID: docID)
                  }) else { throw KernelCatalogError.conflictingProjection }
            let actualName = (local.path as NSString).lastPathComponent
            return try await createReimportCallbackFile(contents: contents, requestID: requestID, parentID: parentID,
                name: actualName, root: root, relativePath: local.path, local: local)
        }
        let payload = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: requestID,
            root: root, storage: captures, ledger: ledger, permit: permit)
        var actualName = name
        var local: LocalInventoryResult?
        var preserved: KernelObjectVersion?
        let originalID = try await NASKernelNativeAdapter.creationObjectID(scope: ledger.scopeID, domain: ledger.domainID, requestID: requestID)
        if let previous = try await ledger.objectVersion(originalID), !previous.record.deleted,
           previous.record.observation.sha256 != payload.sha256 {
            // The same provisional Finder request can deliver edited bytes after
            // its first create committed. Only admit an independent numbered file.
            guard previous.parentID == parentID, let opID = previous.operationID,
                  let op = try await ledger.operation(opID), op.action == .uploadNew, op.name == name,
                  let capture = op.captureID, let prior = try await ledger.nativePayload(capture),
                  prior.requestID == requestID, prior.origin == .nativeCallback, prior.sha256 == previous.record.observation.sha256,
                  let docID = RebuildSourceIdentity.temporaryDocumentID(requestID),
                  let source = try await LocalFileWork.run({ try Self.bouncedDocument(root: root, occupiedPath: previous.record.observation.path, documentID: docID) }),
                  let sourceIdentity = source.identity, let rootIdentity = source.rootIdentity, let generation = source.generation
            else { throw KernelError.conflict }
            let original = try await NASNativeIdentityInventory.inspect(root: root, paths: [previous.record.observation.path], domainID: ledger.domainID)[0]
            guard original.nativeID == originalID, original.local.rootIdentity == rootIdentity,
                  let originalIdentity = original.local.identity, originalIdentity != sourceIdentity else { throw KernelError.conflict }
            let storage = captures
            let sha = try await LocalFileWork.run {
                try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: source.path, rootIdentity: rootIdentity,
                    expectedGeneration: generation, storage: storage)
            }
            guard sha == payload.sha256 else { throw KernelError.conflict }
            actualName = (source.path as NSString).lastPathComponent
            local = source
            preserved = previous
        }
        let (item, objectID, generation) = try await createCallback(requestID: requestID, parentID: parentID, name: actualName,
            isFolder: false, payload: payload, root: root, expectedLocal: local, preserved: preserved)
        let response = try await ledger.prepareNativeResponse(payloadID: payload.id, objectID: objectID, observedGeneration: generation)
        return .init(item: item, response: response)
    }

    private static func bouncedDocument(root: URL, occupiedPath: String, documentID: UInt32) throws -> LocalInventoryResult? {
        let occupied = root.appendingPathComponent(occupiedPath)
        let directory = occupied.deletingLastPathComponent()
        let stem = occupied.deletingPathExtension().lastPathComponent + " "
        let parent = (occupiedPath as NSString).deletingLastPathComponent
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let candidate = name as NSString
            let base = candidate.deletingPathExtension
            guard candidate.pathExtension == occupied.pathExtension, base.hasPrefix(stem),
                  Int(base.dropFirst(stem.count)) != nil else { continue }
            let path = parent.isEmpty ? name : (parent as NSString).appendingPathComponent(name)
            guard let metadata = try? LocalUploadSnapshotter.metadata(root: root, relativePath: path),
                  metadata.kind == .file, !metadata.isDataless,
                  try LocalUploadSnapshotter.documentIdentifier(root: root, relativePath: path, expected: metadata) == documentID else { continue }
            let local = LocalInventory.inspect(root: root, relativePath: path)
            guard local.identity == metadata.identity, local.generation == metadata.generation else { throw KernelError.notReady }
            return local
        }
        return nil
    }

    /// A reimport callback's staging body must belong to the actual native
    /// source path, not merely to another same-named catalog item.
    private func createReimportCallbackFile(contents: URL, requestID: String, parentID: String, name: String,
                                            root: URL, relativePath: String, local: LocalInventoryResult) async throws -> NASKernelCallbackReady {
        try await NASKernelNativeAdapter.preflightCreationRequest(requestID: requestID, parentID: parentID, name: name, ledger: ledger, catalog: catalog)
        let (staged, after) = try await NASKernelNativeAdapter.protectMatchingReimportCreation(contents: contents, requestID: requestID,
            root: root, relativePath: relativePath, local: local, storage: captures, ledger: ledger, permit: permit)
        let (item, objectID, admittedGeneration) = try await createCallback(requestID: requestID, parentID: parentID, name: name,
            isFolder: false, payload: staged, root: root, expectedLocal: after)
        let response = try await ledger.prepareNativeResponse(payloadID: staged.id, objectID: objectID, observedGeneration: admittedGeneration)
        return .init(item: item, response: response)
    }
    public func createCallbackDirectory(requestID: String, parentID: String, name: String, root: URL) async throws -> RemoteDriveItem {
        try await NASKernelNativeAdapter.preflightCreationRequest(requestID: requestID, parentID: parentID, name: name, ledger: ledger, catalog: catalog)
        return try await createCallback(requestID: requestID, parentID: parentID, name: name, isFolder: true, payload: nil, root: root).0
    }

    private func claimReimport(_ item: RemoteDriveItem, namespace: PreparedNamespaceStore, plan: RebuildImportPlan, resident: Bool,
                               local: LocalInventoryResult) async throws {
        guard let identity = local.identity, local.rootIdentity == plan.rootIdentity else { throw KernelError.conflict }
        try await ledger.bindNativeIdentity(.init(rootIdentity: plan.rootIdentity, localIdentity: identity, nativeID: item.id))
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        try await catalog.claimRebuildItem(item, context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256), owner: owner, permit: permit, resident: resident)
    }

    /// Save an existing object's callback response without publishing it. The
    /// later observation uses the system's public ID, not completion() alone.
    private func prepareExistingReimport(_ item: RemoteDriveItem, namespace: PreparedNamespaceStore, plan: RebuildImportPlan,
        requestID: String, root: URL, localPath: String, local: LocalInventoryResult, resident: Bool,
        remoteRevision: String?, contentSHA256: String?) async throws -> Bool {
        if !Self.verifiedExistingReimportHandoffEnabled {
            try await claimReimport(item, namespace: namespace, plan: plan, resident: resident, local: local)
            return false
        }
        guard try await catalog.unclaimedRebuildItemIDs([item.id]).contains(item.id) else {
            // A legacy catalog flag alone does not prove the current system
            // association. Hold mismatches rather than reinforcing a binding.
            let native = try await NASNativeIdentityInventory.inspect(root: root, paths: [localPath], domainID: ledger.domainID)[0]
            guard native.status == "nativeIdentityObserved", native.nativeID == item.id,
                  native.local.rootIdentity == local.rootIdentity, native.local.identity == local.identity,
                  item.isFolder || native.local.generation == local.generation else { throw KernelError.notReady }
            try await claimReimport(item, namespace: namespace, plan: plan, resident: resident, local: local)
            return false
        }
        guard let identity = local.identity, local.rootIdentity == plan.rootIdentity,
              let generation = item.isFolder ? local.identity : local.generation else { throw KernelError.conflict }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        let response = PreparedRebuildNativeResponse(itemID: item.id, requestID: requestID,
            rootIdentity: plan.rootIdentity, localIdentity: identity, localPath: localPath, generation: generation,
            isFolder: item.isFolder, resident: resident, remoteRevision: remoteRevision, contentSHA256: contentSHA256)
        try await catalog.prepareRebuildNativeResponse(response, item: item,
            context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256), owner: owner, permit: permit)
        return true
    }

    private func confirmExistingReimport(itemID: String, root: URL) async throws -> RemoteDriveItem {
        guard let namespace, let plan = namespace.importPlan else { throw KernelError.notReady }
        let context = RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256)
        let domainID = await ledger.domainID
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: domainID, ledgerID: ledger.ledgerID)
        guard let response = try await catalog.deliveredRebuildNativeResponse(itemID: itemID, context: context, owner: owner),
              let initial = try await catalog.item(id: itemID), !initial.isDeleted,
              try await catalog.unclaimedRebuildItemIDs([itemID]).contains(itemID) else { throw KernelError.notReady }
        let backing = try await Self.reimportDomainQuery.request(key: domainID, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domainID })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: ledger.scopeID, backingStoreIdentity: backing)
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domainID) == response.rootIdentity else { throw KernelError.conflict }
        let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [response.localPath], domainID: domainID)[0]
        guard observed.status == "nativeIdentityObserved", observed.nativeID == itemID,
              observed.local.rootIdentity == response.rootIdentity, observed.local.identity == response.localIdentity,
              (response.isFolder ? observed.local.identity : observed.local.generation) == response.generation,
              observed.local.kind == (response.isFolder ? .directory : .file),
              response.isFolder || observed.local.presence == (response.resident ? .materialized : .placeholder) else { throw KernelError.notReady }
        let projected = try await prepareNamespaceObject(nativeID: itemID, root: root)
        guard projected.id == initial.id, Data(projected.relativePath.utf8) == Data(initial.relativePath.utf8),
              let version = try await ledger.objectVersion(itemID), !version.record.deleted,
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id) == version.record,
              response.remoteRevision == nil || response.remoteRevision == version.record.revision,
              response.contentSHA256 == nil || response.contentSHA256 == version.record.observation.sha256 else { throw KernelError.conflict }
        let after = LocalInventory.inspect(root: root, relativePath: response.localPath)
        guard after.status == "present", after.rootIdentity == response.rootIdentity, after.identity == response.localIdentity,
              (response.isFolder ? after.identity : after.generation) == response.generation,
              response.isFolder || after.presence == (response.resident ? .materialized : .placeholder) else { throw KernelError.conflict }
        // Network and actor hops above may have allowed a fresh reimport or a
        // different native association. Recheck both before publishing.
        let finalNative = try await NASNativeIdentityInventory.inspect(root: root, paths: [response.localPath], domainID: domainID)[0]
        guard finalNative.status == "nativeIdentityObserved", finalNative.nativeID == itemID,
              finalNative.local.rootIdentity == response.rootIdentity, finalNative.local.identity == response.localIdentity,
              (response.isFolder ? finalNative.local.identity : finalNative.local.generation) == response.generation,
              response.isFolder || finalNative.local.presence == (response.resident ? .materialized : .placeholder) else { throw KernelError.notReady }
        let finalBacking = try await Self.reimportDomainQuery.request(key: domainID, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domainID })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        guard finalBacking == backing else { throw KernelError.conflict }
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: ledger.scopeID, backingStoreIdentity: finalBacking)
        try await ledger.bindNativeIdentity(.init(rootIdentity: response.rootIdentity, localIdentity: response.localIdentity, nativeID: itemID))
        if response.resident, let state = try await catalog.kernelObject(itemID: itemID) {
            try await catalog.recordKernelObjectResponse(state, permit: permit)
        }
        try await catalog.completeRebuildNativeResponse(response, item: projected, context: context, owner: owner, permit: permit,
            observedNativeID: itemID, observedRootIdentity: response.rootIdentity,
            observedLocalIdentity: response.localIdentity, observedGeneration: response.generation)
        return projected
    }

    /// A historical association is a reason to hold, not proof that either
    /// pathname owns the other. Do not create, project or acknowledge a new
    /// object for that physical source until it has been reconciled.
    private func requireNoHistoricalIdentityConflict(_ local: LocalInventoryResult) throws {
        guard let review = historicalIdentityReview else { return }
        guard let identity = local.identity, let rootIdentity = local.rootIdentity, let kind = local.kind else { throw KernelError.notReady }
        try review.requireUnambiguous(kind: kind, rootIdentity: rootIdentity, localIdentity: identity, relativePath: local.path)
    }

    /// Observe the provider-owned ID only after replying to the real system
    /// callback. The URL alone is a candidate; the public identity API must
    /// independently confirm the object and its actual parent twice.
    public func observeProvisionalIdentity(requestID: String, journal: RebuildProvisionalStore,
                                           root: URL, backingStoreIdentity: Data) async throws {
        let lock = try await journal.acquireRequestLock(requestID: requestID)
        defer { withExtendedLifetime(lock) {} }
        try await observeProvisionalIdentity(requestID: requestID, journal: journal, root: root,
                                             backingStoreIdentity: backingStoreIdentity, lock: lock)
    }

    private func observeProvisionalIdentity(requestID: String, journal: RebuildProvisionalStore,
                                            root: URL, backingStoreIdentity: Data,
                                            lock: RebuildProvisionalRequestLock) async throws {
        try lock.verify(requestID: requestID)
        try await requireProvisionalContext(journal: journal, root: root, backingStoreIdentity: backingStoreIdentity)
        guard let reservation = try await journal.reservation(requestID: requestID),
              let namespace, let plan = namespace.importPlan else { throw KernelError.notReady }
        let domain = await ledger.domainID
        guard let manager = NSFileProviderManager(for: NSFileProviderDomain(identifier: .init(domain), displayName: "BinDrive")) else { throw KernelError.notReady }
        func currentBacking() async throws -> Data {
            try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
                NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                    if let error { completion(nil, error); return }
                    guard let value = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                          !value.isEmpty else { completion(nil, KernelError.notReady); return }
                    completion(value, nil)
                }
            }
        }
        guard try await currentBacking() == backingStoreIdentity else { throw KernelError.wrongScope }
        let source = try await Self.provisionalURLQuery.request(key: domain + "|" + reservation.provisionalID, maximumForCaller: 4, seconds: 5) { completion in
            manager.getUserVisibleURL(for: .init(reservation.provisionalID), completionHandler: completion)
        }
        let rootPath = root.standardizedFileURL.path, sourcePath = source.standardizedFileURL.path
        guard source.isFileURL, sourcePath.hasPrefix(rootPath + "/") else { throw KernelError.conflict }
        let relative = String(sourcePath.dropFirst(rootPath.count + 1))
        guard !relative.isEmpty, !RebuildSourceIdentity.isSystemTrashPath(relative) else { throw KernelError.conflict }
        let parentPath = (relative as NSString).deletingLastPathComponent
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }

        func snapshot() async throws -> (RebuildProvisionalObservation, String) {
            let paths = parentPath.isEmpty ? [relative] : [relative, parentPath]
            let found = try await NASNativeIdentityInventory.inspect(root: root, paths: paths, domainID: domain)
            guard let item = found.first, item.status == "nativeIdentityObserved", item.domainID == domain,
                  item.nativeID == reservation.provisionalID, item.local.rootIdentity == plan.rootIdentity,
                  item.local.kind == (reservation.body == .directory ? .directory : .file),
                  let localIdentity = item.local.identity,
                  let generation = reservation.body == .directory ? item.local.identity : item.local.generation else { throw KernelError.notReady }
            let parentID: String, parentIdentity: String
            if parentPath.isEmpty {
                parentID = NSFileProviderItemIdentifier.rootContainer.rawValue
                parentIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
            } else {
                guard found.count == 2 else { throw KernelError.conflict }
                let parent = found[1]
                guard parent.status == "nativeIdentityObserved", parent.domainID == domain, parent.local.kind == .directory,
                      parent.local.rootIdentity == plan.rootIdentity, let id = parent.nativeID,
                      let identity = parent.local.identity else { throw KernelError.notReady }
                parentID = id; parentIdentity = identity
            }
            guard parentID == reservation.parentID else { throw KernelError.conflict }
            return (RebuildProvisionalObservation(nativeID: reservation.provisionalID, parentNativeID: parentID, path: relative,
                rootIdentity: plan.rootIdentity, localIdentity: localIdentity, generation: generation), parentIdentity)
        }
        let first = try await snapshot()
        guard first.0.rootIdentity == plan.rootIdentity else { throw KernelError.conflict }
        let second = try await snapshot()
        guard first.0 == second.0, first.1 == second.1,
              try await currentBacking() == backingStoreIdentity else { throw KernelError.conflict }
        try await requireProvisionalContext(journal: journal, root: root, backingStoreIdentity: backingStoreIdentity)
        try lock.verify(requestID: requestID)
        guard mayRun(), try await journal.reservation(requestID: requestID) == reservation else { throw KernelError.conflict }
        try await journal.observe(requestID: requestID, observation: second.0)
    }

    /// Prepare one local-only item under a single request lock. The database
    /// operation is held and cannot be dispatched until send-time verification
    /// and the post-receipt Finder projection have been wired.
    public func prepareProvisionalLocalCreation(requestID: String, journal: RebuildProvisionalStore,
                                                root: URL, backingStoreIdentity: Data) async throws -> RebuildProvisionalLocalCreation {
        let lock = try await journal.acquireRequestLock(requestID: requestID)
        defer { withExtendedLifetime(lock) {} }
        try await observeProvisionalIdentity(requestID: requestID, journal: journal, root: root,
                                             backingStoreIdentity: backingStoreIdentity, lock: lock)
        guard mayRun(), let namespace, let plan = namespace.importPlan,
              let reserved = try await journal.reservation(requestID: requestID),
              let observed = try await journal.observation(requestID: requestID),
              let entry = try await plan.entry(path: observed.path), entry.mayCreateLocalOnly,
              let frozen = entry.local, frozen.status == "present", frozen.rootIdentity == observed.rootIdentity,
              frozen.identity == observed.localIdentity, observed.rootIdentity == plan.rootIdentity else { throw KernelError.notReady }
        let local = LocalInventory.inspect(root: root, relativePath: observed.path)
        guard local.status == "present", local.rootIdentity == observed.rootIdentity, local.identity == observed.localIdentity,
              local.presence == .materialized, local.kind == (reserved.body == .directory ? .directory : .file),
              (reserved.body == .directory ? local.identity : local.generation) == observed.generation else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(local)
        let verifiedLocal: LocalInventoryResult
        if reserved.body == .protectedFile {
            verifiedLocal = try await NASKernelNativeAdapter.verifyProvisionalResidentBody(requestID: requestID, root: root, local: local,
                storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock,
                freeSpaceFloor: 5 * 1_024 * 1_024 * 1_024, mayCompare: mayRun)
        } else if reserved.body == .directory { verifiedLocal = local }
        else { throw KernelError.notReady }
        guard let canonicalRoot = try await catalog.rootID() else { throw KernelError.notReady }
        let providerRoot = NSFileProviderItemIdentifier.rootContainer.rawValue
        let parentID: String
        if reserved.parentID == providerRoot { parentID = canonicalRoot }
        else if reserved.parentID.hasPrefix(RebuildProvisionalStore.providerIDPrefix),
                let binding = try await journal.existingBinding(providerID: reserved.parentID) { parentID = binding.canonicalID }
        else { parentID = reserved.parentID }
        guard let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted,
              parent.relativePath == (observed.path as NSString).deletingLastPathComponent,
              let parentVersion = try await ledger.objectVersion(parentID), !parentVersion.record.deleted,
              parentVersion.record.observation.kind == "directory" else { throw KernelError.notReady }
        try await ledger.requireLegacyBaselineAccess(nativeID: reserved.provisionalID, path: observed.path)
        let manifest = try await verifyReimportAbsence(parent: parent, name: reserved.name)
        try await observeProvisionalIdentity(requestID: requestID, journal: journal, root: root,
                                             backingStoreIdentity: backingStoreIdentity, lock: lock)
        let final = LocalInventory.inspect(root: root, relativePath: observed.path)
        guard mayRun(), final.status == "present", final.rootIdentity == verifiedLocal.rootIdentity,
              final.identity == verifiedLocal.identity, final.kind == verifiedLocal.kind, final.presence == .materialized,
              (reserved.body == .directory ? final.identity == verifiedLocal.identity : final.generation == verifiedLocal.generation),
              try await catalog.item(id: parentID) == parent,
              try await ledger.objectVersion(parentID) == parentVersion else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(final)
        try lock.verify(requestID: requestID)
        return try await ledger.prepareProvisionalLocalCreation(contextID: journal.contextID, reservation: reserved,
            observation: observed, local: final, canonicalParentID: parentID, providerRootID: providerRoot,
            canonicalRootID: canonicalRoot, clientID: profile.clientID, manifest: manifest, lock: lock)
    }

    /// Reconcile one real Finder provisional identity with an already owned
    /// NAS object. This only records the translation; the provider must still
    /// gate enumeration and revalidate at each mutation/presentation boundary.
    public func prepareProvisionalExistingBinding(requestID: String, journal: RebuildProvisionalStore,
                                                   root: URL, backingStoreIdentity: Data) async throws -> RebuildProviderObjectBinding {
        // Hold the same cross-process request lock used by capture and Finder
        // completion throughout evidence collection and ledger binding.
        let requestLock = try await journal.acquireRequestLock(requestID: requestID)
        defer { withExtendedLifetime(requestLock) {} }
        guard mayRun(), !backingStoreIdentity.isEmpty, let namespace, let plan = namespace.importPlan,
              let reservation = try await journal.reservation(requestID: requestID),
              let prior = try await journal.observation(requestID: requestID),
              let entry = try await plan.entry(path: prior.path), entry.mayMatchExisting,
              let frozen = entry.local, frozen.status == "present", frozen.identity == prior.localIdentity,
              frozen.rootIdentity == prior.rootIdentity, prior.rootIdentity == plan.rootIdentity else { throw KernelError.notReady }
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        let backingHash = SHA256.hash(data: backingStoreIdentity).map { String(format: "%02x", $0) }.joined()
        guard await journal.matchesRebuild(scope: scope, domain: domain, ledgerID: ledgerID, epoch: namespace.epoch,
                                           rootIdentity: plan.rootIdentity, backingSHA256: backingHash, planSHA256: plan.sourceSHA256),
              try await catalog.kernelCatalogOwner() == KernelCatalogOwner(scopeID: scope, domainID: domain, ledgerID: ledgerID) else { throw KernelError.wrongScope }
        let actualBacking = try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        guard actualBacking == backingStoreIdentity else { throw KernelError.wrongScope }
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: scope, backingStoreIdentity: actualBacking)
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == plan.rootIdentity else { throw KernelError.conflict }
        let observations = try await NASNativeIdentityInventory.inspect(root: root, paths: [prior.path], domainID: domain)
        guard let current = observations.first, current.status == "nativeIdentityObserved", current.nativeID == reservation.provisionalID,
              current.domainID == domain, current.local.rootIdentity == prior.rootIdentity,
              current.local.identity == prior.localIdentity,
              (reservation.body == .directory ? current.local.identity : current.local.generation) == prior.generation else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(current.local)
        let parentPath = (prior.path as NSString).deletingLastPathComponent
        guard let canonicalRootID = try await catalog.rootID() else { throw KernelError.notReady }
        let providerRootID = NSFileProviderItemIdentifier.rootContainer.rawValue
        let parentIdentity: String
        if parentPath.isEmpty {
            guard prior.parentNativeID == providerRootID else { throw KernelError.conflict }
            parentIdentity = plan.rootIdentity
        } else {
            let parents = try await NASNativeIdentityInventory.inspect(root: root, paths: [parentPath], domainID: domain)
            guard let parent = parents.first, parent.status == "nativeIdentityObserved", parent.domainID == domain,
                  parent.nativeID == prior.parentNativeID, parent.local.kind == .directory,
                  parent.local.rootIdentity == prior.rootIdentity, let identity = parent.local.identity else { throw KernelError.conflict }
            parentIdentity = identity
        }
        guard let canonical = try await ledger.nativeIdentityOwner(rootIdentity: prior.rootIdentity, localIdentity: prior.localIdentity),
              let version = try await ledger.objectVersion(canonical), !version.record.deleted,
              let item = try await catalog.item(id: canonical), !item.isDeleted, item.relativePath == prior.path else { throw KernelError.conflict }
        let remote = try await client.objectRecord(scope: scope, client: profile.clientID, objectID: version.record.id)
        let physical = try await client.observeObject(scope: scope, client: profile.clientID, path: version.record.observation.path)
        let remoteAfter = try await client.objectRecord(scope: scope, client: profile.clientID, objectID: version.record.id)
        guard mayRun(), remote == version.record, remoteAfter == remote, physical == remote.observation,
              let final = try await NASNativeIdentityInventory.inspect(root: root, paths: [prior.path], domainID: domain).first,
              final.status == "nativeIdentityObserved", final.nativeID == prior.nativeID, final.domainID == domain,
              final.local.rootIdentity == prior.rootIdentity, final.local.identity == prior.localIdentity,
              (reservation.body == .directory ? final.local.identity : final.local.generation) == prior.generation else { throw KernelError.conflict }
        if parentPath.isEmpty {
            guard try await catalog.rootID() == canonicalRootID, prior.parentNativeID == providerRootID,
                  try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == parentIdentity else { throw KernelError.conflict }
        } else {
            guard let parent = try await NASNativeIdentityInventory.inspect(root: root, paths: [parentPath], domainID: domain).first,
                  parent.status == "nativeIdentityObserved", parent.nativeID == prior.parentNativeID,
                  parent.domainID == domain, parent.local.kind == .directory, parent.local.rootIdentity == prior.rootIdentity,
                  parent.local.identity == parentIdentity else { throw KernelError.conflict }
        }
        try requireNoHistoricalIdentityConflict(final.local)
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: scope, backingStoreIdentity: actualBacking)
        guard mayRun() else { throw KernelError.notReady }
        try requestLock.verify(requestID: requestID)
        return try await journal.bindExisting(requestID: requestID, canonicalID: canonical, clientID: profile.clientID,
                                              currentLocal: final.local, observedRemote: remote, observedPhysical: physical,
                                              providerRootID: providerRootID, canonicalRootID: canonicalRootID,
                                              lock: requestLock)
    }

    /// Resolve a previously prepared Finder base against the same physical
    /// source and unchanged NAS version. This does not acknowledge or submit
    /// a change; callers must still use a conditional mutation and reobserve.
    public func resolveProvisionalBaseline(providerID: String, contentVersion: Data, metadataVersion: Data,
                                            journal: RebuildProvisionalStore, root: URL,
                                            backingStoreIdentity: Data) async throws -> RebuildProviderObjectBinding? {
        guard let initial = try await journal.existingBinding(providerID: providerID) else { throw KernelError.notReady }
        let requestLock = try await journal.acquireRequestLock(requestID: initial.requestID)
        defer { withExtendedLifetime(requestLock) {} }
        return try await observeProvisionalBaseline(providerID: providerID, contentVersion: contentVersion, metadataVersion: metadataVersion,
            journal: journal, root: root, backingStoreIdentity: backingStoreIdentity, expected: initial, lock: requestLock)?.binding
    }

    private func observeProvisionalBaseline(providerID: String, contentVersion: Data, metadataVersion: Data,
                                            journal: RebuildProvisionalStore, root: URL, backingStoreIdentity: Data,
                                            expected: RebuildProviderObjectBinding, lock requestLock: RebuildProvisionalRequestLock) async throws
        -> (binding: RebuildProviderObjectBinding, observation: RebuildRetirementObservation)? {
        guard mayRun(), let namespace, let plan = namespace.importPlan, !backingStoreIdentity.isEmpty,
              let binding = try await journal.existingBinding(providerID: providerID), binding == expected else { throw KernelError.notReady }
        try requestLock.verify(requestID: binding.requestID)
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        let backingHash = SHA256.hash(data: backingStoreIdentity).map { String(format: "%02x", $0) }.joined()
        guard await journal.matchesRebuild(scope: scope, domain: domain, ledgerID: ledgerID, epoch: namespace.epoch,
                                           rootIdentity: plan.rootIdentity, backingSHA256: backingHash, planSHA256: plan.sourceSHA256),
              try await catalog.kernelCatalogOwner() == KernelCatalogOwner(scopeID: scope, domainID: domain, ledgerID: ledgerID),
              let manager = NSFileProviderManager(for: NSFileProviderDomain(identifier: .init(domain), displayName: "BinDrive")) else { throw KernelError.wrongScope }
        let actualBacking = try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        guard actualBacking == backingStoreIdentity else { throw KernelError.wrongScope }
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: scope, backingStoreIdentity: backingStoreIdentity)
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == plan.rootIdentity else { throw KernelError.conflict }
        // The source URL is queried only after the provider ID has been
        // independently observed. Keep timed-out system work in a bounded
        // process-wide slot until its actual callback arrives.
        let source = try await Self.provisionalURLQuery.request(key: domain + "|" + providerID, maximumForCaller: 4, seconds: 5) { completion in
            manager.getUserVisibleURL(for: .init(providerID), completionHandler: completion)
        }
        let rootPath = root.standardizedFileURL.path, sourcePath = source.standardizedFileURL.path
        guard source.isFileURL, sourcePath.hasPrefix(rootPath + "/") else { throw KernelError.conflict }
        let relative = String(sourcePath.dropFirst(rootPath.count + 1))
        guard !relative.isEmpty, !RebuildSourceIdentity.isSystemTrashPath(relative) else { throw KernelError.conflict }
        let found = try await NASNativeIdentityInventory.inspect(root: root, paths: [relative], domainID: domain)
        guard let current = found.first, current.status == "nativeIdentityObserved", current.domainID == domain,
              current.nativeID == providerID, current.local.rootIdentity == plan.rootIdentity,
              current.local.kind == (binding.initialRemote.observation.kind == "directory" ? .directory : .file),
              let localIdentity = current.local.identity, let generation = current.local.generation else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(current.local)
        let parentPath = (relative as NSString).deletingLastPathComponent
        let parentID: String
        let parentIdentity: String
        if parentPath.isEmpty {
            parentID = NSFileProviderItemIdentifier.rootContainer.rawValue; parentIdentity = plan.rootIdentity
        }
        else {
            guard let parent = try await NASNativeIdentityInventory.inspect(root: root, paths: [parentPath], domainID: domain).first,
                  parent.status == "nativeIdentityObserved", parent.domainID == domain, parent.local.kind == .directory,
                  parent.local.rootIdentity == plan.rootIdentity, let id = parent.nativeID,
                  let identity = parent.local.identity else { throw KernelError.conflict }
            parentID = id; parentIdentity = identity
        }
        let currentSystem = RebuildProvisionalObservation(nativeID: providerID, parentNativeID: parentID, path: relative,
            rootIdentity: plan.rootIdentity, localIdentity: localIdentity, generation: generation)
        let remote = try await client.objectRecord(scope: scope, client: profile.clientID, objectID: binding.initialRemote.id)
        let physical = try await client.observeObject(scope: scope, client: profile.clientID, path: binding.initialRemote.observation.path)
        let remoteAfter = try await client.objectRecord(scope: scope, client: profile.clientID, objectID: binding.initialRemote.id)
        guard mayRun(), remoteAfter == remote,
              let final = try await NASNativeIdentityInventory.inspect(root: root, paths: [relative], domainID: domain).first,
              final.status == "nativeIdentityObserved", final.domainID == domain, final.nativeID == providerID,
              final.local.rootIdentity == plan.rootIdentity, final.local.identity == localIdentity,
              final.local.generation == generation else { throw KernelError.conflict }
        if parentPath.isEmpty {
            guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == parentIdentity else { throw KernelError.conflict }
        } else {
            guard let parent = try await NASNativeIdentityInventory.inspect(root: root, paths: [parentPath], domainID: domain).first,
                  parent.status == "nativeIdentityObserved", parent.domainID == domain, parent.nativeID == parentID,
                  parent.local.kind == .directory, parent.local.rootIdentity == plan.rootIdentity,
                  parent.local.identity == parentIdentity else { throw KernelError.conflict }
        }
        try requireNoHistoricalIdentityConflict(final.local)
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: scope, backingStoreIdentity: backingStoreIdentity)
        guard mayRun() else { throw KernelError.notReady }
        try requestLock.verify(requestID: binding.requestID)
        guard let verified = try await journal.unchangedBaseline(providerID: providerID, contentVersion: contentVersion, metadataVersion: metadataVersion,
            observedDomainID: domain, currentSystem: currentSystem, currentRemote: remote, currentPhysical: physical) else { return nil }
        return (verified, RebuildRetirementObservation(contentVersion: contentVersion, metadataVersion: metadataVersion, domainID: domain,
            system: currentSystem, local: final.local, remote: remote, physical: physical))
    }

    /// The background lane is gated by the disabled provisional rebuild flag.
    @discardableResult
    public func retireProvisionalCapture(providerID: String, contentVersion: Data, metadataVersion: Data,
                                         journal: RebuildProvisionalStore, root: URL, backingStoreIdentity: Data) async throws -> Bool {
        guard mayRun(), let binding = try await journal.existingBinding(providerID: providerID) else { throw KernelError.notReady }
        let lock = try await journal.acquireRequestLock(requestID: binding.requestID)
        defer { withExtendedLifetime(lock) {} }
        guard let current = try await journal.existingBinding(providerID: providerID), current == binding else { throw KernelError.conflict }
        guard let slot = try await journal.captureSlot(requestID: binding.requestID) else { return false }
        guard let payloadID = slot.protectedPayloadID, let payload = try await ledger.nativePayload(payloadID),
              payload.captureID == slot.captureName else { throw KernelError.notReady }
        let mayRetire = mayRun
        return try await NASKernelNativeAdapter.retireBudgetedProvisional(payload: payload, storage: captures, ledger: ledger,
            journal: journal, permit: permit, lock: lock, mayRetire: mayRetire) { [self] in
                guard let observed = try await self.observeProvisionalBaseline(providerID: providerID, contentVersion: contentVersion,
                    metadataVersion: metadataVersion, journal: journal, root: root, backingStoreIdentity: backingStoreIdentity,
                    expected: binding, lock: lock) else { throw KernelError.conflict }
                return observed.observation
            }
    }

    /// Recover a committed retirement intent after a crash. If the body is
    /// still present the normal live identity/version verification runs; if
    /// it was already unlinked, only the recorded private sidecar is cleaned.
    @discardableResult
    public func resumeProvisionalRetirement(captureName: String, journal: RebuildProvisionalStore,
                                            root: URL, backingStoreIdentity: Data) async throws -> Bool {
        guard let pending = try await journal.captureRetirement(captureName: captureName), !pending.completed else { return false }
        let proof = pending.proof
        let lock = try await journal.acquireRequestLock(requestID: proof.requestID)
        defer { withExtendedLifetime(lock) {} }
        try await requireProvisionalContext(journal: journal, root: root, backingStoreIdentity: backingStoreIdentity)
        guard let slot = try await journal.captureSlot(requestID: proof.requestID), slot.captureName == captureName,
              slot.protectedPayloadID == proof.payloadID, let payload = try await ledger.nativePayload(proof.payloadID) else { throw KernelError.conflict }
        let mayRetire = mayRun
        return try await NASKernelNativeAdapter.retireBudgetedProvisional(payload: payload, storage: captures, ledger: ledger,
            journal: journal, permit: permit, lock: lock, mayRetire: mayRetire) { [self] in
                guard let binding = try await journal.existingBinding(providerID: proof.providerID),
                      binding.canonicalID == proof.canonicalID,
                      let observed = try await self.observeProvisionalBaseline(providerID: proof.providerID, contentVersion: proof.contentVersion,
                        metadataVersion: proof.metadataVersion, journal: journal, root: root, backingStoreIdentity: backingStoreIdentity,
                        expected: binding, lock: lock) else { throw KernelError.conflict }
                return observed.observation
            }
    }

    private func restoreReimportPolicy(_ item: RemoteDriveItem, entry: RebuildImportEntry,
                                      namespace: PreparedNamespaceStore, plan: RebuildImportPlan, resident: Bool = true) async throws -> RemoteDriveItem {
        guard let policy = AvailabilityPolicy(rawValue: entry.policy) else { throw KernelError.invalidInput }
        let original = try await plan.availabilityRule(path: entry.path)
        let rule = original.map { PreparedAvailabilityRule(remoteID: item.id, expectedPath: item.relativePath, policy: policy, recursive: $0.recursive, updatedAt: $0.updatedAt) }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        return try await catalog.restoreRebuildCreatedPolicy(item, policy: policy, rule: rule,
            context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256), owner: owner, permit: permit, resident: resident)
    }

    /// The sealed initial namespace is an authenticated, SHA-bound directory
    /// snapshot, just like normal cached File Provider enumeration. Rebinding
    /// its cloud metadata does not create a content base or acknowledge bytes.
    /// Do not repeat a network listing for each of hundreds of thousands of
    /// cached placeholders; fetch/modify still require current object proof.
    func recognizePreparedReimportMetadata(_ item: RemoteDriveItem, parent: RemoteDriveItem) async throws {
        guard let namespace, let entry = try await namespace.entry(nativeID: item.id),
              let parentEntry = try await namespace.entry(nativeID: parent.id),
              entry.path == item.relativePath, entry.kind == (item.isFolder ? "directory" : "file"),
              item.parentID == parent.id, parent.isFolder, !parent.isDeleted,
              entry.parentPath == parent.relativePath, parentEntry.path == parent.relativePath,
              parentEntry.kind == "directory" else { throw KernelError.conflict }
        if let version = try await ledger.objectVersion(item.id) {
            let record = version.record
            try record.validateReference(scope: profile.scope, client: profile.clientID, objectID: record.id)
            guard record.native_id == item.id, !record.deleted, item.eTag == record.revision,
                  record.observation.path == item.relativePath, record.observation.kind == entry.kind,
                  let current = try await catalog.kernelObject(itemID: item.id), current.item == item else { throw KernelError.conflict }
        } else {
            guard item.eTag == entry.versionHint, item.cTag == entry.versionHint,
                  item.isFolder || item.size == entry.metadata.size else { throw KernelError.conflict }
        }
    }

    /// An on-demand fresh check, used when current remote metadata is needed.
    /// This creates no content base and does not read the represented body.
    func verifyReimportMetadata(_ item: RemoteDriveItem, parent: RemoteDriveItem, requireUniquePresentation: Bool = false) async throws {
        guard let namespace, let entry = try await namespace.entry(nativeID: item.id), entry.path == item.relativePath,
              item.parentID == parent.id, parent.isFolder, entry.parentPath == parent.relativePath else { throw KernelError.conflict }
        let manifest = try await NASDirectoryManifest.read(scope: profile.scope, client: profile.clientID, path: parent.relativePath, transport: client)
        if let parentVersion = try await ledger.objectVersion(parent.id) {
            let known = parentVersion.record.observation
            guard known.kind == "directory", known.path == parent.relativePath,
                  known.device == manifest.directory.device, known.inode == manifest.directory.inode else { throw KernelError.conflict }
        } else {
            guard let parentEntry = try await namespace.entry(nativeID: parent.id), parentEntry.matches(manifest.directory) else { throw KernelError.conflict }
        }
        let actual: NASInventoryEntry
        if requireUniquePresentation {
            guard let found = RebuildPresentationAlias.uniqueRemoteEntry(manifest.entries, remoteName: item.name) else { throw KernelError.conflict }
            actual = found
        } else {
            guard let found = manifest.entries.first(where: { $0.name == item.name }) else { throw KernelError.conflict }
            actual = found
        }
        if let version = try await ledger.objectVersion(item.id) {
            let known = version.record.observation
            guard !version.record.deleted, item.eTag == version.record.revision,
                  known.path == item.relativePath, known.kind == actual.kind,
                  known.device == actual.device, known.inode == actual.inode,
                  item.isFolder || (known.size == actual.size && known.mtime_ns == actual.mtime_ns && known.ctime_ns == actual.ctime_ns) else { throw KernelError.conflict }
        } else {
            guard item.eTag == entry.versionHint, entry.matchesInventory(actual) else { throw KernelError.conflict }
        }
    }

    func verifyReimportAbsence(parent: RemoteDriveItem, name: String) async throws -> NASDirectoryManifest {
        let manifest = try await NASDirectoryManifest.read(scope: profile.scope, client: profile.clientID, path: parent.relativePath, transport: client)
        if let version = try await ledger.objectVersion(parent.id) {
            guard version.record.observation.kind == "directory", version.record.observation.path == parent.relativePath,
                  version.record.observation.device == manifest.directory.device,
                  version.record.observation.inode == manifest.directory.inode else { throw KernelError.conflict }
        } else {
            guard let namespace, let entry = try await namespace.entry(nativeID: parent.id), entry.matches(manifest.directory) else { throw KernelError.conflict }
        }
        guard !manifest.entries.contains(where: { $0.name.precomposedStringWithCanonicalMapping.caseInsensitiveCompare(name.precomposedStringWithCanonicalMapping) == .orderedSame }) else { throw KernelError.conflict }
        return manifest
    }

    /// Background migration uses the same durable object operations as Finder,
    /// but never invents a native callback or system confirmation. The frozen
    /// plan merely selects candidates; each parent, local generation and NAS
    /// absence is observed again before admission.
    private func requireNewRebuildSource(_ observed: NASNativeIdentityObservation, isFolder: Bool,
                                         rootIdentity: String, localIdentity: String, generation: String,
                                         namespace: PreparedNamespaceStore) async throws -> String {
        guard let sourceID = observed.nativeID else { throw KernelError.notReady }
        let inCatalog = try await catalog.item(id: sourceID) != nil
        let inLedger = try await ledger.objectVersion(sourceID) != nil
        let inNamespace = try await namespace.entry(nativeID: sourceID) != nil
        guard RebuildSourceIdentity.permitsNewObject(status: observed.status, nativeID: sourceID,
            localIdentity: observed.local.identity, generation: isFolder ? observed.local.identity : observed.local.generation,
            rootIdentity: observed.local.rootIdentity, expectedLocalIdentity: localIdentity, expectedGeneration: generation,
            expectedRootIdentity: rootIdentity, alreadyKnown: inCatalog || inLedger || inNamespace) else { throw KernelError.conflict }
        return sourceID
    }

    /// Recheck the exact public system identity just before the first send or
    /// a replay that may mutate NAS. A committed server receipt can still be
    /// recovered without re-sending when the local file has since changed.
    private func verifyRebuildSourceBeforeSend(_ operation: KernelOperation) async throws {
        guard operation.id.hasPrefix("rebuild-local-"), let sourceID = operation.sourceNativeID,
              let root = observationRoot, let namespace, let plan = namespace.importPlan,
              let context = try await ledger.publicationContext(operationID: operation.id),
              let entry = try await plan.entry(path: context.relativePath), entry.mayCreateLocalOnly,
              let previous = entry.local, let identity = previous.identity else { throw KernelError.notReady }
        let folder = operation.action == .createDirectory
        guard folder || operation.action == .uploadNew,
              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID) == plan.rootIdentity else { throw KernelError.conflict }
        let path = RemoteDriveItem.presentationPath(relativePath: entry.path, isFolder: folder)
        let local = LocalInventory.inspect(root: root, relativePath: path)
        guard local.status == "present", local.presence == .materialized, local.rootIdentity == plan.rootIdentity,
              local.identity == identity, (folder ? local.identity : local.generation) == operation.generation,
              try await ledger.nativeIdentityOwner(rootIdentity: plan.rootIdentity, localIdentity: identity) == operation.objectID else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(local)
        let native = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: ledger.domainID)[0]
        if native.status == "identityUnassignedOrUnavailable" { throw RebuildSourceWait.systemIdentityUnavailable }
        let checked = try await requireNewRebuildSource(native, isFolder: folder, rootIdentity: plan.rootIdentity,
            localIdentity: identity, generation: operation.generation, namespace: namespace)
        guard checked == sourceID else { throw KernelError.conflict }
    }

    /// Recovery cannot inherit a callback's in-process source proof. A retry
    /// that could write to NAS must independently reobserve the exact system
    /// request identity and the unchanged source and remote original.
    private func verifyRebuildConflictBeforeSend(_ operation: KernelOperation) async throws {
        guard operation.id.hasPrefix("rebuild-conflict-"), let root = observationRoot,
              let namespace, let plan = namespace.importPlan,
              let context = try await ledger.publicationContext(operationID: operation.id), let conflict = context.rebuildConflict,
              conflict.epoch == namespace.epoch, conflict.planSHA256 == plan.sourceSHA256,
              conflict.rootIdentity == plan.rootIdentity, let entry = try await plan.entry(path: conflict.sourcePath),
              entry.mayMatchExisting, let previous = entry.local, previous.identity == conflict.localIdentity,
              previous.rootIdentity == conflict.rootIdentity, previous.presence == .materialized,
              let original = try await ledger.objectVersion(conflict.originalObjectID), !original.record.deleted,
              original.record.revision == conflict.originalRevision, original.record.observation.path == conflict.sourcePath,
              let originalState = try await catalog.kernelObject(itemID: conflict.originalObjectID),
              originalState.item.eTag == original.record.revision, originalState.remoteID == original.record.id,
              try await ledger.nativeIdentityOwner(rootIdentity: conflict.rootIdentity, localIdentity: conflict.localIdentity) == operation.objectID,
              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID) == conflict.rootIdentity else { throw KernelError.notReady }
        let local = LocalInventory.inspect(root: root, relativePath: conflict.sourcePath)
        guard local.status == "present", local.kind == .file, local.presence == .materialized,
              local.rootIdentity == conflict.rootIdentity, local.identity == conflict.localIdentity,
              local.generation == conflict.localGeneration else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(local)
        let native: NASNativeIdentityObservation
        do { native = try await NASNativeIdentityInventory.inspect(root: root, paths: [conflict.sourcePath], domainID: ledger.domainID)[0] }
        catch { if (error as? URLError)?.code == .timedOut { throw RebuildSourceWait.systemIdentityUnavailable }; throw error }
        guard native.status == "nativeIdentityObserved" else { throw RebuildSourceWait.systemIdentityUnavailable }
        guard native.nativeID == conflict.requestID,
              native.local.identity == conflict.localIdentity, native.local.generation == conflict.localGeneration,
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: original.record.id) == original.record,
              try await client.observeObject(scope: profile.scope, client: profile.clientID, path: conflict.sourcePath) == original.record.observation else { throw KernelError.notReady }
    }

    /// A callback completion may be interrupted before visibility is released.
    /// Recover only after File Provider itself reports the published identity;
    /// preparing or delivering a response alone is not system acceptance.
    private func recoverObservedRebuildClaim(_ operation: KernelOperation, entry: RebuildImportEntry,
                                             root: URL, rootIdentity: String, identity: String,
                                             namespace: PreparedNamespaceStore) async throws {
        guard operation.id.hasPrefix("rebuild-local-"), operation.sourceNativeID != nil,
              [.uploadNew, .createDirectory].contains(operation.action), let plan = namespace.importPlan,
              plan.rootIdentity == rootIdentity,
              try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: identity) == operation.objectID,
              try await ledger.hasObservedCreationCallback(operationID: operation.id),
              let head = try await ledger.objectState(operation.objectID), head.currentOperation == operation.id,
              head.remoteConfirmed, !head.pendingProjection,
              let version = try await ledger.objectVersion(operation.objectID), version.operationID == operation.id,
              version.localGeneration == operation.generation, !version.record.deleted,
              version.record.observation.path == entry.path,
              let request = try await ledger.boundObjectMutation(operationID: operation.id),
              let receipt = try await ledger.objectMutationReceipt(operationID: operation.id),
              receipt.object == version.record,
              let state = try await catalog.kernelObject(itemID: operation.objectID),
              state.operationID == operation.id, state.generation == operation.generation,
              state.item.eTag == version.record.revision, state.item.relativePath == entry.path,
              try await catalog.unclaimedRebuildItemIDs([operation.objectID]).contains(operation.objectID) else { throw KernelError.notReady }
        try receipt.validate(for: request)
        let folder = operation.action == .createDirectory
        let path = RemoteDriveItem.presentationPath(relativePath: entry.path, isFolder: folder)
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID) == rootIdentity else { throw KernelError.conflict }
        let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: ledger.domainID)[0]
        guard observed.local.presence == .materialized,
              RebuildSourceIdentity.permitsClaim(status: observed.status, nativeID: observed.nativeID,
                localIdentity: observed.local.identity, generation: folder ? observed.local.identity : observed.local.generation,
                rootIdentity: observed.local.rootIdentity, expectedNativeID: operation.objectID, expectedLocalIdentity: identity,
                expectedGeneration: operation.generation, expectedRootIdentity: rootIdentity) else { throw KernelError.notReady }
        let final = LocalInventory.inspect(root: root, relativePath: path)
        guard final.status == "present", final.rootIdentity == rootIdentity, final.identity == identity,
              (folder ? final.identity : final.generation) == operation.generation else { throw KernelError.conflict }
        if !folder { try await catalog.recordKernelObjectResponse(state, permit: permit) }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        try await catalog.claimRebuildItem(state.item, context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256),
                                           owner: owner, permit: permit, resident: folder ? nil : true)
    }

    private func stageRebuildLocalCandidate(_ entry: RebuildImportEntry, root: URL, rootIdentity: String) async throws {
        guard entry.mayCreateLocalOnly, let previous = entry.local,
              previous.rootIdentity == rootIdentity, let oldIdentity = previous.identity else { throw KernelError.notReady }
        // System trash is a separate namespace. Do not upload its contents as
        // new files beneath an unrelated, same-named NAS directory.
        if RebuildSourceIdentity.isSystemTrashPath(entry.path) { return }
        let isFolder = entry.action == "createLocalDirectoryCandidate"
        let name = (entry.path as NSString).lastPathComponent
        if NASUploadPolicy.keepsLocalOnly(name: name, isFolder: isFolder) { return }
        let sourcePath = RemoteDriveItem.presentationPath(relativePath: entry.path, isFolder: isFolder)
        let local = LocalInventory.inspect(root: root, relativePath: sourcePath)
        guard local.status == "present", local.rootIdentity == rootIdentity, local.identity == oldIdentity,
              local.kind == (isFolder ? .directory : .file),
              local.presence == .materialized,
              let generation = isFolder ? local.identity : local.generation else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(local)
        // A local inode and an absent NAS path do not prove a new logical
        // object: the system may already associate it with a moved item at a
        // different path. Unassigned identities and any known provider ID
        // stay held until an actual callback or explicit reconciliation.
        guard let namespace else { throw KernelError.notReady }
        let scope = await ledger.scopeID, domain = await ledger.domainID
        let source = Data((scope + "\0" + domain + "\0" + rootIdentity + "\0" + oldIdentity).utf8)
        let hash = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
        let objectID = "nas-rebuild-" + hash, operationID = "rebuild-local-" + hash
        if let owner = try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: oldIdentity) {
            guard owner == objectID else { throw KernelError.inFlight }
            if let state = try await ledger.objectState(owner), let operation = try await ledger.operation(state.currentOperation) {
                try await recoverObservedRebuildClaim(operation, entry: entry, root: root, rootIdentity: rootIdentity,
                                                       identity: oldIdentity, namespace: namespace)
            }
            return
        }
        let parentPath = (entry.path as NSString).deletingLastPathComponent
        guard let parent = try await catalog.item(relativePath: parentPath), parent.isFolder, !parent.isDeleted,
              try await catalog.item(relativePath: entry.path) == nil else { throw KernelError.notReady }
        if !parent.isRoot {
            guard try await catalog.unclaimedRebuildItemIDs([parent.id]).isEmpty else { throw KernelError.notReady }
        }
        guard let native = try await NASNativeIdentityInventory.inspect(root: root, paths: [sourcePath], domainID: domain).first else { throw KernelError.notReady }
        let sourceNativeID = try await requireNewRebuildSource(native, isFolder: isFolder, rootIdentity: rootIdentity,
            localIdentity: oldIdentity, generation: generation, namespace: namespace)
        if !parent.isRoot {
            let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [parent.fileProviderRelativePath], domainID: await ledger.domainID)[0]
            try KernelNativeIdentityCheck.requireMatch(status: observed.status, actual: observed.nativeID,
                expected: parent.id, mismatch: KernelCatalogError.parentChanged)
            guard observed.local.kind == .directory, observed.local.rootIdentity == rootIdentity else { throw KernelCatalogError.parentChanged }
        }
        try await ensureDirectoryBaseline(nativeID: parent.id, root: root)
        _ = try await verifyReimportAbsence(parent: parent, name: name)
        try await ledger.requireLegacyBaselineAccess(nativeID: objectID, path: entry.path)
        try await NASKernelNativeAdapter.verifyCreationNamespace(nativeID: objectID, parentID: parent.id, name: name, ledger: ledger, catalog: catalog)
        let payload: KernelNativePayload?
        if isFolder { payload = nil }
        else {
            let storage = captures
            let snapshot = try await LocalFileWork.run {
                try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: sourcePath, storage: storage, expectedRootIdentity: rootIdentity)
            }
            guard snapshot.sourceGeneration == generation else { throw KernelError.conflict }
            payload = try await NASKernelNativeAdapter.retain(snapshot, requestID: operationID, origin: .localObservation,
                                                               storage: captures, ledger: ledger)
        }
        let after = LocalInventory.inspect(root: root, relativePath: sourcePath)
        let nativeAfter = try await NASNativeIdentityInventory.inspect(root: root, paths: [sourcePath], domainID: domain)[0]
        let afterNativeID = try await requireNewRebuildSource(nativeAfter, isFolder: isFolder, rootIdentity: rootIdentity,
            localIdentity: oldIdentity, generation: generation, namespace: namespace)
        guard after.status == "present", after.rootIdentity == rootIdentity, after.identity == oldIdentity,
              (isFolder ? after.identity : after.generation) == generation,
              afterNativeID == sourceNativeID,
              let currentParent = try await catalog.item(id: parent.id), currentParent == parent,
              try await catalog.item(relativePath: entry.path) == nil else { throw KernelError.conflict }
        let operation = KernelOperation(id: operationID, objectID: objectID, generation: generation,
            action: isFolder ? .createDirectory : .uploadNew, parentID: parent.id, name: name,
            contentSHA256: payload?.sha256, captureID: payload?.captureID, sourceNativeID: sourceNativeID)
        _ = try await ledger.admitObjectMutation(operation, clientID: profile.clientID, requestAlias: operationID,
            payloadID: payload?.id, context: .init(relativePath: entry.path, byteCount: payload?.byteCount ?? 0, md5: payload?.md5),
            expectedCurrentOperationID: nil, nativeIdentity: .init(rootIdentity: rootIdentity, localIdentity: oldIdentity, nativeID: objectID))
    }

    private func drainRebuildLocal(root: URL) async throws {
        guard let namespace, let plan = namespace.importPlan else { return }
        struct AdmissionControl: Decodable { let mode: String; let path: String? }
        let controlURL = captures.deletingLastPathComponent().appendingPathComponent("rebuild-local-admission.json")
        let fd = Darwin.open(controlURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 { if errno == ENOENT { return }; throw KernelError.notReady }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= 4096 else { throw KernelError.unsafeDatabase }
        let control = try JSONDecoder().decode(AdmissionControl.self, from: handle.readToEnd() ?? Data())
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID)
        guard rootIdentity == plan.rootIdentity else { throw KernelError.wrongScope }
        let entries: [RebuildImportEntry]
        let context = RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256)
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        var cursor: String? = nil
        if control.mode == "selected", let path = control.path {
            guard let entry = try await plan.entry(path: path), entry.mayCreateLocalOnly else { throw KernelError.invalidInput }
            entries = [entry]
        } else if control.mode == "all", control.path == nil {
            let stored = try await catalog.rebuildLocalCandidateCursor(context: context, owner: owner, permit: permit)
            cursor = stored
            entries = try await plan.localCreationCandidates(afterPath: stored, limit: 4)
            if entries.isEmpty, !stored.isEmpty {
                _ = try await catalog.checkpointRebuildLocalCandidateCursor(context: context, owner: owner, permit: permit, expected: stored, next: "")
            }
        } else { throw KernelError.invalidInput }
        for entry in entries {
            try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
            do { try await stageRebuildLocalCandidate(entry, root: root, rootIdentity: rootIdentity) }
            catch is CancellationError { throw CancellationError() }
            catch {
                // Diagnostic only for an explicitly selected first candidate;
                // never include its path or produce per-file bulk log spam.
                if control.mode == "selected" {
                    let failure = error as NSError
                    let detail: String
                    if let value = error as? KernelError { detail = String(describing: value) }
                    else if let value = error as? KernelCatalogError { detail = String(describing: value) }
                    else if let value = error as? NASServiceError { detail = String(describing: value) }
                    else if let value = error as? LocalUploadCaptureError { detail = String(describing: value) }
                    else { detail = "other" }
                    NSLog("BinDrive rebuild selected admission held action=%@ error=%@ domain=%@ code=%ld", entry.action,
                          detail, failure.domain, failure.code)
                }
                // One held candidate never stops unrelated work.
            }
            if let expected = cursor {
                try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
                guard try await catalog.checkpointRebuildLocalCandidateCursor(context: context, owner: owner, permit: permit,
                    expected: expected, next: entry.path) else { return }
                cursor = entry.path
            }
        }
    }

    /// Visibility follows system acceptance, not invocation of the Finder
    /// completion. Each pass is bounded and one unresolved item never holds
    /// unrelated work. The committed intent survives app/extension restarts.
    private func drainRebuildConflictHandoffs(root: URL, committed: @Sendable (RemoteDriveItem) -> Void) async throws {
        let batch = try await ledger.committedRebuildConflicts(afterSequence: rebuildConflictCursor, limit: 4)
        rebuildConflictCursor = batch.last?.sequence ?? 0
        let now = Date()
        rebuildConflictRetryAfter = rebuildConflictRetryAfter.filter { $0.value > now }
        for work in batch {
            try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
            if rebuildConflictRetryAfter[work.operation.id] != nil { continue }
            do { if let item = try await finishRebuildConflictHandoff(work, root: root) { committed(item) } }
            catch is CancellationError { throw CancellationError() }
            catch { rebuildConflictRetryAfter[work.operation.id] = now.addingTimeInterval(30) }
        }
    }

    private func finishRebuildConflictHandoff(_ work: RebuildConflictWork, root: URL) async throws -> RemoteDriveItem? {
        guard let namespace, let plan = namespace.importPlan, let conflict = work.context.rebuildConflict,
              conflict.epoch == namespace.epoch, conflict.planSHA256 == plan.sourceSHA256,
              conflict.rootIdentity == plan.rootIdentity,
              let original = try await catalog.kernelObject(itemID: conflict.originalObjectID),
              let created = try await catalog.kernelObject(itemID: work.operation.objectID),
              original.item.parentID == work.operation.parentID, created.operationID == work.operation.id,
              created.item.relativePath == work.context.relativePath,
              let originalVersion = try await ledger.objectVersion(conflict.originalObjectID),
              let createdVersion = try await ledger.objectVersion(work.operation.objectID),
              originalVersion.record.revision == conflict.originalRevision, original.remoteID == originalVersion.record.id,
              createdVersion.operationID == work.operation.id, created.remoteID == createdVersion.record.id,
              let state = try await ledger.objectState(work.operation.objectID), state.currentOperation == work.operation.id,
              state.remoteConfirmed, !state.pendingProjection else { throw KernelError.notReady }
        try await requireCleanupClear(paths: [conflict.sourcePath, work.context.relativePath, original.item.relativePath, created.item.relativePath])
        let hidden = try await catalog.unclaimedRebuildItemIDs([original.item.id, created.item.id])
        if hidden.isEmpty { return nil }
        guard hidden == Set([original.item.id, created.item.id]),
              try await ledger.nativeIdentityOwner(rootIdentity: conflict.rootIdentity, localIdentity: conflict.localIdentity) == created.item.id,
              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID) == conflict.rootIdentity else { throw KernelError.conflict }
        let conflictPath = created.item.fileProviderRelativePath
        let native = try await NASNativeIdentityInventory.inspect(root: root, paths: [conflictPath], domainID: ledger.domainID)[0]
        let currentIdentity = native.local.identity
        guard native.status == "nativeIdentityObserved", native.nativeID == created.item.id,
              native.local.rootIdentity == conflict.rootIdentity, let currentIdentity,
              (currentIdentity == conflict.localIdentity || RebuildSourceIdentity.permitsZeroBirthParentRecheck(frozen: conflict.localIdentity, current: currentIdentity)),
              native.local.kind == .file, native.local.presence == .materialized, let generation = native.local.generation else { throw KernelError.notReady }
        try await verifyConflictOriginalLocal(original.item, root: root, rootIdentity: conflict.rootIdentity)
        guard
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: originalVersion.record.id) == originalVersion.record,
              try await client.observeObject(scope: profile.scope, client: profile.clientID, path: original.item.relativePath) == originalVersion.record.observation,
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: createdVersion.record.id) == createdVersion.record,
              try await client.observeObject(scope: profile.scope, client: profile.clientID, path: created.item.relativePath) == createdVersion.record.observation else { throw KernelError.notReady }
        let scope = profile.scope, storage = captures
        let snapshot = try await LocalFileWork.run {
            try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: conflictPath, storage: storage, expectedRootIdentity: conflict.rootIdentity)
        }
        let captured = try await NASKernelNativeAdapter.retain(snapshot, requestID: "conflict-handoff:" + conflict.requestID,
            origin: .localObservation, storage: storage, ledger: ledger)
        guard snapshot.sourceGeneration == generation, captured.sha256 == work.operation.contentSHA256,
              captured.md5 == work.context.md5, captured.byteCount == work.context.byteCount else { throw KernelError.conflict }
        let final = try await NASNativeIdentityInventory.inspect(root: root, paths: [conflictPath], domainID: ledger.domainID)[0]
        guard let committedSHA = work.operation.contentSHA256,
              RebuildSourceIdentity.permitsConflictHandoff(status: final.status, nativeID: final.nativeID, expectedNativeID: created.item.id,
                rootIdentity: final.local.rootIdentity, expectedRootIdentity: conflict.rootIdentity,
                frozenIdentity: conflict.localIdentity, currentIdentity: final.local.identity,
                observedSHA256: captured.sha256, committedSHA256: committedSHA),
              final.local.identity == currentIdentity, final.local.generation == generation,
              final.local.kind == .file, final.local.presence == .materialized else { throw KernelError.conflict }
        try await verifyConflictOriginalLocal(original.item, root: root, rootIdentity: conflict.rootIdentity)
        if currentIdentity != conflict.localIdentity {
            try await ledger.bindNativeIdentity(.init(rootIdentity: conflict.rootIdentity, localIdentity: currentIdentity, nativeID: created.item.id))
        }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        try await catalog.completeRebuildConflictHandoff(original: original, conflict: created,
            context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256), owner: owner, permit: permit,
            requestID: conflict.requestID, rootIdentity: conflict.rootIdentity, localIdentity: conflict.localIdentity)
        return original.item
    }

    /// A placeholder already owned by the original ID is as safe as an
    /// absent leaf. Any materialized or unidentified occupant remains held.
    private func verifyConflictOriginalLocal(_ original: RemoteDriveItem, root: URL, rootIdentity: String) async throws {
        let path = original.fileProviderRelativePath
        let local = LocalInventory.inspect(root: root, relativePath: path)
        guard local.rootIdentity == rootIdentity else { throw KernelError.conflict }
        if local.status == "absent" { return }
        guard local.status == "present", local.kind == .file, local.presence == .placeholder,
              let identity = local.identity, let generation = local.generation else { throw KernelError.notReady }
        let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: ledger.domainID)[0]
        guard observed.status == "nativeIdentityObserved", observed.nativeID == original.id,
              observed.local.rootIdentity == rootIdentity, observed.local.identity == identity,
              observed.local.generation == generation, observed.local.presence == .placeholder else { throw KernelError.conflict }
    }

    /// A real callback may arrive before or after an observed migration create.
    /// Join it only through the already-bound inode and exact protected bytes.
    func resumeObservedRebuildCreate(entry: RebuildImportEntry, local: LocalInventoryResult,
                                             proof: RebuildResolvedSource, contents: URL?, requestID: String, parentID: String,
                                             name: String, root: URL,
                                             correlationValid: @escaping @Sendable () -> Bool) async throws -> NASKernelReimportReady? {
        guard entry.mayCreateLocalOnly else { return nil }
        try requireNoHistoricalIdentityConflict(local)
        guard let rootIdentity = local.rootIdentity, let identity = local.identity,
              let owner = try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: identity),
              let state = try await ledger.objectState(owner), let operation = try await ledger.operation(state.currentOperation),
              operation.id.hasPrefix("rebuild-local-") else { return nil }
        // Once an observed create owns this local inode, failure to prove its
        // source identity must quarantine it; falling through could create a
        // second object for the same file.
        guard operation.objectID == owner, let sourceNativeID = operation.sourceNativeID, let namespace,
              operation.parentID == parentID, operation.name == name,
              let context = try await ledger.publicationContext(operationID: operation.id), context.relativePath == entry.path else { throw KernelError.conflict }
        let folder = operation.action == .createDirectory
        guard folder || operation.action == .uploadNew,
              local.kind == (folder ? .directory : .file), local.presence == .materialized,
              (folder ? local.identity : local.generation) == operation.generation else { throw KernelError.conflict }
        // The request ID and source URL were supplied by File Provider for
        // this callback. A forward URL-to-ID lookup here can wait for this
        // very callback to finish, so join only the exact ID captured before
        // background admission. An uncertain association stays unclaimed.
        guard requestID == sourceNativeID else { throw KernelError.conflict }
        let payload: KernelNativePayload?
        if folder {
            guard contents == nil else { throw KernelError.invalidInput }
            _ = try await ledger.attachObservedDirectoryCallback(rootIdentity: rootIdentity, localIdentity: identity, nativeID: owner,
                observedGeneration: operation.generation, parentID: parentID, name: name, relativePath: entry.path, requestID: requestID)
            payload = nil
        }
        else {
            guard let contents else { throw KernelError.notReady }
            let callback = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: requestID,
                root: root, storage: captures, ledger: ledger, permit: permit)
            let after = LocalInventory.inspect(root: root, relativePath: RemoteDriveItem.presentationPath(relativePath: entry.path, isFolder: false))
            guard after.status == "present", after.rootIdentity == rootIdentity, after.identity == identity,
                  after.generation == operation.generation else { throw KernelError.conflict }
            _ = try await ledger.attachObservedCreationCallback(rootIdentity: rootIdentity, localIdentity: identity, nativeID: owner,
                observedGeneration: operation.generation, parentID: parentID, name: name, relativePath: entry.path, callbackPayloadID: callback.id)
            payload = callback
        }
        // The system has already resolved this genuine callback's source.
        // Reuse that proof while the callback is alive: a new forward lookup
        // can itself wait for this callback, leaving both sides blocked.
        // The verifier never escapes into the background and is repeated by
        // the existing send and hidden-projection fences.
        let verifier: @Sendable () async throws -> Void = { [self] in
            try Task.checkCancellation()
            let current = LocalInventory.inspect(root: root, relativePath: entry.path)
            guard mayRun(), correlationValid(),
                  proof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: entry.path, current: current),
                  current.rootIdentity == rootIdentity, current.identity == identity,
                  (folder ? current.identity : current.generation) == operation.generation,
                  try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: identity) == owner,
                  let head = try await ledger.objectState(owner), head.currentOperation == operation.id,
                  correlationValid() else { throw KernelError.notReady }
            if proof.documentIDRequiresCorrelation {
                guard let refreshed = try await resolveApprovedOrphanDocument(requestID: requestID, parentID: parentID,
                    root: root, allowExisting: true, hasContents: contents != nil),
                      refreshed.documentIDRequiresCorrelation,
                      refreshed.matches(requestID: requestID, parentID: parentID, root: root, relativePath: entry.path, current: current),
                      correlationValid() else { throw KernelError.notReady }
            }
            try Task.checkCancellation()
        }
        try await verifier()
        if try await ledger.operationState(operation.id) != "committed" {
            try await writableHealth()
            if let awakened = try await ledger.claimForObservedSourceCallback(owner: processOwner, operationID: operation.id,
                requestID: requestID, rootIdentity: rootIdentity, localIdentity: identity) {
                try await execute(awakened.lease, recovery: awakened.recovery, committed: { _ in }, directSourceProof: verifier)
            } else if let recovery = try await ledger.claimUncertain(owner: processOwner, operationID: operation.id) {
                try await execute(recovery, recovery: true, committed: { _ in }, directSourceProof: verifier)
            } else if let ready = try await ledger.claim(owner: processOwner, operationID: operation.id) {
                try await execute(ready, recovery: false, committed: { _ in }, directSourceProof: verifier)
            }
        }
        if try await ledger.operationState(operation.id) == "committed" {
            _ = try await projectObjectOperation(operation.id, directSourceProof: verifier)
        }
        guard let head = try await ledger.objectState(owner), head.currentOperation == operation.id,
              head.remoteConfirmed, !head.pendingProjection,
              let version = try await ledger.objectVersion(owner), version.operationID == operation.id,
              version.localGeneration == operation.generation, !version.record.deleted,
              version.record.observation.path == entry.path,
              let itemState = try await catalog.kernelObject(itemID: owner),
              itemState.operationID == operation.id, itemState.generation == operation.generation,
              itemState.item.eTag == version.record.revision,
              itemState.item.relativePath == entry.path else { throw KernelError.notReady }
        let item = itemState.item
        let final = LocalInventory.inspect(root: root, relativePath: RemoteDriveItem.presentationPath(relativePath: entry.path, isFolder: folder))
        guard final.status == "present", final.rootIdentity == rootIdentity, final.identity == identity,
              (folder ? final.identity : final.generation) == operation.generation else { throw KernelError.conflict }
        guard let plan = namespace.importPlan else { throw KernelError.notReady }
        let claim = NASKernelObservedRebuildClaim(item: item, context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256),
            root: root, rootIdentity: rootIdentity, identity: identity, generation: operation.generation, isFolder: folder)
        if let payload {
            let response = try await ledger.prepareNativeResponse(payloadID: payload.id, objectID: owner, observedGeneration: operation.generation)
            return .init(item: item, hasLocalBody: true, existing: nil, creation: .init(item: item, response: response), observedClaim: claim)
        }
        return .init(item: item, hasLocalBody: false, existing: nil, creation: nil, observedClaim: claim)
    }

    /// Preserve a genuinely different callback body as a separate conditional
    /// create. The original stays hidden until the system accepts the new ID
    /// and the two-item catalog handoff has been independently verified.
    func admitRebuildConflict(entry: RebuildImportEntry, local: LocalInventoryResult, proof: RebuildResolvedSource,
        payload: KernelNativePayload, candidate: RemoteDriveItem, original: KernelObjectVersion, parent: RemoteDriveItem,
        requestID: String, root: URL, correlationValid: @escaping @Sendable () -> Bool) async throws -> NASKernelReimportReady {
        guard let namespace, let plan = namespace.importPlan, entry.action == "preserveBoth",
              let previous = entry.local, previous.identity == local.identity, previous.rootIdentity == local.rootIdentity,
              previous.presence == .materialized, local.presence == .materialized, local.kind == .file,
              let identity = local.identity, let rootIdentity = local.rootIdentity, let generation = local.generation,
              rootIdentity == plan.rootIdentity, payload.origin == .nativeCallback, payload.requestID == requestID,
              payload.sha256 != original.record.observation.sha256,
              candidate.id == original.record.native_id, candidate.relativePath == entry.path,
              try await catalog.unclaimedRebuildItemIDs([candidate.id]).contains(candidate.id), correlationValid() else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(local)
        try await ledger.requireLegacyBaselineAccess(nativeID: candidate.id, path: entry.path)
        let name = try RebuildConflictName.make(originalName: candidate.name, scope: profile.scope, requestID: requestID)
        let target = [parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        let domain = await ledger.domainID
        let bytes = try JSONEncoder().encode([profile.scope, domain, rootIdentity, identity, requestID])
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let objectID = "nas-conflict-" + digest, operationID = "rebuild-conflict-" + digest
        let context = RebuildConflictContext(epoch: namespace.epoch, planSHA256: plan.sourceSHA256, rootIdentity: rootIdentity,
            localIdentity: identity, localGeneration: generation, sourcePath: entry.path, requestID: requestID,
            originalObjectID: candidate.id, originalRevision: original.record.revision)
        let operation = KernelOperation(id: operationID, objectID: objectID, generation: generation, action: .uploadNew,
            parentID: parent.id, name: name, contentSHA256: payload.sha256, captureID: payload.captureID)
        let verifier: @Sendable () async throws -> Void = { [self] in
            try Task.checkCancellation()
            let current = LocalInventory.inspect(root: root, relativePath: entry.path)
            guard mayRun(), correlationValid(), current.rootIdentity == rootIdentity, current.identity == identity,
                  current.generation == generation, current.presence == .materialized,
                  proof.matches(requestID: requestID, parentID: parent.id, root: root, relativePath: entry.path, current: current),
                  let head = try await ledger.objectVersion(candidate.id), head == original,
                  let state = try await catalog.kernelObject(itemID: candidate.id), state.item == candidate,
                  state.remoteID == original.record.id, state.item.eTag == original.record.revision,
                  try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: original.record.id) == original.record,
                  try await client.observeObject(scope: profile.scope, client: profile.clientID, path: entry.path) == original.record.observation,
                  correlationValid() else { throw KernelError.conflict }
            try await self.requireNoHistoricalIdentityConflict(current)
            if proof.documentIDRequiresCorrelation {
                guard let refreshed = try await self.resolveApprovedOrphanDocument(requestID: requestID, parentID: parent.id,
                    root: root, allowExisting: true, hasContents: true), refreshed.documentIDRequiresCorrelation,
                      refreshed.matches(requestID: requestID, parentID: parent.id, root: root, relativePath: entry.path, current: current),
                      correlationValid() else { throw KernelError.notReady }
            }
        }
        try await verifier()
        if try await ledger.operation(operationID) == nil {
            let localTarget = LocalInventory.inspect(root: root, relativePath: target)
            guard localTarget.status == "absent", localTarget.rootIdentity == rootIdentity else { throw KernelError.conflict }
            _ = try await verifyReimportAbsence(parent: parent, name: name)
        }
        _ = try await ledger.admitObjectMutation(operation, clientID: profile.clientID, requestAlias: "rebuild-conflict:" + digest,
            payloadID: payload.id, context: .init(relativePath: target, byteCount: payload.byteCount, md5: payload.md5, rebuildConflict: context),
            expectedCurrentOperationID: nil, nativeIdentity: .init(rootIdentity: rootIdentity, localIdentity: identity, nativeID: objectID))
        if try await ledger.operationState(operationID) != "committed" {
            try await writableHealth(); try await recoverOwners()
            if let awakened = try await ledger.claimForObservedSourceCallback(owner: processOwner, operationID: operationID,
                requestID: requestID, rootIdentity: rootIdentity, localIdentity: identity) {
                try await execute(awakened.lease, recovery: awakened.recovery, committed: { _ in }, directSourceProof: verifier)
            } else if let recovery = try await ledger.claimUncertain(owner: processOwner, operationID: operationID) {
                try await execute(recovery, recovery: true, committed: { _ in }, directSourceProof: verifier)
            } else if let ready = try await ledger.claim(owner: processOwner, operationID: operationID) {
                try await execute(ready, recovery: false, committed: { _ in }, directSourceProof: verifier)
            }
        }
        let item = try await projectObjectOperation(operationID, directSourceProof: verifier)
        try await verifier()
        let response = try await ledger.prepareNativeResponse(payloadID: payload.id, objectID: objectID, observedGeneration: generation)
        return .init(item: item, hasLocalBody: true, existing: nil, creation: .init(item: item, response: response))
    }

    /// Bind a genuine Finder create to frozen local identity and two matching
    /// protected bodies. The durable operation uses the existing rebuild
    /// replay guards: background recovery never inherits this callback's
    /// in-process correlation and must independently reobserve system identity.
    private func admitCorroboratedRebuildFile(entry: RebuildImportEntry, local: LocalInventoryResult,
                                             proof: RebuildResolvedSource, contents: URL, requestID: String,
                                             parentID: String, name: String, root: URL,
                                             correlationValid: @escaping @Sendable () -> Bool) async throws -> NASKernelReimportReady {
        try requireNoHistoricalIdentityConflict(local)
        guard entry.action == "uploadLocalOnlyCandidate", proof.documentIDRequiresCorrelation,
              let namespace, let plan = namespace.importPlan, let identity = local.identity,
              let rootIdentity = local.rootIdentity, rootIdentity == plan.rootIdentity,
              let generation = local.generation, local.presence == .materialized,
              correlationValid() else { throw KernelError.notReady }
        let scope = await ledger.scopeID, domain = await ledger.domainID
        let evidence = Data((scope + "\0" + domain + "\0" + rootIdentity + "\0" + identity).utf8)
        let hash = SHA256.hash(data: evidence).map { String(format: "%02x", $0) }.joined()
        let objectID = "nas-rebuild-" + hash, operationID = "rebuild-local-" + hash
        let verifier: @Sendable () async throws -> Void = { [self] in
            try Task.checkCancellation()
            guard correlationValid(), let refreshed = try await resolveApprovedOrphanDocument(requestID: requestID,
                parentID: parentID, root: root, allowExisting: true, hasContents: true),
                  refreshed.documentIDRequiresCorrelation, refreshed.local.path == entry.path,
                  refreshed.local.rootIdentity == rootIdentity, refreshed.local.identity == identity,
                  refreshed.local.generation == generation, correlationValid() else { throw KernelError.notReady }
            try Task.checkCancellation()
        }
        try await verifier()
        let (staged, observed, after) = try await NASKernelNativeAdapter.protectMatchingReimportEvidence(contents: contents,
            requestID: requestID, root: root, relativePath: entry.path, local: local, storage: captures, ledger: ledger, permit: permit)
        guard after.identity == identity, after.generation == generation else { throw KernelError.conflict }
        try await verifier()
        if try await ledger.operation(operationID) == nil {
            guard try await catalog.item(id: requestID) == nil, try await ledger.objectVersion(requestID) == nil,
                  try await namespace.entry(nativeID: requestID) == nil,
                  let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted else { throw KernelError.conflict }
            try await ensureDirectoryBaseline(nativeID: parentID, root: root)
            _ = try await verifyReimportAbsence(parent: parent, name: name)
            try await ledger.requireLegacyBaselineAccess(nativeID: objectID, path: entry.path)
            try await NASKernelNativeAdapter.verifyCreationNamespace(nativeID: objectID, parentID: parentID, name: name, ledger: ledger, catalog: catalog)
        }
        try await verifier()
        let operation = KernelOperation(id: operationID, objectID: objectID, generation: generation, action: .uploadNew,
            parentID: parentID, name: name, contentSHA256: observed.sha256, captureID: observed.captureID, sourceNativeID: requestID)
        _ = try await ledger.admitObjectMutation(operation, clientID: profile.clientID, requestAlias: operationID,
            payloadID: observed.id, context: .init(relativePath: entry.path, byteCount: observed.byteCount, md5: observed.md5),
            expectedCurrentOperationID: nil, nativeIdentity: .init(rootIdentity: rootIdentity, localIdentity: identity, nativeID: objectID))
        _ = try await ledger.attachObservedCreationCallback(rootIdentity: rootIdentity, localIdentity: identity, nativeID: objectID,
            observedGeneration: generation, parentID: parentID, name: name, relativePath: entry.path, callbackPayloadID: staged.id)
        try await verifier()
        if try await ledger.operationState(operationID) != "committed" {
            try await writableHealth()
            if let awakened = try await ledger.claimForObservedSourceCallback(owner: processOwner, operationID: operationID,
                requestID: requestID, rootIdentity: rootIdentity, localIdentity: identity) {
                try await execute(awakened.lease, recovery: awakened.recovery, committed: { _ in }, directSourceProof: verifier)
            } else if let recovery = try await ledger.claimUncertain(owner: processOwner, operationID: operationID) {
                try await execute(recovery, recovery: true, committed: { _ in }, directSourceProof: verifier)
            } else if let ready = try await ledger.claim(owner: processOwner, operationID: operationID) {
                try await execute(ready, recovery: false, committed: { _ in }, directSourceProof: verifier)
            }
        }
        let item = try await projectObjectOperation(operationID, directSourceProof: verifier)
        let response = try await ledger.prepareNativeResponse(payloadID: staged.id, objectID: objectID, observedGeneration: generation)
        let claim = NASKernelObservedRebuildClaim(item: item, context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256),
            root: root, rootIdentity: rootIdentity, identity: identity, generation: generation, isFolder: false)
        return .init(item: item, hasLocalBody: true, existing: nil, creation: .init(item: item, response: response), observedClaim: claim)
    }

    /// Avoid a system round-trip for every unclaimed placeholder. Existing
    /// claims and changed inodes need the extra candidate URL proof; a race
    /// after this hint is still rejected by the actual callback checks.
    public func requiresReimportCandidateURL(parentID: String, name: String, root: URL) async throws -> Bool {
        guard let plan = namespace?.importPlan,
              let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted,
              let candidate = try await catalog.item(parentID: parentID, name: name) else { return false }
        if try await catalog.unclaimedRebuildItemIDs([candidate.id]).isEmpty { return true }
        let path = [parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        guard let previous = try await plan.entry(path: path)?.local else { return false }
        let current = LocalInventory.inspect(root: root, relativePath: path)
        return current.identity != previous.identity
    }

    private func verifiedReimportParent(parentID: String, root: URL, namespace: PreparedNamespaceStore,
                                        plan: RebuildImportPlan) async throws -> (RemoteDriveItem, String, LocalFileMetadata)? {
        guard let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted else { Self.orphanLog.notice("miss parent"); return nil }
        let rootMetadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: "")
        let parentPath = parent.isRoot ? "" : parent.relativePath
        let parentMetadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: parentPath)
        guard rootMetadata.identity == plan.rootIdentity, parentMetadata.kind == .directory, !parentMetadata.isDataless else { Self.orphanLog.notice("miss rootOrParentState"); return nil }
        if parent.isRoot { guard parentMetadata.identity == plan.rootIdentity else { Self.orphanLog.notice("miss rootBinding"); return nil } }
        else {
            let owner = try await ledger.nativeIdentityOwner(rootIdentity: plan.rootIdentity, localIdentity: parentMetadata.identity)
            if owner != parentID {
                let pathHash = SHA256.hash(data: Data(parentPath.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
                guard owner == nil else { Self.orphanLog.notice("miss parentBinding owner=different pathHash=\(pathHash, privacy: .public)"); return nil }
                // A claimed parent can predate native identity binding. Never
                // infer it from the path alone: require the frozen inode and
                // an independent, current public File Provider identity.
                guard let parentEntry = try await plan.entry(path: parentPath),
                      let previous = parentEntry.local, previous.kind == .directory,
                      let previousIdentity = previous.identity,
                      (previousIdentity == parentMetadata.identity || RebuildSourceIdentity.permitsZeroBirthParentRecheck(frozen: previousIdentity, current: parentMetadata.identity)),
                      previous.rootIdentity == plan.rootIdentity,
                      try await catalog.isClaimedRebuildItem(id: parentID, epoch: namespace.epoch, path: parentPath) else {
                    Self.orphanLog.notice("miss parentBinding owner=missing pathHash=\(pathHash, privacy: .public)"); return nil
                }
                let domain = await ledger.domainID
                let parentKey = NativeIdentityQueryCoordinator.Key(rootPath: root.standardizedFileURL.path, parentPath: parentPath,
                    parentIdentity: parentMetadata.identity, domain: domain)
                let verified = try await Self.parentIdentityResolver.resolve(key: parentKey, url: root.appendingPathComponent(parentPath))
                guard verified.item == parentID, verified.domain == domain,
                      try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == plan.rootIdentity,
                      RebuildDirectoryIdentity.matches(parentMetadata, try LocalUploadSnapshotter.metadata(root: root, relativePath: parentPath)) else {
                    Self.orphanLog.notice("miss publicParentIdentity pathHash=\(pathHash, privacy: .public)"); return nil
                }
            }
        }
        return (parent, parentPath, parentMetadata)
    }

    /// Bounded compatibility lookup for frozen files. Existing files require
    /// a caller-verified system correlation and still pass content/NAS checks.
    public func resolveApprovedOrphanDocument(requestID: String, parentID: String, root: URL,
                                              allowExisting: Bool = false, hasContents: Bool = false) async throws -> RebuildResolvedSource? {
        guard mayRun() else { Self.orphanLog.notice("miss paused"); return nil }
        guard let documentID = RebuildSourceIdentity.temporaryDocumentID(requestID) else { Self.orphanLog.notice("miss requestFormat"); return nil }
        guard let namespace, let plan = namespace.importPlan,
              let (_, parentPath, parentMetadata) = try await verifiedReimportParent(parentID: parentID, root: root, namespace: namespace, plan: plan) else { return nil }
        try plan.requireCleanupSnapshot()
        let key = RebuildOrphanDocumentIndex.Key(rootPath: root.standardizedFileURL.path, rootIdentity: plan.rootIdentity,
            parentID: parentID, parentPath: parentPath, parentIdentity: parentMetadata.identity, epoch: namespace.epoch, planHash: plan.sourceSHA256,
            includeExisting: allowExisting)
        guard let path = try await Self.orphanDocumentIndex.lookup(documentID, key: key, root: root, parent: parentMetadata, plan: plan, mayRun: mayRun) else { Self.orphanLog.notice("miss noUniqueApprovedDocument"); return nil }
        try await requireCleanupClear(paths: [path])
        guard mayRun(), try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == plan.rootIdentity,
              RebuildDirectoryIdentity.matches(parentMetadata, try LocalUploadSnapshotter.metadata(root: root, relativePath: parentPath)),
              let directEntry = try await plan.entry(path: path) else { Self.orphanLog.notice("miss changedParentOrPlan"); return nil }
        let entry: RebuildImportEntry
        if directEntry.action == "holdNameOrPresentationCollision" {
            let prefix = parentPath.isEmpty ? "" : parentPath + "/"
            guard allowExisting, !hasContents, path.hasPrefix(prefix),
                  let alias = try await plan.placeholderPresentationAlias(parentPath: parentPath, sourceName: String(path.dropFirst(prefix.count))),
                  Data(alias.sourcePath.utf8) == Data(path.utf8) else { return nil }
            entry = alias.remoteEntry
        } else { entry = directEntry }
        guard let previous = entry.local else { return nil }
        let current = LocalInventory.inspect(root: root, relativePath: path)
        let allowedOrphan = entry.action == "recoverLocalPlaceholderWithoutNAS" && !hasContents && current.presence == .placeholder
        let allowedExisting = allowExisting && entry.action == "preserveBoth" &&
            ((hasContents && current.presence == .materialized) || (!hasContents && current.presence == .placeholder))
        let allowedLocalOnly = allowExisting && entry.action == "uploadLocalOnlyCandidate" && hasContents && current.presence == .materialized
        guard allowedOrphan || allowedExisting || allowedLocalOnly, current.status == "present", current.kind == .file, current.presence == previous.presence,
              current.rootIdentity == plan.rootIdentity, current.identity == previous.identity else { Self.orphanLog.notice("miss changedLocal"); return nil }
        let metadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: path)
        guard metadata.kind == .file, metadata.isDataless == (current.presence == .placeholder), metadata.identity == current.identity, metadata.generation == current.generation,
              try LocalUploadSnapshotter.documentIdentifier(root: root, relativePath: path, expected: metadata) == documentID else { Self.orphanLog.notice("miss changedDocumentID"); return nil }
        let proof = RebuildResolvedSource(requestID: requestID, parentID: parentID, root: root, parentRelativePath: parentPath,
            sourceURL: root.appendingPathComponent(path), verifiedDocumentID: documentID, documentIDRequiresCorrelation: allowedExisting || allowedLocalOnly)
        guard let proof, proof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: path, current: current) else { Self.orphanLog.notice("miss proof"); return nil }
        return proof
    }

    /// Resolve a reviewed dataless child when the system's temporary parent
    /// has not been adopted. Both temporary-ID formats must already have been
    /// independently corroborated against other system-provided URLs. This is
    /// only source evidence; the recovery transaction performs NAS checks.
    public func resolveApprovedOrphanInMissingParent(requestID: String, parentID: String, root: URL,
                                                    correlationValid: @escaping @Sendable () -> Bool) async throws -> RebuildResolvedSource? {
        guard mayRun(), correlationValid(), let documentID = RebuildSourceIdentity.temporaryDocumentID(requestID),
              let parentInode = RebuildSourceIdentity.temporaryDirectoryFileID(parentID),
              let namespace, let plan = namespace.importPlan,
              try await catalog.item(id: parentID) == nil, try await ledger.objectState(parentID) == nil,
              try await ledger.objectVersion(parentID) == nil, try await namespace.entry(nativeID: parentID) == nil,
              let parentURL = LocalInventory.directoryURL(root: root, expectedRootIdentity: plan.rootIdentity, inode: parentInode) else { return nil }
        try plan.requireCleanupSnapshot()
        let rootPath = root.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let folderPath = parentURL.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        guard folderPath.hasPrefix(rootPath + "/") else { return nil }
        let parentPath = String(folderPath.dropFirst(rootPath.count + 1))
        guard let parentEntry = try await plan.entry(path: parentPath), parentEntry.action == "createLocalDirectoryCandidate",
              let frozen = parentEntry.local, frozen.kind == .directory, frozen.presence == .materialized,
              frozen.rootIdentity == plan.rootIdentity, let frozenIdentity = frozen.identity else { return nil }
        let parent = try LocalUploadSnapshotter.metadata(root: root, relativePath: parentPath)
        guard parent.kind == .directory, !parent.isDataless,
              parent.identity == frozenIdentity || RebuildSourceIdentity.permitsZeroBirthParentRecheck(frozen: frozenIdentity, current: parent.identity),
              RebuildSourceIdentity.inode(fromLocalIdentity: parent.identity) == parentInode else { return nil }
        let key = RebuildOrphanDocumentIndex.Key(rootPath: root.standardizedFileURL.path, rootIdentity: plan.rootIdentity,
            parentID: parentID, parentPath: parentPath, parentIdentity: parent.identity, epoch: namespace.epoch,
            planHash: plan.sourceSHA256, includeExisting: false)
        guard let path = try await Self.orphanDocumentIndex.lookup(documentID, key: key, root: root, parent: parent, plan: plan, mayRun: mayRun),
              let entry = try await plan.entry(path: path), entry.action == "recoverLocalPlaceholderWithoutNAS",
              let previous = entry.local, previous.kind == .file, previous.presence == .placeholder,
              previous.rootIdentity == plan.rootIdentity, let identity = previous.identity else { return nil }
        try await requireCleanupClear(paths: [path])
        let current = LocalInventory.inspect(root: root, relativePath: path)
        guard current.status == "present", current.kind == .file, current.presence == .placeholder,
              current.rootIdentity == plan.rootIdentity, current.identity == identity,
              try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == plan.rootIdentity,
              RebuildDirectoryIdentity.matches(parent, try LocalUploadSnapshotter.metadata(root: root, relativePath: parentPath)),
              correlationValid(), let proof = RebuildResolvedSource(requestID: requestID, parentID: parentID, root: root,
                parentRelativePath: parentPath, sourceURL: root.appendingPathComponent(path), verifiedDocumentID: documentID,
                documentIDRequiresCorrelation: true),
              proof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: path, current: current) else { return nil }
        return proof
    }

    /// Archive a genuine nil-content import only after proving the missing
    /// parent from its authenticated, physically bound NAS ancestor. The
    /// caller still owns the real File Provider completion; no ACK is forged.
    public func recoverApprovedOrphanInMissingParent(sourceProof: RebuildResolvedSource, requestID: String, parentID: String,
                                                      root: URL, backingStoreIdentity: Data?, tagData: Data?,
                                                      correlationValid: @escaping @Sendable () -> Bool) async throws {
        guard mayRun(), correlationValid(), sourceProof.verifiedDocumentID != nil, sourceProof.documentIDRequiresCorrelation,
              let namespace, let plan = namespace.importPlan,
              let entry = try await plan.entry(path: sourceProof.local.path), entry.action == "recoverLocalPlaceholderWithoutNAS",
              let previous = entry.local, previous.kind == .file, previous.presence == .placeholder,
              previous.rootIdentity == plan.rootIdentity, let identity = previous.identity,
              try await catalog.item(id: parentID) == nil, try await ledger.objectState(parentID) == nil,
              try await ledger.objectVersion(parentID) == nil, try await namespace.entry(nativeID: parentID) == nil else { throw KernelError.notReady }
        try plan.requireCleanupSnapshot()
        try await requireCleanupClear(paths: [entry.path])
        let scope = await ledger.scopeID, domain = await ledger.domainID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        let data = try Data(contentsOf: namespace.reimportMarker)
        guard data.count <= 16_384 else { throw KernelError.invalidInput }
        let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: data)
        try marker.validate(epoch: namespace.epoch, scope: scope, domain: domain, rootIdentity: rootIdentity,
            namespaceSHA256: namespace.sourceSHA256, reconciliationSHA256: plan.sourceSHA256, backingStoreIdentity: backingStoreIdentity)
        guard rootIdentity == plan.rootIdentity, let listSHA = marker.recoveryListSHA256,
              let archiveSHA = marker.recoveryArchiveSHA256 else { throw KernelError.notReady }
        let local = LocalInventory.inspect(root: root, relativePath: entry.path)
        guard local.status == "present", local.kind == .file, local.presence == .placeholder,
              local.rootIdentity == rootIdentity, local.identity == identity,
              sourceProof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: entry.path, current: local) else { throw KernelError.conflict }
        let missingParentPath = (entry.path as NSString).deletingLastPathComponent
        let ancestorPath = (missingParentPath as NSString).deletingLastPathComponent
        guard let ancestor = try await catalog.item(relativePath: ancestorPath), ancestor.isFolder, !ancestor.isDeleted,
              ancestor.relativePath.utf8.elementsEqual(ancestorPath.utf8) else { throw KernelError.notReady }
        if !ancestor.isRoot {
            guard try await catalog.isClaimedRebuildItem(id: ancestor.id, epoch: namespace.epoch, path: ancestorPath) else { throw KernelError.notReady }
        }
        let record: NASObjectRecord
        if let version = try await ledger.objectVersion(ancestor.id) {
            guard !version.record.deleted, version.record.native_id == ancestor.id,
                  ancestor.eTag == version.record.revision else { throw KernelError.conflict }
            record = version.record
        } else {
            guard let prepared = try await namespace.entry(nativeID: ancestor.id),
                  prepared.path.utf8.elementsEqual(ancestorPath.utf8), prepared.kind == "directory",
                  ancestor.eTag == prepared.versionHint, let reference = prepared.nasReference, !reference.deleted else { throw KernelError.notReady }
            record = reference
        }
        try record.validateReference(scope: profile.scope, client: profile.clientID, objectID: record.id)
        guard record.native_id == ancestor.id, record.observation.path.utf8.elementsEqual(ancestorPath.utf8),
              let proof = try await NASKernelRecoveryAncestor.read(targetPath: entry.path, ancestor: record.observation,
                  scope: profile.scope, clientID: profile.clientID, transport: client),
              proof.missingComponent.precomposedStringWithCanonicalMapping == (missingParentPath as NSString).lastPathComponent.precomposedStringWithCanonicalMapping else { throw KernelError.conflict }
        guard mayRun(), correlationValid(), try await catalog.item(id: ancestor.id) == ancestor,
              try await catalog.rebuildCatalogContext() == RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256),
              let refreshed = try await resolveApprovedOrphanInMissingParent(requestID: requestID, parentID: parentID, root: root,
                  correlationValid: correlationValid),
              refreshed.local.path == entry.path, refreshed.local.identity == local.identity, refreshed.local.generation == local.generation else { throw KernelError.conflict }
        let recovery = try RebuildRecoveryStore(url: namespace.reimportMarker.deletingLastPathComponent().appendingPathComponent("rebuild-recovery.sqlite"),
            scope: profile.scope, domain: domain, epoch: namespace.epoch, rootIdentity: rootIdentity,
            sourceSHA256: plan.sourceSHA256, reviewSHA256: listSHA, archiveSHA256: archiveSHA)
        try await recovery.record(.init(requestID: requestID, local: refreshed.local, nasDirectorySnapshot: proof.snapshot,
                                        tagData: tagData, ancestorProof: proof))
        guard mayRun(), correlationValid(),
              sourceProof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: entry.path,
                                  current: LocalInventory.inspect(root: root, relativePath: entry.path)) else { throw KernelError.conflict }
    }

    /// This only resolves a candidate for an actual mayAlreadyExist directory
    /// callback. It never creates a NAS object or independently claims a row.
    public func resolveApprovedExistingDirectory(requestID: String, parentID: String, expectedName: String,
                                                  root: URL) async throws -> RebuildResolvedSource? {
        guard mayRun(), let fileID = RebuildSourceIdentity.temporaryDirectoryFileID(requestID),
              let namespace, let plan = namespace.importPlan,
              let (_, parentPath, parentMetadata) = try await verifiedReimportParent(parentID: parentID, root: root, namespace: namespace, plan: plan),
              let url = LocalInventory.directoryURL(root: root, expectedRootIdentity: plan.rootIdentity, inode: fileID),
              let name = RebuildSourceIdentity.callbackSourceName(root: root, parentRelativePath: parentPath, source: url),
              name.precomposedStringWithCanonicalMapping == expectedName.precomposedStringWithCanonicalMapping else { return nil }
        let path = [parentPath, name].filter { !$0.isEmpty }.joined(separator: "/")
        guard let entry = try await plan.entry(path: path), entry.action == "preserveBoth",
              let previous = entry.local, previous.kind == .directory, previous.presence == .materialized,
              let candidate = try await catalog.item(parentID: parentID, name: name), candidate.isFolder, !candidate.isDeleted,
              candidate.relativePath == path, candidate.availabilityPolicy.rawValue == entry.policy,
              try await catalog.unclaimedRebuildItemIDs([candidate.id]).contains(candidate.id) else { return nil }
        let current = LocalInventory.inspect(root: root, relativePath: path)
        guard current.status == "present", current.kind == .directory, current.presence == .materialized,
              current.rootIdentity == plan.rootIdentity, current.identity == previous.identity,
              RebuildDirectoryIdentity.matches(parentMetadata, try LocalUploadSnapshotter.metadata(root: root, relativePath: parentPath)),
              let proof = RebuildResolvedSource(requestID: requestID, parentID: parentID, root: root,
                  parentRelativePath: parentPath, sourceURL: url, verifiedDirectoryFileID: fileID),
              proof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: path, current: current) else { return nil }
        return proof
    }

    /// A missing catalog row is not proof that a previously known remote
    /// parent was deleted. Keep such identities pending until projection.
    public func isKnownRebuildParent(_ parentID: String) async throws -> Bool {
        guard let namespace else { return true }
        if try await namespace.entry(nativeID: parentID) != nil { return true }
        if try await ledger.objectState(parentID) != nil { return true }
        return try await ledger.objectVersion(parentID) != nil
    }

    public func reimportCallback(contents: URL?, sourceURL: URL, sourceProof: RebuildResolvedSource, existingCandidateURL: URL?, requestID: String, parentID: String, name: String,
                                 isFolder: Bool, root: URL, backingStoreIdentity: Data?, allowMissingPlaceholderRemoval: Bool,
                                 tagData: Data? = nil, isDocumentCorrelationValid: @escaping @Sendable () -> Bool = { false },
                                 isDirectoryCorrelationValid: @escaping @Sendable () -> Bool = { false }) async throws -> NASKernelReimportReady {
        guard let namespace, let plan = namespace.importPlan,
              let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted,
              !name.isEmpty, !name.contains("/"), !name.contains("\0"), ![".", ".."].contains(name) else { throw KernelError.notReady }
        try plan.requireCleanupSnapshot()
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: await ledger.domainID)
        let data = try Data(contentsOf: namespace.reimportMarker)
        guard data.count <= 16_384 else { throw KernelError.invalidInput }
        let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: data)
        try await marker.validate(epoch: namespace.epoch, scope: ledger.scopeID, domain: ledger.domainID,
            rootIdentity: rootIdentity, namespaceSHA256: namespace.sourceSHA256,
            reconciliationSHA256: plan.sourceSHA256, backingStoreIdentity: backingStoreIdentity)
        guard rootIdentity == plan.rootIdentity else { throw KernelError.wrongScope }
        let sourcePath = [parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        guard try await !plan.isCleanupHeld(path: sourcePath) else { throw KernelError.notReady }
        let directPlan = try await plan.entry(path: sourcePath)
        var presentationAlias: RebuildPresentationAlias?
        var presentationCandidate: RemoteDriveItem?
        if directPlan?.action == "holdNameOrPresentationCollision", !isFolder, contents == nil, allowMissingPlaceholderRemoval,
           let alias = try await plan.placeholderPresentationAlias(parentPath: parent.relativePath, sourceName: name) {
            let parentReady = parent.isRoot ? true : try await catalog.isClaimedRebuildItem(id: parent.id, epoch: namespace.epoch, path: parent.relativePath)
            guard parentReady,
                  let candidate = try await catalog.item(parentID: parent.id, name: (alias.remoteEntry.path as NSString).lastPathComponent),
                  Data(candidate.relativePath.utf8) == Data(alias.remoteEntry.path.utf8), !candidate.isFolder,
                  try await catalog.unclaimedRebuildItemIDs([candidate.id]).contains(candidate.id) else { throw KernelError.conflict }
            presentationAlias = alias; presentationCandidate = candidate
        }
        let path = presentationAlias?.remoteEntry.path ?? sourcePath
        // A `.pkgf` NAS object is presented as `.pkgf.tar`; all native
        // identity and generation checks must use the actual local URL while
        // catalog and NAS operations retain the original remote path.
        let localPath = presentationAlias == nil ? path : sourcePath
        // Reimport under the local system trash must not claim, upload, or
        // reject-as-nil against a separate NAS .Trash directory. The pending
        // item is kept until dedicated trash identity/recovery is available.
        guard !RebuildSourceIdentity.isSystemTrashPath(localPath) else { throw KernelError.notReady }
        guard RebuildSourceIdentity.matchesCallbackPath(root: root, source: sourceURL, relativePath: localPath) else { throw KernelError.conflict }
        let planned = presentationAlias?.remoteEntry ?? directPlan
        let local = LocalInventory.inspect(root: root, relativePath: localPath)
        if planned?.mayCreateLocalOnly == true { try requireNoHistoricalIdentityConflict(local) }
        guard sourceProof.sourceURL == sourceURL.standardizedFileURL,
              sourceProof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: localPath, current: local) else { throw KernelError.conflict }
        @Sendable func correlationValid() -> Bool {
            (!sourceProof.documentIDRequiresCorrelation || isDocumentCorrelationValid()) &&
                (sourceProof.verifiedDirectoryFileID == nil || isDirectoryCorrelationValid())
        }
        if let documentID = sourceProof.verifiedDocumentID {
            // Recheck the document ID and frozen physical identity. An orphan
            // still requires the approved archive and fresh NAS absence;
            // an existing file follows the protected-byte and NAS checks.
            guard !isFolder,
                  let entry = planned,
                  let previous = entry.local, previous.identity == local.identity,
                  previous.rootIdentity == local.rootIdentity, previous.presence == local.presence else { throw KernelError.conflict }
            guard RebuildSourceIdentity.permitsReviewedDocumentSource(action: entry.action, hasContents: contents != nil,
                presence: local.presence, allowMissingRemoval: allowMissingPlaceholderRemoval,
                requiresCorrelation: sourceProof.documentIDRequiresCorrelation) else { throw KernelError.conflict }
            guard !sourceProof.documentIDRequiresCorrelation || isDocumentCorrelationValid() else { throw KernelError.notReady }
            let metadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: localPath)
            guard metadata.kind == .file, metadata.isDataless == (local.presence == .placeholder), metadata.identity == local.identity,
                  metadata.generation == local.generation,
                  try LocalUploadSnapshotter.documentIdentifier(root: root, relativePath: localPath, expected: metadata) == documentID else { throw KernelError.conflict }
        }
        if let fileID = sourceProof.verifiedDirectoryFileID {
            guard allowMissingPlaceholderRemoval, isFolder, contents == nil, isDirectoryCorrelationValid(),
                  let entry = planned, entry.action == "preserveBoth", let previous = entry.local,
                  previous.kind == .directory, previous.presence == .materialized,
                  previous.rootIdentity == local.rootIdentity, previous.identity == local.identity,
                  local.presence == .materialized,
                  LocalInventory.directoryURL(root: root, expectedRootIdentity: rootIdentity, inode: fileID) == sourceURL.standardizedFileURL else { throw KernelError.conflict }
        }
        if local.status == "absent", local.rootIdentity == rootIdentity {
            var identities = try await namespace.identifiers(paths: [path]).map(\.id)
            identities.append(try await NASKernelNativeAdapter.creationObjectID(scope: ledger.scopeID, domain: ledger.domainID, requestID: requestID))
            for identity in Set(identities) {
                if try await finishDeletedReimport(contents: contents, requestID: requestID, nativeID: identity, path: path, isFolder: isFolder, root: root) {
                    return .init(item: nil, hasLocalBody: false, existing: nil, creation: nil)
                }
            }
        }
        guard local.status == "present", local.rootIdentity == rootIdentity,
              local.kind == (isFolder ? .directory : .file) else { throw KernelError.conflict }
        if planned == nil {
            // A file can be created after the final directory observation and
            // before Apple's import traversal reaches it. Admit that new local
            // body only after current, complete remote absence; unreviewed
            // dataless items never enter the nil-disposition branch.
            guard isFolder || (contents != nil && local.presence == .materialized) else { throw KernelError.notReady }
            let replay = try await NASKernelNativeAdapter.hasCreationIntent(requestID: requestID, parentID: parentID,
                name: name, isFolder: isFolder, ledger: ledger, catalog: catalog)
            if !replay { _ = try await verifyReimportAbsence(parent: parent, name: name) }
            let after = LocalInventory.inspect(root: root, relativePath: localPath)
            guard after.status == "present", after.rootIdentity == rootIdentity, after.identity == local.identity,
                  after.presence == local.presence, isFolder || after.generation == local.generation else { throw KernelError.conflict }
            if isFolder {
                guard contents == nil else { throw KernelError.invalidInput }
                let row = try await createCallbackDirectory(requestID: requestID, parentID: parentID, name: name, root: root)
                return .init(item: row, hasLocalBody: false, existing: nil, creation: nil)
            }
            guard let contents else { throw KernelError.notReady }
            let ready = try await createReimportCallbackFile(contents: contents, requestID: requestID, parentID: parentID, name: name,
                root: root, relativePath: path, local: after)
            return .init(item: ready.item, hasLocalBody: true, existing: nil, creation: ready)
        }
        guard let entry = planned else { throw KernelError.notReady }
        if let priorLocal = entry.local {
            let unchangedIdentity = local.identity == priorLocal.identity && local.kind == priorLocal.kind
            let freshCreation = entry.permitsMaterializedFileCreation(local, hasContents: contents != nil)
            if !unchangedIdentity && !freshCreation {
                guard entry.mayMatchExisting, !isFolder, contents != nil,
                      let candidate = try await catalog.item(parentID: parentID, name: name),
                      candidate.relativePath == path, !candidate.isFolder,
                      let existingCandidateURL,
                      RebuildSourceIdentity.matchesCallbackPath(root: root, source: existingCandidateURL, relativePath: path),
                      entry.permitsOwnedMaterializedReconciliation(local, hasContents: true, systemURLsMatch: true) else { throw KernelError.conflict }
            }
        }
        if entry.action == "uploadLocalOnlyCandidate", sourceProof.documentIDRequiresCorrelation, let contents {
            return try await admitCorroboratedRebuildFile(entry: entry, local: local, proof: sourceProof, contents: contents,
                requestID: requestID, parentID: parentID, name: name, root: root, correlationValid: isDocumentCorrelationValid)
        }
        if let ready = try await resumeObservedRebuildCreate(entry: entry, local: local, proof: sourceProof, contents: contents,
            requestID: requestID, parentID: parentID, name: name, root: root, correlationValid: correlationValid) { return ready }
        let missingPlaceholder = entry.action == "recoverLocalPlaceholderWithoutNAS"
        if missingPlaceholder, !isFolder, contents == nil {
            guard allowMissingPlaceholderRemoval, local.presence == .placeholder, let listSHA = marker.recoveryListSHA256,
                  let archiveSHA = marker.recoveryArchiveSHA256 else { throw KernelError.notReady }
            let manifest = try await verifyReimportAbsence(parent: parent, name: name)
            let after = LocalInventory.inspect(root: root, relativePath: path)
            guard after.status == "present", after.presence == .placeholder,
                  after.rootIdentity == rootIdentity, after.identity == local.identity,
                  after.generation == local.generation else { throw KernelError.conflict }
            let recovery = try RebuildRecoveryStore(url: namespace.reimportMarker.deletingLastPathComponent().appendingPathComponent("rebuild-recovery.sqlite"),
                scope: profile.scope, domain: await ledger.domainID, epoch: namespace.epoch, rootIdentity: rootIdentity,
                sourceSHA256: plan.sourceSHA256, reviewSHA256: listSHA, archiveSHA256: archiveSHA)
            try await recovery.record(.init(requestID: requestID, local: after, nasDirectorySnapshot: manifest.snapshot, tagData: tagData))
            // Apple's nil-content/mayAlreadyExist contract permits nil when
            // no remote item matches. Only this approved metadata-only batch
            // can take that path, after the independent archive transaction.
            return .init(item: nil, hasLocalBody: false, existing: nil, creation: nil)
        }
        if entry.mayCreateLocalOnly || (missingPlaceholder && (isFolder || contents != nil)) {
            guard isFolder || local.presence == .materialized, let rootID = try await catalog.rootID() else { throw KernelError.notReady }
            let replay = try await NASKernelNativeAdapter.hasCreationIntent(requestID: requestID, parentID: parentID,
                name: name, isFolder: isFolder, ledger: ledger, catalog: catalog)
            if !replay { _ = try await verifyReimportAbsence(parent: parent, name: name) }
            _ = try await prepareNamespaceObject(nativeID: rootID, root: root)
            if isFolder {
                guard contents == nil else { throw KernelError.invalidInput }
                let row = try await createCallbackDirectory(requestID: requestID, parentID: parentID, name: name, root: root)
                let restored = try await restoreReimportPolicy(row, entry: entry, namespace: namespace, plan: plan)
                return .init(item: restored, hasLocalBody: false, existing: nil, creation: nil)
            }
            guard let contents else { throw KernelError.notReady }
            let ready = try await createReimportCallbackFile(contents: contents, requestID: requestID, parentID: parentID, name: name,
                root: root, relativePath: path, local: local)
            let restored = try await restoreReimportPolicy(ready.item, entry: entry, namespace: namespace, plan: plan)
            return .init(item: restored, hasLocalBody: true, existing: nil, creation: ready)
        }
        let matchingCandidate: RemoteDriveItem?
        if let presentationCandidate { matchingCandidate = presentationCandidate }
        else { matchingCandidate = try await catalog.item(parentID: parentID, name: name) }
        guard entry.mayMatchExisting, let candidate = matchingCandidate,
              candidate.relativePath == path, candidate.isFolder == isFolder,
              candidate.availabilityPolicy.rawValue == entry.policy else { throw KernelError.conflict }
        guard let localIdentity = local.identity else { throw KernelError.conflict }
        var verifiedLegacyAdoption = false
        if try await catalog.unclaimedRebuildItemIDs([candidate.id]).isEmpty {
            // A pre-upgrade claim has no request binding. It may only be
            // adopted if both native request and existing candidate resolve
            // to this exact local path. Inode/generation are checked again
            // immediately before claim, never inferred from a content hash.
            verifiedLegacyAdoption = existingCandidateURL.map {
                RebuildSourceIdentity.matchesCallbackPath(root: root, source: $0, relativePath: path)
            } ?? false
        }
        let catalogOwner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        guard correlationValid() else { throw KernelError.notReady }
        try await catalog.reserveRebuildNativeClaim(candidate,
            context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256), owner: catalogOwner, permit: permit,
            requestID: requestID, rootIdentity: rootIdentity, localIdentity: localIdentity, verifiedLegacyAdoption: verifiedLegacyAdoption)
        if contents == nil {
            guard isFolder || local.presence == .placeholder else { throw KernelError.conflict }
            if presentationAlias != nil { try await verifyReimportMetadata(candidate, parent: parent, requireUniquePresentation: true) }
            try await recognizePreparedReimportMetadata(candidate, parent: parent)
            let after = LocalInventory.inspect(root: root, relativePath: localPath)
            guard after.status == "present", after.rootIdentity == rootIdentity, after.identity == local.identity,
                  after.presence == local.presence, isFolder || after.generation == local.generation else { throw KernelError.conflict }
            guard correlationValid() else { throw KernelError.notReady }
            let prepared = try await prepareExistingReimport(candidate, namespace: namespace, plan: plan,
                requestID: requestID, root: root, localPath: localPath, local: after, resident: false, remoteRevision: nil, contentSHA256: nil)
            return .init(item: candidate, hasLocalBody: false, existing: nil, creation: nil,
                preparedExistingRoot: prepared ? root : nil, preparedExistingRequestID: prepared ? requestID : nil)
        }
        var payload: KernelNativePayload?
        if !isFolder, let contents {
            payload = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: requestID,
                root: root, storage: captures, ledger: ledger, permit: permit)
            let scope = profile.scope, storage = captures
            let snapshot = try await LocalFileWork.run {
                try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: path, storage: storage, expectedRootIdentity: rootIdentity)
            }
            let observed = try await NASKernelNativeAdapter.retain(snapshot, requestID: "reimport-observation:" + requestID,
                origin: .localObservation, storage: captures, ledger: ledger)
            guard local.presence == .materialized, observed.sha256 == payload?.sha256,
                  observed.md5 == payload?.md5, observed.byteCount == payload?.byteCount,
                  snapshot.sourceGeneration == local.generation else { throw KernelError.conflict }
        } else {
            guard contents == nil, isFolder || local.presence == .placeholder else { throw KernelError.conflict }
        }
        let verified = try await prepareNamespaceObject(nativeID: candidate.id, root: root)
        guard let version = try await ledger.objectVersion(candidate.id), let state = try await catalog.kernelObject(itemID: candidate.id),
              state.item == verified, state.remoteID == version.record.id else { throw KernelError.notReady }
        if let payload {
            if payload.sha256 != version.record.observation.sha256 {
                return try await admitRebuildConflict(entry: entry, local: local, proof: sourceProof, payload: payload,
                    candidate: verified, original: version, parent: parent, requestID: requestID, root: root, correlationValid: correlationValid)
            }
            guard version.record.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5) else { throw KernelError.conflict }
        }
        let after = LocalInventory.inspect(root: root, relativePath: path)
        guard after.status == "present", after.rootIdentity == rootIdentity, after.identity == local.identity,
              after.presence == local.presence, isFolder || after.generation == local.generation else { throw KernelError.conflict }
        guard correlationValid() else { throw KernelError.notReady }
        let prepared = try await prepareExistingReimport(verified, namespace: namespace, plan: plan,
            requestID: requestID, root: root, localPath: localPath, local: after, resident: true,
            remoteRevision: version.record.revision, contentSHA256: payload?.sha256)
        return .init(item: verified, hasLocalBody: true, existing: state, creation: nil,
            preparedExistingRoot: prepared ? root : nil, preparedExistingRequestID: prepared ? requestID : nil)
    }

    public func deliveredReimport(_ ready: NASKernelReimportReady) async throws {
        if let creation = ready.creation, ready.observedClaim == nil { try await delivered(creation) }
        if let root = ready.preparedExistingRoot, let requestID = ready.preparedExistingRequestID,
           let item = ready.item, let namespace, let plan = namespace.importPlan {
            let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
            try await catalog.markRebuildNativeResponseDelivered(itemID: item.id, requestID: requestID,
                context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256), owner: owner, permit: permit)
            _ = try await confirmExistingReimport(itemID: item.id, root: root)
            return
        }
        if let existing = ready.existing, !existing.item.isFolder { try await catalog.recordKernelObjectResponse(existing, permit: permit) }
        if let claim = ready.observedClaim {
            guard let namespace, let plan = namespace.importPlan,
                  claim.context == RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256),
                  let entry = try await plan.entry(path: claim.item.relativePath),
                  let state = try await ledger.objectState(claim.item.id),
                  let operation = try await ledger.operation(state.currentOperation), operation.generation == claim.generation,
                  (operation.action == .createDirectory) == claim.isFolder else { throw KernelError.conflict }
            try await recoverObservedRebuildClaim(operation, entry: entry, root: claim.root,
                rootIdentity: claim.rootIdentity, identity: claim.identity, namespace: namespace)
        }
    }

    public func createFile(contents: URL, nativeID: String, parentID: String, name: String, root: URL) async throws -> NASKernelCallbackReady {
        let payload = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: nativeID,
            root: root, storage: captures, ledger: ledger, permit: permit)
        if try await usesObjectProtocol() { try await ensureDirectoryBaseline(nativeID: parentID, root: root) }
        guard !name.isEmpty, !name.contains("/"), ![".", ".."].contains(name),
              let parent = try await catalog.item(id: parentID) else { throw KernelError.invalidInput }
        let path = [parent.isRoot ? "" : parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        try await requireCleanupClear(paths: [path])
        guard !RebuildSourceIdentity.isSystemTrashPath(path) else { throw KernelError.notReady }
        let objectMode = try await usesObjectProtocol()
        if objectMode { guard try await ledger.objectVersion(parentID) != nil else { throw KernelError.notReady } }
        let id = try await NASKernelNativeAdapter.admitCreate(payload: payload, nativeID: nativeID, parentID: parentID,
            root: root, relativePath: path, storage: captures, ledger: ledger, catalog: catalog, permit: permit,
            clientID: objectMode ? profile.clientID : nil)
        if try await ledger.operationState(id) != "committed" {
            try await writableHealth()
            if let recovery = try await ledger.claimUncertain(owner: processOwner, operationID: id) {
                try await execute(recovery, recovery: true, committed: { _ in })
            } else if let ready = try await ledger.claim(owner: processOwner, operationID: id) {
                try await execute(ready, recovery: false, committed: { _ in })
            }
        }
        if let operation = try await ledger.operation(id) { try await requireCleanupClear(operation: operation) }
        let item = try await NASKernelNativeAdapter.project(operationID: id, ledger: ledger, catalog: catalog, permit: permit)
        let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: await ledger.domainID)[0]
        guard observed.status == "nativeIdentityObserved", observed.nativeID == nativeID, let generation = observed.local.generation else { throw KernelError.conflict }
        let response = try await ledger.prepareNativeResponse(payloadID: payload.id, objectID: nativeID, observedGeneration: generation)
        return .init(item: item, response: response)
    }

    public func delivered(_ ready: NASKernelCallbackReady) async throws {
        if let state = try await catalog.kernelObject(itemID: ready.item.id) {
            guard state.operationID == ready.response.operationID, state.generation == ready.response.generation,
                  state.item.eTag == ready.response.revision else { throw KernelError.conflict }
            try await catalog.recordKernelObjectResponse(state, permit: permit); return
        }
        guard let projection = try await catalog.kernelCatalogProjection(itemID: ready.item.id),
              projection.operationID == ready.response.operationID, projection.generation == ready.response.generation,
              projection.revision == ready.response.revision else { throw KernelError.conflict }
        try await catalog.recordKernelContentResponse(projection: projection, permit: permit)
        // Do not set native_ack here. Invoking a completion handler is not
        // independent evidence that File Provider accepted the generation.
    }

    public func createDirectory(nativeID: String, parentID: String, name: String, root: URL) async throws -> RemoteDriveItem {
        if try await usesObjectProtocol() { try await ensureDirectoryBaseline(nativeID: parentID, root: root) }
        guard !name.isEmpty, !name.contains("/"), ![".", ".."].contains(name),
              let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted else { throw KernelCatalogError.parentChanged }
        try await NASKernelNativeAdapter.verifyCreationNamespace(nativeID: nativeID, parentID: parentID, name: name,
            ledger: ledger, catalog: catalog)
        let path = [parent.isRoot ? "" : parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        try await requireCleanupClear(paths: [path])
        let domain = await ledger.domainID
        let expectedHead = try await ledger.objectState(nativeID)?.currentOperation
        let before = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: domain)[0]
        guard before.status == "nativeIdentityObserved", before.nativeID == nativeID, before.local.kind == .directory,
              let identity = before.local.identity, let rootIdentity = before.local.rootIdentity else { throw KernelError.notReady }
        // Child insertions alter directory mtime/size without replacing the
        // directory. Creation identity must survive those normal changes.
        let generation = "directory:" + rootIdentity + "|" + identity
        if !parent.isRoot {
            let observedParent = try await NASNativeIdentityInventory.inspect(root: root, paths: [parent.relativePath], domainID: domain)[0]
            try KernelNativeIdentityCheck.requireMatch(status: observedParent.status, actual: observedParent.nativeID,
                expected: parentID, mismatch: KernelCatalogError.parentChanged)
            guard observedParent.local.kind == .directory else { throw KernelCatalogError.parentChanged }
        }
        let after = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: domain)[0]
        guard after.status == "nativeIdentityObserved", after.nativeID == nativeID,
              after.local.identity == identity, after.local.rootIdentity == rootIdentity,
              let currentParent = try await catalog.item(id: parentID), currentParent.relativePath == parent.relativePath,
              currentParent.isFolder, !currentParent.isDeleted else { throw KernelError.conflict }
        let op = KernelOperation(id: UUID().uuidString, objectID: nativeID, generation: generation,
            action: .createDirectory, parentID: parentID, name: name)
        let context = KernelPublicationContext(relativePath: path, byteCount: 0, md5: nil)
        let id: String
        if try await usesObjectProtocol() {
            guard try await ledger.objectVersion(parentID) != nil else { throw KernelError.notReady }
            id = try await ledger.admitObjectMutation(op, clientID: profile.clientID, requestAlias: "directory:" + op.id,
                context: context, expectedCurrentOperationID: expectedHead)
        } else {
            id = try await ledger.admitDirectory(op, requestAlias: "directory:" + op.id,
                context: context, expectedCurrentOperationID: expectedHead)
        }
        if try await ledger.operationState(id) != "committed" {
            try await writableHealth()
            if let recovery = try await ledger.claimUncertain(owner: processOwner, operationID: id) {
                try await execute(recovery, recovery: true, committed: { _ in })
            } else if let ready = try await ledger.claim(owner: processOwner, operationID: id) {
                try await execute(ready, recovery: false, committed: { _ in })
            }
        }
        if let operation = try await ledger.operation(id) { try await requireCleanupClear(operation: operation) }
        let item = try await NASKernelNativeAdapter.project(operationID: id, ledger: ledger, catalog: catalog, permit: permit)
        let final = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: domain)[0]
        guard final.status == "nativeIdentityObserved", final.nativeID == nativeID,
              final.local.identity == identity, final.local.rootIdentity == rootIdentity else { throw KernelError.conflict }
        return item
    }

    public func protectDeferredContents(_ contents: URL, requestID: String, root: URL) async throws {
        _ = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: requestID,
            root: root, storage: captures, ledger: ledger, permit: permit)
    }

    /// Reads bind object identity and the full content digest. Metadata-only
    /// moves do not invalidate bytes; writes retain their own revision CAS.
    @discardableResult
    public func download(_ item: RemoteDriveItem, to destination: URL, progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> KernelCatalogObject? {
        guard !RebuildSourceIdentity.isSystemTrashPath(item.relativePath) else { throw KernelError.notReady }
        if let state = try await catalog.kernelObject(itemID: item.id) {
            guard state.owner.ledgerID == (await ledger.ledgerID),
                  let version = try await ledger.objectVersion(item.id) else { throw KernelError.unverifiedReceipt }
            let content = try KernelDownloadContent(state: state, requested: item)
            try content.validate(version.record)
            // Resolve location/revision by immutable object ID. A rename is not
            // a content change. The authenticated endpoint still verifies the
            // complete bytes against the selected record before returning them.
            // Retry bounded transient `.retry` responses (e.g. brief tunnel/503
            // hiccups) instead of immediately failing a Finder download.
            let retryDelays: [Duration] = [.milliseconds(500), .milliseconds(1_500)]
            var attempt = 0
            while true {
                try Task.checkCancellation()
                do {
                    let recordStarted = Date()
                    let remote = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: state.remoteID)
                    NSLog("BinDrive kernel download objectRecord seconds=%.3f", Date().timeIntervalSince(recordStarted))
                    try remote.validateReference(scope: profile.scope, client: profile.clientID, objectID: state.remoteID)
                    try content.validate(remote)
                    let streamStarted = Date()
                    let receipt = try await client.downloadObject(remote, scope: profile.scope, client: profile.clientID, to: destination, progress: progress)
                    NSLog("BinDrive kernel download verifiedStream bytes=%lld seconds=%.3f", receipt.observation.size, Date().timeIntervalSince(streamStarted))
                    try content.validate(receipt)
                    guard let current = try await catalog.kernelObject(itemID: item.id) else { throw KernelError.unverifiedReceipt }
                    try content.validate(current)
                    return current
                } catch NASServiceError.retry where attempt < retryDelays.count {
                    try? FileManager.default.removeItem(at: destination)
                    let delay = retryDelays[attempt]
                    attempt += 1
                    NSLog("BinDrive kernel download transient retry=%d item=%@", attempt, item.id)
                    try await Task.sleep(for: delay)
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    throw error
                }
            }
        }
        guard let projection = try await catalog.kernelCatalogProjection(itemID: item.id), !projection.isFolder,
              projection.owner.ledgerID == (await ledger.ledgerID) else { throw KernelError.unverifiedReceipt }
        try projection.validate(item: item)
        let request = try await ledger.committedFileRequest(operationID: projection.operationID)
        guard request.sourceIdentity == item.id, request.contentSHA256 == projection.sha256,
              request.remoteObjectID == projection.remoteID else { throw KernelError.unverifiedReceipt }
        let receipt = try await client.downloadFile(request, revision: projection.revision, to: destination, progress: progress)
        guard receipt.revision == projection.revision,
              try await catalog.kernelCatalogProjection(itemID: item.id) == projection,
              let current = try await catalog.item(id: item.id), current.eTag == item.eTag, current.cTag == item.cTag,
              current.relativePath == item.relativePath, current.size == item.size, !current.isDeleted else {
            try? FileManager.default.removeItem(at: destination)
            throw KernelError.unverifiedReceipt
        }
        return nil
    }

    public func downloadResponse(_ item: RemoteDriveItem, to destination: URL, progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> NASKernelDownloadReady {
        if let state = try await download(item, to: destination, progress: progress) {
            _ = try KernelDownloadContent(state: state, requested: item)
            return .init(item: state.item, state: state, projection: nil)
        }
        guard let projection = try await catalog.kernelCatalogProjection(itemID: item.id), projection.revision == item.eTag else { throw KernelError.conflict }
        return .init(item: item, state: nil, projection: projection)
    }
    public func delivered(_ response: NASKernelDownloadReady) async throws {
        if let state = response.state { try await catalog.recordKernelObjectResponse(state, permit: permit) }
        else if let projection = response.projection { try await catalog.recordKernelContentResponse(projection: projection, permit: permit) }
    }
}

public struct NASKernelModificationReady: Sendable {
    public let item: RemoteDriveItem
    public let contentResponse: NASKernelCallbackReady?
    fileprivate let metadataResponse: KernelCatalogObject?
    fileprivate var confirmedCurrentContents = false
    public var hasContentResponse: Bool { contentResponse != nil || confirmedCurrentContents }
}

extension NASKernelSession {
    private func runObjectStep(_ operation: KernelOperation, payloadID: String?, context: KernelPublicationContext) async throws -> RemoteDriveItem {
        if let plan = namespace?.importPlan, plan.hasCleanupHolds {
            guard try await !plan.isCleanupHeld(path: context.relativePath) else { throw KernelError.notReady }
        }
        let id: String
        if let existing = try await ledger.operation(operation.id) {
            guard existing == operation else { throw KernelError.conflict }
            id = existing.id
        } else {
            let head = try await ledger.objectState(operation.objectID)?.currentOperation
            id = try await ledger.admitObjectMutation(operation, clientID: profile.clientID, requestAlias: "change:" + operation.id,
                payloadID: payloadID, context: context, expectedCurrentOperationID: head)
        }
        if try await ledger.operationState(id) != "committed" {
            try await writableHealth(); try await recoverOwners()
            if let lease = try await ledger.claimUncertain(owner: processOwner, operationID: id) {
                try await execute(lease, recovery: true, committed: { _ in })
            } else if let lease = try await ledger.claim(owner: processOwner, operationID: id) {
                try await execute(lease, recovery: false, committed: { _ in })
            }
        }
        return try await projectObjectOperation(id)
    }

    /// Uses only an already durable intent and protected content. This method
    /// may finish in the background; it never fabricates native acceptance.
    func resumeNativeChange(_ change: KernelNativeChange) async throws -> RemoteDriveItem {
        guard try await ledger.nativeChange(key: change.key) == change else { throw KernelError.conflict }
        if let plan = namespace?.importPlan, plan.hasCleanupHolds {
            guard try await !plan.isCleanupHeld(path: change.relativePath),
                  try await !plan.isCleanupHeld(path: change.original.record.observation.path) else { throw KernelError.notReady }
        }
        if change.action == "modify", change.original.record.observation.kind == "file" { try await publishStagedNativeBaseline(change) }
        let id = change.original.record.native_id, original = change.original.record.observation
        let move = change.action == "modify" && original.path != change.relativePath
        if move {
            let operation = KernelOperation(id: change.moveID, objectID: id, generation: change.generation, action: .moveRemote,
                parentID: change.parentID, name: change.name, expectedRemoteRevision: change.original.record.revision)
            _ = try await runObjectStep(operation, payloadID: nil,
                context: .init(relativePath: change.relativePath, observation: original))
        }
        if let payloadID = change.payloadID {
            guard let payload = try await ledger.nativePayload(payloadID) else { throw KernelError.notReady }
            let revision: String
            if move {
                guard let receipt = try await ledger.objectMutationReceipt(operationID: change.moveID) else { throw KernelError.notReady }
                revision = receipt.object.revision
            } else { revision = change.original.record.revision }
            let operation = KernelOperation(id: change.contentID, objectID: id, generation: change.generation, action: .uploadChange,
                parentID: change.parentID, name: change.name, expectedRemoteRevision: revision,
                contentSHA256: payload.sha256, captureID: payload.captureID)
            _ = try await runObjectStep(operation, payloadID: payloadID,
                context: .init(relativePath: change.relativePath, byteCount: payload.byteCount, md5: payload.md5))
        }
        if let target = change.requestedMTimeNS {
            // Mixed content+date callbacks are deliberately split by the
            // File Provider adapter so content acceptance keeps its own head.
            guard change.payloadID == nil else { throw KernelError.notReady }
            let health = try await client.health(scopeID: profile.scope, clientID: profile.clientID, expectedServiceID: profile.serviceID)
            guard health.writeEnabled, health.capabilities.contains("conditional-file-mtime-v1") else { throw KernelError.notReady }
            let previous = move ? try await ledger.objectMutationReceipt(operationID: change.moveID)?.object : change.original.record
            guard let previous, previous.observation.kind == "file" else { throw KernelError.notReady }
            // A namespace identity survives edits and moves. Multiple distinct date
            // intents on that identity must not collide in the operation ledger.
            let dateGeneration: String
            if change.generation.hasPrefix("namespace:") {
                dateGeneration = try await ledger.operation(change.timestampID)?.generation ?? ("metadata:" + change.key)
            } else {
                dateGeneration = change.generation
            }
            let operation = KernelOperation(id: change.timestampID, objectID: id, generation: dateGeneration, action: .setRemoteMTime,
                parentID: change.parentID, name: change.name, expectedRemoteRevision: previous.revision, requestedMTimeNS: target)
            _ = try await runObjectStep(operation, payloadID: nil,
                context: .init(relativePath: change.relativePath, observation: previous.observation))
        }
        if change.action == "delete" {
            if try await ledger.operation(change.deleteID) == nil {
                let expected = Set([id] + (original.kind == "directory" ? try await ledger.objectDescendants(id).map { $0.record.native_id } : []))
                guard try await catalog.kernelDeletionClosure(itemID: id, owner: .init(scopeID: profile.scope, domainID: ledger.domainID,
                    ledgerID: ledger.ledgerID)) == expected else { throw KernelError.conflict }
            }
            let operation = KernelOperation(id: change.deleteID, objectID: id, generation: change.generation, action: .deleteRemote,
                parentID: change.parentID, name: change.name, expectedRemoteRevision: change.original.record.revision)
            _ = try await runObjectStep(operation, payloadID: nil,
                context: .init(relativePath: change.relativePath, observation: original))
        }
        try await ledger.completeNativeChange(change)
        guard let current = try await catalog.kernelObject(itemID: id), let version = try await ledger.objectVersion(id),
              current.item.eTag == version.record.revision, current.item.relativePath == version.record.observation.path,
              current.item.isDeleted == version.record.deleted else { throw KernelError.conflict }
        return current.item
    }

    private func observeNativeChange(nativeID: String, parentID: String, path: String, root: URL,
                                     expectedBody: KernelNativePayload?, original: KernelObjectVersion, namespaceOnly: Bool = false) async throws -> (String, String) {
        let domain = await ledger.domainID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        guard let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted,
              [parent.isRoot ? "" : parent.relativePath, (path as NSString).lastPathComponent].filter({ !$0.isEmpty }).joined(separator: "/") == path else { throw KernelCatalogError.parentChanged }
        if !parent.isRoot {
            let nativeParent = try await NASNativeIdentityInventory.inspect(root: root, paths: [parent.relativePath], domainID: domain)[0]
            try KernelNativeIdentityCheck.requireMatch(status: nativeParent.status, actual: nativeParent.nativeID,
                expected: parentID, mismatch: KernelCatalogError.parentChanged)
            guard nativeParent.local.kind == .directory, nativeParent.local.rootIdentity == rootIdentity else { throw KernelCatalogError.parentChanged }
        }
        let folder = original.record.observation.kind == "directory"
        let localPath = RemoteDriveItem.presentationPath(relativePath: path, isFolder: folder)
        let before = try await NASNativeIdentityInventory.inspect(root: root, paths: [localPath], domainID: domain)[0]
        NSLog("BinDrive kernel modification observation status=%@ sameID=%d sameRoot=%d sameKind=%d", before.status,
            before.nativeID == nativeID, before.local.rootIdentity == rootIdentity, before.local.kind == (folder ? .directory : .file))
        try KernelNativeIdentityCheck.requireMatch(status: before.status, actual: before.nativeID,
            expected: nativeID, mismatch: KernelError.conflict)
        guard before.local.rootIdentity == rootIdentity, before.local.kind == (folder ? .directory : .file),
              let identity = before.local.identity else { throw KernelError.conflict }
        // A namespace callback acknowledges only the move. Its token must never
        // compare equal to the filesystem generation used to acknowledge bytes.
        let ownsNamespace: Bool
        if namespaceOnly, !folder, expectedBody == nil {
            ownsNamespace = try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: identity) == nativeID
        } else {
            ownsNamespace = false
        }
        guard let generation = KernelNativeIdentityCheck.modificationGeneration(before.local, namespaceOnly: ownsNamespace) else { throw KernelError.conflict }
        if !folder && !ownsNamespace && (expectedBody != nil || before.local.presence == .materialized) {
            guard before.local.presence == .materialized else { throw KernelError.notReady }
            let scope = await ledger.scopeID, storage = captures
            let expectedSHA = expectedBody?.sha256 ?? original.record.observation.sha256
            let expectedSize = expectedBody?.byteCount ?? original.record.observation.size
            // Matching bytes are already protected by the callback or the committed NAS object.
            // Preserve a separate durable capture when that proof cannot be established.
            let matchesProtectedBody: Bool
            if before.local.size == expectedSize {
                do {
                    let digest = try await LocalFileWork.run {
                        try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: localPath,
                            rootIdentity: rootIdentity, expectedGeneration: generation, storage: storage)
                    }
                    matchesProtectedBody = digest == expectedSHA
                } catch is CancellationError { throw CancellationError() }
                catch { matchesProtectedBody = false }
            } else {
                matchesProtectedBody = false
            }
            if !matchesProtectedBody {
                let body = try await LocalFileWork.run {
                    try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: localPath, storage: storage, expectedRootIdentity: rootIdentity)
                }
                let captured = try await NASKernelNativeAdapter.retain(body, requestID: "modify-observation:" + nativeID,
                    origin: .localObservation, storage: storage, ledger: ledger)
                guard body.sourceGeneration == generation,
                      captured.sha256 == expectedSHA,
                      captured.byteCount == expectedSize else { throw KernelError.conflict }
            }
        }
        let after = try await NASNativeIdentityInventory.inspect(root: root, paths: [localPath], domainID: domain)[0]
        try KernelNativeIdentityCheck.requireMatch(status: after.status, actual: after.nativeID,
            expected: nativeID, mismatch: KernelError.conflict)
        guard after.local.rootIdentity == rootIdentity,
              after.local.identity == identity,
              KernelNativeIdentityCheck.modificationGeneration(after.local, namespaceOnly: ownsNamespace) == generation else { throw KernelError.conflict }
        if !folder, let owner = try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: identity), owner != nativeID {
            // A separately committed successor may inherit this historical binding
            // only after the previous object's tombstone is in our ledger.
            try await ledger.adoptConfirmedFileBinding(root: rootIdentity, identity: identity, prior: owner, successor: original)
        } else {
            try await ledger.bindNativeIdentity(.init(rootIdentity: rootIdentity, localIdentity: identity, nativeID: nativeID))
        }
        return (generation, rootIdentity)
    }

    public func protectModificationContents(_ contents: URL?, nativeID: String, root: URL) async throws -> KernelNativePayload? {
        if let item = try await catalog.item(id: nativeID) {
            try await ledger.requireLegacyBaselineAccess(nativeID: nativeID, path: item.relativePath)
        }
        guard let contents else { return nil }
        return try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: nativeID,
            root: root, storage: captures, ledger: ledger, permit: permit)
    }

    /// Existing parents enter the same ledger on demand before a child create.
    private func matchesNamespaceBase(nativeID: String, token: String) async throws -> Bool {
        guard let namespace, let entry = try await namespace.entry(nativeID: nativeID),
              let baseline = try await ledger.importedBaseline(objectID: nativeID),
              let proof = baseline.observation.namespaceBase,
              proof.epoch == namespace.epoch, proof.sourceSHA256 == namespace.sourceSHA256,
              proof.versionHint == entry.versionHint,
              let version = try await ledger.objectVersion(nativeID), version.operationID == nil,
              version.record == baseline.receipt.object else { return false }
        let data = entry.kind == "directory" ? Data(SHA256.hash(data: Data(entry.versionHint.utf8))) : Data(entry.versionHint.utf8)
        return token == data.base64EncodedString()
    }

    /// Resolves an explicitly prepared namespace into a verified NAS object.
    /// Its base is the published cloud namespace, never a claim that current
    /// local edited bytes match the NAS. No mutation/native ACK is generated.
    public func prepareNamespaceObject(nativeID: String, root: URL, expectedNASRevision: String? = nil) async throws -> RemoteDriveItem {
        let domain = await ledger.domainID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        guard let expected = try await catalog.item(id: nativeID), !expected.isDeleted else { throw KernelError.notReady }
        if let version = try await ledger.objectVersion(nativeID) {
            if let expectedNASRevision {
                guard !version.record.deleted, version.record.revision == expectedNASRevision else { throw KernelError.conflict }
                let remote = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id)
                guard remote == version.record else { throw KernelError.conflict }
            }
            try await requireBaselineRoot(root: root, identity: rootIdentity)
            if let state = try await catalog.kernelObject(itemID: nativeID) {
                guard state.remoteID == version.record.id, state.item.eTag == version.record.revision else { throw KernelError.conflict }
                return state.item
            }
            return try await NASKernelObjectAdapter.publishBaseline(nativeID: nativeID, expected: expected, ledger: ledger, catalog: catalog, permit: permit)
        }
        guard let namespace, let originalEntry = try await namespace.entry(nativeID: nativeID) else { throw KernelError.conflict }
        if let expectedNASRevision {
            guard originalEntry.nasReference?.revision == expectedNASRevision else { throw KernelError.conflict }
        }
        let resolvedPath = try await ledger.relocatedNamespacePath(originalEntry.path, epoch: namespace.epoch, sourceSHA256: namespace.sourceSHA256)
        let entry = resolvedPath == originalEntry.path ? originalEntry : try originalEntry.relocated(to: resolvedPath)
        guard expected.eTag == entry.versionHint, expected.relativePath == entry.path,
              expected.isFolder == (entry.kind == "directory"),
              expected.isRoot == entry.path.isEmpty else { throw KernelError.conflict }
        let parent: KernelObjectVersion?
        if let parentID = expected.parentID {
            let parentPath = (entry.path as NSString).deletingLastPathComponent
            guard !entry.path.isEmpty, entry.parentPath == parentPath,
                  let row = try await catalog.item(id: parentID), row.isFolder, !row.isDeleted,
                  row.relativePath == parentPath else { throw KernelError.conflict }
            if expectedNASRevision != nil {
                // A receipt-only pass must not provision or refresh ancestors.
                let version = try await ledger.baselineParent(parentID, rootIdentity: rootIdentity, clientID: profile.clientID)
                guard let state = try await catalog.kernelObject(itemID: parentID),
                      state.remoteID == version.record.id, state.item.eTag == version.record.revision,
                      state.item.relativePath == parentPath, row.eTag == version.record.revision else { throw KernelError.conflict }
                parent = version
            } else {
                let parentRow = try await prepareNamespaceObject(nativeID: parentID, root: root)
                guard entry.parentPath == parentPath, parentRow.relativePath == parentPath,
                      let version = try await ledger.objectVersion(parentID) else { throw KernelError.conflict }
                parent = version
            }
        } else {
            guard expected.isRoot, entry.path.isEmpty else { throw KernelError.conflict }
            parent = nil
        }
        let fresh = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: entry.path)
        guard entry.matches(fresh) else {
            Self.namespaceLog.notice("baseline object identity differs id=\(nativeID, privacy: .public)")
            throw KernelError.conflict
        }
        var reference: NASObjectRecord?
        if let known = entry.nasReference {
            var current = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: known.id)
            guard !current.deleted, current.native_id == nativeID, current.parent == (parent?.record.id ?? ""),
                  current.observation.path == entry.path else { throw KernelError.conflict }
            if let expectedNASRevision {
                guard current.revision == expectedNASRevision, current.observation == fresh else { throw KernelError.conflict }
            }
            if current.observation != fresh {
                guard fresh.physical_id != nil else { throw KernelError.notReady }
                let draft = NASObjectRefresh(scope: profile.scope, client: profile.clientID, operation: "namespace-refresh",
                    objectID: current.id, expectedRevision: current.revision, parent: current.parent, expected: fresh)
                let request = NASObjectRefresh(scope: profile.scope, client: profile.clientID, operation: "namespace-refresh-" + (try draft.requestDigest()),
                    objectID: current.id, expectedRevision: current.revision, parent: current.parent, expected: fresh)
                let receipt = try await client.refreshObject(request)
                guard let updated = receipt.after.first(where: { $0.id == current.id }) else { throw KernelError.unverifiedReceipt }
                current = updated
            }
            reference = current
        }
        let proof = await KernelNamespaceBaselineProof(epoch: namespace.epoch, sourceSHA256: namespace.sourceSHA256, versionHint: entry.versionHint)
        let generation = expected.isRoot ? rootIdentity : "namespace:" + entry.versionHint
        let observation = KernelBaselineObservation(domainID: domain, rootIdentity: rootIdentity, parentID: expected.parentID,
            local: .init(objectID: nativeID, path: entry.path, kind: expected.isFolder ? .directory : .file,
                         presence: expected.isRoot ? .materialized : .placeholder, generation: generation), namespaceBase: proof)
        let request = NASBaselineImport(scope: profile.scope, client: profile.clientID, decision: UUID().uuidString,
            nativeID: nativeID, parent: parent?.record.id ?? "", localGeneration: generation,
            localPresence: observation.local.presence.rawValue, localSHA256: "", evidenceDigest: try observation.evidenceDigest(),
            expected: fresh, expectedRevision: reference?.revision)
        let intent: KernelBaselineIntent
        do {
            intent = try await ledger.prepareNamespaceBaselineImport(.init(observation: observation, request: request))
        } catch KernelError.conflict {
            Self.namespaceLog.notice("baseline evidence differs from saved intent id=\(nativeID, privacy: .public)")
            throw KernelError.conflict
        }
        let receipt = try await client.importBaseline(intent.request)
        try receipt.validate(for: intent.request)
        guard try await client.observeObject(scope: profile.scope, client: profile.clientID, path: entry.path) == receipt.object.observation,
              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == rootIdentity else {
            Self.namespaceLog.notice("baseline observation changed after NAS import id=\(nativeID, privacy: .public)")
            throw KernelError.conflict
        }
        if try await catalog.item(id: nativeID) != expected {
            // Another callback may already have projected this exact receipt.
            // The catalog installer still compares the receipt inside its transaction.
            guard let state = try await catalog.kernelObject(itemID: nativeID),
                  state.sequence == 0, state.remoteID == receipt.object.id,
                  state.item.eTag == receipt.object.revision else {
                Self.namespaceLog.notice("baseline catalog version changed id=\(nativeID, privacy: .public)")
                throw KernelError.conflict
            }
        }
        try await ledger.importBaseline(.init(observation: intent.observation, request: intent.request, receipt: receipt))
        let published = try await NASKernelObjectAdapter.publishBaseline(nativeID: nativeID, expected: expected, ledger: ledger, catalog: catalog, permit: permit)
        if published.isRoot, let volume = try Self.mountedVolume(root),
           try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == rootIdentity {
            let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
            try await catalog.pinKernelRootVolume(volume, owner: owner, receiptDigest: receipt.request_digest, permit: permit)
        }
        return published
    }

    public struct NamespaceBaselineCheckpoint: Decodable, Equatable, Sendable {
        public let path: String
        public let parent: String?
        public let size: Int64
        public let etag, ctag: String?
    }

    public struct NamespaceBaselineSelection: Sendable {
        public let id: String
        public let revision: String?
        public let observation: NASBaselineObservationResult?
        public let checkpoint: NamespaceBaselineCheckpoint?
        public let takeoverObject: NASObjectRecord?
        public init(id: String, revision: String?, observation: NASBaselineObservationResult? = nil,
                    checkpoint: NamespaceBaselineCheckpoint? = nil, takeoverObject: NASObjectRecord? = nil) {
            self.id = id; self.revision = revision; self.observation = observation; self.checkpoint = checkpoint; self.takeoverObject = takeoverObject
        }
    }

    public struct NamespaceBaselineResult: Encodable, Sendable {
        public let nativeID, status: String
        public let revision, stage, reason: String?
        public let nativeAcknowledgement = false
    }

    private struct NamespaceBatchCandidate {
        let selection: NamespaceBaselineSelection
        let expected: RemoteDriveItem
        let entry: PreparedNamespaceEntry
        let parent: KernelObjectVersion
        let local: LocalInventoryResult
        let request: NASBaselineObservationRequest
    }

    /// Read and seal a single cloud file while normal synchronization runs.
    /// The commit still resolves the Finder identity and validates this reply
    /// against the current namespace and the original durable intent.
    public func observeNamespaceBaselineFile(_ selection: NamespaceBaselineSelection, root: URL) async throws -> NASBaselineObservationResult {
        let replies = try await observeNamespaceBaselineFiles([selection], root: root)
        guard let reply = replies[0],
              reply.observation?.physical_id != nil else { throw KernelError.conflict }
        return reply
    }

    /// Read cloud file bodies on the NAS while ordinary sync is available.
    /// The resulting observations do not grant permission to write the index.
    public func observeNamespaceBaselineFiles(_ selection: [NamespaceBaselineSelection], root: URL) async throws -> [NASBaselineObservationResult?] {
        guard !SyncPauseState.isPaused, let namespace, (1...64).contains(selection.count),
              Set(selection.map(\.id)).count == selection.count,
              selection.allSatisfy({ $0.observation == nil }) else { throw KernelError.notReady }
        let domain = await ledger.domainID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        let health = try await client.health(scopeID: profile.scope, clientID: profile.clientID, expectedServiceID: profile.serviceID)
        guard health.capabilities.contains("baseline-required-seal-v1") else { throw KernelError.notReady }
        var requests: [(index: Int, request: NASBaselineObservationRequest)] = []
        for (index, item) in selection.enumerated() {
            guard let expected = try await catalog.item(id: item.id), !expected.isDeleted, !expected.isFolder,
                  let original = try await namespace.entry(nativeID: item.id) else { continue }
            do {
                try await ledger.requireLegacyBaselineAccess(nativeID: item.id, path: expected.relativePath)
            } catch let error as KernelError where error == .inFlight || error == .conflict {
                continue
            }
            if selection.count > 1, try await ledger.baselineIntent(objectID: item.id) != nil { continue }
            let path = try await ledger.relocatedNamespacePath(original.path, epoch: namespace.epoch, sourceSHA256: namespace.sourceSHA256)
            let entry = original.path == path ? original : try original.relocated(to: path)
            let local = LocalInventory.inspect(root: root, relativePath: expected.fileProviderRelativePath)
            guard local.rootIdentity == rootIdentity, Self.isCloudBaselineFile(local),
                  expected.relativePath.utf8.elementsEqual(entry.path.utf8), expected.eTag == entry.versionHint,
                  item.revision.map({ $0 == entry.nasReference?.revision }) ?? (entry.nasReference == nil) else { continue }
            requests.append((index, .init(entry: entry, record: entry.nasReference)))
        }
        var results = [NASBaselineObservationResult?](repeating: nil, count: selection.count)
        if requests.isEmpty { return results }
        guard !SyncPauseState.isPaused else { throw KernelError.notReady }
        let replies = try await client.observeBaselineBatch(scope: profile.scope, client: profile.clientID, requests: requests.map(\.request))
        guard replies.count == requests.count else { throw KernelError.unverifiedReceipt }
        for (reply, candidate) in zip(replies, requests) {
            try reply.validate(for: candidate.request, scope: profile.scope, client: profile.clientID)
            results[candidate.index] = reply
        }
        if selection.count == 1, results[0]?.code == "retry" { throw NASServiceError.retry }
        return results
    }

    private static func isCloudBaselineFile(_ local: LocalInventoryResult) -> Bool {
        local.status == "ancestorPlaceholder" || local.status == "absent" ||
            (local.status == "present" && local.presence == .placeholder)
    }

    private static let rootMountVerification = BaselineRootMountVerification()

    private static func mountedVolume(_ root: URL) throws -> UUID? {
        // A new URL avoids reusing resource values cached before a remount.
        try URL(fileURLWithPath: root.path, isDirectory: true).resourceValues(forKeys: [.volumeUUIDStringKey])
            .volumeUUIDString.flatMap(UUID.init(uuidString:))
    }

    private func requireBaselineRoot(root: URL, identity: String) async throws {
        guard let rootID = try await catalog.rootID(), let baseline = try await ledger.importedBaseline(objectID: rootID),
              try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == identity else { throw KernelError.wrongScope }
        guard baseline.observation.rootIdentity != identity else { return }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        guard let volume = try await catalog.kernelRootVolume(owner: owner, receiptDigest: baseline.receipt.request_digest) else {
            throw KernelError.wrongScope
        }
        try await verifyBaselineRootMount(root: root, rootID: rootID, identity: identity, volume: volume, baseline: baseline, owner: owner)
    }

    /// The repair CLI supplies the independently known volume for an older
    /// ledger. Save it only after the current Finder and NAS roots are proven.
    public func permitBaselineRootDeviceChange(root: URL, volumeUUID: UUID, rememberVolume: Bool = false) async throws {
        guard let rootID = try await catalog.rootID(), let baseline = try await ledger.importedBaseline(objectID: rootID) else { throw KernelError.conflict }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        let identity = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        if let pinned = try await catalog.kernelRootVolume(owner: owner, receiptDigest: baseline.receipt.request_digest), pinned != volumeUUID {
            throw KernelError.conflict
        }
        try await verifyBaselineRootMount(root: root, rootID: rootID, identity: identity, volume: volumeUUID, baseline: baseline, owner: owner)
        if rememberVolume {
            try await catalog.pinKernelRootVolume(volumeUUID, owner: owner, receiptDigest: baseline.receipt.request_digest, permit: permit)
        }
    }

    private func verifyBaselineRootMount(root: URL, rootID: String, identity: String, volume: UUID,
                                         baseline: KernelImportedBaseline, owner: KernelCatalogOwner) async throws {
        guard try Self.mountedVolume(root) == volume, let state = try await catalog.kernelObject(itemID: rootID),
              state.owner == owner, state.item.isRoot, !state.item.isDeleted else { throw KernelError.conflict }
        let key = BaselineRootMountVerification.Key(owner: owner, serviceID: profile.serviceID,
            rootPath: root.standardizedFileURL.path, identity: identity, receiptDigest: baseline.receipt.request_digest, volume: volume)
        let remote = try await Self.rootMountVerification.verify(key) { [client, profile] in
            guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: owner.domainID) == identity else {
                throw KernelError.conflict
            }
            let remote = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: state.remoteID)
            let observed = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: "")
            guard remote == baseline.receipt.object, remote.client == profile.clientID,
                  observed.kind == "directory", observed.path.isEmpty,
                  observed.device == remote.observation.device, observed.inode == remote.observation.inode,
                  let physicalID = remote.observation.physical_id, observed.physical_id == physicalID else { throw KernelError.conflict }
            return remote
        }
        guard remote.id == state.remoteID, remote.revision == state.item.eTag, try Self.mountedVolume(root) == volume,
              try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == identity,
              try await catalog.kernelObject(itemID: rootID) == state else { throw KernelError.conflict }
        try await ledger.permitBaselineRootDeviceChange(rootID: rootID, currentIdentity: identity, remoteRoot: remote)
    }

    /// Existing Finder rows only. Every remote receipt is tied to a durable
    /// local intent before sending it. Retrying reconstructs the same batch from
    /// the catalog and those intents, including after a partial NAS commit.
    public func prepareNamespaceBaselineBatch(_ selection: [NamespaceBaselineSelection], root: URL, online: Bool = false) async throws -> [NamespaceBaselineResult] {
        func canCommit() -> Bool { online ? !SyncPauseState.isPaused : SyncPauseState.isUserPaused }
        guard (1...64).contains(selection.count), Set(selection.map(\.id)).count == selection.count,
              canCommit(), let namespace else { throw KernelError.notReady }
        let start = ProcessInfo.processInfo.systemUptime
        var finderTime: TimeInterval = 0
        let domain = await ledger.domainID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        let scope = profile.scope, clientID = profile.clientID
        var candidates: [NamespaceBatchCandidate] = []
        var results: [String: NamespaceBaselineResult] = [:]
        var importedIDs: Set<String> = []
        func held(_ id: String, _ stage: String, _ reason: String) {
            results[id] = .init(nativeID: id, status: "held", revision: nil, stage: stage, reason: reason)
        }
        func ready(_ id: String, _ revision: String) {
            results[id] = .init(nativeID: id, status: "baselinePrepared", revision: revision, stage: nil, reason: nil)
        }
        // The frozen namespace is immutable. Restrict reuse of move proofs to
        // this call; a failed page falls back to each candidate independently.
        var frozen: [String: PreparedNamespaceEntry] = [:]
        for item in selection {
            if let entry = try? await namespace.entry(nativeID: item.id) { frozen[item.id] = entry }
        }
        let frozenIDs = selection.map(\.id).filter { frozen[$0] != nil }
        let resolved = try? await ledger.relocatedNamespacePaths(frozenIDs.compactMap { frozen[$0]?.path },
            epoch: namespace.epoch, sourceSHA256: namespace.sourceSHA256)
        let pagePaths = Dictionary(uniqueKeysWithValues: zip(frozenIDs, resolved ?? []))
        for item in selection {
            var stage = "catalog"
            do {
                guard let expected = try await catalog.item(id: item.id), !expected.isDeleted, !expected.isRoot,
                      let parentID = expected.parentID else { throw KernelError.notReady }
                if let issued = item.takeoverObject {
                    guard online, item.observation == nil, item.revision == issued.revision,
                          issued.client == clientID, issued.native_id == item.id, !issued.deleted,
                          issued.observation.kind == "file", issued.observation.path.utf8.elementsEqual(expected.relativePath.utf8),
                          issued.observation.physical_id != nil else { throw KernelError.conflict }
                    try issued.validateReference(scope: scope, client: clientID, objectID: issued.id)
                }
                if online {
                    stage = "onlineEligibility"
                    guard !expected.isFolder, expected.availabilityPolicy == .cloudOnly,
                          let checkpoint = item.checkpoint else { throw KernelError.notReady }
                    guard expected.relativePath.utf8.elementsEqual(checkpoint.path.utf8),
                          expected.parentID == checkpoint.parent, expected.size == checkpoint.size,
                          expected.cTag == checkpoint.ctag else { throw KernelError.conflict }
                }
                stage = "historyGuard"
                try await ledger.requireLegacyBaselineAccess(nativeID: item.id, path: expected.relativePath)
                stage = "parent"
                let parent = try await ledger.baselineParent(parentID, rootIdentity: rootIdentity, clientID: clientID)
                guard let parentState = try await catalog.kernelObject(itemID: parentID), !parentState.item.isDeleted,
                      parentState.remoteID == parent.record.id, parentState.item.eTag == parent.record.revision,
                      parentState.item.relativePath == (expected.relativePath as NSString).deletingLastPathComponent else {
                    throw KernelError.conflict
                }
                stage = "existingVersion"
                if let localVersion = try await ledger.objectVersion(item.id) {
                    let record = localVersion.record
                    guard !record.deleted, record.parent == parent.record.id,
                          record.observation.path.utf8.elementsEqual(expected.relativePath.utf8),
                          item.revision.map({ $0 == record.revision }) ?? true else { throw KernelError.conflict }
                    // A batch interrupted after local ledger commit reuses the
                    // original intent and asks NAS to revalidate its receipt.
                    if let state = try await catalog.kernelObject(itemID: item.id) {
                        guard state.remoteID == record.id, state.item.eTag == record.revision,
                              expected.eTag == record.revision else { throw KernelError.conflict }
                        ready(item.id, record.revision)
                        continue
                    }
                    importedIDs.insert(item.id)
                }
                stage = "pendingOperation"
                if try await ledger.objectState(item.id) != nil { throw KernelError.inFlight }
                if online, expected.eTag != item.checkpoint?.etag { throw KernelError.conflict }
                stage = "frozenNamespace"
                guard let original = frozen[item.id] else { throw KernelError.notReady }
                let path: String
                if let cached = pagePaths[item.id] { path = cached }
                else { path = try await ledger.relocatedNamespacePath(original.path, epoch: namespace.epoch, sourceSHA256: namespace.sourceSHA256) }
                let entry = original.path == path ? original : try original.relocated(to: path)
                guard expected.eTag == entry.versionHint, expected.relativePath.utf8.elementsEqual(entry.path.utf8),
                      expected.isFolder == (entry.kind == "directory"),
                      (item.takeoverObject.map { $0.parent == parent.record.id && (entry.matches($0.observation) || entry.matchesIssuedTakeover($0)) && (entry.nasReference == nil || entry.nasReference == $0) } ?? (item.revision.map { $0 == entry.nasReference?.revision } ?? (entry.nasReference == nil))) else { throw KernelError.conflict }
                let localPath = expected.fileProviderRelativePath
                stage = "localObservation"
                var local = LocalInventory.inspect(root: root, relativePath: localPath)
                guard local.rootIdentity == rootIdentity else { throw KernelError.conflict }
                switch local.status {
                case "present":
                    stage = "nativeIdentity"
                    let finderStart = ProcessInfo.processInfo.systemUptime
                    defer { finderTime += ProcessInfo.processInfo.systemUptime - finderStart }
                    var observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [localPath], domainID: domain)
                    if observed.first?.status == "identityOrGenerationChanged" {
                        observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [localPath], domainID: domain)
                    }
                    guard let native = observed.first, native.status == "nativeIdentityObserved" else {
                        stage = "nativeIdentity." + (observed.first?.status ?? "unavailable")
                        throw KernelError.notReady
                    }
                    guard native.nativeID == item.id else { throw KernelError.conflict }
                    guard local.rootIdentity == native.local.rootIdentity, local.identity == native.local.identity,
                          local.kind == native.local.kind, local.presence == native.local.presence else {
                        stage = "nativeIdentity.localIdentityChanged"
                        throw KernelError.notReady
                    }
                    // The probe rechecked this generation on both sides of
                    // the system callback. Keep it for the final CAS.
                    local = native.local
                case "ancestorPlaceholder":
                    // File Provider has no leaf dirent below a dormant parent.
                    // The existing catalog row and frozen native ID are the
                    // identity. No open, create or reimport request is issued.
                    break
                case "absent":
                    // The catalog may already know this remote-only child
                    // even though Finder has never materialized its dirent.
                    guard expected.availabilityPolicy == .cloudOnly,
                          try await ledger.nativeIdentityBindings(rootIdentity: rootIdentity, nativeID: item.id).isEmpty else { throw KernelError.notReady }
                default:
                    stage = "localObservation." + local.status
                    throw KernelError.notReady
                }
                if online && !Self.isCloudBaselineFile(local) {
                    held(item.id, "localChanged", "notCloudOnly")
                    continue
                }
                candidates.append(.init(selection: item, expected: expected, entry: entry, parent: parent, local: local,
                                        request: .init(entry: entry, record: item.takeoverObject ?? entry.nasReference)))
            } catch {
                // Only candidates that passed the current identity checks can
                // be sent, including locally imported but unprojected rows.
                importedIDs.remove(item.id)
                held(item.id, stage, String(describing: error))
            }
        }

        if candidates.isEmpty { return selection.compactMap { results[$0.id] } }
        let eligible = ProcessInfo.processInfo.systemUptime
        var pending: [KernelBaselineIntent?] = []
        for candidate in candidates {
            pending.append(try await ledger.baselineIntent(objectID: candidate.selection.id))
        }
        let needsObservation = candidates.indices.filter {
            pending[$0] == nil && candidates[$0].selection.observation == nil &&
                candidates[$0].selection.takeoverObject?.observation.usesSHA256Receipt != true
        }
        var observations: [Int: NASBaselineObservationResult] = [:]
        if !needsObservation.isEmpty {
            let requests = needsObservation.map { candidates[$0].request }
            let replies = try await client.observeBaselineBatch(scope: scope, client: clientID, requests: requests)
            guard replies.count == requests.count else { throw KernelError.unverifiedReceipt }
            for (index, reply) in zip(needsObservation, replies) {
                try reply.validate(for: candidates[index].request, scope: scope, client: clientID)
                observations[index] = reply
            }
        }

        var prepared: [(candidate: NamespaceBatchCandidate, intent: KernelBaselineIntent, submission: NASBaselineSubmission)] = []
        var drafts: [(candidate: NamespaceBatchCandidate, intent: KernelBaselineIntent, seal: String)] = []
        for index in candidates.indices {
            let candidate = candidates[index], id = candidate.selection.id
            do {
                let observation: NASObjectObservation, seal: String
                if let reply = candidate.selection.observation {
                    try reply.validate(for: candidate.request, scope: scope, client: clientID)
                    guard !candidate.expected.isFolder, Self.isCloudBaselineFile(candidate.local),
                          let fresh = reply.observation, let signed = reply.seal, fresh.physical_id != nil,
                          pending[index].map({ $0.request.expected == fresh }) ?? true else { throw KernelError.conflict }
                    observation = fresh
                    seal = signed
                } else if let previous = pending[index] {
                    observation = previous.request.expected
                    seal = ""
                } else if let issued = candidate.selection.takeoverObject, issued.observation.usesSHA256Receipt {
                    // NAS verifies this exact issued revision during the import RPC.
                    observation = issued.observation
                    seal = ""
                } else if let reply = observations[index], let fresh = reply.observation, let signed = reply.seal {
                    observation = fresh
                    seal = signed
                } else {
                    held(id, "nasObservation", observations[index]?.code ?? "unverifiedReceipt")
                    continue
                }
                if let issued = candidate.selection.takeoverObject {
                    guard issued.observation == observation,
                          pending[index].map({ $0.request.expected_revision == issued.revision }) ?? true,
                          observations[index].map({ $0.record == issued }) ?? (pending[index] != nil || issued.observation.usesSHA256Receipt) else {
                        throw KernelError.conflict
                    }
                }
                guard candidate.entry.matches(observation) || candidate.selection.takeoverObject.map(candidate.entry.matchesIssuedTakeover) == true, canCommit() else { throw KernelError.conflict }
                let resident = !candidate.expected.isFolder && candidate.local.presence == .materialized
                let presence: LocalPresence = resident ? .materialized : .placeholder
                let generation: String
                let localSHA: String
                if resident {
                    guard let current = candidate.local.generation, candidate.local.size == observation.size else { throw KernelError.conflict }
                    let scratch = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("BaselineVerification", isDirectory: true)
                    let sha = try await LocalFileWork.run {
                        try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: candidate.expected.fileProviderRelativePath,
                            rootIdentity: rootIdentity, expectedGeneration: current, storage: scratch)
                    }
                    guard sha == observation.sha256 else { throw KernelError.conflict }
                    generation = current
                    localSHA = sha
                } else {
                    generation = "namespace:" + candidate.entry.versionHint
                    localSHA = ""
                }
                let evidence = KernelBaselineObservation(domainID: domain, rootIdentity: rootIdentity, parentID: candidate.expected.parentID,
                    local: .init(objectID: id, path: candidate.entry.path, kind: candidate.expected.isFolder ? .directory : .file,
                                 presence: presence, generation: generation, sha256: resident ? localSHA : nil),
                    namespaceBase: .init(epoch: namespace.epoch, sourceSHA256: namespace.sourceSHA256, versionHint: candidate.entry.versionHint))
                let request = NASBaselineImport(scope: scope, client: clientID, decision: UUID().uuidString, nativeID: id,
                    parent: candidate.parent.record.id, localGeneration: generation, localPresence: presence.rawValue,
                    localSHA256: localSHA, evidenceDigest: try evidence.evidenceDigest(), expected: observation,
                    expectedRevision: candidate.selection.revision)
                let intent: KernelBaselineIntent
                if let saved = pending[index], resident, saved.observation.local.presence == .placeholder {
                    guard saved.observation.namespaceBase == evidence.namespaceBase,
                          saved.observation.rootIdentity == rootIdentity, saved.request.expected == observation,
                          saved.request.expected_revision == candidate.selection.revision,
                          saved.request.parent == request.parent else { throw KernelError.conflict }
                    intent = saved
                } else if importedIDs.contains(id) {
                    guard let saved = pending[index], saved.observation == evidence, saved.request.expected == observation,
                          saved.request.expected_revision == candidate.selection.revision,
                          saved.request.parent == request.parent else { throw KernelError.conflict }
                    intent = saved
                } else {
                    drafts.append((candidate, .init(observation: evidence, request: request), seal))
                    continue
                }
                if online { _ = try await ledger.prepareNamespaceBaselineImport(intent, online: true) }
                prepared.append((candidate, intent, .init(request: intent.request, seal: seal, requireSeal: candidate.selection.observation != nil)))
            } catch {
                held(id, "intent", String(describing: error))
            }
        }
        if !drafts.isEmpty {
            guard canCommit() else { throw KernelError.notReady }
            do {
                let intents = try await ledger.prepareNamespaceBaselineIntents(drafts.map(\.intent), online: online)
                for (draft, intent) in zip(drafts, intents) {
                    prepared.append((draft.candidate, intent, .init(request: intent.request, seal: draft.seal, requireSeal: draft.candidate.selection.observation != nil)))
                }
            } catch let error as KernelError where error == .conflict || error == .inFlight {
                // The batch transaction rolled back. Keep the existing
                // per-object conflict handling for unaffected candidates.
                for draft in drafts {
                    guard canCommit() else { throw KernelError.notReady }
                    do {
                        let intent = try await ledger.prepareNamespaceBaselineImport(draft.intent, online: online)
                        prepared.append((draft.candidate, intent, .init(request: intent.request, seal: draft.seal, requireSeal: draft.candidate.selection.observation != nil)))
                    } catch {
                        held(draft.candidate.selection.id, "intent", String(describing: error))
                    }
                }
            }
        }
        if prepared.isEmpty { return selection.compactMap { results[$0.id] } }
        guard canCommit() else { throw KernelError.notReady }
        let submissions = prepared.map(\.submission)
        let sending = ProcessInfo.processInfo.systemUptime
        let replies = try await client.importBaselineBatch(scope: scope, client: clientID, submissions: submissions)
        let replied = ProcessInfo.processInfo.systemUptime
        guard replies.count == submissions.count, canCommit(),
              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == rootIdentity else {
            throw KernelError.notReady
        }
        var imported: [(candidate: NamespaceBatchCandidate, baseline: KernelImportedBaseline)] = []
        for (entry, reply) in zip(prepared, replies) {
            let id = entry.candidate.selection.id
            try reply.validate(for: entry.submission)
            guard let receipt = reply.receipt else {
                if selection.count == 1 && entry.submission.require_seal == true && reply.code == "retry" { throw NASServiceError.retry }
                held(id, "nasCommit", reply.code ?? "unverifiedReceipt")
                continue
            }
            let current = LocalInventory.inspect(root: root, relativePath: entry.candidate.expected.fileProviderRelativePath)
            guard Self.sameBaselineLocal(entry.candidate.local, current),
                  try await catalog.item(id: id) == entry.candidate.expected else {
                held(id, "localChanged", "conflict")
                continue
            }
            imported.append((entry.candidate, .init(observation: entry.intent.observation, request: entry.intent.request, receipt: receipt)))
        }
        if !imported.isEmpty {
            guard canCommit() else { throw KernelError.notReady }
            func publishGroup(_ group: [(candidate: NamespaceBatchCandidate, baseline: KernelImportedBaseline)]) async throws -> [(String, String)] {
                try await ledger.importBaselineBatch(group.map(\.baseline), online: online)
                var projections: [(state: KernelCatalogObject, expected: RemoteDriveItem)] = []
                for (candidate, baseline) in group {
                    let state = try await NASKernelObjectAdapter.baselineState(nativeID: candidate.selection.id, expected: candidate.expected, ledger: ledger)
                    guard state.item.eTag == baseline.receipt.object.revision else { throw KernelError.conflict }
                    projections.append((state, candidate.expected))
                }
                guard canCommit() else { throw KernelError.notReady }
                if online {
                    for (candidate, _) in group {
                        let current = LocalInventory.inspect(root: root, relativePath: candidate.expected.fileProviderRelativePath)
                        guard Self.sameBaselineLocal(candidate.local, current) else { throw KernelError.conflict }
                    }
                }
                let rows = try await catalog.installKernelBaselines(projections, permit: permit)
                return try rows.map { row in
                    guard let revision = row.eTag else { throw KernelError.unverifiedReceipt }
                    return (row.id, revision)
                }
            }
            func candidateConflict(_ error: Error) -> Bool {
                if let error = error as? KernelError { return error == .conflict || error == .inFlight }
                if let error = error as? KernelCatalogError { return error == .conflictingProjection || error == .parentChanged }
                return false
            }
            do {
                for (id, revision) in try await publishGroup(imported) { ready(id, revision) }
            } catch where online && candidateConflict(error) {
                // Reuse committed intents/receipts. A single racing file must
                // not prevent the other objects in the page from projecting.
                for entry in imported {
                    guard canCommit() else { throw KernelError.notReady }
                    do {
                        for (id, revision) in try await publishGroup([entry]) { ready(id, revision) }
                    }
                    catch where candidateConflict(error) {
                        held(entry.candidate.selection.id, "localChanged", String(describing: error))
                    }
                }
            }
        }
        if online && selection.first?.takeoverObject != nil {
            let end = ProcessInfo.processInfo.systemUptime
            Self.baselineLog.info("takeover items=\(selection.count) eligibleMs=\(Int((eligible-start)*1000)) finderMs=\(Int(finderTime*1000)) prepareMs=\(Int((sending-eligible)*1000)) nasMs=\(Int((replied-sending)*1000)) publishMs=\(Int((end-replied)*1000))")
        }
        return selection.compactMap { results[$0.id] }
    }

    private static func sameBaselineLocal(_ before: LocalInventoryResult, _ after: LocalInventoryResult) -> Bool {
        before.status == after.status && before.rootIdentity == after.rootIdentity && before.identity == after.identity &&
            before.generation == after.generation && before.presence == after.presence
    }

    /// Unresolved legacy work, changed native identity, or changed NAS ancestry
    /// still holds this subtree; no alternate legacy writer is opened.
    private func ensureDirectoryBaseline(nativeID: String, root: URL) async throws {
        guard let row = try await catalog.item(id: nativeID), row.isFolder, !row.isDeleted else { throw KernelCatalogError.parentChanged }
        if let version = try await ledger.objectVersion(nativeID), let state = try await catalog.kernelObject(itemID: nativeID),
           state.remoteID == version.record.id, state.item.eTag == version.record.revision, state.item == row { return }
        if namespace != nil { _ = try await prepareNamespaceObject(nativeID: nativeID, root: root); return }
        let imported = try await NASKernelBaselineImporter.importWithAncestors(nativeID: nativeID, root: root, captures: captures,
            clientID: profile.clientID, ledger: ledger, catalog: catalog, transport: client, permit: permit)
        for baseline in imported {
            let id = baseline.request.native_id
            guard let expected = try await catalog.item(id: id), let version = try await ledger.objectVersion(id) else { throw KernelError.notReady }
            if let state = try await catalog.kernelObject(itemID: id), state.remoteID == version.record.id,
               state.item.eTag == version.record.revision, state.item == expected { continue }
            _ = try await NASKernelObjectAdapter.publishBaseline(nativeID: id, expected: expected, ledger: ledger, catalog: catalog, permit: permit)
        }
        guard let version = try await ledger.objectVersion(nativeID), let state = try await catalog.kernelObject(itemID: nativeID),
              state.remoteID == version.record.id, state.item.eTag == version.record.revision else { throw KernelError.notReady }
    }

    private func adoptNativeFileBaseline(nativeID: String, baseToken: String, key: String, metadataToken: String?, parentID: String,
                                         name: String, path: String, payload: KernelNativePayload, root: URL) async throws -> KernelNativeChange {
        guard let expected = try await catalog.item(id: nativeID), expected.parentID == parentID,
              expected.name == name, expected.relativePath == path else { throw KernelError.conflict }
        let native = try NASKernelNativeFileBase(expected: expected, token: baseToken, callback: payload)
        try await ensureDirectoryBaseline(nativeID: parentID, root: root)
        let health = try await client.health(scopeID: profile.scope, clientID: profile.clientID, expectedServiceID: profile.serviceID)
        guard health.capabilities.contains("legacy-file-baselines") else { throw KernelError.notReady }
        let baseline = try await NASKernelBaselineImporter.importExisting(nativeID: nativeID, root: root, captures: captures,
            clientID: profile.clientID, ledger: ledger, catalog: catalog, transport: client, permit: permit, nativeVersion: native)
        guard let version = try await ledger.objectVersion(nativeID), version.operationID == nil,
              version.record == baseline.receipt.object else { throw KernelError.conflict }
        let (generation, rootIdentity) = try await observeNativeChange(nativeID: nativeID, parentID: parentID, path: path,
            root: root, expectedBody: payload, original: version)
        guard rootIdentity == baseline.observation.rootIdentity else { throw KernelError.conflict }
        let change = KernelNativeChange(id: UUID().uuidString, key: key, baseToken: baseToken, action: "modify",
            generation: generation, rootIdentity: rootIdentity,
            original: version, parentID: parentID, name: name, relativePath: path, payloadID: payload.id, metadataToken: metadataToken)
        // Persist the original native token and complete intent BEFORE changing
        // the published version. A crash after publication can then resume the
        // old callback without passing a stale-version check or reuploading.
        try await ledger.prepareNativeChange(change)
        _ = try await NASKernelObjectAdapter.publishBaseline(nativeID: nativeID, expected: expected, ledger: ledger, catalog: catalog, permit: permit)
        return change
    }

    private func publishStagedNativeBaseline(_ change: KernelNativeChange) async throws {
        let id = change.original.record.native_id
        guard try await catalog.kernelObject(itemID: id) == nil else { return }
        guard let expected = try await catalog.item(id: id), !expected.isFolder,
              let tag = expected.cTag, Data(tag.utf8).base64EncodedString() == change.baseToken,
              try await ledger.objectVersion(id) == change.original else { throw KernelError.conflict }
        _ = try await NASKernelObjectAdapter.publishBaseline(nativeID: id, expected: expected, ledger: ledger, catalog: catalog, permit: permit)
    }

    /// An unchanged filename callback has no content base to reconcile.
    public func confirmUnchangedFileNamespace(_ item: RemoteDriveItem) async throws {
        try await requireCleanupClear(paths: [item.relativePath])
        guard !item.isDeleted, !item.isFolder, !RebuildSourceIdentity.isSystemTrashPath(item.relativePath),
              let version = try await ledger.objectVersion(item.id), !version.record.deleted,
              version.record.native_id == item.id, version.record.observation.path == item.relativePath,
              version.parentID == item.parentID, version.record.revision == item.eTag,
              let state = try await ledger.objectState(item.id), state.currentOperation == version.operationID,
              state.remoteConfirmed, !state.pendingProjection,
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id) == version.record,
              try await ledger.objectVersion(item.id) == version,
              try await ledger.objectState(item.id) == state,
              try await catalog.item(id: item.id) == item else { throw KernelError.notReady }
    }

    public func delivered(_ ready: NASKernelModificationReady) async throws {
        if let content = ready.contentResponse { try await delivered(content) }
        else if let metadata = ready.metadataResponse { try await catalog.recordKernelObjectResponse(metadata, permit: permit) }
    }

    /// The current v2 receipt already covers these captured callback bytes.
    /// Journal only an actual namespace change. Keep the callback capture
    /// intact and leave unrelated Finder fields pending.
    private func confirmMatchingCallback(_ payload: KernelNativePayload, original: KernelObjectVersion,
                                         parentID: String, name: String, path: String, root: URL,
                                         generation: String, rootIdentity: String, baseToken: String,
                                         metadataToken: String?) async throws -> NASKernelModificationReady {
        let id = original.record.native_id
        var expected = original.record
        if original.record.observation.path != path {
            let base = try KernelNativeChange.requestKey(nativeID: id, baseToken: baseToken, action: "modify",
                parentID: parentID, name: name, sha256: nil, metadataToken: metadataToken)
            let predecessor = try await ledger.nativeModificationPredecessor(nativeID: id, baseKey: base)
            let key = try KernelNativeChange.requestKey(nativeID: id, baseToken: baseToken, action: "modify",
                parentID: parentID, name: name, sha256: nil, metadataToken: metadataToken, predecessorOperationID: predecessor)
            let change: KernelNativeChange
            if let existing = try await ledger.nativeChange(key: key) {
                guard existing.original == original, existing.payloadID == nil,
                      existing.rootIdentity == rootIdentity, existing.relativePath == path else { throw KernelError.conflict }
                change = existing
            } else {
                change = .init(id: UUID().uuidString, key: key, baseToken: baseToken, action: "modify",
                    generation: generation, rootIdentity: rootIdentity, original: original, parentID: parentID,
                    name: name, relativePath: path, payloadID: nil, metadataToken: metadataToken, predecessorOperationID: predecessor)
                try await ledger.prepareNativeChange(change)
            }
            _ = try await resumeNativeChange(change)
            guard let receipt = try await ledger.objectMutationReceipt(operationID: change.moveID) else { throw KernelError.notReady }
            expected = receipt.object
        }
        guard expected.native_id == id, expected.id == original.record.id, !expected.deleted,
              expected.observation.path == path, expected.observation.usesSHA256Receipt,
              expected.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5),
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: expected.id) == expected,
              let projection = try await catalog.kernelObject(itemID: id), projection.remoteID == expected.id,
              projection.item.eTag == expected.revision, projection.item.relativePath == path,
              let version = try await ledger.objectVersion(id), version.record == expected, version.parentID == parentID,
              try await ledger.canConfirmCurrentBody(version) else { throw KernelError.notReady }
        let local = LocalInventory.inspect(root: root, relativePath: projection.item.fileProviderRelativePath)
        guard local.rootIdentity == rootIdentity, local.generation == generation else { throw KernelError.notReady }
        return .init(item: projection.item, contentResponse: nil, metadataResponse: nil, confirmedCurrentContents: true)
    }

    public func modify(nativeID: String, baseToken: String, matchesCurrentVersion: Bool, parentID: String, name: String,
                       payload: KernelNativePayload?, root: URL, requestedMTimeNS: Int64? = nil, metadataToken: String? = nil,
                       allowsFirstSyncFolderRename: Bool = false, contentOnlyRetry: Bool = false, namespaceOnly: Bool = false) async throws -> NASKernelModificationReady {
        guard payload == nil || requestedMTimeNS == nil else { throw KernelError.invalidInput }
        if let item = try await catalog.item(id: nativeID) { try await requireCleanupClear(paths: [item.relativePath]) }
        if let item = try await catalog.item(id: nativeID), RebuildSourceIdentity.isSystemTrashPath(item.relativePath) {
            throw KernelError.notReady
        }
        if let parent = try await catalog.item(id: parentID) {
            let target = [parent.isRoot ? "" : parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
            try await requireCleanupClear(paths: [target])
            guard !RebuildSourceIdentity.isSystemTrashPath(target) else { throw KernelError.notReady }
        }
        if namespace != nil, try await ledger.objectVersion(nativeID) == nil {
            guard matchesCurrentVersion else {
                Self.namespaceLog.notice("modify base version differs id=\(nativeID, privacy: .public)")
                throw KernelError.conflict
            }
            _ = try await prepareNamespaceObject(nativeID: nativeID, root: root)
        }
        if namespace != nil { try await ensureDirectoryBaseline(nativeID: parentID, root: root) }
        if let payload {
            guard payload.origin == .nativeCallback, try await ledger.nativePayload(payload.id) == payload else { throw KernelError.invalidInput }
            if let date = try await ledger.pendingFileDate(nativeID: nativeID) {
                // The existing dispatcher owns this intent. Wait only on its
                // exact journal key before reading the successor's base.
                for delay in [100, 250, 500, 1000, 2000, 4000] {
                    if try await ledger.nativeChange(key: date.key, unfinishedOnly: true) == nil { break }
                    try await Task.sleep(for: .milliseconds(delay))
                }
                guard try await ledger.nativeChange(key: date.key, unfinishedOnly: true) == nil else { throw KernelError.busy }
            }
        }
        guard !name.isEmpty, !name.contains("/"), name != ".", name != "..",
              let parent = try await catalog.item(id: parentID), !parent.isDeleted, parent.isFolder else { throw KernelCatalogError.parentChanged }
        let path = [parent.isRoot ? "" : parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        let baseKey = try KernelNativeChange.requestKey(nativeID: nativeID, baseToken: baseToken, action: "modify", parentID: parentID, name: name, sha256: payload?.sha256, requestedMTimeNS: requestedMTimeNS, metadataToken: metadataToken)
        let predecessor = try await ledger.nativeModificationPredecessor(nativeID: nativeID, baseKey: baseKey)
        var key = try KernelNativeChange.requestKey(nativeID: nativeID, baseToken: baseToken, action: "modify", parentID: parentID, name: name, sha256: payload?.sha256, requestedMTimeNS: requestedMTimeNS, metadataToken: metadataToken, predecessorOperationID: predecessor)
        var previous = try await ledger.nativeChange(key: key)
        // Preserve already-journaled requests from before metadata-scoped keys.
        // Completed historical intents must not capture a new A -> B -> A move.
        if previous == nil, metadataToken != nil {
            let legacyKey = try KernelNativeChange.requestKey(nativeID: nativeID, baseToken: baseToken, action: "modify", parentID: parentID, name: name, sha256: payload?.sha256, requestedMTimeNS: requestedMTimeNS)
            if let pending = try await ledger.nativeChange(key: legacyKey, unfinishedOnly: true) {
                key = legacyKey; previous = pending
            }
        }
        if previous == nil, predecessor == nil, matchesCurrentVersion, let payload,
           try await catalog.kernelObject(itemID: nativeID) == nil {
            previous = try await adoptNativeFileBaseline(nativeID: nativeID, baseToken: baseToken, key: key, metadataToken: metadataToken,
                parentID: parentID, name: name, path: path, payload: payload, root: root)
        }
        if let previous { try await publishStagedNativeBaseline(previous) }
        let original: KernelObjectVersion
        if let previous { original = previous.original }
        else {
            let matchesBase = matchesCurrentVersion ? true : try await matchesNamespaceBase(nativeID: nativeID, token: baseToken)
            let matchesContinuation = matchesBase ? false : try await ledger.permitsNativeModificationContinuation(nativeID: nativeID, baseToken: baseToken)
            guard let version = try await ledger.objectVersion(nativeID), !version.record.deleted,
                  let state = try await catalog.kernelObject(itemID: nativeID), state.item.eTag == version.record.revision else { throw KernelError.conflict }
            if !matchesBase && !matchesContinuation {
                guard allowsFirstSyncFolderRename, payload == nil, requestedMTimeNS == nil,
                      version.parentID == parentID, version.record.observation.path != path else { throw KernelError.conflict }
                try await verifyFirstSyncFolderRename(version, state: state)
            }
            original = version
        }
        // Legacy MD5 projections still couple a metadata delivery to native byte
        // confirmation. Keep their original verification and response contract.
        let namespaceReceipt = original.record.observation.usesSHA256Receipt
        let (generation, rootIdentity) = try await observeNativeChange(nativeID: nativeID, parentID: parentID, path: path, root: root,
            expectedBody: payload, original: original,
            namespaceOnly: namespaceOnly && namespaceReceipt && (previous.map { $0.generation.hasPrefix("namespace:") } ?? matchesCurrentVersion)
                && payload == nil && (requestedMTimeNS != nil || original.record.observation.path != path))
        if let payload, payload.requestID == nativeID, requestedMTimeNS == nil,
           let current = try await ledger.objectVersion(nativeID), current.record.observation.usesSHA256Receipt,
           current.record.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5),
           (previous == nil && current == original) || (previous != nil && current.record.observation.path == path),
           try await ledger.nativeChange(key: key, unfinishedOnly: true) == nil {
            guard try await ledger.canConfirmCurrentBody(current) else { throw KernelError.notReady }
            return try await confirmMatchingCallback(payload, original: current, parentID: parentID, name: name,
                path: path, root: root, generation: generation, rootIdentity: rootIdentity, baseToken: baseToken,
                metadataToken: metadataToken)
        }
        let change: KernelNativeChange
        if let previous {
            if contentOnlyRetry, previous.generation != generation, previous.rootIdentity == rootIdentity,
               Self.onlyFileTimesChanged(previous.generation, generation),
               previous.relativePath == path, previous.parentID == parentID,
               let payload, payload.requestID == nativeID, requestedMTimeNS == nil,
               let version = try await ledger.objectVersion(nativeID), version.operationID == previous.contentID,
               !version.record.deleted, version.record.native_id == nativeID, version.parentID == parentID,
               version.record.observation.path == path, version.record.observation.kind == "file",
               version.record.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5),
               try await ledger.nativeChange(key: previous.key, unfinishedOnly: true) == nil,
               let head = try await ledger.objectState(nativeID), head.currentOperation == previous.contentID,
               head.remoteConfirmed, !head.pendingProjection,
               let projection = try await catalog.kernelObject(itemID: nativeID),
               projection.operationID == previous.contentID, projection.remoteID == version.record.id,
               projection.item.eTag == version.record.revision,
               try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id) == version.record {
                // Finder requested the already committed bytes. Its date stays pending.
                // Never attach a new filesystem generation to the older operation.
                let local = LocalInventory.inspect(root: root, relativePath: projection.item.fileProviderRelativePath)
                guard local.generation == generation, local.rootIdentity == rootIdentity,
                      try await ledger.objectState(nativeID) == head,
                      try await ledger.objectVersion(nativeID) == version,
                      try await catalog.kernelObject(itemID: nativeID) == projection else { throw KernelError.conflict }
                return .init(item: projection.item, contentResponse: nil, metadataResponse: projection, confirmedCurrentContents: true)
            }
            guard previous.generation == generation, previous.rootIdentity == rootIdentity, previous.relativePath == path else { throw KernelError.conflict }
            change = previous
        } else {
            change = .init(id: UUID().uuidString, key: key, baseToken: baseToken, action: "modify", generation: generation, rootIdentity: rootIdentity,
                original: original, parentID: parentID, name: name, relativePath: path, payloadID: payload?.id, requestedMTimeNS: requestedMTimeNS, metadataToken: metadataToken, predecessorOperationID: predecessor)
            try await ledger.prepareNativeChange(change)
        }
        let item = try await resumeNativeChange(change)
        // A metadata-only callback has no local bytes to acknowledge. Finder
        // may already have moved or edited the file while the NAS was committing.
        if namespaceOnly, namespaceReceipt, payload == nil, let target = requestedMTimeNS,
           let head = try await ledger.objectVersion(nativeID), head.operationID == change.timestampID,
           head.record.native_id == nativeID, head.record.id == original.record.id, !head.record.deleted,
           head.record.revision == item.eTag, head.record.observation.path == path,
           head.record.observation.mtime_ns == target {
            return .init(item: item, contentResponse: nil, metadataResponse: nil)
        }
        let final = try await NASNativeIdentityInventory.inspect(root: root, paths: [item.fileProviderRelativePath], domainID: ledger.domainID)[0]
        try KernelNativeIdentityCheck.requireMatch(status: final.status, actual: final.nativeID,
            expected: nativeID, mismatch: KernelError.conflict)
        guard final.local.rootIdentity == rootIdentity,
              KernelNativeIdentityCheck.modificationGeneration(final.local, namespaceOnly: generation.hasPrefix("namespace:")) == generation else { throw KernelError.conflict }
        if change.payloadID != nil {
            guard let payload else { throw KernelError.notReady }
            try await ledger.attachNativeChangeCallback(change, payloadID: payload.id, observedGeneration: generation)
            let response = try await ledger.prepareNativeResponse(payloadID: payload.id, objectID: nativeID, observedGeneration: generation)
            return .init(item: item, contentResponse: .init(item: item, response: response), metadataResponse: nil)
        }
        let metadata = !generation.hasPrefix("namespace:") && !item.isFolder && (original.record.observation.path != path || requestedMTimeNS != nil) ? try await catalog.kernelObject(itemID: nativeID) : nil
        return .init(item: item, contentResponse: nil, metadataResponse: metadata)
    }

    static func onlyFileTimesChanged(_ old: String, _ new: String) -> Bool {
        let keys = ["dev=", "ino=", "birth=", "size=", "mtime=", "ctime="]
        let lhs = old.split(separator: ";"), rhs = new.split(separator: ";")
        guard old != new, lhs.count == keys.count, rhs.count == keys.count else { return false }
        for index in keys.indices {
            let key = keys[index]
            guard lhs[index].hasPrefix(key), rhs[index].hasPrefix(key),
                  lhs[index].count > key.count, rhs[index].count > key.count else { return false }
        }
        return lhs.prefix(4) == rhs.prefix(4)
    }

    /// A rename can arrive while Finder still has its before-first-sync
    /// sentinel for a just-created folder. The create receipt supplies its
    /// exact remote revision, which the normal move transaction must still CAS.
    private func verifyFirstSyncFolderRename(_ version: KernelObjectVersion, state: KernelCatalogObject) async throws {
        let record = version.record
        guard record.observation.kind == "directory", let id = version.operationID, state.operationID == id,
              state.remoteID == record.id, state.item.relativePath == record.observation.path,
              let creation = try await ledger.operation(id), creation.action == .createDirectory,
              creation.objectID == record.native_id,
              let head = try await ledger.objectState(record.native_id),
              head.currentOperation == id, head.remoteConfirmed, !head.pendingProjection,
              let request = try await ledger.boundObjectMutation(operationID: id), request.action == "create-directory",
              let receipt = try await ledger.objectMutationReceipt(operationID: id), receipt.object == record else {
            throw KernelError.conflict
        }
        try receipt.validate(for: request)
        let remote = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: record.id)
        try remote.validateReference(scope: profile.scope, client: profile.clientID, objectID: record.id)
        guard remote == record else { throw KernelError.conflict }
        Self.namespaceLog.notice("first-sync folder rename verified by creation receipt id=\(record.native_id, privacy: .public)")
    }

    /// A later Finder delete may arrive after maintenance or an earlier reply
    /// already removed the catalog row. A committed tombstone is the result;
    /// path absence alone is never sufficient to acknowledge the request.
    public func committedDeletion(nativeID: String) async throws -> RemoteDriveItem? {
        guard let version = try await ledger.objectVersion(nativeID), version.record.deleted else { return nil }
        try await requireCleanupClear(paths: [version.record.observation.path])
        guard let operationID = version.operationID,
              let operation = try await ledger.operation(operationID), operation.action == .deleteRemote,
              let request = try await ledger.boundObjectMutation(operationID: operationID), request.action == "delete",
              let receipt = try await ledger.objectMutationReceipt(operationID: operationID), receipt.object.deleted else { throw KernelError.unverifiedReceipt }
        try receipt.validate(for: request)
        let head = try await ledger.objectState(operation.objectID)
        guard let head, head.currentOperation == operationID, head.remoteConfirmed, !head.pendingProjection else {
            NSLog("BinDrive deletion reply waiting head=%@ expected=%@ committed=%d projectionPending=%d", head?.currentOperation ?? "nil", operationID,
                head?.remoteConfirmed == true, head?.pendingProjection == true)
            throw KernelError.notReady
        }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        guard let state = try await catalog.kernelObject(itemID: nativeID), state.owner == owner,
              state.operationID == operationID, state.item.isDeleted, !state.item.isRoot,
              state.remoteID == version.record.id, state.item.eTag == version.record.revision,
              state.item.relativePath == version.record.observation.path,
              try await catalog.item(id: nativeID) == nil else { throw KernelError.notReady }
        return state.item
    }

    /// Reimport may still be delivering a callback for an item the user has
    /// since deleted. Only a matching committed tombstone plus actual local
    /// absence can finish that stale import. Any staged bytes are retained and
    /// must match the deleted version; a newer edit remains held for recovery.
    func finishDeletedReimport(contents: URL?, requestID: String, nativeID: String, path: String, isFolder: Bool, root: URL) async throws -> Bool {
        guard LocalInventory.inspect(root: root, relativePath: path).status == "absent",
              let deleted = try await committedDeletion(nativeID: nativeID), deleted.relativePath == path,
              deleted.isFolder == isFolder else { return false }
        if let contents {
            guard !isFolder, let version = try await ledger.objectVersion(nativeID) else { throw KernelError.conflict }
            let payload = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: "deleted-import:" + requestID,
                root: root, storage: captures, ledger: ledger, permit: permit)
            guard version.record.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5) else { throw KernelError.conflict }
        }
        let after = LocalInventory.inspect(root: root, relativePath: path)
        guard after.status == "absent" else {
            NSLog("BinDrive deleted import changed during capture status=%@", after.status)
            throw KernelError.notReady
        }
        return true
    }

    /// A deletion rejected by Finder may restore the remote version. Keep a durable
    /// copy of differing resident bytes first, reusable across callbacks and restarts.
    static func protectRejectedDeletionBody(itemID: String, root: URL, path: String, rootID: String,
                                           generation: String, observation: NASObjectObservation,
                                           storage: URL, ledger: SyncKernelStore) async throws {
        let scope = await ledger.scopeID
        let digest = try await LocalFileWork.run {
            try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: path,
                rootIdentity: rootID, expectedGeneration: generation, storage: storage)
        }
        if digest == observation.sha256 { return }
        let identity = [scope, rootID, itemID, generation, digest].joined(separator: "\0")
        let id = "reject-delete-" + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        if let prior = try await ledger.nativePayload(id) {
            let intent = LocalUploadIntent(scopeID: scope, relativePath: path, sourceGeneration: generation,
                byteCount: prior.byteCount, snapshotName: prior.captureID, expectedMD5: prior.md5)
            let saved = try await LocalFileWork.run { try LocalUploadSnapshotter.serviceSHA256(captures: storage, intent: intent) }
            guard prior.origin == .localObservation, prior.requestID == itemID, prior.sha256 == digest,
                  saved == digest else { throw KernelError.conflict }
            return
        }
        let body = try await LocalFileWork.run {
            try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: path, storage: storage, expectedRootIdentity: rootID)
        }
        guard body.sourceGeneration == generation else { throw KernelError.conflict }
        let saved = try await NASKernelNativeAdapter.retain(body, requestID: itemID, origin: .localObservation,
            payloadID: id, storage: storage, ledger: ledger)
        guard saved.sha256 == digest else { throw KernelError.conflict }
    }

    /// Return the system's rejected-deletion response only for a verified live NAS head.
    public func shouldRejectSupersededDeletion(_ item: RemoteDriveItem, root: URL,
                                                baseToken: String, matchesCurrentVersion: Bool) async throws -> Bool {
        guard !item.isRoot, !item.isDeleted, !RebuildSourceIdentity.isSystemTrashPath(item.relativePath) else { return false }
        try await requireCleanupClear(paths: [item.relativePath])
        let path = item.fileProviderRelativePath
        let occupant = LocalInventory.inspect(root: root, relativePath: path)
        guard let rootID = occupant.rootIdentity else { return false }
        var occupantOwner: String?
        var retiredBinding = false
        if occupant.status == "absent" {
            guard !item.isFolder, !matchesCurrentVersion,
                  try await !matchesNamespaceBase(nativeID: item.id, token: baseToken) else { return false }
        } else {
            guard occupant.status == "present", occupant.kind == (item.isFolder ? .directory : .file),
                  occupant.presence == .materialized, let identity = occupant.identity else { return false }
            occupantOwner = try await ledger.nativeIdentityOwner(rootIdentity: rootID, localIdentity: identity)
            if let owner = occupantOwner, owner != item.id {
                guard !item.isFolder, try await ledger.objectVersion(owner)?.record.deleted == true else { return false }
                retiredBinding = true
            }
        }
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID) == rootID else { return false }
        let bindings = try await ledger.nativeIdentityBindings(rootIdentity: rootID, nativeID: item.id)
        // A live file can temporarily report a zero birth time. This weaker
        // match may only veto deletion after protecting the resident bytes.
        let protectResident = !item.isFolder && occupant.identity.map { current in
            retiredBinding || occupantOwner == item.id || bindings.contains {
                RebuildSourceIdentity.permitsZeroBirthParentRecheck(frozen: $0.localIdentity, current: current)
            }
        } == true
        guard protectResident || (!bindings.isEmpty && bindings.allSatisfy({
            LocalInventory.confirmsMissingInode(root: root, expectedRootIdentity: rootID, localIdentity: $0.localIdentity)
        })),
              let state = try await ledger.objectState(item.id), state.remoteConfirmed, !state.pendingProjection,
              let version = try await ledger.objectVersion(item.id), version.operationID == state.currentOperation,
              !version.record.deleted, version.record.native_id == item.id,
              version.record.revision == item.eTag, version.record.observation.path == item.relativePath,
              let parent = item.parentID else { return false }
        let key = try KernelNativeChange.requestKey(nativeID: item.id, baseToken: baseToken, action: "delete",
            parentID: parent, name: item.name, sha256: nil)
        guard try await ledger.nativeChange(key: key) == nil else { return false }
        let live = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id)
        try live.validateReference(scope: profile.scope, client: profile.clientID, objectID: version.record.id)
        guard !live.deleted, live.native_id == item.id, live.parent == version.record.parent,
              live == version.record || (item.isFolder && live.observation.isSameDirectoryIgnoringTimes(as: version.record.observation)),
              try await ledger.objectState(item.id) == state, try await catalog.item(id: item.id) == item,
              try await ledger.nativeChange(key: key) == nil else { return false }
        if protectResident {
            guard let generation = occupant.generation else { return false }
            try await Self.protectRejectedDeletionBody(itemID: item.id, root: root, path: path, rootID: rootID,
                generation: generation, observation: live.observation, storage: captures, ledger: ledger)
            guard try await ledger.objectState(item.id) == state, try await catalog.item(id: item.id) == item,
                  try await ledger.nativeChange(key: key) == nil else { return false }
        }
        if let identity = occupant.identity,
           try await ledger.nativeIdentityOwner(rootIdentity: rootID, localIdentity: identity) != occupantOwner { return false }
        let after = LocalInventory.inspect(root: root, relativePath: path)
        return after.status == occupant.status && after.identity == occupant.identity
            && after.rootIdentity == rootID && after.generation == occupant.generation
    }

    private func verifyDeletionSources(root: URL, expectedRootIdentity: String, originalPath: String,
                                       kind: ObjectKind, nativeID: String, verifiedTrashIdentity: String?) async throws {
        let bindings = try await ledger.nativeIdentityBindings(rootIdentity: expectedRootIdentity, nativeID: nativeID)
        var confirmed: [String: String] = [:]
        if kind == .file, LocalInventory.inspect(root: root, relativePath: originalPath).status == "absent" {
            for b in bindings {
                guard let raw = b.localIdentity.split(separator: ";").first(where: { $0.hasPrefix("ino=") }),
                      let inode = UInt64(raw.dropFirst(4)),
                      let url = LocalInventory.itemURL(root: root, expectedRootIdentity: expectedRootIdentity, inode: inode, kind: .file) else { continue }
                let path = String(url.path.dropFirst(root.standardizedFileURL.path.count + 1))
                guard path != originalPath, !RebuildSourceIdentity.isSystemTrashPath(path), confirmed[path] == nil else { continue }
                let local = LocalInventory.inspect(root: root, relativePath: path)
                guard local.presence == .materialized, let generation = local.generation, let size = local.size else { continue }
                let alias = try SyncKernelStore.successorAlias(prior: nativeID, root: expectedRootIdentity, path: path, generation: generation)
                let creation = try await ledger.successorCreation(alias: alias)
                let candidate: RemoteDriveItem?
                if let creation {
                    guard let head = try await ledger.objectState(creation.objectID), head.remoteConfirmed, !head.pendingProjection else { throw KernelError.notReady }
                    candidate = try await catalog.item(id: creation.objectID)
                } else {
                    candidate = try await catalog.item(relativePath: path)
                }
                guard let candidate else {
                    // Waiting can never authorize deletion. No body read is needed.
                    if creation != nil { throw KernelError.notReady }
                    if try await ledger.hasRejectedDeletionBody(objectID: nativeID, size: size) { throw KernelError.notReady }
                    continue
                }
                guard candidate.id != nativeID,
                      !candidate.isFolder, !candidate.isDeleted,
                      let version = try await ledger.objectVersion(candidate.id), !version.record.deleted,
                      version.record.revision == candidate.eTag, version.record.observation.path == path else { continue }
                let native = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: ledger.domainID)[0]
                guard native.status == "nativeIdentityObserved", native.nativeID == candidate.id,
                      native.local.rootIdentity == expectedRootIdentity, native.local.presence == .materialized,
                      native.local.generation == generation,
                      native.local.size == version.record.observation.size else { continue }
                if creation?.contentSHA256 != version.record.observation.sha256 {
                    let storage = captures
                    let digest = try await LocalFileWork.run {
                        try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: path, rootIdentity: expectedRootIdentity,
                            expectedGeneration: generation, storage: storage)
                    }
                    guard digest == version.record.observation.sha256 else { continue }
                }
                guard try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id) == version.record,
                      LocalInventory.inspect(root: root, relativePath: path).generation == generation else { continue }
                // Remember the confirmed successor only for this invocation. Its
                // generation is checked again by the final synchronous path walk.
                Self.namespaceLog.notice("delete verified independent successor id=\(nativeID, privacy: .public) successor=\(candidate.id, privacy: .public)")
                confirmed[path] = generation
            }
        }
        try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: expectedRootIdentity,
            originalPath: originalPath, kind: kind, bindings: bindings, verifiedTrashIdentity: verifiedTrashIdentity,
            confirmedSuccessors: confirmed)
    }

    public func delete(nativeID: String, baseToken: String, matchesCurrentVersion: Bool, recursive: Bool, root: URL, systemTrashPath: String? = nil) async throws -> RemoteDriveItem {
        if let item = try await catalog.item(id: nativeID) { try await requireCleanupClear(paths: [item.relativePath]) }
        if let item = try await catalog.item(id: nativeID), RebuildSourceIdentity.isSystemTrashPath(item.relativePath) {
            throw KernelError.notReady
        }
        if let committed = try await committedDeletion(nativeID: nativeID) {
            guard !RebuildSourceIdentity.isSystemTrashPath(committed.relativePath) else { throw KernelError.notReady }
            return committed
        }
        if namespace != nil, try await ledger.objectVersion(nativeID) == nil {
            guard matchesCurrentVersion else {
                Self.namespaceLog.notice("delete base version differs id=\(nativeID, privacy: .public)")
                throw KernelError.conflict
            }
            _ = try await prepareNamespaceObject(nativeID: nativeID, root: root)
        }
        guard let state = try await catalog.kernelObject(itemID: nativeID), !state.item.isRoot,
              let parentID = state.item.parentID else { throw KernelError.notReady }
        let key = try KernelNativeChange.requestKey(nativeID: nativeID, baseToken: baseToken, action: "delete", parentID: parentID, name: state.item.name, sha256: nil)
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID)
        // A stale system deletion can refer to an object which is still in the
        // active root under another path. A matching physical identity is a
        // reason to hold, never proof that this is a safe move or deletion.
        let kind: ObjectKind = state.item.isFolder ? .directory : .file
        var verifiedTrashIdentity: String?
        if let systemTrashPath {
            let parts = systemTrashPath.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == ".Trash", !parts[1].isEmpty,
                  parts[1] != ".", parts[1] != ".." else { throw KernelError.invalidInput }
            let trash = try await NASNativeIdentityInventory.inspect(root: root, paths: [systemTrashPath], domainID: ledger.domainID)[0]
            guard trash.status == "nativeIdentityObserved", trash.nativeID == nativeID,
                  trash.local.rootIdentity == rootIdentity, trash.local.kind == kind,
                  let identity = trash.local.identity else {
                Self.namespaceLog.notice("delete trash identity not verified id=\(nativeID, privacy: .public) status=\(trash.status, privacy: .public)")
                throw KernelError.conflict
            }
            verifiedTrashIdentity = identity
        }
        try await verifyDeletionSources(root: root, expectedRootIdentity: rootIdentity, originalPath: state.item.fileProviderRelativePath, kind: kind,
            nativeID: nativeID,
            verifiedTrashIdentity: verifiedTrashIdentity)
        let change: KernelNativeChange
        if let previous = try await ledger.nativeChange(key: key) {
            guard previous.rootIdentity == rootIdentity else { throw KernelError.conflict }; change = previous
        } else {
            let matchesBase = matchesCurrentVersion ? true : try await matchesNamespaceBase(nativeID: nativeID, token: baseToken)
            guard matchesBase, let version = try await ledger.objectVersion(nativeID), !version.record.deleted,
                  version.record.revision == state.item.eTag else { throw KernelError.conflict }
            if state.item.isFolder, !recursive {
                guard try await catalog.children(parentID: nativeID, offset: 0, limit: 1).isEmpty,
                      try await ledger.objectDescendants(nativeID).isEmpty else { throw KernelError.conflict }
            }
            change = .init(id: UUID().uuidString, key: key, baseToken: baseToken, action: "delete", generation: "delete:" + key,
                rootIdentity: rootIdentity, original: version, parentID: parentID, name: state.item.name, relativePath: state.item.relativePath, payloadID: nil)
            if namespace != nil, recursive, state.item.isFolder {
                let versions = try await ledger.objectDescendants(nativeID)
                let revisions = Dictionary(uniqueKeysWithValues: versions.map { ($0.record.native_id, $0.record.revision) })
                let missing = try await catalog.kernelDeletionBaselineCandidates(itemID: nativeID, revisions: revisions)
                for id in missing {
                    try Task.checkCancellation()
                    _ = try await prepareNamespaceObject(nativeID: id, root: root)
                }
            }
            try await ledger.prepareNativeChange(change)
        }
        return try await resumeNativeChange(change)
    }
}
