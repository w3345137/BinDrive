@preconcurrency import FileProvider
import Foundation
import XCTest
@testable import BinDriveCore

final class DirectoryPaginationTests: XCTestCase, @unchecked Sendable {
    private struct Fixture {
        let location: URL
        let writer: MetadataStore
        let reader: MetadataStore
        let items: [RemoteDriveItem]
    }

    private func record(_ id: String, name: String? = nil, parent: String? = "folder",
                        folder: Bool = false, root: Bool = false, version: String = "v1") -> RemoteDriveItem {
        RemoteDriveItem(id: id, parentID: root ? nil : parent, name: name ?? id,
            relativePath: root ? "" : (parent == "root" ? name ?? id : (parent ?? "") + "/" + (name ?? id)),
            isFolder: folder, isRoot: root, isDeleted: false, size: folder ? 0 : 10,
            modifiedAt: nil, eTag: version, cTag: version, quickXorHash: nil)
    }

    private func fixture(count: Int = 602) async throws -> Fixture {
        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        let writer = try MetadataStore(databaseURL: location.appendingPathComponent("pagination.sqlite"))
        let items = (0..<count).map { record(String(format: "row%05d", $0)) }
        try await writer.beginRefresh(copyCurrentSnapshot: false)
        try await writer.ingestIntoStaging([
            record("root", folder: true, root: true),
            record("folder", parent: "root", folder: true),
            record("other", parent: "root", folder: true)
        ] + items)
        _ = try await writer.commitRefresh(deltaLink: URL(string: "bindrive-nas://directory-test")!, rootID: "root")
        return Fixture(location: location, writer: writer,
            reader: try MetadataStore(databaseURL: location.appendingPathComponent("pagination.sqlite"), readOnly: true),
            items: items)
    }

