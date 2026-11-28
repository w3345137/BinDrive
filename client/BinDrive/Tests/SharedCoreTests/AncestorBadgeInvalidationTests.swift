@preconcurrency import FileProvider
import Foundation
import XCTest
@testable import BinDriveCore

final class AncestorBadgeInvalidationTests: XCTestCase, @unchecked Sendable {
    private func record(_ id: String, parent: String?, path: String, folder: Bool = true, root: Bool = false) -> RemoteDriveItem {
        RemoteDriveItem(id: id, parentID: parent, name: id, relativePath: path, isFolder: folder,
            isRoot: root, isDeleted: false, size: folder ? 0 : 12, modifiedAt: nil,
            eTag: "e1", cTag: "c1", quickXorHash: nil)
    }

    private func fixture() async throws -> (URL, MetadataStore, RemoteDriveItem) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try MetadataStore(databaseURL: directory.appendingPathComponent("test.sqlite"))
        let file = record("file", parent: "inner", path: "outer/inner/file", folder: false)
        try await store.beginRefresh(copyCurrentSnapshot: false)
        try await store.ingestIntoStaging([
            record("root", parent: nil, path: "", root: true),
            record("outer", parent: "root", path: "outer"),
            record("inner", parent: "outer", path: "outer/inner"),
            record("destination", parent: "root", path: "destination"),
            record("destinationInner", parent: "destination", path: "destination/destinationInner"), file
        ])
        _ = try await store.commitRefresh(deltaLink: URL(string: "bindrive-nas://test")!, rootID: "root")
        return (directory, store, file)
    }

    private func anchor(_ enumerator: GuardedEnumerator) async throws -> NSFileProviderSyncAnchor {
        let value = await withCheckedContinuation { continuation in
            enumerator.currentSyncAnchor { continuation.resume(returning: $0) }
        }
        return try XCTUnwrap(value)
    }

    private func changedItems(_ enumerator: GuardedEnumerator, from anchor: NSFileProviderSyncAnchor) async throws -> [NSFileProviderItem] {
        let done = expectation(description: "ancestor metadata changes")
        let observer = AncestorChangeProbe(done)
        enumerator.enumerateChanges(for: observer, from: anchor)
        await fulfillment(of: [done], timeout: 10)
        XCTAssertNil(observer.error)
        XCTAssertFalse(observer.moreComing)
        return observer.items
    }

    func testDeletingLastFailedDescendantRepublishesEverySurvivingAncestorIdle() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let operation = try await store.startTransfer(direction: .upload, relativePath: file.relativePath, totalBytes: 12)
        try await store.failTransfer(id: operation, error: "synthetic failure")
        let before = try await store.transfersForFileProviderBadges()
        XCTAssertNotEqual(FileProviderActivityIndex(transfers: before).resolve(relativePath: "outer", isFolder: true), .idle)
        let enumerator = GuardedEnumerator(containerIdentifier: .workingSet, store: store)
        defer { enumerator.invalidate() }
        let previous = try await anchor(enumerator)
        try await store.applyRemoteDeletion(of: file)
        let items = try await changedItems(enumerator, from: previous)
        for identifier in ["inner", "outer"] {
            let item = try XCTUnwrap(items.first { $0.itemIdentifier.rawValue == identifier })
            XCTAssertNil(item.uploadingError ?? nil, "Deleted final failure must clear cached ancestor warning")
            XCTAssertEqual((item.userInfo ?? nil)?["bindriveSyncing"] as? Bool, false)
        }
        let current = try await store.transfersForFileProviderBadges()
        XCTAssertTrue(current.isEmpty)
    }

    func testMovingFailedDescendantRepublishesOldAndNewAncestorChains() async throws {
        let (directory, store, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let operation = try await store.startTransfer(direction: .upload, relativePath: file.relativePath, totalBytes: 12)
        try await store.failTransfer(id: operation, error: "synthetic failure")
        let enumerator = GuardedEnumerator(containerIdentifier: .workingSet, store: store)
        defer { enumerator.invalidate() }
        let previous = try await anchor(enumerator)
        let moved = record(file.id, parent: "destinationInner", path: "destination/destinationInner/file", folder: false)
        try await store.applyRemoteMutation(moved, replacing: file)
        let items = try await changedItems(enumerator, from: previous)
        for identifier in ["inner", "outer"] {
            let item = try XCTUnwrap(items.first { $0.itemIdentifier.rawValue == identifier })
            XCTAssertNil(item.uploadingError ?? nil, "A failure moved elsewhere no longer belongs to the old branch")
            let decorated = item as? NSFileProviderItemDecorating
            XCTAssertFalse(decorated?.decorations?.contains(FileProviderItem.warningDecoration) == true,
                           "Old ancestor must clear warning badge after descendant moves away")
        }
        for identifier in ["destinationInner", "destination"] {
            let item = try XCTUnwrap(items.first { $0.itemIdentifier.rawValue == identifier })
            // Folders report descendant failures via decorations rather than folder-inode uploadingError.
            XCTAssertNil(item.uploadingError ?? nil)
            let decorated = item as? NSFileProviderItemDecorating
            XCTAssertEqual(decorated?.decorations, [FileProviderItem.warningDecoration])
        }
    }

    func testAncestorJournalDeduplicatesCyclesAndStopsAtMissingOrRoot() async throws {
        let (directory, store, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cycleA = record("cycleA", parent: "cycleB", path: "cycleA")
        let cycleB = record("cycleB", parent: "cycleA", path: "cycleB")
        let missing = record("missingChild", parent: "absent", path: "missingChild")
        try await store.applyRemoteCreation(cycleA)
        try await store.applyRemoteCreation(cycleB)
        try await store.applyRemoteCreation(missing)
        let before = try await store.changeRevision()
        _ = try await store.recordRemoteChangeIDs(["cycleA", "cycleB", "missingChild", "root", "cycleA"])
        let after = try await store.changeRevision()
        let delta = try await store.remoteChanges(after: before, through: after, offset: 0, limit: 100)
        XCTAssertEqual(Set(delta.updated.map(\.id)), ["cycleA", "cycleB", "missingChild", "root"])
        XCTAssertEqual(delta.updated.count, 4)
    }
}

private final class AncestorChangeProbe: NSObject, NSFileProviderChangeObserver, @unchecked Sendable {
    let done: XCTestExpectation
    var items: [NSFileProviderItem] = []
    var error: Error?
    var moreComing = false
    init(_ done: XCTestExpectation) { self.done = done }
    func didUpdate(_ updatedItems: [NSFileProviderItem]) { items += updatedItems }
    func didDeleteItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) { }
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        self.moreComing = moreComing
        done.fulfill()
    }
    func finishEnumeratingWithError(_ error: Error) { self.error = error; done.fulfill() }
}
