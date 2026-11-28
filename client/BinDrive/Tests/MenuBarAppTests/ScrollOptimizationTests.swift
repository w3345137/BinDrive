import XCTest
import CoreGraphics
@testable import BinDrive

final class ScrollOptimizationTests: XCTestCase {
    func testApplicationRuleOverridesOnlyMatchingExecutable() {
        let global = ScrollRuntimeOptions(reverse: true, smooth: true, speed: 3.25, step: 32.8, duration: 2)
        let configuration = ScrollRuntimeConfiguration(
            global: global,
            applicationRules: [
                ScrollApplicationRule(
                    executablePath: "/Applications/Game.app/Contents/MacOS/Game",
                    displayName: "Game",
                    reverse: true,
                    smooth: false
                ),
            ]
        )

        XCTAssertEqual(
            configuration.options(forExecutablePath: "/Applications/Game.app/Contents/MacOS/Game"),
            ScrollRuntimeOptions(reverse: true, smooth: false, speed: 3.25, step: 32.8, duration: 2)
        )
        XCTAssertEqual(configuration.options(forExecutablePath: "/Applications/Finder.app/Contents/MacOS/Finder"), global)
    }

    func testTrackpadSignalsArePassedThrough() {
        XCTAssertTrue(ScrollDeviceClassifier.isTrackpad(isContinuous: 1, phase: 0, momentumPhase: 0))
        XCTAssertTrue(ScrollDeviceClassifier.isTrackpad(isContinuous: 0, phase: 1, momentumPhase: 0))
        XCTAssertTrue(ScrollDeviceClassifier.isTrackpad(isContinuous: 0, phase: 0, momentumPhase: 2))
        XCTAssertFalse(ScrollDeviceClassifier.isTrackpad(isContinuous: 0, phase: 0, momentumPhase: 0))
    }
    func testSmallStepsConservePixelsAtDifferentFrameRates() {
        for dt in [1.0 / 60, 1.0 / 120, 1.0 / 144] {
            var motion = SmoothWheelDynamics()
            motion.enqueue(x: 3.4, y: 32.8, duration: 0.28)
            var x = 0, y = 0
            for _ in 0..<100 {
                let output = motion.advance(seconds: dt)
                x += Int(output.x); y += Int(output.y)
            }
            XCTAssertEqual(x, 3)
            XCTAssertEqual(y, 33)
            XCTAssertFalse(motion.isActive)
        }
    }
    func testDirectionReversalDoesNotFightOldTail() {
        var motion = SmoothWheelDynamics()
        motion.enqueue(x: 0, y: 100, duration: 0.2)
        _ = motion.advance(seconds: 0.02)
        motion.enqueue(x: 0, y: -30, duration: 0.2)
        XCTAssertLessThan(motion.advance(seconds: 0.01).y, 0)
    }
    func testPointerJitterAndNonModifierFlagsDoNotCutAnimation() {
        XCTAssertTrue(ScrollEventContext.canContinue(from: .zero, to: CGPoint(x: 3, y: 2),
            flags: [.maskNonCoalesced], currentFlags: []))
        XCTAssertFalse(ScrollEventContext.canContinue(from: .zero, to: .zero,
            flags: [], currentFlags: [.maskCommand]))
        XCTAssertFalse(ScrollEventContext.canContinue(from: .zero, to: CGPoint(x: 200, y: 0),
            flags: [], currentFlags: []))
    }
    func testContinuousInputKeepsAllTravelAndStopsAfterTail() {
        var motion = SmoothWheelDynamics()
        var total = 0
        for _ in 0..<12 {
            motion.enqueue(x: 0, y: 32, duration: 0.17)
            total += Int(motion.advance(seconds: 0.03).y)
        }
        for _ in 0..<30 { total += Int(motion.advance(seconds: 1.0 / 120).y) }
        XCTAssertEqual(total, 384)
        XCTAssertFalse(motion.isActive)
    }

}
