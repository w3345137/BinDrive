@preconcurrency import CoreGraphics
import AppKit

struct MenuBarMoveRequest: Sendable {
    let sourcePID: pid_t
    let sourceWindowID: CGWindowID
    let destinationWindowID: CGWindowID
    let destinationPoint: CGPoint
    let screens: [CGRect]
    var expectedDestination: MenuBarWindowReference? = nil
    var interEventDelay: Double = 0.015
}

protocol MenuBarPointerGuard: AnyObject {
    func check() throws
    func finish()
}

/// Thread-confined I/O boundary; tests supply a transport that never posts
/// hardware input. The production driver is created and used on the event lane.
protocol MenuBarMoveDriver: AnyObject {
    func reference(for window: CGWindowID) -> MenuBarWindowReference?
    func acquirePointer(screens: [CGRect], onInterrupt: @escaping () -> Void) throws -> any MenuBarPointerGuard
    func deliver(_ event: CGEvent, to pid: pid_t, cancellation: MenuBarMoveCancellation) throws
    func cancelDelivery()
    func postCleanup(_ event: CGEvent, to pid: pid_t)
}

private final class MenuBarSystemMoveDriver: MenuBarMoveDriver {
    private let relay = MenuBarEventRelay()
    func reference(for window: CGWindowID) -> MenuBarWindowReference? { MenuBarWindowBridge.reference(for: window) }
    func acquirePointer(screens: [CGRect], onInterrupt: @escaping () -> Void) throws -> any MenuBarPointerGuard {
        try MenuBarPointerLease(screens: screens, onInterrupt: onInterrupt)
    }
    func deliver(_ event: CGEvent, to pid: pid_t, cancellation: MenuBarMoveCancellation) throws {
        try relay.deliver(event, to: pid, cancellation: cancellation)
    }
    func cancelDelivery() { relay.cancelAll() }
    func postCleanup(_ event: CGEvent, to pid: pid_t) {
        event.postToPid(pid)
        // Queue the release on the same lane before reposting interrupted input.
        event.post(tap: .cgSessionEventTap)
    }
}

/// MainActor owns only intent and an atomic cancellation handle. It never owns
/// a tap or waits for pointer cleanup, even if a lifecycle event cancels a move.
@MainActor
final class MenuBarMoveExecutor {
    private let loop: MenuBarEventLoop
    private let makeDriver: @Sendable () -> any MenuBarMoveDriver
    private var activeCancellation: MenuBarMoveCancellation?

    init(loop: MenuBarEventLoop = .shared,
         makeDriver: @escaping @Sendable () -> any MenuBarMoveDriver = { MenuBarSystemMoveDriver() }) {
        self.loop = loop
        self.makeDriver = makeDriver
    }

    func cancel() { activeCancellation?.cancel(); loop.wakeUp() }

    func finishShutdown() -> Bool {
        let cancellation = activeCancellation
        cancel()
        return cancellation?.waitForCleanup(seconds: 0.450) ?? true
    }

    func perform(sourcePID: pid_t, sourceWindowID: CGWindowID,
                 destinationWindowID: CGWindowID, destinationPoint: CGPoint,
                 expectedDestination: MenuBarWindowReference? = nil,
                 interEventDelay: Double = 0.015) async throws -> Double {
        try Task.checkCancellation()
        guard activeCancellation == nil else {
            throw NSError(domain: "BinDrive.MenuBar", code: 65,
                userInfo: [NSLocalizedDescriptionKey: "菜单栏位置事务正在执行"])
        }
        // AppKit is read once on MainActor. Only value snapshots cross threads.
        let screens = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return CGDisplayBounds(number.uint32Value)
        }
        let request = MenuBarMoveRequest(sourcePID: sourcePID, sourceWindowID: sourceWindowID,
            destinationWindowID: destinationWindowID, destinationPoint: destinationPoint, screens: screens,
            expectedDestination: expectedDestination, interEventDelay: interEventDelay)
        let cancellation = MenuBarMoveCancellation()
        activeCancellation = cancellation
        defer { activeCancellation = nil }
        let makeDriver = self.makeDriver
        return try await loop.perform(cancellation: cancellation) {
            try MenuBarMoveTransaction.run(request, cancellation: cancellation, driver: makeDriver())
        }
    }
}

