@preconcurrency import CoreGraphics
import Foundation

/// Delivers a synthetic menu-bar event through both the owning process and
/// the current login session. macOS only accepts a drag for some status items
/// after the event has travelled through both event-tap scopes.
/// Confined to MenuBarEventLoop; never accessed from MainActor.
final class MenuBarEventRelay {
    enum RelayError: LocalizedError {
        case eventCreationFailed
        case processTapCreationFailed
        case sessionTapCreationFailed
        case timedOut

        var errorDescription: String? {
            switch self {
            case .eventCreationFailed:
                "无法创建菜单栏事件中继"
            case .processTapCreationFailed:
                "无法连接目标应用的菜单栏事件通道"
            case .sessionTapCreationFailed:
                "无法连接当前会话的菜单栏事件通道"
            case .timedOut:
                "目标应用没有确认菜单栏事件"
            }
        }
    }

    private var activeOperations: [UUID: Operation] = [:]

    func cancelAll() {
        for operation in Array(activeOperations.values) {
            operation.finish(.failure(CancellationError()))
        }
    }

    func deliver(_ event: CGEvent, to pid: pid_t, cancellation: MenuBarMoveCancellation) throws {
        precondition(!Thread.isMainThread)
        try cancellation.check()
        let identifier = UUID()
        let operation = Operation(identifier: identifier, event: event, targetPID: pid) { [weak self] id in
            self?.activeOperations.removeValue(forKey: id)
        }
        activeOperations[identifier] = operation
        do {
            try operation.start()
            let deadline = ProcessInfo.processInfo.systemUptime + 0.150
            while operation.result == nil {
                try cancellation.check()
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { throw RelayError.timedOut }
                CFRunLoopRunInMode(.defaultMode, min(remaining, 0.005), true)
            }
        } catch { operation.finish(.failure(error)) }
        try operation.result!.get()
    }
}

private final class Operation {
    let identifier: UUID

    private let event: CGEvent
    private let targetPID: pid_t
    private let didFinish: (UUID) -> Void
    private let marker: Int64
    private var processTap: CFMachPort?
    private var sessionTap: CFMachPort?
    private var gateTap: CFMachPort?
    private var processSource: CFRunLoopSource?
    private var sessionSource: CFRunLoopSource?
    private var gateSource: CFRunLoopSource?
    private var drainDeadline: MenuBarEventDeadline?
    private(set) var result: Result<Void, Error>?
    private var isFinished = false

    init(
        identifier: UUID,
        event: CGEvent,
        targetPID: pid_t,
        didFinish: @escaping (UUID) -> Void
    ) {
        self.identifier = identifier
        self.event = event
        self.targetPID = targetPID
        self.didFinish = didFinish
        marker = Int64.random(in: 1...Int64.max)
    }

    func start() throws {
        guard let markerEvent = CGEvent(source: nil) else {
            throw MenuBarEventRelay.RelayError.eventCreationFailed
        }
        markerEvent.setIntegerValueField(.eventSourceUserData, value: marker)
        event.setIntegerValueField(.eventSourceUserData, value: marker)

        let processMask = CGEventMask(1) << markerEvent.type.rawValue
        let sessionMask = CGEventMask(1) << event.type.rawValue
        let context = Unmanaged.passUnretained(self).toOpaque()

        guard let processTap = CGEvent.tapCreateForPid(
            pid: targetPID,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: processMask,
            callback: operationProcessTapCallback,
            userInfo: context
        ) else {
            throw MenuBarEventRelay.RelayError.processTapCreationFailed
        }
        self.processTap = processTap

        guard let sessionTap = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: sessionMask,
            callback: operationSessionTapCallback,
            userInfo: context
        ) else {
            throw MenuBarEventRelay.RelayError.sessionTapCreationFailed
        }
        self.sessionTap = sessionTap

        guard let gateTap = CGEvent.tapCreate(tap: .cgSessionEventTap,
            place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: sessionMask, callback: operationGateTapCallback, userInfo: context) else {
            throw MenuBarEventRelay.RelayError.sessionTapCreationFailed
        }
        self.gateTap = gateTap

