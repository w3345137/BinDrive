import XCTest
import CryptoKit
import Darwin
import BinDriveCore
@testable import BinDriveSyncKernel
@testable import BinDriveAuth

final class NASKernelNativeAdapterTests: XCTestCase {
    func testConfirmedCaptureRetiresAndIdenticalSystemReplayGetsANewSlot() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root"), captures = base.appendingPathComponent("Captures")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let stage = base.appendingPathComponent("stage"), localURL = root.appendingPathComponent("file.txt")
        let bytes = Data("confirmed local body".utf8)
        try bytes.write(to: stage); try bytes.write(to: localURL)
        let local = LocalInventory.inspect(root: root, relativePath: "file.txt")
        let rootIdentity = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let identity = try XCTUnwrap(local.identity), generation = try XCTUnwrap(local.generation)
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let md5 = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let fence = SyncWriterFence(directory: base)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        let ledger = try SyncKernelStore(url: base.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        func baseline(id: String, path: String, parent: KernelImportedBaseline?, isFile: Bool) async throws -> KernelImportedBaseline {
            let observation = KernelBaselineObservation(domainID: "domain", rootIdentity: rootIdentity, parentID: parent?.request.native_id,
                local: .init(objectID: id, path: path, kind: isFile ? .file : .directory, presence: .materialized,
                             generation: isFile ? generation : rootIdentity, sha256: isFile ? sha : nil))
            let remote = NASObjectObservation(path: path, kind: isFile ? "file" : "directory", device: 1, inode: isFile ? 3 : 2,
                size: isFile ? Int64(bytes.count) : 0, mtime_ns: 1, ctime_ns: 2, sha256: isFile ? sha : "", md5: isFile ? md5 : "",
                physical_id: String(repeating: "c", count: 64))
            let request = NASBaselineImport(scope: "scope", client: "mac", decision: "import-" + id, nativeID: id,
                parent: parent?.receipt.object.id ?? "", localGeneration: isFile ? generation : rootIdentity,
                localPresence: "materialized", localSHA256: isFile ? sha : "", evidenceDigest: try observation.evidenceDigest(), expected: remote)
            let receipt = NASBaselineReceipt(decision: request.decision, request_digest: try request.requestDigest(),
                object: .init(id: request.remoteID, client: "mac", native_id: id, parent: request.parent,
                              revision: try request.requestDigest(), observation: remote, deleted: false))
            let result = KernelImportedBaseline(observation: observation, request: request, receipt: receipt)
            try await ledger.prepareBaselineImport(.init(observation: observation, request: request))
            try await ledger.importBaseline(result)
            return result
        }
        let rootBase = try await baseline(id: "root", path: "", parent: nil, isFile: false)
        let remoteBase = try await baseline(id: "original", path: "file.txt", parent: rootBase, isFile: true)
        try await ledger.bindNativeIdentity(.init(rootIdentity: rootIdentity, localIdentity: identity, nativeID: "original"))
        let hash = String(repeating: "a", count: 64)
        let journal = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: rootIdentity, backingSHA256: hash, planSHA256: hash)
        let lock = try await journal.acquireRequestLock(requestID: "request")
        let payload = try await NASKernelNativeAdapter.protectBudgetedProvisional(contents: stage, requestID: "request", root: root,
            storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock, windowBytes: 1024, freeSpaceFloor: 0)
        let reserved = try await NASKernelNativeAdapter.reserveBudgetedProvisional(requestID: "request", parentID: "provider-root", name: "file.txt",
            body: .protectedFile, payload: payload, template: Data("template".utf8), storage: captures, ledger: ledger,
            journal: journal, permit: permit, lock: lock)
        let system = RebuildProvisionalObservation(nativeID: reserved.provisionalID, parentNativeID: "provider-root", path: "file.txt",
            rootIdentity: rootIdentity, localIdentity: identity, generation: generation)
        try await journal.observe(requestID: "request", observation: system)
        let orphan = captures.appendingPathComponent(payload.captureID + ".compare")
        try Data("interrupted temporary clone".utf8).write(to: orphan)
        do {
            _ = try await NASKernelNativeAdapter.verifyProvisionalResidentBody(requestID: "request", root: root, local: local,
                storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock, freeSpaceFloor: 0, mayCompare: { false })
            XCTFail("paused synchronization must not start a comparison")
        } catch KernelError.notReady {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        let compared = try await NASKernelNativeAdapter.verifyProvisionalResidentBody(requestID: "request", root: root, local: local,
            storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock, freeSpaceFloor: 0)
        XCTAssertEqual(compared.generation, generation)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(try Data(contentsOf: localURL), bytes)
        try FileManager.default.createSymbolicLink(at: orphan, withDestinationURL: localURL)
        do {
            _ = try await NASKernelNativeAdapter.verifyProvisionalResidentBody(requestID: "request", root: root, local: local,
                storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock, freeSpaceFloor: 0)
            XCTFail("a substituted temporary symlink must not be followed or removed")
        } catch LocalUploadCaptureError.unsafePath {}
        XCTAssertEqual(try Data(contentsOf: localURL), bytes)
        try FileManager.default.removeItem(at: orphan)
        _ = try await journal.bindExisting(requestID: "request", canonicalID: "original", clientID: "mac", currentLocal: local,
            observedRemote: remoteBase.receipt.object, observedPhysical: remoteBase.receipt.object.observation,
            providerRootID: "provider-root", canonicalRootID: "root", lock: lock)
        let content = RebuildProvisionalStore.contentVersion(for: reserved), metadata = Data(repeating: 8, count: 32)
        try await journal.preparePresentation(requestID: "request", contentVersion: content, metadataVersion: metadata)
        let evidence = RebuildRetirementObservation(contentVersion: content, metadataVersion: metadata, domainID: "domain", system: system,
            local: local, remote: remoteBase.receipt.object, physical: remoteBase.receipt.object.observation)
        do {
            _ = try await NASKernelNativeAdapter.retireBudgetedProvisional(payload: payload, storage: captures, ledger: ledger,
                journal: journal, permit: permit, lock: lock, mayRetire: { false }, observe: { evidence })
            XCTFail("paused sync must not unlink a protected body")
        } catch KernelError.notReady {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: captures.appendingPathComponent(payload.captureID).path))
        try Data("crash before temporary clone unlink".utf8).write(to: orphan)
        let retired = try await NASKernelNativeAdapter.retireBudgetedProvisional(payload: payload, storage: captures, ledger: ledger,
            journal: journal, permit: permit, lock: lock, observe: { evidence })
        XCTAssertTrue(retired)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: captures.appendingPathComponent(payload.captureID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: captures.appendingPathComponent(payload.captureID + ".json").path))
        XCTAssertEqual(try Data(contentsOf: localURL), bytes)
        let replayPayload = try await NASKernelNativeAdapter.protectBudgetedProvisional(contents: stage, requestID: "request", root: root,
            storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock, windowBytes: 1024, freeSpaceFloor: 0)
        XCTAssertNotEqual(replayPayload.captureID, payload.captureID)
        let replay = try await NASKernelNativeAdapter.reserveBudgetedProvisional(requestID: "request", parentID: "provider-root", name: "file.txt",
            body: .protectedFile, payload: replayPayload, template: Data("template".utf8), storage: captures, ledger: ledger,
            journal: journal, permit: permit, lock: lock)
        XCTAssertEqual(replay, reserved)
        XCTAssertEqual(try Data(contentsOf: localURL), bytes)

        // Simulate process death after the retirement intent and body unlink,
        // but before sidecar removal and quota release.
        func file(_ url: URL, directory: Bool = false) throws -> RebuildCaptureFileIdentity {
            var value = stat()
            guard lstat(url.path, &value) == 0 else { throw CocoaError(.fileReadUnknown) }
            return .init(device: UInt64(bitPattern: Int64(value.st_dev)), inode: value.st_ino, links: directory ? 0 : UInt64(value.st_nlink),
                uid: value.st_uid, mode: UInt32(value.st_mode), size: directory ? 0 : Int64(value.st_size),
                mtimeSeconds: directory ? 0 : Int64(value.st_mtimespec.tv_sec), mtimeNanoseconds: directory ? 0 : Int64(value.st_mtimespec.tv_nsec),
                ctimeSeconds: directory ? 0 : Int64(value.st_ctimespec.tv_sec), ctimeNanoseconds: directory ? 0 : Int64(value.st_ctimespec.tv_nsec),
                birthSeconds: directory ? 0 : Int64(value.st_birthtimespec.tv_sec), birthNanoseconds: directory ? 0 : Int64(value.st_birthtimespec.tv_nsec))
        }
        let replayBody = captures.appendingPathComponent(replayPayload.captureID)
        let replaySidecar = captures.appendingPathComponent(replayPayload.captureID + ".json")
        _ = try await journal.prepareCaptureRetirement(requestID: "request", payload: replayPayload,
            directory: file(captures, directory: true), body: file(replayBody), sidecar: file(replaySidecar),
            contentVersion: content, metadataVersion: metadata, observedDomainID: "domain", currentSystem: system,
            currentLocal: local, currentRemote: remoteBase.receipt.object, currentPhysical: remoteBase.receipt.object.observation, lock: lock)
        try FileManager.default.removeItem(at: replayBody)
        let recovered = try await NASKernelNativeAdapter.retireBudgetedProvisional(payload: replayPayload, storage: captures, ledger: ledger,
            journal: journal, permit: permit, lock: lock, observe: { throw KernelError.notReady })
        XCTAssertTrue(recovered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: replaySidecar.path))
        XCTAssertEqual(try Data(contentsOf: localURL), bytes)
    }

    func testBudgetedCaptureRecoversBodyAndSidecarWithoutCreatingAnotherCopy() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root"), captures = base.appendingPathComponent("Captures"), stage = base.appendingPathComponent("stage")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let bytes = Data("system-body".utf8)
        try bytes.write(to: stage)
        let fence = SyncWriterFence(directory: base)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        let ledger = try SyncKernelStore(url: base.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let hash = String(repeating: "a", count: 64)
        let journal = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let lock = try await journal.acquireRequestLock(requestID: "request")
        do {
            _ = try await NASKernelNativeAdapter.protectBudgetedProvisional(contents: stage, requestID: "request", root: root,
                storage: base.appendingPathComponent("wrong-storage"), ledger: ledger, journal: journal, permit: permit,
                lock: lock, windowBytes: 128, freeSpaceFloor: 0)
            XCTFail("a capture window must use the owning ledger's directory")
        } catch KernelError.wrongScope {}
        let first = try await NASKernelNativeAdapter.protectBudgetedProvisional(contents: stage, requestID: "request", root: root,
            storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock, windowBytes: 128, freeSpaceFloor: 0)
        let replay = try await NASKernelNativeAdapter.protectBudgetedProvisional(contents: stage, requestID: "request", root: root,
            storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock, windowBytes: 128, freeSpaceFloor: 0)
        XCTAssertEqual(first, replay)
        let reservation = try await NASKernelNativeAdapter.reserveBudgetedProvisional(requestID: "request", parentID: "parent", name: "file",
            body: .protectedFile, payload: first, template: Data("template".utf8), storage: captures,
            ledger: ledger, journal: journal, permit: permit, lock: lock)
        XCTAssertEqual(reservation.protectedPayload, first)
        let missingLock = try await journal.acquireRequestLock(requestID: "missing-slot")
        let unbudgeted = try await NASKernelNativeAdapter.protectCallback(contents: stage, requestID: "missing-slot", root: root,
                                                                           storage: captures, ledger: ledger, permit: permit)
        do {
            _ = try await NASKernelNativeAdapter.reserveBudgetedProvisional(requestID: "missing-slot", parentID: "parent", name: "other",
                body: .protectedFile, payload: unbudgeted, template: Data("template".utf8), storage: captures,
                ledger: ledger, journal: journal, permit: permit, lock: missingLock)
            XCTFail("a protected body without an admitted quota slot must not be returned")
        } catch KernelError.conflict {}

        // Simulate a crash after the fixed-name body is durable but before the
        // sidecar and payload ledger entry were created.
        let crashLock = try await journal.acquireRequestLock(requestID: "crash")
        let budget = try LocalUploadSnapshotter.systemStagingBudget(contents: stage, userRoot: root, storage: captures)
        let slot = try await journal.reserveCapture(requestID: "crash", byteCount: budget.byteCount, availableBytes: budget.availableBytes,
                                                    freeSpaceFloor: 0, windowBytes: 128, lock: crashLock)
        _ = try LocalUploadSnapshotter.captureSystemStaging(scopeID: "scope", contents: stage, userRoot: root, storage: captures,
                                                           reservedName: slot.captureName, expectedByteCount: slot.byteCount)
        let recovered = try await NASKernelNativeAdapter.protectBudgetedProvisional(contents: stage, requestID: "crash", root: root,
            storage: captures, ledger: ledger, journal: journal, permit: permit, lock: crashLock, windowBytes: 128, freeSpaceFloor: 0)
        XCTAssertEqual(recovered.captureID, slot.captureName)
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(slot.captureName)), bytes)

        // Simulate a crash after the sidecar sync and before the ledger write.
        struct Sidecar: Codable { let body: LocalUploadIntent; let requestID: String; let origin: KernelPayloadOrigin }
        let sidecarLock = try await journal.acquireRequestLock(requestID: "sidecar")
        let third = try await journal.reserveCapture(requestID: "sidecar", byteCount: budget.byteCount, availableBytes: budget.availableBytes,
                                                     freeSpaceFloor: 0, windowBytes: 128, lock: sidecarLock)
        let intent = try LocalUploadSnapshotter.captureSystemStaging(scopeID: "scope", contents: stage, userRoot: root, storage: captures,
                                                                     reservedName: third.captureName, expectedByteCount: third.byteCount)
        let sidecar = captures.appendingPathComponent(third.captureName + ".json")
        try JSONEncoder().encode(Sidecar(body: intent, requestID: "sidecar", origin: .nativeCallback)).write(to: sidecar)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sidecar.path)
        let recoveredSidecar = try await NASKernelNativeAdapter.protectBudgetedProvisional(contents: stage, requestID: "sidecar", root: root,
            storage: captures, ledger: ledger, journal: journal, permit: permit, lock: sidecarLock, windowBytes: 128, freeSpaceFloor: 0)
        XCTAssertEqual(recoveredSidecar.captureID, third.captureName)
        try Data(repeating: 0x78, count: bytes.count).write(to: stage)
        do {
            _ = try await NASKernelNativeAdapter.protectBudgetedProvisional(contents: stage, requestID: "request", root: root,
                storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock, windowBytes: 128, freeSpaceFloor: 0)
            XCTFail("a changed retry must not replace the protected body")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(first.captureID)), bytes)
    }

    func testProvisionalReplayUsesFirstVerifiedCaptureAndFencesWrongLedgerOrCorruption() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root"), captures = base.appendingPathComponent("captures")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let staging = base.appendingPathComponent("staging")
        try Data("system-callback".utf8).write(to: staging)
        let fence = SyncWriterFence(directory: base)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        let ledger = try SyncKernelStore(url: base.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let hash = String(repeating: "a", count: 64)
        let journal = try await RebuildProvisionalStore(ledger: ledger, epoch: "epoch", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let lock = try await journal.acquireRequestLock(requestID: "request")
        let first = try await NASKernelNativeAdapter.protectCallback(contents: staging, requestID: "request", root: root, storage: captures, ledger: ledger, permit: permit)
        let reservation = try await NASKernelNativeAdapter.reserveProvisional(requestID: "request", parentID: "parent", name: "file",
            body: .protectedFile, payload: first, template: Data("template".utf8), storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock)
        let second = try await NASKernelNativeAdapter.protectCallback(contents: staging, requestID: "request", root: root, storage: captures, ledger: ledger, permit: permit)
        XCTAssertNotEqual(first.id, second.id)
        let replay = try await NASKernelNativeAdapter.reserveProvisional(requestID: "request", parentID: "parent", name: "file",
            body: .protectedFile, payload: second, template: Data("template".utf8), storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock)
        XCTAssertEqual(replay, reservation)
        XCTAssertEqual(replay.protectedPayload?.id, first.id)
        let other = try SyncKernelStore(url: base.appendingPathComponent("other.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let otherLock = try await journal.acquireRequestLock(requestID: "another")
        do {
            _ = try await NASKernelNativeAdapter.reserveProvisional(requestID: "another", parentID: "parent", name: "folder",
                body: .directory, payload: nil, template: Data("template".utf8), storage: captures, ledger: other, journal: journal, permit: permit, lock: otherLock)
            XCTFail("a different ledger must not reuse this journal")
        } catch KernelError.wrongScope {}
        let capturedURL = captures.appendingPathComponent(first.captureID)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: capturedURL.path)
        try Data("tampered-capture".utf8).write(to: capturedURL)
        do {
            _ = try await NASKernelNativeAdapter.reserveProvisional(requestID: "request", parentID: "parent", name: "file",
                body: .protectedFile, payload: second, template: Data("template".utf8), storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock)
            XCTFail("a missing or changed original capture cannot be reused")
        } catch {}
        let work = try await ledger.claim(owner: "test")
        XCTAssertNil(work)
    }

    func testReimportCreationRequiresStagingBodyToMatchResolvedLocalSource() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root"), captures = base.appendingPathComponent("captures")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("report 189.json"), staging = base.appendingPathComponent("staged")
        try Data("same-body".utf8).write(to: source); try Data("same-body".utf8).write(to: staging)
        let fence = SyncWriterFence(directory: base)
        _ = try fence.transition(from: fence.transition(from: fence.state(), to: .quiescing), to: .kernel)
        let permit = try fence.acquire(.kernel)
        let ledger = try SyncKernelStore(url: base.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let local = LocalInventory.inspect(root: root, relativePath: "report 189.json")
        let (payload, accepted) = try await NASKernelNativeAdapter.protectMatchingReimportCreation(contents: staging, requestID: "request-1",
            root: root, relativePath: "report 189.json", local: local, storage: captures, ledger: ledger, permit: permit)
        XCTAssertEqual(accepted.identity, local.identity); XCTAssertEqual(payload.byteCount, 9)
        try Data("diff-body".utf8).write(to: staging)
        do {
            _ = try await NASKernelNativeAdapter.protectMatchingReimportCreation(contents: staging, requestID: "request-2",
                root: root, relativePath: "report 189.json", local: local, storage: captures, ledger: ledger, permit: permit)
            XCTFail("a different staging body was accepted for the source")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let operation = try await ledger.claim(owner: "test"); XCTAssertNil(operation)
        XCTAssertEqual(try Data(contentsOf: source), Data("same-body".utf8))
    }
    func testExistingLegacyIdentityCannotEnterCreateWithoutImportedBaseline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try SyncKernelStore(url: root.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let catalog = try MetadataStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
        let item = RemoteDriveItem(id: "legacy-native-id", parentID: "root", name: "file", relativePath: "file", isFolder: false,
            isRoot: false, isDeleted: false, size: 4, modifiedAt: nil, eTag: "legacy-revision", cTag: "legacy-revision", quickXorHash: nil)
        try await catalog.applyRemoteCreation(item)
        for id in ["legacy-native-id", "different-native-id"] {
            do {
                try await NASKernelNativeAdapter.verifyCreationNamespace(nativeID: id, parentID: "root", name: "file", ledger: ledger, catalog: catalog)
                XCTFail("legacy identity/path adopted as a create")
            } catch { XCTAssertTrue(error is KernelCatalogError) }
        }
        let claimed = try await ledger.claim(owner: "test"); XCTAssertNil(claimed)
    }

    func testProtectCallbackSurvivesSourceRemovalWithoutAnyNativeIdentityOrNetwork() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("visible-root"), storage = base.appendingPathComponent("captures")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let contents = base.appendingPathComponent("system-body")
        try Data("protected native body".utf8).write(to: contents)
        let fence = SyncWriterFence(directory: base)
        let drained = try fence.transition(from: fence.state(), to: .quiescing)
        _ = try fence.transition(from: drained, to: .kernel)
        let permit = try fence.acquire(.kernel)
        let ledgerURL = base.appendingPathComponent("kernel.sqlite")
        let ledger = try SyncKernelStore(url: ledgerURL, scopeID: "scope", domainID: "nonexistent-native-domain", create: true)
        let body = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: "native-request",
            root: root, storage: storage, ledger: ledger, permit: permit)
        try FileManager.default.removeItem(at: contents)
        let reopened = try SyncKernelStore(url: ledgerURL, scopeID: "scope", domainID: "nonexistent-native-domain")
        let saved = try await reopened.nativePayload(body.id); XCTAssertEqual(saved, body)
        XCTAssertEqual(try Data(contentsOf: storage.appendingPathComponent(body.captureID)), Data("protected native body".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.appendingPathComponent(body.captureID + ".json").path))
        let lease = try await reopened.claim(owner: "test"); XCTAssertNil(lease)
        XCTAssertEqual(body.origin, .nativeCallback)
    }
}
