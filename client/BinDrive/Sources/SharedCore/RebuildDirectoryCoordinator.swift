import Foundation

/// Drives a File Provider import through its documented folder coordination.
/// It never changes catalog ownership or claims an item. At most one actual
/// coordination is active even if the waiting caller times out or is cancelled.
public final class RebuildDirectoryCoordinator: @unchecked Sendable {
    public enum AdmissionError: Error { case busy, invalidURL }

    public protocol Operation: AnyObject, Sendable {
        func start(url: URL, verify: @escaping @Sendable (URL) throws -> Void,
                   completion: @escaping @Sendable (Error?) -> Void)
        func cancel()
    }

    private final class SystemOperation: Operation, @unchecked Sendable {
        private let coordinator = NSFileCoordinator(filePresenter: nil)

        func start(url: URL, verify: @escaping @Sendable (URL) throws -> Void,
                   completion: @escaping @Sendable (Error?) -> Void) {
            DispatchQueue.global(qos: .utility).async { [coordinator] in
                var coordinationError: NSError?
                var verificationError: Error?
                var entered = false
                coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { coordinatedURL in
                    entered = true
                    do { try verify(coordinatedURL) } catch { verificationError = error }
                }
                completion(coordinationError ?? verificationError ?? (entered ? nil : CocoaError(.fileReadUnknown)))
            }
        }

        func cancel() { coordinator.cancel() }
    }

    private struct Active { let token: UUID; let operation: any Operation }
    private let lock = NSLock()
    private var active: Active?
    private let makeOperation: @Sendable () -> any Operation

    public init() { makeOperation = { SystemOperation() } }
    /// Inject an operation for deterministic cancellation and concurrency tests.
    public init(makeOperation: @escaping @Sendable () -> any Operation) { self.makeOperation = makeOperation }

    @MainActor public func coordinate(url: URL, seconds: Double = 30,
                                      verify: @escaping @Sendable (URL) throws -> Void) async throws {
        guard url.isFileURL, seconds > 0 else { throw AdmissionError.invalidURL }
        let token = UUID()
        do {
            try await BoundedCallback.wait(seconds: seconds) { completion in
                let operation = self.makeOperation()
                let admitted = self.lock.withLock { () -> Bool in
                    guard self.active == nil else { return false }
                    self.active = Active(token: token, operation: operation)
                    return true
                }
                guard admitted else { completion(AdmissionError.busy); return }
                operation.start(url: url, verify: verify) { [self] error in
                    lock.withLock { if active?.token == token { active = nil } }
                    completion(error)
                }
            }
        } catch {
            // Cancellation is a request to the system, not proof the work has
            // ended. Keep the slot until the system operation really returns.
            let operation = lock.withLock { active?.token == token ? active?.operation : nil }
            operation?.cancel()
            throw error
        }
    }
}
