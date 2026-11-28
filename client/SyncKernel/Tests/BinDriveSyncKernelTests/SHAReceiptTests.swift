import XCTest
@testable import BinDriveSyncKernel

final class SHAReceiptTests: XCTestCase {
    // Captured from TestSHAReceiptDownloadTrashAndRestore on the ext4 test volume.
    func testNASFileTrashAndRestoreReceipts() throws {
        struct Fixture: Decodable {
            let initial: NASObjectRecord
            let trashRequest, restoreRequest: NASObjectMutation
            let trash, restore: NASObjectMutationReceipt
        }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/sha256-trash-restore.json")
        let sample = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        try sample.trash.validate(for: sample.trashRequest)
        try sample.restore.validate(for: sample.restoreRequest)
        XCTAssertEqual(sample.initial.revision, sample.trashRequest.expected_revision)
        XCTAssertEqual(sample.trash.object.revision, sample.restoreRequest.expected_revision)
        for version in [sample.initial, sample.trash.object, sample.restore.object] {
            try version.validateReference(scope: sample.trashRequest.scope, client: sample.trashRequest.client, objectID: sample.initial.id)
            XCTAssertTrue(version.observation.usesSHA256Receipt)
            XCTAssertTrue(version.observation.matchesBody(sha256: KernelEncoding.hash(Data("verified".utf8)), size: 8, md5: ""))
            XCTAssertFalse(version.observation.matchesBody(sha256: KernelEncoding.hash(Data("modified".utf8)), size: 8, md5: ""))
        }
        let encoded = try sample.initial.observation.wire()
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields.removeValue(forKey: "digest_version")
        let old = try JSONDecoder().decode(NASObjectObservation.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertThrowsError(try old.validate())
    }
}
