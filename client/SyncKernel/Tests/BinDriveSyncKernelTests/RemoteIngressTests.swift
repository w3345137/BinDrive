import XCTest
import SQLite3
@testable import BinDriveSyncKernel

final class RemoteIngressTests: XCTestCase, @unchecked Sendable {
    func store() throws -> (SyncKernelStore, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        addTeardownBlock { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        return (try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true), url)
    }
    func baseline(_ store: SyncKernelStore, id: String, path: String, parent: KernelImportedBaseline?, file: Bool = false) async throws -> KernelImportedBaseline {
        let local = KernelBaselineObservation(domainID: "domain", rootIdentity: "root-identity", parentID: parent?.request.native_id,
            local: .init(objectID: id, path: path, kind: file ? .file : .directory, presence: .placeholder, generation: "g1"))
        let observation = NASObjectObservation(path: path, kind: file ? "file" : "directory", device: 1, inode: UInt64(id.utf8.count + 10), size: file ? 6 : 0,
            mtime_ns: 1, ctime_ns: 2, sha256: file ? String(repeating: "a", count: 64) : "", md5: file ? String(repeating: "b", count: 32) : "", physical_id: KernelEncoding.hash(Data(id.utf8)))
        let request = NASBaselineImport(scope: "scope", client: "mac", decision: "baseline-" + id, nativeID: id,
            parent: parent?.receipt.object.id ?? "", localGeneration: "g1", localPresence: "placeholder", localSHA256: "",
            evidenceDigest: try local.evidenceDigest(), expected: observation)
        let result = KernelImportedBaseline(observation: local, request: request, receipt: .init(decision: request.decision, request_digest: try request.requestDigest(),
            object: .init(id: request.remoteID, client: "mac", native_id: id, parent: request.parent, revision: try request.requestDigest(), observation: observation, deleted: false)))
        try await store.prepareBaselineImport(.init(observation: local, request: request)); try await store.importBaseline(result); return result
    }
    func receipt(_ records: [NASObjectRecord], root: NASObjectRecord, sequence: Int64, path: String, edit: Bool = false) throws -> NASObjectRefreshReceipt {
        func observed(_ record: NASObjectRecord, _ path: String) -> NASObjectObservation {
            let old = record.observation
            return .init(path: path, kind: old.kind, device: old.device, inode: old.inode, size: edit ? 7 : old.size,
                mtime_ns: old.mtime_ns + 1, ctime_ns: old.ctime_ns + 1, sha256: edit ? String(repeating: "c", count: 64) : old.sha256,
                md5: edit ? String(repeating: "d", count: 32) : old.md5, physical_id: old.physical_id)
        }
        let request = NASObjectRefresh(scope: "scope", client: "mac", operation: "refresh-\(sequence)", objectID: root.id,
            expectedRevision: root.revision, parent: root.parent, expected: observed(root, path))
        let digest = try request.requestDigest(), before = records.sorted { $0.id < $1.id }
        let after = try before.map { old in
            let observation = old.id == root.id ? request.expected : observed(old, path + old.observation.path.dropFirst(root.observation.path.count))
            let revision = old.id == root.id ? digest : KernelEncoding.hash(try NASObjectWire.join([("refresh", NASObjectWire.value(digest)), ("object", NASObjectWire.value(old.id)), ("observation", observation.wire())]))
            return NASObjectRecord(id: old.id, client: old.client, native_id: old.native_id, parent: old.parent, revision: revision, observation: observation, deleted: false)
        }
        return .init(sequence: sequence, request: request, request_digest: digest, before: before, after: after)
    }
    func proof(_ record: NASObjectRecord, body: String? = nil, head: String? = nil) -> KernelRemoteLocalEvidence {
        .init(domainID: "domain", rootIdentity: "root-identity", nativeID: record.native_id, path: record.observation.path, generation: "g1",
            presence: body == nil ? .placeholder : .materialized, kind: record.observation.kind == "file" ? .file : .directory,
            protectedPayloadID: body, expectedCurrentOperationID: head)
    }
    func discoveryChange(_ record: NASObjectRecord, replacement: Bool = false) -> NASDirectoryDiscoveryEvent {
        let o = record.observation
        let before = NASInventoryEntry(name: "file", kind: "file", device: o.device, inode: o.inode,
            size: o.size, mtime_ns: o.mtime_ns, ctime_ns: o.ctime_ns, links: 1)
        let after = NASInventoryEntry(name: "file", kind: "file", device: o.device, inode: replacement ? o.inode + 1 : o.inode,
            size: o.size + 1, mtime_ns: o.mtime_ns + 1, ctime_ns: o.ctime_ns + 1, links: 1)
        return .init(sequence: 1, directory: "", name: "file", kind: "changed", before: before, after: after)
    }
    func testDiscoveryChangeWaitsForDurableRefreshAndKeepsProjectionPending() async throws {
        let (store, url) = try store(); let root = try await baseline(store, id: "root", path: "", parent: nil)
        let file = try await baseline(store, id: "file", path: "file", parent: root, file: true)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        let hint = discoveryChange(file.receipt.object), change = try receipt([file.receipt.object], root: file.receipt.object, sequence: 1, path: "file", edit: true)
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 1, events: [hint]), clientID: "mac", limit: 1)
        do { try await store.resolveDiscoveryChange(hint, clientID: "mac", receipt: change); XCTFail("refresh was never received") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
        try await store.receiveRemoteChanges(.init(after: 0, next: 1, events: [change]), clientID: "mac", limit: 1)
        try await store.resolveDiscoveryChange(hint, clientID: "mac", receipt: change)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        try await reopened.resolveDiscoveryChange(hint, clientID: "mac", receipt: change)
        let hints = try await reopened.pendingDiscoveryChanges(clientID: "mac")
        let remote = try await reopened.pendingRemoteChanges(clientID: "mac")
        let old = try await reopened.objectVersion("file")
        XCTAssertTrue(hints.isEmpty); XCTAssertEqual(remote, [change]); XCTAssertEqual(old?.record, file.receipt.object)
        let state = try await reopened.objectState("file"); XCTAssertNil(state)
    }
    func testHistoricalAppearanceCanUseDurableRefreshWithoutSkippingPublication() async throws {
        let (store, url) = try store(); let root = try await baseline(store, id: "root", path: "", parent: nil)
        let directory = try await baseline(store, id: "dir", path: "dir", parent: root)
        let old = directory.receipt.object, o = old.observation
        let hint = NASInventoryEntry(name: "dir", kind: "directory", device: o.device, inode: o.inode,
            size: o.size, mtime_ns: o.mtime_ns, ctime_ns: o.ctime_ns, links: 1)
        let appearance = NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "dir", kind: "appeared", before: nil, after: hint)
        let change = try receipt([old], root: old, sequence: 1, path: "dir")
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 1, events: [appearance]), clientID: "mac", limit: 1)
        do { try await store.resolveDiscoveryChange(appearance, clientID: "mac", receipt: change); XCTFail("unreceived receipt accepted") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
        try await store.receiveRemoteChanges(.init(after: 0, next: 1, events: [change]), clientID: "mac", limit: 1)
        let wrong = NASInventoryEntry(name: "dir", kind: "directory", device: o.device, inode: o.inode + 1,
            size: o.size, mtime_ns: o.mtime_ns, ctime_ns: o.ctime_ns, links: 1)
        let replaced = NASDirectoryDiscoveryEvent(sequence: 2, directory: "", name: "dir", kind: "appeared", before: nil, after: wrong)
        try await store.receiveDiscoveryChanges(.init(after: 1, next: 2, events: [replaced]), clientID: "mac", limit: 1)
        do { try await store.resolveDiscoveryChange(replaced, clientID: "mac", receipt: change); XCTFail("replacement inode accepted") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        try await store.resolveDiscoveryChange(appearance, clientID: "mac", receipt: change)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        try await reopened.resolveDiscoveryChange(appearance, clientID: "mac", receipt: change)
        let pendingHints = try await reopened.pendingDiscoveryChanges(clientID: "mac")
        let pendingRemote = try await reopened.pendingRemoteChanges(clientID: "mac")
        let beforePublication = try await reopened.objectVersion("dir")
        XCTAssertEqual(pendingHints, [replaced]); XCTAssertEqual(pendingRemote, [change]); XCTAssertEqual(beforePublication?.record, old)
        let operations = try await reopened.admitRemoteChange(change, local: [proof(old)])
        let publication = try await reopened.remotePublication(operationID: try XCTUnwrap(operations.first))
        let projections = try await reopened.pendingProjections()
        XCTAssertEqual(publication?.after, change.after[0]); XCTAssertEqual(projections.count, 1)
    }
    func testHistoricalFileAppearanceCannotOverwriteDivergedLocalBody() async throws {
        let (store, _) = try store(); let root = try await baseline(store, id: "root", path: "", parent: nil)
        let file = try await baseline(store, id: "file", path: "file", parent: root, file: true)
        let old = file.receipt.object, o = old.observation
        let hint = NASInventoryEntry(name: "file", kind: "file", device: o.device, inode: o.inode, size: o.size,
            mtime_ns: o.mtime_ns, ctime_ns: o.ctime_ns, links: 1)
        let appearance = NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "file", kind: "appeared", before: nil, after: hint)
        let change = try receipt([old], root: old, sequence: 1, path: "file", edit: true)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 1, events: [appearance]), clientID: "mac", limit: 1)
        try await store.receiveRemoteChanges(.init(after: 0, next: 1, events: [change]), clientID: "mac", limit: 1)
        try await store.resolveDiscoveryChange(appearance, clientID: "mac", receipt: change)
        try await store.retainNativePayload(.init(id: "dirty", requestID: "observation", captureID: "dirty-capture",
            sha256: String(repeating: "f", count: 64), md5: String(repeating: "d", count: 32), byteCount: 7, origin: .localObservation))
        do { _ = try await store.admitRemoteChange(change, local: [proof(old, body: "dirty")]); XCTFail("different local body was accepted") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let pending = try await store.pendingRemoteChanges(clientID: "mac")
        let current = try await store.objectVersion("file")
        XCTAssertEqual(pending, [change]); XCTAssertEqual(current?.record, old)
    }
    func testDiscoveryChangeRejectsReplacementAndCanClearAlreadyCurrentHint() async throws {
        let (store, _) = try store(); let root = try await baseline(store, id: "root", path: "", parent: nil)
        let file = try await baseline(store, id: "file", path: "file", parent: root, file: true)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        let replacement = discoveryChange(file.receipt.object, replacement: true)
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 1, events: [replacement]), clientID: "mac", limit: 1)
        do { try await store.resolveDiscoveryAlreadyCurrent(replacement, clientID: "mac", nativeID: "file", current: file.receipt.object.observation); XCTFail("replaced inode was acknowledged") } catch {}
        let stillPending = try await store.pendingDiscoveryChanges(clientID: "mac"); XCTAssertEqual(stillPending, [replacement])
        let (other, _) = try self.store(); let root2 = try await baseline(other, id: "root", path: "", parent: nil)
        let file2 = try await baseline(other, id: "file", path: "file", parent: root2, file: true)
        try await other.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        let hint = discoveryChange(file2.receipt.object)
        try await other.receiveDiscoveryChanges(.init(after: 0, next: 1, events: [hint]), clientID: "mac", limit: 1)
        try await other.resolveDiscoveryAlreadyCurrent(hint, clientID: "mac", nativeID: "file", current: file2.receipt.object.observation)
        let done = try await other.pendingDiscoveryChanges(clientID: "mac"); XCTAssertTrue(done.isEmpty)
        let projections = try await other.pendingProjections(); XCTAssertTrue(projections.isEmpty)
    }
    func testLaterFileReceiptRequiresAnUnbrokenObservationChain() async throws {
        for interrupted in [false, true] {
            let (store, _) = try store()
            let root = try await baseline(store, id: "root", path: "", parent: nil)
            let file = try await baseline(store, id: "file", path: "file", parent: root, file: true)
            let head = file.receipt.object
            let early = discoveryChange(head, replacement: true)
            var events = [early]
            if interrupted {
                events.append(.init(sequence: 2, directory: "", name: "file", kind: "missing", before: early.after, after: nil))
                events.append(.init(sequence: 3, directory: "", name: "file", kind: "appeared", before: nil, after: early.after))
            }
            let later = NASDirectoryDiscoveryEvent(sequence: 4, directory: "", name: "file", kind: "changed",
                                                    before: early.after, after: early.before)
            events.append(later)
            try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
            try await store.receiveDiscoveryChanges(.init(after: 0, next: 4, events: events), clientID: "mac", limit: 4)
            let premature = try await store.resolveSupersededDiscovery(early, through: 4, head: head)
            XCTAssertFalse(premature)
            let prematureFold = try await store.coalesceSettledFileHints(clientID: "mac")
            XCTAssertEqual(prematureFold, 0)
            try await store.resolveDiscoveryAlreadyCurrent(later, clientID: "mac", nativeID: "file",
                                                          current: head.observation, confirmedHead: head)
            let suggestions = try await store.laterDiscoveryResolutions(clientID: "mac")
            XCTAssertEqual(suggestions[1], 4)
            let accepted = try await store.resolveSupersededDiscovery(early, through: 4, head: head)
            XCTAssertEqual(accepted, !interrupted)
            let pending = try await store.pendingDiscoveryChanges(clientID: "mac")
            XCTAssertEqual(pending.contains(early), interrupted)
            let folded = try await store.coalesceSettledFileHints(clientID: "mac")
            XCTAssertEqual(folded, interrupted ? 3 : 0)
            let repeated = try await store.coalesceSettledFileHints(clientID: "mac")
            XCTAssertEqual(repeated, 0)
            let version = try await store.objectVersion("file")
            XCTAssertEqual(version?.record, head)
            let projections = try await store.pendingProjections()
            XCTAssertTrue(projections.isEmpty)
        }
    }

    func testHistoricalObservationSettlesHintWithoutRevertingNewHead() async throws {
        let (store, _) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let old = try await baseline(store, id: "file", path: "file", parent: root, file: true).receipt.object
        let first = discoveryChange(old, replacement: true)
        let witness = NASDirectoryDiscoveryEvent(sequence: 2, directory: "", name: "file", kind: "changed",
                                                 before: first.after, after: first.before)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 2, events: [first, witness]), clientID: "mac", limit: 2)
        try await store.resolveDiscoveryAlreadyCurrent(witness, clientID: "mac", nativeID: "file", current: old.observation, confirmedHead: old)
        let refresh = try receipt([old], root: old, sequence: 1, path: "file", edit: true)
        try await store.receiveRemoteChanges(.init(after: 0, next: 1, events: [refresh]), clientID: "mac", limit: 1)
        let ids = try await store.admitRemoteChange(refresh, local: [proof(old)])
        let head = refresh.after[0]
        let early = try await store.resolveSupersededDiscovery(first, through: 2, head: head)
        XCTAssertFalse(early)
        let publications = try await store.pendingProjections()
        try await store.acknowledgeProjection(sequence: publications[0].sequence, operationID: ids[0])
        let suggestions = try await store.laterDiscoveryResolutions(clientID: "mac")
        XCTAssertEqual(suggestions[first.sequence], witness.sequence)
        let accepted = try await store.resolveSupersededDiscovery(first, through: 2, head: head)
        XCTAssertTrue(accepted)
        let current = try await store.objectVersion("file")
        XCTAssertEqual(current?.record, head)
    }

    func testMissingHintRequiresConfirmedReappearanceOfSameFile() async throws {
        let (store, _) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let head = try await baseline(store, id: "file", path: "file", parent: root, file: true).receipt.object
        let hint = discoveryChange(head, replacement: true)
        let wrong = NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "file", kind: "missing", before: hint.after, after: nil)
        let back = NASDirectoryDiscoveryEvent(sequence: 2, directory: "", name: "file", kind: "appeared", before: nil, after: hint.before)
        let missing = NASDirectoryDiscoveryEvent(sequence: 3, directory: "", name: "file", kind: "missing", before: hint.before, after: nil)
        let confirmed = NASDirectoryDiscoveryEvent(sequence: 4, directory: "", name: "file", kind: "appeared", before: nil, after: hint.before)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 4, events: [wrong, back, missing, confirmed]), clientID: "mac", limit: 4)
        let early = try await store.resolveSupersededDiscovery(missing, through: 4, head: head)
        XCTAssertFalse(early)
        for e in [back, confirmed] {
            try await store.resolveDiscoveryAlreadyCurrent(e, clientID: "mac", nativeID: "file", current: head.observation, confirmedHead: head)
        }
        let wrongAccepted = try await store.resolveSupersededDiscovery(wrong, through: 2, head: head)
        let accepted = try await store.resolveSupersededDiscovery(missing, through: 4, head: head)
        XCTAssertFalse(wrongAccepted)
        XCTAssertTrue(accepted)
    }

    func testWitnessSkipsIntermediateReceiptWithDifferentRevision() async throws {
        let (store, _) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let file = try await baseline(store, id: "file", path: "file", parent: root, file: true)
        let head = file.receipt.object
        let hint = discoveryChange(head)
        let first = NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "file", kind: "appeared", before: nil, after: hint.before)
        let middle = NASDirectoryDiscoveryEvent(sequence: 2, directory: "", name: "file", kind: "changed", before: hint.before, after: hint.after)
        let last = NASDirectoryDiscoveryEvent(sequence: 3, directory: "", name: "file", kind: "changed", before: hint.after, after: hint.before)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 3, events: [first, middle, last]), clientID: "mac", limit: 3)
        let intermediate = try receipt([head], root: head, sequence: 1, path: "file", edit: true)
        try await store.receiveRemoteChanges(.init(after: 0, next: 1, events: [intermediate]), clientID: "mac", limit: 1)
        try await store.resolveDiscoveryChange(middle, clientID: "mac", receipt: intermediate)
        try await store.resolveDiscoveryAlreadyCurrent(last, clientID: "mac", nativeID: "file", current: head.observation, confirmedHead: head)
        let witnesses = try await store.laterDiscoveryResolutions(clientID: "mac")
        XCTAssertEqual(witnesses[first.sequence], last.sequence)
        let accepted = try await store.resolveSupersededDiscovery(first, through: last.sequence, head: head)
        XCTAssertTrue(accepted)
        let pending = try await store.pendingRemoteChanges(clientID: "mac")
        XCTAssertEqual(pending, [intermediate])
    }

    func testReplacementHintRequiresTheAlreadyCommittedNewIdentity() async throws {
        let (store, _) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let file = try await baseline(store, id: "file", path: "file", parent: root, file: true)
        let head = file.receipt.object
        let different = discoveryChange(head, replacement: true)
        let hint = NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "file", kind: "changed",
                                               before: different.after, after: different.before)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 1, events: [hint]), clientID: "mac", limit: 1)
        do {
            try await store.resolveDiscoveryAlreadyCurrent(hint, clientID: "mac", nativeID: "file", current: head.observation)
            XCTFail("replacement accepted without authenticated head")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        try await store.resolveDiscoveryAlreadyCurrent(hint, clientID: "mac", nativeID: "file", current: head.observation, confirmedHead: head)
        let current = try await store.objectVersion("file")
        let publications = try await store.pendingProjections()
        let remaining = try await store.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertEqual(current?.record, head)
        XCTAssertTrue(publications.isEmpty)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testHistoricalAppearanceRequiresCurrentSamePhysicalObject() async throws {
        let (store, _) = try store(); let root = try await baseline(store, id: "root", path: "", parent: nil)
        let file = try await baseline(store, id: "file", path: "file", parent: root, file: true)
        let o = file.receipt.object.observation
        let entry = NASInventoryEntry(name: "file", kind: "file", device: o.device, inode: o.inode, size: o.size, mtime_ns: o.mtime_ns, ctime_ns: o.ctime_ns, links: 1)
        let event = NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "file", kind: "appeared", before: nil, after: entry)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 1, events: [event]), clientID: "mac", limit: 1)
        let wrong = NASObjectObservation(path: o.path, kind: o.kind, device: o.device, inode: o.inode, size: o.size, mtime_ns: o.mtime_ns, ctime_ns: o.ctime_ns, sha256: o.sha256, md5: o.md5, physical_id: String(repeating: "f", count: 64))
        do { try await store.resolveDiscoveryAlreadyCurrent(event, clientID: "mac", nativeID: "file", current: wrong); XCTFail("different physical object accepted") } catch {}
        try await store.resolveDiscoveryAlreadyCurrent(event, clientID: "mac", nativeID: "file", current: o)
        let pending = try await store.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertTrue(pending.isEmpty)
    }

    func testHistoricalMissingNeedsCommittedDeleteReceiptAndDoesNotDeleteAgain() async throws {
        let (store, url) = try store(); let root = try await baseline(store, id: "root", path: "", parent: nil)
        let file = try await baseline(store, id: "file", path: "file", parent: root, file: true)
        let o = file.receipt.object.observation
        let old = NASInventoryEntry(name: "file", kind: "file", device: o.device, inode: o.inode, size: o.size, mtime_ns: o.mtime_ns, ctime_ns: o.ctime_ns, links: 1)
        let event = NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "file", kind: "missing", before: old, after: nil)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 1, events: [event]), clientID: "mac", limit: 1)
        do { try await store.resolveDiscoveryCommittedDeletion(event, clientID: "mac"); XCTFail("absence was treated as deletion") } catch {}
        let op = KernelOperation(id: "delete", objectID: "file", generation: "g2", action: .deleteRemote, parentID: "root", name: "file", expectedRemoteRevision: file.receipt.object.revision)
        _ = try await store.admitObjectMutation(op, clientID: "mac", requestAlias: "delete", context: .init(relativePath: "file", byteCount: o.size, md5: o.md5), expectedCurrentOperationID: nil)
        let claimed = try await store.claim(owner: "test", operationID: op.id), bound = try await store.boundObjectMutation(operationID: op.id)
        let lease = try XCTUnwrap(claimed), request = try XCTUnwrap(bound), digest = try request.requestDigest()
        let deleted = file.receipt.object.relocating(path: "file", revision: digest, deleted: true)
        try await store.markSent(lease)
        try await store.confirmObjectMutation(lease, receipt: .init(operation: op.id, request_digest: digest, object: deleted))
        try await store.resolveDiscoveryCommittedDeletion(event, clientID: "mac")
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        try await reopened.resolveDiscoveryCommittedDeletion(event, clientID: "mac")
        let pending = try await reopened.pendingDiscoveryChanges(clientID: "mac"), saved = try await reopened.objectVersion("file")
        XCTAssertTrue(pending.isEmpty); XCTAssertEqual(saved?.record, deleted)
        let wrong = NASInventoryEntry(name: "file", kind: "file", device: o.device, inode: o.inode + 1, size: o.size, mtime_ns: o.mtime_ns, ctime_ns: o.ctime_ns, links: 1)
        let later = NASDirectoryDiscoveryEvent(sequence: 2, directory: "", name: "file", kind: "missing", before: wrong, after: nil)
        try await reopened.receiveDiscoveryChanges(.init(after: 1, next: 2, events: [later]), clientID: "mac", limit: 1)
        do { try await reopened.resolveDiscoveryCommittedDeletion(later, clientID: "mac"); XCTFail("different inode was acknowledged") } catch {}
        let unresolved = try await reopened.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertEqual(unresolved, [later])
        let appeared = NASDirectoryDiscoveryEvent(sequence: 3, directory: "", name: "file", kind: "appeared", before: nil, after: old)
        try await reopened.receiveDiscoveryChanges(.init(after: 2, next: 3, events: [appeared]), clientID: "mac", limit: 1)
        do {
            try await reopened.resolveDiscoveryCommittedDeletion(appeared, clientID: "mac")
            XCTFail("an appearance needs fresh NAS absence evidence")
        } catch { XCTAssertEqual(error as? KernelError, .notReady) }
        let directory = root.receipt.object.observation
        let proof = NASMissingDescendantProof(targetPath: "file", ancestorPath: "", ancestorDevice: directory.device,
            ancestorInode: directory.inode, missingComponent: "file", snapshot: String(repeating: "a", count: 64))
        try await reopened.resolveDiscoveryCommittedDeletion(appeared, clientID: "mac", authoritativeAbsence: proof)
        let afterAppearance = try await reopened.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertEqual(afterAppearance, [later])
        let changed = NASDirectoryDiscoveryEvent(sequence: 4, directory: "", name: "file", kind: "changed", before: wrong, after: old)
        let replaced = NASDirectoryDiscoveryEvent(sequence: 5, directory: "", name: "file", kind: "changed", before: old, after: wrong)
        try await reopened.receiveDiscoveryChanges(.init(after: 3, next: 5, events: [changed, replaced]), clientID: "mac", limit: 2)
        do {
            try await reopened.resolveDiscoveryCommittedDeletion(changed, clientID: "mac")
            XCTFail("change consumed without current absence")
        } catch KernelError.notReady {}
        try await reopened.resolveDiscoveryCommittedDeletion(changed, clientID: "mac", authoritativeAbsence: proof)
        do {
            try await reopened.resolveDiscoveryCommittedDeletion(replaced, clientID: "mac", authoritativeAbsence: proof)
            XCTFail("replacement inode consumed")
        } catch KernelError.notReady {}
        let remaining = try await reopened.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertEqual(remaining, [later, replaced])
        let withoutTerminalProof = try await reopened.coalesceSettledFileHints(clientID: "mac")
        XCTAssertEqual(withoutTerminalProof, 0)
        let final = NASDirectoryDiscoveryEvent(sequence: 6, directory: "", name: "file", kind: "missing", before: old, after: nil)
        try await reopened.receiveDiscoveryChanges(.init(after: 5, next: 6, events: [final]), clientID: "mac", limit: 1)
        try await reopened.resolveDiscoveryCommittedDeletion(final, clientID: "mac")
        let folded = try await reopened.coalesceSettledFileHints(clientID: "mac")
        XCTAssertEqual(folded, 2)
        let version = try await reopened.objectVersion("file")
        XCTAssertEqual(version?.record, deleted)

    }
    func testHistoricalMoveBeyond256ReceiptsUsesExactObservation() async throws {
        let (store, _) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let file = try await baseline(store, id: "file", path: "initial", parent: root, file: true)
        var head = file.receipt.object
        var predecessor: String?
        for index in 0...260 {
            let name = "name-\(index)"
            let op = KernelOperation(id: "move-\(index)", objectID: "file", generation: "g-\(index)",
                action: .moveRemote, parentID: "root", name: name, expectedRemoteRevision: head.revision)
            _ = try await store.admitObjectMutation(op, clientID: "mac", requestAlias: op.id,
                context: .init(relativePath: name, observation: head.observation), expectedCurrentOperationID: predecessor)
            let claim = try await store.claim(owner: "test", operationID: op.id)
            let bound = try await store.boundObjectMutation(operationID: op.id)
            let lease = try XCTUnwrap(claim), digest = try XCTUnwrap(bound).requestDigest()
            head = head.relocating(path: name, revision: digest)
            try await store.markSent(lease)
            try await store.confirmObjectMutation(lease, receipt: .init(operation: op.id, request_digest: digest, object: head))
            let pending = try await store.pendingProjections()
            try await store.acknowledgeProjection(sequence: try XCTUnwrap(pending.first).sequence, operationID: op.id)
            predecessor = op.id
        }
        let path = "name-0", o = file.receipt.object.observation, ancestor = root.receipt.object.observation
        let absence = NASMissingDescendantProof(targetPath: path, ancestorPath: "", ancestorDevice: ancestor.device,
            ancestorInode: ancestor.inode, missingComponent: path, snapshot: String(repeating: "a", count: 64))
        let events = [Int64(1), 2].map { sequence in
            NASDirectoryDiscoveryEvent(sequence: sequence, directory: "", name: path, kind: "missing",
                before: .init(name: path, kind: "file", device: o.device, inode: o.inode, size: o.size,
                              mtime_ns: o.mtime_ns, ctime_ns: o.ctime_ns + sequence - 1, links: 1), after: nil)
        }
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 2, events: events), clientID: "mac", limit: 2)
        let exact = try await store.resolveHistoricalFileMove(events[0], head: head, absence: absence)
        let different = try await store.resolveHistoricalFileMove(events[1], head: head, absence: absence)
        XCTAssertTrue(exact)
        XCTAssertFalse(different)
    }

    func testMissingOldNameRequiresCommittedMoveOfTheExactDirectory() async throws {
        let (store, url) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let directory = try await baseline(store, id: "dir", path: "old", parent: root)
        let originalVersion = try await store.objectVersion("dir")
        let original = try XCTUnwrap(originalVersion)
        let o = original.record.observation
        func missing(sequence: Int64, ctime: Int64) -> NASDirectoryDiscoveryEvent {
            let entry = NASInventoryEntry(name: "old", kind: "directory", device: o.device, inode: o.inode,
                size: 4096, mtime_ns: o.mtime_ns, ctime_ns: ctime, links: 2)
            return .init(sequence: sequence, directory: "", name: "old", kind: "missing", before: entry, after: nil)
        }
        let event = missing(sequence: 1, ctime: o.ctime_ns)
        let reused = missing(sequence: 2, ctime: o.ctime_ns + 1)
        let appearance = NASDirectoryDiscoveryEvent(sequence: 3, directory: "", name: "old", kind: "appeared",
            before: nil, after: event.before)
        let reusedAppearance = NASDirectoryDiscoveryEvent(sequence: 4, directory: "", name: "old", kind: "appeared",
            before: nil, after: reused.before)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "e", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 4, events: [event, reused, appearance, reusedAppearance]),
            clientID: "mac", limit: 4)
        let key = try KernelNativeChange.requestKey(nativeID: "dir", baseToken: "base", action: "modify",
            parentID: "root", name: "new", sha256: nil)
        let change = KernelNativeChange(id: "rename", key: key, baseToken: "base", action: "modify",
            generation: "g2", rootIdentity: "root-identity", original: original,
            parentID: "root", name: "new", relativePath: "new", payloadID: nil)
        try await store.prepareNativeChange(change)
        let operation = KernelOperation(id: change.moveID, objectID: "dir", generation: "g2",
            action: .moveRemote, parentID: "root", name: "new", expectedRemoteRevision: directory.receipt.object.revision)
        _ = try await store.admitObjectMutation(operation, clientID: "mac", requestAlias: key,
            context: .init(relativePath: "new", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
        do { try await store.resolveDiscoveryCommittedMove(event, clientID: "mac"); XCTFail("uncommitted move accepted") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
        let claimed = try await store.claim(owner: "test", operationID: operation.id)
        let bound = try await store.boundObjectMutation(operationID: operation.id)
        let lease = try XCTUnwrap(claimed), request = try XCTUnwrap(bound), digest = try request.requestDigest()
        let moved = original.record.relocating(path: "new", revision: digest)
        try await store.markSent(lease)
        try await store.confirmObjectMutation(lease, receipt: .init(operation: operation.id, request_digest: digest, object: moved))
        try await store.resolveDiscoveryCommittedMove(event, clientID: "mac")

        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        try await reopened.resolveDiscoveryCommittedMove(event, clientID: "mac")
        do { try await reopened.resolveDiscoveryCommittedMove(reused, clientID: "mac"); XCTFail("reused inode accepted") }
        catch { XCTAssertEqual(error as? KernelError, .notReady) }
        let hasMove = try await reopened.hasDiscoveryCommittedMove(from: "old", clientID: "mac")
        XCTAssertTrue(hasMove)
        do {
            try await reopened.resolveDiscoveryCommittedMove(appearance, clientID: "mac")
            XCTFail("an appearance needs fresh NAS absence evidence")
        } catch { XCTAssertEqual(error as? KernelError, .notReady) }
        let dir = root.receipt.object.observation
        let wrongAncestor = NASMissingDescendantProof(targetPath: "old", ancestorPath: "", ancestorDevice: dir.device,
            ancestorInode: dir.inode + 1, missingComponent: "old", snapshot: String(repeating: "a", count: 64))
        do {
            try await reopened.resolveDiscoveryCommittedMove(appearance, clientID: "mac", authoritativeAbsence: wrongAncestor)
            XCTFail("absence for a different ancestor accepted")
        } catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let proof = NASMissingDescendantProof(targetPath: "old", ancestorPath: "", ancestorDevice: dir.device,
            ancestorInode: dir.inode, missingComponent: "old", snapshot: String(repeating: "a", count: 64))
        do {
            try await reopened.resolveDiscoveryCommittedMove(reusedAppearance, clientID: "mac", authoritativeAbsence: proof)
            XCTFail("appearance from a different generation accepted")
        } catch { XCTAssertEqual(error as? KernelError, .notReady) }
        try await reopened.resolveDiscoveryCommittedMove(appearance, clientID: "mac", authoritativeAbsence: proof)
        try await reopened.resolveDiscoveryCommittedMove(appearance, clientID: "mac", authoritativeAbsence: proof)
        let pending = try await reopened.pendingDiscoveryChanges(clientID: "mac")
        let current = try await reopened.objectVersion("dir")
        XCTAssertEqual(pending, [reused, reusedAppearance])
        XCTAssertEqual(current?.record, moved)
    }

    func testCommittedDirectoryMoveAcceptsIntermediateChildMtimeCtimeBeforeRename() async throws {
        let (store, _) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let directory = try await baseline(store, id: "dir", path: "old", parent: root)
        let originalVersion = try await store.objectVersion("dir")
        let original = try XCTUnwrap(originalVersion)
        let o = original.record.observation

        // Children added inside "old" advance its mtime/ctime before the directory is renamed;
        // rename(2) then advances ctime again while preserving the pre-rename mtime.
        let childAddedTime = o.mtime_ns + 100
        let renameCtime = childAddedTime + 50
        let preRenameMissing = NASDirectoryDiscoveryEvent(
            sequence: 1, directory: "", name: "old", kind: "missing",
            before: NASInventoryEntry(name: "old", kind: "directory", device: o.device, inode: o.inode,
                                      size: 4096, mtime_ns: childAddedTime, ctime_ns: childAddedTime, links: 3),
            after: nil
        )
        let postRenameReused = NASDirectoryDiscoveryEvent(
            sequence: 2, directory: "", name: "old", kind: "missing",
            before: NASInventoryEntry(name: "old", kind: "directory", device: o.device, inode: o.inode,
                                      size: 4096, mtime_ns: childAddedTime, ctime_ns: renameCtime + 1, links: 2),
            after: nil
        )
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "f", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 2, events: [preRenameMissing, postRenameReused]),
            clientID: "mac", limit: 2)

        let key = try KernelNativeChange.requestKey(nativeID: "dir", baseToken: "base", action: "modify",
            parentID: "root", name: "new", sha256: nil)
        let change = KernelNativeChange(id: "rename-dir", key: key, baseToken: "base", action: "modify",
            generation: "g2", rootIdentity: "root-identity", original: original,
            parentID: "root", name: "new", relativePath: "new", payloadID: nil)
        try await store.prepareNativeChange(change)
        let operation = KernelOperation(id: change.moveID, objectID: "dir", generation: "g2",
            action: .moveRemote, parentID: "root", name: "new", expectedRemoteRevision: directory.receipt.object.revision)
        _ = try await store.admitObjectMutation(operation, clientID: "mac", requestAlias: key,
            context: .init(relativePath: "new", byteCount: 0, md5: nil), expectedCurrentOperationID: nil)
        let claimed = try await store.claim(owner: "test", operationID: operation.id)
        let bound = try await store.boundObjectMutation(operationID: operation.id)
        let lease = try XCTUnwrap(claimed), request = try XCTUnwrap(bound), digest = try request.requestDigest()
        let movedObs = NASObjectObservation(path: "new", kind: "directory", device: o.device, inode: o.inode,
            size: 0, mtime_ns: childAddedTime, ctime_ns: renameCtime, sha256: "", md5: "", physical_id: o.physical_id,
            digest_version: o.digest_version)
        let moved = NASObjectRecord(id: original.record.id, client: original.record.client,
            native_id: original.record.native_id, parent: original.record.parent, revision: digest,
            observation: movedObs, deleted: false)
        try await store.markSent(lease)
        try await store.confirmObjectMutation(lease, receipt: .init(operation: operation.id, request_digest: digest, object: moved))

        try await store.resolveDiscoveryCommittedMove(preRenameMissing, clientID: "mac")
        do {
            try await store.resolveDiscoveryCommittedMove(postRenameReused, clientID: "mac")
            XCTFail("post-move reused inode must remain rejected")
        } catch {
            XCTAssertEqual(error as? KernelError, .notReady)
        }
        let pending = try await store.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertEqual(pending, [postRenameReused])
    }

    func testResolveDiscoveryByAbsentStateConvergesAbsentPathAndRejectsLiveObject() async throws {
        let (store, _) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let liveFile = try await baseline(store, id: "live-file", path: "keep.txt", parent: root, file: true)
        let r = root.receipt.object.observation
        let absentEvent = NASDirectoryDiscoveryEvent(
            sequence: 1, directory: "", name: "gone.tmp", kind: "missing",
            before: NASInventoryEntry(name: "gone.tmp", kind: "file", device: r.device, inode: 9991,
                                      size: 12, mtime_ns: 100, ctime_ns: 100, links: 1),
            after: nil
        )
        let liveEvent = NASDirectoryDiscoveryEvent(
            sequence: 2, directory: "", name: "keep.txt", kind: "missing",
            before: NASInventoryEntry(name: "keep.txt", kind: "file", device: liveFile.receipt.object.observation.device,
                                      inode: liveFile.receipt.object.observation.inode,
                                      size: 12, mtime_ns: 100, ctime_ns: 100, links: 1),
            after: nil
        )
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "a", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 2, events: [absentEvent, liveEvent]),
            clientID: "mac", limit: 2)

        let badAncestor = NASMissingDescendantProof(targetPath: "gone.tmp", ancestorPath: "", ancestorDevice: r.device,
            ancestorInode: r.inode + 99, missingComponent: "gone.tmp", snapshot: String(repeating: "b", count: 64))
        do {
            _ = try await store.resolveDiscoveryByAbsentState(absentEvent, clientID: "mac", absence: badAncestor)
            XCTFail("wrong ancestor inode must be rejected")
        } catch {
            XCTAssertEqual(error as? KernelError, .conflict)
        }

        let validAbsent = NASMissingDescendantProof(targetPath: "gone.tmp", ancestorPath: "", ancestorDevice: r.device,
            ancestorInode: r.inode, missingComponent: "gone.tmp", snapshot: String(repeating: "b", count: 64))
        let settled = try await store.resolveDiscoveryByAbsentState(absentEvent, clientID: "mac", absence: validAbsent)
        XCTAssertTrue(settled)
        // Idempotent on repeat call
        let settledAgain = try await store.resolveDiscoveryByAbsentState(absentEvent, clientID: "mac", absence: validAbsent)
        XCTAssertTrue(settledAgain)

        // Never swallow a missing event while Mac still tracks a live object at that path
        let liveAbsence = NASMissingDescendantProof(targetPath: "keep.txt", ancestorPath: "", ancestorDevice: r.device,
            ancestorInode: r.inode, missingComponent: "keep.txt", snapshot: String(repeating: "b", count: 64))
        do {
            _ = try await store.resolveDiscoveryByAbsentState(liveEvent, clientID: "mac", absence: liveAbsence)
            XCTFail("must never settle absent state while live object exists locally")
        } catch {
            XCTAssertEqual(error as? KernelError, .conflict)
        }
        let pending = try await store.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertEqual(pending, [liveEvent])
    }

    func testResolveDiscoveryByConvergedStateSettlesStaleHintAndRejectsMismatchedHead() async throws {
        let (store, _) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let file = try await baseline(store, id: "doc", path: "doc.txt", parent: root, file: true)
        let head = file.receipt.object
        let o = head.observation

        // Stale missing hint from a prior replaced inode before atomic-save convergence
        let staleMissing = NASDirectoryDiscoveryEvent(
            sequence: 1, directory: "", name: "doc.txt", kind: "missing",
            before: NASInventoryEntry(name: "doc.txt", kind: "file", device: o.device, inode: o.inode + 77,
                                      size: 42, mtime_ns: o.mtime_ns - 10, ctime_ns: o.ctime_ns - 10, links: 1),
            after: nil
        )
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "c", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 1, events: [staleMissing]),
            clientID: "mac", limit: 1)

        // Mismatched live observation (external NAS edit) must NOT settle
        let externallyModified = NASObjectObservation(path: o.path, kind: o.kind, device: o.device, inode: o.inode,
            size: o.size + 1, mtime_ns: o.mtime_ns + 5, ctime_ns: o.ctime_ns + 5,
            sha256: String(repeating: "9", count: 64), md5: String(repeating: "9", count: 32),
            physical_id: o.physical_id, digest_version: o.digest_version)
        let rejected = try await store.resolveDiscoveryByConvergedState(
            staleMissing, clientID: "mac", nativeID: "doc", fresh: externallyModified, confirmedHead: head
        )
        XCTAssertFalse(rejected)

        // Exact converged live observation settles cleanly
        let settled = try await store.resolveDiscoveryByConvergedState(
            staleMissing, clientID: "mac", nativeID: "doc", fresh: o, confirmedHead: head
        )
        XCTAssertTrue(settled)
        let pending = try await store.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertTrue(pending.isEmpty)
    }

    func testPruneSettledDiscoveryHistoryRespectsKeepRecentAndPendingFence() async throws {
        let (store, _) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let r = root.receipt.object.observation
        let events = (1...10).map { seq -> NASDirectoryDiscoveryEvent in
            NASDirectoryDiscoveryEvent(
                sequence: Int64(seq), directory: "", name: "f\(seq).tmp", kind: "missing",
                before: NASInventoryEntry(name: "f\(seq).tmp", kind: "file", device: r.device, inode: UInt64(1000 + seq),
                                          size: 1, mtime_ns: Int64(seq), ctime_ns: Int64(seq), links: 1),
                after: nil
            )
        }
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 0, sourceDigest: String(repeating: "d", count: 64))
        try await store.receiveDiscoveryChanges(.init(after: 0, next: 10, events: events), clientID: "mac", limit: 10)

        // Admit 1..6 and 8..10; leave 7 pending as a fence.
        for e in events where e.sequence != 7 {
            let proof = NASMissingDescendantProof(targetPath: e.name, ancestorPath: "", ancestorDevice: r.device,
                ancestorInode: r.inode, missingComponent: e.name, snapshot: String(repeating: "e", count: 64))
            let ok = try await store.resolveDiscoveryByAbsentState(e, clientID: "mac", absence: proof)
            XCTAssertTrue(ok)
        }

        // keepRecent=4 keeps 4 newest admitted (6,8,9,10) AND minPending=7 fences at 7 -> prunes 1..5
        let prunedFirst = try await store.pruneSettledDiscoveryHistory(clientID: "mac", keepRecent: 4, batchLimit: 100)
        XCTAssertEqual(prunedFirst, 5)
        let pendingAfterFirst = try await store.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertEqual(pendingAfterFirst.map(\.sequence), [7])

        // Admit 7, then prune with keepRecent=2 -> prunes 6,7,8, keeping 9,10
        let proof7 = NASMissingDescendantProof(targetPath: "f7.tmp", ancestorPath: "", ancestorDevice: r.device,
            ancestorInode: r.inode, missingComponent: "f7.tmp", snapshot: String(repeating: "e", count: 64))
        let ok7 = try await store.resolveDiscoveryByAbsentState(events[6], clientID: "mac", absence: proof7)
        XCTAssertTrue(ok7)
        let prunedSecond = try await store.pruneSettledDiscoveryHistory(clientID: "mac", keepRecent: 2, batchLimit: 100)
        XCTAssertEqual(prunedSecond, 3)
        let prunedThird = try await store.pruneSettledDiscoveryHistory(clientID: "mac", keepRecent: 2, batchLimit: 100)
        XCTAssertEqual(prunedThird, 0)
    }

    func testInboxSurvivesRestartAndLocalConflictThenUsesUnifiedOutbox() async throws {
        let (store, url) = try store(); let root = try await baseline(store, id: "root", path: "", parent: nil)
        let file = try await baseline(store, id: "file", path: "file", parent: root, file: true)
        let event = try receipt([file.receipt.object], root: file.receipt.object, sequence: 1, path: "file", edit: true)
        let page = NASObjectChangePage(after: 0, next: 1, events: [event])
        try await store.receiveRemoteChanges(page, clientID: "mac", limit: 1)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let cursor = try await reopened.remoteCursor(clientID: "mac"); XCTAssertEqual(cursor, 1)
        let pending = try await reopened.pendingRemoteChanges(clientID: "mac"); XCTAssertEqual(pending, [event])
        let original = try await reopened.objectVersion("file"); XCTAssertEqual(original?.record, file.receipt.object)
        try await reopened.retainNativePayload(.init(id: "dirty", requestID: "observation", captureID: "dirty-capture", sha256: String(repeating: "f", count: 64), md5: String(repeating: "d", count: 32), byteCount: 7, origin: .localObservation))
        do { _ = try await reopened.admitRemoteChange(event, local: [proof(file.receipt.object, body: "dirty")]); XCTFail("dirty local edit overwritten") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let stillPending = try await reopened.pendingRemoteChanges(clientID: "mac"); XCTAssertEqual(stillPending, [event])
        try await reopened.retainNativePayload(.init(id: "clean", requestID: "observation", captureID: "clean-capture", sha256: file.receipt.object.observation.sha256, md5: file.receipt.object.observation.md5, byteCount: 6, origin: .localObservation))
        let ids = try await reopened.admitRemoteChange(event, local: [proof(file.receipt.object, body: "clean")]); XCTAssertEqual(ids.count, 1)
        let projections = try await reopened.pendingProjections(); XCTAssertEqual(projections.count, 1); XCTAssertEqual(projections[0].operation.action, .publishRemoteChange)
        let publication = try await reopened.remotePublication(operationID: ids[0]); XCTAssertEqual(publication?.after, event.after[0])
        let current = try await reopened.objectVersion("file"); XCTAssertEqual(current?.record, event.after[0]); XCTAssertEqual(current?.localGeneration, "g1")
        let state = try await reopened.objectState("file"); XCTAssertTrue(state!.pendingProjection); XCTAssertFalse(state!.systemConfirmed)
        let claim = try await reopened.claim(owner: "sender"); XCTAssertNil(claim)
        let captures = try await reopened.protectedCaptureCount(); XCTAssertEqual(captures, 1)
        try await reopened.receiveRemoteChanges(page, clientID: "mac", limit: 1)
        let again = try await reopened.admitRemoteChange(event, local: []); XCTAssertEqual(again, ids)
        let oldImport = try await reopened.importedBaseline(objectID: "file"); XCTAssertEqual(oldImport, file)
    }
    func testDirectoryRefreshAlreadyCoveredByImportedBaselineIsIdempotent() async throws {
        let (store, url) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let local = KernelBaselineObservation(domainID: "domain", rootIdentity: "root-identity", parentID: "root",
            local: .init(objectID: "dir", path: "dir", kind: .directory, presence: .placeholder, generation: "g1"))
        let oldObservation = NASObjectObservation(path: "dir", kind: "directory", device: 1, inode: 42, size: 0,
            mtime_ns: 1, ctime_ns: 2, sha256: "", md5: "", physical_id: KernelEncoding.hash(Data("dir".utf8)))
        let remoteID = NASObjectWire.remoteID(scope: "scope", client: "mac", nativeID: "dir")
        let old = NASObjectRecord(id: remoteID, client: "mac", native_id: "dir", parent: root.receipt.object.id,
            revision: String(repeating: "a", count: 64), observation: oldObservation, deleted: false)
        let covered = try receipt([old], root: old, sequence: 1, path: "dir")
        let different = try receipt([old], root: old, sequence: 2, path: "dir")
        let moved = try receipt([old], root: old, sequence: 3, path: "moved")
        let imported = covered.after[0]
        let request = NASBaselineImport(scope: "scope", client: "mac", decision: "import-dir", nativeID: "dir",
            parent: root.receipt.object.id, localGeneration: "g1", localPresence: "placeholder", localSHA256: "",
            evidenceDigest: try local.evidenceDigest(), expected: imported.observation, expectedRevision: imported.revision)
        let baseline = KernelImportedBaseline(observation: local, request: request,
            receipt: .init(decision: request.decision, request_digest: try request.requestDigest(), object: imported))
        try await store.prepareBaselineImport(.init(observation: local, request: request))
        try await store.importBaseline(baseline)
        try await store.receiveRemoteChanges(.init(after: 0, next: 3, events: [covered, different, moved]), clientID: "mac", limit: 3)
        let pruned = try await store.pruneSettledBaselines()
        XCTAssertEqual(pruned.importedPruned, 1)
        let didResolve = try await store.resolveRemoteCoveredByBaseline(covered)
        XCTAssertTrue(didResolve)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let again = try await reopened.resolveRemoteCoveredByBaseline(covered)
        let skippedDifferentVersion = try await reopened.resolveRemoteCoveredByBaseline(different)
        let skippedMove = try await reopened.resolveRemoteCoveredByBaseline(moved)
        let pending = try await reopened.pendingRemoteChanges(clientID: "mac")
        let projections = try await reopened.pendingProjections()
        XCTAssertTrue(again); XCTAssertFalse(skippedDifferentVersion); XCTAssertFalse(skippedMove)
        XCTAssertEqual(pending, [different, moved]); XCTAssertTrue(projections.isEmpty)
    }
    func testChildDirectoryTimesCanAdvancePastPendingParentTimes() async throws {
        let (store, _) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let dir = try await baseline(store, id: "dir", path: "dir", parent: root)
        let child = try await baseline(store, id: "child", path: "dir/child", parent: dir)
        let parentUpdate = try receipt([dir.receipt.object], root: dir.receipt.object, sequence: 1, path: "dir")
        let childUpdate = try receipt([child.receipt.object], root: child.receipt.object, sequence: 2, path: "dir/child")
        try await store.receiveRemoteChanges(.init(after: 0, next: 2, events: [parentUpdate, childUpdate]), clientID: "mac", limit: 2)
        let publications = try await store.admitRemoteChange(childUpdate, local: [proof(child.receipt.object)])
        let remaining = try await store.pendingRemoteChanges(clientID: "mac")
        XCTAssertEqual(publications.count, 1)
        XCTAssertEqual(remaining, [parentUpdate])
    }

    func testParentTimestampRefreshPreservesPendingChildDelete() async throws {
        let (store, _) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let dir = try await baseline(store, id: "dir", path: "dir", parent: root)
        let child = try await baseline(store, id: "child", path: "dir/child", parent: dir)
        let version = try await store.objectVersion("child")
        let key = try KernelNativeChange.requestKey(nativeID: "child", baseToken: "base", action: "delete",
                                                    parentID: "dir", name: "child", sha256: nil)
        let pending = KernelNativeChange(id: "child-delete", key: key, baseToken: "base", action: "delete",
            generation: "g1", rootIdentity: "root-identity", original: try XCTUnwrap(version), parentID: "dir",
            name: "child", relativePath: "dir/child", payloadID: nil)
        try await store.prepareNativeChange(pending)
        let earlier = try receipt([child.receipt.object], root: child.receipt.object, sequence: 1, path: "dir/child")
        let refresh = try receipt([dir.receipt.object], root: dir.receipt.object, sequence: 2, path: "dir")
        try await store.receiveRemoteChanges(.init(after: 0, next: 2, events: [earlier, refresh]), clientID: "mac", limit: 2)
        do {
            _ = try await store.admitRemoteChange(earlier, local: [proof(child.receipt.object)])
            XCTFail("a pending native delete must fence the same object")
        } catch { XCTAssertEqual(error as? KernelError, .inFlight) }
        let publications = try await store.admitRemoteChange(refresh, local: [proof(dir.receipt.object)])
        let originalDelete = try await store.nativeChange(key: key)
        let childVersion = try await store.objectVersion("child")
        let outstanding = try await store.pendingRemoteChanges(clientID: "mac")
        XCTAssertEqual(publications.count, 1)
        XCTAssertEqual(originalDelete, pending)
        XCTAssertEqual(childVersion, version)
        XCTAssertEqual(outstanding, [earlier])
    }

    func testDirectoryEventRequiresCompleteSubtreeAndOrdersParentBeforeChild() async throws {
        let (store, _) = try store(); let root = try await baseline(store, id: "root", path: "", parent: nil)
        let dir = try await baseline(store, id: "dir", path: "dir", parent: root)
        let file = try await baseline(store, id: "file", path: "dir/file", parent: dir, file: true)
        let partial = try receipt([dir.receipt.object], root: dir.receipt.object, sequence: 1, path: "moved")
        try await store.receiveRemoteChanges(.init(after: 0, next: 1, events: [partial]), clientID: "mac", limit: 1)
        do { _ = try await store.admitRemoteChange(partial, local: [proof(dir.receipt.object)]); XCTFail("partial subtree accepted") }
        catch { XCTAssertEqual(error as? KernelError, .conflict) }
        let full = try receipt([dir.receipt.object, file.receipt.object], root: dir.receipt.object, sequence: 2, path: "moved")
        try await store.receiveRemoteChanges(.init(after: 1, next: 2, events: [full]), clientID: "mac", limit: 1)
        do { _ = try await store.admitRemoteChange(full, local: [proof(dir.receipt.object), proof(file.receipt.object)]); XCTFail("earlier held event bypassed") }
        catch { XCTAssertEqual(error as? KernelError, .inFlight) }
        let (second, _) = try self.store()
        let root2 = try await baseline(second, id: "root", path: "", parent: nil)
        let dir2 = try await baseline(second, id: "dir", path: "dir", parent: root2)
        let file2 = try await baseline(second, id: "file", path: "dir/file", parent: dir2, file: true)
        let complete = try receipt([dir2.receipt.object, file2.receipt.object], root: dir2.receipt.object, sequence: 1, path: "moved")
        try await second.receiveRemoteChanges(.init(after: 0, next: 1, events: [complete]), clientID: "mac", limit: 1)
        let ids = try await second.admitRemoteChange(complete, local: [proof(dir2.receipt.object), proof(file2.receipt.object)]); XCTAssertEqual(ids.count, 2)
        let projections = try await second.pendingProjections(); XCTAssertEqual(projections.map { $0.operation.objectID }, ["dir", "file"])
        let child = try await second.objectVersion("file"); XCTAssertEqual(child?.record.observation.path, "moved/file")
    }

    func testUnboundNativeCallbackBlocksInboundAndOrdinaryEnqueueRejectsInbound() async throws {
        let (store, _) = try store(); let root = try await baseline(store, id: "root", path: "", parent: nil)
        let file = try await baseline(store, id: "file", path: "file", parent: root, file: true)
        let event = try receipt([file.receipt.object], root: file.receipt.object, sequence: 1, path: "file", edit: true)
        try await store.receiveRemoteChanges(.init(after: 0, next: 1, events: [event]), clientID: "mac", limit: 1)
        try await store.retainNativePayload(.init(id: "callback", requestID: "file", captureID: "captured", sha256: String(repeating: "c", count: 64), md5: String(repeating: "d", count: 32), byteCount: 7))
        do { _ = try await store.admitRemoteChange(event, local: [proof(file.receipt.object)]); XCTFail("callback gap overwritten") }
        catch { XCTAssertEqual(error as? KernelError, .inFlight) }
        do { _ = try await store.enqueue(.init(id: "bad", objectID: "file", generation: "g1", action: .publishRemoteChange, parentID: "root", name: "file", expectedRemoteRevision: file.receipt.object.revision), requestAlias: "bad"); XCTFail("unverified remote work enqueued") }
        catch { XCTAssertEqual(error as? KernelError, .invalidInput) }
        do { _ = try await store.enqueue(.init(id: "bad-create", objectID: "new", generation: "g1", action: .publishPlaceholder, parentID: "root", name: "new"), requestAlias: "bad-create"); XCTFail("unverified placeholder enqueued") }
        catch { XCTAssertEqual(error as? KernelError, .invalidInput) }
    }
    func testSchemaSevenNeedsExplicitMigrationAndPreservesBaseline() async throws {
        let (store, _) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ledger.sqlite")
        let fixture = try SQLiteConnection(url: url, create: true)
        try fixture.script(SyncKernelStore.schemaV7)
        try fixture.execute("INSERT INTO kernel_identity VALUES(1,'scope','domain',1)")
        try fixture.execute("INSERT INTO adapter_identity VALUES(1,?)", [.text(UUID().uuidString)])
        try fixture.execute("INSERT INTO imported_baselines VALUES(?,?,?,?,?)",
            [.text(root.request.native_id), .text(root.receipt.object.id), .text(root.request.expected.path),
             .text(root.request.decision), .text(try KernelEncoding.encode(root))])
        XCTAssertThrowsError(try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain"))
        let migrated = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", migrateV7: true)
        let preserved = try await migrated.importedBaseline(objectID: "root"); XCTAssertEqual(preserved, root)
        let cursor = try await migrated.remoteCursor(clientID: "mac"); XCTAssertEqual(cursor, 0)
    }

    func testLegacyQuarantineBlocksIncomingProjectionButKeepsFeedDurable() async throws {
        let (store, _) = try store(); let root = try await baseline(store, id: "root", path: "", parent: nil)
        let file = try await baseline(store, id: "file", path: "file", parent: root, file: true)
        let obligation = KernelLegacyObligation(key: "old-move", source: "namespace-operation", reason: "ambiguousRemoteStep",
            originalPayload: Data("old request".utf8), objectIDs: ["file"], paths: ["file", "target"])
        let migration = KernelLegacyMigration(id: "cutover", scope: "scope", domain: "domain", rootIdentity: "root-identity",
            backupManifestSHA256: String(repeating: "a", count: 64), obligationsSHA256: try KernelLegacyObligation.collectionDigest([obligation]), count: 1)
        try await store.beginLegacyMigration(migration)
        try await store.stageLegacyObligations([obligation], migrationID: migration.id)
        try await store.sealLegacyMigration(migrationID: migration.id)
        let event = try receipt([file.receipt.object], root: file.receipt.object, sequence: 1, path: "file", edit: true)
        try await store.receiveRemoteChanges(.init(after: 0, next: 1, events: [event]), clientID: "mac", limit: 1)
        do { _ = try await store.admitRemoteChange(event, local: [proof(file.receipt.object)]); XCTFail("legacy obligation overwritten") }
        catch { XCTAssertEqual(error as? KernelError, .inFlight) }
        let pending = try await store.pendingRemoteChanges(clientID: "mac"); XCTAssertEqual(pending, [event])
        let current = try await store.objectVersion("file"); XCTAssertEqual(current?.record, file.receipt.object)
        let publications = try await store.pendingProjections(); XCTAssertTrue(publications.isEmpty)
    }
}

extension RemoteIngressTests {
    func testDispatchRotatesPastStalledRenamesWithoutChangingAuditOrder() async throws {
        let (store, url) = try store()
        let root = try await baseline(store, id: "root", path: "", parent: nil)
        for i in 1...17 {
            let id = "file-\(i)", name = "new-\(i)"
            _ = try await baseline(store, id: id, path: id, parent: root, file: true)
            let raw = try await store.objectVersion(id)
            let original = try XCTUnwrap(raw)
            let token = original.record.observation.sha256
            let key = try KernelNativeChange.requestKey(nativeID: id, baseToken: token, action: "modify", parentID: "root", name: name, sha256: nil)
            let change = KernelNativeChange(id: "rename-\(i)", key: key, baseToken: token, action: "modify", generation: "g\(i)", rootIdentity: "root-identity", original: original, parentID: "root", name: name, relativePath: name, payloadID: nil)
            try await store.prepareNativeChange(change)
        }
        var seen = Set<String>()
        for i in 1...10 {
            let page = try await store.pendingNativeChanges(dispatchAt: Date().addingTimeInterval(Double(i)*60))
            seen.formUnion(page.map(\.id))
        }
        let audit = try await store.pendingNativeChanges()
        XCTAssertEqual(audit.first?.id, "rename-1")
        XCTAssertEqual(seen.count, 17)

        // Even restarting before a second page must not block a ready sibling.
        let now = Date(timeIntervalSince1970: 100)
        for change in audit.prefix(16) {
            let original = change.original
            let operation = KernelOperation(id: change.moveID, objectID: original.record.native_id,
                generation: change.generation, action: .moveRemote, parentID: "root", name: change.name,
                expectedRemoteRevision: original.record.revision)
            _ = try await store.admitObjectMutation(operation, clientID: "mac", requestAlias: change.key,
                context: .init(relativePath: change.name, byteCount: 6, md5: original.record.observation.md5),
                expectedCurrentOperationID: original.operationID)
            try await store.deferRetry(operationID: operation.id, now: now)
        }
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let ready = try await reopened.pendingNativeChanges(dispatchAt: now)
        XCTAssertEqual(ready.map(\.id), ["rename-17"])
        let preserved = try await reopened.pendingNativeChanges(limit: 32)
        XCTAssertEqual(preserved.count, 17)
        let due = try await reopened.pendingNativeChanges(limit: 32, dispatchAt: now.addingTimeInterval(10))
        XCTAssertEqual(due, preserved)
    }
}
