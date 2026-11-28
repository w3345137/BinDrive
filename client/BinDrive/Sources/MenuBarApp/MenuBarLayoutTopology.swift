import Foundation
import CoreGraphics

struct MenuBarLayoutPeer: Codable, Sendable {
    let id: String
    let windowID: UInt32?
    let ownerPID: Int32
    let mode: String
    let fixedSystemItem: Bool
    let frame: CGRect
}

struct MenuBarLayoutHealth: Codable, Equatable, Sendable {
    let mainVisible: Bool
    let gateAdjacent: Bool
    let exposedHiddenIDs: [String]
    let misplacedVisibleIDs: [String]
    let fixedSystemIDs: [String]
    var unresolvedIDs: [String]? = nil
    var boundaryReady: Bool { mainVisible && gateAdjacent && exposedHiddenIDs.isEmpty }
    var policySatisfied: Bool { boundaryReady && misplacedVisibleIDs.isEmpty && (unresolvedIDs?.isEmpty ?? true) }

    static func evaluate(main: CGRect?, anchor: CGRect?, mainOnScreen: Bool,
                         peers: [MenuBarLayoutPeer], screens: [CGRect], enabled: Bool) -> Self {
        guard let main, main.width > 0 else {
            return Self(mainVisible: false, gateAdjacent: false, exposedHiddenIDs: [],
                        misplacedVisibleIDs: [], fixedSystemIDs: [])
        }
        let visible = mainOnScreen && screens.contains { $0.intersects(main) }
        let adjacent = !enabled || anchor.map {
            abs($0.maxX - main.minX) < 2 && abs($0.midY - main.midY) < 2 && $0.width > 100
        } == true
        let sameBar = peers.filter { MenuBarWindowBridge.sharesMenuRow($0.frame, main) }
        let mainScreen = screens.first { $0.contains(CGPoint(x: main.midX, y: main.midY)) }
        let unresolved = peers.filter { peer in
            peer.windowID == nil || (mainScreen?.intersects(peer.frame) == true
                && !MenuBarWindowBridge.sharesMenuRow(peer.frame, main)
                && !screens.contains { $0 != mainScreen && $0.contains(CGPoint(x: peer.frame.midX, y: peer.frame.midY)) })
        }
        let exposed = enabled ? sameBar.filter { peer in
            peer.mode != "visible" && !peer.fixedSystemItem && screens.contains { $0.intersects(peer.frame) }
        } : []
        let misplaced = sameBar.filter { peer in
            peer.mode == "visible" && (!screens.contains { $0.intersects(peer.frame) }
                || peer.frame.maxX <= main.minX + 1)
        }
        return Self(mainVisible: visible, gateAdjacent: adjacent,
                    exposedHiddenIDs: exposed.map(\.id).sorted(),
                    misplacedVisibleIDs: misplaced.map(\.id).sorted(),
                    fixedSystemIDs: sameBar.filter { $0.fixedSystemItem && $0.mode != "visible" }.map(\.id).sorted(),
                    unresolvedIDs: unresolved.map(\.id).sorted())
    }

    static func anchorPosition(mainPosition: Double) -> Double { mainPosition + 0.1 }
    static func ownPosition(nextToVisible preferredPosition: Double) -> Double { preferredPosition + 1 }
    static func visibleDropPoint(main: CGRect, sourceY: CGFloat) -> CGPoint {
        CGPoint(x: main.maxX + 2, y: sourceY)
    }

    static func systemPositionKey(id: String) -> String? {
        let names = ["sound": "Sound", "wifi": "WiFi", "battery": "Battery",
                     "focusmode": "FocusModes", "user": "UserSwitcher",
                     "now-playing": "NowPlaying", "controlcenter": "BentoBox", "clock": "Clock"]
        let prefix = "com.apple.controlcenter|com.apple.menuextra."
        guard id.hasPrefix(prefix), let name = names[String(id.dropFirst(prefix.count))] else { return nil }
        return "NSStatusItem Preferred Position " + name
    }

    static func isFixedSystemItem(id: String) -> Bool {
        // AX identities remain available without Screen Recording; other
        // processes' CGWindow titles are intentionally redacted by macOS.
        ["com.apple.controlcenter|com.apple.menuextra.clock",
         "com.apple.controlcenter|com.apple.menuextra.controlcenter"].contains(id)
    }
}

struct MenuBarLayoutReport: Codable, Sendable {
    let build: String
    let processIdentifier: Int32
    let checkedAt: Date
    let reason: String
    let phase: String
    let enabled: Bool
    let dragAttemptCount: Int
    let repairCount: Int
    let lifecycleEvents: [String: Int]
    let mainWindowID: UInt32?
    let anchorWindowID: UInt32?
    let peers: [MenuBarLayoutPeer]
    let health: MenuBarLayoutHealth
    var lastRepairDecision: [String: String]? = nil
    var lastAutomaticAction: [String: String]? = nil

    func liveHealth(windows: [MenuBarWindowReference], screens: [CGRect]) -> MenuBarLayoutHealth {
        let main = windows.first { $0.windowID == mainWindowID && $0.ownerPID == processIdentifier }
        let anchor = windows.first { $0.windowID == anchorWindowID && $0.ownerPID == processIdentifier }
        let current = peers.map { peer -> MenuBarLayoutPeer in
            guard let window = windows.first(where: { $0.windowID == peer.windowID && $0.ownerPID == peer.ownerPID }) else {
                return MenuBarLayoutPeer(id: peer.id, windowID: nil, ownerPID: peer.ownerPID,
                    mode: peer.mode, fixedSystemItem: peer.fixedSystemItem, frame: peer.frame)
            }
            return MenuBarLayoutPeer(id: peer.id, windowID: peer.windowID, ownerPID: peer.ownerPID,
                mode: peer.mode, fixedSystemItem: peer.fixedSystemItem, frame: window.frame)
        }
        return MenuBarLayoutHealth.evaluate(main: main?.frame, anchor: anchor?.frame,
            mainOnScreen: main?.onScreen == true, peers: current, screens: screens, enabled: enabled)
    }
}
