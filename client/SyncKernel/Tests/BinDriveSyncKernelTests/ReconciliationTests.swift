import XCTest
@testable import BinDriveSyncKernel

final class ReconciliationTests: XCTestCase {
    let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
    func fixture() -> ReconciliationInput {
        .init(key: "entry", local: .init(objectID: "fp-stable", path: "parent/file", kind: .file,
            presence: .materialized, generation: "g1", sha256: a),
            remote: .init(objectID: "remote-stable", path: "parent/file", kind: .file, revision: "r1", sha256: a),
            baseline: .init(objectID: "fp-stable", remoteID: "remote-stable", path: "parent/file", kind: .file,
                localGeneration: "g1", remoteRevision: "r1", sha256: a, decisionID: "verified-import-1"))
    }
    func testCommonContentDoesNotGrantIdentity() throws {
        var input = fixture(); input.baseline = nil
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).reason, .missingBaseline)
    }
    func testCommonBaselinePreservesPublishedIDWithoutUploading() throws {
        let decision = try ReconciliationPlanner.evaluate(fixture())
        XCTAssertEqual(decision.action, .synchronized); XCTAssertEqual(decision.objectID, "fp-stable")
    }
    func testAbsenceNeverBecomesMigrationDelete() throws {
        var input = fixture(); input.local = nil; input.localAbsenceVerified = true
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).reason, .absenceIsNotDeletion)
        input = fixture(); input.remote = nil; input.remoteAbsenceVerified = true
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).reason, .absenceIsNotDeletion)
    }
    func testUnknownRemoteIsNotAbsent() throws {
        var input = fixture(); input.remote = nil; input.baseline = nil
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).reason, .incompleteObservation)
        input.remoteAbsenceVerified = true
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).action, .uploadNew)
    }
    func testPlaceholderNeverNeedsHashOrUploads() throws {
        var input = fixture(); input.local?.presence = .placeholder; input.local?.sha256 = nil
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).reason, .unchangedPlaceholder)
        input.remote?.revision = "r2"; input.remote?.sha256 = b
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).action, .publishRemoteChange)
        input.baseline = nil; input.remote = nil; input.remoteAbsenceVerified = true
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).reason, .placeholderWithoutRemote)
    }
    func testUnchangedMetadataWithDifferentBytesIsRejected() throws {
        var input = fixture(); input.remote?.sha256 = b
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).reason, .invalidEvidence)
    }
    func testBothSidesChangedDoesNotChooseWinner() throws {
        var input = fixture(); input.local?.generation = "g2"; input.local?.sha256 = b
        input.remote?.revision = "r2"; input.remote?.sha256 = String(repeating: "c", count: 64)
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).reason, .concurrentChange)
    }
    func testSingleSidedEditCarriesExpectedRemoteVersion() throws {
        var input = fixture(); input.local?.generation = "g2"; input.local?.sha256 = b
        let result = try ReconciliationPlanner.evaluate(input)
        XCTAssertEqual(result.action, .uploadChange); XCTAssertEqual(result.expectedRemoteRevision, "r1")
    }
    func testMoveKeepsIdentityButRemoteReplacementCannot() throws {
        var input = fixture(); input.local?.path = "elsewhere/file"; input.local?.generation = "g2"
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).action, .moveRemote)
        input.remote?.objectID = "stranger"
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).reason, .identityMismatch)
    }
    func testRemoteOnlyCreatesPlaceholderOnlyWithCompleteLocalAbsence() throws {
        var input = fixture(); input.baseline = nil; input.local = nil
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).action, .review)
        input.localAbsenceVerified = true
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).action, .publishPlaceholder)
    }
    func testUnsafePathsAndIncompleteHashEvidenceStayHeld() throws {
        var input = fixture(); input.local?.path = "../escape"
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).reason, .invalidEvidence)
        input = fixture(); input.remote?.sha256 = nil
        XCTAssertEqual(try ReconciliationPlanner.evaluate(input).reason, .missingContentEvidence)
    }
}
