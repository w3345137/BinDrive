import Foundation
import XCTest
@testable import BinDrive

final class NASCertificateChangeTests: XCTestCase {
    func testConflictCopyBatchRequiresExplicitHashesUniqueFilesAndSeparateContainer() {
        func file(_ name: String = "page.png", _ hash: String = String(repeating: "a", count: 64)) -> AppCLI.ConflictCopyBatch.File {
            .init(originalID: "nas-original", sourceSnapshotPath: "/private/protected/page.png",
                  sourceSHA256: hash, expectedOriginalMD5: String(repeating: "b", count: 32), name: name)
        }
        func batch(_ files: [AppCLI.ConflictCopyBatch.File], _ folder: String = "BinDrive-Conflict-Recovery-fixture") -> AppCLI.ConflictCopyBatch {
            .init(parentID: "nas-parent", folderName: folder, files: files)
        }
        XCTAssertTrue(AppCLI.isValidConflictCopyBatch(batch([file()])))
        XCTAssertFalse(AppCLI.isValidConflictCopyBatch(batch([])))
        XCTAssertFalse(AppCLI.isValidConflictCopyBatch(batch([file(), file()])))
        XCTAssertFalse(AppCLI.isValidConflictCopyBatch(batch([file("../page.png")])))
        XCTAssertFalse(AppCLI.isValidConflictCopyBatch(batch([file("page.png", "bad")])) )
        XCTAssertFalse(AppCLI.isValidConflictCopyBatch(batch([file()], "existing-user-directory")))
    }
    func testExplicitNamespaceReconciliationRejectsAmbiguousOrDestructiveTargets() {
        func request(_ source: String = "old/folder", _ destination: String = "new/folder", id: String = "nas-fixture") -> AppCLI.NamespaceReconciliation {
            .init(id: id, sourcePath: source, destinationPath: destination)
        }
        XCTAssertTrue(AppCLI.isValidNamespaceReconciliation([request()]))
        for target in ["/absolute", "new/../escape", ".Trash/folder", "new//folder", "old/folder/child", "old/folder", "new/\0bad"] {
            XCTAssertFalse(AppCLI.isValidNamespaceReconciliation([request("old/folder", target)]))
        }
        XCTAssertFalse(AppCLI.isValidNamespaceReconciliation([request(id: "nas-root")]))
        XCTAssertFalse(AppCLI.isValidNamespaceReconciliation([request(), request()]))
    }
    func testPendingSetNotificationFeedbackCannotStartBackToBackQueries() {
        var schedule = NASPendingSetPollSchedule()
        XCTAssertEqual(schedule.delay(at: 100), 0)
        schedule.didStart(at: 100)
        schedule.didFinish(at: 101)
        // Actual daemon warning was a new check 0.082 seconds later.
        XCTAssertEqual(schedule.delay(at: 101.082), 13.918, accuracy: 0.001)
        XCTAssertEqual(schedule.delay(at: 115), 0)
        schedule.didStart(at: 115)
        schedule.didFinish(at: 135)
        // A slow or failed read cannot immediately consume another slot.
        XCTAssertEqual(schedule.delay(at: 135), 5)
        XCTAssertEqual(schedule.delay(at: 140), 0)
    }
    func testRecoveryBatchIsExplicitBoundedAndCannotIncludeRoot() {
        XCTAssertTrue(AppCLI.isValidRetryBatch(["nas-fixture", "nas-fixture-2"]))
        XCTAssertFalse(AppCLI.isValidRetryBatch([]))
        XCTAssertFalse(AppCLI.isValidRetryBatch(["nas-root"]))
        XCTAssertFalse(AppCLI.isValidRetryBatch(["unrelated-provider"]))
        XCTAssertFalse(AppCLI.isValidRetryBatch(["nas-duplicate", "nas-duplicate"]))
        XCTAssertFalse(AppCLI.isValidRetryBatch((0..<65).map { "nas-\($0)" }))
    }
    func testRuntimeTLSFailuresTriggerInspectionButOrdinaryNetworkFailuresDoNot() {
        for code in [NSURLErrorCancelled, NSURLErrorSecureConnectionFailed,
                     NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate] {
            XCTAssertTrue(NASCertificateTrustChange.needsInspection(after:
                NSError(domain: NSURLErrorDomain, code: code)))
        }
        for code in [NSURLErrorTimedOut, NSURLErrorNotConnectedToInternet, NSURLErrorCannotConnectToHost] {
            XCTAssertFalse(NASCertificateTrustChange.needsInspection(after:
                NSError(domain: NSURLErrorDomain, code: code)))
        }
        XCTAssertFalse(NASCertificateTrustChange.needsInspection(after: CancellationError()))
    }
}