/// A synchronous state machine on a dedicated, pumping RunLoop. The down/up
/// pair, deadlines, interruption and cleanup cannot be split across executors.
/// Receipt is transport-only; the caller separately verifies physical layout.
enum MenuBarMoveTransaction {
    static func run(_ request: MenuBarMoveRequest, cancellation: MenuBarMoveCancellation,
                    driver: any MenuBarMoveDriver) throws -> Double {
        precondition(!Thread.isMainThread)
        try cancellation.check()
        let pid = request.sourcePID, window = request.sourceWindowID
        func layoutChanged(_ reason: String) -> NSError {
            NSError(domain: "BinDrive.MenuBar", code: 41, userInfo: [NSLocalizedDescriptionKey: reason])
        }
        guard let before = driver.reference(for: window), before.ownerPID == pid else {
            throw layoutChanged("待移动图标的窗口已变化")
        }
        guard let destination = driver.reference(for: request.destinationWindowID) else {
            throw layoutChanged("排序落点窗口已消失")
        }
        if let expected = request.expectedDestination,
           expected.ownerPID != destination.ownerPID || expected.frame != destination.frame {
            throw layoutChanged("排序落点窗口的位置或进程已变化")
        }
        guard MenuBarWindowBridge.sharesMenuRow(before.frame, destination.frame) else {
            throw layoutChanged("两个图标当前不在同一菜单栏行")
        }
        guard let source = CGEventSource(stateID: .privateState),
              let down = event(source: source, type: .leftMouseDown,
                    point: CGPoint(x: before.frame.midX, y: before.frame.midY), pid: pid, window: window),
              let up = event(source: source, type: .leftMouseUp,
                    point: request.destinationPoint, pid: pid, window: request.destinationWindowID) else {
            throw NSError(domain: "BinDrive.MenuBar", code: 12)
        }
        source.localEventsSuppressionInterval = 0
        var releaseQueued = false
        var downStarted = false
        func cleanupRelease() {
            guard downStarted, !releaseQueued else { return }
            releaseQueued = true
            guard driver.reference(for: window)?.ownerPID == pid,
                  let release = event(source: source, type: .leftMouseUp,
                    point: CGPoint(x: before.frame.midX, y: before.frame.midY), pid: pid, window: window) else { return }
            driver.postCleanup(release, to: pid)
        }
        let lease = try driver.acquirePointer(screens: request.screens) {
            driver.cancelDelivery()
            cleanupRelease()
        }
        let start = ProcessInfo.processInfo.systemUptime
        defer { lease.finish() }
        do {
            try cancellation.check()
            try lease.check()
            guard let current = driver.reference(for: window),
                  current.ownerPID == pid, current.frame == before.frame,
                  let target = driver.reference(for: request.destinationWindowID),
                  target.ownerPID == destination.ownerPID, target.frame == destination.frame else {
                throw layoutChanged("开始移动前菜单栏布局已变化")
            }
            downStarted = true
            try driver.deliver(down, to: pid, cancellation: cancellation)
            try cancellation.check()
            try lease.check()
            let holdSeconds = min(0.080, max(0.010, request.interEventDelay))
            try MenuBarEventLoop.wait(seconds: holdSeconds, cancellation: cancellation)
            try lease.check()
            guard driver.reference(for: window)?.ownerPID == pid,
                  let currentDestination = driver.reference(for: request.destinationWindowID),
                  currentDestination.ownerPID == destination.ownerPID,
                  currentDestination.frame.size == destination.frame.size,
                  currentDestination.frame.minY == destination.frame.minY else {
                throw layoutChanged("移动期间菜单栏布局已变化")
            }
            // Removing the source from its slot can shift the destination by
            // one slot. Preserve the drop offset within the same window.
            let shift = currentDestination.frame.minX - destination.frame.minX
            guard abs(shift) <= before.frame.width else { throw layoutChanged("移动期间菜单栏布局已变化") }
            up.location = CGPoint(x: request.destinationPoint.x + shift, y: request.destinationPoint.y)
            try driver.deliver(up, to: pid, cancellation: cancellation)
            try cancellation.check()
            try lease.check()
            releaseQueued = true
        } catch {
            driver.cancelDelivery()
            cleanupRelease()
            throw error
        }
        return (ProcessInfo.processInfo.systemUptime - start) * 1000
    }

