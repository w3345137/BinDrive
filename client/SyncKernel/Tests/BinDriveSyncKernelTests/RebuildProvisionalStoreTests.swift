import Foundation
import XCTest
@testable import BinDriveSyncKernel

final class RebuildProvisionalStoreTests: XCTestCase, @unchecked Sendable {
    func testCaptureWindowIsDurableSharedAndRejectsOvercommit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = String(repeating: "a", count: 64)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let first = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch-a", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let second = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch-b", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let lockA = try await first.acquireRequestLock(requestID: "a")
        let lockB = try await second.acquireRequestLock(requestID: "b")
        let a = try await first.reserveCapture(requestID: "a", byteCount: 600, availableBytes: 2000,
                                               freeSpaceFloor: 500, windowBytes: 1000, lock: lockA)
        do {
            _ = try await second.reserveCapture(requestID: "b", byteCount: 500, availableBytes: 2000,
                                                freeSpaceFloor: 500, windowBytes: 1000, lock: lockB)
            XCTFail("a second epoch cannot bypass the shared quota")
        } catch KernelError.notReady {}
        let b = try await second.reserveCapture(requestID: "b", byteCount: 400, availableBytes: 2000,
                                                freeSpaceFloor: 500, windowBytes: 1000, lock: lockB)
        XCTAssertNotEqual(a.captureName, b.captureName)
        do {
            _ = try await first.reserveCapture(requestID: "a", byteCount: 601, availableBytes: 2000,
                                               freeSpaceFloor: 500, windowBytes: 1000, lock: lockA)
            XCTFail("a replay cannot silently change the reserved size")
        } catch KernelError.conflict {}
        let reopened = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch-a", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let retry = try await reopened.reserveCapture(requestID: "a", byteCount: 600, availableBytes: 0,
                                                      freeSpaceFloor: 500, windowBytes: 1000, lock: lockA)
        XCTAssertEqual(retry, a, "the slot survives restart; the caller must check space before another write")
        let payload = KernelNativePayload(id: "payload-a", requestID: "a", captureID: a.captureName, sha256: hash,
                                          md5: String(repeating: "b", count: 32), byteCount: 600)
        do { _ = try await reopened.attachCapture(requestID: "a", payload: payload, lock: lockA); XCTFail("unregistered payload") }
        catch KernelError.conflict {}
        try await ledger.retainNativePayload(payload)
        let attached = try await reopened.attachCapture(requestID: "a", payload: payload, lock: lockA)
        XCTAssertEqual(attached.protectedPayloadID, payload.id)
        let attachedAgain = try await first.attachCapture(requestID: "a", payload: payload, lock: lockA)
        XCTAssertEqual(attachedAgain, attached)
        do { _ = try await reopened.attachCapture(requestID: "a", payload: payload, lock: lockB); XCTFail("wrong request lock") }
        catch KernelError.conflict {}
        let cannotAbandonAttached = try await reopened.abandonEmptyCapture(requestID: "a", lock: lockA)
        XCTAssertFalse(cannotAbandonAttached)
        let captures = directory.appendingPathComponent("Captures")
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let body = captures.appendingPathComponent(b.captureName), sidecar = captures.appendingPathComponent(b.captureName + ".json")
        try Data("partial".utf8).write(to: body)
        let hasBody = try await second.abandonEmptyCapture(requestID: "b", lock: lockB)
        XCTAssertFalse(hasBody)
        try FileManager.default.removeItem(at: body)
        try Data("record".utf8).write(to: sidecar)
        let hasSidecar = try await second.abandonEmptyCapture(requestID: "b", lock: lockB)
        XCTAssertFalse(hasSidecar)
        try FileManager.default.removeItem(at: sidecar)
        let abandoned = try await second.abandonEmptyCapture(requestID: "b", lock: lockB)
        XCTAssertTrue(abandoned)
        let repeatedAbandon = try await second.abandonEmptyCapture(requestID: "b", lock: lockB)
        XCTAssertFalse(repeatedAbandon)
    }

    func testCaptureWindowAllowsOneLargerFileButKeepsTheFreeSpaceFloor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = String(repeating: "c", count: 64)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let store = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let largeLock = try await store.acquireRequestLock(requestID: "large")
        do {
            _ = try await store.reserveCapture(requestID: "large", byteCount: 1200, availableBytes: 1600,
                                               freeSpaceFloor: 500, windowBytes: 1000, lock: largeLock)
            XCTFail("a large file must not consume the free-space floor")
        } catch KernelError.notReady {}
        _ = try await store.reserveCapture(requestID: "large", byteCount: 1200, availableBytes: 2000,
                                           freeSpaceFloor: 500, windowBytes: 1000, lock: largeLock)
        let otherLock = try await store.acquireRequestLock(requestID: "other")
        do {
            _ = try await store.reserveCapture(requestID: "other", byteCount: 1, availableBytes: 2000,
                                               freeSpaceFloor: 500, windowBytes: 1000, lock: otherLock)
            XCTFail("an oversized capture runs alone")
        } catch KernelError.notReady {}
    }

    func testConcurrentCaptureAdmissionsCannotExceedWindow() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = String(repeating: "d", count: 64)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let a = try await RebuildProvisionalStore(ledger: ledger, epoch: "a", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let b = try await RebuildProvisionalStore(ledger: ledger, epoch: "b", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let lockA = try await a.acquireRequestLock(requestID: "a"), lockB = try await b.acquireRequestLock(requestID: "b")
        let accepted = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            group.addTask {
                do { _ = try await a.reserveCapture(requestID: "a", byteCount: 700, availableBytes: 2000, freeSpaceFloor: 500, windowBytes: 1000, lock: lockA); return true }
                catch { return false }
            }
            group.addTask {
                do { _ = try await b.reserveCapture(requestID: "b", byteCount: 700, availableBytes: 2000, freeSpaceFloor: 500, windowBytes: 1000, lock: lockB); return true }
                catch { return false }
            }
            var count = 0
            for await result in group { if result { count += 1 } }
            return count
        }
        XCTAssertEqual(accepted, 1)
    }

    func testReplayAndObservationSurviveReopenWithoutInventingRemoteSuccess() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("kernel.sqlite"), hash = String(repeating: "a", count: 64)
        let ledger = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        func open(epoch: String = "epoch") async throws -> RebuildProvisionalStore {
            try await .init(ledger: ledger, epoch: epoch, rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        }
        func payload(_ id: String, sha: String = String(repeating: "a", count: 64), request: String = "system-request") -> KernelNativePayload {
            .init(id: id, requestID: request, captureID: id, sha256: sha,
                  md5: String(repeating: "b", count: 32), byteCount: 33)
        }
        let first = try await open()
        let ledgerID = await ledger.ledgerID
        let matchingContext = await first.matchesRebuild(scope: "scope", domain: "domain", ledgerID: ledgerID, epoch: "epoch",
                                                         rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let changedBacking = await first.matchesRebuild(scope: "scope", domain: "domain", ledgerID: ledgerID, epoch: "epoch",
                                                        rootIdentity: "root", backingSHA256: String(repeating: "b", count: 64), planSHA256: hash)
        XCTAssertTrue(matchingContext)
        XCTAssertFalse(changedBacking)
        let lock = try await first.acquireRequestLock(requestID: "system-request")
        try await ledger.retainNativePayload(payload("durable-capture"))
        let reserved = try await first.reserve(requestID: "system-request", parentID: "parent", name: "file.txt",
                                               body: .protectedFile, protectedPayload: payload("durable-capture"), template: Data("template".utf8), lock: lock)
        let reopened = try await open()
        try await ledger.retainNativePayload(payload("new-capture"))
        let replay = try await reopened.reserve(requestID: "system-request", parentID: "parent", name: "file.txt",
                                                body: .protectedFile, protectedPayload: payload("new-capture"), template: Data("template".utf8), lock: lock)
        XCTAssertEqual(replay, reserved)
        XCTAssertEqual(replay.protectedPayload?.id, "durable-capture")
        let beforeObservation = try await reopened.observation(requestID: "system-request")
        XCTAssertNil(beforeObservation)
        do {
            _ = try await reopened.reserve(requestID: "system-request", parentID: "parent", name: "file.txt",
                                           body: .protectedFile, protectedPayload: payload("foreign", request: "other-request"), template: Data("template".utf8), lock: lock)
            XCTFail("a capture from another callback cannot be reused")
        } catch KernelError.invalidInput {}
        let observed = RebuildProvisionalObservation(nativeID: reserved.provisionalID, parentNativeID: "parent", path: "parent/file.txt",
            rootIdentity: "root", localIdentity: "identity", generation: "generation")
        try await reopened.observe(requestID: "system-request", observation: observed)
        try await reopened.observe(requestID: "system-request", observation: observed)
        let stored = try await first.observation(requestID: "system-request")
        XCTAssertEqual(stored, observed)
        let moved = RebuildProvisionalObservation(nativeID: reserved.provisionalID, parentNativeID: "parent", path: "parent/moved.txt",
            rootIdentity: "root", localIdentity: "identity", generation: "generation")
        do { try await first.observe(requestID: "system-request", observation: moved); XCTFail("move requires separate revalidation") }
        catch KernelError.conflict {}
        for _ in 0..<2 {
            do {
                try await ledger.retainNativePayload(payload("changed-body", sha: String(repeating: "c", count: 64)))
                _ = try await reopened.reserve(requestID: "system-request", parentID: "parent", name: "file.txt",
                    body: .protectedFile, protectedPayload: payload("changed-body", sha: String(repeating: "c", count: 64)), template: Data("template".utf8), lock: lock)
                XCTFail("a replay cannot replace protected contents")
            } catch KernelError.conflict {}
        }
        let conflicts = try await first.conflictingReplays(requestID: "system-request")
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts.first?.protectedPayload?.id, "changed-body")
        do { _ = try await first.observedChildren(parentID: "parent"); XCTFail("conflicting replay must fence publication") }
        catch KernelError.conflict {}
        do {
            try await ledger.retainNativePayload(payload("moved-capture"))
            _ = try await first.reserve(requestID: "system-request", parentID: "new-parent", name: "file.txt",
                body: .protectedFile, protectedPayload: payload("moved-capture"), template: Data("template".utf8), lock: lock)
            XCTFail("a moved retry requires explicit reconciliation")
        } catch KernelError.conflict {}
        do { _ = try await first.observedChildren(parentID: "new-parent"); XCTFail("the conflicting destination must also be fenced") }
        catch KernelError.conflict {}
        do {
            _ = try await first.reserve(requestID: "system-request", parentID: "parent", name: "file.txt",
                body: .protectedFile, protectedPayload: payload("durable-capture"), template: Data("template".utf8), lock: lock)
            XCTFail("an old retry must not bypass a newer conflict")
        } catch KernelError.conflict {}
        let otherEpoch = try await open(epoch: "another-epoch")
        let otherReservation = try await otherEpoch.reservation(requestID: "system-request")
        XCTAssertNil(otherReservation)
    }

    func testWrongIdentityTrashAndMissingProtectedBodyAreRejected() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = String(repeating: "b", count: 64)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let store = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let lock = try await store.acquireRequestLock(requestID: "r")
        let unregistered = KernelNativePayload(id: "unknown", requestID: "r", captureID: "unknown", sha256: hash,
                                               md5: String(repeating: "a", count: 32), byteCount: 1)
        do {
            _ = try await store.reserve(requestID: "r", parentID: "parent", name: "file", body: .protectedFile,
                                        protectedPayload: unregistered, template: Data("template".utf8), lock: lock)
            XCTFail("a capture absent from the unified ledger cannot be reserved")
        } catch KernelError.conflict {}
        do {
            _ = try await store.reserve(requestID: "r", parentID: "parent", name: "file", body: .protectedFile,
                                        protectedPayload: nil, template: Data("template".utf8), lock: lock)
            XCTFail("resident body must be protected")
        } catch KernelError.invalidInput {}
        let reserved = try await store.reserve(requestID: "r", parentID: "parent", name: "file", body: .dataless,
                                               protectedPayload: nil, template: Data("template".utf8), lock: lock)
        for observation in [
            RebuildProvisionalObservation(nativeID: "someone-else", parentNativeID: "parent", path: "parent/file", rootIdentity: "root", localIdentity: "i", generation: "g"),
            RebuildProvisionalObservation(nativeID: reserved.provisionalID, parentNativeID: "parent", path: ".Trash/file", rootIdentity: "root", localIdentity: "i", generation: "g"),
            RebuildProvisionalObservation(nativeID: reserved.provisionalID, parentNativeID: "parent", path: "parent/file", rootIdentity: "other-root", localIdentity: "i", generation: "g"),
            RebuildProvisionalObservation(nativeID: reserved.provisionalID, parentNativeID: "other-parent", path: "parent/file", rootIdentity: "root", localIdentity: "i", generation: "g")
        ] {
            do { try await store.observe(requestID: "r", observation: observation); XCTFail("unverified observation") }
            catch KernelError.conflict {} catch KernelError.invalidInput {}
        }
        let missing = try await store.observation(requestID: "r")
        XCTAssertNil(missing)
    }

    func testPreparedItemCanResolveButOnlyObservedChildrenAreEnumerable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = String(repeating: "c", count: 64)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let store = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let lockA = try await store.acquireRequestLock(requestID: "a")
        let lockB = try await store.acquireRequestLock(requestID: "b")
        let first = try await store.reserve(requestID: "a", parentID: "parent", name: "a", body: .dataless,
                                            protectedPayload: nil, template: Data("template".utf8), lock: lockA)
        let second = try await store.reserve(requestID: "b", parentID: "parent", name: "b", body: .directory,
                                             protectedPayload: nil, template: Data("template".utf8), lock: lockB)
        let prepared = try await store.reservation(provisionalID: first.provisionalID)
        let hidden = try await store.observedChildren(parentID: "parent")
        XCTAssertEqual(prepared, first)
        XCTAssertTrue(hidden.isEmpty)
        try await store.observe(requestID: "a", observation: .init(nativeID: first.provisionalID, parentNativeID: "parent",
            path: "parent/a", rootIdentity: "root", localIdentity: "inode-a", generation: "gen-a"))
        let one = try await store.observedChildren(parentID: "parent")
        let other = try await store.observedChildren(parentID: "other-parent")
        XCTAssertEqual(one, [first])
        XCTAssertTrue(other.isEmpty)
        try await store.observe(requestID: "b", observation: .init(nativeID: second.provisionalID, parentNativeID: "parent",
            path: "parent/b", rootIdentity: "root", localIdentity: "inode-b", generation: "gen-b"))
        let page1 = try await store.observedChildren(parentID: "parent", limit: 1)
        let page2 = try await store.observedChildren(parentID: "parent", afterID: try XCTUnwrap(page1.first?.provisionalID), limit: 1)
        XCTAssertEqual(Set((page1 + page2).map(\.provisionalID)), Set([first.provisionalID, second.provisionalID]))
    }

    func testSamePhysicalSourceCannotAcquireTwoProvisionalIdentities() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = String(repeating: "d", count: 64)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        func open() async throws -> RebuildProvisionalStore {
            try await .init(ledger: ledger, epoch: "epoch", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        }
        let firstStore = try await open(), secondStore = try await open()
        let lockA = try await firstStore.acquireRequestLock(requestID: "a")
        let lockB = try await secondStore.acquireRequestLock(requestID: "b")
        let a = try await firstStore.reserve(requestID: "a", parentID: "first-parent", name: "first", body: .dataless,
                                             protectedPayload: nil, template: Data("a".utf8), lock: lockA)
        let b = try await secondStore.reserve(requestID: "b", parentID: "second-parent", name: "second", body: .dataless,
                                              protectedPayload: nil, template: Data("b".utf8), lock: lockB)
        try await firstStore.observe(requestID: "a", observation: .init(nativeID: a.provisionalID, parentNativeID: "first-parent",
            path: "first-parent/first", rootIdentity: "root", localIdentity: "same-inode", generation: "g1"))
        do {
            try await secondStore.observe(requestID: "b", observation: .init(nativeID: b.provisionalID, parentNativeID: "second-parent",
                path: "second-parent/second", rootIdentity: "root", localIdentity: "same-inode", generation: "g2"))
            XCTFail("one physical source cannot belong to two pending IDs")
        } catch KernelError.conflict {}
        let reopened = try await open()
        let unbound = try await reopened.observation(requestID: "b")
        XCTAssertNil(unbound)
        let disputes = try await reopened.identityConflicts(requestID: "a")
        XCTAssertEqual(disputes.count, 1)
        XCTAssertEqual(disputes.first?.ownerRequestID, "a")
        XCTAssertEqual(disputes.first?.requestID, "b")
        XCTAssertEqual(disputes.first?.conflictingObservation.nativeID, b.provisionalID)
        let reverse = try await reopened.identityConflicts(requestID: "b")
        XCTAssertEqual(disputes, reverse)
        for parent in ["first-parent", "second-parent"] {
            do { _ = try await reopened.observedChildren(parentID: parent); XCTFail("both parents must remain fenced") }
            catch KernelError.conflict {}
        }
        do {
            _ = try await reopened.reserve(requestID: "a", parentID: "first-parent", name: "first", body: .dataless,
                                           protectedPayload: nil, template: Data("a".utf8), lock: lockA)
            XCTFail("retry cannot hide an identity dispute")
        } catch KernelError.conflict {}
    }

    func testUnobservedNameCollisionBlocksBothFromPublication() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = String(repeating: "e", count: 64)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let store = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let lockA = try await store.acquireRequestLock(requestID: "a")
        let lockB = try await store.acquireRequestLock(requestID: "b")
        let one = try await store.reserve(requestID: "a", parentID: "parent", name: "É.txt", body: .dataless,
                                          protectedPayload: nil, template: Data("template-a".utf8), lock: lockA)
        try await store.observe(requestID: "a", observation: .init(nativeID: one.provisionalID, parentNativeID: "parent",
            path: "parent/É.txt", rootIdentity: "root", localIdentity: "inode", generation: "generation"))
        _ = try await store.reserve(requestID: "b", parentID: "parent", name: "e\u{301}.TXT", body: .dataless,
                                    protectedPayload: nil, template: Data("template-b".utf8), lock: lockB)
        do { _ = try await store.observedChildren(parentID: "parent"); XCTFail("an unobserved collision must fence enumeration") }
        catch KernelError.conflict {}
        let stillResolvable = try await store.reservation(provisionalID: one.provisionalID)
        XCTAssertEqual(stillResolvable, one)
        let differentDirectory = try await store.observedChildren(parentID: "another-parent")
        XCTAssertTrue(differentDirectory.isEmpty)
    }

    func testRequestLockPreventsConcurrentRepliesAndDetectsReplacement() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let hash = String(repeating: "f", count: 64), url = directory.appendingPathComponent("kernel.sqlite")
        let ledger = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        func open() async throws -> RebuildProvisionalStore {
            try await .init(ledger: ledger, epoch: "epoch", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        }
        let a = try await open(), b = try await open()
        var held: RebuildProvisionalRequestLock? = try await a.acquireRequestLock(requestID: "request")
        XCTAssertNotNil(held)
        do { _ = try await b.acquireRequestLock(requestID: "request"); XCTFail("simultaneous callback acquired the same stripe") }
        catch KernelError.busy {}
        let stripe = String(KernelEncoding.hash(Data("request".utf8)).prefix(2))
        let lockPath = directory.appendingPathComponent("kernel.sqlite.provisional-locks").appendingPathComponent(stripe)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", "import fcntl,os,sys; f=os.open(sys.argv[1],os.O_RDWR);\ntry: fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)\nexcept BlockingIOError: sys.exit(0)\nsys.exit(1)", lockPath.path]
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "another process must not enter the same callback")
        XCTAssertThrowsError(try held?.verify(requestID: "other"))
        try held?.verify(requestID: "request")
        held = nil
        let next = try await b.acquireRequestLock(requestID: "request")
        try next.verify(requestID: "request")
        try FileManager.default.moveItem(at: lockPath, to: lockPath.appendingPathExtension("retired"))
        try Data().write(to: lockPath)
        XCTAssertThrowsError(try next.verify(requestID: "request"))
    }
}
