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

    /// Correct one cross-group error first, or optionally align one out-of-order
    /// visible item using minimal LIS moves. The remaining items retain their physical order.
    /// `visibleOrder` is the saved left-to-right logical order, not a stale coordinate list.
    static func evaluate(previous: MenuBarRecoveryObservation, current: MenuBarRecoveryObservation,
                         visibleOrder: [String] = [], eligibleIDs: Set<String>? = nil,
                         alignVisibleOrder: Bool = false) -> Self {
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
        if anomalies.isEmpty {
            guard alignVisibleOrder, !visibleOrder.isEmpty else { return .unchanged }
            return evaluateVisibleOrderAlignment(
                peers: peers,
                main: main,
                screen: screen,
                visibleOrder: visibleOrder,
                eligibleIDs: eligibleIDs
            )
        }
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

    /// Aligns movable visible items on the main bar to `visibleOrder` using the
    /// minimum number of moves (elements outside the longest increasing
    /// subsequence relative to `visibleOrder`).
    private static func evaluateVisibleOrderAlignment(
        peers: [MenuBarLayoutPeer],
        main: MenuBarWindowReference,
        screen: CGRect,
        visibleOrder: [String],
        eligibleIDs: Set<String>?
    ) -> Self {
        let onScreenMovable = peers.filter {
            $0.mode == "visible" && !$0.fixedSystemItem && sameBar($0.frame, main.frame)
                && $0.frame.minX >= main.frame.maxX - 1 && screen.contains($0.frame)
                && ($0.windowID ?? 0) > 0 && $0.ownerPID > 0
        }
        let peerByID = Dictionary(uniqueKeysWithValues: onScreenMovable.map { ($0.id, $0) })
        let expectedIDs = visibleOrder.filter { peerByID[$0] != nil }
        guard expectedIDs.count >= 2 else { return .unchanged }
        let expectedRank = Dictionary(uniqueKeysWithValues: expectedIDs.enumerated().map { ($0.element, $0.offset) })
        let actualIDs = onScreenMovable.map(\.id).filter { expectedRank[$0] != nil }
        guard actualIDs != expectedIDs else { return .unchanged }

        let anchorSet = longestIncreasingSubsequenceIDs(actualIDs: actualIDs, expectedRank: expectedRank)
        let misplacedIDs = expectedIDs.filter { !anchorSet.contains($0) }
        guard !misplacedIDs.isEmpty else { return .unchanged }

        let eligibleMisplaced = misplacedIDs.filter { eligibleIDs?.contains($0) ?? true }
        guard !eligibleMisplaced.isEmpty else { return .deferred(.noEligibleItem) }

        for sourceID in eligibleMisplaced {
            guard let source = peerByID[sourceID],
                  let sourceWindowID = source.windowID, sourceWindowID > 0,
                  let desiredIndex = expectedRank[sourceID] else { continue }
            let successor = expectedIDs.dropFirst(desiredIndex + 1)
                .first { anchorSet.contains($0) }
                .flatMap { peerByID[$0] }
            let predecessor = expectedIDs.prefix(desiredIndex).reversed()
                .first { anchorSet.contains($0) }
                .flatMap { peerByID[$0] }
            let destination: (UInt32, CGPoint)?
            if let successor, let windowID = successor.windowID {
                destination = (windowID, CGPoint(x: successor.frame.minX + 1, y: source.frame.midY))
            } else if let predecessor, let windowID = predecessor.windowID {
                destination = (windowID, CGPoint(x: predecessor.frame.maxX - 1, y: source.frame.midY))
            } else {
                destination = nil
            }
            guard let (destWindowID, destPoint) = destination,
                  screen.contains(destPoint), destPoint.x >= main.frame.maxX else { continue }
            return .move(MenuBarRecoveryMove(
                id: source.id,
                sourcePID: source.ownerPID,
                sourceWindowID: sourceWindowID,
                sourcePoint: CGPoint(x: source.frame.midX, y: source.frame.midY),
                destinationWindowID: destWindowID,
                destinationPoint: destPoint
            ))
        }
        return .deferred(.noVisibleDestination)
    }

    private static func longestIncreasingSubsequenceIDs(
        actualIDs: [String],
        expectedRank: [String: Int]
    ) -> Set<String> {
        let ranks = actualIDs.compactMap { expectedRank[$0] }
        guard !ranks.isEmpty else { return [] }
        var dp = Array(repeating: 1, count: ranks.count)
        var prev = Array(repeating: -1, count: ranks.count)
        var bestLength = 1
        var bestEnd = 0
        for i in 0..<ranks.count {
            for j in 0..<i where ranks[j] < ranks[i] {
                if dp[j] + 1 > dp[i] {
                    dp[i] = dp[j] + 1
                    prev[i] = j
                }
            }
            if dp[i] > bestLength {
                bestLength = dp[i]
                bestEnd = i
            }
        }
        var kept = Set<String>()
        var index = bestEnd
        while index >= 0 {
            kept.insert(actualIDs[index])
            index = prev[index]
        }
        return kept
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

/// Per-icon failure backoff for automatic menu bar recovery so a stubborn app
/// that ignores synthetic ⌘-drags never triggers an endless retry loop.
struct MenuBarRecoveryThrottle: Sendable {
    private struct Entry: Sendable {
        var failures: Int
        var cooldownUntil: TimeInterval
    }

    private var entries: [String: Entry] = [:]

    mutating func recordSuccess(id: String) {
        entries.removeValue(forKey: id)
    }

    mutating func recordInputInterrupt(id: String, now: TimeInterval) {
        let existing = entries[id]?.failures ?? 0
        entries[id] = Entry(failures: existing, cooldownUntil: now + 5)
    }

    mutating func recordFailure(id: String, now: TimeInterval) {
        let nextCount = (entries[id]?.failures ?? 0) + 1
        let delay: TimeInterval = switch nextCount {
        case 1: 15
        case 2: 60
        default: 300
        }
        entries[id] = Entry(failures: nextCount, cooldownUntil: now + delay)
    }

    mutating func clear(id: String) {
        entries.removeValue(forKey: id)
    }

    mutating func clearAll() {
        entries.removeAll()
    }

    func isCooledDown(id: String, now: TimeInterval) -> Bool {
        guard let entry = entries[id] else { return false }
        return now < entry.cooldownUntil
    }

    func cooledDownIDs(now: TimeInterval) -> Set<String> {
        Set(entries.compactMap { now < $0.value.cooldownUntil ? $0.key : nil })
    }

    /// IDs that failed multiple automatic attempts and should be surfaced to the user.
    func persistentlyFailedIDs() -> Set<String> {
        Set(entries.compactMap { $0.value.failures >= 2 ? $0.key : nil })
    }
}
