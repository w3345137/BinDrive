import XCTest
@testable import BinDrive

final class TimeMachineManagementTests: XCTestCase {
    func testBackupHistoryUsesChineseTwentyFourHourDateFormat() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let date = Date(timeIntervalSince1970: 1_789_306_980)
        XCTAssertEqual(TimeMachineDisplay.backupDate(date, timeZone: zone), "2026年9月13日 21:43")
    }

    func testFullDiskAccessFailureIsRecognizedWithoutShowingRawTmutilText() {
        XCTAssertTrue(TimeMachineParser.requiresFullDiskAccess(
            "tmutil: listbackups requires Full Disk Access privileges."
        ))
        XCTAssertFalse(TimeMachineParser.requiresFullDiskAccess("Backup disk is not available."))
    }

    func testBackupHistoryParsesSortsAndDeduplicatesTmutilPaths() throws {
        let records = TimeMachineParser.backups(from: """
        /Volumes/.timemachine/id/2026-09-06-002324.backup/2026-09-06-002324.backup
        /Volumes/.timemachine/id/2026-09-13-210831.backup/2026-09-13-210831.backup
        /Volumes/.timemachine/id/2026-09-13-210831.backup/2026-09-13-210831.backup
        malformed output
        """)

        XCTAssertEqual(records.count, 2)
        XCTAssertTrue(records[0].path.contains("2026-09-13-210831.backup"))
        XCTAssertTrue(records[1].path.contains("2026-09-06-002324.backup"))
    }

    func testDestinationXMLIsParsedWithoutMountingBackupDisk() throws {
        let plist: [String: Any] = [
            "Destinations": [[
                "ID": "destination-id",
                "Name": "TIME",
                "Kind": "Local"
            ]]
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )

        XCTAssertEqual(
            TimeMachineParser.destinations(from: data),
            [TimeMachineDestination(id: "destination-id", name: "TIME", kind: "Local", url: nil)]
        )
    }

    func testStatusParsesIdleAndRunningProgress() {
        let idle = TimeMachineParser.status(from: "Running = 0; Percent = \"-1\";")
        XCTAssertFalse(idle.isRunning)
        XCTAssertNil(idle.progress)

        let running = TimeMachineParser.status(
            from: """
            Running = 1; Percent = "0.375"; BackupPhase = Copying;
            DateOfStateChange = "2026-09-13 12:42:23 +0000";
            DestinationMountPoint = "/Volumes/TIME";
            Progress = { Percent = "0.375"; TimeRemaining = "1243.785"; bytes = 139264000; files = 368; totalBytes = 714203435008; totalFiles = 4486854; };
            """
        )
        XCTAssertTrue(running.isRunning)
        XCTAssertEqual(running.progress, 0.375)
        XCTAssertEqual(running.phase, "Copying")
        XCTAssertEqual(running.bytesCopied, 139_264_000)
        XCTAssertEqual(running.totalBytes, 714_203_435_008)
        XCTAssertEqual(running.filesCopied, 368)
        XCTAssertEqual(running.totalFiles, 4_486_854)
        XCTAssertEqual(running.systemRemainingSeconds, 1243.785)
        XCTAssertEqual(running.destinationMountPoint, "/Volumes/TIME")
        XCTAssertNotNil(running.stateChangedAt)
    }

    func testProgressEstimatorUsesConsecutiveSamplesAndResetsAtPhaseChange() {
        var estimator = TimeMachineProgressEstimator()
        let start = Date(timeIntervalSince1970: 1_000)
        let first = TimeMachineBackupStatus(
            isRunning: true, progress: 0.20, phase: "Copying", bytesCopied: 1_000, totalBytes: 10_000
        )
        XCTAssertEqual(
            estimator.observe(first, at: start),
            TimeMachineProgressEstimate(bytesPerSecond: nil, remainingSeconds: nil)
        )
        let second = TimeMachineBackupStatus(
            isRunning: true, progress: 0.25, phase: "Copying", bytesCopied: 2_000, totalBytes: 10_000
        )
        let estimate = estimator.observe(second, at: start.addingTimeInterval(10))
        XCTAssertEqual(estimate.bytesPerSecond, 100)
        XCTAssertEqual(try XCTUnwrap(estimate.remainingSeconds), 150, accuracy: 0.001)

        let changed = TimeMachineBackupStatus(
            isRunning: true, progress: 0.30, phase: "Finishing", bytesCopied: 2_500, totalBytes: 10_000
        )
        XCTAssertEqual(
            estimator.observe(changed, at: start.addingTimeInterval(20)),
            TimeMachineProgressEstimate(bytesPerSecond: nil, remainingSeconds: nil)
        )
    }

    func testPreferencesExposeLatestSnapshotCapacityAndEncryption() throws {
        let earlier = Date(timeIntervalSince1970: 100)
        let later = Date(timeIntervalSince1970: 200)
        let plist: [String: Any] = [
            "AutoBackup": true,
            "Destinations": [[
                "SnapshotDates": [earlier, later],
                "BytesUsed": 900,
                "BytesAvailable": 100,
                "LastKnownEncryptionState": "Encrypted"
            ]]
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .binary,
            options: 0
        )

        let preferences = TimeMachineParser.preferences(from: data)
        XCTAssertTrue(preferences.automaticBackups)
        XCTAssertEqual(preferences.latestBackup, later)
        XCTAssertEqual(preferences.bytesUsed, 900)
        XCTAssertEqual(preferences.bytesAvailable, 100)
        XCTAssertTrue(preferences.encrypted)
    }
}
