import XCTest
import FileProvider
import BinDriveCore
import Darwin
@testable import BinDrive

@MainActor final class EvictionCompletionVerifierTests: XCTestCase {
    func testOnlyNativeUploadStateWaitsAndDownloadsDoNotDeadlockRelease() {
        XCTAssertFalse(PendingUploadConfirmationState(isUploaded: true, isUploading: false).needsConfirmation)
        XCTAssertTrue(PendingUploadConfirmationState(isUploaded: false, isUploading: false).isKnownUploading)
        XCTAssertTrue(PendingUploadConfirmationState(isUploaded: true, isUploading: true).needsConfirmation)
        let downloading = PendingUploadConfirmationState(isUploaded: false, isUploading: false, isDownloading: true)
        XCTAssertFalse(downloading.isKnownUploading)
        XCTAssertTrue(downloading.needsConfirmation)
        let unknown = PendingUploadConfirmationState(isUploaded: nil, isUploading: nil)
        XCTAssertFalse(unknown.isKnownUploading); XCTAssertTrue(unknown.needsConfirmation)
    }

    func testReleaseFailureReasonKeepsUnderlyingErrorAndDoesNotInventHardLinkCause() {
        let upload = NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.Code.unsyncedEdits.rawValue)
        XCTAssertEqual(ReleaseFailureClassifier.classify(upload, linkCount: 2).0, .uploadConfirmation)
        let busy = NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY))
        let envelope = NSError(domain: NSFileProviderErrorDomain, code: -2008, userInfo: [NSUnderlyingErrorKey: busy])
        let result = ReleaseFailureClassifier.classify(envelope, linkCount: 1)
        XCTAssertEqual(result.0, .fileInUse); XCTAssertEqual(result.1.code, Int(EBUSY))
        let refused = NSError(domain: NSFileProviderErrorDomain, code: -2008)
        XCTAssertEqual(ReleaseFailureClassifier.classify(refused, linkCount: 1).0, .systemNotEvictable)
        XCTAssertEqual(ReleaseFailureClassifier.classify(refused, linkCount: 2).0, .hardLinksObserved)
        XCTAssertTrue(ReleaseIssueReason.hardLinksObserved.title.contains("检测到"))
        XCTAssertEqual(ReleaseFailureClassifier.classify(NSError(domain: "other", code: 7), linkCount: 2).0, .unknown)
    }

    func testHardLinkedBodiesRemainIntactAndAliasIdentityIsRejected() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        let bytes = Data("shared-body".utf8); try bytes.write(to: a)
        try FileManager.default.linkItem(at: a, to: b)
        let issue = try ReleaseTargetValidator.protection(root: root, relativePath: "a", visibleURL: b)
        XCTAssertEqual(issue?.reason, .hardLinksObserved)
        XCTAssertTrue(issue?.detail.contains("路径不一致") == true)
        XCTAssertEqual(try Data(contentsOf: a), bytes); XCTAssertEqual(try Data(contentsOf: b), bytes)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: a.path)[.referenceCount] as? Int, 2)
        // Removing a synthetic test alias changes the condition; production code never does this.
        try FileManager.default.removeItem(at: b)
        XCTAssertNil(try ReleaseTargetValidator.protection(root: root, relativePath: "a", visibleURL: a))
        XCTAssertEqual(try ReleaseTargetValidator.protection(root: root, relativePath: "a", visibleURL: b)?.reason, .pathIdentityMismatch)
        try FileManager.default.createSymbolicLink(at: b, withDestinationURL: a)
        XCTAssertEqual(try ReleaseTargetValidator.protection(root: root, relativePath: "b")?.reason, .pathIdentityMismatch)
        XCTAssertEqual(try Data(contentsOf: a), bytes)
    }

    func testPolicyPropagationRetryDoesNotWaitForOtherDirectoryChanges() async throws {
        var calls = 0; var refreshes = 0; var delays: [Duration] = []
        try await PolicyRefreshEviction.perform(refresh: { refreshes += 1 }, evict: {
            calls += 1
            if calls < 3 { throw NSError(domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.Code.nonEvictable.rawValue) }
        }, sleep: { delays.append($0) })
        XCTAssertEqual(calls, 3); XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(delays, [.milliseconds(150), .milliseconds(300)])
    }

    func testUnsyncedEditsAndPermanentRefusalRemainProtectedAndBounded() async throws {
        var calls = 0; var refreshes = 0
        do {
            try await PolicyRefreshEviction.perform(refresh: { refreshes += 1 }, evict: {
                calls += 1
                throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.Code.unsyncedEdits.rawValue)
            }, sleep: { _ in XCTFail("Unuploaded content must not be treated as a stale pin") })
            XCTFail()
        } catch { }
        XCTAssertEqual(calls, 1); XCTAssertEqual(refreshes, 0)
        calls = 0
        do {
            try await PolicyRefreshEviction.perform(refresh: { }, evict: {
                calls += 1
                throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.Code.nonEvictable.rawValue)
            }, sleep: { _ in })
            XCTFail()
        } catch { }
        XCTAssertEqual(calls, 6)
    }

    func testRootProbeTreatsOnlyPhysicalAbsenceAsReleasedAndRejectsSymlinkTraversal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let body = root.appendingPathComponent("body")
        try Data("keep".utf8).write(to: body)
        XCTAssertEqual(try EvictionCompletionVerifier.isAlreadyEvicted(root: root, relativePath: "body"), false)
        XCTAssertEqual(try EvictionCompletionVerifier.isAlreadyEvicted(root: root, relativePath: "missing/child"), true)
        XCTAssertNil(try EvictionCompletionVerifier.isAlreadyEvicted(root: root, relativePath: "../escape"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root)
        XCTAssertNil(try EvictionCompletionVerifier.isAlreadyEvicted(root: root, relativePath: "link/body"))
        XCTAssertThrowsError(try EvictionCompletionVerifier.isAlreadyEvicted(root: root.appendingPathComponent("offline"), relativePath: "body"))
        XCTAssertEqual(try Data(contentsOf: body), Data("keep".utf8))
    }

    func testAcceptedRequestWaitsForObservedEviction() async throws {
        var observations = [false, false, true]
        try await EvictionCompletionVerifier.waitUntilEvicted(timeout: 1, pollInterval: .milliseconds(1)) {
            observations.removeFirst()
        }
        XCTAssertTrue(observations.isEmpty)
    }

    func testMaterializedFileNeverCountsAsCompleted() async throws {
        do {
            try await EvictionCompletionVerifier.waitUntilEvicted(timeout: 0) { false }
            XCTFail("Request acceptance must not count as eviction")
        } catch {
            XCTAssertTrue(error is EvictionCompletionVerifier.VerificationError)
        }
    }

    func testMetadataProbeDoesNotReadOrChangeLocalContents() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("sample.txt")
        let data = Data("still present".utf8)
        try data.write(to: file)
        XCTAssertFalse(try EvictionCompletionVerifier.isDataless(at: file))
        XCTAssertFalse(try EvictionCompletionVerifier.isDataless(at: folder))
        XCTAssertEqual(try Data(contentsOf: file), data)
        XCTAssertThrowsError(try EvictionCompletionVerifier.isDataless(at: folder.appendingPathComponent("missing")))
    }
}


extension EvictionCompletionVerifierTests {
    func testEmptyFileHasLocalBodyButNoPayloadToRelease() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertTrue(try EvictionCompletionVerifier.hasLocalBody(at: file))
        XCTAssertTrue(try EvictionCompletionVerifier.isDataless(at: file))
    }
}
