@preconcurrency import FileProvider
import Foundation
import UniformTypeIdentifiers

struct MaterializedSetSnapshot: Sendable, Equatable {
    let fileIdentifiers: [String]
    let directoryIdentifiers: [String]
}

final class MaterializedSetReader: NSObject, NSFileProviderEnumerationObserver, NSFileProviderChangeObserver, @unchecked Sendable {
    // Whole-domain telemetry shares fileproviderd's serial catalog queue with
    // Finder. Bound each page instead of allowing its default large batches.
    var suggestedBatchSize: Int { 256 }
    private let enumerator: NSFileProviderEnumerator
    private let lock = NSLock()
    private var files: Set<String>
    private var directories: Set<String>
    private let startingAnchor: NSFileProviderSyncAnchor?
    private var resultingAnchor: NSFileProviderSyncAnchor?
    var nextAnchor: NSFileProviderSyncAnchor? { lock.withLock { resultingAnchor } }
    private var continuation: CheckedContinuation<MaterializedSetSnapshot, Error>?
    private var finished = false
    private var timeout: Task<Void, Never>?
    private var lastProgressAt = ProcessInfo.processInfo.systemUptime
    private let startedAt = ProcessInfo.processInfo.systemUptime

    convenience init(manager: NSFileProviderManager, anchor: NSFileProviderSyncAnchor? = nil, snapshot: MaterializedSetSnapshot? = nil) {
        self.init(enumerator: manager.enumeratorForMaterializedItems(), anchor: anchor, snapshot: snapshot)
    }

    init(enumerator: NSFileProviderEnumerator, anchor: NSFileProviderSyncAnchor? = nil, snapshot: MaterializedSetSnapshot? = nil) {
        self.enumerator = enumerator
        startingAnchor = anchor
        files = Set(snapshot?.fileIdentifiers ?? [])
        directories = Set(snapshot?.directoryIdentifiers ?? [])
        super.init()
    }

    func read() async throws -> MaterializedSetSnapshot {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let installed = lock.withLock {
                    guard !finished else { return false }
                    self.continuation = continuation
                    return true
                }
                guard installed else { continuation.resume(throwing: CancellationError()); return }
                let timer = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(15)) } catch { return }
                        guard let self else { return }
                        let now = ProcessInfo.processInfo.systemUptime
                        let timedOut = self.lock.withLock {
                            !self.finished && (now - self.lastProgressAt > 90 || now - self.startedAt > 10 * 60)
                        }
                        if timedOut {
                            self.finish(.failure(URLError(.timedOut)))
                            return
                        }
                    }
                }
                lock.withLock { if finished { timer.cancel() } else { timeout = timer } }
                if let startingAnchor {
                    guard enumerator.responds(to: #selector(NSFileProviderEnumerator.enumerateChanges(for:from:))) else {
                        finish(.failure(CocoaError(.featureUnsupported))); return
                    }
                    enumerator.enumerateChanges?(for: self, from: startingAnchor)
                } else {
                    // Capture before full enumeration so concurrent changes
                    // will be replayed on the next incremental read.
                    let captureAnchor = enumerator.currentSyncAnchor ?? { completion in completion(nil) }
                    captureAnchor { [self] anchor in
                        let active = lock.withLock {
                            guard !finished else { return false }
                            resultingAnchor = anchor
                            return true
                        }
                        if active { enumerator.enumerateItems(for: self, startingAt: NSFileProviderPage(Data())) }
                    }
                }
            }
        } onCancel: { self.finish(.failure(CancellationError())) }
    }

    func didEnumerate(_ items: [NSFileProviderItem]) { didUpdate(items) }
    func didUpdate(_ items: [NSFileProviderItem]) {
        lock.withLock {
            guard !finished else { return }
            lastProgressAt = ProcessInfo.processInfo.systemUptime
            for item in items {
                let id = item.itemIdentifier.rawValue
                if item.contentType?.conforms(to: .folder) == true {
                    files.remove(id); directories.insert(id)
                } else { directories.remove(id); files.insert(id) }
            }
        }
    }
    func didDeleteItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) {
        lock.withLock {
            guard !finished else { return }
            lastProgressAt = ProcessInfo.processInfo.systemUptime
            for id in identifiers { files.remove(id.rawValue); directories.remove(id.rawValue) }
        }
    }
    private func snapshot() -> MaterializedSetSnapshot {
        lock.withLock { MaterializedSetSnapshot(fileIdentifiers: files.sorted(), directoryIdentifiers: directories.sorted()) }
    }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        guard !lock.withLock({ finished }) else { return }
        lock.withLock { lastProgressAt = ProcessInfo.processInfo.systemUptime }
        if let nextPage {
            scheduleNextPage { [self] in enumerator.enumerateItems(for: self, startingAt: nextPage) }
        }
        else { finish(.success(snapshot())) }
    }
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        guard !lock.withLock({ finished }) else { return }
        lock.withLock {
            resultingAnchor = anchor
            lastProgressAt = ProcessInfo.processInfo.systemUptime
        }
        if moreComing {
            scheduleNextPage { [self] in enumerator.enumerateChanges?(for: self, from: anchor) }
        }
        else { finish(.success(snapshot())) }
    }
    private func scheduleNextPage(_ request: @escaping @Sendable () -> Void) {
        Task(priority: .utility) { [weak self] in
            // Avoid immediately chaining another catalog request inside the
            // system callback. Partial pages stay private until completion.
            try? await Task.sleep(for: .milliseconds(100))
            guard let self, !self.lock.withLock({ self.finished }) else { return }
            request()
        }
    }
    func finishEnumeratingWithError(_ error: Error) { finish(.failure(error)) }
    private func finish(_ result: Result<MaterializedSetSnapshot, Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<MaterializedSetSnapshot, Error>? in
            guard !finished else { return nil }
            finished = true
            timeout?.cancel(); timeout = nil
            defer { continuation = nil }
            return continuation
        }
        enumerator.invalidate()
        pending?.resume(with: result)
    }
}

