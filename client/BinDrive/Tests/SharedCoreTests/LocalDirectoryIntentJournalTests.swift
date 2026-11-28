import Foundation
import XCTest
import SQLite3
@testable import BinDriveCore

final class LocalDirectoryIntentJournalTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func intent(_ path: String) -> LocalDirectoryIntent {
        .init(scopeID: "fixture", rootKey: "root", relativePath: path, localIdentity: "inode-" + path)
    }

    func testDirectoryLeasePersistsAndOnlyOneOwnerCanPublish() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("uploads.sqlite")
        let first = try LocalUploadIntentJournal(databaseURL: url, scopeID: "fixture")
        let second = try LocalUploadIntentJournal(databaseURL: url, scopeID: "fixture")
        let item = intent("fresh")
        try await first.enqueueDirectory(item, eventID: 100)
        try await second.enqueueDirectory(item, realtime: true, eventID: 201)
        let claimed = try await second.claimDirectory(rootKey: "root", realtimeOnly: true, afterEventID: 200)
        let lease = try XCTUnwrap(claimed)
        XCTAssertEqual(lease.intent.id, item.id)
        let duplicate = try await first.claimDirectory(rootKey: "root")
        XCTAssertNil(duplicate)
        try await second.finishDirectory(lease, publishParent: true)
        try await first.enqueueDirectory(item, realtime: true, eventID: 202)
        let replay = try await first.claimDirectory(rootKey: "root")
        XCTAssertNil(replay, "Re-observation must not issue another NAS creation")
        let revision = try await first.parentAvailabilityRevision(relativePath: "fresh")
        XCTAssertEqual(revision, 1)
        do { try await first.finishDirectory(lease, publishParent: true); XCTFail("Stale receipt") }
        catch { XCTAssertEqual(error as? LocalUploadJournalError, .staleLease) }
        let after = try await second.parentAvailabilityRevision(relativePath: "fresh")
        XCTAssertEqual(after, 1, "A stale callback cannot publish another availability revision")
    }

    func testChildDirectoryWaitsForParentAvailability() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("uploads.sqlite")
        let journal = try LocalUploadIntentJournal(databaseURL: url, scopeID: "fixture")
        let child = intent("a/b")
        try await journal.enqueueDirectory(child, eventID: 1)
        let early = try await journal.claimDirectory(rootKey: "root")
        XCTAssertNil(early, "子目录不能在父目录确认前被领取")
        let waitingDeadline = try await journal.nextDirectoryDate(rootKey: "root")
        XCTAssertNil(waitingDeadline, "Unmet parent dependencies must not schedule a past-due wake every 20 ms")

        let parent = intent("a")
        try await journal.enqueueDirectory(parent, eventID: 2)
        let parentClaim = try await journal.claimDirectory(rootKey: "root")
        let parentLease = try XCTUnwrap(parentClaim)
        XCTAssertEqual(parentLease.intent.id, parent.id)
        try await journal.finishDirectory(parentLease, publishParent: true)

        let childDeadline = try await journal.nextDirectoryDate(rootKey: "root")
        XCTAssertNotNil(childDeadline, "Parent publication must make the same child eligible for both wakeup and admission")

        let childClaim = try await journal.claimDirectory(rootKey: "root")
        let childLease = try XCTUnwrap(childClaim)
        XCTAssertEqual(childLease.intent.id, child.id)
    }

    func testExistingCatalogParentCanRepairDependencyWithoutRecreatingOrDroppingChild() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = try LocalUploadIntentJournal(databaseURL: root.appendingPathComponent("uploads.sqlite"), scopeID: "fixture")
        try await journal.enqueueDirectory(intent("existing/child"))
        try await journal.enqueueDirectory(intent("unknown/child"))
        let first = try await journal.unresolvedDirectoryParents(rootKey: "root", limit: 1)
        XCTAssertEqual(first, ["existing"])
        let second = try await journal.unresolvedDirectoryParents(rootKey: "root", after: "existing", limit: 1)
        XCTAssertEqual(second, ["unknown"])
        try await journal.parentDirectoryAvailable(rootKey: "root", relativePath: "existing")
        let admitted = try await journal.claimDirectory(rootKey: "root")
        XCTAssertEqual(admitted?.intent.relativePath, "existing/child")
        let stillWaiting = try await journal.unresolvedDirectoryParents(rootKey: "root")
        XCTAssertEqual(stillWaiting, ["unknown"], "Unknown parents stay unproven; no blanket adoption")
        let blockedWake = try await journal.nextDirectoryDate(rootKey: "root")
        XCTAssertNil(blockedWake, "Neither a leased child nor an unmet dependency is runnable")
    }

    func testParentCommitAndWaitRegistrationCannotLoseDirectoryOrFileWakeup() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = try LocalUploadIntentJournal(databaseURL: root.appendingPathComponent("uploads.sqlite"), scopeID: "fixture")
        let now = Date()
        let parent = intent("parent"), child = intent("parent/child")
        try await journal.enqueueDirectory(parent, now: now)
        let parentClaim = try await journal.claimDirectory(rootKey: "root", now: now)
        let parentLease = try XCTUnwrap(parentClaim)
        try await journal.enqueueDirectory(child, now: now)
        let gated = try await journal.claimDirectory(rootKey: "root", now: now)
        XCTAssertNil(gated, "子目录必须在父目录确认后才进入就绪集")

        try await journal.finishDirectory(parentLease, publishParent: true, now: now)
        let childClaim = try await journal.claimDirectory(rootKey: "root", now: now)
        let childLease = try XCTUnwrap(childClaim)
        XCTAssertEqual(childLease.intent.id, child.id)

        let file = LocalUploadIntent(scopeID: "fixture", relativePath: "parent/child/file.txt",
            sourceGeneration: "captured", byteCount: 4, snapshotName: "owned.body", expectedMD5: String(repeating: "a", count: 32))
        try await journal.enqueue(file, now: now)
        let fileClaimed = try await journal.claimNext(now: now)
        let fileLease = try XCTUnwrap(fileClaimed)
        try await journal.deferUpload(fileLease, detail: "parent pending", retryAt: now.addingTimeInterval(60),
            now: now, dependencyPath: "parent/child", dependencyRevision: 0)
        let waiting = try await journal.claimNext(now: now.addingTimeInterval(120))
        XCTAssertNil(waiting, "父目录未发布前不能进行本地验证或 NAS 请求")
        let waitingDate = try await journal.nextUploadAttemptDate()
        XCTAssertNil(waitingDate, "未满足的父目录依赖不能产生周期唤醒")
        try await journal.finishDirectory(childLease, publishParent: true, now: now)
        let ready = try await journal.claimNext(now: now)
        XCTAssertEqual(ready?.intent.id, file.id, "目录完成与可用性发布必须同一事务唤醒等待的文件")
    }

    func testReservedDirectoryWorkerIgnoresPreviousSessionJobsWithoutDroppingThem() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = try LocalUploadIntentJournal(databaseURL: root.appendingPathComponent("uploads.sqlite"), scopeID: "fixture")
        let now = Date()
        let old = intent("old"), fresh = intent("fresh")
        try await journal.enqueueDirectory(old, realtime: true, eventID: 100, now: now)
        try await journal.enqueueDirectory(fresh, realtime: true, eventID: 201, now: now)
        let live = try await journal.claimDirectory(rootKey: "root", realtimeOnly: true, afterEventID: 200, now: now)
        XCTAssertEqual(live?.intent.id, fresh.id)
        let due = try await journal.nextDirectoryDate(rootKey: "root", realtimeOnly: true, afterEventID: 200)
        XCTAssertNil(due)
        let recovery = try await journal.claimDirectory(rootKey: "root", now: now)
        XCTAssertEqual(recovery?.intent.id, old.id)
    }

    func testDeadDirectoryOwnerIsRecoveredAndLateCompletionIsFenced() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("uploads.sqlite")
        let old = try LocalUploadIntentJournal(databaseURL: url, scopeID: "fixture", ownerPID: 99_999_999)
        let current = try LocalUploadIntentJournal(databaseURL: url, scopeID: "fixture")
        try await old.enqueueDirectory(intent("pending"))
        let oldClaimed = try await old.claimDirectory(rootKey: "root")
        let abandoned = try XCTUnwrap(oldClaimed)
        let claimed = try await current.claimDirectory(rootKey: "root", processIsAlive: { _ in false })
        let replacement = try XCTUnwrap(claimed)
        XCTAssertNotEqual(replacement.token, abandoned.token)
        do { try await old.finishDirectory(abandoned, publishParent: true); XCTFail("Old owner cannot confirm") }
        catch { XCTAssertEqual(error as? LocalUploadJournalError, .staleLease) }
        try await current.finishDirectory(replacement, publishParent: true)
        let state = try await current.directoryState(of: replacement.intent.id)
        XCTAssertEqual(state, "completed")
    }

    func testDirectoryConflictsAreRecoverableAfterUpgrade() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("uploads.sqlite")
        let journal = try LocalUploadIntentJournal(databaseURL: url, scopeID: "fixture")
        let skipped = intent("renamed"), blocked = intent("reconciled")
        try await journal.enqueueDirectory(skipped)
        try await journal.enqueueDirectory(blocked)
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        defer { sqlite3_close(raw) }
        for (item, state, detail) in [
            (skipped, "skipped", "重复目录身份冲突，永久跳过"),
            (blocked, "blocked", "无法核实同名 NAS 目录属于这次本地创建，已保留双方内容")
        ] {
            var statement: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(raw, "UPDATE local_directory_jobs SET state=?,error_detail=? WHERE id=?", -1, &statement, nil), SQLITE_OK)
            state.withCString { sqlite3_bind_text(statement, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            detail.withCString { sqlite3_bind_text(statement, 2, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            item.id.withCString { sqlite3_bind_text(statement, 3, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
            sqlite3_finalize(statement)
        }
        let beforeRecovery = try await journal.claimDirectory(rootKey: "root")
        XCTAssertNil(beforeRecovery)
        let recovered = try await journal.requeueSkippedDirectoryConflicts(rootKey: "root")
        XCTAssertEqual(recovered, 2)
        let first = try await journal.claimDirectory(rootKey: "root")
        XCTAssertEqual(first?.intent.id, skipped.id)
        try await journal.finishDirectory(try XCTUnwrap(first), publishParent: true)
        let second = try await journal.claimDirectory(rootKey: "root")
        XCTAssertEqual(second?.intent.id, blocked.id)
    }

    func testEventHistoryResetRetainsDirectoryWorkAsRecovery() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = try LocalUploadIntentJournal(databaseURL: root.appendingPathComponent("uploads.sqlite"), scopeID: "fixture")
        let item = intent("before-history-reset")
        try await journal.enqueueDirectory(item, realtime: true, eventID: 200)
        try await journal.resetFileEventHistory(rootKey: "root")
        let realtime = try await journal.claimDirectory(rootKey: "root", realtimeOnly: true, afterEventID: 0)
        XCTAssertNil(realtime, "Old high event IDs must not enter a new live session")
        let recovery = try await journal.claimDirectory(rootKey: "root")
        XCTAssertEqual(recovery?.intent.id, item.id, "A history reset changes admission, never ownership")
    }
}