        let processSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, processTap, 0)
        let sessionSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, sessionTap, 0)
        self.processSource = processSource
        self.sessionSource = sessionSource
        gateSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, gateTap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), processSource, .defaultMode)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), sessionSource, .defaultMode)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), gateSource, .defaultMode)
        CGEvent.tapEnable(tap: processTap, enable: true)
        CGEvent.tapEnable(tap: sessionTap, enable: true)
        CGEvent.tapEnable(tap: gateTap, enable: true)

        markerEvent.postToPid(targetPID)
    }

    func receiveProcessEvent(type: CGEventType, event receivedEvent: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let processTap { CGEvent.tapEnable(tap: processTap, enable: true) }
            return Unmanaged.passUnretained(receivedEvent)
        }
        guard receivedEvent.getIntegerValueField(.eventSourceUserData) == marker else {
            return Unmanaged.passUnretained(receivedEvent)
        }
        guard !isFinished else { return nil }
        if let processTap { CGEvent.tapEnable(tap: processTap, enable: false) }
        event.post(tap: .cgSessionEventTap)
        return nil
    }

    func receiveSessionEvent(type: CGEventType, event receivedEvent: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let sessionTap { CGEvent.tapEnable(tap: sessionTap, enable: true) }
            return Unmanaged.passUnretained(receivedEvent)
        }
        guard receivedEvent.type == event.type,
              receivedEvent.getIntegerValueField(.eventSourceUserData) == marker else {
            return Unmanaged.passUnretained(receivedEvent)
        }
        guard !isFinished else { return nil }
        if let sessionTap { CGEvent.tapEnable(tap: sessionTap, enable: false) }
        event.postToPid(targetPID)
        finish(.success(()))
        // WindowServer has processed the session event. Deliver its targeted
        // copy, but do not leak the synthetic click into the foreground app.
        // This is transport acknowledgement, not a layout commit.
        return nil
    }

    func finish(_ result: Result<Void, Error>) {
        guard !isFinished else { return }
        isFinished = true
        self.result = result
        if case .failure = result, gateTap != nil {
            // Cancellation can race a queued marker/session event. Keep a
            // marker-only tombstone briefly so it cannot become a late down
            // after cleanup or leak into the user's foreground application.
            drainDeadline = MenuBarEventDeadline(seconds: 0.250) { [self] in
                invalidateTaps()
                drainDeadline = nil
            }
        } else { invalidateTaps() }
        didFinish(identifier)
    }

    func receiveGateEvent(type: CGEventType, event receivedEvent: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let gateTap { CGEvent.tapEnable(tap: gateTap, enable: true) }
        }
        if isFinished, receivedEvent.getIntegerValueField(.eventSourceUserData) == marker { return nil }
        return Unmanaged.passUnretained(receivedEvent)
    }

    private func invalidateTaps() {
        if let processTap { CGEvent.tapEnable(tap: processTap, enable: false) }
        if let sessionTap { CGEvent.tapEnable(tap: sessionTap, enable: false) }
        if let gateTap { CGEvent.tapEnable(tap: gateTap, enable: false) }
        if let processSource { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), processSource, .defaultMode) }
        if let sessionSource { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), sessionSource, .defaultMode) }
        if let gateSource { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), gateSource, .defaultMode) }
        if let processTap { CFMachPortInvalidate(processTap) }
        if let sessionTap { CFMachPortInvalidate(sessionTap) }
        if let gateTap { CFMachPortInvalidate(gateTap) }
        processSource = nil
        sessionSource = nil
        gateSource = nil
        processTap = nil
        sessionTap = nil
        gateTap = nil
    }
}

private func operationGateTapCallback(_ proxy: CGEventTapProxy, _ type: CGEventType,
    _ event: CGEvent, _ userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let operation = Unmanaged<Operation>.fromOpaque(userInfo).takeUnretainedValue()
    return operation.receiveGateEvent(type: type, event: event)
}

private func operationProcessTapCallback(
    _ proxy: CGEventTapProxy,
    _ type: CGEventType,
    _ event: CGEvent,
    _ userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let operation = Unmanaged<Operation>.fromOpaque(userInfo).takeUnretainedValue()
    return operation.receiveProcessEvent(type: type, event: event)
}

private func operationSessionTapCallback(
    _ proxy: CGEventTapProxy,
    _ type: CGEventType,
    _ event: CGEvent,
    _ userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let operation = Unmanaged<Operation>.fromOpaque(userInfo).takeUnretainedValue()
    return operation.receiveSessionEvent(type: type, event: event)
}
