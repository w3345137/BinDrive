import Foundation
import CoreGraphics

/// A sampled topology, in global CG coordinates. Sampling and execution belong to the caller.
struct MenuBarRecoveryObservation: Sendable {
    let generation: UInt64
    let main: MenuBarWindowReference?
    let anchor: MenuBarWindowReference?
    let peers: [MenuBarLayoutPeer]
    let screens: [CGRect]
}

struct MenuBarRecoveryMove: Equatable, Sendable {
    let id: String
    let sourcePID: Int32
    let sourceWindowID: UInt32
    let sourcePoint: CGPoint
    let destinationWindowID: UInt32
    let destinationPoint: CGPoint
}

enum MenuBarRecoveryPlan: Equatable, Sendable {
    enum DeferReason: String, Equatable, Sendable {
        case generationChanged, boundaryUnavailable, boundaryUnstable, boundaryNotCollapsed
        case ambiguousIdentity, windowRebuilt, topologyUnstable, screenChanged
        case noEligibleItem, fixedItem, unknownClassification, differentBar
        case noVisibleDestination, noHiddenDestination, logicalOrderConflict
    }

    case unchanged
    case deferred(DeferReason)
    case move(MenuBarRecoveryMove)

    /// A discovered item defaults to visible even before its first explicit
    /// preference is saved. Enforce that same classification during recovery;
    /// otherwise a newly installed app can remain hidden indefinitely.
    static func eligibleIDs(configuredIDs: Set<String>, peers: [MenuBarLayoutPeer]) -> Set<String> {
        configuredIDs.union(peers.compactMap { peer in
            guard peer.mode == "visible", !peer.id.isEmpty, peer.ownerPID > 0,
                  let windowID = peer.windowID, windowID > 0 else { return nil }
            return peer.id
        })
    }

