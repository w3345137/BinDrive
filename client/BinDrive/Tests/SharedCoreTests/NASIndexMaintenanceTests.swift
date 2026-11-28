import XCTest
@testable import BinDriveCore

final class NASIndexMaintenanceTests: XCTestCase {
    func testWeeklyIndexDoesNotTriggerDailyEmergencyBuild() {
        let now = Date()
        XCTAssertFalse(NASIndexMaintenancePolicy.shouldRequestRebuild(
            publishedAt: now.addingTimeInterval(-7 * 86400), lastAttempt: nil, now: now))
        XCTAssertTrue(NASIndexMaintenancePolicy.shouldRequestRebuild(
            publishedAt: now.addingTimeInterval(-9 * 86400), lastAttempt: nil, now: now))
        XCTAssertFalse(NASIndexMaintenancePolicy.shouldRequestRebuild(
            publishedAt: nil, lastAttempt: now.addingTimeInterval(-3600), now: now))
        XCTAssertTrue(NASIndexMaintenancePolicy.shouldRequestRebuild(
            publishedAt: nil, lastAttempt: now.addingTimeInterval(-7 * 3600), now: now))
    }

    func testNormalPollingLeavesAnHourOfNASIdleTime() {
        XCTAssertEqual(NASIndexMaintenancePolicy.pollInterval(building: false, hasIndex: true), 3600)
        XCTAssertEqual(NASIndexMaintenancePolicy.pollInterval(building: true, hasIndex: true), 60)
        XCTAssertEqual(NASIndexMaintenancePolicy.pollInterval(building: false, hasIndex: false), 60)
    }
    func testStaleAndMissingIndexAllowClientTakeover() {
        let now = Date()
        XCTAssertFalse(NASIndexMaintenancePolicy.hasFreshIndex(publishedAt: nil, now: now))
        XCTAssertFalse(NASIndexMaintenancePolicy.hasFreshIndex(publishedAt: now.addingTimeInterval(-9 * 86400), now: now))
        XCTAssertTrue(NASIndexMaintenancePolicy.hasFreshIndex(publishedAt: now.addingTimeInterval(-3600), now: now))
        XCTAssertFalse(NASIndexMaintenancePolicy.hasFreshIndex(publishedAt: now.addingTimeInterval(3600), now: now))
    }
}
