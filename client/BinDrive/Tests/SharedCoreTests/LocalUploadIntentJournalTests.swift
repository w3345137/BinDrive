import XCTest
import Foundation
import SQLite3
import CryptoKit
@testable import BinDriveCore

final class LocalUploadIntentJournalTests: XCTestCase {
    func testLegacyParentEvidenceIsUniqueReadOnlyAndLeaseBound() async throws {
        let dir=try fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let journal=try LocalUploadIntentJournal(databaseURL:dir.appendingPathComponent("uploads.sqlite"),scopeID:"test-nas")
        let planned=try await journal.planDirectoryCreation(rootKey:"root",relativePath:"folder",localIdentity:"local-id");XCTAssertTrue(planned)
        let remote=RemoteDriveItem(id:"remote-folder",parentID:"nas-root",name:"folder",relativePath:"folder",isFolder:true,isRoot:false,isDeleted:false,size:0,modifiedAt:nil,eTag:"v1",cTag:"v1",quickXorHash:nil)
        try await journal.confirmDirectoryCreation(rootKey:"root",relativePath:"folder",localIdentity:"local-id",remote:remote)
        let directory=LocalDirectoryIntent(scopeID:"test-nas",rootKey:"root",relativePath:"folder 2",localIdentity:"local-id")
        try await journal.enqueueDirectory(directory)
        let dirClaim=try await journal.claimDirectory(rootKey:"root");let dirLease=try XCTUnwrap(dirClaim)
        try await journal.finishDirectory(dirLease,detail:"hold",blocked:true)
        let file=intent("folder 2/file.txt");_ = try await journal.enqueue(file)
        let fileClaim=try await journal.claimNext();let lease=try XCTUnwrap(fileClaim)
        let candidate=try await journal.legacyParentObservationCandidate(lease,rootIdentity:"root")
        XCTAssertEqual(candidate?.currentPath,"folder 2");XCTAssertEqual(candidate?.historicalRemote.id,"remote-folder")
        let missing=try await journal.legacyParentObservationCandidate(lease,rootIdentity:"other-root");XCTAssertNil(missing)
        let state=try await journal.state(of:file.id);XCTAssertEqual(state,"leased")
        try await journal.deferUpload(lease,detail:"retry",retryAt:Date())
        do {_ = try await journal.legacyParentObservationCandidate(lease,rootIdentity:"root");XCTFail("stale lease accepted")}
        catch LocalUploadJournalError.staleLease { }
    }
    func testServiceCutoverFencesLegacyClaimsAndWaitsForLeases() async throws {
        let dir=try fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let url=dir.appendingPathComponent("uploads.sqlite")
        let old=try LocalUploadIntentJournal(databaseURL:url,scopeID:"test-nas")
        XCTAssertEqual(try LocalUploadIntentJournal.engineForNativeMutation(databaseURL:url),.legacy)
        let next=try LocalUploadIntentJournal(databaseURL:url,scopeID:"test-nas")
        let item=intent("file.txt");_=try await old.enqueue(item)
        let selected=try await old.claimNext();let lease=try XCTUnwrap(selected)
        do {try await next.activateNASServiceAfterExternalQuiescence();XCTFail("active lease accepted")}
        catch LocalUploadJournalError.engineBusy { }
        try await old.deferUpload(lease,detail:"safe stop",retryAt:Date())
        try await next.activateNASServiceAfterExternalQuiescence()
        XCTAssertEqual(try LocalUploadIntentJournal.engineForNativeMutation(databaseURL:url),.nasService)
        do {_ = try await old.claimNext();XCTFail("legacy claim accepted after cutover")}
        catch LocalUploadJournalError.engineMismatch { }
        do {_ = try await old.claimDirectory(rootKey:"root");XCTFail("legacy directory claim accepted after cutover")}
        catch LocalUploadJournalError.engineMismatch { }
        let reopened=try LocalUploadIntentJournal(databaseURL:url,scopeID:"test-nas")
        let service=try await reopened.claimNext(engine:.nasService);XCTAssertEqual(service?.intent.id,item.id)
        var raw:OpaquePointer?;XCTAssertEqual(sqlite3_open_v2(url.path,&raw,SQLITE_OPEN_READONLY,nil),SQLITE_OK)
        defer{sqlite3_close(raw)};var query:OpaquePointer?;XCTAssertEqual(sqlite3_prepare_v2(raw,"PRAGMA user_version",-1,&query,nil),SQLITE_OK)
        defer{sqlite3_finalize(query)};XCTAssertEqual(sqlite3_step(query),SQLITE_ROW);XCTAssertEqual(sqlite3_column_int(query,0),9)
    }
    func testNativeEngineGuardRejectsSymlinkAndUnknownSchemaWithoutCreatingJournal() throws {
        let dir=try fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let missing=dir.appendingPathComponent("missing.sqlite")
        XCTAssertEqual(try LocalUploadIntentJournal.engineForNativeMutation(databaseURL:missing),.legacy)
        XCTAssertFalse(FileManager.default.fileExists(atPath:missing.path))
        let database=dir.appendingPathComponent("unknown.sqlite");var raw:OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path,&raw),SQLITE_OK);XCTAssertEqual(sqlite3_exec(raw,"PRAGMA user_version=99",nil,nil,nil),SQLITE_OK);sqlite3_close(raw)
        XCTAssertThrowsError(try LocalUploadIntentJournal.engineForNativeMutation(databaseURL:database))
        let link=dir.appendingPathComponent("alias.sqlite");try FileManager.default.createSymbolicLink(at:link,withDestinationURL:database)
        XCTAssertThrowsError(try LocalUploadIntentJournal.engineForNativeMutation(databaseURL:link))
    }
    func testNASServiceBindingPersistsAndCannotChangeOnRetry() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let journal = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let item = intent("folder/file.txt")
        _ = try await journal.enqueue(item)
        let claimed = try await journal.claimNext()
        let lease = try XCTUnwrap(claimed)
        let generation = SHA256.hash(data: Data(item.sourceGeneration.utf8)).map { String(format:"%02x",$0) }.joined()
        let binding = NASServiceUploadBinding(scope:"test-nas",client:"mac",operation:"local-engine:"+item.id,
            parent:"parent-1",name:"file.txt",sourceIdentity:"source-1",generation:generation,contentSHA256:String(repeating:"a",count:64))
        let first = try await journal.bindNASServiceUpload(lease,binding:binding); XCTAssertEqual(first,binding)
        let reopened = try LocalUploadIntentJournal(databaseURL:url,scopeID:"test-nas")
        let replay = try await reopened.bindNASServiceUpload(lease,binding:binding); XCTAssertEqual(replay,binding)
        do { try await journal.recordNASServiceObservation(lease,binding:binding,operation:binding.operation,sha256:binding.contentSHA256,byteCount:item.byteCount+1); XCTFail("wrong receipt size accepted") }
        catch LocalUploadJournalError.unverifiedCommit { }
        try await journal.recordNASServiceObservation(lease,binding:binding,operation:binding.operation,sha256:binding.contentSHA256,byteCount:item.byteCount)
        try await reopened.recordNASServiceObservation(lease,binding:binding,operation:binding.operation,sha256:binding.contentSHA256,byteCount:item.byteCount)
        let changed = NASServiceUploadBinding(scope:"test-nas",client:"mac",operation:"local-engine:"+item.id,
            parent:"different-parent",name:"file.txt",sourceIdentity:"source-1",generation:generation,contentSHA256:String(repeating:"a",count:64))
        do { _ = try await reopened.bindNASServiceUpload(lease,binding:changed); XCTFail("changed parent accepted") }
        catch LocalUploadJournalError.inconsistentGeneration { }
        try await journal.deferUpload(lease,detail:"retry",retryAt:Date())
        do { try await reopened.recordNASServiceObservation(lease,binding:binding,operation:binding.operation,sha256:binding.contentSHA256,byteCount:item.byteCount); XCTFail("stale observation accepted") }
        catch LocalUploadJournalError.staleLease { }
        do { _ = try await reopened.bindNASServiceUpload(lease,binding:binding); XCTFail("stale lease accepted") }
        catch LocalUploadJournalError.staleLease { }
        let state = try await journal.state(of:item.id); XCTAssertEqual(state,"retry")
    }
    func testNASServiceBindingConcurrentWritersChooseOnlyOneRequest() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at:dir) }
        let url=dir.appendingPathComponent("uploads.sqlite")
        let a=try LocalUploadIntentJournal(databaseURL:url,scopeID:"test-nas")
        let b=try LocalUploadIntentJournal(databaseURL:url,scopeID:"test-nas")
        let item=intent("file.txt");_ = try await a.enqueue(item)
        let claimed=try await a.claimNext();let lease=try XCTUnwrap(claimed)
        let generation=SHA256.hash(data:Data(item.sourceGeneration.utf8)).map{String(format:"%02x",$0)}.joined()
        func candidate(_ parent:String)->NASServiceUploadBinding {
            NASServiceUploadBinding(scope:"test-nas",client:"mac",operation:"local-engine:"+item.id,parent:parent,
                                    name:"file.txt",sourceIdentity:"source",generation:generation,contentSHA256:String(repeating:"a",count:64))
        }
        async let x: NASServiceUploadBinding? = try? a.bindNASServiceUpload(lease,binding:candidate("parent-a"))
        async let y: NASServiceUploadBinding? = try? b.bindNASServiceUpload(lease,binding:candidate("parent-b"))
        let results=await [x,y]
        XCTAssertEqual(results.compactMap{$0}.count,1)
        let state=try await a.state(of:item.id);XCTAssertEqual(state,"leased")
    }
    func testMissingSourceCannotRetireUnconfirmedCapture() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "test-nas")
        let item = intent("missing.txt")
        try await journal.enqueue(item)
        let claimed = try await journal.claimNext()
        let lease = try XCTUnwrap(claimed)
        try await journal.deferUpload(lease, detail: "source missing", retryAt: nil, sourceUnavailable: true)
        do {
            try await journal.markCaptureRetired(item.id)
            XCTFail("Missing local path does not authorize retiring captured bytes")
        } catch LocalUploadJournalError.staleLease { }
        let remaining = try await journal.orphanedCaptures()
        XCTAssertEqual(remaining.map(\.intentID), [item.id])
    }
    func testDirectoryIdentityCannotBePlannedConcurrentlyAtDifferentPaths() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let a = try LocalUploadIntentJournal(databaseURL: url, scopeID: "same-scope")
        let b = try LocalUploadIntentJournal(databaseURL: url, scopeID: "same-scope")
        async let first = a.planDirectoryCreation(rootKey: "root", relativePath: "folder", localIdentity: "inode-1")
        async let second = b.planDirectoryCreation(rootKey: "root", relativePath: "folder 2", localIdentity: "inode-1")
        let winners = try await [first, second]
        XCTAssertEqual(winners.filter { $0 }.count, 1)
        let other = try await a.planDirectoryCreation(rootKey: "root", relativePath: "other", localIdentity: "inode-2")
        XCTAssertTrue(other)
        let isolated = try LocalUploadIntentJournal(databaseURL: url, scopeID: "different-scope")
        let separateScope = try await isolated.planDirectoryCreation(rootKey: "root", relativePath: "folder 2", localIdentity: "inode-1")
        XCTAssertTrue(separateScope)
    }

    func testConfirmedFileIdentityBlocksNumberedReplayAcrossChangedGeneration() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "test-nas")
        let old = intent("folder/page.json", generation: "dev=1;ino=2;birth=3.0;size=4;mtime=4;ctime=5")
        _ = try await journal.enqueue(old)
        let claimed = try await journal.claimNext()
        let lease = try XCTUnwrap(claimed)
        try await journal.confirmRemoteCommit(lease, remoteID: "remote", remoteVersion: "v1", confirmedMD5: old.expectedMD5)
        let root = "dev=1;ino=100;birth=1.0"
        let identity = "dev=1;ino=2;birth=3.0"
        let replay = try await journal.planFileIdentity(rootKey: root, relativePath: "folder/page 188.json", localIdentity: identity)
        let original = try await journal.planFileIdentity(rootKey: root, relativePath: "folder/page.json", localIdentity: identity)
        let distinct = try await journal.planFileIdentity(rootKey: root, relativePath: "folder/other.json", localIdentity: "dev=1;ino=7;birth=3.0")
        XCTAssertFalse(replay); XCTAssertTrue(original); XCTAssertTrue(distinct)
        let state = try await journal.state(of: old.id)
        XCTAssertEqual(state, "remoteCommitted")
    }

    func testFileIdentityReservationIsAtomicAcrossJournalConnections() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let a = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let b = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let root = "dev=1;ino=100;birth=1.0", identity = "dev=1;ino=2;birth=3.0"
        async let first = a.planFileIdentity(rootKey: root, relativePath: "one.txt", localIdentity: identity)
        async let second = b.planFileIdentity(rootKey: root, relativePath: "two.txt", localIdentity: identity)
        let winners = try await [first, second]
        XCTAssertEqual(winners.filter { $0 }.count, 1)
    }

    func testConfirmedFileMoveRebindsOnlyMatchingIdentityAndRearmsHeldIntent() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "test-nas")
        let root = "dev=1;ino=100;birth=1.0", identity = "dev=1;ino=2;birth=3.0"
        let planned = try await journal.planFileIdentity(rootKey: root, relativePath: "old.txt", localIdentity: identity)
        XCTAssertTrue(planned)
        let moved = intent("new.txt", generation: "dev=1;ino=2;birth=3.0;size=4;mtime=4;ctime=6")
        _ = try await journal.enqueue(moved)
        let claimed = try await journal.claimNext()
        let lease = try XCTUnwrap(claimed)
        try await journal.deferUpload(lease, detail: "同一本地文件身份已有其他路径记录；可能是移动、硬链接或重复项，已保留内容等待核对", retryAt: nil)
        let wrong = try await journal.rebindFileIdentityAfterConfirmedMove(rootKey: root, from: "old.txt", to: "new.txt", localIdentity: "dev=1;ino=9;birth=3.0")
        XCTAssertFalse(wrong)
        let before = try await journal.state(of: moved.id)
        XCTAssertEqual(before, "blocked")
        let rebound = try await journal.rebindFileIdentityAfterConfirmedMove(rootKey: root, from: "old.txt", to: "new.txt", localIdentity: identity)
        XCTAssertTrue(rebound)
        let after = try await journal.state(of: moved.id)
        let nowNew = try await journal.planFileIdentity(rootKey: root, relativePath: "new.txt", localIdentity: identity)
        let oldAgain = try await journal.planFileIdentity(rootKey: root, relativePath: "old.txt", localIdentity: identity)
        XCTAssertEqual(after, "retry"); XCTAssertTrue(nowNew); XCTAssertFalse(oldAgain)
    }

    func testConfirmedFileMoveDoesNotRebindOverAnotherIdentityClaim() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "test-nas")
        let root = "dev=1;ino=100;birth=1.0"
        _ = try await journal.planFileIdentity(rootKey: root, relativePath: "old.txt", localIdentity: "dev=1;ino=2;birth=3.0")
        _ = try await journal.planFileIdentity(rootKey: root, relativePath: "new.txt", localIdentity: "dev=1;ino=8;birth=3.0")
        let rebound = try await journal.rebindFileIdentityAfterConfirmedMove(rootKey: root, from: "old.txt", to: "new.txt", localIdentity: "dev=1;ino=2;birth=3.0")
        XCTAssertFalse(rebound)
        let oldStillOwned = try await journal.planFileIdentity(rootKey: root, relativePath: "old.txt", localIdentity: "dev=1;ino=2;birth=3.0")
        XCTAssertTrue(oldStillOwned)
    }

    func testRepeatedLocalValidationBacksOffWithoutLosingCapturedBody() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let journal = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let item = intent("unavailable.txt")
        var now = Date()
        try await journal.enqueue(item, now: now)
        for attempt in 1...8 {
            let claimed = try await journal.claimNext(now: now)
            let lease = try XCTUnwrap(claimed)
            XCTAssertEqual(lease.attemptCount, attempt)
            XCTAssertEqual(lease.intent.snapshotName, item.snapshotName)
            let delay = lease.localValidationRetryDelay
            XCTAssertEqual(delay, min(900, 15 * pow(2, Double(attempt - 1))))
            try await journal.deferUpload(lease, detail: "local unavailable", retryAt: now.addingTimeInterval(delay), now: now)
            let early = try await journal.claimNext(now: now.addingTimeInterval(delay - 1))
            XCTAssertNil(early)
            now.addTimeInterval(delay)
        }
        let reopened = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let recovered = try await reopened.claimNext(now: now)
        XCTAssertEqual(recovered?.attemptCount, 9)
        XCTAssertEqual(recovered?.localValidationRetryDelay, 900)
    }

    func testReservedUploadAdmissionExcludesRecoveryAndNeverStealsSamePathLease() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "test-nas")
        let now = Date()
        let oldEpoch = try await journal.beginPriorityEpoch()
        let old = intent("old.txt")
        try await journal.enqueue(old, now: now.addingTimeInterval(-100), isLive: true, priorityEpoch: oldEpoch)
        let current = try await journal.beginPriorityEpoch()
        let reservedEmpty = try await journal.claimNext(now: now, priorityEpoch: current, realtimeOnly: true)
        let reservedDeadline = try await journal.nextUploadAttemptDate(priorityEpoch: current, realtimeOnly: true)
        let noEpoch = try await journal.claimNext(now: now, realtimeOnly: true)
        XCTAssertNil(reservedEmpty, "Old realtime flags cannot consume a reserved current-session slot")
        XCTAssertNil(reservedDeadline, "Recovery work must not make an empty reserved worker spin")
        XCTAssertNil(noEpoch, "A reserved worker requires an explicit current epoch")
        let recovery = try await journal.claimNext(now: now, priorityEpoch: current)
        XCTAssertEqual(recovery?.intent.id, old.id)

        try await journal.enqueue(intent("old.txt", generation: "new-generation"), now: now, isLive: true, priorityEpoch: current)
        let fresh = intent("fresh.txt")
        try await journal.enqueue(fresh, now: now, isLive: true, priorityEpoch: current)
        let admitted = try await journal.claimNext(now: now, priorityEpoch: current, realtimeOnly: true)
        XCTAssertEqual(admitted?.intent.id, fresh.id, "An unrelated fresh object must progress beside a held recovery lease")
        let heldPath = try await journal.claimNext(now: now, priorityEpoch: current, realtimeOnly: true)
        let heldDeadline = try await journal.nextUploadAttemptDate(priorityEpoch: current, realtimeOnly: true)
        XCTAssertNil(heldPath, "Priority must never bypass a living writer on the same path")
        XCTAssertNil(heldDeadline)
    }

    func testCurrentPriorityEpochOutranksOldRealtimeMarkersAndStillGivesRecoveryATurn() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "test-nas")
        let now = Date()
        let oldEpoch = try await journal.beginPriorityEpoch()
        for index in 0..<40 {
            try await journal.enqueue(intent("old-live-\(index).txt"), now: now.addingTimeInterval(-100), isLive: true, priorityEpoch: oldEpoch)
        }
        let current = try await journal.beginPriorityEpoch()
        XCTAssertGreaterThan(current, oldEpoch)
        for index in 0..<40 {
            try await journal.enqueue(intent("current-\(index).txt"), now: now, isLive: true, priorityEpoch: current)
        }
        for turn in 1...34 {
            let claimed = try await journal.claimNext(now: now, priorityEpoch: current)
            let lease = try XCTUnwrap(claimed)
            if turn == 33 { XCTAssertTrue(lease.intent.relativePath.hasPrefix("old-live-")) }
            else { XCTAssertTrue(lease.intent.relativePath.hasPrefix("current-"), "Old live markers must not monopolize this run") }
            try await journal.confirmRemoteCommit(lease, remoteID: "fixture", remoteVersion: "v1", confirmedMD5: lease.intent.expectedMD5)
        }
    }

    func testLiveUploadPrioritySurvivesRestartAndDoesNotStarveBackfill() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let journal = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let now = Date()
        let historical = intent("old-backfill.txt")
        try await journal.enqueue(historical, now: now.addingTimeInterval(-100))
        for index in 0..<40 {
            try await journal.enqueue(intent("live-\(index).txt"), now: now.addingTimeInterval(-1), isLive: true)
        }
        let restarted = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        for turn in 1...33 {
            let claimed = try await restarted.claimNext(now: now)
            let lease = try XCTUnwrap(claimed)
            if turn == 33 { XCTAssertEqual(lease.intent.id, historical.id) }
            else { XCTAssertNotEqual(lease.intent.id, historical.id, "Old backfill cannot monopolize fresh uploads") }
            try await restarted.confirmRemoteCommit(lease, remoteID: "fixture", remoteVersion: "v1", confirmedMD5: lease.intent.expectedMD5)
        }
    }

    private func fixture() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func intent(_ path: String, generation: String = "inode:1;birth:1;size:4;mtime:1") -> LocalUploadIntent {
        LocalUploadIntent(scopeID: "test-nas", relativePath: path, sourceGeneration: generation, byteCount: 4,
            snapshotName: UUID().uuidString + ".body", expectedMD5: String(repeating: "a", count: 32))
    }

    func testDurableDeduplicationAndVerifiedCommitAreNotNativeAcknowledgement() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let first = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let second = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let item = intent("Folder/new.txt")
        try await first.enqueue(item)
        let observedAgain = intent("Folder/new.txt")
        let retained = try await second.enqueue(observedAgain)
        XCTAssertEqual(retained.snapshotName, item.snapshotName, "Repeated discovery must retain the first owned payload")
        let claimed = try await first.claimNext()
        let lease = try XCTUnwrap(claimed)
        try await first.bindTransfer("fixture-transfer", to: lease)
        let duplicate = try await second.claimNext()
        XCTAssertNil(duplicate)
        do {
            try await first.confirmRemoteCommit(lease, remoteID: "nas-file", remoteVersion: "v1", confirmedMD5: String(repeating: "b", count: 32))
            XCTFail("A wrong NAS hash is not a commit")
        } catch { XCTAssertEqual(error as? LocalUploadJournalError, .unverifiedCommit) }
        try await first.confirmRemoteCommit(lease, remoteID: "nas-file", remoteVersion: "v1", confirmedMD5: item.expectedMD5)
        do { try await second.bindTransfer("stale-transfer", to: lease); XCTFail("A retired lease cannot bind another transfer") }
        catch { XCTAssertEqual(error as? LocalUploadJournalError, .staleLease) }
        let state = try await second.state(of: item.id)
        XCTAssertEqual(state, "remoteCommitted", "This does not falsely assert that File Provider accepted the item")
        try await second.enqueue(item)
        let replay = try await second.claimNext()
        XCTAssertNil(replay, "Re-observation must not recreate a completed body transfer")
    }

    func testBackoffAndPermanentFailureDoNotBlockUnrelatedNewCreations() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "test-nas")
        let now = Date(timeIntervalSince1970: 1000)
        let old = intent("Old/stuck.txt"), other = intent("New/fresh.txt")
        try await store.enqueue(old, now: now)
        let claimed = try await store.claimNext(now: now)
        let lease = try XCTUnwrap(claimed)
        try await store.deferUpload(lease, detail: "NAS temporarily unavailable", retryAt: now.addingTimeInterval(60), now: now)
        try await store.enqueue(other, now: now.addingTimeInterval(1))
        let next = try await store.claimNext(now: now.addingTimeInterval(2))
        XCTAssertEqual(next?.intent.id, other.id)
        try await store.deferUpload(try XCTUnwrap(next), detail: "Real filename collision, do not overwrite", retryAt: nil)
        let retried = try await store.claimNext(now: now.addingTimeInterval(61))
        XCTAssertEqual(retried?.intent.id, old.id)
        let blocked = try await store.state(of: other.id)
        XCTAssertEqual(blocked, "blocked")
    }

    func testParentConfirmationBeforeWaitRegistrationCannotLoseWakeOrPromoteNetworkFailure() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "test-nas")
        let now = Date()
        let dependent = intent("parent/child.txt"), network = intent("other/file.txt")
        try await journal.enqueue(dependent, now: now.addingTimeInterval(-2))
        try await journal.enqueue(network, now: now.addingTimeInterval(-1))
        let before = try await journal.parentAvailabilityRevision(relativePath: "parent")
        let first = try await journal.claimNext(now: now)
        let second = try await journal.claimNext(now: now)
        try await journal.deferUpload(try XCTUnwrap(second), detail: "network unreachable", retryAt: now.addingTimeInterval(60), now: now)
        try await journal.parentDirectoryAvailable(rootKey: "root", relativePath: "parent", now: now)
        try await journal.deferUpload(try XCTUnwrap(first), detail: "parent not yet ready", retryAt: now.addingTimeInterval(60), now: now,
            dependencyPath: "parent", dependencyRevision: before)
        let resumed = try await journal.claimNext(now: now)
        XCTAssertEqual(resumed?.intent.id, dependent.id, "Parent completion raced ahead of wait registration")
        try await journal.confirmRemoteCommit(try XCTUnwrap(resumed), remoteID: "child", remoteVersion: "v1", confirmedMD5: dependent.expectedMD5)
        try await journal.parentDirectoryAvailable(rootKey: "root", relativePath: "parent", now: now)
        let noNetworkRetry = try await journal.claimNext(now: now)
        XCTAssertNil(noNetworkRetry, "An unrelated parent's commit is not a network recovery signal")
    }

    func testWakeDeferredUploadPreservesOtherRetriesAndOwnedCapture() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "test-nas")
        let now = Date(), old = intent("waiting.txt"), network = intent("network.txt")
        try await journal.enqueue(old, now: now.addingTimeInterval(-2))
        try await journal.enqueue(network, now: now.addingTimeInterval(-1))
        let firstClaim = try await journal.claimNext(now: now)
        let secondClaim = try await journal.claimNext(now: now)
        let first = try XCTUnwrap(firstClaim), second = try XCTUnwrap(secondClaim)
        try await journal.deferUpload(first, detail: "old generation", retryAt: now.addingTimeInterval(900), now: now)
        try await journal.deferUpload(second, detail: "network", retryAt: now.addingTimeInterval(900), now: now)
        let candidates = try await journal.deferredUploads(detail: "old generation")
        XCTAssertEqual(candidates, [old])
        try await journal.wakeDeferredUpload(old, detail: "old generation", now: now)
        let awakened = try await journal.claimNext(now: now)
        XCTAssertEqual(awakened?.intent, old)
        let unrelated = try await journal.claimNext(now: now)
        XCTAssertNil(unrelated)
        let networkState = try await journal.state(of: network.id)
        XCTAssertEqual(networkState, "retry")
    }

    func testDeadOwnerRecoveryFencesOldCompletionAndNeverStealsLiveWork() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let crashed = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas", ownerPID: 12345)
        let recovered = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas", ownerPID: 23456)
        let item = intent("safe.txt")
        try await crashed.enqueue(item)
        let originalClaim = try await crashed.claimNext()
        let old = try XCTUnwrap(originalClaim)
        let living = try await recovered.claimNext(now: Date().addingTimeInterval(24 * 3600), processIsAlive: { _ in true })
        XCTAssertNil(living, "A deadline alone cannot prove an in-flight NAS write stopped")
        let recoveredClaim = try await recovered.claimNext(processIsAlive: { _ in false })
        let current = try XCTUnwrap(recoveredClaim)
        XCTAssertNotEqual(old.token, current.token)
        do {
            try await crashed.confirmRemoteCommit(old, remoteID: "nas", remoteVersion: "v1", confirmedMD5: item.expectedMD5)
            XCTFail("A stale completion must not finish the new owner's attempt")
        } catch { XCTAssertEqual(error as? LocalUploadJournalError, .staleLease) }
        try await recovered.confirmRemoteCommit(current, remoteID: "nas", remoteVersion: "v1", confirmedMD5: item.expectedMD5)
    }

    func testSamePathGenerationsSerializeWhileSiblingCanProceed() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let first = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let second = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let now = Date(timeIntervalSince1970: 1000)
        let old = intent("Folder/name.txt"), new = intent("folder/NAME.txt", generation: "new-body")
        let sibling = intent("Folder/other.txt")
        try await first.enqueue(old, now: now)
        let claimed = try await first.claimNext(now: now)
        let lease = try XCTUnwrap(claimed)
        try await second.enqueue(new, now: now.addingTimeInterval(1))
        try await second.enqueue(sibling, now: now.addingTimeInterval(2))
        let next = try await second.claimNext(now: now.addingTimeInterval(3))
        XCTAssertEqual(next?.intent.id, sibling.id)
        try await first.confirmRemoteCommit(lease, remoteID: "nas", remoteVersion: "v1", confirmedMD5: old.expectedMD5)
        let latest = try await first.claimNext(now: now.addingTimeInterval(4))
        XCTAssertEqual(latest?.intent.id, new.id)
    }

    func testPathTraversalAndContradictoryGenerationAreRejected() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "test-nas")
        for path in ["/outside", "../outside", "a/../b", "a//b", "a/", "a\0b"] {
            do { try await store.enqueue(intent(path)); XCTFail("Unsafe path: \(path)") }
            catch { XCTAssertEqual(error as? LocalUploadJournalError, .invalidIntent) }
        }
        let valid = intent("same.txt")
        try await store.enqueue(valid)
        let contradictory = LocalUploadIntent(scopeID: "test-nas", relativePath: valid.relativePath, sourceGeneration: valid.sourceGeneration,
            byteCount: 4, snapshotName: "second.body", expectedMD5: String(repeating: "b", count: 32))
        do { try await store.enqueue(contradictory); XCTFail("Do not silently replace an owned payload") }
        catch { XCTAssertEqual(error as? LocalUploadJournalError, .inconsistentGeneration) }
    }

    func testMalformedIntentIsHeldWithoutStarvingValidSibling() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let store = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let bad = intent("old.txt"), good = intent("new.txt")
        let now = Date(timeIntervalSince1970: 1000)
        try await store.enqueue(bad, now: now)
        try await store.enqueue(good, now: now.addingTimeInterval(1))
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        defer { sqlite3_close(raw) }
        XCTAssertEqual(sqlite3_exec(raw, "UPDATE local_upload_intents SET payload='broken' WHERE id='\(bad.id)'", nil, nil, nil), SQLITE_OK)
        let next = try await store.claimNext(now: now.addingTimeInterval(2))
        XCTAssertEqual(next?.intent.id, good.id)
        let blocked = try await store.state(of: bad.id)
        XCTAssertEqual(blocked, "blocked")
    }

    func testJournalCannotFollowSymlinkOrMutateHardLinkedDatabase() throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let original = dir.appendingPathComponent("original")
        try Data("preserve me".utf8).write(to: original)
        let alias = dir.appendingPathComponent("alias.sqlite")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
        XCTAssertThrowsError(try LocalUploadIntentJournal(databaseURL: alias, scopeID: "test-nas"))
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.linkItem(at: original, to: alias)
        XCTAssertThrowsError(try LocalUploadIntentJournal(databaseURL: alias, scopeID: "test-nas"))
        XCTAssertEqual(try Data(contentsOf: original), Data("preserve me".utf8))
    }

    func testReconfiguredNASCannotClaimOrCompletePreviousNamespacePayload() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let old = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let changed = try LocalUploadIntentJournal(databaseURL: url, scopeID: "other-nas")
        let item = intent("private.txt")
        try await old.enqueue(item)
        let wrong = try await changed.claimNext()
        XCTAssertNil(wrong, "Never send an old captured body to a newly configured NAS")
        let claimed = try await old.claimNext()
        let lease = try XCTUnwrap(claimed)
        do {
            try await changed.confirmRemoteCommit(lease, remoteID: "nas", remoteVersion: "v1", confirmedMD5: item.expectedMD5)
            XCTFail("Scope mismatch must not finish another account's operation")
        } catch { XCTAssertEqual(error as? LocalUploadJournalError, .staleLease) }
        let retained = try await old.state(of: item.id)
        XCTAssertEqual(retained, "leased")
    }

    func testFutureJournalSchemaIsRejectedWithoutModifyingItsData() throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("future.sqlite")
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "CREATE TABLE future(value TEXT); INSERT INTO future VALUES('preserve'); PRAGMA user_version=99", nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)
        let before = try Data(contentsOf: url)
        XCTAssertThrowsError(try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas"))
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testConcurrentOpenAndClaimHaveOneOwnerAndPrivateSideFiles() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let firstOpen = Task.detached { try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas") }
        let secondOpen = Task.detached { try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas") }
        let first = try await firstOpen.value, second = try await secondOpen.value
        try await first.enqueue(intent("one.txt"))
        async let firstClaim = first.claimNext()
        async let secondClaim = second.claimNext()
        let claims = try await [firstClaim, secondClaim]
        XCTAssertEqual(claims.compactMap { $0 }.count, 1)
        for suffix in ["", "-wal", "-shm"] {
            let path = URL(fileURLWithPath: url.path + suffix)
            let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
            let mode = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
            XCTAssertEqual(mode.intValue & 0o077, 0, "Private relative paths must not leak through WAL/SHM permissions")
        }
    }
}

extension LocalUploadIntentJournalTests {
    func testNativePayloadReceiptSurvivesReopenWithoutClaimingSystemAcknowledgement() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let journal = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let body = intent("staged.txt")
        let payload = NativeFilePayloadReceipt(scopeID: "test-nas", requestID: "request-one", relativePath: "target.txt",
            rootIdentity: "root", localIdentity: "inode", body: body)
        let retained = try await journal.retainNativePayload(payload)
        XCTAssertEqual(retained, payload)
        let opened = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let read = try await opened.nativePayload(id: payload.id)
        XCTAssertEqual(read, payload)
        let phase = try await opened.nativePayloadResponseState(id: payload.id)
        XCTAssertEqual(phase, "protected")
        try await opened.recordNativeResponse(payloadID: payload.id, latestIntentID: "latest-generation",
            confirmedMD5: body.expectedMD5, contentsDeferred: true)
        let waiting = try await journal.nativePayloadResponseState(id: payload.id)
        XCTAssertEqual(waiting, "contentsDeferred")
        let other = try LocalUploadIntentJournal(databaseURL: url, scopeID: "other-nas")
        let notOwned = try await other.nativePayload(id: payload.id)
        XCTAssertNil(notOwned)
    }

    func testBacklogSummaryCountsQueuedBytesOnly() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "test-nas")
        try await journal.enqueue(intent("a.txt"))
        try await journal.enqueue(intent("b.txt"))
        // The app reads the active scope from the runtime state it writes.
        try Data(#"{"scope":"test-nas","phase":"running"}"#.utf8)
            .write(to: dir.appendingPathComponent("runtime-state.json"))
        let summary = try XCTUnwrap(LocalUploadBacklog.summary(storageDirectory: dir))
        XCTAssertEqual(summary.files, 2)
        XCTAssertEqual(summary.bytes, 8, "两个 4 字节的待传意图应合计 8 字节")
        XCTAssertEqual(PendingTransferSummary(downloadFiles: 0, downloadBytes: 0, uploadFiles: 1,
                                               uploadBytes: 10, failedFiles: 0)
            .addingQueuedUploads(files: summary.files, bytes: summary.bytes).uploadFiles, 3)
    }

    func testVersionFiveUpgradePreservesExistingCapturedIntentBytes() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let journal = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let original = intent("existing.txt")
        try await journal.enqueue(original)
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "DROP TABLE native_file_payloads; PRAGMA user_version=5", nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)
        let upgraded = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas")
        let retained = try await upgraded.capturedIntent(relativePath: original.relativePath, sourceGeneration: original.sourceGeneration)
        XCTAssertEqual(retained, original)
        let payload = NativeFilePayloadReceipt(scopeID: "test-nas", requestID: "new-request", relativePath: "native.txt",
            rootIdentity: "root", localIdentity: "inode", body: intent("stage.txt"))
        _ = try await upgraded.retainNativePayload(payload)
        let readable = try await upgraded.nativePayload(id: payload.id)
        XCTAssertEqual(readable, payload)
    }
}

