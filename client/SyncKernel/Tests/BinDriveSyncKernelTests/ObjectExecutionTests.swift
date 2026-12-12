import XCTest
import SQLite3
import Darwin
@testable import BinDriveSyncKernel

final class ObjectExecutionTests: XCTestCase, @unchecked Sendable {
    func testOriginalDirectoryRequestReadsMovedAndDeletedHeadAfterRestart() async throws {
        let (ledger, url) = try store()
        let root = try await importItem(ledger, id: "root", path: "", parent: nil)
        let request = "__fp/fs/fileID(123)"
        let alias = "creation-request:" + request + ":directory"
        let missing = try await ledger.publishedDirectoryCreation(requestID: request, objectID: "dir")
        XCTAssertNil(missing)
        let create = KernelOperation(id: "mkdir", objectID: "dir", generation: "creation-request:dir",
            action: .createDirectory, parentID: "root", name: "A")
        _ = try await ledger.admitObjectMutation(create, clientID: "mac", requestAlias: alias,
            context: .init(relativePath: "A", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
        do {
            _ = try await ledger.publishedDirectoryCreation(requestID: request, objectID: "dir")
            XCTFail("An admitted create without a receipt must remain pending")
        } catch { XCTAssertEqual(error as? KernelError, .notReady) }
        var head = try await commit(ledger, operationID: "mkdir", before: root.receipt.object)
        var prior = "mkdir"
        for action: ReconciliationAction in [.moveRemote, .deleteRemote] {
            let op = KernelOperation(id: action.rawValue, objectID: "dir", generation: action.rawValue,
                action: action, parentID: "root", name: "B", expectedRemoteRevision: head.revision)
            _ = try await ledger.admitObjectMutation(op, clientID: "mac", requestAlias: op.id,
                context: .init(relativePath: "B", byteCount: 0, md5: nil), expectedCurrentOperationID: prior)
            head = try await commit(ledger, operationID: op.id, before: head)
            let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
            let answer = try await reopened.publishedDirectoryCreation(requestID: request, objectID: "dir")
            XCTAssertEqual(answer, head)
            prior = op.id
        }
    }

    func testRepeatedRenameWithSameContentKeepsDistinctDurableIntents() async throws {
        let (store, url) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        _ = try await importItem(store, id: "file", path: "A", parent: root, file: true)
        var keys = Set<String>()
        for (index, name) in ["B", "A", "B", "A"].enumerated() {
            let value = try await store.objectVersion("file")
            let original = try XCTUnwrap(value)
            // Content does not change across renames; metadata does.
            let token = original.record.observation.sha256
            let metadata = index == 0 ? nil : "lagging-system-metadata"
            let baseKey = try KernelNativeChange.requestKey(nativeID: "file", baseToken: token, action: "modify", parentID: "root", name: name, sha256: nil, metadataToken: metadata)
            let predecessor = try await store.nativeModificationPredecessor(nativeID: "file", baseKey: baseKey)
            let key = try KernelNativeChange.requestKey(nativeID: "file", baseToken: token, action: "modify", parentID: "root", name: name, sha256: nil, metadataToken: metadata, predecessorOperationID: predecessor)
            XCTAssertTrue(keys.insert(key).inserted)
            let change = KernelNativeChange(id: "rename-\(index)", key: key, baseToken: token, action: "modify", generation: "g\(index)", rootIdentity: "native-root", original: original, parentID: "root", name: name, relativePath: name, payloadID: nil, metadataToken: metadata, predecessorOperationID: predecessor)
            try await store.prepareNativeChange(change)
            // An unfinished legacy request remains available across upgrade.
            let pending = try await store.nativeChange(key: key, unfinishedOnly: true)
            XCTAssertEqual(pending, change)
            let operation = KernelOperation(id: change.moveID, objectID: "file", generation: change.generation, action: .moveRemote, parentID: "root", name: name, expectedRemoteRevision: original.record.revision)
            _ = try await store.admitObjectMutation(operation, clientID: "mac", requestAlias: key, context: .init(relativePath: name, byteCount: 6, md5: original.record.observation.md5), expectedCurrentOperationID: original.operationID)
            let record = try await commit(store, operationID: operation.id, before: original.record)
            try await store.completeNativeChange(change)
            let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
            let recovered = try await reopened.nativeChange(key: key)
            let unfinished = try await reopened.nativeChange(key: key, unfinishedOnly: true)
            XCTAssertEqual(recovered, change); XCTAssertNil(unfinished)
            let replayPredecessor = try await reopened.nativeModificationPredecessor(nativeID: "file", baseKey: baseKey)
            XCTAssertEqual(replayPredecessor, predecessor)
            XCTAssertEqual(record.observation.sha256, token)
            XCTAssertEqual(record.native_id, "file")
        }
    }

    func testProvisionalLocalCreateAtomicallyOwnsSourceAndStaysHeld() async throws {
        let (ledger, url) = try store()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.deletingLastPathComponent().path)
        let root = try await importItem(ledger, id: "root", path: "", parent: nil)
        let hash = String(repeating: "a", count: 64)
        let journal = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "native-root", backingSHA256: hash, planSHA256: hash)
        let lock = try await journal.acquireRequestLock(requestID: "request")
        let slot = try await journal.reserveCapture(requestID: "request", byteCount: 6, availableBytes: 1000, freeSpaceFloor: 10, windowBytes: 100, lock: lock)
        let payload = KernelNativePayload(id: slot.captureName, requestID: "request", captureID: slot.captureName,
                                          sha256: hash, md5: String(repeating: "b", count: 32), byteCount: 6)
        try await ledger.retainNativePayload(payload)
        _ = try await journal.attachCapture(requestID: "request", payload: payload, lock: lock)
        let reserved = try await journal.reserve(requestID: "request", parentID: "provider-root", name: "file.txt", body: .protectedFile,
                                                  protectedPayload: payload, template: Data("template".utf8), lock: lock)
        let identity = "dev=1;ino=3;birth=4.5"
        let observed = RebuildProvisionalObservation(nativeID: reserved.provisionalID, parentNativeID: "provider-root", path: "file.txt",
            rootIdentity: "native-root", localIdentity: identity, generation: "g")
        try await journal.observe(requestID: "request", observation: observed)
        try await journal.preparePresentation(requestID: "request", contentVersion: RebuildProvisionalStore.contentVersion(for: reserved),
                                              metadataVersion: Data(repeating: 1, count: 32))
        let local = LocalInventoryResult(path: "file.txt", status: "present", rootIdentity: "native-root", identity: identity,
                                         generation: "g", kind: .file, presence: .materialized, size: 6)
        let empty = NASDirectoryManifest(path: "", directory: root.receipt.object.observation, entries: [], snapshot: "")
        let manifest = NASDirectoryManifest(path: "", directory: empty.directory, entries: [], snapshot: try empty.digest())
        let second = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let results = try await withThrowingTaskGroup(of: RebuildProvisionalLocalCreation.self, returning: [RebuildProvisionalLocalCreation].self) { group in
            for store in [ledger, second] {
                group.addTask {
                    try await store.prepareProvisionalLocalCreation(contextID: journal.contextID, reservation: reserved,
                        observation: observed, local: local, canonicalParentID: "root", providerRootID: "provider-root",
                        canonicalRootID: "root", clientID: "mac", manifest: manifest, lock: lock)
                }
            }
            var values: [RebuildProvisionalLocalCreation] = []; for try await value in group { values.append(value) }; return values
        }
        XCTAssertEqual(results.count, 2)
        let proof = try XCTUnwrap(results.first)
        XCTAssertTrue(results.allSatisfy { $0 == proof })
        let owner = try await ledger.nativeIdentityOwner(rootIdentity: "native-root", localIdentity: identity)
        XCTAssertEqual(owner, reserved.provisionalID)
        let op = try await ledger.operation(proof.operationID)
        XCTAssertEqual(op?.objectID, reserved.provisionalID)
        let request = try await ledger.boundObjectMutation(operationID: proof.operationID)
        XCTAssertEqual(request?.native_id, reserved.provisionalID)
        XCTAssertEqual(request?.parent, root.receipt.object.id)
        let claim = try await ledger.claim(owner: "test", operationID: proof.operationID)
        XCTAssertNil(claim, "the create must remain held until live send and projection are wired")
    }