@MainActor final class MaterializedSetTracker {
    private let factory: () -> NSFileProviderEnumerator
    private var anchor: NSFileProviderSyncAnchor?
    private var snapshot: MaterializedSetSnapshot?
    var currentAnchorData: Data? { anchor?.rawValue }
    private(set) var didResetExpiredAnchor = false

    init(
        factory: @escaping () -> NSFileProviderEnumerator,
        initialAnchor: NSFileProviderSyncAnchor? = nil,
        initialSnapshot: MaterializedSetSnapshot? = nil
    ) {
        self.factory = factory
        self.anchor = initialAnchor
        self.snapshot = initialSnapshot
    }

    func read() async throws -> MaterializedSetSnapshot {
        didResetExpiredAnchor = false
        let incremental = anchor != nil && snapshot != nil
        let started = ProcessInfo.processInfo.systemUptime
        NSLog("BinDrive materialized query start mode=%@", incremental ? "delta" : "full")
        defer { NSLog("BinDrive materialized query end elapsed=%.3fs", ProcessInfo.processInfo.systemUptime - started) }
        var usedFull = !incremental
        var reader = MaterializedSetReader(enumerator: factory(), anchor: anchor, snapshot: anchor == nil ? nil : snapshot)
        let next: MaterializedSetSnapshot
        do { next = try await reader.read() }
        catch {
            if error is CancellationError { throw error }
            let failure = error as NSError
            let invalidAnchor = failure.domain == NSFileProviderErrorDomain && failure.code == NSFileProviderError.syncAnchorExpired.rawValue
            let unsupported = failure.domain == NSCocoaErrorDomain && failure.code == NSFeatureUnsupportedError
            // A busy daemon/timeout does not invalidate the last good anchor.
            // Falling back to a full scan here doubles the system workload
            // exactly when its catalog queue is already unable to respond.
            guard incremental, invalidAnchor || unsupported else { throw error }
            anchor = nil
            didResetExpiredAnchor = true
            usedFull = true
            reader = MaterializedSetReader(enumerator: factory())
            next = try await reader.read()
        }
        anchor = reader.nextAnchor
        snapshot = next
        NSLog("BinDrive materialized enumeration %@: %ld files, %ld directories", usedFull ? "full" : "delta", next.fileIdentifiers.count, next.directoryIdentifiers.count)
        return next
    }
}

struct PendingUploadConfirmationState: Sendable {
    let isUploaded: Bool?
    let isUploading: Bool?
    var isDownloading: Bool? = nil
    var isKnownUploading: Bool { isUploading == true || (isUploaded == false && isDownloading != true) }
    var needsConfirmation: Bool { isKnownUploading || isUploaded != true }
}

struct PendingSetSnapshot: Sendable {
    let identifiers: [String]
    let uploadStates: [String: PendingUploadConfirmationState]
    let uploadErrors: [String: String]
    let versionErrors: Set<String>
}