extension LocalUploadIntentJournalTests {
    func testNativeTransferBindsRealOwnerAndExactCapturedGenerationBeforeConfirmation() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("uploads.sqlite")
        let journal = try LocalUploadIntentJournal(databaseURL: url, scopeID: "test-nas", ownerPID: 12345)
        let current = intent("target.txt", generation: "local-inode;generation-C2")
        _ = try await journal.enqueue(current)
        let payload = NativeFilePayloadReceipt(scopeID: "test-nas", requestID: "native-request", relativePath: current.relativePath,
            rootIdentity: "root", localIdentity: "local-inode", body: intent("system-stage.txt"))
        _ = try await journal.retainNativePayload(payload)
        try await journal.bindNativeTransfer("native-transfer", intent: current, payloadID: payload.id)
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &raw, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(raw) }
        var query: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(raw, "SELECT intent_id,owner_pid FROM local_upload_transfer_bindings WHERE transfer_id='native-transfer'", -1, &query, nil), SQLITE_OK)
        defer { sqlite3_finalize(query) }
        XCTAssertEqual(sqlite3_step(query), SQLITE_ROW)
        XCTAssertEqual(String(cString: sqlite3_column_text(query, 0)), current.id)
        XCTAssertEqual(sqlite3_column_int(query, 1), 12345, "Native ownership is not falsely attributed to the main runtime")
        let phase = try await journal.nativePayloadResponseState(id: payload.id)
        XCTAssertEqual(phase, "protected", "Binding before network is not remote/native confirmation")
        let wrong = intent("other.txt", generation: "local-inode;generation-C2")
        _ = try await journal.enqueue(wrong)
        do { try await journal.bindNativeTransfer("wrong-transfer", intent: wrong, payloadID: payload.id); XCTFail("Destination mismatch") }
        catch { XCTAssertEqual(error as? LocalUploadJournalError, .unverifiedCommit) }
    }
}


