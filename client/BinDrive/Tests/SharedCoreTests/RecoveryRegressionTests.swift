import Foundation
import XCTest
@testable import BinDriveCore

final class RecoveryRegressionTests: XCTestCase {
    func testAuthenticatedRecoveryRetiresOnlyClassifiedTransportPresentation() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let network = try await store.startTransfer(direction: .download, relativePath: "victim", totalBytes: 4)
        let conflict = try await store.startTransfer(direction: .download, relativePath: "conflict", totalBytes: 4)
        try await store.failTransfer(id: network, error: "new-stage connection interrupted")
        try await store.failTransfer(id: conflict, error: "content revision differs")
        try await store.markRetryableTransportFailure(transferID: network)
        let first = try await store.reconcileRecoveredTransportPresentation(before: Date().addingTimeInterval(1))
        XCTAssertEqual(first, 1)
        let second = try await store.reconcileRecoveredTransportPresentation(before: Date().addingTimeInterval(1))
        XCTAssertEqual(second, 0)
    }

    func testUnpinningRetiresObsoleteKeepDownloadedFailurePresentation() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .keepDownloaded)
        let failed = try await store.startTransfer(direction: .download, relativePath: "victim", totalBytes: 12, requestSource: .keepDownloaded)
        try await store.failTransfer(id: failed, error: "内核指定版本下载失败：未能完成操作。（kCFErrorDomainCFNetwork错误310。）")
        let before = try await store.pendingTransferSummary()
        XCTAssertEqual(before.failedFiles, 1)
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .cloudOnly)
        let after = try await store.pendingTransferSummary()
        XCTAssertEqual(after.failedFiles, 0)
        let badges = try await store.transfersForFileProviderBadges(includeCompleted: false)
        XCTAssertTrue(badges.isEmpty)
        let history = try await store.recentTransfers(direction: .download, limit: 10)
        XCTAssertTrue(history.contains { $0.id == failed && $0.status == .failed })
        let dashboard = try await store.recentTransfers(direction: .download, limit: 10, reconcileRetiredStatus: true)
        XCTAssertTrue(dashboard.contains { $0.id == failed && $0.status == .cancelled && $0.errorMessage == nil })
    }

    func testDeferredDownloadRetainsHistoryAndRequeuesWithoutFailureBadge() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .keepDownloaded)
        let id = try await store.startTransfer(direction: .download, relativePath: "victim", totalBytes: 12, requestSource: .keepDownloaded)
        try await store.deferDownloadTransfer(id: id, reason: "网络中断")
        let rows = try await store.recentTransfers(direction: .download, limit: 5)
        XCTAssertEqual(rows.first?.id, id)
        XCTAssertEqual(rows.first?.isWaitingForRetry, true)
        let summary = try await store.pendingTransferSummary()
        XCTAssertEqual(summary.failedFiles, 0)
        let badges = try await store.transfersForFileProviderBadges(includeCompleted: false)
        XCTAssertTrue(badges.isEmpty)
    }

    func testRetriedQueueReleaseConvergesPriorFailedActivityAndClearsOldIssues() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let item = RemoteDriveItem(id: "nas-release-victim", parentID: "nas-root", name: "victim2", relativePath: "victim2",
            isFolder: false, isRoot: false, isDeleted: false, size: 12, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        _ = try await store.applyNASCreation(item)
        let firstToken = try await store.queueReleaseAfterUpload(itemID: item.id, relativePath: item.relativePath, now: Date(timeIntervalSince1970: 1_000))
        _ = try await store.releaseSpaceBatch(itemID: item.id)
        let issue = ReleaseIssue(actionID: item.id, itemID: item.id, token: firstToken, relativePath: item.relativePath,
            reason: .systemNotEvictable, errorDomain: "NSFileProviderErrorDomain", errorCode: -2008, detail: "cannot evict")
        _ = try await store.recordReleaseIssue(issue)
        try await store.finishReleaseSpaceAction(itemID: item.id, token: firstToken, failureCount: 1)
        let failedActivity = try await store.recentNamespaceActivities(limit: 10).first { $0.id == "release:" + item.id }
        XCTAssertEqual(failedActivity?.status, .failed)
        XCTAssertEqual(failedActivity?.releaseIssues.count, 1)

        let secondToken = try await store.queueReleaseAfterUpload(itemID: item.id, relativePath: item.relativePath, now: Date(timeIntervalSince1970: 2_000))
        let activeActivity = try await store.recentNamespaceActivities(limit: 10).first { $0.id == "release:" + item.id }
        XCTAssertEqual(activeActivity?.status, .active)
        XCTAssertTrue(activeActivity?.releaseIssues.isEmpty == true)

        try await store.finishReleaseSpaceAction(itemID: item.id, token: secondToken, failureCount: 0)
        let doneActivity = try await store.recentNamespaceActivities(limit: 10).first { $0.id == "release:" + item.id }
        XCTAssertEqual(doneActivity?.status, .completed)
        XCTAssertNil(doneActivity?.errorMessage)
        XCTAssertTrue(doneActivity?.releaseIssues.isEmpty == true)
    }

    func testServiceNativeCreationKeepsRequestAndCatalogIdentityStable() async throws {
        let (dir,store)=try await fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let created=item("service-new")
        let fact=NativeContentConfirmation(scopeID:"scope",sourceGeneration:"generation",md5:String(repeating:"a",count:32),remote:created,contentsDeferred:true)
        let first=try await store.applyNASServiceNativeCreation(created,requestID:"system-request",nativeConfirmation:fact)
        let replay=try await store.applyNASServiceNativeCreation(created,requestID:"system-request",nativeConfirmation:fact)
        XCTAssertEqual(first.id,replay.id)
        let prior=try await store.creationReceipt(requestID:"system-request");XCTAssertEqual(prior,first.id)
        do {_ = try await store.applyNASServiceNativeCreation(item("another"),requestID:"system-request",nativeConfirmation:fact);XCTFail("request rebound to another item")}
        catch { }
        do {_ = try await store.applyNASServiceNativeCreation(created,requestID:"another-system-request",nativeConfirmation:fact);XCTFail("existing catalog item adopted without its receipt")}
        catch { }
        let collision=RemoteDriveItem(id:"different-id",parentID:"nas-root",name:created.name,relativePath:created.relativePath,isFolder:false,isRoot:false,isDeleted:false,size:4,modifiedAt:nil,eTag:"v1",cTag:"v1",quickXorHash:nil)
        let collisionFact=NativeContentConfirmation(scopeID:"scope",sourceGeneration:"generation",md5:String(repeating:"a",count:32),remote:collision,contentsDeferred:true)
        do {_ = try await store.applyRemoteCreation(collision,creationRequestID:"collision-request",nativeConfirmation:collisionFact,requireFreshNativeIdentity:true);XCTFail("same name silently adopted")}
        catch { }
        let still=try await store.creationReceipt(requestID:"system-request");XCTAssertEqual(still,first.id)
        let untouched=try await store.item(id:first.id);XCTAssertEqual(untouched?.relativePath,created.relativePath)
    }
    private func item(_ id: String, root: Bool = false) -> RemoteDriveItem {
        RemoteDriveItem(id: id, parentID: root ? nil : "nas-root", name: id,
            relativePath: root ? "" : id, isFolder: root, isRoot: root, isDeleted: false,
            size: root ? 0 : 4, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
    }

    private func fixture() async throws -> (URL, MetadataStore) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([item("nas-root", root: true), item("victim")])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "nas-root")
        return (dir, store)
    }

    func testVerifiedCreationReplayRecordsReceiptWithoutInventingRemoteChanges() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let remote = RemoteDriveItem(id: "replayed", parentID: "nas-root", name: "replayed",
            relativePath: "replayed", isFolder: false, isRoot: false, isDeleted: false,
            size: 4, modifiedAt: Date(timeIntervalSince1970: 1000), eTag: "v1", cTag: "v1",
            quickXorHash: nil, createdAt: Date(timeIntervalSince1970: 900),
            permissions: NASItemPermissions(canWrite: false))
        _ = try await store.applyNASCreation(remote, creationRequestID: "first")
        let revision = try await store.changeRevision()
        let mutationToken = try await store.directoryMutationToken()
        let publicationCutoff = Date().timeIntervalSince1970
        _ = try await store.applyNASCreation(remote, creationRequestID: "replay")
        let afterRevision = try await store.changeRevision()
        let afterToken = try await store.directoryMutationToken()
        let receipt = try await store.creationReceipt(requestID: "replay")
        XCTAssertEqual(afterRevision, revision, "An identical replay must not invalidate folder/working-set anchors")
        XCTAssertEqual(afterToken, mutationToken, "An identical replay must not reject an otherwise current NAS publication")
        XCTAssertEqual(receipt, remote.id)
        try await store.validateNASPublicationBeforeDownload(generatedAt: publicationCutoff)
    }

    func testCreationReplayCompletesRealTransferAndPromotionAtomically() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let remote = try await store.applyNASCreation(item("replayed"))
        let token = try await store.directoryMutationToken()
        let before = try await store.changeRevision()
        let transfer = try await store.startTransfer(direction: .upload, relativePath: remote.relativePath, totalBytes: 4)
        try await store.createPendingUpload(id: "pending", parentID: "nas-root", name: remote.name,
            relativePath: remote.relativePath, size: 4)
        _ = try await store.applyNASCreation(remote, completingTransferID: transfer,
            creationRequestID: "replay", pendingUploadID: "pending")
        let records = try await store.transfersForFileProviderBadges()
        let pending = try await store.pendingUpload(id: "pending")
        let after = try await store.changeRevision()
        let afterToken = try await store.directoryMutationToken()
        XCTAssertEqual(records.first { $0.id == transfer }?.status, .completed)
        XCTAssertNil(pending)
        XCTAssertGreaterThan(after, before, "Real transfer completion still needs a badge change")
        XCTAssertEqual(afterToken, token, "A transfer projection change is not a new namespace mutation")
        // Replaying the already completed transaction must be idempotent too.
        _ = try await store.applyNASCreation(remote, completingTransferID: transfer,
            creationRequestID: "replay", pendingUploadID: "pending")
        let repeated = try await store.changeRevision()
        XCTAssertEqual(repeated, after)
    }

    func testCreationReplayPublishesChangedMetadataAndPreservesMissingSideFields() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        func remote(created: Double?, writable: Bool?) -> RemoteDriveItem {
            RemoteDriveItem(id: "replayed", parentID: "nas-root", name: "replayed",
                relativePath: "replayed", isFolder: false, isRoot: false, isDeleted: false,
                size: 4, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil,
                createdAt: created.map { Date(timeIntervalSince1970: $0) },
                permissions: writable.map { NASItemPermissions(canWrite: $0) })
        }
        _ = try await store.applyNASCreation(remote(created: 900, writable: true))
        let before = try await store.changeRevision()
        _ = try await store.applyNASCreation(remote(created: 901, writable: false))
        let changed = try await store.changeRevision()
        XCTAssertGreaterThan(changed, before)
        _ = try await store.applyNASCreation(remote(created: nil, writable: nil))
        let after = try await store.changeRevision()
        let dates = try await store.creationDates(itemIDs: ["replayed"])
        let permissions = try await store.itemPermissions(itemIDs: ["replayed"])
        XCTAssertEqual(after, changed, "Unreported ACL/date must retain known values without a fake change")
        XCTAssertEqual(dates["replayed"], Date(timeIntervalSince1970: 901))
        XCTAssertEqual(permissions["replayed"]?.canWrite, false)
    }

    func testUnchangedNASListingsWithAuxiliaryMetadataDoNotRepublishForever() async throws {
        for useSnapshot in [false, true] {
            let (dir, store) = try await fixture()
            defer { try? FileManager.default.removeItem(at: dir) }
            func remote(writable: Bool?) -> RemoteDriveItem {
                RemoteDriveItem(id: "victim", parentID: "nas-root", name: "victim",
                    relativePath: "victim", isFolder: false, isRoot: false, isDeleted: false,
                    size: 4, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil,
                    createdAt: Date(timeIntervalSince1970: 900),
                    permissions: writable.map { NASItemPermissions(canWrite: $0) })
            }
            func merge(_ item: RemoteDriveItem) async throws -> Int {
                if useSnapshot { return try await store.reconcileRemoteChildrenSnapshot([item], parentID: "nas-root") }
                return try await store.mergeRemoteChildrenForDiscovery([item], parentID: "nas-root")
            }
            let initial = try await merge(remote(writable: true))
            XCTAssertEqual(initial, 1)
            let before = try await store.changeRevision()
            let replay = try await merge(remote(writable: true))
            let after = try await store.changeRevision()
            XCTAssertEqual(replay, 0, "Decoded rows keep ACL/date in side tables; compare the same projection")
            XCTAssertEqual(after, before)
            let updated = try await merge(remote(writable: false))
            XCTAssertEqual(updated, 1, "Real ACL changes must still be persisted and published")
            let permissions = try await store.itemPermissions(itemIDs: ["victim"])
            let dates = try await store.creationDates(itemIDs: ["victim"])
            XCTAssertEqual(permissions["victim"]?.canWrite, false)
            XCTAssertEqual(dates["victim"], Date(timeIntervalSince1970: 900))
            let unknown = try await merge(remote(writable: nil))
            XCTAssertEqual(unknown, 0, "Unreported ACL is not a deletion of known metadata")
        }
    }

    func testExactCountAcrossUpsertsDeletionRefreshAndSecondConnection() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let second = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        let created = try await store.applyNASCreation(item("added"))
        try await store.applyRemoteCreation(created)
        var count = try await second.currentSnapshot().items
        XCTAssertEqual(count, 3)
        try await store.applyRemoteDeletion(of: created)
        count = try await second.currentSnapshot().items
        XCTAssertEqual(count, 2)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([item("nas-root", root: true)])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "nas-root")
        count = try await second.currentSnapshot().items
        XCTAssertEqual(count, 1)
    }

    func testTransferDeltaIgnoresHistoryButIncludesOldTransferCompletion() async throws {
        let (directory, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try await store.startTransfer(direction: .download, relativePath: "history", totalBytes: 1)
        try await store.completeTransfer(id: history, transferredBytes: 1)
        let old = try await store.startTransfer(direction: .download, relativePath: "old-finished", totalBytes: 1)
        let cursor = try await store.transferActivityRevision()
        try await store.completeTransfer(id: old, transferredBytes: 1)
        _ = try await store.startTransfer(direction: .download, relativePath: "new", totalBytes: 1)
        let target = try await store.transferActivityRevision()
        let delta = try await store.transferActivityDelta(after: cursor, through: target)
        XCTAssertEqual(delta, .paths(["new", "old-finished"]))
        let legacy = try await store.transferActivityDelta(after: "3|20.0|10.0", through: target)
        XCTAssertEqual(legacy, .requiresFullEnumeration)
    }

    func testFailedOldActionsDoNotStarveNewOnesAndStaleCompletionCannotEraseRetry() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in 0..<10 {
            let id = "queued-\(n)"
            _ = try await store.applyNASCreation(item(id))
            try await store.setUserAvailabilityPolicy(itemIDs: [id], policy: .keepDownloaded)
        }
        let first = try await store.pendingKeepDownloadedActionIDs()
        XCTAssertEqual(first.count, 8)
        for id in first {
            let token = try await store.availabilityActionToken(itemID: id, kind: "keep")!
            try await store.deferAvailabilityAction(itemID: id, kind: "keep", token: token, failed: true)
        }
        let next = try await store.pendingKeepDownloadedActionIDs()
        XCTAssertEqual(next.count, 2)
        XCTAssertTrue(Set(next).isDisjoint(with: first))
        let id = first[0]
        let old = try await store.availabilityActionToken(itemID: id, kind: "keep")!
        try await store.setUserAvailabilityPolicy(itemIDs: [id], policy: .keepDownloaded, updatedAt: Date().addingTimeInterval(1))
        try await store.completeKeepDownloadedAction(itemID: id, token: old)
        let pending = try await store.pendingKeepDownloadedActionIDs()
        XCTAssertTrue(pending.contains(id))
    }

    func testAcceptedFileDownloadRemainsPendingUntilMaterialized() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .keepDownloaded)
        let actionToken = try await store.availabilityActionToken(itemID: "victim", kind: "keep")
        let token = try XCTUnwrap(actionToken)
        try await store.deferKeepDownloadVerification(itemID: "victim", token: token)
        let delayed = try await store.pendingKeepDownloadedActionIDs()
        XCTAssertTrue(delayed.isEmpty)

        // A newer click must be due immediately, regardless of the older
        // request's verification delay.
        try await store.setUserAvailabilityPolicy(
            itemIDs: ["victim"], policy: .keepDownloaded,
            updatedAt: Date(timeIntervalSince1970: token + 1)
        )
        let renewed = try await store.pendingKeepDownloadedActionIDs()
        XCTAssertEqual(renewed, ["victim"])
        try await store.completeKeepDownloadedAction(itemID: "victim", token: token)
        let stillPending = try await store.pendingKeepDownloadedActionIDs()
        XCTAssertEqual(stillPending, ["victim"])
    }

    func testFolderDownloadWaitsForDescendantPresence() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = RemoteDriveItem(id: "folder", parentID: "nas-root", name: "folder", relativePath: "folder", isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        let child = RemoteDriveItem(id: "child", parentID: "folder", name: "child", relativePath: "folder/child", isFolder: false, isRoot: false, isDeleted: false, size: 4, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        _ = try await store.applyNASCreation(folder)
        _ = try await store.applyNASCreation(child)
        try await store.setUserAvailabilityPolicy(itemIDs: ["folder"], policy: .keepDownloaded)
        let saved = try await store.availabilityActionToken(itemID: "folder", kind: "keep")
        let token = try XCTUnwrap(saved)
        let before = try await store.completeVerifiedFolderDownload(itemID: "folder", token: token)
        XCTAssertFalse(before, "Folder request acceptance must not complete a cloud-only descendant")
        let pending = try await store.availabilityActionToken(itemID: "folder", kind: "keep")
        XCTAssertEqual(pending, token)
        let expected = try await store.item(id: "child")!
        let revision = try await store.localObservationRevision()
        _ = try await store.recordVerifiedLocalFilesIfCurrent([expected], observationRevision: revision)
        try await store.markDirectoryDiscoveryCompleted(remoteID: "folder")
        let after = try await store.completeVerifiedFolderDownload(itemID: "folder", token: token)
        XCTAssertTrue(after)
    }

    @MainActor func testCallbackTimeoutDoesNotWaitForLateCompletion() async throws {
        let started = Date()
        do {
            try await BoundedCallback.wait(seconds: 0.01) { completion in
                Task { try? await Task.sleep(for: .milliseconds(100)); completion(nil) }
            }
            XCTFail("Expected timeout")
        } catch { XCTAssertEqual((error as NSError).code, NSURLErrorTimedOut) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        try await Task.sleep(for: .milliseconds(150))
    }

    @MainActor func testSystemRequestTimeoutDoesNotDuplicateStillRunningWork() async throws {
        final class Probe: @unchecked Sendable {
            let lock = NSLock()
            var callbacks: [@Sendable (Bool?, Error?) -> Void] = []
            func record(_ callback: @escaping @Sendable (Bool?, Error?) -> Void) { lock.withLock { callbacks.append(callback) } }
            func callback(_ index: Int) -> @Sendable (Bool?, Error?) -> Void { lock.withLock { callbacks[index] } }
            var count: Int { lock.withLock { callbacks.count } }
        }
        let probe = Probe()
        let requests = OutstandingSystemRequestCoordinator<Bool>(maximumPending: 2)
        @MainActor func timeout(_ key: String, capacity: Int) async {
            do {
                let result = try await requests.request(key: key, maximumForCaller: capacity, seconds: 0.01, start: probe.record)
                XCTFail("Unexpected callback result \(result)")
            } catch {
                XCTAssertEqual((error as NSError).code, NSURLErrorTimedOut)
            }
        }
        await timeout("a", capacity: 1)
        await timeout("a", capacity: 1)
        XCTAssertEqual(probe.count, 1, "retry must join the unresolved system request")
        do {
            _ = try await requests.request(key: "b", maximumForCaller: 1, seconds: 0.01) { probe.record($0) }
            XCTFail("background limit should reserve space for explicit work")
        } catch is OutstandingSystemRequestCoordinator<Bool>.AdmissionError { }
        await timeout("b", capacity: 2)
        XCTAssertEqual(probe.count, 2)
        let oldA = probe.callback(0)
        oldA(true, nil)
        await timeout("a", capacity: 2)
        XCTAssertEqual(probe.count, 3, "a completed system request can be retried")
        oldA(true, nil) // A duplicate late callback must not free the new request.
        await timeout("a", capacity: 2)
        XCTAssertEqual(probe.count, 3)
        probe.callback(1)(true, nil)
        probe.callback(2)(true, nil)
        let first = Task { @MainActor in
            try await requests.request(key: "shared", maximumForCaller: 2, seconds: 1) { probe.record($0) }
        }
        try await Task.sleep(for: .milliseconds(20))
        let second = Task { @MainActor in
            try await requests.request(key: "shared", maximumForCaller: 2, seconds: 1) { probe.record($0) }
        }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(probe.count, 4, "concurrent consumers must share one system call")
        probe.callback(3)(true, nil)
        let firstValue = try await first.value, secondValue = try await second.value
        XCTAssertTrue(firstValue)
        XCTAssertTrue(secondValue)
        let cancelled = Task { @MainActor in
            try await requests.request(key: "cancel", maximumForCaller: 2, seconds: 1) { probe.record($0) }
        }
        try await Task.sleep(for: .milliseconds(20))
        let survivor = Task { @MainActor in
            try await requests.request(key: "cancel", maximumForCaller: 2, seconds: 1) { probe.record($0) }
        }
        try await Task.sleep(for: .milliseconds(20))
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("cancelled waiter returned success") }
        catch is CancellationError { }
        XCTAssertEqual(probe.count, 5, "cancelling one waiter must not relaunch shared work")
        probe.callback(4)(true, nil)
        let survivorValue = try await survivor.value
        XCTAssertTrue(survivorValue)
    }

    func testExpiredAnchorRejectsLostDeletionIncludingAfterRestart() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchor = try await store.changeRevision()
        try await store.applyRemoteDeletion(of: item("victim"))
        for _ in 0..<102 { _ = try await store.recordRemoteChangeIDs(["nas-root"]) }
        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        let revision = try await reopened.changeRevision()
        do {
            _ = try await reopened.remoteChanges(after: anchor, through: revision, offset: 0, limit: 100)
            XCTFail("Missing deletion must expire the anchor")
        } catch MetadataStoreError.expiredSyncAnchor { }
        let valid = try await reopened.remoteChanges(after: revision, through: revision, offset: 0, limit: 100)
        XCTAssertEqual(valid.count, 0)
    }

    func testFullWorkingSetSurvivesPrunedLogAndRestart() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try await store.replaceLocalMaterializedSet(fileIDs: ["victim"], directoryIDs: [])
        for _ in 0..<102 { _ = try await store.recordRemoteChangeIDs(["nas-root"]) }
        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        let records = try await reopened.workingSetItems(limit: 500)
        XCTAssertEqual(records.map(\.id), ["victim"], "An unchanged materialized file must survive log pruning")
        try await reopened.applyRemoteDeletion(of: item("victim"))
        let afterDelete = try await reopened.workingSetItems(limit: 500)
        XCTAssertTrue(afterDelete.isEmpty, "Stale materialization rows must not resurrect deleted files")
    }

    func testLocalIntegrityEvidenceDoesNotAdvanceRemoteChangeRevision() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = try await store.changeRevision()
        try await store.recordContentFingerprint(for: item("victim"), hash: "verified-md5")
        let after = try await store.changeRevision()
        let record = try await store.item(id: "victim")
        XCTAssertEqual(before, after)
        XCTAssertEqual(record?.contentFingerprint, "verified-md5")
        do {
            let stale = RemoteDriveItem(id: "victim", parentID: "nas-root", name: "victim", relativePath: "victim",
                isFolder: false, isRoot: false, isDeleted: false, size: 4, modifiedAt: nil,
                eTag: "obsolete", cTag: "v1", quickXorHash: nil)
            try await store.recordContentFingerprint(for: stale, hash: "wrong")
            XCTFail("Integrity evidence for a stale remote version must be rejected")
        } catch MetadataStoreError.staleDirectorySnapshot { }
    }

    func testInFlightWorkingSetRetainsDeletionAcrossPruningAndRestart() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchor = try await store.pinWorkingSetRevision()
        try await store.applyRemoteDeletion(of: item("victim"))
        for _ in 0..<110 { _ = try await store.recordRemoteChangeIDs(["nas-root"]) }
        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        // A later currentSyncAnchor callback must not discard the earlier pin.
        let current = try await reopened.pinWorkingSetRevision()
        let batch = try await reopened.remoteChanges(after: anchor, through: current, offset: 0, limit: 500)
        XCTAssertTrue(batch.deletedIDs.contains("victim"))
        try await reopened.acknowledgeWorkingSetRevision(current)
        for _ in 0..<110 { _ = try await reopened.recordRemoteChangeIDs(["nas-root"]) }
        do {
            try await reopened.validateChangeRevision(anchor)
            XCTFail("Acknowledged old history should be prunable")
        } catch MetadataStoreError.expiredSyncAnchor { }
        try await reopened.validateChangeRevision(current)
    }

    func testAbandonedWorkingSetLeaseExpiresWithoutResurrectingPrunedHistory() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchor = try await store.pinWorkingSetRevision(now: Date().addingTimeInterval(-2 * 24 * 60 * 60))
        for _ in 0..<110 { _ = try await store.recordRemoteChangeIDs(["nas-root"]) }
        do {
            _ = try await store.pinWorkingSetRevision(anchor)
            XCTFail("Expired history must not be resurrected by a new pin")
        } catch MetadataStoreError.expiredSyncAnchor { }
        let fresh = try await store.pinWorkingSetRevision()
        try await store.validateChangeRevision(fresh)
    }

    func testActiveWorkingSetPreservesResidentFilesWithoutPublishingEntireCloudNamespace() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        for id in ["cloud-a", "cloud-b"] { try await store.applyRemoteCreation(item(id)) }
        _ = try await store.replaceLocalMaterializedSet(fileIDs: ["victim"], directoryIDs: [])
        let active = try await store.workingSetItems(limit: 500, activeOnly: true)
        XCTAssertEqual(active.map(\.id), ["victim"])
        let all = try await store.workingSetItems(limit: 500)
        XCTAssertEqual(Set(all.map(\.id)), ["victim", "cloud-a", "cloud-b"])
        try await store.applyRemoteDeletion(of: item("victim"))
        let after = try await store.workingSetItems(limit: 500, activeOnly: true)
        XCTAssertTrue(after.isEmpty)
    }

    func testWorkingSetCursorDoesNotSkipItemsAfterEarlierPageDeletion() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        for id in ["a", "b", "c", "d"] { try await store.applyRemoteCreation(item(id)) }
        let anchor = try await store.changeRevision()
        let first = try await store.workingSetItems(limit: 2)
        XCTAssertEqual(first.map(\.id), ["a", "b"])
        try await store.applyRemoteDeletion(of: item("a"))
        try await store.applyRemoteCreation(item("aa"))
        let second = try await store.workingSetItems(afterID: first.last?.id, limit: 2)
        XCTAssertEqual(second.map(\.id), ["c", "d"])
        let last = try await store.workingSetItems(afterID: second.last?.id, limit: 2)
        XCTAssertEqual(last.map(\.id), ["victim"])
        let revision = try await store.changeRevision()
        let changes = try await store.remoteChanges(after: anchor, through: revision, offset: 0, limit: 100)
        XCTAssertTrue(changes.updated.contains { $0.id == "aa" })
        XCTAssertTrue(changes.deletedIDs.contains("a"))
    }

    func testDirectoryAnchorIgnoresOtherFoldersEvenAfterWorkingSetLogExpires() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        func child(_ id: String, parent: String, folder: Bool) -> RemoteDriveItem {
            RemoteDriveItem(id: id, parentID: parent, name: id,
                relativePath: parent == "nas-root" ? id : "\(parent)/\(id)",
                isFolder: folder, isRoot: false, isDeleted: false, size: folder ? 0 : 4,
                modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        }
        try await store.applyRemoteCreation(child("folder-a", parent: "nas-root", folder: true))
        try await store.applyRemoteCreation(child("folder-b", parent: "nas-root", folder: true))
        let anchor = try await store.changeRevision()
        try await store.applyRemoteCreation(child("file-b", parent: "folder-b", folder: false))
        let unchangedA = try await store.containerHasRemoteChanges(containerID: "folder-a", after: anchor)
        let changedB = try await store.containerHasRemoteChanges(containerID: "folder-b", after: anchor)
        XCTAssertFalse(unchangedA)
        XCTAssertTrue(changedB)

        for _ in 0..<102 { _ = try await store.recordRemoteChangeIDs(["folder-b"]) }
        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        let reopenedA = try await reopened.containerHasRemoteChanges(containerID: "folder-a", after: anchor)
        let reopenedB = try await reopened.containerHasRemoteChanges(containerID: "folder-b", after: anchor)
        XCTAssertFalse(reopenedA)
        XCTAssertTrue(reopenedB)
        let freshAnchor = try await reopened.changeRevision()
        let freshA = try await reopened.containerHasRemoteChanges(containerID: "folder-a", after: freshAnchor)
        let presentationChanged = try await reopened.ensureFileProviderPresentationRevision(100)
        let presentedA = try await reopened.containerHasRemoteChanges(containerID: "folder-a", after: freshAnchor)
        XCTAssertFalse(freshA)
        XCTAssertTrue(presentationChanged)
        XCTAssertTrue(presentedA)
    }

    func testIncrementalMoveInvalidatesBothDirectoryAnchors() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        func entry(_ id: String, parent: String, path: String, folder: Bool) -> RemoteDriveItem {
            RemoteDriveItem(id: id, parentID: parent, name: id, relativePath: path,
                isFolder: folder, isRoot: false, isDeleted: false, size: folder ? 0 : 4,
                modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        }
        try await store.applyRemoteCreation(entry("source", parent: "nas-root", path: "source", folder: true))
        try await store.applyRemoteCreation(entry("target", parent: "nas-root", path: "target", folder: true))
        try await store.applyRemoteCreation(entry("moving", parent: "source", path: "source/moving", folder: false))
        let anchor = try await store.changeRevision()
        _ = try await store.commitIncrementalRefresh(
            deltaLink: URL(string: "bindrive-nas://move-test")!, rootID: nil,
            changedItems: [entry("moving", parent: "target", path: "target/moving", folder: false)]
        )
        let sourceChanged = try await store.containerHasRemoteChanges(containerID: "source", after: anchor)
        let targetChanged = try await store.containerHasRemoteChanges(containerID: "target", after: anchor)
        XCTAssertTrue(sourceChanged)
        XCTAssertTrue(targetChanged)
    }

    func testDirectoryListingCannotRemoveUploadCommittedWhileRequestWasInFlight() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let token = try await store.directoryMutationToken()
        let other = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        _ = try await other.applyNASCreation(item("new-upload"))
        do {
            _ = try await store.reconcileRemoteChildrenSnapshot([], parentID: "nas-root", listingMutationToken: token)
            XCTFail("Stale listing accepted")
        } catch MetadataStoreError.staleDirectorySnapshot { }
        let saved = try await store.item(id: "new-upload")
        XCTAssertNotNil(saved)
    }

    func testCancelledAdmissionLeavesNoSlotOrPriorityWaiter() async throws {
        let controller = DownloadAdmissionController()
        try await controller.acquire(userInitiated: false)
        let waiter = Task { try await controller.acquire(userInitiated: true) }
        try await Task.sleep(for: .milliseconds(10))
        let start = Date()
        waiter.cancel()
        do { try await waiter.value; XCTFail("Cancelled waiter acquired") }
        catch is CancellationError { }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
        await controller.finish(error: nil)
        try await controller.acquire(userInitiated: false)
        await controller.finish(error: nil)
    }

    func testReleaseCheckpointSurvivesRestartAndNewRequestResetsIt() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .cloudOnly)
        let first = try await store.releaseSpaceBatch(itemID: "victim")
        XCTAssertEqual(first?.ids, ["victim"])
        try await store.markReleased(actionID: "victim", itemID: "victim", token: first!.token)
        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        let resumed = try await reopened.releaseSpaceBatch(itemID: "victim")
        XCTAssertEqual(resumed?.ids, [])
        try await reopened.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .keepDownloaded)
        try await reopened.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .cloudOnly)
        try await reopened.completeReleaseSpaceAction(itemID: "victim", token: first!.token)
        let newer = try await reopened.releaseSpaceBatch(itemID: "victim")
        XCTAssertEqual(newer?.ids, ["victim"])
    }

    func testReleaseBatchRejectsNewerDownloadObservationAndStalePolicyToken() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .cloudOnly)
        let batch = try await store.releaseSpaceBatch(itemID: "victim")!
        let revision = try await store.localObservationRevision()
        _ = try await store.recordVerifiedLocalFiles(["victim"])
        _ = try await store.recordReleaseBatch(actionID: "victim", token: batch.token,
            verifiedIDs: ["victim"], skippedIDs: [], observationRevision: revision)
        let unfinished = try await store.releaseSpaceIsComplete(itemID: "victim", token: batch.token)
        XCTAssertFalse(unfinished)
        let stillLocal = try await store.locallyCompleteItemIDs(itemIDs: ["victim"])
        XCTAssertTrue(stillLocal.contains("victim"))
        let latestRevision = try await store.localObservationRevision()
        _ = try await store.recordReleaseBatch(actionID: "victim", token: batch.token,
            verifiedIDs: ["victim"], skippedIDs: [], observationRevision: latestRevision)
        let completed = try await store.releaseSpaceIsComplete(itemID: "victim", token: batch.token)
        XCTAssertTrue(completed)
        let counts = try await store.releaseProgress(actionID: "victim")
        XCTAssertEqual(counts?.completed, 1)
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .keepDownloaded)
        _ = try await store.recordVerifiedLocalFiles(["victim"])
        _ = try await store.recordReleaseBatch(actionID: "victim", token: batch.token,
            verifiedIDs: ["victim"], skippedIDs: [], observationRevision: latestRevision)
        let protected = try await store.locallyCompleteItemIDs(itemIDs: ["victim"])
        XCTAssertTrue(protected.contains("victim"))
    }

    func testReleaseDirectoryCheckpointPreservesItsMaterializedNamespace() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let parent = RemoteDriveItem(id: "parent", parentID: "nas-root", name: "parent", relativePath: "parent",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        _ = try await store.applyNASCreation(parent)
        try await store.setUserAvailabilityPolicy(itemIDs: ["parent"], policy: .cloudOnly)
        let batch = try await store.releaseSpaceBatch(itemID: "parent")!
        let revision = try await store.localObservationRevision()
        _ = try await store.recordReleaseBatch(actionID: "parent", token: batch.token,
            verifiedIDs: [], skippedIDs: ["parent"], observationRevision: revision)
        let complete = try await store.releaseSpaceIsComplete(itemID: "parent", token: batch.token)
        XCTAssertTrue(complete)
        let stillExists = try await store.item(id: "parent")
        XCTAssertTrue(stillExists?.isFolder == true)
        // No eviction observation is published for preserved directory metadata.
        let after = try await store.localObservationRevision()
        XCTAssertEqual(after, revision)
    }

    func testMovedFileCannotBeAcknowledgedUsingItsOldPhysicalPath() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .cloudOnly)
        let batch = try await store.releaseSpaceBatch(itemID: "victim")!
        let revision = try await store.localObservationRevision()
        let previous = try await store.item(id: "victim")!
        let renamed = RemoteDriveItem(id: "victim", parentID: "nas-root", name: "new", relativePath: "new",
            isFolder: false, isRoot: false, isDeleted: false, size: 4, modifiedAt: nil, eTag: "v1", cTag: "v1", quickXorHash: nil)
        try await store.applyRemoteRename(renamed, replacing: previous)
        _ = try await store.recordReleaseBatch(actionID: "victim", token: batch.token,
            verifiedIDs: ["victim"], skippedIDs: [], observationRevision: revision, verifiedPaths: ["victim": "victim"])
        let complete = try await store.releaseSpaceIsComplete(itemID: "victim", token: batch.token)
        XCTAssertFalse(complete)
    }

    func testResidentReleaseQueueCountsResumeAfterCooling() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let parent = RemoteDriveItem(id: "parent", parentID: "nas-root", name: "parent", relativePath: "parent",
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        let child = RemoteDriveItem(id: "child", parentID: "parent", name: "child", relativePath: "parent/child",
            isFolder: false, isRoot: false, isDeleted: false, size: 1, modifiedAt: nil, eTag: nil, cTag: nil, quickXorHash: nil)
        _ = try await store.applyNASCreation(parent)
        _ = try await store.applyNASCreation(child)
        _ = try await store.recordVerifiedLocalFiles([child.id])
        try await store.setUserAvailabilityPolicy(itemIDs: ["parent"], policy: .cloudOnly)
        let batch = try await store.releaseSpaceBatch(itemID: "parent")!
        XCTAssertEqual(batch.ids, ["child"])
        try await store.recordReleaseFailure(actionID: "parent", itemID: "child", token: batch.token, error: "busy")
        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        let waiting = try await reopened.releaseSpaceBatch(itemID: "parent")!
        XCTAssertTrue(waiting.ids.isEmpty)
        let summary = try await reopened.releaseProgress(actionID: "parent")!
        XCTAssertEqual(summary.total, 1)
        XCTAssertEqual(summary.waiting, 1)
        // A parent never evicts while a descendant file is still cooling.
        try await reopened.markReleased(actionID: "parent", itemID: "child", token: batch.token)
        try await reopened.markReleased(actionID: "parent", itemID: "child", token: batch.token)
        let ready = try await reopened.releaseSpaceBatch(itemID: "parent")!
        XCTAssertTrue(ready.ids.isEmpty)
        let updated = try await reopened.releaseProgress(actionID: "parent")!
        XCTAssertEqual(updated.completed, 1) // Idempotent checkpoint counters.
        XCTAssertEqual(updated.waiting, 0)
        let reader = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"), readOnly: true)
        let activity = try await reader.recentNamespaceActivities(limit: 10).first { $0.kind == .releaseSpace }
        XCTAssertTrue(activity?.releaseProgress?.statusText.hasPrefix("释放完成") == true)
        XCTAssertEqual(activity?.errorMessage, "busy") // History is preserved separately.
    }

    func testOperationLeaseRejectsOtherConnectionAndReleasesAfterFailure() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let other = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        do {
            try await store.withOperationLease(itemID: "victim") {
                do {
                    try await other.withOperationLease(itemID: "victim") { XCTFail("Concurrent writer entered") }
                    XCTFail("Lease should reject another owner")
                } catch MetadataStoreError.operationBusy { }
                throw CancellationError()
            }
            XCTFail("Expected cancellation")
        } catch is CancellationError { }
        let value = try await other.withOperationLease(itemID: "victim") { 7 }
        XCTAssertEqual(value, 7)
    }

    func testFailedReleaseIsNotAcknowledgedDuringRetryCooldown() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .cloudOnly)
        let batch = try await store.releaseSpaceBatch(itemID: "victim")
        let token = try XCTUnwrap(batch?.token)
        try await store.recordReleaseFailure(actionID: "victim", itemID: "victim", token: token, error: "busy")
        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        let cooling = try await reopened.releaseSpaceBatch(itemID: "victim")
        let complete = try await reopened.releaseSpaceIsComplete(itemID: "victim", token: token)
        XCTAssertEqual(cooling?.ids, [])
        XCTAssertFalse(complete)
        try await reopened.markReleased(actionID: "victim", itemID: "victim", token: token)
        let released = try await reopened.releaseSpaceIsComplete(itemID: "victim", token: token)
        XCTAssertTrue(released)
    }

    func testReleaseActivityIsOneDurableRowAndCompletesOnlyAfterEviction() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .cloudOnly)
        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        var records = try await reopened.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(records.filter { $0.kind == .releaseSpace }.count, 1)
        XCTAssertEqual(records.first?.status, .active)

        let firstBatch = try await reopened.releaseSpaceBatch(itemID: "victim")
        let firstToken = try XCTUnwrap(firstBatch?.token)
        try await reopened.recordReleaseFailure(actionID: "victim", itemID: "victim", token: firstToken, error: "busy")
        let incomplete = try await reopened.releaseSpaceIsComplete(itemID: "victim", token: firstToken)
        XCTAssertFalse(incomplete)
        records = try await reopened.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(records.first?.status, .active)

        try await reopened.markReleased(actionID: "victim", itemID: "victim", token: firstToken)
        try await reopened.finishReleaseSpaceAction(itemID: "victim", token: firstToken, failureCount: 0)
        records = try await reopened.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(records.first?.status, .completed)

        try await reopened.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .cloudOnly)
        records = try await reopened.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(records.filter { $0.kind == .releaseSpace }.count, 1)
        XCTAssertEqual(records.first?.status, .active)
        try await reopened.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .keepDownloaded)
        records = try await reopened.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(records.first?.status, .failed)
        XCTAssertEqual(records.first?.errorMessage, "已改为下载到本地")
    }

    func testFinishedReleaseSurvivesTargetRemovalBeforeWorkerFinalizes() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .cloudOnly)
        let batch = try await store.releaseSpaceBatch(itemID: "victim")
        let token = try XCTUnwrap(batch?.token)
        let item = try await store.item(id: "victim")
        try await store.markReleased(actionID: "victim", itemID: "victim", token: token)
        try await store.applyRemoteDeletion(of: XCTUnwrap(item))
        let complete = try await store.releaseSpaceIsComplete(itemID: "victim", token: token)
        XCTAssertTrue(complete)
        try await store.finishReleaseSpaceAction(itemID: "victim", token: token, failureCount: 0)
        let records = try await store.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(records.first?.status, .completed)
    }

    func testTerminalReleaseFailureAppearsInActivity() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .cloudOnly)
        let batch = try await store.releaseSpaceBatch(itemID: "victim")
        let token = try XCTUnwrap(batch?.token)
        for _ in 0..<8 {
            try await store.recordReleaseFailure(actionID: "victim", itemID: "victim", token: token, error: "busy")
        }
        let complete = try await store.releaseSpaceIsComplete(itemID: "victim", token: token)
        XCTAssertTrue(complete)
        try await store.finishReleaseSpaceAction(itemID: "victim", token: token, failureCount: 1)
        let records = try await store.recentNamespaceActivities(limit: 10)
        XCTAssertEqual(records.first?.status, .failed)
        XCTAssertEqual(records.first?.errorMessage, "1 个项目多次释放失败")
    }

    func testPermanentlyFailingReleaseConvergesWithTerminalFailureCount() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let parent = RemoteDriveItem(
            id: "parent", parentID: "nas-root", name: "parent",
            relativePath: "parent", isFolder: true, isRoot: false,
            isDeleted: false, size: 0, modifiedAt: nil, eTag: "v1", cTag: "v1",
            quickXorHash: nil
        )
        func child(_ id: String) -> RemoteDriveItem {
            RemoteDriveItem(id: id, parentID: "parent", name: id,
                relativePath: "parent/\(id)", isFolder: false, isRoot: false,
                isDeleted: false, size: 4, modifiedAt: nil, eTag: "v1", cTag: "v1",
                quickXorHash: nil)
        }
        _ = try await store.applyNASCreation(parent)
        _ = try await store.applyNASCreation(child("stuck"))
        _ = try await store.applyNASCreation(child("buddy"))
        _ = try await store.applyNASCreation(child("placeholder"))
        _ = try await store.recordVerifiedLocalFiles(["stuck", "buddy"])
        try await store.setUserAvailabilityPolicy(itemIDs: ["parent"], policy: .cloudOnly)

        let batch = try await store.releaseSpaceBatch(itemID: "parent")
        let token = try XCTUnwrap(batch?.token)
        XCTAssertEqual(batch?.ids, ["buddy", "stuck"])

        // Eight failures exhaust the per-token attempt budget (backoff capped
        // at 900s would otherwise retry a permanently busy file every 15
        // minutes forever and the action would never complete).
        for _ in 0..<8 {
            try await store.recordReleaseFailure(actionID: "parent", itemID: "stuck", token: token, error: "busy")
        }

        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        // Terminal failures are no longer selected for retry...
        let remaining = try await reopened.releaseSpaceBatch(itemID: "parent")
        XCTAssertEqual(remaining?.ids, ["buddy"])
        // ...and the action completes once everything else is released, while
        // still reporting how many files were skipped.
        try await reopened.markReleased(actionID: "parent", itemID: "buddy", token: token)
        let directoryBatch = try await reopened.releaseSpaceBatch(itemID: "parent")
        XCTAssertEqual(directoryBatch?.ids, [])
        let complete = try await reopened.releaseSpaceIsComplete(itemID: "parent", token: token)
        XCTAssertTrue(complete)
        let terminal = try await reopened.releaseSpaceTerminalFailureCount(actionID: "parent", token: token)
        XCTAssertEqual(terminal, 1)
    }

    func testNewReleaseRequestRetriesTerminalFilesWithFreshToken() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .cloudOnly)
        let batch = try await store.releaseSpaceBatch(itemID: "victim")
        let token = try XCTUnwrap(batch?.token)
        for _ in 0..<8 {
            try await store.recordReleaseFailure(actionID: "victim", itemID: "victim", token: token, error: "busy")
        }
        let terminal = try await store.releaseSpaceTerminalFailureCount(actionID: "victim", token: token)
        XCTAssertEqual(terminal, 1)

        // A newer explicit user request carries a new token and must retry
        // the terminal file instead of silently accepting the old outcome.
        try await store.setUserAvailabilityPolicy(itemIDs: ["victim"], policy: .cloudOnly)
        let retryBatch = try await store.releaseSpaceBatch(itemID: "victim")
        let newToken = try XCTUnwrap(retryBatch?.token)
        XCTAssertNotEqual(newToken, token)
        XCTAssertTrue(retryBatch?.ids.contains("victim") == true)
        // The old token still records the historical terminal failure.
        let oldTerminal = try await store.releaseSpaceTerminalFailureCount(actionID: "victim", token: token)
        XCTAssertEqual(oldTerminal, 1)
        // The new token starts clean: the retry is not yet terminal.
        let newTerminal = try await store.releaseSpaceTerminalFailureCount(actionID: "victim", token: newToken)
        XCTAssertEqual(newTerminal, 0)
    }

    func testReleaseSkipsEmptyDirectories() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let parent = RemoteDriveItem(
            id: "empty-parent", parentID: "nas-root", name: "empty-parent",
            relativePath: "empty-parent", isFolder: true, isRoot: false,
            isDeleted: false, size: 0, modifiedAt: nil, eTag: "v1", cTag: "v1",
            quickXorHash: nil
        )
        let child = RemoteDriveItem(
            id: "empty-child", parentID: parent.id, name: "empty-child",
            relativePath: "empty-parent/empty-child", isFolder: true, isRoot: false,
            isDeleted: false, size: 0, modifiedAt: nil, eTag: "v1", cTag: "v1",
            quickXorHash: nil
        )
        _ = try await store.applyNASCreation(parent)
        _ = try await store.applyNASCreation(child)
        try await store.setUserAvailabilityPolicy(itemIDs: [parent.id], policy: .cloudOnly)

        let result = try await store.releaseSpaceBatch(itemID: parent.id)
        let batch = try XCTUnwrap(result)
        XCTAssertTrue(batch.ids.isEmpty)
        let incomplete = try await store.releaseSpaceIsComplete(itemID: parent.id, token: batch.token)
        XCTAssertTrue(incomplete)
        for id in batch.ids {
            try await store.markReleased(actionID: parent.id, itemID: id, token: batch.token)
        }
        let complete = try await store.releaseSpaceIsComplete(itemID: parent.id, token: batch.token)
        XCTAssertTrue(complete)
    }

    func testNamespaceIntentAndContentFingerprintSurviveRestart() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        var operation = NASNamespaceOperation(original: item("victim"), desiredName: "new", desiredParentID: "nas-root", baseVersion: Data("base".utf8))
        operation.stepTargetPath = "new"
        try await store.saveNamespaceOperation(operation)
        try await store.recordContentFingerprint(for: item("victim"), hash: "abc")
        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        let pending = try await reopened.namespaceOperation(itemID: "victim")
        let current = try await reopened.item(id: "victim")
        XCTAssertEqual(pending?.stepTargetPath, "new")
        XCTAssertEqual(current?.contentFingerprint, "abc")
    }

    func testRetainedRecoveryCopyCatalogueIsBounded() async throws {
        let (dir, store) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        for index in 0..<505 {
            try await store.recordRetainedRecoveryCopy(
                path: String(format: "backups/copy-%04d", index),
                bytes: 4,
                originalHash: "hash"
            )
        }
        let summary = try await store.retainedRecoveryCopySummary()
        XCTAssertEqual(summary.count, 500)
        XCTAssertEqual(summary.bytes, 2000)
        let reopened = try MetadataStore(databaseURL: dir.appendingPathComponent("db.sqlite"))
        let persisted = try await reopened.retainedRecoveryCopySummary()
        XCTAssertEqual(persisted.count, 500)
    }
}