final class PendingSetReader: NSObject, NSFileProviderEnumerationObserver, NSFileProviderChangeObserver, @unchecked Sendable {
    private let enumerator: NSFileProviderPendingSetEnumerator
    private let lock = NSLock()
    private var identifiers: [String] = []
    private var uploadStates: [String: PendingUploadConfirmationState] = [:]
    private var uploadErrors: [String: String] = [:]
    private var versionErrors: Set<String> = []
    private let startingAnchor: NSFileProviderSyncAnchor?
    private var resultingAnchor: NSFileProviderSyncAnchor?
    var nextAnchor: NSFileProviderSyncAnchor? { lock.withLock { resultingAnchor } }
    var snapshot: PendingSetSnapshot { lock.withLock {
        PendingSetSnapshot(identifiers: identifiers, uploadStates: uploadStates,
                           uploadErrors: uploadErrors, versionErrors: versionErrors)
    } }
    var legacyVersionErrorIdentifiers: Set<String> { lock.withLock { versionErrors } }
    private let captureDiagnostics: Bool
    private var diagnostics: [[String: String]] = []
    var itemDiagnostics: [[String: String]] { lock.withLock { diagnostics } }
    var uploadStatusDetails: [String: String] { lock.withLock { uploadErrors } }
    var knownUploadingIdentifiers: Set<String> {
        lock.withLock { Set(uploadStates.filter { $0.value.isKnownUploading }.map(\.key)) }
    }
    var uploadConfirmationPendingIdentifiers: Set<String> {
        lock.withLock { Set(uploadStates.filter { $0.value.needsConfirmation }.map(\.key)) }
    }
    private var continuation: CheckedContinuation<[String], Error>?
    private var finished = false
    private var timeout: Task<Void, Never>?

    convenience init(manager: NSFileProviderManager, captureDiagnostics: Bool = false) {
        self.init(enumerator: manager.enumeratorForPendingItems(), captureDiagnostics: captureDiagnostics)
    }

    init(enumerator: NSFileProviderPendingSetEnumerator, captureDiagnostics: Bool = false,
         anchor: NSFileProviderSyncAnchor? = nil, snapshot: PendingSetSnapshot? = nil) {
        self.enumerator = enumerator
        self.captureDiagnostics = captureDiagnostics
        startingAnchor = anchor
        if let snapshot {
            identifiers = snapshot.identifiers; uploadStates = snapshot.uploadStates
            uploadErrors = snapshot.uploadErrors; versionErrors = snapshot.versionErrors
        }
        super.init()
    }

    private var maximumSizeReached = false
    var isMaximumSizeReached: Bool { lock.withLock { maximumSizeReached } }

    func read(timeoutSeconds: Double = 20) async throws -> [String] {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let installed = lock.withLock {
                    guard !finished else { return false }
                    self.continuation = continuation
                    return true
                }
                guard installed else { continuation.resume(throwing: CancellationError()); return }
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(timeoutSeconds)) } catch { return }
                    self?.finish(.failure(URLError(.timedOut)))
                }
                lock.withLock { if finished { timer.cancel() } else { timeout = timer } }
                if !lock.withLock({ finished }) {
                    if let startingAnchor {
                        guard enumerator.responds(to: #selector(NSFileProviderEnumerator.enumerateChanges(for:from:))) else {
                            finish(.failure(CocoaError(.featureUnsupported))); return
                        }
                        enumerator.enumerateChanges?(for: self, from: startingAnchor)
                    } else {
                        let capture = enumerator.currentSyncAnchor ?? { completion in completion(nil) }
                        capture { [self] anchor in
                            let active = lock.withLock {
                                guard !finished else { return false }
                                resultingAnchor = anchor
                                return true
                            }
                            if active { enumerator.enumerateItems(for: self, startingAt: NSFileProviderPage(Data())) }
                        }
                    }
                }
            }
        } onCancel: { self.finish(.failure(CancellationError())) }
    }

    func didEnumerate(_ updatedItems: [NSFileProviderItem]) { didUpdate(updatedItems) }
    func didUpdate(_ updatedItems: [NSFileProviderItem]) {
        lock.withLock {
            guard !finished else { return }
            for item in updatedItems {
                let id = item.itemIdentifier.rawValue
                if !identifiers.contains(id) { identifiers.append(id) }
                uploadErrors.removeValue(forKey: id)
                versionErrors.remove(id)
                if captureDiagnostics {
                    diagnostics.removeAll { $0["id"] == id }
                    diagnostics.append([
                        "id": item.itemIdentifier.rawValue, "name": item.filename,
                        "parentID": item.parentItemIdentifier.rawValue,
                        "contentVersion": item.itemVersion?.contentVersion.base64EncodedString() ?? "",
                        "metadataVersion": item.itemVersion?.metadataVersion.base64EncodedString() ?? ""
                    ])
                }
                uploadStates[item.itemIdentifier.rawValue] = PendingUploadConfirmationState(
                    isUploaded: item.isUploaded, isUploading: item.isUploading, isDownloading: item.isDownloading)
                if let value = item.uploadingError ?? nil {
                    let error = value as NSError
                    if error.domain == NSFileProviderErrorDomain,
                       error.code == NSFileProviderError.versionNoLongerAvailable.rawValue {
                        versionErrors.insert(item.itemIdentifier.rawValue)
                    }
                    uploadErrors[id] = "\(item.filename) · \(error.domain) (\(error.code))：\(error.localizedDescription.prefix(500))"
                }
            }
        }
    }

    func didDeleteItems(withIdentifiers removed: [NSFileProviderItemIdentifier]) {
        lock.withLock {
            guard !finished else { return }
            let ids = Set(removed.map(\.rawValue))
            identifiers.removeAll { ids.contains($0) }
            diagnostics.removeAll { ids.contains($0["id"] ?? "") }
            for id in ids { uploadStates.removeValue(forKey: id); uploadErrors.removeValue(forKey: id); versionErrors.remove(id) }
        }
    }

    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        guard !lock.withLock({ finished }) else { return }
        lock.withLock { resultingAnchor = anchor }
        if moreComing { enumerator.enumerateChanges?(for: self, from: anchor) }
        else {
            let capped = enumerator.isMaximumSizeReached
            lock.withLock { maximumSizeReached = capped }
            finish(.success(lock.withLock { identifiers }))
        }
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        guard !lock.withLock({ finished }) else { return }
        if let nextPage {
            enumerator.enumerateItems(for: self, startingAt: nextPage)
            return
        }
        let capped = enumerator.isMaximumSizeReached
        lock.withLock { maximumSizeReached = capped }
        finish(.success(lock.withLock { identifiers }))
    }

    func finishEnumeratingWithError(_ error: Error) { finish(.failure(error)) }

    private func finish(_ result: Result<[String], Error>) {
        let (pending, timer) = lock.withLock { () -> (CheckedContinuation<[String], Error>?, Task<Void, Never>?) in
            guard !finished else { return (nil, nil) }
            finished = true
            let pending = continuation
            continuation = nil
            let timer = timeout
            timeout = nil
            return (pending, timer)
        }
        guard let pending else { return }
        timer?.cancel()
        enumerator.invalidate()
        pending.resume(with: result)
    }
}

