import XCTest
import CoreGraphics
@testable import BinDrive

final class MenuBarPointerMotionTests: XCTestCase {
    func testInterruptedMotionStaysOnAnActualDisplayIncludingNegativeOrigin() {
        let screens = [CGRect(x: -1000, y: 0, width: 1000, height: 800),
                       CGRect(x: 0, y: 0, width: 1200, height: 800)]
        var motion = MenuBarPointerMotion(location: CGPoint(x: 2, y: 300), screens: screens)
        motion.consume(type: .mouseMoved, dx: -12, dy: 0)
        XCTAssertEqual(motion.location, CGPoint(x: -10, y: 300))
        motion.consume(type: .mouseMoved, dx: 50_000, dy: 50_000)
        XCTAssertEqual(motion.end(), CGPoint(x: 1199, y: 799))
    }
    func testFirstRealDragPreservesMotionBeforeYielding() {
        for type: CGEventType in [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
            var motion = MenuBarPointerMotion(location: CGPoint(x: 180, y: 240))
            motion.consume(type: type, dx: 12, dy: -8)
            XCTAssertEqual(motion.end(), CGPoint(x: 192, y: 232))
        }
        var click = MenuBarPointerMotion(location: CGPoint(x: 180, y: 240))
        click.consume(type: .leftMouseDown, dx: 100, dy: 100)
        XCTAssertEqual(click.end(), CGPoint(x: 180, y: 240))
    }
    func testUserMotionSurvivesSyntheticCursorExcursion() {
        var motion = MenuBarPointerMotion(location: CGPoint(x: 180, y: 240))
        motion.move(dx: 12, dy: -8)
        motion.move(dx: -3, dy: 2)
        XCTAssertEqual(motion.end(), CGPoint(x: 189, y: 234))
    }
    func testTimeoutAndCancellationCannotRestoreCursorTwice() {
        var motion = MenuBarPointerMotion(location: CGPoint(x: 180, y: 240))
        XCTAssertEqual(motion.end(), CGPoint(x: 180, y: 240))
        motion.move(dx: 20, dy: 10)
        XCTAssertNil(motion.end())
        XCTAssertEqual(motion.location, CGPoint(x: 180, y: 240))
    }
    func testInvalidDeltaCannotWarpPointerToInvalidCoordinate() {
        var motion = MenuBarPointerMotion(location: CGPoint(x: -400, y: 20))
        motion.move(dx: .nan, dy: 2)
        motion.move(dx: 2, dy: .infinity)
        XCTAssertEqual(motion.end(), CGPoint(x: -400, y: 20))
    }

    func testPassiveMouseMovedMicroJitterIsAbsorbedWhileActiveEventsYield() {
        var motion = MenuBarPointerMotion(location: CGPoint(x: 300, y: 300))
        motion.consume(type: .mouseMoved, dx: 3, dy: -4)
        XCTAssertEqual(motion.cumulativeDistance, 5, accuracy: 0.001)
        XCTAssertTrue(MenuBarPointerMotion.shouldAbsorbEvent(type: .mouseMoved, cumulativeDistance: motion.cumulativeDistance))

        // Deliberate large cursor sweep (> 60pt) must yield immediately.
        motion.consume(type: .mouseMoved, dx: 60, dy: 0)
        XCTAssertFalse(MenuBarPointerMotion.shouldAbsorbEvent(type: .mouseMoved, cumulativeDistance: motion.cumulativeDistance))
        XCTAssertEqual(motion.end(), CGPoint(x: 363, y: 296))

        // Real clicks, drags, keyboard, and scroll events ALWAYS yield immediately.
        let activeEvents: [CGEventType] = [
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .keyDown, .keyUp, .flagsChanged, .scrollWheel
        ]
        for type in activeEvents {
            XCTAssertFalse(MenuBarPointerMotion.shouldAbsorbEvent(type: type, cumulativeDistance: 0))
        }
    }
}

final class MenuBarPhysicalInputGateTests: XCTestCase {
    func testSyntheticCombinedSessionStateCannotBlockAnotherMove() {
        // Reproduces the measured state after a successful real transaction:
        // hardware flags=0, combined flags=0x20100000, hardware input idle.
        var observed: [CGEventSourceStateID] = []
        let quiet = MenuBarPhysicalInputGate.isQuiet(sessionLocked: false,
            buttonState: { state, _ in observed.append(state); return state == .combinedSessionState },
            flagsState: { state in observed.append(state); return state == .combinedSessionState ? .maskCommand : [] },
            elapsed: { state, _ in observed.append(state); return state == .combinedSessionState ? 0 : 2 })
        XCTAssertTrue(quiet)
        XCTAssertFalse(observed.isEmpty)
        XCTAssertTrue(observed.allSatisfy { $0 == .hidSystemState })
    }
    func testRealHeldModifierStillBlocksAcquisition() {
        XCTAssertFalse(MenuBarPhysicalInputGate.isQuiet(sessionLocked: false,
            buttonState: { _, _ in false }, flagsState: { _ in .maskCommand }, elapsed: { _, _ in 2 }))
    }
    func testRealHeldButtonStillBlocksAcquisition() {
        XCTAssertFalse(MenuBarPhysicalInputGate.isQuiet(sessionLocked: false,
            buttonState: { _, button in button == .left }, flagsState: { _ in [] }, elapsed: { _, _ in 2 }))
    }
    func testRecentHardwareInputBlocksAcquisitionIncludingDragAndOtherButton() {
        for recent: CGEventType in [.mouseMoved, .leftMouseDown, .otherMouseDown, .leftMouseDragged,
                                   .rightMouseDragged, .otherMouseDragged, .keyDown, .scrollWheel] {
            XCTAssertFalse(MenuBarPhysicalInputGate.isQuiet(sessionLocked: false,
                buttonState: { _, _ in false }, flagsState: { _ in [] },
                elapsed: { _, type in type == recent ? 0.1 : 2 }))
        }
    }
    func testLockedSessionDoesNotAcquireOrReadHardware() {
        var read = false
        XCTAssertFalse(MenuBarPhysicalInputGate.isQuiet(sessionLocked: true,
            buttonState: { _, _ in read = true; return false }, flagsState: { _ in read = true; return [] },
            elapsed: { _, _ in read = true; return 2 }))
        XCTAssertFalse(read)
    }
}