    private func page(_ enumerator: GuardedEnumerator,
                      startingAt token: NSFileProviderPage = NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data),
                      suggested: Int = 0) async -> DirectoryPageProbe {
        let done = expectation(description: "directory page")
        let observer = DirectoryPageProbe(done: done)
        observer.suggestedPageSize = suggested
        enumerator.enumerateItems(for: observer, startingAt: token)
        await fulfillment(of: [done], timeout: 10)
        return observer
    }

    private func changes(_ enumerator: GuardedEnumerator, from anchor: NSFileProviderSyncAnchor,
                         suggested: Int = 0) async -> DirectoryChangeProbe {
        let done = expectation(description: "directory change page")
        let observer = DirectoryChangeProbe(done: done)
        observer.suggestedBatchSize = suggested
        enumerator.enumerateChanges(for: observer, from: anchor)
        await fulfillment(of: [done], timeout: 10)
        return observer
    }

    func testSystemPageHintsPreserveEntireWorkingSetAndDirectoryAcrossChangingSizes() async throws {
        let fixture = try await fixture(count: 103)
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        for container in [NSFileProviderItemIdentifier.workingSet, .init("folder")] {
            let enumerator = GuardedEnumerator(containerIdentifier: container, store: fixture.writer, readStore: fixture.reader)
            defer { enumerator.invalidate() }
            var token = NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data)
            var ids: [String] = []
            var pages = 0
            while true {
                let hint = pages == 0 ? 1 : (pages % 2 == 0 ? 19 : 7)
                let result = await page(enumerator, startingAt: token, suggested: hint)
                XCTAssertNil(result.error)
                XCTAssertLessThanOrEqual(result.items.count, hint)
                ids += result.items.map { $0.itemIdentifier.rawValue }
                pages += 1
                guard let next = result.next else { break }
                XCTAssertLessThan(pages, 30)
                token = next
            }
            let expected = Set(fixture.items.map(\.id)).union(container == .workingSet ? ["folder", "other"] : [])
            XCTAssertEqual(Set(ids), expected, "Smaller pages must not omit any remote item")
            XCTAssertEqual(ids.count, expected.count, "Changing page hints must not repeat items")
        }
    }

    func testSystemChangeBatchHintsPreserveAllRemoteChanges() async throws {
        let fixture = try await fixture(count: 1)
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let enumerator = GuardedEnumerator(containerIdentifier: .workingSet, store: fixture.writer, readStore: fixture.reader)
        defer { enumerator.invalidate() }
        let captured = expectation(description: "anchor")
        let box = DirectoryChangeProbe(done: captured)
        enumerator.currentSyncAnchor { box.anchor = $0; captured.fulfill() }
        await fulfillment(of: [captured], timeout: 5)
        var anchor = try XCTUnwrap(box.anchor)
        let created = (0..<103).map { record("created-\($0)") }
        for item in created { _ = try await fixture.writer.applyNASCreation(item) }
        var ids: [String] = []
        var pages = 0
        while true {
            let hint = pages % 2 == 0 ? 7 : 19
            let result = await changes(enumerator, from: anchor, suggested: hint)
            XCTAssertNil(result.error)
            XCTAssertLessThanOrEqual(result.items.count, hint)
            ids += result.items.map { $0.itemIdentifier.rawValue }
            pages += 1
            anchor = try XCTUnwrap(result.anchor)
            guard result.moreComing else { break }
            XCTAssertLessThan(pages, 30)
        }
        XCTAssertTrue(Set(created.map(\.id)).isSubset(of: Set(ids)))
        XCTAssertEqual(ids.count, Set(ids).count)
    }

    func testLargeDirectoryRemainsCompleteAcrossPresentationChurn() async throws {
        let fixture = try await fixture(count: 5_001)
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        defer { enumerator.invalidate() }
        var token = NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data)
        var identifiers: [String] = []
        var pages = 0
        while true {
            let result = await page(enumerator, startingAt: token)
            XCTAssertNil(result.error)
            identifiers += result.items.map { $0.itemIdentifier.rawValue }
            pages += 1
            guard let next = result.next else { break }
            XCTAssertLessThan(pages, 12)
            _ = try await fixture.writer.recordVerifiedLocalFiles([fixture.items[pages].id])
            token = next
        }
        XCTAssertEqual(pages, 11)
        XCTAssertEqual(identifiers.count, 5_001)
        XCTAssertEqual(Set(identifiers), Set(fixture.items.map(\.id)))
    }

    func testPrecedingInsertAndCrossContainerMoveExpireContinuations() async throws {
        for inserting in [true, false] {
            let fixture = try await fixture()
            defer { try? FileManager.default.removeItem(at: fixture.location) }
            let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
            defer { enumerator.invalidate() }
            let first = await page(enumerator)
            if inserting {
                try await fixture.writer.applyRemoteCreation(record("inserted", name: "000-before"))
            } else {
                let original = fixture.items[0]
                try await fixture.writer.applyRemoteMutation(record(original.id, parent: "other"), replacing: original)
            }
            let expired = await page(enumerator, startingAt: try XCTUnwrap(first.next))
            XCTAssertEqual((expired.error as NSError?)?.code, NSFileProviderError.pageExpired.rawValue)
            let restarted = await page(enumerator)
            let tail = await page(enumerator, startingAt: try XCTUnwrap(restarted.next))
            XCTAssertNil(restarted.error)
            XCTAssertNil(tail.error)
            let identifiers = (restarted.items + tail.items).map { $0.itemIdentifier.rawValue }
            XCTAssertEqual(identifiers.count, inserting ? 603 : 601)
            XCTAssertEqual(Set(identifiers).count, identifiers.count)
        }
    }

    func testDirectoryCursorRejectsForeignMalformedAndLegacyPages() throws {
        let container = NSFileProviderItemIdentifier("folder")
        XCTAssertNil(try DirectoryEnumerationPage.decode(NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data), container: container))
        XCTAssertNil(try DirectoryEnumerationPage.decode(NSFileProviderPage(NSFileProviderPage.initialPageSortedByDate as Data), container: container))
        let cursor = DirectoryEnumerationPage.Cursor(container: "folder", revision: 4, lastName: "a", lastID: "id-a")
        let valid = try DirectoryEnumerationPage.encode(cursor)
        XCTAssertEqual(try DirectoryEnumerationPage.decode(valid, container: container), cursor)
        let invalid = ["500", "-1", "garbage", "{}",
            #"{"version":2,"container":"folder","revision":4,"lastName":"a","lastID":"id-a"}"#,
            #"{"version":1,"container":"other","revision":4,"lastName":"a","lastID":"id-a"}"#,
            #"{"version":1,"container":"folder","revision":-1,"lastName":"a","lastID":"id-a"}"#,
            #"{"version":1,"container":"folder","revision":4,"lastName":"","lastID":"id-a"}"#,
            #"{"version":1,"container":"folder","revision":4,"lastName":"a","lastID":""}"#,
            String(repeating: "a", count: 17 * 1024)]
        for value in invalid {
            XCTAssertThrowsError(try DirectoryEnumerationPage.decode(NSFileProviderPage(Data(value.utf8)), container: container)) {
                XCTAssertEqual(($0 as NSError).domain, NSFileProviderErrorDomain)
                XCTAssertEqual(($0 as NSError).code, NSFileProviderError.pageExpired.rawValue)
            }
        }
    }

    func testPrecedingDeletionExpiresPageAndFreshPassLosesNoItems() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        defer { enumerator.invalidate() }
        let first = await page(enumerator)
        XCTAssertNil(first.error)
        XCTAssertEqual(first.items.count, 500)
        let token = try XCTUnwrap(first.next)
        try await fixture.writer.applyRemoteDeletion(of: fixture.items[0])
        let expired = await page(enumerator, startingAt: token)
        XCTAssertEqual((expired.error as NSError?)?.code, NSFileProviderError.pageExpired.rawValue)
        XCTAssertTrue(expired.items.isEmpty, "Do not silently continue at the shifted offset")
        let restarted = await page(enumerator)
        let tail = await page(enumerator, startingAt: try XCTUnwrap(restarted.next))
        XCTAssertNil(restarted.error)
        XCTAssertNil(tail.error)
        XCTAssertNil(tail.next)
        let ids = (restarted.items + tail.items).map { $0.itemIdentifier.rawValue }
        XCTAssertEqual(ids.count, 601)
        XCTAssertEqual(Set(ids), Set(fixture.items.dropFirst().map(\.id)))
    }

    func testCursorCannotBeReplayedInAnotherContainer() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let source = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        let other = GuardedEnumerator(containerIdentifier: .init("other"), store: fixture.writer, readStore: fixture.reader)
        defer { source.invalidate(); other.invalidate() }
        let first = await page(source)
        let foreign = await page(other, startingAt: try XCTUnwrap(first.next))
        XCTAssertEqual((foreign.error as NSError?)?.code, NSFileProviderError.pageExpired.rawValue)
        XCTAssertTrue(foreign.items.isEmpty)
    }

    func testWellFormedCursorWithForgedNameOrIDIsRejected() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        defer { enumerator.invalidate() }
        let first = await page(enumerator)
        let decoded = try XCTUnwrap(DirectoryEnumerationPage.decode(try XCTUnwrap(first.next), container: .init("folder")))
        for forged in [
            DirectoryEnumerationPage.Cursor(container: "folder", revision: decoded.revision,
                lastName: "forged-name", lastID: decoded.lastID),
            DirectoryEnumerationPage.Cursor(container: "folder", revision: decoded.revision,
                lastName: decoded.lastName, lastID: "not-an-item"),
            DirectoryEnumerationPage.Cursor(container: "folder", revision: decoded.revision,
                lastName: "other", lastID: "other")
        ] {
            let rejected = await page(enumerator, startingAt: try DirectoryEnumerationPage.encode(forged))
            XCTAssertEqual((rejected.error as NSError?)?.code, NSFileProviderError.pageExpired.rawValue)
            XCTAssertTrue(rejected.items.isEmpty)
        }
    }

    func testPresentationAndUnrelatedDirectoryChangesKeepListingCursor() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        defer { enumerator.invalidate() }
        let first = await page(enumerator)
        _ = try await fixture.writer.recordVerifiedLocalFiles([fixture.items[0].id])
        try await fixture.writer.setUserAvailabilityPolicy(itemIDs: [fixture.items[1].id], policy: .keepDownloaded)
        _ = try await fixture.writer.startTransfer(direction: .download, relativePath: fixture.items[2].relativePath, totalBytes: 10)
        try await fixture.writer.applyRemoteMutation(record(fixture.items[3].id, version: "v2"), replacing: fixture.items[3])
        let other = record("unrelated", parent: "other")
        try await fixture.writer.applyRemoteCreation(other)
        let second = await page(enumerator, startingAt: try XCTUnwrap(first.next))
        XCTAssertNil(second.error, "Presentation facts and another directory must not restart this listing")
        XCTAssertEqual(second.items.count, 102)
        let ids = (first.items + second.items).map { $0.itemIdentifier.rawValue }
        XCTAssertEqual(ids.count, 602)
        XCTAssertEqual(Set(ids), Set(fixture.items.map(\.id)))
    }

    func testRenameThatMovesTheSortKeyExpiresExistingPage() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        defer { enumerator.invalidate() }
        let first = await page(enumerator)
        try await fixture.writer.applyRemoteMutation(
            record(fixture.items[0].id, name: "zz-renamed"), replacing: fixture.items[0])
        let expired = await page(enumerator, startingAt: try XCTUnwrap(first.next))
        XCTAssertEqual((expired.error as NSError?)?.code, NSFileProviderError.pageExpired.rawValue)
        XCTAssertTrue(expired.items.isEmpty)
    }

    func testStoreKeysetUsesTheSameCaseInsensitiveOrderingAndIDTieBreak() async throws {
        let fixture = try await fixture(count: 0)
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        for item in [record("tie-z", name: "A"), record("tie-a", name: "a"),
                     record("before", name: "0"), record("after", name: "z"), record("unicode", name: "中")] {
            try await fixture.writer.applyRemoteCreation(item)
        }
        let expected = try await fixture.reader.children(parentID: "folder", offset: 0, limit: 100)
        var result: [RemoteDriveItem] = []
        var name: String?
        var id: String?
        var revision: Int?
        while true {
            let next = try await fixture.reader.directoryPage(parentID: "folder", afterName: name,
                afterID: id, revision: revision, limit: 2)
            result += next.items
            revision = next.revision
            guard next.items.count == 2, let last = next.items.last else { break }
            name = last.name
            id = last.id
        }
        XCTAssertEqual(result.map(\.id), expected.map(\.id))
        XCTAssertEqual(result.filter { $0.name.lowercased() == "a" }.map(\.id), ["tie-a", "tie-z"])
    }

    func testChangePaginationDoesNotRestartForPresentationAndDeliversEarlierPageActivity() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        defer { enumerator.invalidate() }
        let initial: NSFileProviderSyncAnchor = try await withCheckedThrowingContinuation { continuation in
            enumerator.currentSyncAnchor {
                if let anchor = $0 { continuation.resume(returning: anchor) }
                else { continuation.resume(throwing: NSError(domain: "test", code: 1)) }
            }
        }
        _ = try await fixture.writer.recordRemoteChangeIDs(fixture.items.map(\.id))
        let first = await changes(enumerator, from: initial)
        XCTAssertNil(first.error)
        XCTAssertEqual(first.items.count, 500)
        XCTAssertTrue(first.moreComing)
        _ = try await fixture.writer.recordVerifiedLocalFiles([fixture.items[0].id])
        _ = try await fixture.writer.startTransfer(direction: .download, relativePath: fixture.items[0].relativePath, totalBytes: 10)
        try await fixture.writer.applyRemoteCreation(record("unrelated", parent: "other"))
        let second = await changes(enumerator, from: try XCTUnwrap(first.anchor))
        XCTAssertNil(second.error)
        XCTAssertFalse(second.moreComing)
        let seen = Set((first.items + second.items).map { $0.itemIdentifier.rawValue })
        XCTAssertEqual(seen, Set(fixture.items.map(\.id)))
        XCTAssertTrue(second.items.contains { $0.itemIdentifier.rawValue == fixture.items[0].id && $0.isDownloading == true },
            "The transfer watermark must not swallow an item delivered on an earlier page")
        let value = try XCTUnwrap(second.anchor)
        let anchorObject = try XCTUnwrap(JSONSerialization.jsonObject(with: value.rawValue) as? [String: Any])
        let now = try await fixture.reader.changeRevision()
        XCTAssertLessThan(try XCTUnwrap(anchorObject["revision"] as? Int), now,
            "Presentation changes arriving mid-pass remain pending after the fixed target revision")
    }

    func testChangePaginationExpiresWhenMembershipChanges() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        defer { enumerator.invalidate() }
        let initial = await withCheckedContinuation { continuation in
            enumerator.currentSyncAnchor { continuation.resume(returning: $0!) }
        }
        _ = try await fixture.writer.recordRemoteChangeIDs(fixture.items.map(\.id))
        let first = await changes(enumerator, from: initial)
        try await fixture.writer.applyRemoteDeletion(of: fixture.items[0])
        let expired = await changes(enumerator, from: try XCTUnwrap(first.anchor))
        XCTAssertEqual((expired.error as NSError?)?.code, NSFileProviderError.syncAnchorExpired.rawValue)
        XCTAssertTrue(expired.items.isEmpty)
    }

    func testMetadataOnlyChangePassDoesNotReplayUnchangedTransferHistory() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let transfer = try await fixture.writer.startTransfer(direction: .download,
            relativePath: fixture.items[0].relativePath, totalBytes: 10)
        try await fixture.writer.completeTransfer(id: transfer, transferredBytes: 10)
        let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        defer { enumerator.invalidate() }
        let initial = await withCheckedContinuation { continuation in
            enumerator.currentSyncAnchor { continuation.resume(returning: $0!) }
        }
        _ = try await fixture.writer.recordRemoteChangeIDs(fixture.items.map(\.id))
        let first = await changes(enumerator, from: initial)
        let second = await changes(enumerator, from: try XCTUnwrap(first.anchor))
        XCTAssertNil(first.error)
        XCTAssertNil(second.error)
        XCTAssertEqual(first.items.count, 500)
        XCTAssertEqual(second.items.count, 102,
            "A new namespace revision alone must not replay an old completed transfer from page one")
    }

    func testChangePaginationRejectsLegacyOffsetContinuation() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        defer { enumerator.invalidate() }
        let initial = await withCheckedContinuation { continuation in
            enumerator.currentSyncAnchor { continuation.resume(returning: $0!) }
        }
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: initial.rawValue) as? [String: Any])
        object["offset"] = 500
        let legacy = NSFileProviderSyncAnchor(try JSONSerialization.data(withJSONObject: object))
        let expired = await changes(enumerator, from: legacy)
        XCTAssertEqual((expired.error as NSError?)?.code, NSFileProviderError.syncAnchorExpired.rawValue)
    }

    func testInvalidatedEnumeratorDoesNotDeliverQueuedReadOrError() async throws {
        let fixture = try await fixture(count: 2)
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let entered = expectation(description: "reader actor blocked")
        let release = DispatchSemaphore(value: 0)
        let blocking = Task.detached {
            await fixture.reader.holdPaginationReadQueue(entered: { entered.fulfill() }, release: release)
        }
        await fulfillment(of: [entered], timeout: 5)
        let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        let forbidden = expectation(description: "no observer call after invalidation")
        forbidden.isInverted = true
        let observer = DirectoryPageProbe(done: forbidden)
        observer.onItems = { forbidden.fulfill() }
        // Let the real enumerator queue its read behind the occupied actor.
        enumerator.enumerateItems(for: observer,
            startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
        await Task.yield()
        enumerator.invalidate()
        release.signal()
        await blocking.value
        await fulfillment(of: [forbidden], timeout: 0.25)
        XCTAssertTrue(observer.items.isEmpty)
        XCTAssertNil(observer.error)
    }

    func testInvalidatedAnchorRequestStillCompletesOnceWithNil() async throws {
        let fixture = try await fixture(count: 2)
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let entered = expectation(description: "reader actor blocked")
        let release = DispatchSemaphore(value: 0)
        let blocking = Task.detached {
            await fixture.reader.holdPaginationReadQueue(entered: { entered.fulfill() }, release: release)
        }
        await fulfillment(of: [entered], timeout: 5)
        let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        let completed = expectation(description: "cancelled anchor completes")
        completed.assertForOverFulfill = true
        enumerator.currentSyncAnchor { anchor in
            XCTAssertNil(anchor)
            completed.fulfill()
        }
        await Task.yield()
        enumerator.invalidate()
        release.signal()
        await blocking.value
        await fulfillment(of: [completed], timeout: 5)
    }

    func testObserverCanSynchronouslyInvalidateWithoutDeadlockOrFinalMessage() async throws {
        let fixture = try await fixture(count: 2)
        defer { try? FileManager.default.removeItem(at: fixture.location) }
        let enumerator = GuardedEnumerator(containerIdentifier: .init("folder"), store: fixture.writer, readStore: fixture.reader)
        let delivered = expectation(description: "page delivered")
        let noFinish = expectation(description: "no finish after reentrant invalidation")
        noFinish.isInverted = true
        let observer = DirectoryPageProbe(done: noFinish)
        observer.onItems = {
            enumerator.invalidate()
            delivered.fulfill()
        }
        enumerator.enumerateItems(for: observer,
            startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
        await fulfillment(of: [delivered], timeout: 5)
        await fulfillment(of: [noFinish], timeout: 0.25)
        XCTAssertEqual(observer.items.count, 2)
    }
}

private final class DirectoryPageProbe: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    let done: XCTestExpectation
    var items: [NSFileProviderItem] = []
    var next: NSFileProviderPage?
    var error: Error?
    var onItems: (() -> Void)?
    var suggestedPageSize = 0
    init(done: XCTestExpectation) { self.done = done }
    func didEnumerate(_ updatedItems: [NSFileProviderItem]) { items += updatedItems; onItems?() }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) { next = nextPage; done.fulfill() }
    func finishEnumeratingWithError(_ error: Error) { self.error = error; done.fulfill() }
}

private extension MetadataStore {
    /// Occupies only this test fixture's actor, never the production connection.
    func holdPaginationReadQueue(entered: @Sendable () -> Void, release: DispatchSemaphore) {
        entered()
        release.wait()
    }
}

private final class DirectoryChangeProbe: NSObject, NSFileProviderChangeObserver, @unchecked Sendable {
    let done: XCTestExpectation
    var items: [NSFileProviderItem] = []
    var anchor: NSFileProviderSyncAnchor?
    var moreComing = false
    var error: Error?
    var suggestedBatchSize = 0
    init(done: XCTestExpectation) { self.done = done }
    func didUpdate(_ updatedItems: [NSFileProviderItem]) { items += updatedItems }
    func didDeleteItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) {}
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        self.anchor = anchor; self.moreComing = moreComing; done.fulfill()
    }
    func finishEnumeratingWithError(_ error: Error) { self.error = error; done.fulfill() }
}
