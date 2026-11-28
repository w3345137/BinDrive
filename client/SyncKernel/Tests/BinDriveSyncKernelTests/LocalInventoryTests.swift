import XCTest
@testable import BinDriveSyncKernel

final class LocalInventoryTests: XCTestCase {
    func testTrashExceptionRequiresExactIdentityAndActualTrashPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".Trash"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("file")
        try Data("retained".utf8).write(to: original)
        let info = LocalInventory.inspect(root: root, relativePath: "file")
        let rootID = try XCTUnwrap(info.rootIdentity), identity = try XCTUnwrap(info.identity)
        let binding = KernelNativeIdentityBinding(rootIdentity: rootID, localIdentity: identity, nativeID: "object")
        let moved = root.appendingPathComponent("ordinary-move")
        try FileManager.default.moveItem(at: original, to: moved)
        XCTAssertThrowsError(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID,
            originalPath: "file", kind: .file, bindings: [binding], verifiedTrashIdentity: identity))
        try FileManager.default.moveItem(at: moved, to: root.appendingPathComponent(".Trash/file"))
        XCTAssertThrowsError(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID,
            originalPath: "file", kind: .file, bindings: [binding]))
        XCTAssertThrowsError(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID,
            originalPath: "file", kind: .file, bindings: [binding], verifiedTrashIdentity: "wrong"))
        XCTAssertNoThrow(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID,
            originalPath: "file", kind: .file, bindings: [binding], verifiedTrashIdentity: identity))
        let zeroBirth = identity.split(separator: ";").prefix(2).joined(separator: ";") + ";birth=0.0"
        let alias = KernelNativeIdentityBinding(rootIdentity: rootID, localIdentity: zeroBirth, nativeID: "object")
        XCTAssertNoThrow(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID,
            originalPath: "file", kind: .file, bindings: [binding, alias], verifiedTrashIdentity: identity))
        XCTAssertFalse(LocalInventory.matchesVerifiedTrashBinding("dev=1;ino=2;birth=3.4", "dev=1;ino=2;birth=5.6"))
        XCTAssertFalse(LocalInventory.matchesVerifiedTrashBinding("dev=1;ino=2;birth=0.0", "dev=1;ino=3;birth=5.6"))
    }

    func testDeletionGuardFindsBoundFileAndFolderAfterMove() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("old-folder"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("keep".utf8).write(to: root.appendingPathComponent("old-file"))
        for (old, moved, kind) in [("old-file", "new-file", ObjectKind.file), ("old-folder", "new-folder", ObjectKind.directory)] {
            let info = LocalInventory.inspect(root: root, relativePath: old)
            let rootID = try XCTUnwrap(info.rootIdentity), identity = try XCTUnwrap(info.identity)
            let binding = KernelNativeIdentityBinding(rootIdentity: rootID, localIdentity: identity, nativeID: "object")
            XCTAssertThrowsError(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID, originalPath: old, kind: kind, bindings: []))
            try FileManager.default.moveItem(at: root.appendingPathComponent(old), to: root.appendingPathComponent(moved))
            XCTAssertThrowsError(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID, originalPath: old, kind: kind, bindings: [binding])) {
                XCTAssertEqual($0 as? KernelError, .conflict)
            }
            let generation = try XCTUnwrap(LocalInventory.inspect(root: root, relativePath: moved).generation)
            if kind == .file {
                XCTAssertNoThrow(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID,
                    originalPath: old, kind: kind, bindings: [binding], confirmedSuccessors: [moved: generation]))
                try Data("changed again".utf8).write(to: root.appendingPathComponent(moved))
            }
            XCTAssertThrowsError(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID,
                originalPath: old, kind: kind, bindings: [binding], confirmedSuccessors: [moved: generation]))
            try FileManager.default.removeItem(at: root.appendingPathComponent(moved))
            XCTAssertNoThrow(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID, originalPath: old, kind: kind, bindings: [binding]))
            XCTAssertThrowsError(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID, originalPath: old, kind: kind,
                bindings: [.init(rootIdentity: rootID, localIdentity: "invalid", nativeID: "object")]))
        }
    }
    func testDeletionGuardHoldsWhenOriginalPathCannotBeObserved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let rootID = try XCTUnwrap(LocalInventory.inspect(root: root, relativePath: "missing").rootIdentity)
        XCTAssertThrowsError(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID,
            originalPath: "missing/child", kind: .file, bindings: []))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: URL(fileURLWithPath: "/tmp"))
        XCTAssertThrowsError(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: rootID,
            originalPath: "link/child", kind: .file, bindings: []))
        XCTAssertThrowsError(try LocalInventory.rejectLiveBoundSources(root: root, expectedRootIdentity: "wrong-root",
            originalPath: "missing", kind: .file, bindings: []))
    }
    func testDirectoryInodeResolutionStaysWithinVerifiedRoot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let folder = root.appendingPathComponent("folder")
        let info = LocalInventory.inspect(root: root, relativePath: "folder")
        let rootID = try XCTUnwrap(info.rootIdentity)
        let inode = try XCTUnwrap((FileManager.default.attributesOfItem(atPath: folder.path)[.systemFileNumber] as? NSNumber)?.uint64Value)
        XCTAssertEqual(LocalInventory.directoryURL(root: root, expectedRootIdentity: rootID, inode: inode), folder.standardizedFileURL)
        let requestID = "__fp/fs/fileID(\(inode))"
        let proof = RebuildResolvedSource(requestID: requestID, parentID: "root", root: root,
            parentRelativePath: "", sourceURL: folder, verifiedDirectoryFileID: inode)
        XCTAssertNotNil(proof)
        XCTAssertNil(RebuildResolvedSource(requestID: requestID, parentID: "root", root: root,
            parentRelativePath: "", sourceURL: folder, verifiedDirectoryFileID: inode + 1))
        XCTAssertNil(LocalInventory.directoryURL(root: root, expectedRootIdentity: "wrong-root", inode: inode))
        let other = try XCTUnwrap((FileManager.default.attributesOfItem(atPath: outside.path)[.systemFileNumber] as? NSNumber)?.uint64Value)
        XCTAssertNil(LocalInventory.directoryURL(root: root, expectedRootIdentity: rootID, inode: other))
        try FileManager.default.removeItem(at: folder)
        XCTAssertNil(LocalInventory.directoryURL(root: root, expectedRootIdentity: rootID, inode: inode))
    }

    func testMissingInodeProofRejectsMovesAndWrongRoot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("old"), moved = root.appendingPathComponent("moved")
        try Data("protected source".utf8).write(to: old)
        let observation = LocalInventory.inspect(root: root, relativePath: "old")
        let rootID = try XCTUnwrap(observation.rootIdentity), identity = try XCTUnwrap(observation.identity)
        XCTAssertFalse(LocalInventory.confirmsMissingInode(root: root, expectedRootIdentity: rootID, localIdentity: identity))
        try FileManager.default.moveItem(at: old, to: moved)
        XCTAssertFalse(LocalInventory.confirmsMissingInode(root: root, expectedRootIdentity: rootID, localIdentity: identity))
        try FileManager.default.removeItem(at: moved)
        XCTAssertTrue(LocalInventory.confirmsMissingInode(root: root, expectedRootIdentity: rootID, localIdentity: identity))
        XCTAssertFalse(LocalInventory.confirmsMissingInode(root: root, expectedRootIdentity: "wrong-root", localIdentity: identity))
        XCTAssertFalse(LocalInventory.confirmsMissingInode(root: root, expectedRootIdentity: rootID, localIdentity: "invalid"))
    }

    func testRealMetadataUsesNanosecondIdentityAndNeverFollowsLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("child"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("body".utf8).write(to: root.appendingPathComponent("child/file"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("child"))
        let file = LocalInventory.inspect(root: root, relativePath: "child/file")
        XCTAssertEqual(file.status, "present"); XCTAssertEqual(file.size, 4)
        XCTAssertEqual(file.presence, .materialized); XCTAssertNotNil(file.generation)
        XCTAssertEqual(LocalInventory.inspect(root: root, relativePath: "link/file").status, "unsupported")
        XCTAssertEqual(LocalInventory.inspect(root: root, relativePath: "child/missing").status, "absent")
        XCTAssertEqual(LocalInventory.inspect(root: root, relativePath: "missing/child").status, "ancestorAbsent")
        XCTAssertEqual(LocalInventory.inspect(root: root, relativePath: "../elsewhere").status, "invalidPath")
    }
    func testLivingOwnerCannotSupplyExitProof() throws {
        let owner = try KernelProcessOwner.current()
        XCTAssertThrowsError(try KernelProcessOwner.verifyExit(of: owner)) { error in
            XCTAssertEqual(error as? KernelError, .inFlight)
        }
    }
    func testNoncanonicalOwnerCannotMasqueradeAsExitedInstance() throws {
        let owner = try KernelProcessOwner.current()
        XCTAssertThrowsError(try KernelProcessOwner.verifyExit(of: "0" + owner)) { error in
            XCTAssertEqual(error as? KernelError, .invalidInput)
        }
    }
}
