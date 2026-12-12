import XCTest
import SQLite3
@testable import BinDriveSyncKernel

final class BaselineImportTests: XCTestCase, @unchecked Sendable {
    func testNamespaceBatchRollsBackOnConflictAndReusesSavedDecisions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("ledger.sqlite")
        let store = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        let root = try sample()
        func draft(_ id: String, _ decision: String, _ inode: UInt64) throws -> KernelBaselineIntent {
            let proof = KernelNamespaceBaselineProof(epoch: "epoch", sourceSHA256: String(repeating: "a", count: 64), versionHint: "folder-tag")
            let observation = KernelBaselineObservation(domainID: "domain", rootIdentity: root.observation.rootIdentity,
                parentID: root.request.native_id, local: .init(objectID: id, path: id, kind: .directory,
                    presence: .placeholder, generation: "namespace:" + proof.versionHint), namespaceBase: proof)
            let remote = NASObjectObservation(path: id, kind: "directory", device: 1, inode: inode, size: 0,
                                              mtime_ns: 10, ctime_ns: 11, sha256: "", md5: "")
            return .init(observation: observation, request: .init(scope: "scope", client: "mac", decision: decision,
                nativeID: id, parent: root.receipt.object.id, localGeneration: observation.local.generation,
                localPresence: "placeholder", localSHA256: "", evidenceDigest: try observation.evidenceDigest(), expected: remote))
        }
        let saved = try draft("saved", "old-decision", 10)
        let fresh = try draft("fresh", "fresh-decision", 20)
        _ = try await store.prepareNamespaceBaselineImport(saved)
        do {
            _ = try await store.prepareNamespaceBaselineIntents([fresh, draft("saved", "conflict", 30)])
            XCTFail("A changed object must roll back the batch")
        } catch KernelError.conflict {}
        let absent = try await store.baselineIntent(objectID: "fresh")
        XCTAssertNil(absent)
        let retried = try await store.prepareNamespaceBaselineIntents([fresh, draft("saved", "retry", 10)])
        XCTAssertEqual(retried, [fresh, saved])
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let persisted = try await reopened.baselineIntent(objectID: "fresh")
        XCTAssertEqual(persisted, fresh)
    }

    func testConcurrentNamespacePreparationReusesOnlyIdenticalEvidence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("ledger.sqlite")
        let first = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        let second = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let root = try sample()
        try await first.prepareBaselineImport(.init(observation: root.observation, request: root.request))
        try await first.importBaseline(root)
        let proof = KernelNamespaceBaselineProof(epoch: "epoch", sourceSHA256: String(repeating: "a", count: 64), versionHint: "folder-tag")
        let observation = KernelBaselineObservation(domainID: "domain", rootIdentity: root.observation.rootIdentity,
            parentID: root.request.native_id, local: .init(objectID: "folder", path: "folder", kind: .directory,
                presence: .placeholder, generation: "namespace:" + proof.versionHint), namespaceBase: proof)
        func draft(decision: String, inode: UInt64 = 10, expectedRevision: String? = nil) throws -> KernelBaselineIntent {
            let remote = NASObjectObservation(path: "folder", kind: "directory", device: 1, inode: inode,
                size: 0, mtime_ns: 10, ctime_ns: 11, sha256: "", md5: "")
            return .init(observation: observation, request: .init(scope: "scope", client: "mac", decision: decision,
                nativeID: "folder", parent: root.receipt.object.id, localGeneration: observation.local.generation,
                localPresence: "placeholder", localSHA256: "", evidenceDigest: try observation.evidenceDigest(),
                expected: remote, expectedRevision: expectedRevision))
        }
        let firstDraft = try draft(decision: "callback-1")
        let secondDraft = try draft(decision: "callback-2")
        async let left = first.prepareNamespaceBaselineImport(firstDraft)
        async let right = second.prepareNamespaceBaselineImport(secondDraft)
        let (saved, reused) = try await (left, right)
        XCTAssertEqual(saved, reused)
        XCTAssertTrue(saved == firstDraft || saved == secondDraft)

        for conflicting in [try draft(decision: "new-identity", inode: 20),
                            try draft(decision: "new-revision", expectedRevision: String(repeating: "b", count: 64))] {
            do {
                _ = try await second.prepareNamespaceBaselineImport(conflicting)
                XCTFail("Different evidence must not reuse or replace the saved request")
            } catch KernelError.conflict {}
        }
        let stored = try await second.baselineIntent(objectID: "folder")
        XCTAssertEqual(stored, saved)
        let digest = try saved.request.requestDigest()
        let receipt = NASBaselineReceipt(decision: saved.request.decision, request_digest: digest,
            object: .init(id: saved.request.remoteID, client: "mac", native_id: "folder", parent: saved.request.parent,
                revision: digest, observation: saved.request.expected, deleted: false))
        let baseline = KernelImportedBaseline(observation: saved.observation, request: saved.request, receipt: receipt)
        try await first.importBaseline(baseline)
        try await second.importBaseline(baseline)
        let version = try await second.objectVersion("folder")
        XCTAssertEqual(version?.record, receipt.object)
    }

    func testNamespaceBaseIsExplicitAndNeverClaimsCurrentEditedBodyOrNativeAck() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let store = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        let root = try sample()
        try await store.prepareBaselineImport(.init(observation: root.observation, request: root.request)); try await store.importBaseline(root)
        let remote = NASObjectObservation(path: "file", kind: "file", device: 1, inode: 3, size: 4, mtime_ns: 5, ctime_ns: 6,
            sha256: String(repeating: "a", count: 64), md5: String(repeating: "b", count: 32))
        let hint = "nas-observed-" + String(repeating: "c", count: 64)
        let proof = KernelNamespaceBaselineProof(epoch: "new-epoch", sourceSHA256: String(repeating: "d", count: 64), versionHint: hint)
        let observation = KernelBaselineObservation(domainID: "domain", rootIdentity: root.observation.rootIdentity, parentID: root.request.native_id,
            local: .init(objectID: "file", path: "file", kind: .file, presence: .placeholder, generation: "namespace:" + hint), namespaceBase: proof)
        let request = NASBaselineImport(scope: "scope", client: "mac", decision: "namespace", nativeID: "file", parent: root.receipt.object.id,
            localGeneration: observation.local.generation, localPresence: "placeholder", localSHA256: "", evidenceDigest: try observation.evidenceDigest(), expected: remote)
        let receipt = NASBaselineReceipt(decision: request.decision, request_digest: try request.requestDigest(),
            object: .init(id: request.remoteID, client: "mac", native_id: "file", parent: request.parent, revision: try request.requestDigest(), observation: remote, deleted: false))
        try await store.prepareBaselineImport(.init(observation: observation, request: request))
        try await store.importBaseline(.init(observation: observation, request: request, receipt: receipt))
        let state = try await store.objectState("file"); XCTAssertNil(state)
        let imported = try await store.importedBaseline(objectID: "file"); XCTAssertEqual(imported?.observation.namespaceBase, proof)
        let bad = KernelBaselineObservation(domainID: "domain", rootIdentity: root.observation.rootIdentity, parentID: root.request.native_id,
            local: .init(objectID: "file", path: "file", kind: .file, presence: .materialized, generation: observation.local.generation, sha256: remote.sha256), namespaceBase: proof)
        XCTAssertThrowsError(try KernelBaselineIntent(observation: bad, request: request).validate(scope: "scope", domain: "domain"))
    }
    func testRebindUsesNewMacRootWhileRetainingExactNASVersion() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let old = try sample()
        let native = KernelBaselineObservation(domainID: "domain", rootIdentity: "new-root", parentID: nil,
            local: .init(objectID: old.request.native_id, path: "", kind: .directory, presence: .materialized, generation: "new-root"))
        let request = NASBaselineImport(scope: "scope", client: "mac", decision: "rebind", nativeID: old.request.native_id, parent: "",
            localGeneration: "new-root", localPresence: "materialized", localSHA256: "", evidenceDigest: try native.evidenceDigest(),
            expected: old.receipt.object.observation, expectedRevision: old.receipt.object.revision)
        let receipt = NASBaselineReceipt(decision: request.decision, request_digest: try request.requestDigest(), object: old.receipt.object)
        try receipt.validate(for: request)
        let store = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        try await store.prepareBaselineImport(.init(observation: native, request: request))
        try await store.importBaseline(.init(observation: native, request: request, receipt: receipt))
        let baseline = try await store.importedBaseline(objectID: request.native_id)
        XCTAssertEqual(baseline?.observation.rootIdentity, "new-root")
        XCTAssertEqual(baseline?.receipt.object, old.receipt.object)
        let state = try await store.objectState(request.native_id); XCTAssertNil(state)
        let wrong = NASBaselineReceipt(decision: request.decision, request_digest: receipt.request_digest,
            object: .init(id: receipt.object.id, client: "mac", native_id: request.native_id, parent: "", revision: receipt.request_digest,
                          observation: receipt.object.observation, deleted: false))
        XCTAssertThrowsError(try wrong.validate(for: request))
    }

    func testRebindWireDigestMatchesNASWithoutChangingOldImportContract() throws {
        let expected = NASObjectObservation(path: "", kind: "directory", device: 1, inode: 2, size: 0, mtime_ns: 3, ctime_ns: 4, sha256: "", md5: "")
        let request = NASBaselineImport(scope: "scope", client: "mac", decision: "rebind", nativeID: "root", parent: "",
            localGeneration: "new-root", localPresence: "materialized", localSHA256: "", evidenceDigest: String(repeating: "a", count: 64),
            expected: expected, expectedRevision: String(repeating: "b", count: 64))
        XCTAssertEqual(try request.requestDigest(), "416efa757037a7f04cb44c5f1c95ff3a34ee7745a45102d43bb4fbc46799ad1a")
        let invalid = NASBaselineImport(scope: "scope", client: "mac", decision: "rebind", nativeID: "root", parent: "",
            localGeneration: "new-root", localPresence: "materialized", localSHA256: "", evidenceDigest: request.evidence_digest,
            expected: expected, expectedRevision: "")
        XCTAssertThrowsError(try invalid.wireData())
    }
    func testNativeBaseRequiresDurableRealCallbackMatchingProtectedCurrentBytes() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let store = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        let root = try sample()
        try await store.prepareBaselineImport(.init(observation: root.observation, request: root.request)); try await store.importBaseline(root)
        let token = Data("nas-1-10".utf8).base64EncodedString()
        let body = KernelNativePayload(id: "protected", requestID: "observed:file", captureID: "protected", sha256: String(repeating: "b", count: 64), md5: String(repeating: "c", count: 32), byteCount: 12, origin: .localObservation)
        try await store.retainNativePayload(body)
        let remote = NASObjectObservation(path: "file", kind: "file", device: 1, inode: 3, size: 10, mtime_ns: 1_000_000_000, ctime_ns: 2_000_000_000, sha256: String(repeating: "a", count: 64), md5: String(repeating: "d", count: 32))
        let proof = NASLegacyFileBaseline(scope: "scope", nativeID: "file", generation: "native-base:" + KernelEncoding.hash(Data(token.utf8)), eTag: "nas-1-10", cTag: "nas-1-10", size: 10, md5: remote.md5, receiptDigest: String(repeating: "e", count: 64))
        func intent(callbackID: String) throws -> KernelBaselineIntent {
            let observation = KernelBaselineObservation(domainID: "domain", rootIdentity: root.observation.rootIdentity, parentID: root.request.native_id,
                local: .init(objectID: "file", path: "file", kind: .file, presence: .materialized, generation: "dirty", sha256: body.sha256),
                legacyBase: proof, protectedPayloadID: body.id, nativeBaseToken: token, nativeCallbackPayloadID: callbackID)
            return .init(observation: observation, request: .init(scope: "scope", client: "mac", decision: "native-import", nativeID: "file", parent: root.receipt.object.id,
                localGeneration: "dirty", localPresence: "materialized", localSHA256: body.sha256, evidenceDigest: try observation.evidenceDigest(), expected: remote, legacyBase: proof))
        }
        do { try await store.prepareBaselineImport(intent(callbackID: body.id)); XCTFail("local observation became native proof") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let wrong = KernelNativePayload(id: "wrong", requestID: "file", captureID: "wrong", sha256: String(repeating: "f", count: 64), md5: body.md5, byteCount: body.byteCount)
        try await store.retainNativePayload(wrong)
        do { try await store.prepareBaselineImport(intent(callbackID: wrong.id)); XCTFail("different callback body") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let callback = KernelNativePayload(id: "callback", requestID: "file", captureID: "callback", sha256: body.sha256, md5: body.md5, byteCount: body.byteCount)
        try await store.retainNativePayload(callback)
        let accepted = try intent(callbackID: callback.id)
        try await store.prepareBaselineImport(accepted)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let restored = try await reopened.baselineIntent(objectID: "file")
        XCTAssertEqual(restored, accepted)
    }
    func testBaselineParentAcceptsOnlyTheVerifiedMountAfterDeviceRenumbering() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("ledger.sqlite")
        let store = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        let root = try sample(rootIdentity: "dev=10;ino=45;birth=1794449620.240213871")
        try await store.prepareBaselineImport(.init(observation: root.observation, request: root.request))
        try await store.importBaseline(root)
        let current = "dev=11;ino=45;birth=1794449620.240213871"
        let record = root.receipt.object
        do {
            _ = try await store.baselineParent(record.native_id, rootIdentity: current, clientID: record.client)
            XCTFail("Unverified mount")
        } catch KernelError.conflict {}
        for wrong in ["dev=11;ino=46;birth=1794449620.240213871", "dev=11;ino=45;birth=1794449620.240213872"] {
            do {
                try await store.permitBaselineRootDeviceChange(rootID: record.native_id, currentIdentity: wrong, remoteRoot: record)
                XCTFail("Different root admitted")
            } catch KernelError.conflict {}
        }
        do {
            try await store.permitBaselineRootDeviceChange(rootID: record.native_id, currentIdentity: current,
                remoteRoot: record.relocating(path: "", revision: String(repeating: "f", count: 64)))
            XCTFail("Different NAS revision admitted")
        } catch KernelError.conflict {}
        try await store.permitBaselineRootDeviceChange(rootID: record.native_id, currentIdentity: current, remoteRoot: record)
        let checked = try await store.baselineParent(record.native_id, rootIdentity: current, clientID: record.client)
        XCTAssertEqual(checked.record, record)
        let child = try sample(path: "child", id: "child", parent: root, rootIdentity: current)
        try await store.prepareBaselineImport(.init(observation: child.observation, request: child.request))
        try await store.importBaseline(child)
        let original = try await store.importedBaseline(objectID: record.native_id)
        XCTAssertEqual(original, root)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        do {
            _ = try await reopened.baselineParent(record.native_id, rootIdentity: current, clientID: record.client)
            XCTFail("Proof leaked into a new session")
        } catch KernelError.conflict {}
    }

    func sample(path: String = "", id: String = "native-root", parent: KernelImportedBaseline? = nil,
                rootIdentity: String = "root-device-inode") throws -> KernelImportedBaseline {
        let observation = NASObjectObservation(path: path, kind: "directory", device: 1, inode: path.isEmpty ? 2 : 3,
            size: 0, mtime_ns: 1793450000123456789, ctime_ns: 1793450000123456790, sha256: "", md5: "")
        let native = KernelBaselineObservation(domainID: "domain", rootIdentity: rootIdentity, parentID: parent?.request.native_id,
            local: .init(objectID: id, path: path, kind: .directory, presence: .materialized, generation: "g1"))
        let request = NASBaselineImport(scope: "scope", client: "mac", decision: "decision-" + id, nativeID: id, parent: parent?.receipt.object.id ?? "",
            localGeneration: "g1", localPresence: "materialized", localSHA256: "", evidenceDigest: try native.evidenceDigest(), expected: observation)
        let digest = try request.requestDigest()
        return .init(observation: native, request: request, receipt: .init(decision: request.decision, request_digest: digest,
            object: .init(id: request.remoteID, client: "mac", native_id: id, parent: request.parent, revision: digest, observation: observation, deleted: false)))
    }
    func testImportsRequireDurableIntentParentAndSurviveRestartWithoutMutationAcknowledgement() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: path) }
        let url = path.appendingPathComponent("ledger.sqlite")
        let store = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        let parent = try sample(), child = try sample(path: "child", id: "native-child", parent: parent)
        do { try await store.importBaseline(parent); XCTFail("no durable request") } catch { XCTAssertEqual(error as? KernelError, .notReady) }
        try await store.prepareBaselineImport(.init(observation: child.observation, request: child.request))
        do { try await store.importBaseline(child); XCTFail("parent not imported") } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        try await store.prepareBaselineImport(.init(observation: parent.observation, request: parent.request))
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let intent = try await reopened.baselineIntent(objectID: parent.request.native_id); XCTAssertEqual(intent?.request, parent.request)
        try await reopened.importBaseline(parent); try await reopened.importBaseline(child); try await reopened.importBaseline(child)
        let imported = try await reopened.importedBaseline(objectID: "native-child"); XCTAssertEqual(imported, child)
        let state = try await reopened.objectState("native-child"); XCTAssertNil(state, "a baseline is not a completed native mutation")
        let pending = try await reopened.pendingProjections(); XCTAssertTrue(pending.isEmpty)
    }
    func testBaselineBatchRollsBackAndReopensWithOriginalIntents() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: path) }
        let url = path.appendingPathComponent("ledger.sqlite")
        let store = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        let root = try sample()
        let first = try sample(path: "first", id: "first", parent: root)
        let second = try sample(path: "second", id: "second", parent: root)
        for item in [root, first] {
            try await store.prepareBaselineImport(.init(observation: item.observation, request: item.request))
        }
        try await store.importBaseline(root)
        do {
            try await store.importBaselineBatch([first, second])
            XCTFail("second item has no saved intent")
        } catch {
            XCTAssertEqual(error as? KernelError, .notReady)
        }
        let firstBeforeResume = try await store.importedBaseline(objectID: "first")
        XCTAssertNil(firstBeforeResume)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        try await reopened.prepareBaselineImport(.init(observation: second.observation, request: second.request))
        try await reopened.importBaselineBatch([first, second])
        try await reopened.importBaselineBatch([first, second])
        let firstAfterResume = try await reopened.importedBaseline(objectID: "first")
        let secondAfterResume = try await reopened.importedBaseline(objectID: "second")
        let pending = try await reopened.pendingProjections()
        XCTAssertEqual(firstAfterResume, first)
        XCTAssertEqual(secondAfterResume, second)
        XCTAssertTrue(pending.isEmpty)
    }
    func testCanonicalWirePreservesNanosecondsAndEscapesGoJSON() throws {
        let baseline = try sample(path: "", id: "native<&>\u{2028}")
        let wire = String(decoding: try baseline.request.wireData(), as: UTF8.self)
        XCTAssertTrue(wire.contains("1793450000123456789")); XCTAssertTrue(wire.contains("native\\u003c\\u0026\\u003e\\u2028"))
        try baseline.receipt.validate(for: baseline.request)
        let changed = NASBaselineImport(scope: "scope", client: "mac", decision: "different", nativeID: baseline.request.native_id, parent: "",
            localGeneration: "g1", localPresence: "materialized", localSHA256: "", evidenceDigest: baseline.request.evidence_digest, expected: baseline.request.expected)
        XCTAssertThrowsError(try baseline.receipt.validate(for: changed))
    }
    func testSchemaFourRequiresExplicitMigrationAndPreservesIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ledger.sqlite")
        let identity = UUID().uuidString
        let fixture = try SQLiteConnection(url: url, create: true)
        try fixture.script(SyncKernelStore.schemaV4)
        try fixture.execute("INSERT INTO kernel_identity VALUES(1,'scope','domain',1)")
        try fixture.execute("INSERT INTO adapter_identity VALUES(1,?)", [.text(identity)])
        XCTAssertThrowsError(try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain"))
        let upgraded = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", migrateV4: true)
        let after = await upgraded.ledgerID; XCTAssertEqual(after, identity)
    }
    func testLegacyCommonGenerationDoesNotAcknowledgeCurrentDirtyGeneration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("kernel.sqlite")
        let store = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        let root = try sample()
        try await store.prepareBaselineImport(.init(observation: root.observation, request: root.request)); try await store.importBaseline(root)
        let oldHash = String(repeating: "a", count: 64), newHash = String(repeating: "b", count: 64)
        let remote = NASObjectObservation(path: "file", kind: "file", device: 1, inode: 4, size: 20, mtime_ns: 1_000_000_001, ctime_ns: 2_000_000_001,
            sha256: oldHash, md5: String(repeating: "c", count: 32))
        let legacy = NASLegacyFileBaseline(scope: "scope", nativeID: "file", generation: "confirmed-generation", eTag: "nas-1-20", cTag: "nas-1-20",
            size: 20, md5: remote.md5, receiptDigest: String(repeating: "d", count: 64))
        let body = KernelNativePayload(id: "protected-edit", requestID: "baseline:file", captureID: "protected-edit", sha256: newHash,
            md5: String(repeating: "e", count: 32), byteCount: 22, origin: .localObservation)
        try await store.retainNativePayload(body)
        let native = KernelBaselineObservation(domainID: "domain", rootIdentity: root.observation.rootIdentity, parentID: root.request.native_id,
            local: .init(objectID: "file", path: "file", kind: .file, presence: .materialized, generation: "current-dirty-generation", sha256: newHash),
            legacyBase: legacy, protectedPayloadID: body.id)
        let request = NASBaselineImport(scope: "scope", client: "mac", decision: "legacy", nativeID: "file", parent: root.receipt.object.id,
            localGeneration: native.local.generation, localPresence: "materialized", localSHA256: newHash, evidenceDigest: try native.evidenceDigest(), expected: remote, legacyBase: legacy)
        let digest = try request.requestDigest()
        let baseline = KernelImportedBaseline(observation: native, request: request, receipt: .init(decision: "legacy", request_digest: digest,
            object: .init(id: request.remoteID, client: "mac", native_id: "file", parent: request.parent, revision: digest, observation: remote, deleted: false)))
        try await store.prepareBaselineImport(.init(observation: native, request: request)); try await store.importBaseline(baseline)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let current = try await reopened.objectVersion("file"), imported = try await reopened.importedBaseline(objectID: "file")
        XCTAssertEqual(current?.localGeneration, "confirmed-generation"); XCTAssertEqual(current?.record.observation.sha256, oldHash)
        XCTAssertEqual(imported?.observation.local.generation, "current-dirty-generation"); XCTAssertEqual(imported?.observation.local.sha256, newHash)
        let state = try await reopened.objectState("file"); XCTAssertNil(state)
        let normal = NASBaselineImport(scope: request.scope, client: request.client, decision: "normal", nativeID: "file", parent: request.parent,
            localGeneration: request.local_generation, localPresence: "materialized", localSHA256: newHash, evidenceDigest: request.evidence_digest, expected: remote)
        XCTAssertThrowsError(try normal.wireData())
    }

    func testPruneSettledBaselinesPreservesRootAndInFlightAndBlocksReimport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("kernel.sqlite")
        let store = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)

        let root = try sample()
        try await store.prepareBaselineImport(.init(observation: root.observation, request: root.request))
        try await store.importBaseline(root)

        func importChild(_ id: String, path: String, inode: UInt64) async throws -> (KernelBaselineIntent, String) {
            let remote = NASObjectObservation(path: path, kind: "file", device: 1, inode: inode, size: 12,
                mtime_ns: 100, ctime_ns: 101, sha256: String(repeating: "a", count: 64), md5: String(repeating: "b", count: 32))
            let proof = KernelNamespaceBaselineProof(epoch: "e1", sourceSHA256: String(repeating: "c", count: 64), versionHint: "h1")
            let obs = KernelBaselineObservation(domainID: "domain", rootIdentity: root.observation.rootIdentity, parentID: root.request.native_id,
                local: .init(objectID: id, path: path, kind: .file, presence: .placeholder, generation: "namespace:h1"), namespaceBase: proof)
            let req = NASBaselineImport(scope: "scope", client: "mac", decision: "d-\(id)", nativeID: id, parent: root.receipt.object.id,
                localGeneration: obs.local.generation, localPresence: "placeholder", localSHA256: "",
                evidenceDigest: try obs.evidenceDigest(), expected: remote)
            let intent = KernelBaselineIntent(observation: obs, request: req)
            let digest = try req.requestDigest()
            let receipt = NASBaselineReceipt(decision: req.decision, request_digest: digest,
                object: .init(id: req.remoteID, client: "mac", native_id: id, parent: req.parent,
                    revision: digest, observation: remote, deleted: false))
            try await store.prepareBaselineImport(intent)
            try await store.importBaseline(.init(observation: obs, request: req, receipt: receipt))
            return (intent, receipt.object.revision)
        }

        let (settledIntent, _) = try await importChild("settled-file", path: "settled.txt", inode: 10)
        let (_, inflightRev) = try await importChild("inflight-file", path: "inflight.txt", inode: 11)
        // Enqueue an uncommitted operation on inflight-file so its baseline rows are retained.
        let pendingOp = KernelOperation(id: "op-inflight", objectID: "inflight-file", generation: "g2",
            action: .deleteRemote, parentID: root.request.native_id, name: "inflight.txt",
            expectedRemoteRevision: inflightRev)
        _ = try await store.enqueue(pendingOp, requestAlias: "alias-inflight")

        let before = try await store.baselineCompactionCounts()
        XCTAssertTrue(before.rootBaselinePresent)
        XCTAssertEqual(before.importedBaselinesTotal, 3)
        XCTAssertEqual(before.importedBaselinesPrunable, 1)
        XCTAssertEqual(before.baselineIntentsPrunable, 2) // root intent + settled-file intent

        let report = try await store.pruneSettledBaselines(batchLimit: 100)
        XCTAssertEqual(report.importedPruned, 1)
        XCTAssertEqual(report.intentsPruned, 2)

        // Root imported_baselines row (path='') MUST survive; inflight-file MUST survive.
        let rootStillThere = try await store.importedBaseline(objectID: root.request.native_id)
        XCTAssertNotNil(rootStillThere)
        let inflightStillThere = try await store.importedBaseline(objectID: "inflight-file")
        XCTAssertNotNil(inflightStillThere)
        let settledGone = try await store.importedBaseline(objectID: "settled-file")
        XCTAssertNil(settledGone)
        let retainedProof = try await store.initialNamespaceProof(nativeID: "settled-file")
        XCTAssertEqual(retainedProof, settledIntent.observation.namespaceBase)
        // Canonical object_versions remains intact and blocks re-importing settled-file.
        let version = try await store.objectVersion("settled-file")
        XCTAssertNotNil(version)
        do {
            try await store.prepareBaselineImport(settledIntent)
            XCTFail("Pruned baseline object still in object_versions must reject re-import")
        } catch KernelError.inFlight {}

        let integrity = try await store.vacuumAndVerify()
        XCTAssertEqual(integrity, "ok")
    }

}
