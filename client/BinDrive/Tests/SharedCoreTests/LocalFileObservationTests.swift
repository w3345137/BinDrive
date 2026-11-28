import XCTest
import Foundation
import SQLite3
@testable import BinDriveCore

final class LocalFileObservationTests: XCTestCase {
    func testNewObservationRevisionCannotDuplicateALivingCaptureOfSamePath() async throws {
        let folder = try fixture(); defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try LocalUploadIntentJournal(databaseURL: folder.appendingPathComponent("uploads.sqlite"), scopeID: "nas")
        try await journal.recordFileEvents([.init(relativePath: "busy.bin", eventID: 10, flags: 0x11100)], rootKey: "root", through: 10)
        let held = try await journal.claimFileObservation(rootKey: "root")
        try await journal.recordFileEvents([.init(relativePath: "busy.bin", eventID: 11, flags: 0x11000)], rootKey: "root", through: 11)
        let duplicate = try await journal.claimFileObservation(rootKey: "root")
        let duplicateWake = try await journal.nextFileObservationDate(rootKey: "root")
        XCTAssertNil(duplicate, "A new revision must not start another multi-GB capture on the same path")
        XCTAssertNil(duplicateWake)
        try await journal.recordFileEvents([.init(relativePath: "unrelated.txt", eventID: 12, flags: 0x11100)], rootKey: "root", through: 12)
        let other = try await journal.claimFileObservation(rootKey: "root")
        XCTAssertEqual(other?.relativePath, "unrelated.txt")
        try await journal.finishFileObservation(try XCTUnwrap(other), rootKey: "root")
        try await journal.finishFileObservation(try XCTUnwrap(held), rootKey: "root")
        let newer = try await journal.claimFileObservation(rootKey: "root")
        XCTAssertEqual(newer?.relativePath, "busy.bin")
        XCTAssertEqual(newer?.eventID, 11, "The old completion releases ownership without swallowing the newer revision")
    }

    func testNewMetadataCannotBorrowHistoricalCreationProvenance() async throws {
        let folder = try fixture(); defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try LocalUploadIntentJournal(databaseURL: folder.appendingPathComponent("uploads.sqlite"), scopeID: "nas")
        try await journal.recordFileEvents([.init(relativePath: "old.txt", eventID: 10, flags: 0x11100)], rootKey: "root", through: 10)
        try await journal.recordFileEvents([.init(relativePath: "old.txt", eventID: 200, flags: 0x10400)], rootKey: "root", through: 200)
        let falselyCurrent = try await journal.claimFileObservation(rootKey: "root", realtimeOnly: true, afterEventID: 100)
        let deadline = try await journal.nextFileObservationDate(rootKey: "root", realtimeOnly: true, afterEventID: 100)
        XCTAssertNil(falselyCurrent, "A new metadata ID must not rejuvenate an old creation flag")
        XCTAssertNil(deadline)
        let old = try await journal.nextFileObservation(rootKey: "root")
        XCTAssertEqual(old?.eventID, 200)
        XCTAssertEqual(old?.priorityEventID, 10, "Content provenance and observation revision are separate facts")
        try await journal.recordFileEvents([.init(relativePath: "old.txt", eventID: 201, flags: 0x11000)], rootKey: "root", through: 201)
        try await journal.recordFileEvents([.init(relativePath: "old.txt", eventID: 202, flags: 0x10400)], rootKey: "root", through: 202)
        let changed = try await journal.claimFileObservation(rootKey: "root", realtimeOnly: true, afterEventID: 100)
        XCTAssertEqual(changed?.priorityEventID, 201, "A real content edit keeps its provenance across later metadata churn")
    }