    /// Correct one cross-group error only. The remaining items retain their physical order.
    /// `visibleOrder` is the saved left-to-right logical order, not a stale coordinate list.
    static func evaluate(previous: MenuBarRecoveryObservation, current: MenuBarRecoveryObservation,
                         visibleOrder: [String] = [], eligibleIDs: Set<String>? = nil) -> Self {
        guard previous.generation == current.generation else { return .deferred(.generationChanged) }
        guard let main = current.main, let anchor = current.anchor,
              let oldMain = previous.main, let oldAnchor = previous.anchor,
              valid(main.frame), valid(anchor.frame), main.windowID != anchor.windowID,
              main.ownerPID > 0, main.ownerPID == anchor.ownerPID,
              main.onScreen, let screen = current.screens.first(where: { $0.contains(main.frame) }) else {
            return .deferred(.boundaryUnavailable)
        }
        guard main.windowID == oldMain.windowID, anchor.windowID == oldAnchor.windowID,
              main.ownerPID == oldMain.ownerPID, anchor.ownerPID == oldAnchor.ownerPID else {
            return .deferred(.windowRebuilt)
        }
        guard stable(main.frame, oldMain.frame), stable(anchor.frame, oldAnchor.frame) else {
            return .deferred(.boundaryUnstable)
        }
        guard anchor.frame.width > 100, abs(anchor.frame.maxX - main.frame.minX) < 2,
              sameBar(anchor.frame, main.frame) else { return .deferred(.boundaryNotCollapsed) }
        guard current.screens.count == previous.screens.count,
              current.screens.allSatisfy({ rect in previous.screens.contains(rect) }),
              current.screens.allSatisfy(valid) else { return .deferred(.screenChanged) }
        guard unique(current.peers), unique(previous.peers),
              Set(visibleOrder).count == visibleOrder.count else { return .deferred(.ambiguousIdentity) }
        guard current.peers.count == previous.peers.count else { return .deferred(.windowRebuilt) }
        let oldPeers = Dictionary(uniqueKeysWithValues: previous.peers.map { ($0.id, $0) })
        for peer in current.peers {
            guard let old = oldPeers[peer.id], peer.windowID == old.windowID,
                  peer.ownerPID == old.ownerPID else { return .deferred(.windowRebuilt) }
            guard stable(peer.frame, old.frame), peer.mode == old.mode,
                  peer.fixedSystemItem == old.fixedSystemItem else { return .deferred(.topologyUnstable) }
            if peer.windowID == main.windowID || peer.windowID == anchor.windowID {
                return .deferred(.ambiguousIdentity)
            }
        }
        let peers = current.peers.sorted { lhs, rhs in
            lhs.frame.minX == rhs.frame.minX ? lhs.id < rhs.id : lhs.frame.minX < rhs.frame.minX
        }
        func wrongSide(_ peer: MenuBarLayoutPeer) -> Bool {
            if peer.mode == "visible" { return peer.frame.maxX <= main.frame.minX + 1 }
            return hidden(peer.mode) && current.screens.contains { $0.intersects(peer.frame) }
        }
        let anomalies = peers.filter(wrongSide)
        guard !anomalies.isEmpty else { return .unchanged }
        let eligible = anomalies.filter { eligibleIDs?.contains($0.id) ?? true }
        guard !eligible.isEmpty else { return .deferred(.noEligibleItem) }
        let movable = eligible.filter { !$0.fixedSystemItem }
        guard !movable.isEmpty else { return .deferred(.fixedItem) }
        let local = movable.filter { sameBar($0.frame, main.frame) && onMainDisplayOrOffscreen($0.frame, screen: screen, screens: current.screens) }
        guard !local.isEmpty else { return .deferred(.differentBar) }
        // Hide exposed drawer items first; this never reveals the entire hidden group.
        let source = local.first(where: { hidden($0.mode) }) ?? local[0]
        guard let sourceWindowID = source.windowID, sourceWindowID > 0,
              source.ownerPID > 0, !source.id.isEmpty else { return .deferred(.ambiguousIdentity) }
        let destination: (UInt32, CGPoint)
        if hidden(source.mode) {
            let y = main.frame.midY
            let candidates = [anchor.frame.minX + 2] + current.screens.map { $0.minX - source.frame.width - 2 }
            guard let x = candidates.first(where: { x in
                anchor.frame.contains(CGPoint(x: x, y: y)) && !current.screens.contains {
                    $0.intersects(CGRect(x: x - source.frame.width, y: source.frame.minY,
                                         width: source.frame.width * 2, height: source.frame.height))
                }
            }) else { return .deferred(.noHiddenDestination) }
            destination = (anchor.windowID, CGPoint(x: x, y: y))
        } else if source.mode == "visible" {
            let neighbors = peers.filter {
                $0.id != source.id && $0.mode == "visible" && sameBar($0.frame, main.frame)
                    && $0.frame.minX >= main.frame.maxX - 1 && screen.contains($0.frame)
                    && $0.windowID != nil && $0.windowID != 0
            }
            var predecessor: MenuBarLayoutPeer?
            var successor: MenuBarLayoutPeer?
            if let index = visibleOrder.firstIndex(of: source.id) {
                predecessor = visibleOrder[..<index].reversed().compactMap { id in neighbors.first { $0.id == id } }.first
                successor = visibleOrder.dropFirst(index + 1).compactMap { id in neighbors.first { $0.id == id } }.first
                if let predecessor, let successor, predecessor.frame.maxX > successor.frame.minX + 1 {
                    return .deferred(.logicalOrderConflict)
                }
            } else {
                successor = neighbors.first
            }
            if let successor, let windowID = successor.windowID {
                destination = (windowID, CGPoint(x: successor.frame.minX + 1, y: source.frame.midY))
            } else if let predecessor, let windowID = predecessor.windowID {
                destination = (windowID, CGPoint(x: predecessor.frame.maxX - 1, y: source.frame.midY))
            } else {
                destination = (main.windowID, CGPoint(x: main.frame.maxX + 2, y: source.frame.midY))
            }
            guard screen.contains(destination.1), destination.1.x >= main.frame.maxX,
                  screen.width >= main.frame.width + source.frame.width,
                  // A point can be on-screen while the returned item has no room beside it.
                  neighbors.isEmpty ? destination.1.x + source.frame.width <= screen.maxX : true else {
                return .deferred(.noVisibleDestination)
            }
        } else {
            return .deferred(.unknownClassification)
        }
        return .move(MenuBarRecoveryMove(id: source.id, sourcePID: source.ownerPID,
            sourceWindowID: sourceWindowID, sourcePoint: CGPoint(x: source.frame.midX, y: source.frame.midY),
            destinationWindowID: destination.0, destinationPoint: destination.1))
    }

    private static func hidden(_ mode: String) -> Bool { mode == "drawer" || mode == "alwaysHidden" }
    private static func sameBar(_ lhs: CGRect, _ rhs: CGRect) -> Bool { abs(lhs.midY - rhs.midY) < 2 }
    private static func valid(_ frame: CGRect) -> Bool {
        !frame.isNull && !frame.isInfinite && frame.minX.isFinite && frame.minY.isFinite
            && frame.width.isFinite && frame.height.isFinite && frame.width > 0 && frame.height > 0
    }
    private static func stable(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        valid(lhs) && valid(rhs) && abs(lhs.minX - rhs.minX) <= 1 && abs(lhs.minY - rhs.minY) <= 1
            && abs(lhs.width - rhs.width) <= 1 && abs(lhs.height - rhs.height) <= 1
    }
    private static func unique(_ peers: [MenuBarLayoutPeer]) -> Bool {
        let ids = peers.map(\.id)
        let windows = peers.compactMap(\.windowID)
        return Set(ids).count == ids.count && Set(windows).count == windows.count
    }
    private static func onMainDisplayOrOffscreen(_ frame: CGRect, screen: CGRect, screens: [CGRect]) -> Bool {
        screen.contains(frame) || !screens.contains { $0.intersects(frame) }
    }
}
