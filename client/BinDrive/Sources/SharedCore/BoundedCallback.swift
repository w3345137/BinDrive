import Foundation

/// A callback may arrive after cancellation/timeout. Resume exactly once and
/// bound our queue wait without pretending the underlying system work stopped.
public final class BoundedCallback: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var continuation: CheckedContinuation<Void, Error>?
    private var timer: Task<Void, Never>?

    private func install(_ continuation: CheckedContinuation<Void, Error>) {
        let existing = lock.withLock { () -> Result<Void, Error>? in
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let existing { continuation.resume(with: existing) }
    }
    private func finish(_ result: Result<Void, Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard self.result == nil else { return nil }
            self.result = result
            timer?.cancel(); timer = nil
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }
    @MainActor public static func wait(seconds: Double = 20,
        start: (@escaping @Sendable (Error?) -> Void) -> Void) async throws {
        let gate = BoundedCallback()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
                let timer = Task {
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    gate.finish(.failure(URLError(.timedOut)))
                }
                gate.lock.withLock {
                    if gate.result == nil { gate.timer = timer } else { timer.cancel() }
                }
                start { error in gate.finish(error.map { .failure($0) } ?? .success(())) }
            }
        } onCancel: { gate.finish(.failure(CancellationError())) }
    }
}

/// Coalesce system work that has no cancellation API. A timed-out caller
/// stops waiting, but the slot and item remain owned until the actual system
/// callback arrives. Otherwise repeated retries can enqueue unbounded copies
/// of the same request in fileproviderd.
public final class OutstandingSystemRequestCoordinator<Value: Sendable>: @unchecked Sendable {
    public enum AdmissionError: Error { case capacity }
    private struct Pending {
        let token: UUID
        var waiters: [UUID: @Sendable (Value?, Error?) -> Void]
    }
    private let lock = NSLock()
    private let maximumPending: Int
    private var pending: [String: Pending] = [:]

    public init(maximumPending: Int) {
        precondition(maximumPending > 0)
        self.maximumPending = maximumPending
    }

    @MainActor public func request(key: String, maximumForCaller: Int, seconds: Double = 20,
                                   start: (@escaping @Sendable (Value?, Error?) -> Void) -> Void) async throws -> Value {
        precondition(!key.isEmpty && maximumForCaller > 0 && maximumForCaller <= maximumPending)
        let waiterID = UUID()
        defer { removeWaiter(key: key, waiter: waiterID) }
        return try await BoundedValueCallback<Value>.wait(seconds: seconds) { completion in
            var launch: UUID?
            let admitted = lock.withLock { () -> Bool in
                if var existing = pending[key] {
                    existing.waiters[waiterID] = completion
                    pending[key] = existing
                    return true
                }
                guard pending.count < maximumForCaller else { return false }
                let token = UUID()
                pending[key] = Pending(token: token, waiters: [waiterID: completion])
                launch = token
                return true
            }
            guard admitted else { completion(nil, AdmissionError.capacity); return }
            if let launch {
                start { [weak self] value, error in self?.finish(key: key, token: launch, value: value, error: error) }
            }
        }
    }

    private func removeWaiter(key: String, waiter: UUID) {
        lock.withLock {
            guard var current = pending[key] else { return }
            current.waiters.removeValue(forKey: waiter)
            pending[key] = current
        }
    }

    private func finish(key: String, token: UUID, value: Value?, error: Error?) {
        let waiters: [@Sendable (Value?, Error?) -> Void] = lock.withLock {
            guard let current = pending[key], current.token == token else { return [] }
            pending.removeValue(forKey: key)
            return Array(current.waiters.values)
        }
        for waiter in waiters { waiter(value, error) }
    }
}

/// Value-returning system callbacks need the same cancellation boundary as
/// void callbacks. A late system reply cannot resume an expired worker.
public final class BoundedValueCallback<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var continuation: CheckedContinuation<Value, Error>?
    private var timer: Task<Void, Never>?

    private func finish(_ result: Result<Value, Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<Value, Error>? in
            guard self.result == nil else { return nil }
            self.result = result
            timer?.cancel(); timer = nil
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }

    @MainActor public static func wait(seconds: Double = 20,
        start: (@escaping @Sendable (Value?, Error?) -> Void) -> Void) async throws -> Value {
        let gate = BoundedValueCallback<Value>()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let existing = gate.lock.withLock { () -> Result<Value, Error>? in
                    if let result = gate.result { return result }
                    gate.continuation = continuation
                    return nil
                }
                if let existing { continuation.resume(with: existing); return }
                let timer = Task {
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    gate.finish(.failure(URLError(.timedOut)))
                }
                gate.lock.withLock {
                    if gate.result == nil { gate.timer = timer } else { timer.cancel() }
                }
                start { value, error in
                    if let error { gate.finish(.failure(error)) }
                    else if let value { gate.finish(.success(value)) }
                    else { gate.finish(.failure(CocoaError(.fileReadUnknown))) }
                }
            }
        } onCancel: { gate.finish(.failure(CancellationError())) }
    }
}
