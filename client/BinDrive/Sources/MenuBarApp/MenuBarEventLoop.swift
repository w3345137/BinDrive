import Foundation
import CoreFoundation

/// One application-lifetime event lane, dormant when no move is running.
/// Every tap, timer, CGEvent and pointer resource stays on this RunLoop.
/// No continuation of a pointer transaction is scheduled on MainActor.
final class MenuBarEventLoop: @unchecked Sendable {
    static let shared = MenuBarEventLoop()
    private let runLoop: CFRunLoop
    // Accessed only inside RunLoop blocks, including nested tap servicing.
    private var transactionActive = false

    private final class Startup: @unchecked Sendable {
        let ready = DispatchSemaphore(value: 0)
        // Written once by the new thread, published by ready.signal/wait.
        var runLoop: CFRunLoop!
    }

    private init() {
        let startup = Startup()
        let thread = Thread {
            let loop = CFRunLoopGetCurrent()!
            var context = CFRunLoopSourceContext()
            let keepAlive = CFRunLoopSourceCreate(nil, 0, &context)!
            CFRunLoopAddSource(loop, keepAlive, .defaultMode)
            startup.runLoop = loop
            startup.ready.signal()
            CFRunLoopRun()
        }
        thread.name = "BinDrive.MenuBarEvents"
        thread.qualityOfService = .userInteractive
        thread.start()
        startup.ready.wait()
        runLoop = startup.runLoop
    }

    var isCurrent: Bool { CFRunLoopGetCurrent() === runLoop }
    func wakeUp() { CFRunLoopWakeUp(runLoop) }

    func enqueue(_ work: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
            autoreleasepool(invoking: work)
        }
        wakeUp()
    }

    func perform<Value: Sendable>(cancellation: MenuBarMoveCancellation,
        _ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue {
                    defer { cancellation.complete() }
                    do {
                        try cancellation.check()
                        guard !self.transactionActive else {
                            throw NSError(domain: "BinDrive.MenuBar", code: 65)
                        }
                        self.transactionActive = true
                        defer { self.transactionActive = false }
                        continuation.resume(returning: try work())
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            cancellation.cancel()
            self.wakeUp()
        }
    }

    /// Services taps, cancellation and deadlines during the short inter-event
    /// pause. A blocking sleep here would also block physical-input cleanup.
    static func wait(seconds: Double, cancellation: MenuBarMoveCancellation) throws {
        precondition(!Thread.isMainThread)
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            try cancellation.check()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return }
            CFRunLoopRunInMode(.defaultMode, min(remaining, 0.005), true)
        } while true
    }
}

/// The only mutable object shared between UI/task cancellation and the event
/// lane. It never touches an event, AppKit object or pointer resource.
final class MenuBarMoveCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var completed = false
    private let cleanup = DispatchGroup()
    init() { cleanup.enter() }
    func complete() {
        lock.lock()
        let shouldLeave = !completed
        completed = true
        lock.unlock()
        if shouldLeave { cleanup.leave() }
    }
    /// Only used during terminal shutdown, after cancellation. Normal UI,
    /// sleep and refresh paths remain nonblocking.
    func waitForCleanup(seconds: Double) -> Bool {
        precondition(!MenuBarEventLoop.shared.isCurrent)
        return cleanup.wait(timeout: .now() + seconds) == .success
    }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw CancellationError() }
    }
}

/// RunLoop-confined deadline. Retains no pointer or transaction once cancelled.
final class MenuBarEventDeadline {
    private var timer: CFRunLoopTimer?
    init(seconds: Double, fire: @escaping () -> Void) {
        precondition(!Thread.isMainThread)
        let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + seconds,
            0, 0, 0) { _ in fire() }!
        self.timer = timer
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
    }
    func cancel() {
        if let timer { CFRunLoopTimerInvalidate(timer) }
        timer = nil
    }
    deinit { cancel() }
}
