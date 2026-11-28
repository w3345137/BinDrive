import Foundation
import SQLite3
import XCTest
@testable import BinDriveCore

final class ReleaseConfirmationTests: XCTestCase {
    private func fixture() async throws -> (URL, MetadataStore) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        func item(_ id: String, parent: String?, folder: Bool) -> RemoteDriveItem {
            RemoteDriveItem(id: id, parentID: parent, name: id, relativePath: id == "root" ? "" : id == "scope" ? "scope" : "scope/" + id,
                isFolder: folder, isRoot: id == "root", isDeleted: false, size: folder ? 0 : 4,
                modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        }
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([item("root", parent: nil, folder: true), item("scope", parent: "root", folder: true),
            item("a", parent: "scope", folder: false), item("b", parent: "scope", folder: false)])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        _ = try await store.recordVerifiedLocalFiles(["a", "b"])
        return (dir, store)
    }
    private func wait(_ store: MetadataStore, action: String = "a", item: String = "a", token: Double) async throws {
        try await store.waitForSystemReleaseConfirmation(ReleaseIssue(actionID: action, itemID: item, token: token,
            relativePath: "scope/" + item, reason: .uploadConfirmation))
    }

    func testLegacyQueueKeepsWaitingFileAndDropsCloudOnlyRowsWithOriginalToken() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["scope"], policy: .cloudOnly)
        let batch = try await store.releaseSpaceBatch(itemID: "scope")!
        try await wait(store, action: "scope", token: batch.token)
        var db: OpaquePointer?
        guard sqlite3_open(dir.appendingPathComponent("db.sqlite").path, &db) == SQLITE_OK else { return XCTFail("open fixture") }
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            DELETE FROM metadata WHERE key='release-resident-snapshot:scope';
            DELETE FROM local_materialized_items WHERE remote_id IN ('a','b');
            INSERT INTO release_work_items SELECT 'scope',token,'placeholder',0,0,0,NULL
            FROM release_work_actions WHERE action_id='scope';
            """, nil, nil, nil), SQLITE_OK)
        let resumed = try await store.releaseSpaceBatch(itemID: "scope")!
        XCTAssertEqual(resumed.token, batch.token)
        XCTAssertTrue(resumed.ids.isEmpty)
        let progress = try await store.releaseProgress(actionID: "scope")!
        XCTAssertEqual(progress.total, 1)
        XCTAssertEqual(progress.waiting, 1)
    }

    func testSupersededParentWaitIsRetiredEvenWhileNativeItemIsPendingAndSnapshotIsCapped() async throws {
        let (dir, store) = try await fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["scope"], policy: .cloudOnly, updatedAt: Date(timeIntervalSince1970: 100))
        let token = try await store.releaseSpaceBatch(itemID: "scope")!.token
        try await wait(store, action: "scope", token: token)
        try await store.setUserAvailabilityPolicy(itemIDs: ["a"], policy: .cloudOnly, updatedAt: Date(timeIntervalSince1970: 200))
        _ = try await store.resumeSystemConfirmedReleases(pendingIDs: ["a"], snapshotIsComplete: false)
        let issues = try await store.releaseIssues(actionID: "scope"); XCTAssertTrue(issues.isEmpty)
        let progress = try await store.releaseProgress(actionID: "scope")!
        XCTAssertEqual(progress.waiting, 0)
        let child = try await store.releaseSpaceBatch(itemID: "a")!
        XCTAssertEqual(child.ids, ["a"])
    }

    func testProtectionSurvivesRestartAndDoesNotBecomeUploadSuccessOrRetryLoop() async throws {
        let (dir, store) = try await fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["a"], policy: .cloudOnly)
        let token = try await store.releaseSpaceBatch(itemID: "a")!.token
        let protection = ReleaseIssue(actionID: "a", itemID: "a", token: token, relativePath: "scope/a",
            reason: .hardLinksObserved, detail: "2 hard links").withSystemStatus("NSFileProviderErrorDomain (-2009)")
        try await store.holdReleaseForProtection(protection)
        try await store.holdReleaseForProtection(protection)
        let reader = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        var progress = try await reader.releaseProgress(actionID: "a")!
        XCTAssertEqual(progress.failed, 1); XCTAssertEqual(progress.waiting, 0)
        XCTAssertFalse(progress.hasRunnable)
        _ = try await reader.resumeSystemConfirmedReleases(pendingIDs: [], snapshotIsComplete: true)
        let issues = try await reader.releaseIssues()
        XCTAssertEqual(issues.first?.reason, .hardLinksObserved)
        XCTAssertTrue(issues.first!.helpText.contains("-2009"))
        XCTAssertEqual(protection.withSystemStatus("new").detail.components(separatedBy: "系统同步状态：").count, 2)
        try await reader.finishReleaseSpaceAction(itemID: "a", token: token, failureCount: 1)
        try await reader.resumeProtectedRelease(protection)
        progress = try await reader.releaseProgress(actionID: "a")!
        XCTAssertEqual(progress.failed, 0); XCTAssertEqual(progress.runnable, 1)
        let unfinished = try await reader.releaseSpaceIsComplete(itemID: "a", token: token)
        XCTAssertFalse(unfinished)
    }

    func testSystemConfirmationSurvivesRestartAndResumesOnlyOnCompleteAbsence() async throws {
        let (dir, store) = try await fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["a"], policy: .cloudOnly)
        let batch = try await store.releaseSpaceBatch(itemID: "a")!
        try await wait(store, token: batch.token)
        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        let waiting = try await reopened.releaseProgress(actionID: "a")!
        XCTAssertEqual(waiting.awaitingSystem, 1); XCTAssertEqual(waiting.failed, 0)
        XCTAssertTrue(waiting.statusText.contains("等待系统确认"))
        var resumed = try await reopened.resumeSystemConfirmedReleases(pendingIDs: [], snapshotIsComplete: false)
        XCTAssertEqual(resumed, 0)
        resumed = try await reopened.resumeSystemConfirmedReleases(pendingIDs: ["a"], snapshotIsComplete: true)
        XCTAssertEqual(resumed, 0)
        resumed = try await reopened.resumeSystemConfirmedReleases(pendingIDs: [], snapshotIsComplete: true)
        XCTAssertEqual(resumed, 1)
        let next = try await reopened.releaseSpaceBatch(itemID: "a")!
        XCTAssertEqual(next.ids, ["a"]); XCTAssertEqual(next.token, batch.token)
        resumed = try await reopened.resumeSystemConfirmedReleases(pendingIDs: [], snapshotIsComplete: true)
        XCTAssertEqual(resumed, 0) // Same confirmation never starts a second attempt.
        let unfinished = try await reopened.releaseSpaceIsComplete(itemID: "a", token: batch.token)
        XCTAssertFalse(unfinished) // Confirmation is not physical eviction.
        try await reopened.markReleased(actionID: "a", itemID: "a", token: batch.token)
        try await reopened.finishReleaseSpaceAction(itemID: "a", token: batch.token, failureCount: 0)
        let issues = try await reopened.releaseIssues(); XCTAssertTrue(issues.isEmpty)
    }

    func testLegacyPartialFailureRevivesOneFileWithoutReseedingWholeScope() async throws {
        let (dir, store) = try await fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["scope"], policy: .cloudOnly)
        let batch = try await store.releaseSpaceBatch(itemID: "scope")!
        for id in ["a", "b"] {
            for _ in 0..<8 { try await store.recordReleaseFailure(actionID: "scope", itemID: id, token: batch.token, error: "legacy") }
        }
        try await store.finishReleaseSpaceAction(itemID: "scope", token: batch.token, failureCount: 2)
        let legacy = try await store.legacyReleaseIssues(); XCTAssertEqual(legacy.count, 2)
        try await wait(store, action: "scope", item: "a", token: batch.token)
        var progress = try await store.releaseProgress(actionID: "scope")!
        XCTAssertEqual(progress.completed, 0); XCTAssertEqual(progress.waiting, 1); XCTAssertEqual(progress.failed, 1)
        _ = try await store.resumeSystemConfirmedReleases(pendingIDs: [], snapshotIsComplete: true)
        let next = try await store.releaseSpaceBatch(itemID: "scope")!
        XCTAssertEqual(next.ids, ["a"])
        try await store.markReleased(actionID: "scope", itemID: "a", token: batch.token)
        progress = try await store.releaseProgress(actionID: "scope")!
        XCTAssertEqual(progress.completed, 1); XCTAssertEqual(progress.failed, 1); XCTAssertEqual(progress.total, 2)
        try await store.finishReleaseSpaceAction(itemID: "scope", token: batch.token, failureCount: 1)
        let record = try await store.recentNamespaceActivities(limit: 5).first!
        XCTAssertEqual(record.status, .failed); XCTAssertEqual(record.releaseProgress?.failed, 1)
    }

    func testNewPinWinsOverOldSystemConfirmation() async throws {
        let (dir, store) = try await fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["a"], policy: .cloudOnly)
        let token = try await store.releaseSpaceBatch(itemID: "a")!.token
        try await wait(store, token: token)
        try await store.setUserAvailabilityPolicy(itemIDs: ["a"], policy: .keepDownloaded)
        let n = try await store.resumeSystemConfirmedReleases(pendingIDs: [], snapshotIsComplete: true)
        XCTAssertEqual(n, 0)
        let pending = try await store.availabilityActionToken(itemID: "a", kind: "release")
        XCTAssertNil(pending)
    }

    func testNewerChildIntentPreventsOldParentResumeEvenWhenCloudOnlyAgain() async throws {
        let (dir, store) = try await fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["scope"], policy: .cloudOnly, updatedAt: Date(timeIntervalSince1970: 100))
        let token = try await store.releaseSpaceBatch(itemID: "scope")!.token
        try await wait(store, action: "scope", token: token)
        try await store.setUserAvailabilityPolicy(itemIDs: ["a"], policy: .cloudOnly, updatedAt: Date(timeIntervalSince1970: 200))
        let n = try await store.resumeSystemConfirmedReleases(pendingIDs: [], snapshotIsComplete: true)
        XCTAssertEqual(n, 0)
        let next = try await store.releaseSpaceBatch(itemID: "scope")!
        XCTAssertFalse(next.ids.contains("a"))
    }

    func testWaitingDoesNotConsumeFailureAttemptsAndUIReadPreservesStructuredError() async throws {
        let (dir, store) = try await fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["a"], policy: .cloudOnly)
        let token = try await store.releaseSpaceBatch(itemID: "a")!.token
        for _ in 0..<12 { try await wait(store, token: token) }
        let progress = try await store.releaseProgress(actionID: "a")!
        XCTAssertEqual(progress.waiting, 1); XCTAssertEqual(progress.failed, 0)
        let terminal = try await store.releaseSpaceIsComplete(itemID: "a", token: token); XCTAssertFalse(terminal)
        _ = try await store.resumeSystemConfirmedReleases(pendingIDs: [], snapshotIsComplete: true)
        try await store.recordReleaseFailure(actionID: "a", itemID: "a", token: token, error: "refused")
        try await store.recordReleaseIssue(ReleaseIssue(actionID: "a", itemID: "a", token: token,
            relativePath: "scope/a", reason: .systemNotEvictable, errorDomain: "NSFileProviderErrorDomain", errorCode: -2008))
        let reader = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"), readOnly: true)
        let record = try await reader.recentNamespaceActivities(limit: 5).first!
        XCTAssertEqual(record.releaseIssues.first?.errorCode, -2008)
        XCTAssertEqual(record.releaseIssues.first?.reason, .systemNotEvictable)
        let p = try await reader.releaseProgress(actionID: "a")!
        XCTAssertEqual(p.waiting, 1); XCTAssertEqual(p.failed, 0) // First real refusal, not attempt 13.
    }
    func testDeletedWaitingChildIsSkippedWithoutBlockingOtherFiles() async throws {
        let (dir, store) = try await fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["scope"], policy: .cloudOnly)
        let token = try await store.releaseSpaceBatch(itemID: "scope")!.token
        try await wait(store, action: "scope", token: token)
        let removed = try await store.item(id: "a")!
        try await store.applyRemoteDeletion(of: removed)
        let resumed = try await store.resumeSystemConfirmedReleases(pendingIDs: [], snapshotIsComplete: true)
        XCTAssertEqual(resumed, 0)
        let progress = try await store.releaseProgress(actionID: "scope")!
        XCTAssertEqual(progress.waiting, 0); XCTAssertEqual(progress.completed, 1)
        let batch = try await store.releaseSpaceBatch(itemID: "scope")!
        XCTAssertEqual(batch.ids, ["b"])
    }

}