/// Apple's pending-set enumerator supports change anchors just like the
/// materialized set. A capped pending view is incomplete; refresh that bounded
/// view rather than diffing a partial set against a large, changing domain.
/// Only an uncapped full read can establish a complete snapshot again.
@MainActor final class PendingSetTracker {
    private let factory: () -> NSFileProviderPendingSetEnumerator
    private var anchor: NSFileProviderSyncAnchor?
    private var snapshot: PendingSetSnapshot?
    private var wasCapped = false
    private let minimumDeltaCount: Int
    init(minimumDeltaCount: Int = 32, factory: @escaping () -> NSFileProviderPendingSetEnumerator) {
        self.minimumDeltaCount = max(1, minimumDeltaCount)
        self.factory = factory
    }

    func read(timeoutSeconds: Double = 20) async throws -> PendingSetReader {
        let incremental = !wasCapped && anchor != nil && snapshot != nil
        let started = ProcessInfo.processInfo.systemUptime
        NSLog("BinDrive pending query start mode=%@ previousCapped=%d", incremental ? "delta" : "full", wasCapped)
        defer { NSLog("BinDrive pending query end elapsed=%.3fs", ProcessInfo.processInfo.systemUptime - started) }
        var usedFull = !incremental
        var reader = PendingSetReader(enumerator: factory(), anchor: incremental ? anchor : nil,
                                      snapshot: incremental ? snapshot : nil)
        do { _ = try await reader.read(timeoutSeconds: timeoutSeconds) }
        catch {
            let failure = error as NSError
            let invalidAnchor = failure.domain == NSFileProviderErrorDomain && failure.code == NSFileProviderError.syncAnchorExpired.rawValue
            let unsupported = failure.domain == NSCocoaErrorDomain && failure.code == NSFeatureUnsupportedError
            guard incremental, invalidAnchor || unsupported else { throw error }
            anchor = nil; snapshot = nil
            usedFull = true
            reader = PendingSetReader(enumerator: factory())
            _ = try await reader.read(timeoutSeconds: timeoutSeconds)
        }
        try Task.checkCancellation()
        wasCapped = reader.isMaximumSizeReached
        snapshot = reader.snapshot
        // Small pending sets frequently vanish and reappear entirely between
        // samples. A fresh bounded listing avoids reusing an obsolete anchor.
        anchor = !wasCapped && reader.snapshot.identifiers.count >= minimumDeltaCount ? reader.nextAnchor : nil
        NSLog("BinDrive pending enumeration %@: %ld items, capped=%d", usedFull ? "full" : "delta", reader.snapshot.identifiers.count, reader.isMaximumSizeReached)
        return reader
    }
}
