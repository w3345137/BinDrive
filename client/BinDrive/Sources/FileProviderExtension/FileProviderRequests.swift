@preconcurrency import FileProvider
import Foundation
import BinDriveCore

/// Claim and release the system callback under the lock. Invoke it outside
/// the lock so cancellation or reentry cannot reply twice or deadlock.
final class FileProviderReply<Callback>: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: Callback?

    init(_ callback: Callback) { self.callback = callback }

    var hasReplied: Bool { lock.withLock { callback == nil } }

    private func take() -> Callback? {
        lock.withLock {
            defer { callback = nil }
            return callback
        }
    }
}

typealias FileProviderWriteCompletion = FileProviderReply<(NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void>
typealias FileProviderFetchCompletion = FileProviderReply<(URL?, NSFileProviderItem?, Error?) -> Void>

extension FileProviderWriteCompletion {
    @discardableResult
    func value(_ item: NSFileProviderItem?, _ fields: NSFileProviderItemFields, _ fetch: Bool, _ error: Error?) -> Bool {
        guard let callback = take() else { return false }
        callback(item, fields, fetch, error)
        return true
    }
}

extension FileProviderFetchCompletion {
    @discardableResult
    func value(_ url: URL?, _ item: NSFileProviderItem?, _ error: Error?) -> Bool {
        guard let callback = take() else { return false }
        callback(url, item, error)
        return true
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