    func testReservedLiveLaneExcludesHistoryAndMetadataOnlyChurn() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try LocalUploadIntentJournal(databaseURL: folder.appendingPathComponent("uploads.sqlite"), scopeID: "fixture")
        let now = Date()
        try await journal.recordFileEvents([
            .init(relativePath: "old-created.txt", eventID: 100, flags: 0x11100),
            .init(relativePath: "old-metadata.txt", eventID: 201, flags: 0x10400),
            .init(relativePath: "fresh.txt", eventID: 202, flags: 0x11100)
        ], rootKey: "root", through: 202, now: now)
        let claimed = try await journal.claimFileObservation(rootKey: "root", now: now, realtimeOnly: true, afterEventID: 150)
        let live = try XCTUnwrap(claimed)
        XCTAssertEqual(live.relativePath, "fresh.txt")
        try await journal.finishFileObservation(live, rootKey: "root")
        let next = try await journal.nextFileObservationDate(rootKey: "root", realtimeOnly: true, afterEventID: 150)
        XCTAssertNil(next, "Historical/metadata rows cannot hot-wake or occupy the reserved live lane")
        let history = try await journal.claimFileObservation(rootKey: "root", now: now)
        XCTAssertNotNil(history, "Historical rows remain owned by general recovery, not discarded")
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testLiveFileCannotBeStarvedByBackfillAndMetadataEventRetainsCreationPriority() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("queue.sqlite"), scopeID: "nas")
        let now = Date()
        try await journal.recordFileEvents((0..<1_000).map { .init(relativePath: "old/\($0)", eventID: 1, flags: 0) },
            rootKey: "root", through: 1, now: now.addingTimeInterval(-100))
        try await journal.recordFileEvents([.init(relativePath: "fresh.txt", eventID: 2, flags: 0x11500)], rootKey: "root", through: 2, now: now)
        try await journal.recordFileEvents([.init(relativePath: "fresh.txt", eventID: 3, flags: 0x10400)], rootKey: "root", through: 3, now: now)
        let live = try await journal.claimFileObservation(rootKey: "root", now: now)
        XCTAssertEqual(live?.relativePath, "fresh.txt")
        XCTAssertEqual((live?.flags ?? 0) & 0x100, 0x100, "Tracking metadata must not erase the pending creation event")
        try await journal.finishFileObservation(try XCTUnwrap(live), rootKey: "root")
        let onlyBackfill = try await journal.nextFileObservationDate(rootKey: "root", realtimeOnly: true)
        XCTAssertNil(onlyBackfill, "A reserved live lane must not spin on a past-due backfill deadline")
        let available = try await journal.claimFileObservation(rootKey: "root", now: now)
        XCTAssertNotNil(available, "Backfill still progresses when live work is absent")
    }

    func testObservationLeasesSerializeVersionsRecoverReusedPIDAndFenceStaleCompletion() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let database = dir.appendingPathComponent("queue.sqlite")
        let first = try LocalUploadIntentJournal(databaseURL: database, scopeID: "nas")
        let second = try LocalUploadIntentJournal(databaseURL: database, scopeID: "nas")
        try await first.recordFileEvents([.init(relativePath: "live.txt", eventID: 1, flags: 0x11500)], rootKey: "root", through: 1)
        let a = try await first.claimFileObservation(rootKey: "root")
        let occupied = try await second.claimFileObservation(rootKey: "root")
        XCTAssertNil(occupied, "Two discovery lanes cannot hash the same version concurrently")
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &raw), SQLITE_OK)
        defer { sqlite3_close(raw) }
        XCTAssertEqual(sqlite3_exec(raw, "UPDATE local_file_observation_owners SET owner_instance='earlier-process-with-reused-pid'", nil, nil, nil), SQLITE_OK)
        let b = try await second.claimFileObservation(rootKey: "root")
        XCTAssertNotEqual(a?.leaseToken, b?.leaseToken)
        try await first.finishFileObservation(try XCTUnwrap(a), rootKey: "root")
        let stillOwned = try await first.claimFileObservation(rootKey: "root")
        XCTAssertNil(stillOwned, "An old token cannot retire the recovered owner's observation")
        try await second.finishFileObservation(try XCTUnwrap(b), rootKey: "root")
        let completed = try await first.nextFileObservation(rootKey: "root")
        XCTAssertNil(completed)
    }

    func testContinuousLiveEventsStillGiveBackfillABoundedTurn() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("queue.sqlite"), scopeID: "nas")
        let now = Date()
        var events = (1...40).map { LocalFileEvent(relativePath: "live-\($0).txt", eventID: UInt64($0), flags: 0x11500) }
        events.append(.init(relativePath: "old-backfill", eventID: 0, flags: 0))
        try await journal.recordFileEvents(events, rootKey: "root", through: 40, now: now)
        var backfillTurn: Int?
        for turn in 1...34 {
            let next = try await journal.claimFileObservation(rootKey: "root", now: now)
            let item = try XCTUnwrap(next)
            if item.relativePath == "old-backfill" { backfillTurn = turn }
            try await journal.finishFileObservation(item, rootKey: "root")
        }
        XCTAssertEqual(backfillTurn, 33)
    }

    func testDeliveredBatchAndCursorSurviveReopenWithoutMixingRootsOrNASScope() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let database = dir.appendingPathComponent("uploads.sqlite")
        let first = try LocalUploadIntentJournal(databaseURL: database, scopeID: "nas-a")
        try await first.recordFileEvents([LocalFileEvent(relativePath: "folder/new.txt", eventID: 100, flags: 0x11500)],
            rootKey: "dev=1;ino=2;birth=3", through: 100, requiresRescan: true)
        let reopened = try LocalUploadIntentJournal(databaseURL: database, scopeID: "nas-a")
        let checkpoint = try await reopened.fileEventCheckpoint(rootKey: "dev=1;ino=2;birth=3")
        XCTAssertEqual(checkpoint?.eventID, 100); XCTAssertEqual(checkpoint?.needsRescan, true)
        let candidate = try await reopened.nextFileObservation(rootKey: "dev=1;ino=2;birth=3")
        XCTAssertEqual(candidate?.relativePath, "folder/new.txt")
        let otherRoot = try await reopened.fileEventCheckpoint(rootKey: "dev=1;ino=9;birth=3")
        XCTAssertNil(otherRoot)
        let otherNAS = try LocalUploadIntentJournal(databaseURL: database, scopeID: "nas-b")
        let other = try await otherNAS.nextFileObservation(rootKey: "dev=1;ino=2;birth=3")
        XCTAssertNil(other)
    }

    func testOldCompletionAndOutOfOrderDeliveryCannotHideNewWrite() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "nas")
        try await journal.recordFileEvents([.init(relativePath: "new.txt", eventID: 10, flags: 0x11500)], rootKey: "root", through: 10)
        let pending = try await journal.nextFileObservation(rootKey: "root")
        let old = try XCTUnwrap(pending)
        try await journal.recordFileEvents([.init(relativePath: "new.txt", eventID: 12, flags: 0x11000)], rootKey: "root", through: 12)
        try await journal.finishFileObservation(old, rootKey: "root")
        try await journal.recordFileEvents([.init(relativePath: "new.txt", eventID: 11, flags: 0x11500)], rootKey: "root", through: 11)
        let fresh = try await journal.nextFileObservation(rootKey: "root")
        XCTAssertEqual(fresh?.eventID, 12)
        XCTAssertGreaterThan(try XCTUnwrap(fresh).revision, old.revision)
        try await journal.finishFileObservation(try XCTUnwrap(fresh), rootKey: "root")
        try await journal.recordFileEvents([.init(relativePath: "new.txt", eventID: 12, flags: 0x11000)], rootKey: "root", through: 12)
        let replay = try await journal.nextFileObservation(rootKey: "root")
        XCTAssertNil(replay, "Replayed events must not resurrect completed work")
        let cursor = try await journal.fileEventCheckpoint(rootKey: "root")
        XCTAssertEqual(cursor?.eventID, 12)
    }

    func testFailedCaptureBacksOffIndependentlyAndNewHistoryLossCannotBeClearedByOldRescan() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "nas")
        let now = Date()
        try await journal.recordFileEvents([.init(relativePath: "old.txt", eventID: 10, flags: 0x11500)], rootKey: "root", through: 10, now: now)
        let first = try await journal.nextFileObservation(rootKey: "root", now: now)
        try await journal.finishFileObservation(try XCTUnwrap(first), rootKey: "root", detail: "source still being saved", retryAt: now.addingTimeInterval(15))
        try await journal.recordFileEvents([.init(relativePath: "fresh.txt", eventID: 11, flags: 0x11500)], rootKey: "root", through: 11, requiresRescan: true, now: now)
        let next = try await journal.nextFileObservation(rootKey: "root", now: now)
        XCTAssertEqual(next?.relativePath, "fresh.txt")
        try await journal.finishFileEventRescan(rootKey: "root", through: 10)
        let cursor = try await journal.fileEventCheckpoint(rootKey: "root")
        XCTAssertEqual(cursor?.needsRescan, true)
        try await journal.finishFileEventRescan(rootKey: "root", through: 11)
        let incomplete = try await journal.fileEventCheckpoint(rootKey: "root")
        XCTAssertEqual(incomplete?.needsRescan, true, "Matching cursor cannot clear unfinished traversal/capture")
        while let candidate = try await journal.nextFileObservation(rootKey: "root", now: now.addingTimeInterval(60)) {
            try await journal.finishFileObservation(candidate, rootKey: "root")
        }
        try await journal.finishFileEventRescan(rootKey: "root", through: 11)
        let finished = try await journal.fileEventCheckpoint(rootKey: "root")
        XCTAssertEqual(finished?.needsRescan, false)
    }

    func testOlderHistoryLossRequeuesRootAfterNewerRootWasAlreadyHandled() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "nas")
        try await journal.recordFileEvents([.init(relativePath: "", eventID: 20, flags: 0x20000)], rootKey: "root", through: 20)
        let old = try await journal.nextFileObservation(rootKey: "root")
        try await journal.finishFileObservation(try XCTUnwrap(old), rootKey: "root")
        try await journal.recordFileEvents([], rootKey: "root", through: 19, requiresRescan: true)
        let root = try await journal.nextFileObservation(rootKey: "root")
        XCTAssertEqual(root?.relativePath, "")
        XCTAssertEqual(root?.eventID, 20)
        XCTAssertGreaterThan(try XCTUnwrap(root).revision, try XCTUnwrap(old).revision)
        try await journal.finishFileEventRescan(rootKey: "root", through: 20)
        let pending = try await journal.fileEventCheckpoint(rootKey: "root")
        XCTAssertEqual(pending?.needsRescan, true)
    }

    func testDirectoryDependencyWakeFencesRevisionAndHeldConflictDoesNotBecomeRescanSuccess() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "nas")
        let now = Date()
        try await journal.recordFileEvents([.init(relativePath: "parent/child", eventID: 1, flags: 0x20000)], rootKey: "root", through: 1, now: now)
        let old = try await journal.nextFileObservation(rootKey: "root", now: now)
        let revision = try await journal.parentAvailabilityRevision(relativePath: "parent")
        try await journal.parentDirectoryAvailable(rootKey: "root", relativePath: "parent", now: now)
        try await journal.finishFileObservation(try XCTUnwrap(old), rootKey: "root", detail: "parent pending", retryAt: now.addingTimeInterval(60),
            dependencyPath: "parent", dependencyRevision: revision)
        let ready = try await journal.nextFileObservation(rootKey: "root", now: Date())
        XCTAssertEqual(ready?.relativePath, "parent/child")
        try await journal.finishFileObservation(try XCTUnwrap(ready), rootKey: "root", detail: "ambiguous directory", blocked: true)
        let retry = try await journal.nextFileObservation(rootKey: "root", now: now.addingTimeInterval(1000))
        XCTAssertNil(retry, "An identity conflict must not cause perpetual timer/network retries")
        let remaining = try await journal.outstandingFileObservations(rootKey: "root")
        XCTAssertEqual(remaining, 1)
    }

    func testInvalidBatchCannotAdvanceCheckpointOrPartiallyQueueSafePrefix() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "nas")
        do {
            try await journal.recordFileEvents([.init(relativePath: "safe.txt", eventID: 1, flags: 0),
                .init(relativePath: "../outside", eventID: 2, flags: 0)], rootKey: "root", through: 2)
            XCTFail("Reject the entire invalid delivered batch")
        } catch { XCTAssertEqual(error as? LocalUploadJournalError, .invalidIntent) }
        let checkpoint = try await journal.fileEventCheckpoint(rootKey: "root")
        let candidate = try await journal.nextFileObservation(rootKey: "root")
        XCTAssertNil(checkpoint); XCTAssertNil(candidate)
    }

    func testActualFSEventsObserveNormalNewFileWithoutReadingItsBody() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let observed = expectation(description: "ordinary filesystem creation was delivered")
        observed.assertForOverFulfill = false
        let watcher = try LocalFileEventWatcher(root: dir, since: nil) { events, _, _ in
            if events.contains(where: { $0.relativePath == "normal-new-file.txt" && $0.eventID > 0 }) { observed.fulfill() }
        }
        defer { watcher.stop() }
        try Data("independent filesystem event fixture".utf8).write(to: dir.appendingPathComponent("normal-new-file.txt"))
        await fulfillment(of: [observed], timeout: 8)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("normal-new-file.txt")), Data("independent filesystem event fixture".utf8))
    }
}