    func testDirectoryBindingSurvivesChildMetadataChangeButNotIdentityChange() async throws {
        let (ledger, url) = try store()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.deletingLastPathComponent().path)
        let root = try await importItem(ledger, id: "root", path: "", parent: nil)
        let remote = try await importItem(ledger, id: "folder", path: "folder", parent: root, physicalID: String(repeating: "c", count: 64))
        let identity = "dev=1;ino=9;birth=3.4", hash = String(repeating: "a", count: 64)
        try await ledger.bindNativeIdentity(.init(rootIdentity: "native-root", localIdentity: identity, nativeID: "folder"))
        let journal = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "native-root", backingSHA256: hash, planSHA256: hash)
        let lock = try await journal.acquireRequestLock(requestID: "directory")
        let reserved = try await journal.reserve(requestID: "directory", parentID: "provider-root", name: "folder", body: .directory,
                                                  protectedPayload: nil, template: Data("folder".utf8), lock: lock)
        try await journal.observe(requestID: "directory", observation: .init(nativeID: reserved.provisionalID, parentNativeID: "provider-root",
            path: "folder", rootIdentity: "native-root", localIdentity: identity, generation: identity))
        let replacement = LocalInventoryResult(path: "folder", status: "present", rootIdentity: "native-root", identity: "dev=1;ino=10;birth=3.4",
                                               generation: "changed", kind: .directory, presence: .materialized, size: 0)
        do {
            _ = try await journal.bindExisting(requestID: "directory", canonicalID: "folder", clientID: "mac", currentLocal: replacement,
                observedRemote: remote.receipt.object, observedPhysical: remote.receipt.object.observation,
                providerRootID: "provider-root", canonicalRootID: "root", lock: lock)
            XCTFail("a replacement directory cannot claim the original identity")
        } catch KernelError.conflict {}
        let sameDirectory = LocalInventoryResult(path: "folder", status: "present", rootIdentity: "native-root", identity: identity,
                                                 generation: "changed-by-new-child", kind: .directory, presence: .materialized, size: 0)
        let binding = try await journal.bindExisting(requestID: "directory", canonicalID: "folder", clientID: "mac", currentLocal: sameDirectory,
            observedRemote: remote.receipt.object, observedPhysical: remote.receipt.object.observation,
            providerRootID: "provider-root", canonicalRootID: "root", lock: lock)
        XCTAssertEqual(binding.canonicalID, "folder")
    }

    func testObservationCandidatesRequirePreparedResponseAndPageByProviderID() async throws {
        let (ledger, url) = try store()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.deletingLastPathComponent().path)
        let hash = String(repeating: "a", count: 64)
        let journal = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        var candidates: [RebuildProvisionalReservation] = []
        for request in ["one", "two", "three"] {
            let lock = try await journal.acquireRequestLock(requestID: request)
            let value = try await journal.reserve(requestID: request, parentID: "parent", name: request, body: .dataless,
                                                  protectedPayload: nil, template: Data(request.utf8), lock: lock)
            if request != "three" {
                try await journal.preparePresentation(requestID: request, contentVersion: RebuildProvisionalStore.contentVersion(for: value),
                                                      metadataVersion: Data(repeating: 1, count: 32))
                candidates.append(value)
            }
        }
        candidates.sort { $0.provisionalID < $1.provisionalID }
        let first = try await journal.reservationsNeedingObservation(limit: 1)
        XCTAssertEqual(first, [candidates[0]])
        let second = try await journal.reservationsNeedingObservation(afterID: first[0].provisionalID, limit: 1)
        XCTAssertEqual(second, [candidates[1]])
        try await journal.observe(requestID: first[0].requestID, observation: .init(nativeID: first[0].provisionalID,
            parentNativeID: "parent", path: first[0].name, rootIdentity: "root", localIdentity: "local", generation: "generation"))
        let remaining = try await journal.reservationsNeedingObservation()
        XCTAssertEqual(remaining, second)
        let forBinding = try await journal.observedReservationsNeedingBinding()
        XCTAssertEqual(forBinding, first)
        let otherEpoch = try await RebuildProvisionalStore(ledger: ledger, epoch: "other", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let otherCandidates = try await otherEpoch.reservationsNeedingObservation()
        XCTAssertTrue(otherCandidates.isEmpty)
    }

    func testCaptureRetirementFencesNewWorkAndAllowsSafeReplayAfterRelease() async throws {
        let (ledger, url) = try store()
        let directory = url.deletingLastPathComponent(), captures = directory.appendingPathComponent("Captures")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let root = try await importItem(ledger, id: "root", path: "", parent: nil)
        let original = try await importItem(ledger, id: "original", path: "file.txt", parent: root, file: true, physicalID: String(repeating: "c", count: 64))
        let identity = "dev=1;ino=2;birth=3.4", hash = String(repeating: "e", count: 64)
        try await ledger.bindNativeIdentity(.init(rootIdentity: "native-root", localIdentity: identity, nativeID: "original"))
        let journal = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "native-root", backingSHA256: hash, planSHA256: hash)
        let lock = try await journal.acquireRequestLock(requestID: "request")
        let slot = try await journal.reserveCapture(requestID: "request", byteCount: 6, availableBytes: 1000, freeSpaceFloor: 10, windowBytes: 100, lock: lock)
        let payload = KernelNativePayload(id: slot.captureName, requestID: "request", captureID: slot.captureName,
            sha256: original.receipt.object.observation.sha256, md5: original.receipt.object.observation.md5, byteCount: 6)
        try await ledger.retainNativePayload(payload)
        _ = try await journal.attachCapture(requestID: "request", payload: payload, lock: lock)
        let reserved = try await journal.reserve(requestID: "request", parentID: "provider-root", name: "file.txt", body: .protectedFile,
                                                  protectedPayload: payload, template: Data("template".utf8), lock: lock)
        let system = RebuildProvisionalObservation(nativeID: reserved.provisionalID, parentNativeID: "provider-root", path: "file.txt",
            rootIdentity: "native-root", localIdentity: identity, generation: "generation")
        try await journal.observe(requestID: "request", observation: system)
        let local = LocalInventoryResult(path: "file.txt", status: "present", rootIdentity: "native-root", identity: identity,
                                         generation: "generation", kind: .file, presence: .materialized, size: 6)
        let candidatesBeforeBinding = try await journal.observedReservationsNeedingBinding()
        XCTAssertEqual(candidatesBeforeBinding, [reserved])
        _ = try await journal.bindExisting(requestID: "request", canonicalID: "original", clientID: "mac", currentLocal: local,
            observedRemote: original.receipt.object, observedPhysical: original.receipt.object.observation,
            providerRootID: "provider-root", canonicalRootID: "root", lock: lock)
        let candidatesAfterBinding = try await journal.observedReservationsNeedingBinding()
        XCTAssertTrue(candidatesAfterBinding.isEmpty)
        let content = RebuildProvisionalStore.contentVersion(for: reserved), metadata = Data(repeating: 8, count: 32)
        try await journal.preparePresentation(requestID: "request", contentVersion: content, metadataVersion: metadata)
        let retirementCandidates = try await journal.captureRetirementCandidates()
        XCTAssertEqual(retirementCandidates, [.init(captureName: slot.captureName, providerID: reserved.provisionalID,
                                                     contentVersion: content, metadataVersion: metadata)])
        let bodyURL = captures.appendingPathComponent(slot.captureName), sidecarURL = captures.appendingPathComponent(slot.captureName + ".json")
        try Data("abcdef".utf8).write(to: bodyURL); try Data("sidecar".utf8).write(to: sidecarURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: bodyURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sidecarURL.path)
        func file(_ url: URL) throws -> RebuildCaptureFileIdentity {
            var value = stat()
            guard lstat(url.path, &value) == 0 else { throw CocoaError(.fileReadUnknown) }
            return .init(device: UInt64(bitPattern: Int64(value.st_dev)), inode: value.st_ino, links: UInt64(value.st_nlink), uid: value.st_uid,
                         mode: UInt32(value.st_mode), size: Int64(value.st_size), mtimeSeconds: Int64(value.st_mtimespec.tv_sec),
                         mtimeNanoseconds: Int64(value.st_mtimespec.tv_nsec), ctimeSeconds: Int64(value.st_ctimespec.tv_sec),
                         ctimeNanoseconds: Int64(value.st_ctimespec.tv_nsec), birthSeconds: Int64(value.st_birthtimespec.tv_sec),
                         birthNanoseconds: Int64(value.st_birthtimespec.tv_nsec))
        }
        let dirIdentity = try file(captures), bodyIdentity = try file(bodyURL), sidecarIdentity = try file(sidecarURL)
        let wrongLocal = LocalInventoryResult(path: "file.txt", status: "present", rootIdentity: "native-root", identity: identity,
                                              generation: "generation", kind: .file, presence: .placeholder, size: 6)
        do {
            _ = try await journal.prepareCaptureRetirement(requestID: "request", payload: payload, directory: dirIdentity, body: bodyIdentity,
                sidecar: sidecarIdentity, contentVersion: content, metadataVersion: metadata, observedDomainID: "domain", currentSystem: system,
                currentLocal: wrongLocal, currentRemote: original.receipt.object, currentPhysical: original.receipt.object.observation, lock: lock)
            XCTFail("a dataless source cannot justify capture retirement")
        } catch KernelError.conflict {}
        let proof = try await journal.prepareCaptureRetirement(requestID: "request", payload: payload, directory: dirIdentity, body: bodyIdentity,
            sidecar: sidecarIdentity, contentVersion: content, metadataVersion: metadata, observedDomainID: "domain", currentSystem: system,
            currentLocal: local, currentRemote: original.receipt.object, currentPhysical: original.receipt.object.observation, lock: lock)
        let afterPreparation = try await journal.captureRetirementCandidates()
        XCTAssertTrue(afterPreparation.isEmpty)
        let operation = KernelOperation(id: "late-op", objectID: "other", generation: "g", action: .uploadNew, parentID: "root", name: "other",
                                        contentSHA256: payload.sha256, captureID: payload.captureID)
        do { _ = try await ledger.enqueue(operation, requestAlias: "late"); XCTFail("retirement must fence later operations") }
        catch {}
        let premature = try await journal.completeCaptureRetirement(captureName: slot.captureName, lock: lock)
        XCTAssertFalse(premature)
        let reopened = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "native-root", backingSHA256: hash, planSHA256: hash)
        let pending = try await reopened.pendingCaptureRetirements()
        XCTAssertEqual(pending, [proof])
        try await reopened.withCaptureRetirementFence(captureName: slot.captureName, lock: lock) { value in
            XCTAssertEqual(value, proof)
            try FileManager.default.removeItem(at: bodyURL)
            try FileManager.default.removeItem(at: sidecarURL)
        }
        let completed = try await reopened.completeCaptureRetirement(captureName: slot.captureName, lock: lock)
        XCTAssertTrue(completed)
        let retired = try await reopened.hasCompletedRetirement(payloadID: payload.id, requestID: "request")
        XCTAssertTrue(retired)
        let next = try await reopened.reserveCapture(requestID: "request", byteCount: 6, availableBytes: 1000, freeSpaceFloor: 10, windowBytes: 100, lock: lock)
        XCTAssertEqual(next.attempt, 1)
        XCTAssertNotEqual(next.captureName, slot.captureName)
        let retryPayload = KernelNativePayload(id: next.captureName, requestID: "request", captureID: next.captureName,
            sha256: payload.sha256, md5: payload.md5, byteCount: payload.byteCount)
        try await ledger.retainNativePayload(retryPayload)
        _ = try await reopened.attachCapture(requestID: "request", payload: retryPayload, lock: lock)
        let replay = try await reopened.reserve(requestID: "request", parentID: "provider-root", name: "file.txt", body: .protectedFile,
                                                protectedPayload: retryPayload, template: Data("template".utf8), lock: lock)
        XCTAssertEqual(replay, reserved)
    }

    func testProviderBindingHoldsIdentityWithoutBirthEvidence() async throws {
        let (ledger, url) = try store()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.deletingLastPathComponent().path)
        let root = try await importItem(ledger, id: "root", path: "", parent: nil)
        let original = try await importItem(ledger, id: "original", path: "file.txt", parent: root, file: true, physicalID: String(repeating: "c", count: 64))
        let identity = "dev=1;ino=2;birth=0.0"
        try await ledger.bindNativeIdentity(.init(rootIdentity: "native-root", localIdentity: identity, nativeID: "original"))
        let hash = String(repeating: "e", count: 64)
        let store = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "native-root", backingSHA256: hash, planSHA256: hash)
        let lock = try await store.acquireRequestLock(requestID: "request")
        let pending = try await store.reserve(requestID: "request", parentID: "root", name: "file.txt", body: .dataless,
                                              protectedPayload: nil, template: Data("template".utf8), lock: lock)
        try await store.observe(requestID: "request", observation: .init(nativeID: pending.provisionalID, parentNativeID: "root",
            path: "file.txt", rootIdentity: "native-root", localIdentity: identity, generation: "generation"))
        let current = LocalInventoryResult(path: "file.txt", status: "present", rootIdentity: "native-root", identity: identity,
                                           generation: "generation", kind: .file, presence: .placeholder, size: 6)
        do {
            _ = try await store.bindExisting(requestID: "request", canonicalID: "original", clientID: "mac", currentLocal: current,
                                             observedRemote: original.receipt.object, observedPhysical: original.receipt.object.observation, providerRootID: "root", canonicalRootID: "root", lock: lock)
            XCTFail("a reusable inode without birth evidence cannot prove ownership")
        } catch KernelError.conflict {}
    }

    func testProviderBindingDoesNotAdoptDifferentLocalBody() async throws {
        let (ledger, url) = try store()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.deletingLastPathComponent().path)
        let root = try await importItem(ledger, id: "root", path: "", parent: nil)
        let original = try await importItem(ledger, id: "original", path: "file.txt", parent: root, file: true, physicalID: String(repeating: "c", count: 64))
        try await ledger.bindNativeIdentity(.init(rootIdentity: "native-root", localIdentity: "dev=1;ino=2;birth=3.4", nativeID: "original"))
        let hash = String(repeating: "e", count: 64)
        let store = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "native-root", backingSHA256: hash, planSHA256: hash)
        let lock = try await store.acquireRequestLock(requestID: "request")
        let payload = KernelNativePayload(id: "body", requestID: "request", captureID: "body", sha256: hash,
                                          md5: String(repeating: "b", count: 32), byteCount: 6)
        try await ledger.retainNativePayload(payload)
        let pending = try await store.reserve(requestID: "request", parentID: "root", name: "file.txt", body: .protectedFile,
                                              protectedPayload: payload, template: Data("template".utf8), lock: lock)
        try await store.observe(requestID: "request", observation: .init(nativeID: pending.provisionalID, parentNativeID: "root",
            path: "file.txt", rootIdentity: "native-root", localIdentity: "dev=1;ino=2;birth=3.4", generation: "generation"))
        let current = LocalInventoryResult(path: "file.txt", status: "present", rootIdentity: "native-root", identity: "dev=1;ino=2;birth=3.4",
                                           generation: "generation", kind: .file, presence: .materialized, size: 6)
        do {
            _ = try await store.bindExisting(requestID: "request", canonicalID: "original", clientID: "mac", currentLocal: current,
                                             observedRemote: original.receipt.object, observedPhysical: original.receipt.object.observation, providerRootID: "root", canonicalRootID: "root", lock: lock)
            XCTFail("different bodies must not be silently joined")
        } catch KernelError.conflict {}
        let retained = try await ledger.nativePayload("body")
        let absent = try await store.existingBinding(providerID: pending.provisionalID)
        XCTAssertEqual(retained, payload)
        XCTAssertNil(absent)
    }

    func testProvisionalProviderIDCanBindExistingRemoteOnlyWithPriorPhysicalOwnership() async throws {
        let (ledger, url) = try store()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.deletingLastPathComponent().path)
        let root = try await importItem(ledger, id: "root", path: "", parent: nil)
        let original = try await importItem(ledger, id: "original", path: "file.txt", parent: root, file: true, physicalID: String(repeating: "c", count: 64))
        let hash = String(repeating: "e", count: 64)
        func open() async throws -> RebuildProvisionalStore {
            try await .init(ledger: ledger, epoch: "epoch", rootIdentity: "native-root", backingSHA256: hash, planSHA256: hash)
        }
        let store = try await open()
        let lock = try await store.acquireRequestLock(requestID: "request")
        let pending = try await store.reserve(requestID: "request", parentID: "provider-root", name: "file.txt", body: .dataless,
                                              protectedPayload: nil, template: Data("template".utf8), lock: lock)
        try await store.observe(requestID: "request", observation: .init(nativeID: pending.provisionalID, parentNativeID: "provider-root",
            path: "file.txt", rootIdentity: "native-root", localIdentity: "dev=1;ino=2;birth=3.4", generation: "generation"))
        let current = LocalInventoryResult(path: "file.txt", status: "present", rootIdentity: "native-root", identity: "dev=1;ino=2;birth=3.4",
                                           generation: "generation", kind: .file, presence: .placeholder, size: 6)
        do {
            _ = try await store.bindExisting(requestID: "request", canonicalID: "original", clientID: "mac", currentLocal: current,
                                             observedRemote: original.receipt.object, observedPhysical: original.receipt.object.observation, providerRootID: "provider-root", canonicalRootID: "root", lock: lock)
            XCTFail("same path and bytes do not prove ownership")
        } catch KernelError.conflict {}
        try await ledger.bindNativeIdentity(.init(rootIdentity: "native-root", localIdentity: "dev=1;ino=2;birth=3.4", nativeID: "original"))
        let changedLocal = LocalInventoryResult(path: "file.txt", status: "present", rootIdentity: "native-root", identity: "dev=1;ino=2;birth=3.4",
                                                generation: "new-generation", kind: .file, presence: .placeholder, size: 6)
        do {
            _ = try await store.bindExisting(requestID: "request", canonicalID: "original", clientID: "mac", currentLocal: changedLocal,
                                             observedRemote: original.receipt.object, observedPhysical: original.receipt.object.observation, providerRootID: "provider-root", canonicalRootID: "root", lock: lock)
            XCTFail("a changed local generation cannot be bound")
        } catch KernelError.conflict {}
        let physical = original.receipt.object.observation
        let changedPhysical = NASObjectObservation(path: physical.path, kind: physical.kind, device: physical.device, inode: physical.inode,
            size: physical.size, mtime_ns: physical.mtime_ns, ctime_ns: physical.ctime_ns + 1, sha256: physical.sha256,
            md5: physical.md5, physical_id: physical.physical_id)
        do {
            _ = try await store.bindExisting(requestID: "request", canonicalID: "original", clientID: "mac", currentLocal: current,
                                             observedRemote: original.receipt.object, observedPhysical: changedPhysical, providerRootID: "provider-root", canonicalRootID: "root", lock: lock)
            XCTFail("a changed NAS physical version cannot be bound")
        } catch KernelError.conflict {}
        do {
            _ = try await store.bindExisting(requestID: "request", canonicalID: "original", clientID: "mac",
                currentLocal: current, observedRemote: original.receipt.object.relocating(path: "file.txt", revision: String(repeating: "f", count: 64)),
                observedPhysical: original.receipt.object.observation, providerRootID: "provider-root", canonicalRootID: "root", lock: lock)
            XCTFail("a changed remote version cannot be bound")
        } catch KernelError.conflict {}
        do {
            _ = try await store.bindExisting(requestID: "request", canonicalID: "original", clientID: "mac", currentLocal: current,
                                             observedRemote: original.receipt.object, observedPhysical: original.receipt.object.observation,
                                             providerRootID: "wrong-root", canonicalRootID: "root", lock: lock)
            XCTFail("an unverified provider root cannot be treated as the canonical root")
        } catch KernelError.conflict {}
        let binding = try await store.bindExisting(requestID: "request", canonicalID: "original", clientID: "mac", currentLocal: current,
                                                  observedRemote: original.receipt.object, observedPhysical: original.receipt.object.observation, providerRootID: "provider-root", canonicalRootID: "root", lock: lock)
        XCTAssertEqual(binding.providerID, pending.provisionalID)
        XCTAssertEqual(binding.canonicalID, "original")
        let contentVersion = RebuildProvisionalStore.contentVersion(for: pending)
        let metadataVersion = Data(repeating: 7, count: 32)
        try await store.preparePresentation(requestID: "request", contentVersion: contentVersion, metadataVersion: metadataVersion)
        try await store.preparePresentation(requestID: "request", contentVersion: contentVersion, metadataVersion: metadataVersion)
        do {
            try await store.preparePresentation(requestID: "request", contentVersion: Data(repeating: 3, count: 32), metadataVersion: metadataVersion)
            XCTFail("another body's content version cannot be prepared")
        } catch KernelError.conflict {}
        let reopened = try await open()
        let read = try await reopened.existingBinding(providerID: pending.provisionalID)
        XCTAssertEqual(read, binding)
        let reverse = try await reopened.existingBinding(canonicalID: "original")
        XCTAssertEqual(reverse, binding)
        let system = RebuildProvisionalObservation(nativeID: pending.provisionalID, parentNativeID: "provider-root", path: "file.txt",
            rootIdentity: "native-root", localIdentity: "dev=1;ino=2;birth=3.4", generation: "edited-generation")
        let base = try await reopened.unchangedBaseline(providerID: pending.provisionalID, contentVersion: contentVersion,
            metadataVersion: metadataVersion, observedDomainID: "domain", currentSystem: system, currentRemote: original.receipt.object,
            currentPhysical: original.receipt.object.observation)
        XCTAssertEqual(base, binding)
        let unprepared = try await reopened.unchangedBaseline(providerID: pending.provisionalID, contentVersion: contentVersion,
            metadataVersion: Data(repeating: 8, count: 32), observedDomainID: "domain", currentSystem: system, currentRemote: original.receipt.object,
            currentPhysical: original.receipt.object.observation)
        XCTAssertNil(unprepared)
        let changed = try await reopened.unchangedBaseline(providerID: pending.provisionalID, contentVersion: contentVersion,
            metadataVersion: metadataVersion, observedDomainID: "domain", currentSystem: system, currentRemote: original.receipt.object,
            currentPhysical: changedPhysical)
        XCTAssertNil(changed)
        let advanced = original.receipt.object.relocating(path: "file.txt", revision: String(repeating: "f", count: 64))
        let stale = try await reopened.unchangedBaseline(providerID: pending.provisionalID, contentVersion: contentVersion,
            metadataVersion: metadataVersion, observedDomainID: "domain", currentSystem: system, currentRemote: advanced, currentPhysical: advanced.observation)
        XCTAssertNil(stale)
        let differentSource = RebuildProvisionalObservation(nativeID: pending.provisionalID, parentNativeID: "provider-root", path: "file.txt",
            rootIdentity: "native-root", localIdentity: "dev=1;ino=9;birth=3.4", generation: "edited-generation")
        let wrongSource = try await reopened.unchangedBaseline(providerID: pending.provisionalID, contentVersion: contentVersion,
            metadataVersion: metadataVersion, observedDomainID: "domain", currentSystem: differentSource, currentRemote: original.receipt.object,
            currentPhysical: original.receipt.object.observation)
        XCTAssertNil(wrongSource)
        let wrongDomain = try await reopened.unchangedBaseline(providerID: pending.provisionalID, contentVersion: contentVersion,
            metadataVersion: metadataVersion, observedDomainID: "other-domain", currentSystem: system, currentRemote: original.receipt.object,
            currentPhysical: original.receipt.object.observation)
        XCTAssertNil(wrongDomain)
        let otherLock = try await reopened.acquireRequestLock(requestID: "other")
        do {
            _ = try await reopened.bindExisting(requestID: "request", canonicalID: "original", clientID: "mac", currentLocal: current,
                                                observedRemote: original.receipt.object, observedPhysical: original.receipt.object.observation,
                                                providerRootID: "provider-root", canonicalRootID: "root", lock: otherLock)
            XCTFail("a different request lock cannot authorize the binding")
        } catch KernelError.conflict {}
        let other = try await reopened.reserve(requestID: "other", parentID: "provider-root", name: "other.txt", body: .dataless,
                                                protectedPayload: nil, template: Data("other".utf8), lock: otherLock)
        do {
            try await reopened.observe(requestID: "other", observation: .init(nativeID: other.provisionalID, parentNativeID: "provider-root",
                path: "other.txt", rootIdentity: "native-root", localIdentity: "dev=1;ino=2;birth=3.4", generation: "other-generation"))
            XCTFail("duplicate local identity must remain fenced")
        } catch KernelError.conflict {}
        do { _ = try await reopened.existingBinding(providerID: pending.provisionalID); XCTFail("a later dispute must fence a binding") }
        catch KernelError.conflict {}
        do {
            _ = try await reopened.unchangedBaseline(providerID: pending.provisionalID, contentVersion: contentVersion,
                metadataVersion: metadataVersion, observedDomainID: "domain", currentSystem: system, currentRemote: original.receipt.object,
                currentPhysical: original.receipt.object.observation)
            XCTFail("a disputed identity cannot provide a version bridge")
        } catch KernelError.conflict {}
    }

    func testConflictNamesAreStableDistinctAndFitFilesystemLimit() throws {
        let a = try RebuildConflictName.make(originalName: "报告.json", scope: "scope", requestID: "request-a")
        let b = try RebuildConflictName.make(originalName: "报告.json", scope: "scope", requestID: "request-b")
        XCTAssertEqual(a, try RebuildConflictName.make(originalName: "报告.json", scope: "scope", requestID: "request-a"))
        XCTAssertNotEqual(a, b); XCTAssertTrue(a.hasSuffix(".json")); XCTAssertTrue(a.contains("本机冲突"))
        let long = try RebuildConflictName.make(originalName: String(repeating: "长", count: 150) + ".txt", scope: "scope", requestID: "request")
        XCTAssertLessThanOrEqual(long.utf8.count, 255); XCTAssertTrue(long.hasSuffix(".txt"))
        XCTAssertThrowsError(try RebuildConflictName.make(originalName: "../bad", scope: "scope", requestID: "request"))
    }

    func testSuccessorAliasSurvivesRestartAndOnlyMatchesOriginalGeneration() async throws {
        let (ledger, url) = try store()
        let root = try await importItem(ledger, id: "root", path: "", parent: nil)
        let body = KernelNativePayload(id: "payload", requestID: "request", captureID: "capture",
            sha256: String(repeating: "a", count: 64), md5: String(repeating: "b", count: 32), byteCount: 7)
        try await ledger.retainNativePayload(body)
        let op = KernelOperation(id: "create-new", objectID: "new", generation: "callback", action: .uploadNew,
            parentID: "root", name: "final", contentSHA256: body.sha256, captureID: body.captureID)
        func alias(_ prior: String, _ path: String, _ generation: String) throws -> String {
            try SyncKernelStore.successorAlias(prior: prior, root: "root-identity", path: path, generation: generation)
        }
        let key = try alias("old", "final", "g1")
        _ = try await ledger.admitObjectMutation(op, clientID: "mac", requestAlias: key, payloadID: body.id,
            context: .init(relativePath: "final", byteCount: 7, md5: body.md5), expectedCurrentOperationID: nil)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: false)
        let waiting = try await reopened.successorCreation(alias: key)
        let waitingState = try await reopened.objectState("new")
        XCTAssertEqual(waiting?.id, op.id)
        XCTAssertEqual(waitingState?.remoteConfirmed, false)
        _ = try await commit(reopened, operationID: op.id, before: root.receipt.object)
        let accepted = try await reopened.objectMutationReceipt(operationID: op.id)
        XCTAssertEqual(accepted?.object.observation.sha256, body.sha256)
        for other in try [alias("other", "final", "g1"), alias("old", "renamed", "g1"), alias("old", "final", "g2")] {
            let result = try await reopened.successorCreation(alias: other)
            XCTAssertNil(result)
        }
    }

    func testRebuildConflictAdmissionRequiresNativeBodyAndCurrentOriginal() async throws {
        let (ledger, url) = try store()
        let root = try await importItem(ledger, id: "root", path: "", parent: nil)
        let original = try await importItem(ledger, id: "original", path: "file.txt", parent: root, file: true)
        let name = try RebuildConflictName.make(originalName: "file.txt", scope: "scope", requestID: "finder-request")
        let payload = KernelNativePayload(id: "callback", requestID: "finder-request", captureID: "capture",
            sha256: String(repeating: "c", count: 64), md5: String(repeating: "d", count: 32), byteCount: 7)
        try await ledger.retainNativePayload(payload)
        let proof = RebuildConflictContext(epoch: "epoch", planSHA256: String(repeating: "e", count: 64), rootIdentity: "native-root",
            localIdentity: "local-inode", localGeneration: "generation", sourcePath: "file.txt", requestID: "finder-request",
            originalObjectID: "original", originalRevision: original.receipt.object.revision)
        let context = KernelPublicationContext(relativePath: name, byteCount: 7, md5: payload.md5, rebuildConflict: proof)
        let operation = KernelOperation(id: "rebuild-conflict-op", objectID: "conflict", generation: "generation", action: .uploadNew,
            parentID: "root", name: name, contentSHA256: payload.sha256, captureID: payload.captureID)
        let binding = KernelNativeIdentityBinding(rootIdentity: "native-root", localIdentity: "local-inode", nativeID: "conflict")
        let wrong = RebuildConflictContext(epoch: proof.epoch, planSHA256: proof.planSHA256, rootIdentity: proof.rootIdentity,
            localIdentity: proof.localIdentity, localGeneration: proof.localGeneration, sourcePath: proof.sourcePath, requestID: "wrong-request",
            originalObjectID: proof.originalObjectID, originalRevision: proof.originalRevision)
        do {
            _ = try await ledger.admitObjectMutation(operation, clientID: "mac", requestAlias: "conflict-request", payloadID: payload.id,
                context: .init(relativePath: name, byteCount: 7, md5: payload.md5, rebuildConflict: wrong), expectedCurrentOperationID: nil, nativeIdentity: binding)
            XCTFail("wrong callback accepted")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let stale = RebuildConflictContext(epoch: proof.epoch, planSHA256: proof.planSHA256, rootIdentity: proof.rootIdentity,
            localIdentity: proof.localIdentity, localGeneration: proof.localGeneration, sourcePath: proof.sourcePath, requestID: proof.requestID,
            originalObjectID: proof.originalObjectID, originalRevision: String(repeating: "f", count: 64))
        do {
            _ = try await ledger.admitObjectMutation(operation, clientID: "mac", requestAlias: "conflict-request", payloadID: payload.id,
                context: .init(relativePath: name, byteCount: 7, md5: payload.md5, rebuildConflict: stale), expectedCurrentOperationID: nil, nativeIdentity: binding)
            XCTFail("stale original accepted")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let sameSHA = KernelNativePayload(id: "same-sha", requestID: "finder-request", captureID: "same-sha-capture",
            sha256: original.receipt.object.observation.sha256, md5: payload.md5, byteCount: payload.byteCount)
        try await ledger.retainNativePayload(sameSHA)
        let sameOperation = KernelOperation(id: operation.id, objectID: operation.objectID, generation: operation.generation, action: .uploadNew,
            parentID: operation.parentID, name: operation.name, contentSHA256: sameSHA.sha256, captureID: sameSHA.captureID)
        do {
            _ = try await ledger.admitObjectMutation(sameOperation, clientID: "mac", requestAlias: "conflict-request", payloadID: sameSHA.id,
                context: context, expectedCurrentOperationID: nil, nativeIdentity: binding)
            XCTFail("equal SHA admitted as a different body")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let previous = try JSONDecoder().decode(KernelPublicationContext.self,
            from: Data("{\"relativePath\":\"legacy\",\"byteCount\":0,\"md5\":null}".utf8))
        XCTAssertNil(previous.rebuildConflict, "existing publication records must remain readable")
        let id = try await ledger.admitObjectMutation(operation, clientID: "mac", requestAlias: "conflict-request", payloadID: payload.id,
            context: context, expectedCurrentOperationID: nil, nativeIdentity: binding)
        XCTAssertEqual(id, operation.id)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let saved = try await reopened.publicationContext(operationID: id)
        let unchanged = try await reopened.objectVersion("original")
        XCTAssertEqual(saved, context); XCTAssertEqual(unchanged?.record, original.receipt.object)
        let replay = try await reopened.admitObjectMutation(operation, clientID: "mac", requestAlias: "conflict-request", payloadID: payload.id,
            context: context, expectedCurrentOperationID: nil, nativeIdentity: binding)
        XCTAssertEqual(replay, id)
        let initialValue = try await reopened.claim(owner: "worker", operationID: id)
        let initial = try XCTUnwrap(initialValue)
        try await reopened.requestFailed(initial)
        try await reopened.deferRetry(operationID: id, waitingForSourceIdentity: true)
        let wrongWake = try await reopened.claimForObservedSourceCallback(owner: "worker", operationID: id, requestID: "wrong",
            rootIdentity: "native-root", localIdentity: "local-inode")
        XCTAssertNil(wrongWake)
        let wakeValue = try await reopened.claimForObservedSourceCallback(owner: "worker", operationID: id, requestID: "finder-request",
            rootIdentity: "native-root", localIdentity: "local-inode")
        let wake = try XCTUnwrap(wakeValue); XCTAssertFalse(wake.recovery)
        try await reopened.requestFailed(wake.lease)
        try await reopened.deferRetry(operationID: id)
        let networkWake = try await reopened.claimForObservedSourceCallback(owner: "worker", operationID: id, requestID: "finder-request",
            rootIdentity: "native-root", localIdentity: "local-inode")
        XCTAssertNil(networkWake, "a network failure must keep its backoff")
        try await reopened.deferRetry(operationID: id, now: Date(timeIntervalSince1970: 0))
        let beforeCommit = try await reopened.committedRebuildConflicts(afterSequence: 0, limit: 4)
        XCTAssertTrue(beforeCommit.isEmpty)
        _ = try await commit(reopened, operationID: id, before: root.receipt.object)
        let committed = try await reopened.committedRebuildConflicts(afterSequence: 0, limit: 4)
        XCTAssertEqual(committed.count, 1); XCTAssertEqual(committed.first?.operation, operation); XCTAssertEqual(committed.first?.context, context)
        let afterCursor = try await reopened.committedRebuildConflicts(afterSequence: try XCTUnwrap(committed.first?.sequence), limit: 4)
        XCTAssertTrue(afterCursor.isEmpty)
    }
    func testResidentBindingHandoffRequiresTombstoneAndCommittedSuccessor() async throws {
        let (store, _) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        let old = try await importItem(store, id: "old", path: "old", parent: root, file: true)
        let body = KernelNativePayload(id: "body", requestID: "finder", captureID: "capture",
            sha256: String(repeating: "c", count: 64), md5: String(repeating: "b", count: 32), byteCount: 7)
        try await store.retainNativePayload(body)
        let op = KernelOperation(id: "new-op", objectID: "new", generation: "g", action: .uploadNew,
            parentID: "root", name: "new", contentSHA256: body.sha256, captureID: body.captureID)
        _ = try await store.admitObjectMutation(op, clientID: "mac", requestAlias: "new-request", payloadID: body.id,
            context: .init(relativePath: "new", byteCount: 7, md5: body.md5), expectedCurrentOperationID: nil)
        _ = try await commit(store, operationID: op.id, before: root.receipt.object)
        let stored = try await store.objectVersion("new")
        let successor = try XCTUnwrap(stored)
        let binding = KernelNativeIdentityBinding(rootIdentity: "volume", localIdentity: "inode", nativeID: "old")
        try await store.bindNativeIdentity(binding)
        do {
            try await store.adoptConfirmedFileBinding(root: "volume", identity: "inode", prior: "old", successor: successor)
            XCTFail("A live predecessor must keep its binding")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let prior = try await store.objectVersion("old")
        let other = KernelNativeIdentityBinding(rootIdentity: "volume", localIdentity: "second", nativeID: "old")
        try await store.bindNativeIdentity(other)
        try await store.adoptConfirmedFileBinding(root: "volume", identity: "second", prior: "old", successor: successor, preserved: prior)
        let newOwner = try await store.nativeIdentityOwner(rootIdentity: "volume", localIdentity: "second")
        XCTAssertEqual(newOwner, "new")
        let remove = KernelOperation(id: "remove", objectID: "old", generation: "d", action: .deleteRemote,
            parentID: "root", name: "old", expectedRemoteRevision: old.receipt.object.revision)
        _ = try await store.admitObjectMutation(remove, clientID: "mac", requestAlias: "delete-request",
            context: .init(relativePath: "old", observation: old.receipt.object.observation), expectedCurrentOperationID: nil)
        _ = try await commit(store, operationID: remove.id, before: old.receipt.object)
        try await store.adoptConfirmedFileBinding(root: "volume", identity: "inode", prior: "old", successor: successor)
        let owner = try await store.nativeIdentityOwner(rootIdentity: "volume", localIdentity: "inode")
        XCTAssertEqual(owner, "new")
        let history = try await store.objectMutationReceipt(operationID: remove.id)
        XCTAssertEqual(history?.object.deleted, true)
    }

    func testReverseIdentityBindingsAreScopedAndPreserveMultipleInodes() async throws {
        let (ledger, _) = try store()
        for (root, identity, object) in [("root", "old", "target"), ("root", "new", "target"),
                                         ("other-root", "outside", "target"), ("root", "other", "other-object")] {
            try await ledger.bindNativeIdentity(.init(rootIdentity: root, localIdentity: identity, nativeID: object))
        }
        let bindings = try await ledger.nativeIdentityBindings(rootIdentity: "root", nativeID: "target")
        XCTAssertEqual(Set(bindings.map(\.localIdentity)), Set(["old", "new"]))
        XCTAssertTrue(bindings.allSatisfy { $0.nativeID == "target" && $0.rootIdentity == "root" })
    }

    func testOnlyDescendantsOfAnIndefinitelyHeldDeleteWaitForReview() async throws {
        let (ledger, url) = try store()
        let root = try await importItem(ledger, id: "root", path: "", parent: nil)
        let dir = try await importItem(ledger, id: "held", path: "folder", parent: root)
        _ = try await importItem(ledger, id: "inside", path: "folder/inside", parent: dir)
        _ = try await importItem(ledger, id: "sibling", path: "folder-old", parent: root)
        let deletion = KernelOperation(id: "fixture-delete", objectID: "held", generation: "g", action: .deleteRemote,
            parentID: "root", name: "folder", expectedRemoteRevision: dir.receipt.object.revision)
        _ = try await ledger.admitObjectMutation(deletion, clientID: "mac", requestAlias: "delete",
            context: .init(relativePath: "folder", observation: dir.receipt.object.observation), expectedCurrentOperationID: nil)
        try await ledger.deferRetry(operationID: deletion.id, now: Date())
        let ids = ["held","inside","sibling","root","unknown"]
        let ordinaryBackoff = try await ledger.objectsUnderHeldDeletion(ids)
        XCTAssertTrue(ordinaryBackoff.isEmpty)
        let db = try SQLiteConnection(url: url, create: false)
        try db.transaction {
            try db.execute("UPDATE operations SET state='uncertain' WHERE id=?", [.text(deletion.id)])
            try db.execute("UPDATE dispatch_schedule SET not_before=? WHERE operation_id=?", [.integer(.max), .text(deletion.id)])
        }
        let isolated = try await ledger.objectsUnderHeldDeletion(ids)
        XCTAssertEqual(isolated, Set(["held","inside"]))
        try db.execute("UPDATE dispatch_schedule SET not_before=0 WHERE operation_id=?", [.text(deletion.id)])
        let released = try await ledger.objectsUnderHeldDeletion(ids)
        XCTAssertTrue(released.isEmpty)
        let retained = try await ledger.operationState(deletion.id)
        XCTAssertEqual(retained, "uncertain")
    }

    func testDeleteStepIsLinkedOnlyToItsDurableFinderIntent() async throws {
        let (ledger, _) = try store()
        let root = try await importItem(ledger, id: "root", path: "", parent: nil)
        _ = try await importItem(ledger, id: "file", path: "file", parent: root, file: true)
        let stored = try await ledger.objectVersion("file")
        let original = try XCTUnwrap(stored)
        let key = try KernelNativeChange.requestKey(nativeID: "file", baseToken: "base", action: "delete", parentID: "root", name: "file", sha256: nil)
        let change = KernelNativeChange(id: "intent", key: key, baseToken: "base", action: "delete", generation: "g",
            rootIdentity: "root-identity", original: original, parentID: "root", name: "file", relativePath: "file", payloadID: nil)
        try await ledger.prepareNativeChange(change)
        let recovered = try await ledger.nativeDeletionChange(operationID: change.deleteID)
        let unrelated = try await ledger.nativeDeletionChange(operationID: "maintenance-delete")
        XCTAssertEqual(recovered, change)
        XCTAssertNil(unrelated)
        let operation = KernelOperation(id: change.deleteID, objectID: "file", generation: "g", action: .deleteRemote,
            parentID: "root", name: "file", expectedRemoteRevision: original.record.revision)
        _ = try await ledger.admitObjectMutation(operation, clientID: "mac", requestAlias: "delete",
            context: .init(relativePath: "file", observation: original.record.observation), expectedCurrentOperationID: nil)
        let now = Date(timeIntervalSince1970: 100)
        try await ledger.deferRetry(operationID: operation.id, now: now)
        let waiting = try await ledger.pendingNativeChanges(dispatchAt: now)
        let audit = try await ledger.pendingNativeChanges()
        let due = try await ledger.pendingNativeChanges(dispatchAt: now.addingTimeInterval(10))
        XCTAssertTrue(waiting.isEmpty)
        XCTAssertEqual(audit, [change])
        XCTAssertEqual(due, [change])
    }
    func testCachedExpectedSchemaStillRejectsChangedOnDiskIndex() async throws {
        let (_, url) = try store()
        _ = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain") // populate the expected-schema cache
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "DROP INDEX operations_ready; CREATE INDEX operations_ready ON operations(sequence,state);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)
        XCTAssertThrowsError(try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")) {
            XCTAssertEqual($0 as? KernelError, .schemaMismatch)
        }
    }

    func testOnePhysicalSourceCannotCreateTwoObjectsAcrossRequestsOrConnections() async throws {
        let (first, url) = try store()
        _ = try await importItem(first, id: "root", path: "", parent: nil)
        let second = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for (store, id) in [(first, "directory-a"), (second, "directory-b")] {
                group.addTask {
                    do {
                        _ = try await store.admitObjectMutation(.init(id: id, objectID: id, generation: "create", action: .createDirectory, parentID: "root", name: id),
                            clientID: "mac", requestAlias: id, context: .init(relativePath: id, byteCount: 0, md5: nil), expectedCurrentOperationID: nil,
                            nativeIdentity: .init(rootIdentity: "native-root", localIdentity: "same-inode-and-birth", nativeID: id))
                        return true
                    } catch { return false }
                }
            }
            var values: [Bool] = []; for await value in group { values.append(value) }; return values
        }
        XCTAssertEqual(results.filter { $0 }.count, 1)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let owner = try await reopened.nativeIdentityOwner(rootIdentity: "native-root", localIdentity: "same-inode-and-birth")
        XCTAssertNotNil(owner)
        let candidateA = try await reopened.operation("directory-a"), candidateB = try await reopened.operation("directory-b")
        XCTAssertEqual([candidateA, candidateB].compactMap { $0 }.count, 1)
        // Two real, different inodes may intentionally have the same name or
        // bytes. The guard is source ownership, not content-based deduplication.
        try await reopened.bindNativeIdentity(.init(rootIdentity: "native-root", localIdentity: "another-inode", nativeID: "another-object"))
        try await reopened.bindNativeIdentity(.init(rootIdentity: "another-root", localIdentity: "same-inode-and-birth", nativeID: "another-object"))
        do { try await reopened.bindNativeIdentity(.init(rootIdentity: "native-root", localIdentity: "same-inode-and-birth", nativeID: "third-object")); XCTFail("source rebound") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
    }

    func testConcurrentCreatesReserveFinderVisibleNameAcrossConnections() async throws {
        let (first, url) = try store()
        _ = try await importItem(first, id: "root", path: "", parent: nil)
        let second = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let candidates = [(first, "a", "Résumé"), (second, "b", "re\u{301}sume\u{301}")]
        let results = await withTaskGroup(of: String?.self, returning: [String].self) { group in
            for (store, id, name) in candidates {
                group.addTask {
                    do {
                        _ = try await store.admitObjectMutation(.init(id: id, objectID: id, generation: "g", action: .createDirectory,
                            parentID: "root", name: name), clientID: "mac", requestAlias: id,
                            context: .init(relativePath: name, byteCount: 0, md5: nil), expectedCurrentOperationID: nil,
                            nativeIdentity: .init(rootIdentity: "native-root", localIdentity: "identity-" + id, nativeID: id))
                        return id
                    } catch { return nil }
                }
            }
            var values: [String] = []; for await value in group { if let value { values.append(value) } }; return values
        }
        XCTAssertEqual(results.count, 1)
        let winner = try XCTUnwrap(results.first)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let a = try await reopened.operation("a"), b = try await reopened.operation("b")
        XCTAssertEqual([a, b].compactMap { $0 }.count, 1)
        let loser = winner == "a" ? "b" : "a"
        let loserOwner = try await reopened.nativeIdentityOwner(rootIdentity: "native-root", localIdentity: "identity-" + loser)
        XCTAssertNil(loserOwner, "a rejected admission must roll back its source ownership")
        _ = try await reopened.admitObjectMutation(.init(id: "other", objectID: "other", generation: "g", action: .createDirectory,
            parentID: "root", name: "other"), clientID: "mac", requestAlias: "other",
            context: .init(relativePath: "other", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
    }

    func testCreateRejectsCommittedSiblingWithEquivalentFinderName() async throws {
        let (ledger, _) = try store()
        let root = try await importItem(ledger, id: "root", path: "", parent: nil)
        _ = try await importItem(ledger, id: "existing", path: "Résumé", parent: root)
        let name = "re\u{301}sume\u{301}"
        do {
            _ = try await ledger.admitObjectMutation(.init(id: "new", objectID: "new", generation: "g", action: .createDirectory,
                parentID: "root", name: name), clientID: "mac", requestAlias: "new",
                context: .init(relativePath: name, byteCount: 0, md5: nil), expectedCurrentOperationID: nil,
                nativeIdentity: .init(rootIdentity: "native-root", localIdentity: "another-identity", nativeID: "new"))
            XCTFail("a committed case and Unicode equivalent sibling must hold the create")
        } catch KernelError.conflict {}
        let owner = try await ledger.nativeIdentityOwner(rootIdentity: "native-root", localIdentity: "another-identity")
        XCTAssertNil(owner)
    }

    func testObservedCreationAndLaterCallbackShareOneOperationAndRequireSameBody() async throws {
        let (store, url) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        let body = KernelNativePayload(id: "observed", requestID: "migration", captureID: "capture", sha256: String(repeating: "c", count: 64), md5: String(repeating: "d", count: 32), byteCount: 7, origin: .localObservation)
        let callback = KernelNativePayload(id: "callback", requestID: "finder", captureID: "callback-capture", sha256: body.sha256, md5: body.md5, byteCount: body.byteCount)
        let wrongRequest = KernelNativePayload(id: "wrong-request", requestID: "other-finder", captureID: "other-capture", sha256: body.sha256, md5: body.md5, byteCount: body.byteCount)
        let changed = KernelNativePayload(id: "changed", requestID: "finder-new", captureID: "changed-capture", sha256: String(repeating: "e", count: 64), md5: body.md5, byteCount: body.byteCount)
        try await store.retainNativePayload(body); try await store.retainNativePayload(callback); try await store.retainNativePayload(wrongRequest); try await store.retainNativePayload(changed)
        let op = KernelOperation(id: "rebuild-local-create", objectID: "migration-id", generation: "generation", action: .uploadNew,
            parentID: "root", name: "file", contentSHA256: body.sha256, captureID: body.captureID, sourceNativeID: "finder")
        _ = try await store.admitObjectMutation(op, clientID: "mac", requestAlias: "migration", payloadID: body.id,
            context: .init(relativePath: "file", byteCount: body.byteCount, md5: body.md5), expectedCurrentOperationID: nil,
            nativeIdentity: .init(rootIdentity: "native-root", localIdentity: "inode", nativeID: "migration-id"))
        let beforeCallback = try await store.hasObservedCreationCallback(operationID: op.id)
        XCTAssertFalse(beforeCallback)
        do {
            _ = try await store.attachObservedCreationCallback(rootIdentity: "native-root", localIdentity: "inode", nativeID: "migration-id", observedGeneration: "generation", parentID: "root", name: "file", relativePath: "file", callbackPayloadID: wrongRequest.id)
            XCTFail("different native request attached despite identical body")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        do {
            _ = try await store.attachObservedCreationCallback(rootIdentity: "native-root", localIdentity: "inode", nativeID: "migration-id", observedGeneration: "generation", parentID: "root", name: "file", relativePath: "file", callbackPayloadID: changed.id)
            XCTFail("different callback body attached")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let attached = try await store.attachObservedCreationCallback(rootIdentity: "native-root", localIdentity: "inode", nativeID: "migration-id", observedGeneration: "generation", parentID: "root", name: "file", relativePath: "file", callbackPayloadID: callback.id)
        XCTAssertEqual(attached, op.id)
        let afterCallback = try await store.hasObservedCreationCallback(operationID: op.id)
        XCTAssertTrue(afterCallback)
        try await store.deferRetry(operationID: op.id, waitingForSourceIdentity: true)
        let ordinary = try await store.claim(owner: "test", operationID: op.id)
        XCTAssertNil(ordinary, "ordinary dispatch must respect backoff")
        let wrongSource = try await store.claimForObservedSourceCallback(owner: "test", operationID: op.id, requestID: "other", rootIdentity: "native-root", localIdentity: "inode")
        let wrongInode = try await store.claimForObservedSourceCallback(owner: "test", operationID: op.id, requestID: "finder", rootIdentity: "native-root", localIdentity: "other")
        XCTAssertNil(wrongSource); XCTAssertNil(wrongInode)
        let wake = try await store.claimForObservedSourceCallback(owner: "test", operationID: op.id, requestID: "finder", rootIdentity: "native-root", localIdentity: "inode")
        let wakeLease = try XCTUnwrap(wake); XCTAssertFalse(wakeLease.recovery)
        try await store.requestFailed(wakeLease.lease)
        try await store.deferRetry(operationID: op.id)
        let afterNetworkFailure = try await store.claimForObservedSourceCallback(owner: "test", operationID: op.id, requestID: "finder", rootIdentity: "native-root", localIdentity: "inode")
        XCTAssertNil(afterNetworkFailure, "a network failure must retain backoff")
        try await store.deferRetry(operationID: op.id, now: Date(timeIntervalSince1970: 0))
        do { _ = try await store.prepareNativeResponse(payloadID: callback.id, objectID: "migration-id", observedGeneration: "generation"); XCTFail("uncommitted callback acknowledged") } catch {}
        _ = try await commit(store, operationID: op.id, before: root.receipt.object)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let response = try await reopened.prepareNativeResponse(payloadID: callback.id, objectID: "migration-id", observedGeneration: "generation")
        XCTAssertEqual(response.operationID, op.id)
        do {
            _ = try await reopened.attachObservedCreationCallback(rootIdentity: "native-root", localIdentity: "inode", nativeID: "migration-id", observedGeneration: "other-generation", parentID: "root", name: "file", relativePath: "file", callbackPayloadID: callback.id)
            XCTFail("changed generation attached")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
    }

    func testObservedDirectoryNeedsRealCallbackAndSameBoundIdentity() async throws {
        let (store, url) = try store(); _ = try await importItem(store, id: "root", path: "", parent: nil)
        let op = KernelOperation(id: "rebuild-local-directory", objectID: "directory", generation: "inode", action: .createDirectory, parentID: "root", name: "folder", sourceNativeID: "finder")
        _ = try await store.admitObjectMutation(op, clientID: "mac", requestAlias: "migration", context: .init(relativePath: "folder", byteCount: 0, md5: nil), expectedCurrentOperationID: nil,
            nativeIdentity: .init(rootIdentity: "native-root", localIdentity: "inode", nativeID: "directory"))
        do {
            _ = try await store.attachObservedDirectoryCallback(rootIdentity: "native-root", localIdentity: "other-inode", nativeID: "directory", observedGeneration: "inode", parentID: "root", name: "folder", relativePath: "folder", requestID: "finder")
            XCTFail("unbound identity attached")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        do {
            _ = try await store.attachObservedDirectoryCallback(rootIdentity: "native-root", localIdentity: "inode", nativeID: "directory", observedGeneration: "inode", parentID: "root", name: "folder", relativePath: "folder", requestID: "other-finder")
            XCTFail("different native request attached")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        _ = try await store.attachObservedDirectoryCallback(rootIdentity: "native-root", localIdentity: "inode", nativeID: "directory", observedGeneration: "inode", parentID: "root", name: "folder", relativePath: "folder", requestID: "finder")
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let hasCallback = try await reopened.hasObservedCreationCallback(operationID: op.id)
        XCTAssertTrue(hasCallback)
        let initial = try await reopened.claim(owner: "test", operationID: op.id)
        let sent = try XCTUnwrap(initial); try await reopened.markSent(sent); try await reopened.requestFailed(sent)
        try await reopened.deferRetry(operationID: op.id, waitingForSourceIdentity: true)
        let wake = try await reopened.claimForObservedSourceCallback(owner: "test", operationID: op.id, requestID: "finder", rootIdentity: "native-root", localIdentity: "inode")
        XCTAssertTrue(try XCTUnwrap(wake).recovery, "a sent request must query NAS status before any replay")
        let state = try await reopened.operationState(op.id); XCTAssertEqual(state, "checking")
    }

    func testLegacyObservedCreateWithoutSourceIdentityCannotBeClaimed() async throws {
        let (store, _) = try store(); _ = try await importItem(store, id: "root", path: "", parent: nil)
        let op = KernelOperation(id: "rebuild-local-legacy", objectID: "legacy", generation: "inode", action: .createDirectory, parentID: "root", name: "legacy")
        _ = try await store.admitObjectMutation(op, clientID: "mac", requestAlias: "legacy", context: .init(relativePath: "legacy", byteCount: 0, md5: nil), expectedCurrentOperationID: nil,
            nativeIdentity: .init(rootIdentity: "native-root", localIdentity: "inode", nativeID: "legacy"))
        do {
            _ = try await store.attachObservedDirectoryCallback(rootIdentity: "native-root", localIdentity: "inode", nativeID: "legacy", observedGeneration: "inode", parentID: "root", name: "legacy", relativePath: "legacy", requestID: "finder")
            XCTFail("legacy operation without captured source identity attached")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let attached = try await store.hasObservedCreationCallback(operationID: op.id)
        XCTAssertFalse(attached)
    }

    func testSchemaNineMigrationPreservesLedgerAndRequiresExplicitFlag() async throws {
        let (store, url) = try store()
        _ = try await importItem(store, id: "root", path: "", parent: nil)
        let ledgerID = await store.ledgerID
        let before = try await store.objectVersion("root")
        var raw: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "DROP INDEX object_version_deleted_paths; DROP INDEX object_version_live_parent; DROP TRIGGER provisional_retired_protected_capture; DROP TRIGGER provisional_retired_operation; DROP TRIGGER provisional_retired_native_change; DROP TRIGGER provisional_retired_payload_attach; DROP TRIGGER provisional_retired_payload_insert; DROP TRIGGER provisional_retired_baseline; DROP TABLE provisional_local_creations; DROP TABLE provisional_capture_retirements; DROP TABLE provisional_capture_slots; DROP TABLE provisional_presentations; DROP TABLE provisional_object_bindings; DROP TABLE provisional_identity_conflicts; DROP TABLE provisional_replay_conflicts; DROP TABLE provisional_reservations; DROP TABLE provisional_contexts; DROP TABLE discovery_imports; DROP TABLE discovery_resolutions; DROP TABLE discovery_inbox; DROP TABLE discovery_cursors; DROP TABLE native_identity_bindings; PRAGMA user_version=9;", nil, nil, nil), SQLITE_OK)
        try restoreLegacyOperationsSchema(raw)
        sqlite3_close(raw)
        XCTAssertThrowsError(try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain"))
        let migrated = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", migrateV9: true)
        let after = try await migrated.objectVersion("root"), currentLedgerID = await migrated.ledgerID
        XCTAssertEqual(after, before); XCTAssertEqual(currentLedgerID, ledgerID)
    }
    func store() throws -> (SyncKernelStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("kernel.sqlite")
        return (try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true), url)
    }
    func importItem(_ store: SyncKernelStore, id: String, path: String, parent: KernelImportedBaseline?, file: Bool = false, physicalID: String? = nil) async throws -> KernelImportedBaseline {
        let hash = String(repeating: "a", count: 64)
        let local = KernelBaselineObservation(domainID: "domain", rootIdentity: "native-root", parentID: parent?.request.native_id,
            local: .init(objectID: id, path: path, kind: file ? .file : .directory, presence: .materialized, generation: "g1", sha256: file ? hash : nil))
        let remote = NASObjectObservation(path: path, kind: file ? "file" : "directory", device: 1, inode: UInt64(path.utf8.count + 10),
            size: file ? 6 : 0, mtime_ns: 1, ctime_ns: 2, sha256: file ? hash : "", md5: file ? String(repeating: "b", count: 32) : "", physical_id: physicalID)
        let request = NASBaselineImport(scope: "scope", client: "mac", decision: "import-" + id, nativeID: id, parent: parent?.receipt.object.id ?? "",
            localGeneration: "g1", localPresence: "materialized", localSHA256: file ? hash : "", evidenceDigest: try local.evidenceDigest(), expected: remote)
        let digest = try request.requestDigest()
        let baseline = KernelImportedBaseline(observation: local, request: request,
            receipt: .init(decision: request.decision, request_digest: digest, object: .init(id: request.remoteID, client: "mac", native_id: id,
                parent: request.parent, revision: digest, observation: remote, deleted: false)))
        try await store.prepareBaselineImport(.init(observation: local, request: request)); try await store.importBaseline(baseline)
        return baseline
    }
    func commit(_ store: SyncKernelStore, operationID: String, before: NASObjectRecord, physicalID: String? = nil) async throws -> NASObjectRecord {
        let claimed = try await store.claim(owner: "test-owner", operationID: operationID)
        let lease = try XCTUnwrap(claimed)
        let bound = try await store.boundObjectMutation(operationID: operationID)
        let request = try XCTUnwrap(bound)
        let context = try await store.publicationContext(operationID: operationID)
        let path = try XCTUnwrap(context).relativePath
        var observation = before.observation
        if request.action == "replace" || request.action == "create-file" {
            observation = .init(path: path, kind: "file", device: 1, inode: 999, size: request.size, mtime_ns: 3, ctime_ns: 4, sha256: request.sha256, md5: context!.md5!, physical_id: physicalID)
        }
        if request.action == "set-mtime" {
            observation = .init(path: path, kind: observation.kind, device: observation.device, inode: observation.inode,
                size: observation.size, mtime_ns: try XCTUnwrap(request.mtime_ns), ctime_ns: observation.ctime_ns + 1,
                sha256: observation.sha256, md5: observation.md5, physical_id: observation.physical_id)
        }
        let record = NASObjectRecord(id: request.object_id, client: request.client, native_id: request.native_id,
            parent: request.action == "delete" ? before.parent : request.parent, revision: try request.requestDigest(), observation: observation,
            deleted: request.action == "delete").relocating(path: path)
        try await store.markSent(lease)
        try await store.confirmObjectMutation(lease, receipt: .init(operation: operationID, request_digest: request.requestDigest(), object: record))
        let projected = try await store.publication(operationID: operationID)
        let publication = try XCTUnwrap(projected)
        try await store.acknowledgeProjection(sequence: publication.projection.sequence, operationID: operationID)
        return record
    }
    func testReceiveCommittedDirectoryDeletionWithMissingLocalHeads() async throws {
        let (source, _) = try store()
        let root = try await importItem(source, id: "root", path: "", parent: nil)
        let directory = try await importItem(source, id: "dir", path: "dir", parent: root)
        let child = try await importItem(source, id: "child", path: "dir/empty", parent: directory)
        let prior = [directory.receipt.object, child.receipt.object]
        let request = NASObjectMutation(scope: "scope", client: "mac", operation: "committed-delete", action: "delete",
            nativeID: "dir", expectedRevision: prior[0].revision, parent: "", name: "",
            expectedTreeDigest: try NASObjectTreeDigest.digest(root: prior[0], records: prior))
        let digest = try request.requestDigest()
        let receipt = NASObjectMutationReceipt(operation: request.operation, request_digest: digest,
            object: prior[0].relocating(path: "dir", revision: digest, deleted: true))
        let (receiver, url) = try store()
        _ = try await importItem(receiver, id: "root", path: "", parent: nil)
        do {
            try await receiver.receiveCommittedDirectoryDeletion(request: request, receipt: receipt, prior: [prior[0]],
                                                                parentID: "root", rootIdentity: "native-root")
            XCTFail("accepted incomplete proof")
        } catch KernelError.unverifiedReceipt { }
        let missing = try await receiver.publication(operationID: request.operation)
        XCTAssertNil(missing)
        try await receiver.receiveCommittedDirectoryDeletion(request: request, receipt: receipt, prior: prior,
                                                            parentID: "root", rootIdentity: "native-root")
        let publication = try await receiver.publication(operationID: request.operation)
        let sequence = try XCTUnwrap(publication).projection.sequence
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        try await reopened.receiveCommittedDirectoryDeletion(request: request, receipt: receipt, prior: prior,
                                                            parentID: "root", rootIdentity: "native-root")
        let replay = try await reopened.publication(operationID: request.operation)
        XCTAssertEqual(replay?.projection.sequence, sequence)
        let claim = try await reopened.claim(owner: "sender", operationID: request.operation)
        XCTAssertNil(claim)
        let versions = try await reopened.deletedObjectVersions(operationID: request.operation)
        XCTAssertEqual(Set(versions.map { $0.record.native_id }), ["dir", "child"])
    }

    func testImportedReplacementThenDirectoryMoveAndSubtreeDeleteAdvanceAtomically() async throws {
        let (store, url) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        let directory = try await importItem(store, id: "dir", path: "dir", parent: root)
        let file = try await importItem(store, id: "file", path: "dir/file", parent: directory, file: true)
        let payload = KernelNativePayload(id: "payload", requestID: "native-request", captureID: "capture", sha256: String(repeating: "c", count: 64), md5: String(repeating: "d", count: 32), byteCount: 7)
        try await store.retainNativePayload(payload)
        let replace = KernelOperation(id: "replace", objectID: "file", generation: "g2", action: .uploadChange, parentID: "dir", name: "file",
            expectedRemoteRevision: file.receipt.object.revision, contentSHA256: payload.sha256, captureID: payload.captureID)
        let context = KernelPublicationContext(relativePath: "dir/file", byteCount: 7, md5: payload.md5)
        _ = try await store.admitObjectMutation(replace, clientID: "mac", requestAlias: "native", payloadID: payload.id, context: context, expectedCurrentOperationID: nil)
        let move = KernelOperation(id: "move", objectID: "dir", generation: "m1", action: .moveRemote, parentID: "root", name: "renamed", expectedRemoteRevision: directory.receipt.object.revision)
        do {
            _ = try await store.admitObjectMutation(move, clientID: "mac", requestAlias: "move", context: .init(relativePath: "renamed", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
            XCTFail("parent moved while child unresolved")
        } catch { XCTAssertEqual(error as? KernelError, .inFlight) }
        let updated = try await commit(store, operationID: "replace", before: file.receipt.object)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let saved = try await reopened.objectVersion("file")
        XCTAssertEqual(saved?.record, updated)
        let original = try await reopened.importedBaseline(objectID: "file"); XCTAssertEqual(original, file)
        let state = try await reopened.objectState("file"); XCTAssertFalse(state!.systemConfirmed)
        _ = try await reopened.admitObjectMutation(move, clientID: "mac", requestAlias: "move", context: .init(relativePath: "renamed", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
        let moved = try await commit(reopened, operationID: "move", before: directory.receipt.object)
        let child = try await reopened.objectVersion("file")
        XCTAssertEqual(child?.record.observation.path, "renamed/file"); XCTAssertEqual(child?.record.id, updated.id); XCTAssertEqual(child?.record.revision, updated.revision)
        let remove = KernelOperation(id: "delete", objectID: "dir", generation: "d1", action: .deleteRemote, parentID: "root", name: "renamed", expectedRemoteRevision: moved.revision)
        _ = try await reopened.admitObjectMutation(remove, clientID: "mac", requestAlias: "delete", context: .init(relativePath: "renamed", byteCount: 0, md5: nil), expectedCurrentOperationID: "move")
        let deleteRequest = try await reopened.boundObjectMutation(operationID: "delete")
        XCTAssertNotNil(deleteRequest?.expected_tree_digest)
        _ = try await commit(reopened, operationID: "delete", before: moved)
        let deletedChild = try await reopened.objectVersion("file"); XCTAssertTrue(deletedChild!.record.deleted)
        let retained = try await reopened.retainedCaptureIDs(); XCTAssertTrue(retained.contains("capture"))
    }

    func testKeepingDirectoryRequiresUnappliedDeleteStatus() {
        for state in ["prepared", "review", "superseded", "committed", "unknown"] {
            XCTAssertFalse(NASObjectMutationStatus(state: state, receipt: nil).confirmsNoDeleteApplied)
        }
        XCTAssertTrue(NASObjectMutationStatus.absent.confirmsNoDeleteApplied)
        XCTAssertTrue(NASObjectMutationStatus(state: "cancelled", receipt: nil).confirmsNoDeleteApplied)
    }

    func testNamespaceContinuationRequiresExactCompletedLocalContentHead() async throws {
        let (store, url) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        let file = try await importItem(store, id: "file", path: "file", parent: root, file: true)
        let payload = KernelNativePayload(id: "body", requestID: "edit", captureID: "capture",
            sha256: String(repeating: "c", count: 64), md5: String(repeating: "d", count: 32), byteCount: 7)
        try await store.retainNativePayload(payload)
        let token = Data(file.receipt.object.observation.sha256.utf8).base64EncodedString()
        let key = try KernelNativeChange.requestKey(nativeID: "file", baseToken: token, action: "modify", parentID: "root", name: "file", sha256: payload.sha256)
        let originalValue = try await store.objectVersion("file")
        let change = KernelNativeChange(id: "edit", key: key, baseToken: token, action: "modify", generation: "g2", rootIdentity: "native-root",
            original: try XCTUnwrap(originalValue), parentID: "root", name: "file", relativePath: "file", payloadID: payload.id)
        try await store.prepareNativeChange(change)
        let operation = KernelOperation(id: change.contentID, objectID: "file", generation: "g2", action: .uploadChange,
            parentID: "root", name: "file", expectedRemoteRevision: file.receipt.object.revision, contentSHA256: payload.sha256, captureID: payload.captureID)
        _ = try await store.admitObjectMutation(operation, clientID: "mac", requestAlias: "edit", payloadID: payload.id,
            context: .init(relativePath: "file", byteCount: 7, md5: payload.md5), expectedCurrentOperationID: nil)
        let before = try await store.permitsNativeModificationContinuation(nativeID: "file", baseToken: token)
        XCTAssertFalse(before)
        let updated = try await commit(store, operationID: operation.id, before: file.receipt.object, physicalID: String(repeating: "e", count: 64))
        let incomplete = try await store.permitsNativeModificationContinuation(nativeID: "file", baseToken: token)
        XCTAssertFalse(incomplete)
        try await store.completeNativeChange(change)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let allowed = try await reopened.permitsNativeModificationContinuation(nativeID: "file", baseToken: token)
        let unrelated = try await reopened.permitsNativeModificationContinuation(nativeID: "file", baseToken: "unrelated")
        XCTAssertTrue(allowed); XCTAssertFalse(unrelated)
        let old = file.receipt.object.observation
        func disappearance(_ sequence: Int64, inode: UInt64) -> NASDirectoryDiscoveryEvent {
            let entry = NASInventoryEntry(name: "file", kind: "file", device: old.device, inode: inode,
                size: old.size, mtime_ns: old.mtime_ns, ctime_ns: old.ctime_ns, links: 1)
            return .init(sequence: sequence, directory: "", name: "file", kind: "missing", before: entry, after: nil)
        }
        let obsolete = disappearance(1, inode: old.inode)
        let unrelatedHint = disappearance(2, inode: old.inode + 1)
        try await reopened.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "f", count: 64))
        try await reopened.receiveDiscoveryChanges(.init(after: 0, next: 2, events: [obsolete, unrelatedHint]), clientID: "mac", limit: 2)
        let resolved = try await reopened.resolveReplacedGeneration(obsolete, clientID: "mac")
        let rejected = try await reopened.resolveReplacedGeneration(unrelatedHint, clientID: "mac")
        XCTAssertTrue(resolved)
        XCTAssertFalse(rejected)
        let move = KernelOperation(id: "next-move", objectID: "file", generation: "g3", action: .moveRemote,
            parentID: "root", name: "renamed", expectedRemoteRevision: updated.revision)
        _ = try await reopened.admitObjectMutation(move, clientID: "mac", requestAlias: "next-move",
            context: .init(relativePath: "renamed", byteCount: 7, md5: payload.md5), expectedCurrentOperationID: operation.id)
        let pending = try await reopened.permitsNativeModificationContinuation(nativeID: "file", baseToken: token)
        XCTAssertFalse(pending)
        _ = try await commit(reopened, operationID: move.id, before: updated)
        let superseded = try await reopened.permitsNativeModificationContinuation(nativeID: "file", baseToken: token)
        XCTAssertFalse(superseded)
    }

    func testNamespaceContinuationBridgesSplitMTimeAndMoveWithSameBaseToken() async throws {
        let (store, url) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        let file = try await importItem(store, id: "file", path: "old.pptx", parent: root, file: true)
        let payload = KernelNativePayload(id: "body", requestID: "file", captureID: "capture",
            sha256: String(repeating: "c", count: 64), md5: String(repeating: "d", count: 32), byteCount: 7)
        try await store.retainNativePayload(payload)
        let token = Data(file.receipt.object.observation.sha256.utf8).base64EncodedString()

        // Step 1: rename + content replace carrying stale baseToken.
        let orig0Raw = try await store.objectVersion("file")
        let orig0 = try XCTUnwrap(orig0Raw)
        let contentKey = try KernelNativeChange.requestKey(nativeID: "file", baseToken: token, action: "modify",
            parentID: "root", name: "new.pptx", sha256: payload.sha256)
        let contentChange = KernelNativeChange(id: "edit-1", key: contentKey, baseToken: token, action: "modify",
            generation: "g2", rootIdentity: "native-root", original: orig0, parentID: "root", name: "new.pptx",
            relativePath: "new.pptx", payloadID: payload.id)
        try await store.prepareNativeChange(contentChange)
        let moveStep = KernelOperation(id: contentChange.moveID, objectID: "file", generation: "g2", action: .moveRemote,
            parentID: "root", name: "new.pptx", expectedRemoteRevision: orig0.record.revision)
        _ = try await store.admitObjectMutation(moveStep, clientID: "mac", requestAlias: "edit-1-move",
            context: .init(relativePath: "new.pptx", byteCount: orig0.record.observation.size, md5: orig0.record.observation.md5),
            expectedCurrentOperationID: orig0.operationID)
        let moved1 = try await commit(store, operationID: moveStep.id, before: orig0.record)
        let contentStep = KernelOperation(id: contentChange.contentID, objectID: "file", generation: "g2", action: .uploadChange,
            parentID: "root", name: "new.pptx", expectedRemoteRevision: moved1.revision,
            contentSHA256: payload.sha256, captureID: payload.captureID)
        _ = try await store.admitObjectMutation(contentStep, clientID: "mac", requestAlias: "edit-1-contents",
            payloadID: payload.id, context: .init(relativePath: "new.pptx", byteCount: 7, md5: payload.md5),
            expectedCurrentOperationID: moveStep.id)
        let replaced = try await commit(store, operationID: contentStep.id, before: moved1, physicalID: String(repeating: "e", count: 64))
        try await store.completeNativeChange(contentChange)

        // Step 2: split set-mtime follow-up carrying the exact same baseToken.
        let orig1Raw = try await store.objectVersion("file")
        let orig1 = try XCTUnwrap(orig1Raw)
        let mtimeNS: Int64 = 1_796_800_281_417_051_000
        let mtimeKey = try KernelNativeChange.requestKey(nativeID: "file", baseToken: token, action: "modify",
            parentID: "root", name: "new.pptx", sha256: nil, requestedMTimeNS: mtimeNS, predecessorOperationID: orig1.operationID)
        let mtimeChange = KernelNativeChange(id: "mtime-1", key: mtimeKey, baseToken: token, action: "modify",
            generation: "g2", rootIdentity: "native-root", original: orig1, parentID: "root", name: "new.pptx",
            relativePath: "new.pptx", payloadID: nil, requestedMTimeNS: mtimeNS, predecessorOperationID: orig1.operationID)
        try await store.prepareNativeChange(mtimeChange)
        let mtimeOp = KernelOperation(id: mtimeChange.timestampID, objectID: "file", generation: "g2", action: .setRemoteMTime,
            parentID: "root", name: "new.pptx", expectedRemoteRevision: replaced.revision, requestedMTimeNS: mtimeNS)
        _ = try await store.admitObjectMutation(mtimeOp, clientID: "mac", requestAlias: "mtime-1",
            context: .init(relativePath: "new.pptx", byteCount: 7, md5: payload.md5), expectedCurrentOperationID: contentStep.id)
        let timed = try await commit(store, operationID: mtimeOp.id, before: replaced)
        // Incomplete mtime must still block continuation.
        let whileIncomplete = try await store.permitsNativeModificationContinuation(nativeID: "file", baseToken: token)
        XCTAssertFalse(whileIncomplete)
        try await store.completeNativeChange(mtimeChange)

        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let afterMTime = try await reopened.permitsNativeModificationContinuation(nativeID: "file", baseToken: token)
        let wrongToken = try await reopened.permitsNativeModificationContinuation(nativeID: "file", baseToken: "unrelated")
        XCTAssertTrue(afterMTime)
        XCTAssertFalse(wrongToken)

        // Step 3: namespace-only rename with the same baseToken also preserves the chain.
        let orig2Raw = try await reopened.objectVersion("file")
        let orig2 = try XCTUnwrap(orig2Raw)
        let renameKey = try KernelNativeChange.requestKey(nativeID: "file", baseToken: token, action: "modify",
            parentID: "root", name: "final.pptx", sha256: nil, predecessorOperationID: orig2.operationID)
        let renameChange = KernelNativeChange(id: "move-2", key: renameKey, baseToken: token, action: "modify",
            generation: "g3", rootIdentity: "native-root", original: orig2, parentID: "root", name: "final.pptx",
            relativePath: "final.pptx", payloadID: nil, predecessorOperationID: orig2.operationID)
        try await reopened.prepareNativeChange(renameChange)
        let renameOp = KernelOperation(id: renameChange.moveID, objectID: "file", generation: "g3", action: .moveRemote,
            parentID: "root", name: "final.pptx", expectedRemoteRevision: timed.revision)
        _ = try await reopened.admitObjectMutation(renameOp, clientID: "mac", requestAlias: "move-2",
            context: .init(relativePath: "final.pptx", byteCount: 7, md5: payload.md5), expectedCurrentOperationID: mtimeOp.id)
        let moved2 = try await commit(reopened, operationID: renameOp.id, before: timed)
        try await reopened.completeNativeChange(renameChange)
        let afterMove = try await reopened.permitsNativeModificationContinuation(nativeID: "file", baseToken: token)
        XCTAssertTrue(afterMove)

        // Step 4: once Finder advances to the newer baseToken, the older baseToken is rejected.
        let newerToken = Data(payload.sha256.utf8).base64EncodedString()
        let orig3Raw = try await reopened.objectVersion("file")
        let orig3 = try XCTUnwrap(orig3Raw)
        let mtime2NS = mtimeNS + 1_000_000
        let mtime2Key = try KernelNativeChange.requestKey(nativeID: "file", baseToken: newerToken, action: "modify",
            parentID: "root", name: "final.pptx", sha256: nil, requestedMTimeNS: mtime2NS, predecessorOperationID: orig3.operationID)
        let mtime2Change = KernelNativeChange(id: "mtime-2", key: mtime2Key, baseToken: newerToken, action: "modify",
            generation: "g4", rootIdentity: "native-root", original: orig3, parentID: "root", name: "final.pptx",
            relativePath: "final.pptx", payloadID: nil, requestedMTimeNS: mtime2NS, predecessorOperationID: orig3.operationID)
        try await reopened.prepareNativeChange(mtime2Change)
        let mtime2Op = KernelOperation(id: mtime2Change.timestampID, objectID: "file", generation: "g4", action: .setRemoteMTime,
            parentID: "root", name: "final.pptx", expectedRemoteRevision: moved2.revision, requestedMTimeNS: mtime2NS)
        _ = try await reopened.admitObjectMutation(mtime2Op, clientID: "mac", requestAlias: "mtime-2",
            context: .init(relativePath: "final.pptx", byteCount: 7, md5: payload.md5), expectedCurrentOperationID: renameOp.id)
        _ = try await commit(reopened, operationID: mtime2Op.id, before: moved2)
        try await reopened.completeNativeChange(mtime2Change)
        let staleAfterAdvance = try await reopened.permitsNativeModificationContinuation(nativeID: "file", baseToken: token)
        XCTAssertFalse(staleAfterAdvance)
    }

    func testFastNASObjectWireMatchesJSONEncoderByteForByte() throws {
        func legacyEncode<T: Encodable>(_ value: T) throws -> Data {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
            let string = String(decoding: try encoder.encode(value), as: UTF8.self)
                .replacingOccurrences(of: "<", with: "\\u003c").replacingOccurrences(of: ">", with: "\\u003e").replacingOccurrences(of: "&", with: "\\u0026")
                .replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
            return Data(string.utf8)
        }
        var samples: [String] = [
            "", "plain/path/file.pptx", "quote\"backslash\\slash/", "html<tag>&value>",
            "line\u{2028}para\u{2029}end", "示例/（年度）测试/项目资料.pptx",
            "emoji-🚀-tab\t-nl\n-cr\r-bs\u{08}-ff\u{0c}", "\u{2027}\u{2028}\u{2029}\u{202A}"
        ]
        for scalar in 0..<32 {
            samples.append("ctrl-" + String(UnicodeScalar(scalar)!) + "-tail")
        }
        for sample in samples {
            XCTAssertEqual(try NASObjectWire.value(sample), try legacyEncode(sample), "mismatch for \(sample.debugDescription)")
        }
        for n: Int64 in [Int64.min, -1, 0, 1, 1_796_800_281_417_051_000, Int64.max] {
            XCTAssertEqual(try NASObjectWire.value(n), try legacyEncode(n))
        }
        for u: UInt64 in [0, 1, 154556397, UInt64.max] {
            XCTAssertEqual(try NASObjectWire.value(u), try legacyEncode(u))
        }
        XCTAssertEqual(try NASObjectWire.value(true), try legacyEncode(true))
        XCTAssertEqual(try NASObjectWire.value(false), try legacyEncode(false))
        let joined = try NASObjectWire.join([
            ("path", try NASObjectWire.value("a/b<c>&d.txt")),
            ("size", try NASObjectWire.value(Int64(1356199))),
            ("inode", try NASObjectWire.value(UInt64(154556397)))
        ])
        XCTAssertEqual(
            String(decoding: joined, as: UTF8.self),
            #"{"path":"a/b\u003cc\u003e\u0026d.txt","size":1356199,"inode":154556397}"#
        )
    }
    func testOnlineCloudBaselineAllowsUnrelatedWorkAndRechecksTargetBeforeReceipt() async throws {
        let (store, url) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        let hash = String(repeating: "a", count: 64)
        func cloudIntent(_ name: String) throws -> KernelBaselineIntent {
            let evidence = KernelBaselineObservation(domainID: "domain", rootIdentity: "native-root", parentID: "root",
                local: .init(objectID: name, path: name, kind: .file, presence: .placeholder, generation: "namespace:g1"),
                namespaceBase: .init(epoch: "epoch", sourceSHA256: hash, versionHint: "g1"))
            let remote = NASObjectObservation(path: name, kind: "file", device: 1, inode: 15,
                size: 6, mtime_ns: 1, ctime_ns: 2, sha256: hash, md5: String(repeating: "b", count: 32))
            let request = NASBaselineImport(scope: "scope", client: "mac", decision: "import-" + name, nativeID: name,
                parent: root.receipt.object.id, localGeneration: "namespace:g1", localPresence: "placeholder", localSHA256: "",
                evidenceDigest: try evidence.evidenceDigest(), expected: remote)
            return .init(observation: evidence, request: request)
        }
        let intent = try cloudIntent("cloud")
        let evidence = intent.observation, request = intent.request
        let otherDirectory = KernelOperation(id: "other-work", objectID: "other", generation: "g1",
            action: .createDirectory, parentID: "root", name: "unrelated")
        _ = try await store.admitObjectMutation(otherDirectory, clientID: "mac", requestAlias: "other",
            context: .init(relativePath: "unrelated", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
        // A reservation for the second file must still hold the entire page,
        // even when the first candidate passes every guard.
        do {
            _ = try await store.prepareNamespaceBaselineIntents([intent, try cloudIntent("UNRELATED")], online: true)
            XCTFail("case-equivalent outstanding create must hold the page")
        } catch KernelError.inFlight {}
        let firstIntent = try await store.baselineIntent(objectID: "cloud")
        XCTAssertNil(firstIntent)
        let prepared = try await store.prepareNamespaceBaselineImport(intent, online: true)
        XCTAssertEqual(prepared, intent)

        // A replacement callback may arrive on another ledger connection
        // while the service is processing the previously prepared request.
        let callback = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        try await callback.retainNativePayload(.init(id: "edited", requestID: "cloud", captureID: "capture",
            sha256: hash, md5: String(repeating: "b", count: 32), byteCount: 6))
        let digest = try request.requestDigest()
        let receipt = NASBaselineReceipt(decision: request.decision, request_digest: digest,
            object: .init(id: request.remoteID, client: "mac", native_id: "cloud", parent: request.parent,
                revision: digest, observation: request.expected, deleted: false))
        do {
            try await store.importBaseline(.init(observation: evidence, request: request, receipt: receipt), online: true)
            XCTFail("A newly protected callback on the target must hold the baseline")
        } catch KernelError.inFlight { }
        do {
            _ = try await store.prepareNamespaceBaselineIntents([intent], online: true)
            XCTFail("Online batch preparation must preserve the pending callback")
        } catch KernelError.inFlight { }
        do {
            try await store.importBaselineBatch([.init(observation: evidence, request: request, receipt: receipt)], online: true)
            XCTFail("Online batch adoption must preserve the pending callback")
        } catch KernelError.inFlight { }
        let version = try await store.objectVersion("cloud")
        let stillPrepared = try await store.baselineIntent(objectID: "cloud")
        let payload = try await store.nativePayload("edited")
        XCTAssertNil(version)
        XCTAssertEqual(stillPrepared, intent)
        XCTAssertNotNil(payload)
    }

    func testSchemaFiveUpgradePreservesImportedBaselineAndRegistersParents() async throws {
        let (store, url) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        let originalID = await store.ledgerID
        var handle: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let raw = try XCTUnwrap(handle)
        XCTAssertEqual(sqlite3_exec(raw, "DROP INDEX object_version_live_parent; DROP TRIGGER provisional_retired_protected_capture; DROP TRIGGER provisional_retired_operation; DROP TRIGGER provisional_retired_native_change; DROP TRIGGER provisional_retired_payload_attach; DROP TRIGGER provisional_retired_payload_insert; DROP TRIGGER provisional_retired_baseline; DROP TABLE provisional_local_creations; DROP TABLE provisional_capture_retirements; DROP TABLE provisional_capture_slots; DROP TABLE provisional_presentations; DROP TABLE provisional_object_bindings; DROP TABLE provisional_identity_conflicts; DROP TABLE provisional_replay_conflicts; DROP TABLE provisional_reservations; DROP TABLE provisional_contexts; DROP TABLE discovery_imports; DROP TABLE discovery_resolutions; DROP TABLE discovery_inbox; DROP TABLE discovery_cursors; DROP TABLE native_identity_bindings; DROP TABLE legacy_obligation_objects; DROP TABLE legacy_obligation_paths; DROP TABLE legacy_obligations; DROP TABLE legacy_migration; DROP TABLE remote_publications; DROP TABLE remote_inbox; DROP TABLE remote_cursors; DROP TABLE native_changes; DROP TABLE object_receipts; DROP TABLE object_versions; DELETE FROM parents; PRAGMA user_version=5;", nil, nil, nil), SQLITE_OK)
        try restoreLegacyOperationsSchema(raw)
        sqlite3_close(raw)
        XCTAssertThrowsError(try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain"))
        let migrated = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", migrateV5: true)
        let version = try await migrated.objectVersion("root"); XCTAssertEqual(version?.record, root.receipt.object)
        let afterID = await migrated.ledgerID; XCTAssertEqual(afterID, originalID)
        let new = KernelOperation(id: "new", objectID: "new", generation: "g1", action: .createDirectory, parentID: "root", name: "new")
        _ = try await migrated.admitObjectMutation(new, clientID: "mac", requestAlias: "new", context: .init(relativePath: "new", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
        let lease = try await migrated.claim(owner: "owner"); XCTAssertEqual(lease?.operation.id, "new")
    }
    func testStaleBaselineCannotAdmitNewWorkOrLoseProtectedBody() async throws {
        let (store, _) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        _ = try await importItem(store, id: "file", path: "file", parent: root, file: true)
        let payload = KernelNativePayload(id: "payload", requestID: "request", captureID: "capture", sha256: String(repeating: "c", count: 64), md5: String(repeating: "d", count: 32), byteCount: 7)
        try await store.retainNativePayload(payload)
        let stale = KernelOperation(id: "stale", objectID: "file", generation: "g2", action: .uploadChange, parentID: "root", name: "file", expectedRemoteRevision: String(repeating: "0", count: 64), contentSHA256: payload.sha256, captureID: "capture")
        do {
            _ = try await store.admitObjectMutation(stale, clientID: "mac", requestAlias: "alias", payloadID: "payload", context: .init(relativePath: "file", byteCount: 7, md5: payload.md5), expectedCurrentOperationID: nil)
            XCTFail("stale baseline accepted")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let operation = try await store.operation("stale"); XCTAssertNil(operation)
        let captures = try await store.retainedCaptureIDs(); XCTAssertEqual(captures, ["capture"])
    }
    func testSchemaSixUpgradePreservesCurrentVersionAndRequiresExplicitApprovalFlag() async throws {
        let (store, url) = try store()
        _ = try await importItem(store, id: "root", path: "", parent: nil)
        let original = try await store.objectVersion("root")
        var handle: OpaquePointer?; XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "DROP INDEX object_version_deleted_paths; DROP INDEX object_version_live_parent; DROP TRIGGER provisional_retired_protected_capture; DROP TRIGGER provisional_retired_operation; DROP TRIGGER provisional_retired_native_change; DROP TRIGGER provisional_retired_payload_attach; DROP TRIGGER provisional_retired_payload_insert; DROP TRIGGER provisional_retired_baseline; DROP TABLE provisional_local_creations; DROP TABLE provisional_capture_retirements; DROP TABLE provisional_capture_slots; DROP TABLE provisional_presentations; DROP TABLE provisional_object_bindings; DROP TABLE provisional_identity_conflicts; DROP TABLE provisional_replay_conflicts; DROP TABLE provisional_reservations; DROP TABLE provisional_contexts; DROP TABLE discovery_imports; DROP TABLE discovery_resolutions; DROP TABLE discovery_inbox; DROP TABLE discovery_cursors; DROP TABLE native_identity_bindings; DROP TABLE legacy_obligation_objects; DROP TABLE legacy_obligation_paths; DROP TABLE legacy_obligations; DROP TABLE legacy_migration; DROP TABLE remote_publications; DROP TABLE remote_inbox; DROP TABLE remote_cursors; DROP TABLE native_changes; PRAGMA user_version=6;", nil, nil, nil), SQLITE_OK)
        try restoreLegacyOperationsSchema(handle)
        sqlite3_close(handle)
        XCTAssertThrowsError(try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain"))
        let migrated = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", migrateV6: true)
        let version = try await migrated.objectVersion("root"), changes = try await migrated.pendingNativeChanges()
        XCTAssertEqual(version, original); XCTAssertTrue(changes.isEmpty)
    }

    func testTimestampIntentSurvivesRestartAndCannotBeAcknowledgedWithoutReceipt() async throws {
        let (store, url) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        let dir = try await importItem(store, id: "dir", path: "dir", parent: root)
        _ = try await importItem(store, id: "file", path: "dir/file", parent: dir, file: true)
        let original = try await store.objectVersion("file")!
        let oldKey = try KernelNativeChange.requestKey(nativeID: "file", baseToken: "base", action: "modify", parentID: "dir", name: "file", sha256: nil)
        let timestamp: Int64 = 1_793_527_315_678_730_831
        let key = try KernelNativeChange.requestKey(nativeID: "file", baseToken: "base", action: "modify", parentID: "dir", name: "file", sha256: nil, requestedMTimeNS: timestamp)
        let otherKey = try KernelNativeChange.requestKey(nativeID: "file", baseToken: "base", action: "modify", parentID: "dir", name: "file", sha256: nil, requestedMTimeNS: timestamp + 1)
        XCTAssertNotEqual(key, oldKey); XCTAssertNotEqual(key, otherKey)
        let change = KernelNativeChange(id: "timestamp", key: key, baseToken: "base", action: "modify", generation: "g2", rootIdentity: "root-identity", original: original, parentID: "dir", name: "file", relativePath: "dir/file", payloadID: nil, requestedMTimeNS: timestamp)
        var legacyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(change)) as? [String: Any])
        legacyJSON.removeValue(forKey: "requestedMTimeNS")
        let decodedLegacy = try JSONDecoder().decode(KernelNativeChange.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        XCTAssertNil(decodedLegacy.requestedMTimeNS)
        try await store.prepareNativeChange(change)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let saved = try await reopened.nativeChange(key: key)
        XCTAssertEqual(saved, change)
        do { try await reopened.completeNativeChange(change); XCTFail("timestamp was acknowledged without a receipt") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
        let move = KernelOperation(id: "parent-move", objectID: "dir", generation: "g2", action: .moveRemote, parentID: "root", name: "other", expectedRemoteRevision: dir.receipt.object.revision)
        do {
            _ = try await reopened.admitObjectMutation(move, clientID: "mac", requestAlias: "move", context: .init(relativePath: "other", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
            XCTFail("parent moved while timestamp intent was unresolved")
        } catch { XCTAssertEqual(error as? KernelError, .inFlight) }
        let pending = try await reopened.pendingNativeChanges()
        XCTAssertEqual(pending, [change])
        let timeOperation = KernelOperation(id: change.timestampID, objectID: "file", generation: "g2", action: .setRemoteMTime,
            parentID: "dir", name: "file", expectedRemoteRevision: original.record.revision, requestedMTimeNS: timestamp)
        _ = try await reopened.admitObjectMutation(timeOperation, clientID: "mac", requestAlias: "mtime", context: .init(relativePath: "dir/file", byteCount: 6, md5: original.record.observation.md5), expectedCurrentOperationID: nil)
        let savedRequest = try await reopened.boundObjectMutation(operationID: timeOperation.id)
        let bound = try XCTUnwrap(savedRequest)
        let wrongRecord = NASObjectRecord(id: bound.object_id, client: bound.client, native_id: bound.native_id, parent: bound.parent,
            revision: try bound.requestDigest(), observation: original.record.observation, deleted: false)
        let wrongReceipt = NASObjectMutationReceipt(operation: bound.operation, request_digest: try bound.requestDigest(), object: wrongRecord)
        XCTAssertThrowsError(try wrongReceipt.validate(for: bound))
        let record = try await commit(reopened, operationID: timeOperation.id, before: original.record)
        XCTAssertEqual(record.observation.mtime_ns, timestamp)
        try await reopened.completeNativeChange(change)
        let remaining = try await reopened.pendingNativeChanges()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testTimestampWireDigestMatchesNASAndRequiresTimestamp() throws {
        struct OldWork: Encodable {
            let objectID, generation: String
            let action: ReconciliationAction
            let parentID, name: String
            let expectedRemoteRevision, contentSHA256: String?
        }
        let old = OldWork(objectID: "file", generation: "g1", action: .moveRemote, parentID: "parent", name: "file", expectedRemoteRevision: "rev", contentSHA256: nil)
        let operation = KernelOperation(id: "move", objectID: "file", generation: "g1", action: .moveRemote, parentID: "parent", name: "file", expectedRemoteRevision: "rev")
        XCTAssertEqual(try operation.workDigest(), try KernelEncoding.digest(old))
        let request = NASObjectMutation(scope: "scope", client: "mac", operation: "mtime", action: "set-mtime", nativeID: "file",
            expectedRevision: "6da0633528deaa0144e7b058315f0b753ec0b945163a72bf96a0d18180f9de0d", parent: "parent", name: "file", mtimeNS: 1_793_527_315_678_730_000)
        XCTAssertEqual(try request.requestDigest(), "307a51f1370094fd88a26b637279dfad89c34d6e0d2836a02be59435dec986e1")
        let missing = NASObjectMutation(scope: "scope", client: "mac", operation: "mtime", action: "set-mtime", nativeID: "file",
            expectedRevision: "6da0633528deaa0144e7b058315f0b753ec0b945163a72bf96a0d18180f9de0d", parent: "parent", name: "file")
        XCTAssertThrowsError(try missing.wireData())
    }

    func testNativeIntentBlocksConflictingWorkBetweenItsMoveAndContentSteps() async throws {
        let (store, url) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        let dir = try await importItem(store, id: "dir", path: "dir", parent: root)
        _ = try await importItem(store, id: "file", path: "dir/file", parent: dir, file: true)
        let body = KernelNativePayload(id: "body", requestID: "callback", captureID: "body", sha256: String(repeating: "c", count: 64), md5: String(repeating: "d", count: 32), byteCount: 7)
        try await store.retainNativePayload(body)
        let original = try await store.objectVersion("file")!
        let key = try KernelNativeChange.requestKey(nativeID: "file", baseToken: "base", action: "modify", parentID: "dir", name: "renamed", sha256: body.sha256)
        let change = KernelNativeChange(id: "callback", key: key, baseToken: "base", action: "modify", generation: "g2", rootIdentity: "root-identity",
            original: original, parentID: "dir", name: "renamed", relativePath: "dir/renamed", payloadID: body.id)
        let usableBefore = try await store.canConfirmCurrentBody(original)
        XCTAssertTrue(usableBefore)
        try await store.prepareNativeChange(change)
        let usableDuring = try await store.canConfirmCurrentBody(original)
        XCTAssertFalse(usableDuring)
        let move = KernelOperation(id: change.moveID, objectID: "file", generation: "g2", action: .moveRemote, parentID: "dir", name: "renamed", expectedRemoteRevision: original.record.revision)
        _ = try await store.admitObjectMutation(move, clientID: "mac", requestAlias: "move", context: .init(relativePath: "dir/renamed", byteCount: 6, md5: original.record.observation.md5), expectedCurrentOperationID: nil)
        let moved = try await commit(store, operationID: move.id, before: original.record)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let saved = try await reopened.nativeChange(key: key); XCTAssertEqual(saved, change)
        let parentMove = KernelOperation(id: "parent-move", objectID: "dir", generation: "parent-g2", action: .moveRemote, parentID: "root", name: "elsewhere", expectedRemoteRevision: dir.receipt.object.revision)
        do {
            _ = try await reopened.admitObjectMutation(parentMove, clientID: "mac", requestAlias: "parent-move", context: .init(relativePath: "elsewhere", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
            XCTFail("parent moved during incomplete native change")
        } catch { XCTAssertEqual(error as? KernelError, .inFlight) }
        do { try await reopened.completeNativeChange(change); XCTFail("lost body step") } catch { XCTAssertEqual(error as? KernelError, .notReady) }
        let replace = KernelOperation(id: change.contentID, objectID: "file", generation: "g2", action: .uploadChange, parentID: "dir", name: "renamed", expectedRemoteRevision: moved.revision, contentSHA256: body.sha256, captureID: body.captureID)
        _ = try await reopened.admitObjectMutation(replace, clientID: "mac", requestAlias: "contents", payloadID: body.id, context: .init(relativePath: "dir/renamed", byteCount: 7, md5: body.md5), expectedCurrentOperationID: move.id)
        _ = try await commit(reopened, operationID: replace.id, before: moved)
        try await reopened.completeNativeChange(change)
        let obsolete = try await reopened.canConfirmCurrentBody(original)
        XCTAssertFalse(obsolete)
        let continuation = try await reopened.permitsNativeModificationContinuation(nativeID: "file", baseToken: "base")
        XCTAssertTrue(continuation)
        _ = try await reopened.admitObjectMutation(parentMove, clientID: "mac", requestAlias: "parent-move", context: .init(relativePath: "elsewhere", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
        let retained = try await reopened.retainedCaptureIDs(); XCTAssertTrue(retained.contains("body"))
    }

    func testExistingChildCanImportUnderANewlyCreatedParentWithoutInventedHistoricalReceipt() async throws {
        let (store, _) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        let operation = KernelOperation(id: "mkdir", objectID: "new-parent", generation: "g-created", action: .createDirectory, parentID: "root", name: "new")
        try await store.admitObjectMutation(operation, clientID: "mac", requestAlias: "mkdir", context: .init(relativePath: "new", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
        let parent = try await commit(store, operationID: operation.id, before: root.receipt.object)
        let historical = try await store.importedBaseline(objectID: "new-parent")
        XCTAssertNil(historical)
        do { _ = try await store.baselineParent("new-parent", rootIdentity: "wrong-root", clientID: "mac"); XCTFail("wrong root") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let observation = NASObjectObservation(path: "new/child", kind: "directory", device: 1, inode: 400, size: 0, mtime_ns: 1, ctime_ns: 2, sha256: "", md5: "")
        let local = KernelBaselineObservation(domainID: "domain", rootIdentity: "native-root", parentID: "new-parent", local: .init(objectID: "child", path: "new/child", kind: .directory, presence: .materialized, generation: "child-generation"))
        let request = NASBaselineImport(scope: "scope", client: "mac", decision: "import-child", nativeID: "child", parent: parent.id, localGeneration: "child-generation", localPresence: "materialized", localSHA256: "", evidenceDigest: try local.evidenceDigest(), expected: observation)
        let digest = try request.requestDigest()
        let receipt = NASBaselineReceipt(decision: request.decision, request_digest: digest, object: .init(id: request.remoteID, client: "mac", native_id: "child", parent: parent.id, revision: digest, observation: observation, deleted: false))
        try await store.prepareBaselineImport(.init(observation: local, request: request))
        try await store.importBaseline(.init(observation: local, request: request, receipt: receipt))
        let child = try await store.objectVersion("child")
        XCTAssertEqual(child?.parentID, "new-parent")
        XCTAssertEqual(child?.record, receipt.object)
    }

    func testExistingChildCanImportUnderTheCurrentPathOfMovedParent() async throws {
        let (store, _) = try store()
        let root = try await importItem(store, id: "root", path: "", parent: nil)
        let directory = try await importItem(store, id: "dir", path: "dir", parent: root)
        let move = KernelOperation(id: "move", objectID: "dir", generation: "g2", action: .moveRemote,
            parentID: "root", name: "renamed", expectedRemoteRevision: directory.receipt.object.revision)
        _ = try await store.admitObjectMutation(move, clientID: "mac", requestAlias: "move",
            context: .init(relativePath: "renamed", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
        _ = try await commit(store, operationID: "move", before: directory.receipt.object)
        let child = try await importItem(store, id: "child", path: "renamed/child", parent: directory)
        let current = try await store.objectVersion("child")
        XCTAssertEqual(current?.record, child.receipt.object)
        let original = try await store.importedBaseline(objectID: "dir")
        XCTAssertEqual(original, directory)
    }

    actor RecoveryTransport: NASObjectTransport {
        enum Mode { case absent, committed, prepared, race, failedStatus }
        let mode: Mode
        let receipt: NASObjectMutationReceipt
        var requests: [NASObjectMutation] = []
        var snapshots: [Bool] = []
        init(_ mode: Mode, _ receipt: NASObjectMutationReceipt) { self.mode = mode; self.receipt = receipt }
        func objectRecord(scope: String, client: String, objectID: String) async throws -> NASObjectRecord { throw KernelError.notReady }
        func observeObject(scope: String, client: String, path: String) async throws -> NASObjectObservation { throw KernelError.notReady }
        func importBaseline(_ request: NASBaselineImport) async throws -> NASBaselineReceipt { throw KernelError.notReady }
        func objectMutationStatus(_ request: NASObjectMutation) async throws -> NASObjectMutationStatus {
            switch mode {
            case .failedStatus: throw KernelError.notReady
            case .committed: return .init(state:"committed",receipt:receipt)
            case .prepared: return .init(state:"prepared",receipt:nil)
            case .absent, .race: return .absent
            }
        }
        func applyObjectMutation(_ request: NASObjectMutation, snapshot: NASFileSnapshot?) async throws -> NASObjectMutationReceipt {
            try receipt.validate(for: request)
            requests.append(request); snapshots.append(snapshot != nil)
            // In race mode a first sender has committed after status. Apply
            // returns that exact receipt, as the actual NAS digest journal does.
            return receipt
        }
        func sent() -> ([NASObjectMutation],[Bool]) { (requests,snapshots) }
    }
    func recoveryFixture() async throws -> (SyncKernelStore, KernelLease, NASObjectMutation, NASObjectMutationReceipt, URL) {
        let (store, url) = try store()
        let root = try await importItem(store,id:"root",path:"",parent:nil)
        let data = Data("abc".utf8), sha = KernelEncoding.hash(data)
        let body = url.deletingLastPathComponent().appendingPathComponent("capture")
        try data.write(to:body)
        let payload = KernelNativePayload(id:"payload",requestID:"request",captureID:"capture",sha256:sha,md5:"900150983cd24fb0d6963f7d28e17f72",byteCount:3)
        try await store.retainNativePayload(payload)
        let operation = KernelOperation(id:"original-operation",objectID:"original-native-id",generation:"g",action:.uploadNew,parentID:"root",name:"new-file",contentSHA256:sha,captureID:"capture")
        _ = try await store.admitObjectMutation(operation,clientID:"mac",requestAlias:"request",payloadID:"payload",context:.init(relativePath:"new-file",byteCount:3,md5:payload.md5),expectedCurrentOperationID:nil)
        let first = try await store.claim(owner:"first",operationID:operation.id)!
        try await store.markSent(first);try await store.requestFailed(first)
        let checking = try await store.claimUncertain(owner:"recovery",operationID:operation.id)!
        let request = try await store.boundObjectMutation(operationID:operation.id)!
        let record = NASObjectRecord(id:request.object_id,client:request.client,native_id:request.native_id,parent:root.receipt.object.id,
            revision:try request.requestDigest(),observation:.init(path:"new-file",kind:"file",device:1,inode:900,size:3,mtime_ns:1,ctime_ns:2,sha256:sha,md5:payload.md5),deleted:false)
        return (store,checking,request,.init(operation:request.operation,request_digest:try request.requestDigest(),object:record),body)
    }
    func testExplicitRemoteAbsenceReplaysSameOperationWithProtectedBody() async throws {
        let (store,lease,request,receipt,body) = try await recoveryFixture()
        let transport = RecoveryTransport(.absent,receipt)
        try await NASObjectExecution.recover(lease,store:store,transport:transport,protectedBody:body,checkWriterFence:{})
        let sent = await transport.sent(), state = try await store.operationState(request.operation)
        XCTAssertEqual(sent.0,[request]);XCTAssertEqual(sent.1,[true]);XCTAssertEqual(state,"committed")
        let saved = try await store.objectMutationReceipt(operationID:request.operation)
        XCTAssertEqual(saved,receipt)
    }

    func testCorroboratedCallbackCannotSendAfterSourceProofIsRevoked() async throws {
        let (store, url) = try store()
        let root = try await importItem(store,id:"root",path:"",parent:nil)
        let bytes = Data("abc".utf8), sha = KernelEncoding.hash(bytes), md5 = "900150983cd24fb0d6963f7d28e17f72"
        let body = url.deletingLastPathComponent().appendingPathComponent("corroborated-capture")
        try bytes.write(to:body)
        let observed = KernelNativePayload(id:"observed-direct",requestID:"observation",captureID:"corroborated-capture",sha256:sha,md5:md5,byteCount:3,origin:.localObservation)
        let callback = KernelNativePayload(id:"callback-direct",requestID:"finder-request",captureID:"callback-body",sha256:sha,md5:md5,byteCount:3)
        try await store.retainNativePayload(observed); try await store.retainNativePayload(callback)
        let op = KernelOperation(id:"rebuild-local-direct",objectID:"new",generation:"current-generation",action:.uploadNew,
            parentID:"root",name:"new",contentSHA256:sha,captureID:observed.captureID,sourceNativeID:"finder-request")
        _ = try await store.admitObjectMutation(op,clientID:"mac",requestAlias:op.id,payloadID:observed.id,
            context:.init(relativePath:"new",byteCount:3,md5:md5),expectedCurrentOperationID:nil,
            nativeIdentity:.init(rootIdentity:"root-inode",localIdentity:"file-inode",nativeID:"new"))
        _ = try await store.attachObservedCreationCallback(rootIdentity:"root-inode",localIdentity:"file-inode",nativeID:"new",
            observedGeneration:op.generation,parentID:"root",name:"new",relativePath:"new",callbackPayloadID:callback.id)
        let requestValue = try await store.boundObjectMutation(operationID:op.id)
        let request = try XCTUnwrap(requestValue)
        let record = NASObjectRecord(id:request.object_id,client:request.client,native_id:request.native_id,parent:root.receipt.object.id,
            revision:try request.requestDigest(),observation:.init(path:"new",kind:"file",device:1,inode:901,size:3,mtime_ns:1,ctime_ns:2,sha256:sha,md5:md5),deleted:false)
        let transport = RecoveryTransport(.absent,.init(operation:request.operation,request_digest:try request.requestDigest(),object:record))
        let firstValue = try await store.claim(owner:"callback",operationID:op.id)
        let first = try XCTUnwrap(firstValue)
        do { try await NASObjectExecution.run(first,store:store,protectedBody:body,transport:transport,checkWriterFence:{ throw KernelError.notReady });XCTFail("revoked proof sent") } catch {}
        let afterRevocation = await transport.sent(); XCTAssertTrue(afterRevocation.0.isEmpty)
        let reopened = try SyncKernelStore(url:url,scopeID:"scope",domainID:"domain")
        let secondValue = try await reopened.claim(owner:"recovery",operationID:op.id)
        let second = try XCTUnwrap(secondValue)
        do { try await NASObjectExecution.run(second,store:reopened,protectedBody:body,transport:transport,checkWriterFence:{ throw KernelError.notReady });XCTFail("restart inherited proof") } catch {}
        let afterRestart = await transport.sent(); XCTAssertTrue(afterRestart.0.isEmpty)
        let thirdValue = try await reopened.claim(owner:"new-proof",operationID:op.id)
        let third = try XCTUnwrap(thirdValue)
        try await NASObjectExecution.run(third,store:reopened,protectedBody:body,transport:transport,checkWriterFence:{})
        let afterNewProof = await transport.sent(); XCTAssertEqual(afterNewProof.0.count,1)
    }
    func testAbsentRecoveryNeverSendsMissingChangedBodyOrAfterFenceRevocation() async throws {
        for condition in ["missing","changed","fenced"] {
            let (store,lease,_,receipt,body) = try await recoveryFixture()
            let transport = RecoveryTransport(.absent,receipt)
            if condition == "changed" { try Data("edited".utf8).write(to:body) }
            do {
                try await NASObjectExecution.recover(lease,store:store,transport:transport,protectedBody:condition == "missing" ? nil : body,
                    checkWriterFence:{ if condition == "fenced" { throw KernelError.staleLease } })
                XCTFail("unsafe recovery sent")
            } catch {}
            let sent = await transport.sent(), state = try await store.operationState(lease.operation.id)
            XCTAssertTrue(sent.0.isEmpty);XCTAssertEqual(state,"uncertain")
        }
    }
    func testRecoveryUsesCommittedReceiptWithoutBodyAndPreparedJournalWithoutResendingBody() async throws {
        for mode: RecoveryTransport.Mode in [.committed,.prepared,.race,.failedStatus] {
            let (store,lease,request,receipt,body) = try await recoveryFixture()
            let transport = RecoveryTransport(mode,receipt)
            if mode == .failedStatus {
                do { try await NASObjectExecution.recover(lease,store:store,transport:transport,protectedBody:body,checkWriterFence:{});XCTFail() } catch {}
                let sent = await transport.sent();XCTAssertTrue(sent.0.isEmpty)
                continue
            }
            try await NASObjectExecution.recover(lease,store:store,transport:transport,protectedBody:mode == .race ? body:nil,checkWriterFence:{})
            let sent = await transport.sent()
            XCTAssertEqual(sent.0,mode == .committed ? []:[request])
            XCTAssertEqual(sent.1,mode == .committed ? []:[mode == .race])
        }
    }

}
