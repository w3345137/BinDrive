import Foundation
import BinDriveCore
import Darwin

/// Rebind only the local ownership record for a server-confirmed native move.
/// The caller must retain access to the sync root for this operation.
public enum NASConfirmedFileMove {
    public static func reconcile(root: URL, journal: LocalUploadIntentJournal,
                                 from old: RemoteDriveItem, to new: RemoteDriveItem) async throws -> Bool {
        guard !old.isFolder, !new.isFolder, old.id == new.id,
              old.relativePath != new.relativePath else { return false }
        let checked = try await LocalFileWork.run { () -> (String, String)? in
            let rootMetadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: "")
            let current = try LocalUploadSnapshotter.metadata(root: root, relativePath: new.relativePath)
            guard rootMetadata.kind == .directory, !rootMetadata.isDataless,
                  current.kind == .file, !current.isDataless,
                  try ReleaseTargetValidator.protection(root: root, relativePath: new.relativePath) == nil else { return nil }
            do {
                _ = try LocalUploadSnapshotter.metadata(root: root, relativePath: old.relativePath)
                return nil
            } catch LocalUploadCaptureError.system(ENOENT) { }
            return (rootMetadata.identity, current.identity)
        }
        guard let checked else { return false }
        return try await journal.rebindFileIdentityAfterConfirmedMove(rootKey: checked.0,
            from: old.relativePath, to: new.relativePath, localIdentity: checked.1)
    }
}

struct LocalFileEventBatch: Sendable {
    let events: [LocalFileEvent]
    let through: UInt64
    let rescan: Bool
}

/// Bounded memory without advancing over discarded events: on overflow close
/// this delivery generation. After its accepted prefix is durable the observer
/// is restarted from that prefix's cursor, replaying everything discarded.
final class LocalFileEventChannel: @unchecked Sendable {
    let stream: AsyncStream<LocalFileEventBatch>
    private let continuation: AsyncStream<LocalFileEventBatch>.Continuation
    private let lock = NSLock()
    private var closed = false
    init(capacity: Int = 64) {
        let pair = AsyncStream<LocalFileEventBatch>.makeStream(bufferingPolicy: .bufferingOldest(max(1, capacity)))
        stream = pair.stream; continuation = pair.continuation
    }
    func send(_ events: [LocalFileEvent], through: UInt64, rescan: Bool) {
        lock.withLock {
            guard !closed else { return }
            switch continuation.yield(LocalFileEventBatch(events: events, through: through, rescan: rescan)) {
            case .dropped, .terminated: closed = true; continuation.finish()
            case .enqueued: break
            @unknown default: closed = true; continuation.finish()
            }
        }
    }
    func finish() { lock.withLock { closed = true; continuation.finish() } }
}

