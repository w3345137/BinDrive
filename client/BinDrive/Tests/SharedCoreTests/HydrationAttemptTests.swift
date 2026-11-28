import XCTest
import SQLite3
@testable import BinDriveCore

final class HydrationAttemptTests: XCTestCase {
    private func fixture(pinned: Bool = true) async throws -> (URL, MetadataStore, RemoteDriveItem) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HydrationAttempt-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("synthetic.sqlite"))
        let root = RemoteDriveItem(id: "root", parentID: nil, name: "root", relativePath: "",
            isFolder: true, isRoot: true, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: "root-v1", cTag: nil, quickXorHash: nil)
        let file = RemoteDriveItem(id: "file", parentID: "root", name: "file", relativePath: "file",
            isFolder: false, isRoot: false, isDeleted: false, size: 12, modifiedAt: nil,
            eTag: "v1", cTag: nil, quickXorHash: nil,
            availabilityPolicy: pinned ? .keepDownloaded : .availableEvictable)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([root, file])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://synthetic-hydration")!, rootID: "root")
        _ = try await store.prepareHydrationQueue()
        return (directory, store, file)
    }

    func testOlderAttemptAndLegacyCallbacksCannotOverwriteNewCompletion() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldValue = try await store.beginHydrationAttempt(for: file)
        let old = try XCTUnwrap(oldValue)
        let newValue = try await store.beginHydrationAttempt(for: file)
        let newer = try XCTUnwrap(newValue)
        XCTAssertNotEqual(old.token, newer.token)
        let committed = try await store.markHydrationCompleted(attempt: newer, bytes: 12)
        let staleFailure = try await store.markHydrationFailed(attempt: old, error: "late")
        let staleProgress = try await store.markHydrationProgress(attempt: old, bytes: 3)
        let staleCompletion = try await store.markHydrationCompleted(attempt: old, bytes: 12)
        try await store.markHydrationFailed(remoteID: file.id, error: "legacy late")
        try await store.markHydrationProgress(remoteID: file.id, bytes: 3)
        try await store.markHydrationDownloading(remoteID: file.id)
        XCTAssertTrue(committed)
        XCTAssertFalse(staleFailure)
        XCTAssertFalse(staleProgress)
        XCTAssertFalse(staleCompletion)
        let state = try await store.hydrationProgress()
        XCTAssertEqual(state.completedFiles, 1)
        XCTAssertEqual(state.completedBytes, 12)
        XCTAssertEqual(state.activeFiles, 0)
        XCTAssertEqual(state.failedFiles, 0)
    }

    func testCompletedAndFailedAttemptsAreTerminal() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let value = try await store.beginHydrationAttempt(for: file)
        let attempt = try XCTUnwrap(value)
        let failed = try await store.markHydrationFailed(attempt: attempt, error: "cancelled")
        let lateComplete = try await store.markHydrationCompleted(attempt: attempt, bytes: 12)
        let lateProgress = try await store.markHydrationProgress(attempt: attempt, bytes: 12)
        XCTAssertTrue(failed)
        XCTAssertFalse(lateComplete)
        XCTAssertFalse(lateProgress)
        let newerValue = try await store.beginHydrationAttempt(for: file)
        let newer = try XCTUnwrap(newerValue)
        let committed = try await store.markHydrationCompleted(attempt: newer, bytes: 12)
        let lateFailure = try await store.markHydrationFailed(attempt: newer, error: "too late")
        XCTAssertTrue(committed)
        XCTAssertFalse(lateFailure)
    }

    func testSameSizeContentChangeRejectsOldAttemptBeforeQueuePreparation() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let value = try await store.beginHydrationAttempt(for: file)
        let old = try XCTUnwrap(value)
        let changed = RemoteDriveItem(id: file.id, parentID: file.parentID, name: file.name,
            relativePath: file.relativePath, isFolder: false, isRoot: false, isDeleted: false,
            size: file.size, modifiedAt: nil, eTag: "v2", cTag: nil, quickXorHash: nil,
            availabilityPolicy: .keepDownloaded)
        try await store.applyRemoteMutation(changed, replacing: file)
        let oldComplete = try await store.markHydrationCompleted(attempt: old, bytes: 12)
        let oldFailure = try await store.markHydrationFailed(attempt: old, error: "old version")
        let staleBegin = try await store.beginHydrationAttempt(for: file)
        XCTAssertFalse(oldComplete)
        XCTAssertFalse(oldFailure)
        XCTAssertNil(staleBegin)
        let newValue = try await store.beginHydrationAttempt(for: changed)
        let newer = try XCTUnwrap(newValue)
        XCTAssertEqual(newer.expectedETag, "v2")
        let newComplete = try await store.markHydrationCompleted(attempt: newer, bytes: 12)
        XCTAssertTrue(newComplete)
    }

    func testPathChangeRejectsOldAttemptEvenWithSameETagAndSize() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let value = try await store.beginHydrationAttempt(for: file)
        let old = try XCTUnwrap(value)
        let moved = RemoteDriveItem(id: file.id, parentID: file.parentID, name: "moved",
            relativePath: "moved", isFolder: false, isRoot: false, isDeleted: false,
            size: file.size, modifiedAt: nil, eTag: file.eTag, cTag: nil, quickXorHash: nil,
            availabilityPolicy: .keepDownloaded)
        try await store.applyRemoteMutation(moved, replacing: file)
        let accepted = try await store.markHydrationCompleted(attempt: old, bytes: 12)
        XCTAssertFalse(accepted)
    }

    func testCTagOnlyChangeWithSameOrMissingETagRejectsOldAttemptAndRequeuesCompleted() async throws {
        for etag in ["same-etag" as String?, nil] {
            let (directory, store, original) = try await fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            func version(_ ctag: String) -> RemoteDriveItem {
                RemoteDriveItem(id: original.id, parentID: original.parentID, name: original.name,
                    relativePath: original.relativePath, isFolder: false, isRoot: false, isDeleted: false,
                    size: original.size, modifiedAt: nil, eTag: etag, cTag: ctag, quickXorHash: nil,
                    availabilityPolicy: .keepDownloaded)
            }
            let first = version("content-v1")
            try await store.applyRemoteMutation(first, replacing: original)
            _ = try await store.prepareHydrationQueue()
            let reservations = try await store.reserveMissingPinnedFiles(limit: 1)
            XCTAssertEqual(reservations.first?.expectedCTag, "content-v1")
            let value = try await store.beginHydrationAttempt(for: first)
            let old = try XCTUnwrap(value)
            XCTAssertEqual(old.expectedCTag, "content-v1")
            let committed = try await store.markHydrationCompleted(attempt: old, bytes: 12)
            XCTAssertTrue(committed)
            let second = version("content-v2")
            try await store.applyRemoteMutation(second, replacing: first)
            let stalePresence = try await store.recordVerifiedHydration(attempt: old, bytes: 12)
            let staleBegin = try await store.beginHydrationAttempt(for: first)
            XCTAssertFalse(stalePresence)
            XCTAssertNil(staleBegin)
            let reset: HydrationProgress
            if etag == nil {
                try await store.setUserAvailabilityPolicy(itemIDs: [original.id], policy: .keepDownloaded)
                reset = try await store.hydrationProgress()
            } else {
                reset = try await store.prepareHydrationQueue()
            }
            XCTAssertEqual(reset.completedFiles, 0)
            XCTAssertEqual(reset.queuedFiles, 1)
            let oldFailure = try await store.markHydrationFailed(attempt: old, error: "old content version")
            XCTAssertFalse(oldFailure)
            let newerValue = try await store.beginHydrationAttempt(for: second)
            let newer = try XCTUnwrap(newerValue)
            let newComplete = try await store.recordVerifiedHydration(attempt: newer, bytes: 12)
            XCTAssertTrue(newComplete)
        }
    }

    func testFirstProviderAdoptsReservationThenConcurrentFetchSupersedesIt() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reservations = try await store.reserveMissingPinnedFiles(limit: 1)
        let reserved = try XCTUnwrap(reservations.first?.attempt)
        let provider = try MetadataStore(databaseURL: directory.appendingPathComponent("synthetic.sqlite"))
        let value = try await provider.beginHydrationAttempt(for: file)
        let fetch = try XCTUnwrap(value)
        XCTAssertEqual(fetch.token, reserved.token)
        let overlapValue = try await provider.beginHydrationAttempt(for: file)
        let overlap = try XCTUnwrap(overlapValue)
        XCTAssertNotEqual(overlap.token, reserved.token)
        let stale = try await store.markHydrationFailed(attempt: reserved, error: "repair late")
        let committed = try await provider.markHydrationCompleted(attempt: overlap, bytes: 12)
        XCTAssertFalse(stale)
        XCTAssertTrue(committed)
    }

    func testOrdinaryOnDemandReadDoesNotCreateHydrationQueueEntry() async throws {
        let (directory, store, file) = try await fixture(pinned: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let attempt = try await store.beginHydrationAttempt(for: file)
        let progress = try await store.hydrationProgress()
        XCTAssertNil(attempt)
        XCTAssertEqual(progress.totalFiles, 0)
    }

    func testRepairTimeoutCannotFailProviderThatAdoptedItsReservation() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reservations = try await store.reserveMissingPinnedFiles(limit: 1)
        let reservation = try XCTUnwrap(reservations.first?.attempt)
        let value = try await store.beginHydrationAttempt(for: file)
        let fetch = try XCTUnwrap(value)
        XCTAssertEqual(fetch.token, reservation.token)
        XCTAssertFalse(reservation.isProviderFetch)
        XCTAssertTrue(fetch.isProviderFetch)
        let requesterFailure = try await store.markHydrationFailed(attempt: reservation, error: "coordinator timed out")
        let completion = try await store.markHydrationCompleted(attempt: fetch, bytes: 12)
        let state = try await store.hydrationProgress()
        XCTAssertFalse(requesterFailure)
        XCTAssertTrue(completion)
        XCTAssertEqual(state.completedFiles, 1)
        XCTAssertEqual(state.failedFiles, 0)
    }

    func testProgressIsMonotonicAndCompletionRequiresExpectedSize() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let value = try await store.beginHydrationAttempt(for: file)
        let attempt = try XCTUnwrap(value)
        _ = try await store.markHydrationProgress(attempt: attempt, bytes: 9)
        _ = try await store.markHydrationProgress(attempt: attempt, bytes: 3)
        let state = try await store.hydrationProgress()
        XCTAssertEqual(state.transferredBytes, 9)
        let shortComplete = try await store.markHydrationCompleted(attempt: attempt, bytes: 3)
        XCTAssertFalse(shortComplete)
        _ = try await store.markHydrationProgress(attempt: attempt, bytes: 999)
        let bounded = try await store.hydrationProgress()
        XCTAssertEqual(bounded.transferredBytes, 12)
    }

    func testVerifiedPresenceRequiresCurrentAttemptAndPolicyWithoutPartialWrite() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reservations = try await store.reserveMissingPinnedFiles(limit: 1)
        let reserved = try XCTUnwrap(reservations.first?.attempt)
        let providerValue = try await store.beginHydrationAttempt(for: file)
        let provider = try XCTUnwrap(providerValue)
        XCTAssertEqual(provider.token, reserved.token)
        _ = try await store.markHydrationCompleted(attempt: provider, bytes: 12)
        let revision = try await store.localObservationRevision()
        // A second concurrent fetch supersedes even an already-completed row.
        let newerValue = try await store.beginHydrationAttempt(for: file)
        let newer = try XCTUnwrap(newerValue)
        let stalePresence = try await store.recordVerifiedHydration(attempt: reserved, bytes: 12)
        let afterStale = try await store.localObservationRevision()
        let staleLocal = try await store.currentLocalMaterializedSummary()
        XCTAssertFalse(stalePresence)
        XCTAssertEqual(afterStale, revision)
        XCTAssertEqual(staleLocal.fileCount, 0)
        let verified = try await store.recordVerifiedHydration(attempt: newer, bytes: 12)
        let complete = try await store.hydrationProgress()
        let local = try await store.currentLocalMaterializedSummary()
        XCTAssertTrue(verified)
        XCTAssertEqual(complete.completedFiles, 1)
        XCTAssertEqual(local.fileCount, 1)
        try await store.setUserAvailabilityPolicy(itemIDs: [file.id], policy: .cloudOnly)
        let releaseRevision = try await store.localObservationRevision()
        let afterRelease = try await store.recordVerifiedHydration(attempt: newer, bytes: 12)
        let unchangedRevision = try await store.localObservationRevision()
        XCTAssertFalse(afterRelease)
        XCTAssertEqual(unchangedRevision, releaseRevision)
    }

    func testVerifiedHydrationCanConfirmSameAttemptProviderCompletion() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let value = try await store.beginHydrationAttempt(for: file)
        let attempt = try XCTUnwrap(value)
        _ = try await store.markHydrationCompleted(attempt: attempt, bytes: 12)
        let verified = try await store.recordVerifiedHydration(attempt: attempt, bytes: 12)
        let local = try await store.currentLocalMaterializedSummary()
        XCTAssertTrue(verified)
        XCTAssertEqual(local.fileCount, 1)
    }

    func testAdditiveMigrationPreservesLegacyQueueState() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("legacy.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let sql = """
            CREATE TABLE hydration_queue(remote_id TEXT PRIMARY KEY NOT NULL, relative_path TEXT NOT NULL,
                expected_size INTEGER NOT NULL, expected_etag TEXT, status TEXT NOT NULL,
                attempt_count INTEGER NOT NULL DEFAULT 0, last_attempt_at REAL, completed_at REAL,
                downloaded_bytes INTEGER NOT NULL DEFAULT 0, last_error TEXT);
            INSERT INTO hydration_queue VALUES('legacy','legacy',12,'v1','failed',2,100,NULL,7,'keep this error');
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let store = try MetadataStore(databaseURL: url)
        let state = try await store.hydrationProgress()
        XCTAssertEqual(state.failedFiles, 1)
        XCTAssertEqual(state.totalBytes, 12)
        try await store.markHydrationCompleted(remoteID: "legacy", bytes: 12)
        try await store.markHydrationFailed(remoteID: "legacy", error: "late legacy failure")
        try await store.markHydrationProgress(remoteID: "legacy", bytes: 3)
        let completed = try await store.hydrationProgress()
        XCTAssertEqual(completed.completedFiles, 1)
        XCTAssertEqual(completed.completedBytes, 12)
    }
}
