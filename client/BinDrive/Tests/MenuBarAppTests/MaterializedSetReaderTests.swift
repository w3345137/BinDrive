import XCTest
import FileProvider
import UniformTypeIdentifiers
@testable import BinDrive

private final class MaterializedTestItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier = NSFileProviderItemIdentifier.rootContainer
    let filename: String
    let contentType: UTType
    init(_ id: String, folder: Bool = false) {
        itemIdentifier = .init(id); filename = id; contentType = folder ? .folder : .data
    }
}
private final class MaterializedTestEnumerator: NSObject, NSFileProviderEnumerator {
    var fullCalls = 0
    var changeCalls = 0
    var expire = false
    var anchorAvailable = true
    var fullItems: [NSFileProviderItem] = [MaterializedTestItem("old"), MaterializedTestItem("folder", folder: true)]
    func invalidate() {}
    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) { completionHandler(anchorAvailable ? .init(Data([1])) : nil) }
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        fullCalls += 1
        observer.didEnumerate(fullItems)
        observer.finishEnumerating(upTo: nil)
    }
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        changeCalls += 1
        if expire { observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired)); return }
        observer.didDeleteItems(withIdentifiers: [.init("old")])
        observer.didUpdate([MaterializedTestItem("new"), MaterializedTestItem("folder")])
        observer.finishEnumeratingChanges(upTo: .init(Data([2])), moreComing: false)
    }
}
final class MaterializedSetReaderTests: XCTestCase {
    @MainActor func testUsesDeltaAfterFirstSnapshotAndAppliesDeletionAndTypeChange() async throws {
        let source = MaterializedTestEnumerator()
        let tracker = MaterializedSetTracker { source }
        let first = try await tracker.read()
        XCTAssertEqual(first.fileIdentifiers, ["old"])
        let second = try await tracker.read()
        XCTAssertEqual(second.fileIdentifiers, ["folder", "new"])
        XCTAssertTrue(second.directoryIdentifiers.isEmpty)
        XCTAssertEqual(source.fullCalls, 1)
        XCTAssertEqual(source.changeCalls, 1)
    }
    @MainActor func testMissingAnchorDoesNotRetainDeletedItemsOnNextFullRead() async throws {
        let source = MaterializedTestEnumerator()
        source.anchorAvailable = false
        let tracker = MaterializedSetTracker { source }
        _ = try await tracker.read()
        source.fullItems = [MaterializedTestItem("only-new")]
        let next = try await tracker.read()
        XCTAssertEqual(next.fileIdentifiers, ["only-new"])
        XCTAssertTrue(next.directoryIdentifiers.isEmpty)
        XCTAssertEqual(source.fullCalls, 2)
    }
    @MainActor func testExpiredAnchorRebuildsCompleteSnapshot() async throws {
        let source = MaterializedTestEnumerator()
        let tracker = MaterializedSetTracker { source }
        let first = try await tracker.read()
        source.expire = true
        let recovered = try await tracker.read()
        XCTAssertEqual(recovered, first)
        XCTAssertEqual(source.fullCalls, 2)
        XCTAssertTrue(tracker.didResetExpiredAnchor)
    }
    @MainActor func testPersistedInitialAnchorStartsDirectlyInDeltaMode() async throws {
        let source = MaterializedTestEnumerator()
        let tracker = MaterializedSetTracker(
            factory: { source },
            initialAnchor: NSFileProviderSyncAnchor(Data([1])),
            initialSnapshot: MaterializedSetSnapshot(fileIdentifiers: ["old"], directoryIdentifiers: ["folder"])
        )
        let delta = try await tracker.read()
        XCTAssertEqual(delta.fileIdentifiers, ["folder", "new"])
        XCTAssertTrue(delta.directoryIdentifiers.isEmpty)
        XCTAssertEqual(source.fullCalls, 0)
        XCTAssertEqual(source.changeCalls, 1)
        XCTAssertEqual(tracker.currentAnchorData, Data([2]))
        XCTAssertFalse(tracker.didResetExpiredAnchor)
    }
    func testAvailabilityWakeSignalWakesBeforeIdleTimeout() async throws {
        let wake = AvailabilityWakeSignal()
        let start = ContinuousClock.now
        let sleeper = Task {
            try await wake.sleep(for: .seconds(30))
        }
        try await Task.sleep(for: .milliseconds(25))
        wake.signal()
        try await sleeper.value
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    }
}

