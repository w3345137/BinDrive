import Foundation
import XCTest
@testable import BinDriveCore

final class StabilityObservationTests: XCTestCase {
    func testReplacementHealthObservationUsesCurrentSchema() {
        XCTAssertEqual(StabilityObservation.schemaVersion, 2)
        XCTAssertEqual(StabilityObservation(startedAt: Date()).schema, 2)
    }

    func testQuickRestartKeepsContinuousWindow() {
        let start = Date(timeIntervalSince1970: 1_000)
        var observation = StabilityObservation(startedAt: start)
        observation.recordLaunch(at: start)
        observation.recordHeartbeat(at: start.addingTimeInterval(60), healthy: true)
        observation.recordExpectedTermination(at: start.addingTimeInterval(119))
        observation.recordLaunch(at: start.addingTimeInterval(120))

        XCTAssertEqual(observation.continuousSince, start)
        XCTAssertEqual(observation.launchCount, 2)
        XCTAssertEqual(observation.interruptionCount, 0)
    }

    func testUnexpectedQuickRestartResetsContinuousWindow() {
        let start = Date(timeIntervalSince1970: 1_500)
        let relaunched = start.addingTimeInterval(90)
        var observation = StabilityObservation(startedAt: start)
        observation.recordLaunch(at: start)
        observation.recordHeartbeat(at: start.addingTimeInterval(60), healthy: true)
        observation.recordLaunch(at: relaunched)

        XCTAssertEqual(observation.continuousSince, relaunched)
        XCTAssertEqual(observation.interruptionCount, 1)
        XCTAssertEqual(observation.previousRunEndedCleanly, false)
    }

    func testLongProcessGapResetsContinuousWindow() {
        let start = Date(timeIntervalSince1970: 2_000)
        let relaunched = start.addingTimeInterval(302)
        var observation = StabilityObservation(startedAt: start)
        observation.recordLaunch(at: start)
        observation.recordExpectedTermination(at: start.addingTimeInterval(1))
        observation.recordLaunch(at: relaunched)

        XCTAssertEqual(observation.continuousSince, relaunched)
        XCTAssertEqual(observation.interruptionCount, 1)
    }

    func testSustainedUnhealthyStateDoesNotAccrueReadiness() {
        let start = Date(timeIntervalSince1970: 3_000)
        var observation = StabilityObservation(startedAt: start)
        observation.recordLaunch(at: start)
        observation.recordHeartbeat(at: start.addingTimeInterval(60), healthy: false)
        observation.recordHeartbeat(at: start.addingTimeInterval(361), healthy: false)
        observation.recordHeartbeat(at: start.addingTimeInterval(420), healthy: false)
        observation.recordHeartbeat(at: start.addingTimeInterval(480), healthy: true)

        XCTAssertEqual(observation.interruptionCount, 1)
        XCTAssertEqual(observation.continuousSince, start.addingTimeInterval(480))
        XCTAssertEqual(observation.lastHealthyAt, start.addingTimeInterval(480))
    }

    func testStoreRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveStabilityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("observation.json")
        var expected = StabilityObservation(startedAt: Date(timeIntervalSince1970: 4_000))
        expected.recordLaunch(at: Date(timeIntervalSince1970: 4_000))
        expected.recordHeartbeat(at: Date(timeIntervalSince1970: 4_060), healthy: true)

        try StabilityObservationStore.save(expected, to: url)

        XCTAssertEqual(try StabilityObservationStore.load(from: url), expected)
    }
}
