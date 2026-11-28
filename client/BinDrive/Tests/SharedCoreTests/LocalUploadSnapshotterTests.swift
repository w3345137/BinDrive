import XCTest
import Foundation
import Darwin
import CryptoKit
@testable import BinDriveCore

final class LocalUploadSnapshotterTests: XCTestCase {
    func testResidentBaselineHashPreservesBodyAndRejectsStaleGeneration() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("root"), scratch = base.appendingPathComponent("scratch")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let file = root.appendingPathComponent("example")
        let body = Data("abc".utf8)
        try body.write(to: file)
        let rootIdentity = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let generation = try LocalUploadSnapshotter.currentGeneration(root: root, relativePath: "example")
        func verify() throws -> String {
            try LocalUploadSnapshotter.residentBaselineSHA256(root: root, relativePath: "example", rootIdentity: rootIdentity,
                                                             expectedGeneration: generation, storage: scratch)
        }
        XCTAssertEqual(try verify(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(try Data(contentsOf: file), body)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        try Data("xyz".utf8).write(to: file, options: .atomic)
        XCTAssertThrowsError(try verify())
    }
    func testResidentComparisonRejectsDifferentBytesAndLeavesNoClone() throws {
        let (dir, root, captures) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let stage = dir.appendingPathComponent("staging"), source = root.appendingPathComponent("file.txt")
        let staged = Data("versionA".utf8), different = Data("versionB".utf8)
        try staged.write(to: stage); try different.write(to: source)
        let name = "provisional-" + String(repeating: "a", count: 64) + ".body"
        let captured = try LocalUploadSnapshotter.captureSystemStaging(scopeID: "scope", contents: stage, userRoot: root,
            storage: captures, reservedName: name, expectedByteCount: Int64(staged.count))
        let rootID = try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity
        let sha = SHA256.hash(data: staged).map { String(format: "%02x", $0) }.joined()
        func compare() throws {
            let expected = try LocalUploadSnapshotter.metadata(root: root, relativePath: "file.txt")
            let intent = LocalUploadIntent(scopeID: "scope", relativePath: "file.txt", sourceGeneration: expected.generation,
                byteCount: captured.byteCount, snapshotName: name, expectedMD5: captured.expectedMD5)
            try LocalUploadSnapshotter.compareResidentSource(root: root, relativePath: "file.txt", expectedRootIdentity: rootID,
                expected: expected, captures: captures, intent: intent, expectedSHA256: sha, freeSpaceFloor: 0, verifyLock: {})
        }
        XCTAssertThrowsError(try compare()) { XCTAssertEqual($0 as? LocalUploadCaptureError, .sourceChanged) }
        XCTAssertEqual(try Data(contentsOf: source), different)
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(name)), staged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: captures.appendingPathComponent(name + ".compare").path))
        try staged.write(to: source)
        try compare()
        XCTAssertFalse(FileManager.default.fileExists(atPath: captures.appendingPathComponent(name + ".compare").path))
    }

    func testDocumentIDRejectsChangedFilesAndDoesNotResolveHardLinks() throws {
        let (dir, root, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let file = root.appendingPathComponent("file")
        try Data("first".utf8).write(to: file)
        let old = try LocalUploadSnapshotter.metadata(root: root, relativePath: "file")
        try Data("different body".utf8).write(to: file)
        XCTAssertThrowsError(try LocalUploadSnapshotter.documentIdentifier(root: root, relativePath: "file", expected: old))
        try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("other"))
        let linked = try LocalUploadSnapshotter.metadata(root: root, relativePath: "file")
        XCTAssertNil(try LocalUploadSnapshotter.documentIdentifier(root: root, relativePath: "file", expected: linked))
        XCTAssertEqual(try Data(contentsOf: file), Data("different body".utf8))
    }
    func testServiceDigestVerifiesCaptureAndRejectsAlteredBody() throws {
        let (dir,root,captures)=try fixture();defer{try? FileManager.default.removeItem(at:dir)}
        let original=root.appendingPathComponent("file.txt");try Data("verified body".utf8).write(to:original)
        let intent=try LocalUploadSnapshotter.capture(scopeID:"test-nas",root:root,relativePath:"file.txt",storage:captures)
        let expected=SHA256.hash(data:Data("verified body".utf8)).map{String(format:"%02x",$0)}.joined()
        XCTAssertEqual(try LocalUploadSnapshotter.serviceSHA256(captures:captures,intent:intent),expected)
        let body=captures.appendingPathComponent(intent.snapshotName)
        XCTAssertEqual(chmod(body.path,0o600),0);try Data("changed body!".utf8).write(to:body)
        XCTAssertThrowsError(try LocalUploadSnapshotter.serviceSHA256(captures:captures,intent:intent))
        XCTAssertEqual(try Data(contentsOf:original),Data("verified body".utf8))
    }
    @MainActor func testSlowPhysicalProbeLeavesUIActorFreeAndRetainsOwnerUntilCompletion() async throws {
        let began = expectation(description: "physical probe is off the main actor")
        let heartbeat = expectation(description: "UI actor remains responsive")
        let release = DispatchSemaphore(value: 0)
        let work = Task { @MainActor in
            try await LocalFileWork.run {
                XCTAssertFalse(Thread.isMainThread)
                began.fulfill()
                _ = release.wait(timeout: .now() + 3)
                return true
            }
        }
        await fulfillment(of: [began], timeout: 1)
        Task { @MainActor in heartbeat.fulfill() }
        await fulfillment(of: [heartbeat], timeout: 0.5)
        release.signal()
        let completed = try await work.value
        XCTAssertTrue(completed)
    }

    func testLargeCaptureKeepsMemoryBoundedBeforeItsWorkerReturns() async throws {
        let (dir, root, captures) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let source = root.appendingPathComponent("large-sparse.bin")
        let descriptor = open(source.path, O_CREAT | O_EXCL | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return XCTFail("Cannot create isolated sparse fixture") }
        let bytes: Int64 = 128 * 1024 * 1024
        let resized = ftruncate(descriptor, bytes); close(descriptor)
        XCTAssertEqual(resized, 0)
        let growth = try await LocalFileWork.run { () throws -> UInt64 in
            func footprint() throws -> UInt64 {
                var info = task_vm_info_data_t()
                var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
                let code = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                    }
                }
                guard code == KERN_SUCCESS else { throw CocoaError(.featureUnsupported) }
                return info.phys_footprint
            }
            let before = try footprint()
            let captured = try LocalUploadSnapshotter.capture(scopeID: "memory-fixture", root: root,
                relativePath: source.lastPathComponent, storage: captures)
            XCTAssertEqual(captured.byteCount, bytes)
            let after = try footprint()
            return after > before ? after - before : 0
        }
        XCTAssertLessThan(growth, 64 * 1024 * 1024,
            "A streaming hash must not retain a full file of autoreleased read buffers until its worker exits")
    }

    private func fixture() throws -> (URL, URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = dir.appendingPathComponent("root"), captures = dir.appendingPathComponent("captures")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (dir, root, captures)
    }

    func testMetadataOnlyDirectoryTraversalKeepsBodyAndPrivateStorageOutsideRoot() throws {
        let (dir, root, captures) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        try Data("local body remains untouched".utf8).write(to: root.appendingPathComponent("file.txt"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: true)
        let metadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: "")
        XCTAssertEqual(metadata.kind, .directory)
        XCTAssertEqual(try LocalUploadSnapshotter.childNames(root: root, relativePath: "", expected: metadata), ["file.txt", "nested"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: captures.path))
        let alias = dir.appendingPathComponent("root-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        XCTAssertThrowsError(try LocalUploadSnapshotter.privateStorageURL(root: root, storage: alias.appendingPathComponent("engine")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("engine").path))
    }

    func testOffActorFileWorkReceivesOwnerCancellation() async throws {
        let began = expectation(description: "utility work entered")
        let task = Task<Void, Error> {
            try await LocalFileWork.run { () throws -> Void in
                began.fulfill()
                while true { try Task.checkCancellation(); Thread.sleep(forTimeInterval: 0.002) }
            }
        }
        await fulfillment(of: [began], timeout: 3)
        task.cancel()
        do { try await task.value; XCTFail("Cancellation must reach detached hashing/capture") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testCapturedBodySurvivesLaterOriginalEditAndPreservesHardLinks() throws {
        let (dir, root, captures) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let original = root.appendingPathComponent("file.txt"), other = dir.appendingPathComponent("linked.txt")
        try Data("first version".utf8).write(to: original)
        try FileManager.default.linkItem(at: original, to: other)
        var before = stat(); XCTAssertEqual(lstat(original.path, &before), 0)
        let intent = try LocalUploadSnapshotter.capture(scopeID: "test-nas", root: root, relativePath: "file.txt", storage: captures)
        var after = stat(); XCTAssertEqual(lstat(original.path, &after), 0)
        XCTAssertEqual(before.st_ino, after.st_ino)
        XCTAssertEqual(after.st_nlink, 2, "Snapshot capture must not split a user's hard link")
        XCTAssertEqual(intent.byteCount, 13)
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(intent.snapshotName)), Data("first version".utf8))
        let handle = try FileHandle(forWritingTo: original)
        try handle.truncate(atOffset: 0); try handle.write(contentsOf: Data("second version".utf8)); try handle.close()
        XCTAssertEqual(try Data(contentsOf: other), Data("second version".utf8))
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(intent.snapshotName)), Data("first version".utf8))
        XCTAssertNotEqual(try LocalUploadSnapshotter.currentGeneration(root: root, relativePath: "file.txt"), intent.sourceGeneration)
    }

    func testRejectsSymlinkAncestorAndNonRegularFilesWithoutReadingThem() throws {
        let (dir, root, captures) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let outside = dir.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("private".utf8).write(to: outside.appendingPathComponent("source"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside.appendingPathComponent("source"))
        for name in ["alias/source", "link", "../outside/source", "/outside/source", ".DS_Store"] {
            XCTAssertThrowsError(try LocalUploadSnapshotter.capture(scopeID: "test-nas", root: root, relativePath: name, storage: captures))
        }
        XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("source")), Data("private".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: captures.path))
    }

    func testNestedCaptureAndEmptyBodyHaveIndependentPayloadOwnership() throws {
        let (dir, root, captures) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: true)
        let file = root.appendingPathComponent("nested/empty.txt")
        try Data().write(to: file)
        let intent = try LocalUploadSnapshotter.capture(scopeID: "test-nas", root: root, relativePath: "nested/empty.txt", storage: captures)
        XCTAssertEqual(intent.byteCount, 0)
        XCTAssertEqual(intent.expectedMD5, "d41d8cd98f00b204e9800998ecf8427e")
        XCTAssertNotEqual(captures.appendingPathComponent(intent.snapshotName), file)
        XCTAssertThrowsError(try LocalUploadSnapshotter.capture(scopeID: "test-nas", root: root, relativePath: "nested/empty.txt", storage: root.appendingPathComponent("bad")))
    }

    func testCaptureStorageCannotReenterCloudRootThroughSymlink() throws {
        let (dir, root, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        try Data("body".utf8).write(to: root.appendingPathComponent("file.txt"))
        let alias = dir.appendingPathComponent("storage-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        XCTAssertThrowsError(try LocalUploadSnapshotter.capture(scopeID: "test-nas", root: root,
            relativePath: "file.txt", storage: alias.appendingPathComponent("recursive-captures")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("recursive-captures").path))
    }

    func testSystemStagingCloneAndCopyPreserveIndependentVerifiedBytes() throws {
        let (dir, root, captures) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let stage = dir.appendingPathComponent("system-stage.txt")
        let linked = dir.appendingPathComponent("system-stage-link.txt")
        try Data("abc".utf8).write(to: stage)
        try FileManager.default.linkItem(at: stage, to: linked)
        let cloned = try LocalUploadSnapshotter.captureSystemStaging(scopeID: "test-nas", contents: stage,
            userRoot: root, storage: captures, useClone: true)
        let copied = try LocalUploadSnapshotter.captureSystemStaging(scopeID: "test-nas", contents: stage,
            userRoot: root, storage: captures, useClone: false)
        XCTAssertEqual(cloned.expectedMD5, "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(copied.expectedMD5, cloned.expectedMD5)
        XCTAssertNotEqual(cloned.snapshotName, copied.snapshotName)
        var source = stat(); XCTAssertEqual(lstat(stage.path, &source), 0); XCTAssertEqual(source.st_nlink, 2)
        let writer = try FileHandle(forWritingTo: stage)
        try writer.truncate(atOffset: 0); try writer.write(contentsOf: Data("changed".utf8)); try writer.close()
        XCTAssertEqual(try Data(contentsOf: linked), Data("changed".utf8))
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(cloned.snapshotName)), Data("abc".utf8))
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(copied.snapshotName)), Data("abc".utf8))
    }

    func testBudgetedStagingReplayReusesOnlyTheSameCompleteProtectedBytes() throws {
        let (dir, root, captures) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let stage = dir.appendingPathComponent("stage.txt")
        try Data("abc".utf8).write(to: stage)
        let budget = try LocalUploadSnapshotter.systemStagingBudget(contents: stage, userRoot: root, storage: captures)
        XCTAssertEqual(budget.byteCount, 3)
        XCTAssertGreaterThan(budget.availableBytes, 0)
        let name = "provisional-" + String(repeating: "a", count: 64) + ".body"
        let first = try LocalUploadSnapshotter.captureSystemStaging(scopeID: "test-nas", contents: stage, userRoot: root,
                                                                    storage: captures, reservedName: name, expectedByteCount: 3)
        let replay = try LocalUploadSnapshotter.captureSystemStaging(scopeID: "test-nas", contents: stage, userRoot: root,
                                                                     storage: captures, reservedName: name, expectedByteCount: 3)
        XCTAssertEqual(first.snapshotName, name)
        XCTAssertEqual(replay.snapshotName, first.snapshotName)
        XCTAssertEqual(replay.expectedMD5, first.expectedMD5)
        try Data("xyz".utf8).write(to: stage)
        XCTAssertThrowsError(try LocalUploadSnapshotter.captureSystemStaging(scopeID: "test-nas", contents: stage, userRoot: root,
                                                                             storage: captures, reservedName: name, expectedByteCount: 3))
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(name)), Data("abc".utf8))
        XCTAssertEqual(try Data(contentsOf: stage), Data("xyz".utf8))
        let missing = "provisional-" + String(repeating: "d", count: 64) + ".body"
        XCTAssertThrowsError(try LocalUploadSnapshotter.captureSystemStaging(scopeID: "test-nas", contents: stage, userRoot: root,
                                                                             storage: captures, reservedName: missing,
                                                                             expectedByteCount: 3, requireExisting: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: captures.appendingPathComponent(missing).path))
        XCTAssertThrowsError(try LocalUploadSnapshotter.captureSystemStaging(scopeID: "test-nas", contents: stage, userRoot: root,
                                                                             storage: captures, reservedName: "../unsafe", expectedByteCount: 3))
        XCTAssertThrowsError(try LocalUploadSnapshotter.captureSystemStaging(scopeID: "test-nas", contents: stage, userRoot: root,
                                                                             storage: captures, reservedName: name, expectedByteCount: 4))
        let partial = "provisional-" + String(repeating: "b", count: 64) + ".body"
        try Data("x".utf8).write(to: captures.appendingPathComponent(partial))
        XCTAssertThrowsError(try LocalUploadSnapshotter.captureSystemStaging(scopeID: "test-nas", contents: stage, userRoot: root,
                                                                             storage: captures, reservedName: partial, expectedByteCount: 3))
        XCTAssertEqual(try Data(contentsOf: captures.appendingPathComponent(partial)), Data("x".utf8))
        let link = "provisional-" + String(repeating: "c", count: 64) + ".body"
        try FileManager.default.createSymbolicLink(at: captures.appendingPathComponent(link), withDestinationURL: stage)
        XCTAssertThrowsError(try LocalUploadSnapshotter.captureSystemStaging(scopeID: "test-nas", contents: stage, userRoot: root,
                                                                             storage: captures, reservedName: link, expectedByteCount: 3))
        XCTAssertEqual(try Data(contentsOf: stage), Data("xyz".utf8))
    }

    func testSystemStagingRejectsSymlinkAndStorageInsideUserRoot() throws {
        let (dir, root, captures) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let stage = dir.appendingPathComponent("stage.txt"), alias = dir.appendingPathComponent("alias.txt")
        try Data("body".utf8).write(to: stage)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: stage)
        XCTAssertThrowsError(try LocalUploadSnapshotter.captureSystemStaging(scopeID: "test-nas", contents: alias,
            userRoot: root, storage: captures))
        XCTAssertThrowsError(try LocalUploadSnapshotter.captureSystemStaging(scopeID: "test-nas", contents: stage,
            userRoot: root, storage: root.appendingPathComponent("unsafe")))
        XCTAssertEqual(try Data(contentsOf: stage), Data("body".utf8))
    }
}
