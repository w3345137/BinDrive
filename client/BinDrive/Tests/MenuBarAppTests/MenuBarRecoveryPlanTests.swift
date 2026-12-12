import XCTest
import CoreGraphics
@testable import BinDrive

final class MenuBarRecoveryPlanTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1280, height: 800)
    private func peer(_ id: String, _ x: Double, mode: String = "drawer", window: UInt32 = 30,
                      pid: Int32 = 2, fixed: Bool = false, y: Double = 0) -> MenuBarLayoutPeer {
        MenuBarLayoutPeer(id: id, windowID: window, ownerPID: pid, mode: mode,
            fixedSystemItem: fixed, frame: CGRect(x: x, y: y, width: 24, height: 24))
    }
    private func observation(_ peers: [MenuBarLayoutPeer], generation: UInt64 = 1,
                             screens: [CGRect]? = nil, mainX: Double = 600) -> MenuBarRecoveryObservation {
        MenuBarRecoveryObservation(generation: generation,
            main: MenuBarWindowReference(windowID: 10, ownerPID: 1,
                frame: CGRect(x: mainX, y: 0, width: 38, height: 24), title: "main"),
            anchor: MenuBarWindowReference(windowID: 11, ownerPID: 1,
                frame: CGRect(x: mainX - 5000, y: 0, width: 5000, height: 24), title: "anchor"),
            peers: peers, screens: screens ?? [screen])
    }
    private func plan(_ peers: [MenuBarLayoutPeer], order: [String] = [], eligible: Set<String>? = nil) -> MenuBarRecoveryPlan {
        let sample = observation(peers)
        return MenuBarRecoveryPlan.evaluate(previous: sample, current: sample,
            visibleOrder: order, eligibleIDs: eligible)
    }

    func testInterleavedVisibleHiddenMovesOnlyOneHiddenItemToCollapsedAnchor() {
        let peers = [peer("v1", 640, mode: "visible", window: 20), peer("h1", 664, window: 21),
                     peer("v2", 688, mode: "visible", window: 22), peer("h2", 712, window: 23)]
        guard case let .move(move) = plan(peers) else { return XCTFail("Expected one cross-group repair") }
        XCTAssertEqual(move.id, "h1")
        XCTAssertEqual(move.sourceWindowID, 21)
        XCTAssertEqual(move.destinationWindowID, 11)
        XCTAssertLessThan(move.destinationPoint.x, screen.minX)
        XCTAssertEqual(move.sourcePoint, CGPoint(x: 676, y: 12))
        // The result type contains one move, never a full reorder or an expansion.
        XCTAssertEqual(plan(Array(peers.reversed())), .move(move))
    }

    func testCorrectTopologyProducesNoMove() {
        XCTAssertEqual(plan([peer("h", -4500), peer("v", 640, mode: "visible", window: 31)]), .unchanged)
    }

    func testSamePIDMultipleDistinctWindowsAreNotConfused() {
        let peers = [peer("input.one", -4500, mode: "visible", window: 41, pid: 7),
                     peer("input.two", 680, mode: "visible", window: 42, pid: 7)]
        guard case let .move(move) = plan(peers, order: ["input.one", "input.two"]) else { return XCTFail() }
        XCTAssertEqual(move.sourcePID, 7)
        XCTAssertEqual(move.sourceWindowID, 41)
        XCTAssertEqual(move.destinationWindowID, 42)
    }

    func testDuplicateIdentityAndDuplicateWindowBindingAreRefused() {
        XCTAssertEqual(plan([peer("a", 640), peer("a", 664, window: 31)]), .deferred(.ambiguousIdentity))
        XCTAssertEqual(plan([peer("a", 640), peer("b", 664)]), .deferred(.ambiguousIdentity))
    }

    func testWindowRebuildBetweenObservationsIsRefused() {
        let before = observation([peer("a", 640, window: 30)])
        let after = observation([peer("a", 640, window: 31)])
        XCTAssertEqual(MenuBarRecoveryPlan.evaluate(previous: before, current: after), .deferred(.windowRebuilt))
    }

    func testGenerationChangeAndMovingTopologyAreDeferred() {
        let before = observation([peer("a", 640)])
        XCTAssertEqual(MenuBarRecoveryPlan.evaluate(previous: before,
            current: observation([peer("a", 640)], generation: 2)), .deferred(.generationChanged))
        XCTAssertEqual(MenuBarRecoveryPlan.evaluate(previous: before,
            current: observation([peer("a", 643)])), .deferred(.topologyUnstable))
        XCTAssertEqual(MenuBarRecoveryPlan.evaluate(previous: before,
            current: observation([peer("a", 640)], mainX: 603)), .deferred(.boundaryUnstable))
    }

    func testFixedItemsNeverBecomeSourceButCanProvideVisibleDestination() {
        XCTAssertEqual(plan([peer("clock", 1200, fixed: true)]), .deferred(.fixedItem))
        guard case let .move(move) = plan([peer("v", -4500, mode: "visible"),
            peer("clock", 1200, mode: "visible", window: 31, fixed: true)], order: ["v", "clock"]) else { return XCTFail() }
        XCTAssertEqual(move.id, "v")
        XCTAssertEqual(move.destinationWindowID, 31)
    }

    func testUnknownModeNeverBecomesSource() {
        XCTAssertEqual(plan([peer("new", 640, mode: "unclassified")]), .unchanged)
    }

    func testOnlyExplicitlyEligibleAnomalyCanMove() {
        let peers = [peer("unconfigured", 640), peer("saved", 664, window: 31)]
        guard case let .move(move) = plan(peers, eligible: ["saved"]) else { return XCTFail() }
        XCTAssertEqual(move.id, "saved")
        XCTAssertEqual(plan(peers, eligible: []), .deferred(.noEligibleItem))
    }

    func testDefaultVisibleNewApplicationCanRecoverWithoutSavedPreference() {
        let peers = [peer("onedrive", -4200, mode: "visible", window: 40),
                     peer("saved-visible", 660, mode: "visible", window: 41)]
        let eligible = MenuBarRecoveryPlan.eligibleIDs(configuredIDs: ["saved-visible"], peers: peers)
        guard case let .move(move) = plan(peers, eligible: eligible) else { return XCTFail("Default-visible item must not wait forever") }
        XCTAssertEqual(move.id, "onedrive")
        XCTAssertEqual(move.sourceWindowID, 40)
        XCTAssertEqual(move.destinationWindowID, 41)
    }

    func testImplicitEligibilityDoesNotClassifyUnknownOrHiddenItems() {
        let peers = [peer("unknown", -4200, mode: "unclassified", window: 40),
                     peer("unsaved-hidden", 660, window: 41),
                     peer("visible", 700, mode: "visible", window: 42)]
        let eligible = MenuBarRecoveryPlan.eligibleIDs(configuredIDs: ["saved-hidden"], peers: peers)
        XCTAssertEqual(eligible, ["saved-hidden", "visible"])
        XCTAssertEqual(plan(peers, eligible: eligible), .deferred(.noEligibleItem))
    }

    func testDefaultVisibleEligibilityRequiresLiveOwnerAndWindow() {
        let noWindow = MenuBarLayoutPeer(id: "no-window", windowID: nil, ownerPID: 2,
            mode: "visible", fixedSystemItem: false, frame: CGRect(x: -4200, y: 0, width: 24, height: 24))
        let peers = [noWindow, peer("no-owner", -4200, mode: "visible", window: 40, pid: 0),
                     peer("zero-window", -4300, mode: "visible", window: 0)]
        XCTAssertTrue(MenuBarRecoveryPlan.eligibleIDs(configuredIDs: [], peers: peers).isEmpty)
    }

    func testVisibleRecoveryUsesSavedSuccessorWithoutReorderingOtherVisibleItems() {
        let peers = [peer("lost", -4500, mode: "visible"), peer("first", 640, mode: "visible", window: 31),
                     peer("last", 688, mode: "visible", window: 32)]
        guard case let .move(move) = plan(peers, order: ["first", "lost", "last"]) else { return XCTFail() }
        XCTAssertEqual(move.destinationWindowID, 32)
        XCTAssertEqual(move.destinationPoint, CGPoint(x: 689, y: 12))
        XCTAssertLessThan(peers[1].frame.minX, move.destinationPoint.x)
    }

    func testVisibleRecoveryUsesPredecessorWhenItHasNoSavedSuccessor() {
        guard case let .move(move) = plan([peer("lost", -4500, mode: "visible"),
            peer("first", 640, mode: "visible", window: 31)], order: ["first", "lost"]) else { return XCTFail() }
        XCTAssertEqual(move.destinationWindowID, 31)
        XCTAssertEqual(move.destinationPoint.x, 663)
    }

    func testContradictoryHistoryDoesNotShuffleCorrectVisibleItems() {
        let peers = [peer("lost", -4500, mode: "visible"), peer("a", 640, mode: "visible", window: 31),
                     peer("b", 688, mode: "visible", window: 32)]
        XCTAssertEqual(plan(peers, order: ["b", "lost", "a"]), .deferred(.logicalOrderConflict))
    }

    func testOtherBarAndAnotherDisplayAtSameYAreExcluded() {
        let otherBar = observation([peer("other", 640, y: 900)], screens: [screen,
            CGRect(x: 0, y: 900, width: 1280, height: 800)])
        XCTAssertEqual(MenuBarRecoveryPlan.evaluate(previous: otherBar, current: otherBar), .deferred(.differentBar))
        let sample = observation([peer("other", -100)], screens: [screen, CGRect(x: -1280, y: 0, width: 1280, height: 800)])
        XCTAssertEqual(MenuBarRecoveryPlan.evaluate(previous: sample, current: sample), .deferred(.differentBar))
    }

    func testHiddenDropDoesNotLandOnNegativeCoordinateDisplay() {
        let sample = observation([peer("h", 640)], screens: [screen,
            CGRect(x: -5000, y: 0, width: 5000, height: 800)])
        XCTAssertEqual(MenuBarRecoveryPlan.evaluate(previous: sample, current: sample), .deferred(.noHiddenDestination))
    }

    func testVisibleRecoveryDefersWhenNoRoomToReturnOnScreen() {
        let sample = observation([peer("lost", -4500, mode: "visible")], mainX: 1240)
        XCTAssertEqual(MenuBarRecoveryPlan.evaluate(previous: sample, current: sample), .deferred(.noVisibleDestination))
    }

    func testVisibleOrderAlignmentMovesSingleDriftedItemDirectlyBeforeSuccessor() {
        // Mirrors live case: Sogou landed at far left of visible bar instead of between tizi and wifi.
        let peers = [
            peer("sogou", 863, mode: "visible", window: 30),
            peer("tinycal", 904, mode: "visible", window: 31),
            peer("tizi", 1056, mode: "visible", window: 32),
            peer("wifi", 1086, mode: "visible", window: 33),
            peer("clock", 1238, mode: "visible", window: 34, fixed: true),
        ]
        let sample = observation(peers, mainX: 825)
        let result = MenuBarRecoveryPlan.evaluate(
            previous: sample,
            current: sample,
            visibleOrder: ["tinycal", "tizi", "sogou", "wifi"],
            alignVisibleOrder: true
        )
        guard case let .move(move) = result else { return XCTFail("Expected single visible-order move, got \(result)") }
        XCTAssertEqual(move.id, "sogou")
        XCTAssertEqual(move.sourceWindowID, 30)
        XCTAssertEqual(move.destinationWindowID, 33)
        XCTAssertEqual(move.destinationPoint, CGPoint(x: 1087, y: 12))
    }

    func testVisibleOrderAlignmentUsesPredecessorWhenItemBelongsAtTail() {
        let peers = [
            peer("sogou", 863, mode: "visible", window: 30),
            peer("tinycal", 904, mode: "visible", window: 31),
            peer("tizi", 1056, mode: "visible", window: 32),
        ]
        let sample = observation(peers, mainX: 825)
        let result = MenuBarRecoveryPlan.evaluate(
            previous: sample,
            current: sample,
            visibleOrder: ["tinycal", "tizi", "sogou"],
            alignVisibleOrder: true
        )
        guard case let .move(move) = result else { return XCTFail("Expected tail visible-order move, got \(result)") }
        XCTAssertEqual(move.id, "sogou")
        XCTAssertEqual(move.destinationWindowID, 32)
        XCTAssertEqual(move.destinationPoint.x, 1079)
    }

    func testVisibleOrderAlignmentIsUnchangedWhenPhysicalOrderMatches() {
        let peers = [
            peer("tinycal", 904, mode: "visible", window: 31),
            peer("tizi", 1056, mode: "visible", window: 32),
            peer("sogou", 1086, mode: "visible", window: 30),
        ]
        let sample = observation(peers, mainX: 825)
        XCTAssertEqual(
            MenuBarRecoveryPlan.evaluate(
                previous: sample,
                current: sample,
                visibleOrder: ["tinycal", "tizi", "sogou"],
                alignVisibleOrder: true
            ),
            .unchanged
        )
    }

    func testRecoveryThrottleBacksOffProgressivelyAndResetsOnSuccess() {
        var throttle = MenuBarRecoveryThrottle()
        throttle.recordInputInterrupt(id: "sogou", now: 100)
        XCTAssertTrue(throttle.isCooledDown(id: "sogou", now: 104))
        XCTAssertFalse(throttle.isCooledDown(id: "sogou", now: 105))
        XCTAssertTrue(throttle.persistentlyFailedIDs().isEmpty)

        throttle.recordFailure(id: "sogou", now: 200)
        XCTAssertTrue(throttle.isCooledDown(id: "sogou", now: 214))
        XCTAssertFalse(throttle.isCooledDown(id: "sogou", now: 215))
        XCTAssertTrue(throttle.persistentlyFailedIDs().isEmpty)

        throttle.recordFailure(id: "sogou", now: 220)
        XCTAssertTrue(throttle.isCooledDown(id: "sogou", now: 279))
        XCTAssertFalse(throttle.isCooledDown(id: "sogou", now: 280))
        XCTAssertEqual(throttle.persistentlyFailedIDs(), ["sogou"])

        throttle.recordFailure(id: "sogou", now: 300)
        XCTAssertTrue(throttle.isCooledDown(id: "sogou", now: 599))
        XCTAssertFalse(throttle.isCooledDown(id: "sogou", now: 600))

        throttle.recordSuccess(id: "sogou")
        XCTAssertFalse(throttle.isCooledDown(id: "sogou", now: 301))
        XCTAssertTrue(throttle.persistentlyFailedIDs().isEmpty)
    }
}