/// Local discovery, durable directory commits and file transfers have separate
/// admission. Reserved current-session slots exclude recovery work. No UI or
/// remote-index refresh is in the critical path. Shutdown joins all owned work
/// instead of assuming that an empty body-transfer table means quiescence.
public actor LocalUploadCoordinator {
    /// Explicitly injected only by an isolated service-engine host. It does not
    /// activate the engine or establish the external cross-process barrier.
    public struct ServiceConfiguration: Sendable {
        public let clientID: String
        public let upload: any NASServiceUploadTransport
        public let equivalence: (any NASServiceEquivalenceTransport)?
        public init(clientID: String, upload: any NASServiceUploadTransport,
                    equivalence: (any NASServiceEquivalenceTransport)? = nil) {
            self.clientID = clientID; self.upload = upload; self.equivalence = equivalence
        }
    }
    /// Upload lanes run concurrently. One of them (lane index 1) serves
    /// current-session work only, so historical recovery can never take every
    /// slot away from a file the user just wrote. Six lanes keep enough bytes in
    /// flight to approach the measured link capacity while staying below
    /// `UploadAdmissionController.maximumConcurrentUploads`.
    public static let uploadLaneCount = 4
    private let reconciliationRequest: String?
    private let journal: LocalUploadIntentJournal
    private let store: MetadataStore
    private let discovery: LocalUploadDiscovery
    private let executor: LocalUploadExecutor
    private let directoryExecutor: LocalDirectoryExecutor
    private let transport: LocalUploadTransport
    private let service: ServiceConfiguration?
    private let writerFence: SyncWriterFence
    private var writerPermit: SyncWriterPermit?
    private let serviceBackend: any NASNewFileBackend
    private let root: URL
    private let rootKey: String
    private let captures: URL
    private let mayRun: @Sendable () -> Bool
    private let committed: @Sendable (RemoteDriveItem) -> Void
    private let failure: @Sendable (String, Int) -> Void
    private var tasks: [Task<Void, Never>] = []
    private var signals: [AsyncStream<Void>.Continuation] = []
    private var discoverySignals: [AsyncStream<Void>.Continuation] = []
    private var uploadSignals: [AsyncStream<Void>.Continuation] = []
    private var directorySignals: [AsyncStream<Void>.Continuation] = []
    private var watcher: LocalFileEventWatcher?
    private var channel: LocalFileEventChannel?
    private var stopping = false
    private var starting = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var lifecycle = UUID()
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var wakeTask: Task<Void, Never>?
    private var wakeDate: Date?
    private var wakeToken: UUID?
    private var liveEventFence: UInt64 = 0
    private var priorityEpoch: Int64 = 0

    public init(backend: any NASNewFileBackend, store: MetadataStore, root: URL, storage: URL,
                reconciliationRequest: String? = nil,
                service: ServiceConfiguration? = nil,
                mayRun: @escaping @Sendable () -> Bool,
                committed: @escaping @Sendable (RemoteDriveItem) -> Void = { _ in },
                failure: @escaping @Sendable (String, Int) -> Void = { _, _ in }) async throws {
        let identity = try await LocalFileWork.run { try LocalUploadSnapshotter.metadata(root: root, relativePath: "") }
        guard identity.kind == .directory, !identity.isDataless else { throw LocalUploadExecutionIssue.scopeChanged }
        let scope = await backend.newFileScopeID
        let storage = try LocalUploadSnapshotter.privateStorageURL(root: root, storage: storage)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let initializationPermit = try SyncWriterFence(directory: storage).acquire(service == nil ? .legacy : .kernel)
        defer { withExtendedLifetime(initializationPermit) {} }
        let journal = try LocalUploadIntentJournal(databaseURL: storage.appendingPathComponent("uploads.sqlite"), scopeID: scope)
        let captures = storage.appendingPathComponent("Captures", isDirectory: true)
        self.journal = journal; self.store = store; self.root = root; self.rootKey = identity.identity; self.captures = captures
        self.reconciliationRequest = reconciliationRequest
        self.service = service; self.serviceBackend = backend
        self.writerFence = SyncWriterFence(directory: storage)
        self.mayRun = mayRun
        self.committed = committed; self.failure = failure
        let transport = LocalUploadTransport()
        self.transport = transport
        let gated = LocalUploadGatedBackend(base: backend, transport: transport)
        discovery = LocalUploadDiscovery(store: store, journal: journal, scopeID: scope,
            root: root, rootKey: identity.identity, captures: captures, reconcileAllFiles: reconciliationRequest != nil, mayRun: mayRun)
        executor = LocalUploadExecutor(backend: gated, store: store, journal: journal,
            scopeID: scope, root: root, captures: captures, mayRun: mayRun, transport: transport)
        directoryExecutor = LocalDirectoryExecutor(backend: gated, store: store, journal: journal,
            root: root, rootKey: identity.identity, scope: scope, transport: transport, mayRun: mayRun)
    }

    public func start() async throws {
        guard tasks.isEmpty, !stopping, !starting else { return }
        starting = true
        let generation = lifecycle
        defer {
            if tasks.isEmpty { writerPermit = nil }
            starting = false
            let waiting = startWaiters; startWaiters.removeAll()
            for waiter in waiting { waiter.resume() }
        }
        // Check before changing checkpoints or launching any worker. The caller
        // still must prove all old processes quiescent before switching to v9.
        writerPermit = try writerFence.acquire(service == nil ? .legacy : .kernel)
        try await journal.requireEngine(service == nil ? .legacy : .nasService)
        if service == nil {
            let recovered = try await journal.requeueSkippedDirectoryConflicts(rootKey: rootKey)
            if recovered > 0 { NSLog("BinDrive requeued %ld directory conflicts for namespace reconciliation", recovered) }
        }
        guard lifecycle == generation, !stopping, !Task.isCancelled else { throw CancellationError() }
        let current = LocalFileEventWatcher.currentEventID
        if let reconciliationRequest {
            try await journal.beginFilesystemReconciliation(rootKey: rootKey, request: reconciliationRequest, eventID: current)
            try await journal.seedRetainedReconciliation(rootKey: rootKey, request: reconciliationRequest, eventID: current)
        }
        liveEventFence = current
        priorityEpoch = try await journal.beginPriorityEpoch()
        if let old = try await journal.fileEventCheckpoint(rootKey: rootKey), old.eventID > current {
            try await journal.resetFileEventHistory(rootKey: rootKey)
        }
        if try await journal.fileEventCheckpoint(rootKey: rootKey) == nil {
            try await journal.recordFileEvents([.init(relativePath: "", eventID: current, flags: 0x20000)],
                rootKey: rootKey, through: current, requiresRescan: true)
        }
        guard lifecycle == generation, !stopping, !Task.isCancelled else { throw CancellationError() }
        // One discovery lane plus `Self.uploadLaneCount` upload lanes. The lane
        // count matches `UploadAdmissionController`'s starting limit; more lanes
        // would only queue inside the admission gate while adding wakeups.
        let lanes = (0..<(Self.uploadLaneCount + 1)).map { _ in AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1)) }
        signals = lanes.map(\.continuation)
        discoverySignals = [lanes[0].continuation]
        uploadSignals = Array(lanes.dropFirst().map(\.continuation))
        tasks.append(Task { [self] in await observe() })
        if service == nil {
            tasks.append(Task { [self] in await reconcileCatalogParents() })
            tasks.append(Task { [self] in await rearmEquivalentPendingCreations() })
        }
        if service == nil { tasks.append(Task { [self] in
            while !Task.isCancelled {
                do {
                    let failures = try await store.transfersForFileProviderBadges(includeCompleted: false)
                        .filter { $0.direction == .upload && $0.status == .failed }.map(\.id)
                    let current = try await journal.settledOrRetryingTransferIDs(failures)
                    try Task.checkCancellation()
                    let changed = try await store.reconcileRetriedUploadPresentation(transferIDs: current)
                    if changed > 0 {
                        NSLog("BinDrive reconciled %ld historical upload warnings against durable intents; queue retained", changed)
                        if let rootID = try await store.rootID(), let root = try await store.item(id: rootID) { committed(root) }
                    }
                } catch {
                    if Task.isCancelled { return }
                    // Presentation retry never gates real uploads.
                    NSLog("BinDrive upload presentation reconciliation deferred")
                }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }) }
        tasks.append(Task { [self] in
            for await _ in lanes[0].stream {
                if Task.isCancelled { return }
                await discoverAvailable()
            }
        })
        if service == nil { tasks.append(Task { [self] in
            // Captured payloads used to be kept forever: 117 GB accumulated on
            // this machine. Drop the ones whose upload the NAS confirmed, whose
            // local original still proves the same generation, and that are old
            // enough to be past any late verification.
            while !Task.isCancelled {
                await retireConfirmedCaptures()
                // A missing original path can be a move, a File Provider
                // placeholder or the only remaining copy of unconfirmed
                // bytes. Retain these captures until independently reconciled.
                try? await Task.sleep(nanoseconds: 5 * 60 * 1_000_000_000)
            }
        }) }
        let live = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        signals.append(live.continuation)
        discoverySignals.append(live.continuation)
        tasks.append(Task { [self] in
            for await _ in live.stream {
                if Task.isCancelled { return }
                await discoverAvailable(realtimeOnly: true)
            }
        })
        for (index, lane) in lanes.dropFirst().enumerated() {
            tasks.append(Task { [self] in
                for await _ in lane.stream {
                    if Task.isCancelled { return }
                    await uploadAvailable(realtimeOnly: index == 1)
                }
            })
        }
        // Directory work is latency-bound on a weak NAS, and every file upload
        // depends on its parent being confirmed. Three general lanes plus one
        // reserved current-session lane keep the tree walk moving without
        // letting recovery starve a directory the user just created.
        for realtimeOnly in service == nil ? [false, false, false, true] : [] {
            let lane = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            signals.append(lane.continuation)
            directorySignals.append(lane.continuation)
            tasks.append(Task { [self] in
                for await _ in lane.stream {
                    if Task.isCancelled { return }
                    await directoriesAvailable(realtimeOnly: realtimeOnly)
                }
            })
        }
        tasks.append(Task { [self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                nudge()
            }
        })
        nudge()
    }

    public func nudge() { for signal in signals { signal.yield(()) } }

    public func confirmedFileMove(from old: RemoteDriveItem, to new: RemoteDriveItem) async throws -> Bool {
        guard !Task.isCancelled else { return false }
        let rebound = try await NASConfirmedFileMove.reconcile(root: root, journal: journal, from: old, to: new)
        if rebound, mayRun() { nudge() }
        return rebound
    }

    /// A software update can make a previously held generation safely
    /// reconcilable. Wake only matching positive receipts or already verified
    /// read-only baselines once per start; the executor still verifies both ends.
    private func rearmEquivalentPendingCreations() async {
        let detail = NASNewFileCommitError.pendingOtherGeneration.localizedDescription
        do {
            let candidates = try await journal.deferredUploads(detail: detail)
            var promoted = 0
            for intent in candidates {
                try Task.checkCancellation()
                guard mayRun(), let record = try await store.fileGenerationRecord(scopeID: intent.scopeID, relativePath: intent.relativePath),
                      record.rootIdentity == rootKey else { continue }
                let acknowledged = record.baseline == nil && record.pending?.positiveCreateResponse != nil
                    && record.pending?.md5 == intent.expectedMD5 && record.pending?.sourceGeneration != intent.sourceGeneration
                let readOnlyBaseline = record.pending == nil && record.baseline?.hasMutationAuthority == false
                    && record.baseline?.md5 == intent.expectedMD5 && record.baseline?.sourceGeneration == intent.sourceGeneration
                guard acknowledged || readOnlyBaseline else { continue }
                try await journal.wakeDeferredUpload(intent, detail: detail)
                promoted += 1
            }
            if promoted > 0 {
                NSLog("BinDrive rearmed %ld equivalent generations for safe verification", promoted)
                for signal in uploadSignals { signal.yield(()) }
            }
        } catch { report(error) }
    }

    private func reconcileCatalogParents() async {
        while !Task.isCancelled {
            var cursor = ""
            do {
                while mayRun(), !Task.isCancelled {
                    let paths = try await journal.unresolvedDirectoryParents(rootKey: rootKey, after: cursor)
                    guard let last = paths.last else { break }
                    var changed = false
                    for path in paths {
                        try Task.checkCancellation()
                        if let item = try await store.item(relativePath: path), item.isFolder {
                            try await journal.parentDirectoryAvailable(rootKey: rootKey, relativePath: item.relativePath)
                            changed = true
                        }
                    }
                    if changed { for signal in directorySignals { signal.yield(()) } }
                    cursor = last
                    try await Task.sleep(for: .milliseconds(250))
                }
                try await Task.sleep(for: .seconds(60))
            } catch {
                if Task.isCancelled { return }
                report(error)
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
    }

    public func authenticatedTransportRecovered() async {
        await transport.authenticatedRecovery()
        nudge()
    }

    public func directoryHoldDescription() async throws -> String {
        try await journal.directoryHoldDescription(rootKey: rootKey)
    }

    public func blockingDirectoryCount() async throws -> Int {
        try await journal.blockedFileObservations(rootKey: rootKey) + journal.blockedDirectoryJobs(rootKey: rootKey)
    }

    public func stop() async {
        if stopping {
            await withCheckedContinuation { stopWaiters.append($0) }
            return
        }
        stopping = true
        lifecycle = UUID()
        if starting { await withCheckedContinuation { startWaiters.append($0) } }
        let owned = tasks + (wakeTask.map { [$0] } ?? [])
        for task in owned { task.cancel() }
        watcher?.stop(); channel?.finish()
        for signal in signals { signal.finish() }
        for task in owned { await task.value }
        writerPermit = nil
        watcher = nil; channel = nil; tasks.removeAll(); signals.removeAll()
        discoverySignals.removeAll(); uploadSignals.removeAll(); directorySignals.removeAll()
        wakeTask = nil; wakeDate = nil; wakeToken = nil; stopping = false
        let waiting = stopWaiters; stopWaiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }

    private func observe() async {
        while !Task.isCancelled {
            do {
                let checkpoint = try await journal.fileEventCheckpoint(rootKey: rootKey)
                let channel = LocalFileEventChannel()
                let watcher = try LocalFileEventWatcher(root: root, since: checkpoint?.eventID) { events, through, rescan in
                    channel.send(events, through: through, rescan: rescan)
                }
                self.channel = channel; self.watcher = watcher
                for await batch in channel.stream {
                    if Task.isCancelled { break }
                    var durable = false
                    while !durable && !Task.isCancelled {
                        do {
                            try await journal.recordFileEvents(batch.events, rootKey: rootKey, through: batch.through, requiresRescan: batch.rescan,
                                now: Date().addingTimeInterval(0.5))
                            durable = true
                            for signal in discoverySignals { signal.yield(()) }
                            scheduleWake(at: Date().addingTimeInterval(0.6))
                        } catch {
                            report(error)
                            do { try await Task.sleep(for: .seconds(2)) } catch { break }
                        }
                    }
                }
                watcher.stop(); channel.finish()
                self.watcher = nil; self.channel = nil
            } catch {
                report(error)
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private func discoverAvailable(realtimeOnly: Bool = false) async {
        while mayRun(), !Task.isCancelled {
            do {
                let fence: UInt64? = realtimeOnly ? liveEventFence : nil
                switch try await discovery.runOne(realtimeOnly: realtimeOnly, eventFence: liveEventFence, priorityEpoch: priorityEpoch) {
                case .idle:
                    if let next = try await journal.nextFileObservationDate(rootKey: rootKey, realtimeOnly: realtimeOnly, afterEventID: fence) {
                        scheduleWake(at: next)
                    } else if !realtimeOnly, try await journal.outstandingFileObservations(rootKey: rootKey) == 0,
                       let checkpoint = try await journal.fileEventCheckpoint(rootKey: rootKey), checkpoint.needsRescan {
                        try await journal.finishFileEventRescan(rootKey: rootKey, through: checkpoint.eventID)
                    }
                    return
                case .captured:
                    for signal in uploadSignals { signal.yield(()) }
                case .directoryQueued:
                    for signal in directorySignals + discoverySignals { signal.yield(()) }
                case .handled, .deferred: break
                }
                // Backfill can contain hundreds of thousands of durable
                // observations. Yield between items so its database writes do
                // not monopolize the machine; the separate live lane remains
                // unthrottled and pending work is never discarded.
                if !realtimeOnly { try await Task.sleep(for: .milliseconds(10)) }
            } catch { report(error); return }
        }
    }

    private func uploadAvailable(realtimeOnly: Bool) async {
        while mayRun(), !Task.isCancelled {
            do {
                if let service {
                    let permit = try await transport.begin()
                    let progressed: Bool
                    do {
                        progressed = try await NASServiceUploadWorker.runOne(clientID: service.clientID,
                            root: root, captures: captures, backend: serviceBackend, store: store,
                            journal: journal, transport: service.upload, legacyTransport: service.equivalence,
                            priorityEpoch: priorityEpoch, realtimeOnly: realtimeOnly, mayRun: mayRun)
                        await transport.succeeded(permit)
                    } catch {
                        if error is CancellationError { await transport.cancelled(permit) }
                        else { await transport.failed(permit, error: error) }
                        throw error
                    }
                    if !progressed {
                        if let next = try await journal.nextUploadAttemptDate(priorityEpoch: priorityEpoch, realtimeOnly: realtimeOnly) {
                            scheduleWake(at: next)
                        }
                        return
                    }
                    continue
                }
                switch try await executor.runOne(priorityEpoch: priorityEpoch, realtimeOnly: realtimeOnly) {
                case .idle:
                    if let network = await transport.nextRequestDate(), network > Date() {
                        scheduleWake(at: network)
                        return
                    }
                    if let next = try await journal.nextUploadAttemptDate(priorityEpoch: priorityEpoch, realtimeOnly: realtimeOnly) {
                        let network = await transport.nextRequestDate()
                        scheduleWake(at: network.map { max(next, $0) } ?? next)
                    }
                    return
                case .reobserve:
                    for signal in discoverySignals { signal.yield(()) }
                case .deferred: break
                case let .remoteCommitted(item): committed(item)
                }
            } catch {
                if !(error is LocalUploadConnectionWait) { report(error) }
                if service != nil {
                    if let network = await transport.nextRequestDate(), network > Date() {
                        scheduleWake(at: network)
                    } else if let next = try? await journal.nextUploadAttemptDate(priorityEpoch: priorityEpoch, realtimeOnly: realtimeOnly) {
                        scheduleWake(at: next)
                    }
                }
                return
            }
        }
    }

    private func directoriesAvailable(realtimeOnly: Bool) async {
        while mayRun(), !Task.isCancelled {
            do {
                let fence: UInt64? = realtimeOnly ? liveEventFence : nil
                switch try await directoryExecutor.runOne(realtimeOnly: realtimeOnly, afterEventID: fence) {
                case .idle:
                    if let network = await transport.nextRequestDate(), network > Date() {
                        scheduleWake(at: network)
                        return
                    }
                    if let next = try await journal.nextDirectoryDate(rootKey: rootKey, realtimeOnly: realtimeOnly, afterEventID: fence) {
                        let network = await transport.nextRequestDate()
                        scheduleWake(at: network.map { max(next, $0) } ?? next)
                    }
                    return
                case .deferred: break
                case .blocked: failure("BinDrive.LocalDirectoryConflict", 409)
                case let .committed(item): committed(item); nudge()
                }
            } catch { report(error); return }
        }
    }

    private func report(_ error: Error) {
        if error is CancellationError { return }
        let ns = error as NSError
        // Error bodies/URLs can contain credentials. Client diagnostics receive
        // only structured domain/code here, never a request URL or body.
        failure(ns.domain, ns.code)
    }

    private func scheduleWake(at date: Date) {
        guard !stopping, !Task.isCancelled else { return }
        let due = max(date, Date().addingTimeInterval(0.5))
        if let wakeDate, wakeDate <= due { return }
        wakeTask?.cancel()
        let token = UUID(); wakeToken = token; wakeDate = due
        wakeTask = Task { [self] in
            do { try await Task.sleep(for: .seconds(max(0, due.timeIntervalSinceNow))) } catch { return }
            guard wakeToken == token, !Task.isCancelled else { return }
            wakeTask = nil; wakeDate = nil; wakeToken = nil
            nudge()
        }
    }

    /// Removes captures that are provably redundant: the NAS confirmed the
    /// upload, the file is still the same generation locally, and the intent is
    /// past the grace period. A capture that fails any check stays in place.
    private func retireConfirmedCaptures(grace: TimeInterval = 2 * 60 * 60) async {
        guard mayRun(), !Task.isCancelled else { return }
        let candidates = (try? await journal.retirableCaptures(olderThan: grace)) ?? []
        guard !candidates.isEmpty else { return }
        var retired = 0
        for candidate in candidates {
            guard mayRun(), !Task.isCancelled else { return }
            let url = captures.appendingPathComponent(candidate.snapshotName)
            var info = stat()
            guard candidate.snapshotName.hasSuffix(".body"),
                  UUID(uuidString: String(candidate.snapshotName.dropLast(5))) != nil,
                  lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_uid == geteuid(),
                  info.st_size == candidate.byteCount else { continue }
            // The NAS already confirmed this content. Re-checking the local
            // generation only looked safe: cloud-only ancestors make the check
            // throw, so nothing was ever retired. The capture is a redundant
            // copy at this point; a later local edit creates its own intent.
            do {
                try FileManager.default.removeItem(at: url)
                try await journal.markCaptureRetired(candidate.intentID)
                retired += 1
            } catch { continue }
        }
        if retired > 0 {
            let bytes = candidates.prefix(retired).reduce(Int64(0)) { $0 + $1.byteCount }
            NSLog("BinDrive retireCaptures count=%d bytes=%lld", retired, bytes)
            failure("已清理 \(retired) 个已确认的上传副本（约 \(bytes / 1_048_576) MB）", 0)
        }
    }
}
