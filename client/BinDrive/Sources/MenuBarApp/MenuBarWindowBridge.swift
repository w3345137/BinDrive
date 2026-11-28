import CoreGraphics
import Foundation
import Darwin

// Resolve optional private capabilities at runtime. Missing symbols disable
// the menu adapter without preventing the NAS application from launching.
private enum WindowServerAPI {
    typealias Connection = @convention(c) () -> Int32
    typealias Count = @convention(c) (Int32, Int32, UnsafeMutablePointer<Int32>) -> Int32
    typealias List = @convention(c) (Int32, Int32, Int32, UnsafeMutablePointer<CGWindowID>, UnsafeMutablePointer<Int32>) -> Int32
    typealias Rect = @convention(c) (Int32, CGWindowID, UnsafeMutablePointer<CGRect>) -> Int32
    static func resolve<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        guard let symbol = dlsym(handle, name) else { dlclose(handle); return nil }
        defer { dlclose(handle) }
        return unsafeBitCast(symbol, to: type)
    }
    static let connection = resolve("CGSMainConnectionID", as: Connection.self)
    static let count = resolve("CGSGetWindowCount", as: Count.self)
    static let list = resolve("CGSGetProcessMenuBarWindowList", as: List.self)
    static let rect = resolve("CGSGetScreenRectForWindow", as: Rect.self)
}

struct MenuBarWindowReference: Sendable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let frame: CGRect
    let title: String
    var onScreen: Bool = true
}

enum MenuBarWindowBridge {
    /// Content surfaces only: status-item mirrors are not proof a menu opened.
    /// A menu with a single short row can be 28pt tall, so the size floor sits
    /// below that; the caller subtracts the pre-click baseline to ignore the
    /// status item's own window.
    static func visibleContentWindowIDs(ownerPID: pid_t) -> Set<CGWindowID> {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[CFString: Any]] ?? []
        return Set(rows.compactMap { row in
            guard row[kCGWindowOwnerPID] as? pid_t == ownerPID,
                  let id = row[kCGWindowNumber] as? CGWindowID,
                  let bounds = row[kCGWindowBounds] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.width > 20, frame.height > 16,
                  (row[kCGWindowAlpha] as? Double ?? 1) > 0 else { return nil }
            return id
        })
    }

    static func windows() -> [MenuBarWindowReference] {
        var capacity: Int32 = 0
        guard let connection = WindowServerAPI.connection, let getCount = WindowServerAPI.count,
              let getList = WindowServerAPI.list, getCount(connection(), 0, &capacity) == 0,
              capacity > 0 else { return [] }
        var identifiers = [CGWindowID](repeating: 0, count: Int(capacity))
        var count: Int32 = 0
        guard getList(connection(), 0, capacity, &identifiers, &count) == 0,
              count >= 0, count <= capacity else { return [] }

        return identifiers.prefix(Int(count)).compactMap(reference(for:))
    }

    static func reference(for windowID: CGWindowID) -> MenuBarWindowReference? {
        var pointer = UnsafeRawPointer(bitPattern: Int(windowID))
        guard let array = CFArrayCreate(kCFAllocatorDefault, &pointer, 1, nil),
              let descriptions = CGWindowListCreateDescriptionFromArray(array) as? [[CFString: Any]],
              let info = descriptions.first,
              let pid = info[kCGWindowOwnerPID] as? pid_t else { return nil }
        let frame = frame(for: windowID)
            ?? (info[kCGWindowBounds] as? NSDictionary).flatMap(CGRect.init(dictionaryRepresentation:))
        guard let frame else { return nil }
        return MenuBarWindowReference(
            windowID: windowID,
            ownerPID: pid,
            frame: frame,
            title: info[kCGWindowName] as? String ?? "",
            onScreen: info[kCGWindowIsOnscreen] as? Bool ?? false
        )
    }

    static func frame(for windowID: CGWindowID) -> CGRect? {
        var frame = CGRect.zero
        guard let connection = WindowServerAPI.connection, let rect = WindowServerAPI.rect,
              rect(connection(), windowID, &frame) == 0 else {
            return nil
        }
        return frame
    }

    /// Status windows can be inset within the same bar. Both vertical centres
    /// must land inside the other frame; touching or displaced rows do not qualify.
    static func sharesMenuRow(_ a: CGRect, _ b: CGRect) -> Bool {
        guard hasReliableGeometry(a), hasReliableGeometry(b) else { return false }
        return a.midY > b.minY && a.midY < b.maxY && b.midY > a.minY && b.midY < a.maxY
    }

    static func bestMatch(
        ownerPID: pid_t,
        frame: CGRect,
        in windows: [MenuBarWindowReference]
    ) -> MenuBarWindowReference? {
        guard ownerPID > 0, hasReliableGeometry(frame) else { return nil }
        // AX and WindowServer can disagree slightly about the button's vertical
        // inset. A nearby item in the same process is not enough to establish
        // identity, especially while that process recreates its status items.
        let candidates = windows.compactMap { window -> (window: MenuBarWindowReference, distance: CGFloat)? in
            guard window.ownerPID == ownerPID, window.windowID != 0,
                  hasReliableGeometry(window.frame),
                  abs(window.frame.midX - frame.midX) <= 4,
                  abs(window.frame.midY - frame.midY) <= 8,
                  // AX describes the image/button content; AppKit adds
                  // horizontal status-item padding (observed 8–12pt/side).
                  frame.width <= window.frame.width + 4,
                  window.frame.width <= frame.width + 24,
                  abs(window.frame.height - frame.height) <= 12 else { return nil }
            let distance = frameDistance(window.frame, frame)
            guard distance <= 24 else { return nil }
            return (window, distance)
        }.sorted { $0.distance < $1.distance }
        guard let best = candidates.first else { return nil }
        // Do not let inventory order decide between geometrically ambiguous
        // windows. Negative/offscreen coordinates remain valid observations.
        if candidates.count > 1, candidates[1].distance - best.distance <= 2 { return nil }
        return best.window
    }

    private static func hasReliableGeometry(_ frame: CGRect) -> Bool {
        frame.origin.x.isFinite && frame.origin.y.isFinite
            && frame.size.width.isFinite && frame.size.height.isFinite
            && frame.size.width > 0 && frame.size.height > 0
            && frame.midX.isFinite && frame.midY.isFinite
    }

    private static func frameDistance(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        abs(lhs.midX - rhs.midX) + abs(lhs.midY - rhs.midY)
            + abs(lhs.width - rhs.width) * 0.25 + abs(lhs.height - rhs.height) * 0.25
    }
}
