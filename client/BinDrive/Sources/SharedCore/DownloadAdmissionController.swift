import Foundation

public struct DownloadAdmissionDeferred: Error, Sendable { public init() {} }

/// One cancellable queue and one timer, independent of the number of waiters.
public actor DownloadAdmissionController {
    public static let shared = DownloadAdmissionController()
    public static let maximumConcurrentDownloads = 6
    private struct Waiter {
        let id: UUID
        let userInitiated: Bool
        let continuation: CheckedContinuation<Void, Error>
    }
    private var waiters: [Waiter] = []
    private var wakeup: Task<Void, Never>?
    private var active = 0
    private var limit = 3
    private var interval: TimeInterval = 0.4
    private var nextStart = Date.distantPast
    private var backoffUntil = Date.distantPast
    private var successes = 0
    private var failures = 0

    public init() {}

    public func acquire(userInitiated: Bool, deferBackgroundWhenBusy: Bool = false) async throws {
        try Task.checkCancellation()
        // Do not consume native File Provider jobs just waiting for this queue.
        // One background waiter/body is enough; foreground callbacks must still
        // be deliverable by the system before our priority queue can help them.
        if deferBackgroundWhenBusy && !userInitiated && (active > 0 || !waiters.isEmpty) {
            throw DownloadAdmissionDeferred()
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waiters.append(Waiter(id: id, userInitiated: userInitiated, continuation: continuation))
                drain()
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
        drain()
    }

    private func drain() {
        wakeup?.cancel()
        wakeup = nil
        guard !waiters.isEmpty else { return }
        // Adaptive background throttling must not let one large background
        // body monopolize all capacity after transient errors. Reserve one
        // bounded extra slot for a foreground open; endpoint backoff remains.
        let foreground = waiters.firstIndex(where: \.userInitiated)
        let allowed = foreground == nil ? limit : min(limit + 1, Self.maximumConcurrentDownloads)
        guard active < allowed else { return }
        let delay = max(nextStart, backoffUntil).timeIntervalSinceNow
        if delay > 0 {
            wakeup = Task {
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
                self.drain()
            }
            return
        }
        let index = foreground ?? 0
        let waiter = waiters.remove(at: index)
        active += 1
        nextStart = Date().addingTimeInterval(interval)
        waiter.continuation.resume()
        drain()
    }

    public func finish(error: Error?) {
        active = max(active - 1, 0)
        // User cancellation and intentional background deferral say nothing
        // about endpoint health and must not penalize global download backoff.
        if let error, !(error is CancellationError), !(error is DownloadAdmissionDeferred),
           (error as NSError).code != NSURLErrorCancelled {
            successes = 0
            failures += 1
            limit = max(limit - 1, 1)
            interval = min(interval * 1.5, 1.5)
            backoffUntil = Date().addingTimeInterval(min(pow(2, Double(min(failures, 4))) * 0.5, 8))
        } else if error == nil {
            failures = 0
            successes += 1
            if successes >= 4 {
                successes = 0
                limit = min(limit + 1, Self.maximumConcurrentDownloads)
                interval = max(interval * 0.75, 0.15)
            }
        }
        drain()
    }
}
