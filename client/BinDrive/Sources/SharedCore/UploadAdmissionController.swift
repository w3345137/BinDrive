import Foundation

/// Shared by every NAS service in the process. A per-URLSession connection
/// setting cannot limit File Provider's independently-created upload sessions.
public actor UploadAdmissionController {
    public static let shared = UploadAdmissionController()
    /// Measured on this NAS path: one stream ≈ 370 KB/s, six ≈ 2.8 MB/s,
    /// eight ≈ 3.1 MB/s. The byte path keeps scaling well past four, so the old
    /// ceiling of four left most of the link idle. The limit still ramps up one
    /// step per 12 clean uploads and drops back on failure.
    public static let maximumConcurrentUploads = 6
    /// 每多少条干净上传升一档并发。
    static let successesPerStep = 6
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }
    private var waiters: [Waiter] = []
    private var active = 0
    private var limit = 3
    private var successes = 0
    private var failures = 0
    private var nextStart = Date.distantPast
    private var backoffUntil = Date.distantPast
    private var wakeup: Task<Void, Never>?

    public init() {}

    public func acquire() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waiters.append(Waiter(id: id, continuation: continuation))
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
        guard active < limit, !waiters.isEmpty else { return }
        let delay = max(nextStart, backoffUntil).timeIntervalSinceNow
        if delay > 0 {
            wakeup = Task {
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
                self.drain()
            }
            return
        }
        let waiter = waiters.removeFirst()
        active += 1
        nextStart = Date().addingTimeInterval(0.25)
        waiter.continuation.resume()
        drain()
    }

    /// Releases an acquired permit; this schedules later callers, never retries
    /// a write. The service still reconciles an ambiguous remote commit first.
    public func finish(error: Error?) {
        active = max(active - 1, 0)
        if let error, !(error is CancellationError), (error as NSError).code != NSURLErrorCancelled {
            // 只有网络/连通性问题才说明“并发太高”。捕获失败、权限不足、校验
            // 冲突是单文件问题，把它们算进并发惩罚会让限流长期趴在 1–3 档。
            let nsError = error as NSError
            let transportish = nsError.domain == NSURLErrorDomain
                || (nsError.domain == NSPOSIXErrorDomain
                    && [ECONNRESET, ECONNREFUSED, ETIMEDOUT, ENETDOWN, ENETUNREACH, EHOSTUNREACH].contains(Int32(nsError.code)))
            if transportish {
                successes = 0
                failures += 1
                limit = max(limit - 1, 1)
                backoffUntil = Date().addingTimeInterval(min(pow(2, Double(min(failures, 3))) * 0.5, 4))
                NSLog("BinDrive admission limit=%d reason=transport", limit)
            }
        } else if error == nil {
            failures = 0
            successes += 1
            // 每 6 次干净上传升一档，重启或降档后能更快回到目标并发。
            if successes >= Self.successesPerStep {
                successes = 0
                if limit < Self.maximumConcurrentUploads {
                    limit += 1
                    NSLog("BinDrive admission limit=%d reason=ramp", limit)
                }
            }
        }
        drain()
    }
}
