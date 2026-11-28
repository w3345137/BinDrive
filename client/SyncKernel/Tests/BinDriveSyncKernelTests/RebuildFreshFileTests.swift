import XCTest
@testable import BinDriveSyncKernel

final class RebuildFreshFileTests: XCTestCase {
    func testConflictHandoffRequiresNativeIdentityAndVerifiedBodyForZeroBirth() {
        let old = "dev=5;ino=123;birth=456.7", zero = "dev=5;ino=123;birth=0.0", sha = String(repeating: "a", count: 64)
        func allowed(_ status: String = "nativeIdentityObserved", _ id: String? = "conflict", _ root: String? = "root",
                     _ current: String? = zero, _ body: String = String(repeating: "a", count: 64)) -> Bool {
            RebuildSourceIdentity.permitsConflictHandoff(status: status, nativeID: id, expectedNativeID: "conflict",
                rootIdentity: root, expectedRootIdentity: "root", frozenIdentity: old, currentIdentity: current,
                observedSHA256: body, committedSHA256: sha)
        }
        XCTAssertTrue(allowed()); XCTAssertTrue(allowed("nativeIdentityObserved", "conflict", "root", old))
        XCTAssertFalse(allowed("identityUnassignedOrUnavailable")); XCTAssertFalse(allowed("nativeIdentityObserved", "other"))
        XCTAssertFalse(allowed("nativeIdentityObserved", "conflict", "other"))
        XCTAssertFalse(allowed("nativeIdentityObserved", "conflict", "root", "dev=5;ino=124;birth=0.0"))
        XCTAssertFalse(allowed("nativeIdentityObserved", "conflict", "root", "dev=5;ino=123;birth=457.0"))
        XCTAssertFalse(allowed("nativeIdentityObserved", "conflict", "root", zero, String(repeating: "b", count: 64)))
    }
    func testMaterializedCallbackCanUseCorrelatedSourceWithoutAuthorizingOrphanRemoval() {
        func permits(_ action: String, _ contents: Bool, _ presence: LocalPresence, _ removal: Bool, _ correlation: Bool) -> Bool {
            RebuildSourceIdentity.permitsReviewedDocumentSource(action: action, hasContents: contents, presence: presence,
                allowMissingRemoval: removal, requiresCorrelation: correlation)
        }
        XCTAssertTrue(permits("uploadLocalOnlyCandidate", true, .materialized, false, true))
        XCTAssertTrue(permits("preserveBoth", true, .materialized, false, true))
        XCTAssertFalse(permits("uploadLocalOnlyCandidate", true, .materialized, false, false))
        XCTAssertFalse(permits("preserveBoth", true, .materialized, false, false))
        XCTAssertFalse(permits("recoverLocalPlaceholderWithoutNAS", false, .placeholder, false, false))
        XCTAssertFalse(permits("preserveBoth", false, .placeholder, false, true))
        XCTAssertTrue(permits("recoverLocalPlaceholderWithoutNAS", false, .placeholder, true, false))
        XCTAssertFalse(permits("recoverLocalPlaceholderWithoutNAS", true, .materialized, true, true))
        XCTAssertFalse(permits("holdNameOrPresentationCollision", true, .materialized, true, true))
    }
    func testTemporaryDirectoryFileIDIsCanonicalAndBounded() {
        XCTAssertEqual(RebuildSourceIdentity.temporaryDirectoryFileID("__fp/fs/fileID(123)"), 123)
        for value in ["__fp/fs/fileID(0)", "__fp/fs/fileID(01)", "__fp/fs/fileID(-1)",
                      "__fp/fs/fileID(18446744073709551616)", "__fp/fs/docID(123)", "__fp/fs/fileID(123)x"] {
            XCTAssertNil(RebuildSourceIdentity.temporaryDirectoryFileID(value))
        }
    }
    func testZeroBirthParentOnlyEnablesIndependentIdentityRecheckForSameDeviceAndInode() {
        let old = "dev=5;ino=123;birth=1700000000.0"
        XCTAssertTrue(RebuildSourceIdentity.permitsZeroBirthParentRecheck(frozen:old,current:"dev=5;ino=123;birth=0.0"))
        for current in ["dev=6;ino=123;birth=0.0", "dev=5;ino=124;birth=0.0", "dev=5;ino=123;birth=1.0", "dev=5;ino=123;birth=0.0;extra=x", "dev=x;ino=123;birth=0.0"] {
            XCTAssertFalse(RebuildSourceIdentity.permitsZeroBirthParentRecheck(frozen:old,current:current),current)
        }
        XCTAssertFalse(RebuildSourceIdentity.permitsZeroBirthParentRecheck(frozen:"dev=5;ino=123;birth=0.0",current:"dev=5;ino=123;birth=0.0"))
    }
    func testTemporaryDocumentIDRequiresCanonicalObservedForm() {
        XCTAssertEqual(RebuildSourceIdentity.temporaryDocumentID("__fp/fs/docID(1)"), 1)
        XCTAssertEqual(RebuildSourceIdentity.temporaryDocumentID("__fp/fs/docID(4294967295)"), UInt32.max)
        for value in ["__fp/fs/docID(0)", "__fp/fs/docID(01)", "__fp/fs/docID(-1)", "__fp/fs/docID(4294967296)", "__fp/fs/docID(１)", "__fp/fs/docID(1)x", "docID(1)"] {
            XCTAssertNil(RebuildSourceIdentity.temporaryDocumentID(value), value)
        }
    }
    func testDelayedNativeSourceProofRejectsChangedRequestPathAndFileGeneration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("report 2.txt")
        try Data("first".utf8).write(to: file)
        let proof = try XCTUnwrap(RebuildResolvedSource(requestID: "request-a", parentID: "parent", root: root, parentRelativePath: "", sourceURL: file))
        func valid(_ request: String = "request-a", _ parent: String = "parent") -> Bool {
            proof.matches(requestID: request, parentID: parent, root: root, relativePath: "report 2.txt",
                current: LocalInventory.inspect(root: root, relativePath: "report 2.txt"))
        }
        XCTAssertTrue(valid()); XCTAssertFalse(valid("request-b")); XCTAssertFalse(valid("request-a", "other-parent"))
        XCTAssertNil(RebuildResolvedSource(requestID: "request-a", parentID: "parent", root: root, parentRelativePath: "other", sourceURL: file))
        try Data("changed body".utf8).write(to: file)
        XCTAssertFalse(valid(), "a new generation cannot reuse the old system URL proof")
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(RebuildResolvedSource(requestID: "request-a", parentID: "parent", root: root, parentRelativePath: "", sourceURL: file),
                     "a delayed lookup with no physical item cannot authorize a native disposition")
    }

    func testDelayedDirectorySourceSurvivesChildrenButNotReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let proof = try XCTUnwrap(RebuildResolvedSource(requestID: "request", parentID: "parent", root: root, parentRelativePath: "", sourceURL: folder))
        try Data("child".utf8).write(to: folder.appendingPathComponent("child"))
        XCTAssertTrue(proof.matches(requestID: "request", parentID: "parent", root: root, relativePath: "folder", current: LocalInventory.inspect(root: root, relativePath: "folder")))
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertFalse(proof.matches(requestID: "request", parentID: "parent", root: root, relativePath: "folder", current: LocalInventory.inspect(root: root, relativePath: "folder")))
    }
    func testNativeRequestMustResolveToThePlannedLocalPath() {
        let root = URL(fileURLWithPath: "/tmp/provider-root", isDirectory: true)
        XCTAssertTrue(RebuildSourceIdentity.matchesCallbackPath(root: root, source: root.appendingPathComponent("folder/report.json"), relativePath: "folder/report.json"))
        XCTAssertFalse(RebuildSourceIdentity.matchesCallbackPath(root: root, source: root.appendingPathComponent("folder/report 189.json"), relativePath: "folder/report.json"))
        XCTAssertFalse(RebuildSourceIdentity.matchesCallbackPath(root: root, source: URL(fileURLWithPath: "/tmp/other/report.json"), relativePath: "folder/report.json"))
        XCTAssertFalse(RebuildSourceIdentity.matchesCallbackPath(root: root, source: root.appendingPathComponent("report.json"), relativePath: "../report.json"))
    }
    func testNativeRequestSourceNamePreservesActualConflictSuffixAndParent() {
        let root = URL(fileURLWithPath: "/tmp/provider-root", isDirectory: true)
        let suffix = root.appendingPathComponent("folder/report 189.json")
        XCTAssertEqual(RebuildSourceIdentity.callbackSourceName(root: root, parentRelativePath: "folder", source: suffix), "report 189.json")
        XCTAssertEqual(RebuildSourceIdentity.callbackSourceName(root: root, parentRelativePath: "", source: root.appendingPathComponent("report 2.json")), "report 2.json")
        XCTAssertNil(RebuildSourceIdentity.callbackSourceName(root: root, parentRelativePath: "other", source: suffix))
        XCTAssertNil(RebuildSourceIdentity.callbackSourceName(root: root, parentRelativePath: "../folder", source: suffix))
        XCTAssertNil(RebuildSourceIdentity.callbackSourceName(root: root, parentRelativePath: "folder", source: URL(fileURLWithPath: "/tmp/else/report.json")))
    }
    func testOldCreationCallbacksUsePlanWithoutAuthorizingPlaceholderRemoval() {
        XCTAssertEqual(RebuildCreateRoute.select(hasPlan: true, mayAlreadyExist: false), .reconcile(allowMissingPlaceholderRemoval: false))
        XCTAssertEqual(RebuildCreateRoute.select(hasPlan: true, mayAlreadyExist: true), .reconcile(allowMissingPlaceholderRemoval: true))
        XCTAssertEqual(RebuildCreateRoute.select(hasPlan: false, mayAlreadyExist: true), .nativeCreation)
    }
    func testMissingParentOnlyRequestsRecreationForUnknownNonSystemIdentity() {
        XCTAssertTrue(RebuildMissingParentRoute.shouldRequestParentCreation(isSystemContainer: false, knownToRebuild: false))
        XCTAssertFalse(RebuildMissingParentRoute.shouldRequestParentCreation(isSystemContainer: true, knownToRebuild: false))
        XCTAssertFalse(RebuildMissingParentRoute.shouldRequestParentCreation(isSystemContainer: false, knownToRebuild: true))
        XCTAssertFalse(RebuildMissingParentRoute.shouldRequestParentCreation(isSystemContainer: true, knownToRebuild: true))
    }
    func testUnassignedOrAlreadyKnownSourceIdentityCannotCreateANewRemoteObject() {
        func allowed(_ status: String = "nativeIdentityObserved", _ nativeID: String? = "source-id", _ identity: String? = "inode", _ generation: String? = "g1", _ root: String? = "root", _ known: Bool = false) -> Bool {
            RebuildSourceIdentity.permitsNewObject(status: status, nativeID: nativeID, localIdentity: identity, generation: generation,
                rootIdentity: root, expectedLocalIdentity: "inode", expectedGeneration: "g1", expectedRootIdentity: "root", alreadyKnown: known)
        }
        XCTAssertTrue(allowed())
        XCTAssertFalse(allowed("identityUnassignedOrUnavailable", nil))
        XCTAssertFalse(allowed("nativeIdentityObserved", "source-id", "inode", "g1", "root", true))
        XCTAssertFalse(allowed("nativeIdentityObserved", "source-id", "changed-inode"))
        XCTAssertFalse(allowed("nativeIdentityObserved", "source-id", "inode", "changed-generation"))
        XCTAssertFalse(allowed("nativeIdentityObserved", "source-id", "inode", "g1", "other-root"))
    }
    func testRebuildOperationPersistsSourceIdentityAndBindsItToWork() throws {
        let first = KernelOperation(id: "rebuild-local-a", objectID: "object", generation: "g1", action: .createDirectory,
            parentID: "parent", name: "folder", sourceNativeID: "source-a")
        let other = KernelOperation(id: "rebuild-local-a", objectID: "object", generation: "g1", action: .createDirectory,
            parentID: "parent", name: "folder", sourceNativeID: "source-b")
        try first.validate()
        XCTAssertNotEqual(try first.workDigest(), try other.workDigest())
        XCTAssertEqual(try JSONDecoder().decode(KernelOperation.self, from: JSONEncoder().encode(first)), first)
        let inappropriate = KernelOperation(id: "ordinary", objectID: "object", generation: "g1", action: .createDirectory,
            parentID: "parent", name: "folder", sourceNativeID: "source-a")
        XCTAssertThrowsError(try inappropriate.validate())
    }
    func testClaimRequiresPublishedNativeIdentityAndUnchangedLocalEvidence() {
        func allowed(_ status: String = "nativeIdentityObserved", _ native: String? = "new-id",
                     _ identity: String? = "inode", _ generation: String? = "g1", _ root: String? = "root") -> Bool {
            RebuildSourceIdentity.permitsClaim(status: status, nativeID: native, localIdentity: identity, generation: generation,
                rootIdentity: root, expectedNativeID: "new-id", expectedLocalIdentity: "inode",
                expectedGeneration: "g1", expectedRootIdentity: "root")
        }
        XCTAssertTrue(allowed())
        XCTAssertFalse(allowed("identityUnassignedOrUnavailable", nil))
        XCTAssertFalse(allowed("nativeIdentityObserved", "old-or-other-id"))
        XCTAssertFalse(allowed("nativeIdentityObserved", "new-id", "other-inode"))
        XCTAssertFalse(allowed("nativeIdentityObserved", "new-id", "inode", "new-generation"))
        XCTAssertFalse(allowed("nativeIdentityObserved", "new-id", "inode", "g1", "other-root"))
    }
    func testFreshFullFileAfterOrphanRecoveryDoesNotInheritOldInodeHold() {
        let old = LocalInventoryResult(path:"file",status:"present",rootIdentity:"root",identity:"old-inode",generation:"old",kind:.file,presence:.placeholder,size:10)
        let fresh = LocalInventoryResult(path:"file",status:"present",rootIdentity:"root",identity:"new-inode",generation:"new",kind:.file,presence:.materialized,size:20)
        let orphan = RebuildImportEntry(path:"file",action:"recoverLocalPlaceholderWithoutNAS",policy:"cloud_only",residency:"placeholder",local:old)
        XCTAssertTrue(orphan.permitsMaterializedFileCreation(fresh,hasContents:true))
        XCTAssertFalse(orphan.permitsMaterializedFileCreation(fresh,hasContents:false))
        let otherRoot = LocalInventoryResult(path:"file",status:"present",rootIdentity:"other-root",identity:"new-inode",generation:"new",kind:.file,presence:.materialized,size:20)
        XCTAssertFalse(orphan.permitsMaterializedFileCreation(otherRoot,hasContents:true))
        let existing = RebuildImportEntry(path:"file",action:"preserveBoth",policy:"cloud_only",residency:"placeholder",local:old)
        XCTAssertFalse(existing.permitsMaterializedFileCreation(fresh,hasContents:true))
        XCTAssertTrue(existing.permitsOwnedMaterializedReconciliation(fresh, hasContents: true, systemURLsMatch: true))
        XCTAssertFalse(existing.permitsOwnedMaterializedReconciliation(fresh, hasContents: true, systemURLsMatch: false))
        XCTAssertFalse(existing.permitsOwnedMaterializedReconciliation(fresh, hasContents: false, systemURLsMatch: true))
        XCTAssertFalse(existing.permitsOwnedMaterializedReconciliation(otherRoot, hasContents: true, systemURLsMatch: true))
        XCTAssertFalse(orphan.permitsOwnedMaterializedReconciliation(fresh, hasContents: true, systemURLsMatch: true))
        let held = RebuildImportEntry(path:"file",action:"holdUnknown",policy:"cloud_only",residency:"unknown",local:old)
        XCTAssertFalse(held.permitsMaterializedFileCreation(fresh,hasContents:true))
        let cloud = LocalInventoryResult(path:"file",status:"present",rootIdentity:"root",identity:"new-inode",generation:"new",kind:.file,presence:.placeholder,size:20)
        XCTAssertFalse(orphan.permitsMaterializedFileCreation(cloud,hasContents:true))
    }
}
