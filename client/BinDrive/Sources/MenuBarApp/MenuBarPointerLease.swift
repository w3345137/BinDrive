@preconcurrency import CoreGraphics
import Foundation

/// Physical deltas survive a short synthetic move. Never restore the stale
/// pre-operation coordinate after the user has moved their mouse.
struct MenuBarPointerMotion {
    static let defaultMaxPassiveDrift: Double = 60
    private(set) var location: CGPoint
    private(set) var cumulativeDistance: Double = 0
    private(set) var ended = false
    private let screens: [CGRect]
    init(location: CGPoint, screens: [CGRect] = []) { self.location = location; self.screens = screens }
    mutating func move(dx: Double, dy: Double) {
        guard !ended, dx.isFinite, dy.isFinite else { return }
        cumulativeDistance += hypot(dx, dy)
        location.x += dx; location.y += dy
        if !screens.isEmpty, !screens.contains(where: { $0.contains(location) }) {
            let point = location
            location = screens.map { screen in
                CGPoint(x: max(screen.minX, min(point.x, screen.maxX - 1)),
                        y: max(screen.minY, min(point.y, screen.maxY - 1)))
            }.min { hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y) } ?? point
        }
    }
    mutating func consume(type: CGEventType, dx: Double, dy: Double) {
        if [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(type) {
            move(dx: dx, dy: dy)
        }
    }
    /// Bartender-style micro-jitter tolerance: passive `mouseMoved` deltas are
    /// absorbed while the cursor is hidden for ~15–40ms and applied on restore,
    /// whereas clicks, drags, keys, scroll, or large cursor sweeps yield immediately.
    static func shouldAbsorbEvent(
        type: CGEventType,
        cumulativeDistance: Double,
        maxPassiveDrift: Double = defaultMaxPassiveDrift
    ) -> Bool {
        type == .mouseMoved && cumulativeDistance.isFinite && cumulativeDistance <= maxPassiveDrift
    }
    mutating func end() -> CGPoint? {
        guard !ended else { return nil }
        ended = true
        return location
    }
}

/// Only hardware can veto acquisition. The combined session table also
/// includes our Command-drag events and can retain their flags after release.
enum MenuBarPhysicalInputGate {
    static func isQuiet(sessionLocked: Bool,
        buttonState: (CGEventSourceStateID, CGMouseButton) -> Bool = { CGEventSource.buttonState($0, button: $1) },
        flagsState: (CGEventSourceStateID) -> CGEventFlags = { CGEventSource.flagsState($0) },
        elapsed: (CGEventSourceStateID, CGEventType) -> Double = { CGEventSource.secondsSinceLastEventType($0, eventType: $1) }
    ) -> Bool {
        let hardware = CGEventSourceStateID.hidSystemState
        guard !sessionLocked,
              (0..<32).allSatisfy({ number in
                  guard let button = CGMouseButton(rawValue: UInt32(number)) else { return true }
                  return !buttonState(hardware, button)
              }),
              flagsState(hardware).intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty else { return false }
        return [CGEventType.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .keyDown, .scrollWheel].allSatisfy {
            elapsed(hardware, $0) >= 0.3
        }
    }
}

/// Bartender-style short pointer transaction: hide only while synthetic
/// events travel, preserve physical motion, and yield immediately to input.
/// Interrupted input is reposted immediately after our cleanup-up, preserving
/// ordering without holding a user's click for an asynchronous retry.
final class MenuBarPointerLease: MenuBarPointerGuard {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var watchdog: MenuBarEventDeadline?
    private var motion: MenuBarPointerMotion
    private let display = CGMainDisplayID()
    private var cursorHidden = false
    private(set) var interrupted = false
    private var ended = false
    private let onInterrupt: () -> Void

    static var inputIsQuiet: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        return MenuBarPhysicalInputGate.isQuiet(sessionLocked: session["CGSSessionScreenIsLocked"] as? Bool == true)
    }

    init(screens: [CGRect], onInterrupt: @escaping () -> Void) throws {
        precondition(!Thread.isMainThread)
        guard Self.inputIsQuiet, let location = CGEvent(source: nil)?.location else {
            throw CancellationError()
        }
        motion = MenuBarPointerMotion(location: location, screens: screens)
        self.onInterrupt = onInterrupt
        let kinds: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged,
            .otherMouseDragged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .keyDown, .keyUp, .flagsChanged, .scrollWheel]
        let mask = kinds.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask, callback: menuBarPointerCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            throw NSError(domain: "BinDrive.MenuBar", code: 61,
                userInfo: [NSLocalizedDescriptionKey: "无法建立菜单栏鼠标保护事务"])
        }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
        CGEvent.tapEnable(tap: tap, enable: true)
        cursorHidden = CGDisplayHideCursor(display) == .success
        guard cursorHidden else {
            finish()
            throw NSError(domain: "BinDrive.MenuBar", code: 64,
                userInfo: [NSLocalizedDescriptionKey: "无法保护鼠标显示状态，已停止菜单栏移动"])
        }
        // A failed transport can never hold the pointer for its retry budget.
        watchdog = MenuBarEventDeadline(seconds: 0.350) { [weak self] in self?.interrupt() }
    }

    func check() throws {
        if interrupted || ended { throw CancellationError() }
    }

    func interrupt() {
        guard !ended else { return }
        interrupted = true
        onInterrupt()
        finish()
    }

    func receive(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        guard !ended else { return Unmanaged.passUnretained(event) }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            interrupt()
            return Unmanaged.passUnretained(event)
        }
        // Our source is attributed to this process. Other apps' injected
        // events conservatively count as input, too.
        guard event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else {
            return Unmanaged.passUnretained(event)
        }
        motion.consume(type: type, dx: event.getDoubleValueField(.mouseEventDeltaX),
                       dy: event.getDoubleValueField(.mouseEventDeltaY))
        if MenuBarPointerMotion.shouldAbsorbEvent(type: type, cumulativeDistance: motion.cumulativeDistance) {
            // Swallow passive micro-movement while cursor is hidden; finish()
            // warps the cursor to the full accumulated physical position.
            return nil
        }
        // Do not pass the real click before the synthetic drag's release has
        // been queued. Repost one copy after cleanup on the same session lane.
        let replay = event.copy()
        replay?.location = motion.location
        interrupt()
        if let replay {
            replay.post(tap: .cgSessionEventTap)
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    func finish() {
        guard !ended else { return }
        ended = true
        watchdog?.cancel(); watchdog = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .defaultMode) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil; tap = nil
        if let location = motion.end() { CGWarpMouseCursorPosition(location) }
        if cursorHidden { CGDisplayShowCursor(display); cursorHidden = false }
    }
}

private func menuBarPointerCallback(_ proxy: CGEventTapProxy, _ type: CGEventType,
    _ event: CGEvent, _ userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let lease = Unmanaged<MenuBarPointerLease>.fromOpaque(userInfo).takeUnretainedValue()
    return lease.receive(type: type, event: event)
}
