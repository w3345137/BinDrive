import XCTest
@testable import BinDriveSyncKernel

final class RebuildPublicationGateTests: XCTestCase {
    private func child(_ name: String = "local.txt", logical: String? = nil, id: String = "id-1",
                       parent: String = "parent", observedGeneration: String = "g1", beforeBounce: String? = nil) -> RebuildPublicationChild {
        .init(name: name, logicalName: logical ?? name, localIdentity: "inode-1", generation: "g1", observedDomainID: "domain",
              observedParentID: parent, observedNativeID: id, observedLocalIdentity: "inode-1",
              observedGeneration: observedGeneration, beforeBounceName: beforeBounce)
    }
    private func directory(_ children: [RebuildPublicationChild] = [], finished: Bool = true,
                           complete: Bool = true, after: String = "dir-g1", observedEpoch: String = "epoch") -> RebuildPublicationDirectory {
        let hash = String(repeating: "a", count: 64)
        return .init(scope: "scope", observedScope: "scope", epoch: "epoch", observedEpoch: observedEpoch,
              backingSHA256: hash, observedBackingSHA256: hash, planSHA256: hash, observedPlanSHA256: hash,
              domainID: "domain", observedDomainID: "domain", parentNativeID: "parent", observedParentNativeID: "parent",
              rootIdentity: "root", observedRootIdentity: "root", parentPath: "",
              parentIdentity: "dir-inode", observedParentIdentity: "dir-inode", beforeGeneration: "dir-g1", afterGeneration: after,
              localImportFinished: finished, completeScan: complete, children: children)
    }
    private func decision(_ directory: RebuildPublicationDirectory, name: String = "remote.txt", id: String = "remote-id") -> RebuildPublicationDecision {
        RebuildPublicationGate.decide(directory: directory, remoteNativeID: id, presentedName: name)
    }

    func testDirectoryAndEveryChildMustBeCompleteAndUnchanged() {
        XCTAssertEqual(decision(directory([child()])), .locallyClear)
        XCTAssertEqual(decision(directory([child()], finished: false)), .hold)
        XCTAssertEqual(decision(directory([child()], complete: false)), .hold)
        XCTAssertEqual(decision(directory([child()], after: "dir-g2")), .hold)
        XCTAssertEqual(decision(directory([child()], observedEpoch: "old-epoch")), .hold)
        XCTAssertEqual(decision(directory([child(parent: "different")])), .hold)
        XCTAssertEqual(decision(directory([child(observedGeneration: "g2")])), .hold)
        XCTAssertEqual(decision(directory([child(), child("other.txt", id: "id-2")])), .hold)
    }

    func testLogicalAndPhysicalNamesAndNativeIDBlockDuplicatePublication() {
        XCTAssertEqual(decision(directory([child("Report.txt")]), name: "report.TXT"), .localCollision)
        XCTAssertEqual(decision(directory([child("numbered 2.txt", logical: "original.txt")]), name: "original.txt"), .localCollision)
        XCTAssertEqual(decision(directory([child("numbered 2.txt", beforeBounce: "original.txt")]), name: "original.txt"), .localCollision)
        XCTAssertEqual(decision(directory([child(id: "remote-id")])), .localCollision)
        XCTAssertEqual(decision(directory([child("é.txt")]), name: "e\u{301}.txt"), .localCollision)
        XCTAssertEqual(decision(directory([child()]), name: "../unsafe"), .hold)
        XCTAssertEqual(decision(directory(), name: ".Trash"), .hold)
    }
}
