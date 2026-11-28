import XCTest
import SQLite3
@testable import BinDriveSyncKernel

final class DirectoryDiscoveryTests: XCTestCase, @unchecked Sendable {
    struct DiscoveryEndpoint: NASDirectoryDiscoveryTransport {
        let page: NASDirectoryDiscoveryPage
        let fail: Bool
        func discoveryChanges(scope: String, client: String, after: Int64, limit: Int) throws -> NASDirectoryDiscoveryPage {
            if fail { throw KernelError.notReady }
            return page
        }
    }
    func testRemoteOnlyWireRequiresPhysicalIdentityAndDoesNotClaimLocalBytes() throws {
        func request(physical: String?, localSHA: String = "", revision: String? = nil) -> NASBaselineImport {
            let remote = NASObjectObservation(path: "new", kind: "file", device: 1, inode: 2, size: 3, mtime_ns: 4, ctime_ns: 5,
                sha256: String(repeating: "a", count: 64), md5: String(repeating: "b", count: 32), physical_id: physical)
            return .init(scope: "scope", client: "mac", decision: "remote-only", nativeID: "new", parent: "parent",
                localGeneration: "verified-absence", localPresence: "absent", localSHA256: localSHA,
                evidenceDigest: String(repeating: "c", count: 64), expected: remote, expectedRevision: revision)
        }
        _ = try request(physical: String(repeating: "d", count: 64)).wireData()
        XCTAssertThrowsError(try request(physical: nil).wireData())
        XCTAssertThrowsError(try request(physical: String(repeating: "d", count: 64), localSHA: String(repeating: "a", count: 64)).wireData())
        XCTAssertThrowsError(try request(physical: String(repeating: "d", count: 64), revision: String(repeating: "e", count: 64)).wireData())
    }
    func testDecodesNASObservationsAndValidatesCursor() throws {
        let raw = #"""
        {"after":10,"next":13,"events":[
          {"sequence":11,"directory":"目录","name":"a.txt","kind":"appeared","after":{"name":"a.txt","kind":"file","device":1,"inode":2,"size":4,"mtime_ns":3,"ctime_ns":4,"links":1}},
          {"sequence":13,"directory":"目录","name":"b.txt","kind":"missing","before":{"name":"b.txt","kind":"file","device":1,"inode":3,"size":4,"mtime_ns":3,"ctime_ns":4,"links":1}}
        ]}
        """#
        let page = try JSONDecoder().decode(NASDirectoryDiscoveryPage.self, from: Data(raw.utf8))
        try page.validate(after: 10, limit: 2)
        XCTAssertThrowsError(try page.validate(after: 11, limit: 2))
        XCTAssertThrowsError(try page.validate(after: 10, limit: 1))
        try NASDirectoryDiscoveryPage(after: 13, next: 13, events: []).validate(after: 13, limit: 512)
    }

    func testRejectsMalformedOrReplayedObservations() throws {
        let entry = NASInventoryEntry(name: "a", kind: "file", device: 1, inode: 2, size: 4, mtime_ns: 3, ctime_ns: 4, links: 1)
        let valid = NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "a", kind: "appeared", before: nil, after: entry)
        let invalid = [
            NASDirectoryDiscoveryEvent(sequence: 1, directory: "../other", name: "a", kind: "appeared", before: nil, after: entry),
            NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "..", kind: "appeared", before: nil, after: entry),
            NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "b", kind: "missing", before: entry, after: nil),
            NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "a", kind: "missing", before: nil, after: entry),
            NASDirectoryDiscoveryEvent(sequence: 1, directory: "", name: "a", kind: "changed", before: entry, after: entry)
        ]
        for event in invalid {
            XCTAssertThrowsError(try NASDirectoryDiscoveryPage(after: 0, next: 1, events: [event]).validate(after: 0, limit: 2))
        }
        XCTAssertThrowsError(try NASDirectoryDiscoveryPage(after: 0, next: 1, events: [valid, valid]).validate(after: 0, limit: 2))
        XCTAssertThrowsError(try NASDirectoryDiscoveryPage(after: 0, next: 2, events: [valid]).validate(after: 0, limit: 2))
    }

    func testInboxSurvivesRestartRejectsAlteredReplayAndDoesNotSkipUnknownHistory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("kernel.sqlite")
        let store = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        do { _ = try await store.discoveryCursor(clientID: "mac"); XCTFail("uninitialized checkpoint") } catch {}
        let digest = String(repeating: "a", count: 64)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 10, sourceDigest: digest)
        let entry = NASInventoryEntry(name: "a", kind: "file", device: 1, inode: 2, size: 4, mtime_ns: 3, ctime_ns: 4, links: 1)
        let event = NASDirectoryDiscoveryEvent(sequence: 11, directory: "", name: "a", kind: "appeared", before: nil, after: entry)
        let page = NASDirectoryDiscoveryPage(after: 10, next: 11, events: [event])
        try await store.receiveDiscoveryChanges(page, clientID: "mac", limit: 10)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let cursor = try await reopened.discoveryCursor(clientID: "mac")
        let pending = try await reopened.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertEqual(cursor, 11); XCTAssertEqual(pending, [event])
        try await reopened.receiveDiscoveryChanges(page, clientID: "mac", limit: 10)
        try await reopened.initializeDiscoveryCursor(clientID: "mac", sequence: 10, sourceDigest: digest)
        do { try await reopened.initializeDiscoveryCursor(clientID: "mac", sequence: 11, sourceDigest: digest); XCTFail("changed checkpoint") } catch {}
        let altered = NASDirectoryDiscoveryEvent(sequence: 11, directory: "other", name: "a", kind: "appeared", before: nil, after: entry)
        do { try await reopened.receiveDiscoveryChanges(.init(after: 10, next: 11, events: [altered]), clientID: "mac", limit: 10); XCTFail("altered replay") } catch {}
        do { try await reopened.receiveDiscoveryChanges(.init(after: 12, next: 12, events: []), clientID: "mac", limit: 10); XCTFail("skipped cursor") } catch {}
        let final = try await reopened.discoveryCursor(clientID: "mac")
        let retained = try await reopened.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertEqual(final, 11); XCTAssertEqual(retained, [event])
    }

    func testV10MigrationRequiresExplicitAuthorizationAndPreservesIdentity() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("kernel.sqlite")
        let initial = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        let ledgerID = await initial.ledgerID
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        XCTAssertEqual(sqlite3_exec(db, "DROP INDEX object_version_deleted_paths; DROP INDEX object_version_live_parent; DROP TRIGGER provisional_retired_protected_capture; DROP TRIGGER provisional_retired_operation; DROP TRIGGER provisional_retired_native_change; DROP TRIGGER provisional_retired_payload_attach; DROP TRIGGER provisional_retired_payload_insert; DROP TRIGGER provisional_retired_baseline; DROP TABLE provisional_local_creations; DROP TABLE provisional_capture_retirements; DROP TABLE provisional_capture_slots; DROP TABLE provisional_presentations; DROP TABLE provisional_object_bindings; DROP TABLE provisional_identity_conflicts; DROP TABLE provisional_replay_conflicts; DROP TABLE provisional_reservations; DROP TABLE provisional_contexts; DROP TABLE discovery_imports; DROP TABLE discovery_resolutions; DROP TABLE discovery_inbox; DROP TABLE discovery_cursors; PRAGMA user_version=10;", nil, nil, nil), SQLITE_OK)
        try restoreLegacyOperationsSchema(db)
        sqlite3_close(db)
        XCTAssertThrowsError(try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain"))
        let migrated = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", migrateV10: true)
        let migratedID = await migrated.ledgerID
        XCTAssertEqual(migratedID, ledgerID)
        do { _ = try await migrated.discoveryCursor(clientID: "mac"); XCTFail("implicit discovery checkpoint") } catch {}
    }

    func testV11MigrationPreservesLedgerPayloadAndDiscoveryBeforeProvisionalHandoff() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("kernel.sqlite"), hash = String(repeating: "a", count: 64)
        let old = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        let id = await old.ledgerID
        let payload = KernelNativePayload(id: "capture", requestID: "request", captureID: "capture", sha256: hash,
                                          md5: String(repeating: "b", count: 32), byteCount: 8)
        try await old.retainNativePayload(payload)
        try await old.initializeDiscoveryCursor(clientID: "mac", sequence: 17, sourceDigest: hash)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        XCTAssertEqual(sqlite3_exec(db, "DROP INDEX object_version_deleted_paths; DROP INDEX object_version_live_parent; DROP TRIGGER provisional_retired_protected_capture; DROP TRIGGER provisional_retired_operation; DROP TRIGGER provisional_retired_native_change; DROP TRIGGER provisional_retired_payload_attach; DROP TRIGGER provisional_retired_payload_insert; DROP TRIGGER provisional_retired_baseline; DROP TABLE provisional_local_creations; DROP TABLE provisional_capture_retirements; DROP TABLE provisional_capture_slots; DROP TABLE provisional_presentations; DROP TABLE provisional_object_bindings; DROP TABLE provisional_identity_conflicts; DROP TABLE provisional_replay_conflicts; DROP TABLE provisional_reservations; DROP TABLE provisional_contexts; PRAGMA user_version=11;", nil, nil, nil), SQLITE_OK)
        try restoreLegacyOperationsSchema(db)
        sqlite3_close(db)
        XCTAssertThrowsError(try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain"))
        let migrated = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", migrateV11: true)
        let migratedID = await migrated.ledgerID
        let saved = try await migrated.nativePayload(payload.id)
        let cursor = try await migrated.discoveryCursor(clientID: "mac")
        XCTAssertEqual(migratedID, id); XCTAssertEqual(saved, payload); XCTAssertEqual(cursor, 17)
        let journal = try await RebuildProvisionalStore(ledger: migrated, epoch: "epoch", rootIdentity: "root", backingSHA256: hash, planSHA256: hash)
        let lock = try await journal.acquireRequestLock(requestID: "request")
        let reserved = try await journal.reserve(requestID: "request", parentID: "parent", name: "file", body: .protectedFile,
                                                  protectedPayload: payload, template: Data("template".utf8), lock: lock)
        XCTAssertEqual(reserved.protectedPayload, payload)
        let work = try await migrated.claim(owner: "test")
        XCTAssertNil(work)
    }

    func testInboxPageAndCursorRollBackTogetherOnWriteFailure() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("kernel.sqlite")
        let store = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 10, sourceDigest: String(repeating: "b", count: 64))
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER fail_second BEFORE INSERT ON discovery_inbox WHEN NEW.sequence=12 BEGIN SELECT RAISE(ABORT,'failure'); END;", nil, nil, nil), SQLITE_OK)
        let a = NASInventoryEntry(name: "a", kind: "file", device: 1, inode: 2, size: 4, mtime_ns: 3, ctime_ns: 4, links: 1)
        let b = NASInventoryEntry(name: "b", kind: "file", device: 1, inode: 3, size: 4, mtime_ns: 3, ctime_ns: 4, links: 1)
        let page = NASDirectoryDiscoveryPage(after: 10, next: 12, events: [
            .init(sequence: 11, directory: "", name: "a", kind: "appeared", before: nil, after: a),
            .init(sequence: 12, directory: "", name: "b", kind: "appeared", before: nil, after: b)])
        do { try await store.receiveDiscoveryChanges(page, clientID: "mac", limit: 2); XCTFail("injected failure") } catch {}
        let cursor = try await store.discoveryCursor(clientID: "mac")
        let pending = try await store.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertEqual(cursor, 10); XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER fail_second;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        try await store.receiveDiscoveryChanges(page, clientID: "mac", limit: 2)
        let retained = try await store.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertEqual(retained, page.events)
    }

    func testReceiverPersistsOnlyValidatedPagesAndDoesNotAdvanceOnNetworkFailure() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("kernel.sqlite")
        let store = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain", create: true)
        try await store.initializeDiscoveryCursor(clientID: "mac", sequence: 10, sourceDigest: String(repeating: "c", count: 64))
        let entry = NASInventoryEntry(name: "a", kind: "file", device: 1, inode: 2, size: 4, mtime_ns: 3, ctime_ns: 4, links: 1)
        let event = NASDirectoryDiscoveryEvent(sequence: 11, directory: "", name: "a", kind: "appeared", before: nil, after: entry)
        let page = NASDirectoryDiscoveryPage(after: 10, next: 11, events: [event])
        for endpoint in [DiscoveryEndpoint(page: page, fail: true), DiscoveryEndpoint(page: .init(after: 9, next: 11, events: [event]), fail: false)] {
            do { _ = try await NASDirectoryDiscoveryReceiver.receiveNext(scope: "scope", client: "mac", ledger: store, transport: endpoint); XCTFail("bad response") } catch {}
        }
        let unchanged = try await store.discoveryCursor(clientID: "mac")
        XCTAssertEqual(unchanged, 10)
        let count = try await NASDirectoryDiscoveryReceiver.receiveNext(scope: "scope", client: "mac", ledger: store, transport: DiscoveryEndpoint(page: page, fail: false))
        XCTAssertEqual(count, 1)
        let reopened = try SyncKernelStore(url: url, scopeID: "scope", domainID: "domain")
        let pending = try await reopened.pendingDiscoveryChanges(clientID: "mac")
        XCTAssertEqual(pending, [event])
    }
}