private final class PendingTestItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier = NSFileProviderItemIdentifier.rootContainer
    let filename: String
    let contentType = UTType.data
    let isUploaded: Bool
    let isUploading: Bool
    let uploadingError: Error?
    init(_ id: String, uploaded: Bool = false, uploading: Bool = true, error: Error? = nil) {
        itemIdentifier = .init(id); filename = id
        isUploaded = uploaded; isUploading = uploading; uploadingError = error
    }
}
private final class PendingTestEnumerator: NSObject, NSFileProviderPendingSetEnumerator {
    let domainVersion: NSFileProviderDomainVersion? = nil
    let refreshInterval: TimeInterval = 15
    var isMaximumSizeReached = false
    var anchorAvailable = true
    var empty = false
    var fullCalls = 0
    var changeCalls = 0
    var changeError: Error?
    func invalidate() {}
    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(anchorAvailable ? .init(Data([1])) : nil)
    }
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        fullCalls += 1
        if empty { observer.finishEnumerating(upTo: nil); return }
        observer.didEnumerate([PendingTestItem("old", error: NSFileProviderError(.versionNoLongerAvailable)),
                               PendingTestItem("keep", error: NSFileProviderError(.cannotSynchronize))])
        observer.finishEnumerating(upTo: nil)
    }
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        changeCalls += 1
        if let changeError { observer.finishEnumeratingWithError(changeError); return }
        observer.didDeleteItems(withIdentifiers: [.init("old")])
        observer.didUpdate([PendingTestItem("keep", uploaded: true, uploading: false)])
        observer.finishEnumeratingChanges(upTo: .init(Data([2])), moreComing: false)
    }
}
final class PendingSetTrackerTests: XCTestCase {
    @MainActor func testSmallNonemptyPendingSetDoesNotReplayExpiredAnchor() async throws {
        let source = PendingTestEnumerator()
        let tracker = PendingSetTracker { source }
        _ = try await tracker.read()
        source.changeError = NSFileProviderError(.syncAnchorExpired)
        _ = try await tracker.read()
        XCTAssertEqual(source.changeCalls, 0)
        XCTAssertEqual(source.fullCalls, 2)
    }

    @MainActor func testEmptyPendingSetDiscardsAnchorAndDiscoversNewWork() async throws {
        let source = PendingTestEnumerator()
        let tracker = PendingSetTracker(minimumDeltaCount: 1) { source }
        source.empty = true
        _ = try await tracker.read()
        source.empty = false
        let next = try await tracker.read()
        XCTAssertEqual(Set(next.snapshot.identifiers), ["old", "keep"])
        XCTAssertEqual(source.fullCalls, 2)
        XCTAssertEqual(source.changeCalls, 0)
    }

    @MainActor func testDeltaRemovesFinishedItemsAndReplacesOldErrorsAndConfirmationState() async throws {
        let source = PendingTestEnumerator(); let tracker = PendingSetTracker(minimumDeltaCount: 1) { source }
        let first = try await tracker.read()
        XCTAssertTrue(first.uploadStatusDetails["keep"]?.contains("keep · NSFileProviderErrorDomain (-2005)") == true)
        XCTAssertEqual(first.legacyVersionErrorIdentifiers, ["old"])
        XCTAssertEqual(first.uploadConfirmationPendingIdentifiers, ["old", "keep"])
        let next = try await tracker.read()
        XCTAssertEqual(Set(next.snapshot.identifiers), ["keep"])
        XCTAssertTrue(next.uploadConfirmationPendingIdentifiers.isEmpty)
        XCTAssertTrue(next.uploadStatusDetails.isEmpty)
        XCTAssertTrue(next.legacyVersionErrorIdentifiers.isEmpty)
        XCTAssertEqual(source.fullCalls, 1); XCTAssertEqual(source.changeCalls, 1)
    }
    @MainActor func testAnchorlessSnapshotsRebuildRatherThanAccumulate() async throws {
        let source = PendingTestEnumerator(); source.anchorAvailable = false
        let tracker = PendingSetTracker(minimumDeltaCount: 1) { source }
        _ = try await tracker.read(); _ = try await tracker.read()
        XCTAssertEqual(source.fullCalls, 2); XCTAssertEqual(source.changeCalls, 0)
    }
    @MainActor func testCappedDeltasStayIncompleteAndUncappingRequiresFreshFullProof() async throws {
        let source = PendingTestEnumerator(); source.isMaximumSizeReached = true
        let tracker = PendingSetTracker(minimumDeltaCount: 1) { source }
        _ = try await tracker.read()
        let capped = try await tracker.read()
        XCTAssertTrue(capped.isMaximumSizeReached)
        // A capped pending view is incomplete, so it refreshes via full scans rather than diffing a partial snapshot.
        XCTAssertEqual(source.fullCalls, 2); XCTAssertEqual(source.changeCalls, 0)
        source.isMaximumSizeReached = false
        let complete = try await tracker.read()
        XCTAssertFalse(complete.isMaximumSizeReached)
        // Full proof includes an item omitted from the previous delta. It must
        // not be released based on its absence from that incomplete view.
        XCTAssertEqual(Set(complete.snapshot.identifiers), ["old", "keep"])
        XCTAssertEqual(source.fullCalls, 3); XCTAssertEqual(source.changeCalls, 0)
        // Once uncapped, incremental delta tracking resumes normally.
        let incremental = try await tracker.read()
        XCTAssertEqual(Set(incremental.snapshot.identifiers), ["keep"])
        XCTAssertEqual(source.fullCalls, 3); XCTAssertEqual(source.changeCalls, 1)
    }
    @MainActor func testExpiredAnchorFallsBackOnceButTransientFailureDoesNotLaunchFullScan() async throws {
        let source = PendingTestEnumerator(); let tracker = PendingSetTracker(minimumDeltaCount: 1) { source }
        _ = try await tracker.read()
        source.changeError = URLError(.timedOut)
        do { _ = try await tracker.read(); XCTFail("Transient failure must be reported") } catch {}
        XCTAssertEqual(source.fullCalls, 1)
        source.changeError = NSFileProviderError(.syncAnchorExpired)
        let next = try await tracker.read()
        XCTAssertEqual(Set(next.snapshot.identifiers), ["old", "keep"])
        XCTAssertEqual(source.fullCalls, 2)
    }
}