    private static func event(source: CGEventSource, type: CGEventType,
                              point: CGPoint, pid: pid_t, window: CGWindowID) -> CGEvent? {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type,
            mouseCursorPosition: point, mouseButton: .left),
            let windowField = CGEventField(rawValue: 0x33) else { return nil }
        event.flags = .maskCommand
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
        event.setIntegerValueField(windowField, value: Int64(window))
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        return event
    }
}

#if !APP_STORE
/// Explicit validation command: moves only two temporary items owned by this
/// process, then removes them and their temporary placement preferences.
/// No NAS model or third-party item is modified. Uses the recovery executor.
@MainActor
enum MenuBarMoveValidation {
    static func run() async -> [String: Any] {
        let names = (0..<2).map { "BinDriveMoveValidation-\(getpid())-\($0)" }
        let keys = names.flatMap { ["NSStatusItem Preferred Position " + $0, "NSStatusItem Visible " + $0] }
        let saved = Dictionary(uniqueKeysWithValues: keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
        let items = (0..<2).map { index in
            // A second instance's anonymous items otherwise join the left of
            // our existing wide spacer. Reserve two temporary rightmost slots.
            UserDefaults.standard.set(index, forKey: "NSStatusItem Preferred Position " + names[index])
            let item = NSStatusBar.system.statusItem(withLength: 18)
            item.autosaveName = names[index]
            item.button?.title = index == 0 ? "·" : "•"
            return item
        }
        defer {
            items.forEach { NSStatusBar.system.removeStatusItem($0) }
            for key in keys {
                if let value = saved[key] ?? nil { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        var report: [String: Any] = ["build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?",
                                    "scope": "two-temporary-self-owned-items", "pid": getpid()]
        var durations: [Double] = []
        do {
            try await Task.sleep(for: .milliseconds(300))
            let ids = Set(items.compactMap { $0.button?.window.map { CGWindowID($0.windowNumber) } })
            guard ids.count == 2 else { throw NSError(domain: "BinDrive.MenuBarProbe", code: 1) }
            let executor = MenuBarMoveExecutor()
            for _ in 0..<2 {
                for _ in 0..<40 {
                    if MenuBarPointerLease.inputIsQuiet { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard MenuBarPointerLease.inputIsQuiet else { throw CancellationError() }
                let own = ids.compactMap { MenuBarWindowBridge.reference(for: $0) }.sorted { $0.frame.minX < $1.frame.minX }
                guard own.count == 2, own.allSatisfy({ $0.ownerPID == getpid() && $0.onScreen }),
                      MenuBarWindowBridge.sharesMenuRow(own[0].frame, own[1].frame) else {
                    throw NSError(domain: "BinDrive.MenuBarProbe", code: 2)
                }
                func otherOrder() -> [CGWindowID] {
                    MenuBarWindowBridge.windows().filter { !ids.contains($0.windowID)
                        && MenuBarWindowBridge.sharesMenuRow($0.frame, own[0].frame) }
                        .sorted { $0.frame.minX < $1.frame.minX }.map(\.windowID)
                }
                let others = otherOrder()
                let elapsed = try await executor.perform(sourcePID: getpid(), sourceWindowID: own[0].windowID,
                    destinationWindowID: own[1].windowID,
                    destinationPoint: CGPoint(x: own[1].frame.maxX - 1, y: own[1].frame.midY))
                var stable = 0
                for _ in 0..<10 {
                    try await Task.sleep(for: .milliseconds(80))
                    guard let source = MenuBarWindowBridge.reference(for: own[0].windowID),
                          let target = MenuBarWindowBridge.reference(for: own[1].windowID),
                          source.ownerPID == getpid(), target.ownerPID == getpid() else { break }
                    stable = source.frame.minX > target.frame.minX ? stable + 1 : 0
                    if stable >= 2 { break }
                }
                guard stable >= 2, otherOrder() == others else {
                    throw NSError(domain: "BinDrive.MenuBarProbe", code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "位置提交或其他图标顺序核验失败"])
                }
                durations.append(elapsed)
            }
            report["success"] = true
            report["otherOrderPreserved"] = true
        } catch {
            report["success"] = false
            report["error"] = error.localizedDescription
            report["errorDomain"] = (error as NSError).domain
            report["errorCode"] = (error as NSError).code
        }
        report["completedMoves"] = durations.count
        report["pointerLeaseMilliseconds"] = durations
        return report
    }
}
#endif