extension LocalUploadIntentJournalTests {
    func testLegacyBaselineRequiresMatchingCommittedIdentityFullVersionSizeAndHash() async throws {
        let dir = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let journal = try LocalUploadIntentJournal(databaseURL: dir.appendingPathComponent("uploads.sqlite"), scopeID: "test-nas")
        let body = intent("file")
        func item(id: String = "native", revision: String = "v1", cTag: String = "v1", size: Int64 = 4, hash: String? = nil) -> RemoteDriveItem {
            .init(id: id, parentID: "root", name: "file", relativePath: "file", isFolder: false, isRoot: false, isDeleted: false,
                size: size, modifiedAt: nil, eTag: revision, cTag: cTag, quickXorHash: nil, contentFingerprint: hash ?? body.expectedMD5)
        }
        _ = try await journal.enqueue(body)
        let unconfirmed = try await journal.legacyConfirmedFileVersion(for: item()); XCTAssertNil(unconfirmed)
        let claimed = try await journal.claimNext(), lease = try XCTUnwrap(claimed)
        try await journal.confirmRemoteCommit(lease, remoteID: "native", remoteVersion: "v1", confirmedMD5: body.expectedMD5)
        let proof = try await journal.legacyConfirmedFileVersion(for: item())
        XCTAssertEqual(proof?.intent, body); XCTAssertEqual(proof?.receiptDigest.count, 64)
        for invalid in [item(id: "other"), item(revision: "v2"), item(cTag: "v2"), item(size: 5), item(hash: String(repeating: "b", count: 32))] {
            let rejected = try await journal.legacyConfirmedFileVersion(for: invalid); XCTAssertNil(rejected)
        }
        try await journal.markCaptureRetired(body.id)
        let historical = try await journal.legacyConfirmedFileVersion(for: item()); XCTAssertEqual(historical, proof)
        let state = try await journal.state(of: body.id); XCTAssertEqual(state, "remoteCommitted")
    }
}