final class SystemImportRecoveryPermitTests: XCTestCase {
    func testPermitRejectsDifferentScopeDatabaseRootAndExpiry() {
        let p = SystemImportRecoveryPermit(scope:"s",domain:"d",backingStoreIdentity:Data("db".utf8).base64EncodedString(),rootIdentity:"r",expiresAt:200)
        XCTAssertTrue(p.allows(scope:"s",domain:"d",backingStoreIdentity:Data("db".utf8),rootIdentity:"r",now:100))
        XCTAssertFalse(p.allows(scope:"other",domain:"d",backingStoreIdentity:Data("db".utf8),rootIdentity:"r",now:100))
        XCTAssertFalse(p.allows(scope:"s",domain:"other",backingStoreIdentity:Data("db".utf8),rootIdentity:"r",now:100))
        XCTAssertFalse(p.allows(scope:"s",domain:"d",backingStoreIdentity:Data("new".utf8),rootIdentity:"r",now:100))
        XCTAssertFalse(p.allows(scope:"s",domain:"d",backingStoreIdentity:nil,rootIdentity:"r",now:100))
        XCTAssertFalse(p.allows(scope:"s",domain:"d",backingStoreIdentity:Data("db".utf8),rootIdentity:"new",now:100))
        XCTAssertFalse(p.allows(scope:"s",domain:"d",backingStoreIdentity:Data("db".utf8),rootIdentity:"r",now:200))
    }
}
