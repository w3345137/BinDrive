import Foundation
import XCTest
@testable import BinDriveSyncKernel

final class ObjectFeedShadowTests: XCTestCase {
    private actor Source: ObjectFeedTransport {
        let epoch = String(repeating: "a", count: 64)
        let object = NASObjectWire.remoteID(scope: "scope", client: "mac", nativeID: "root")
        var head: Int64 = 0
        var breakPage = true

        func advance() { head = 1 }
        func feedHead(scope: String, client: String) -> ObjectFeedPage {
            .init(epoch: epoch, through: head, next_id: nil, next_sequence: 0, complete: false, rows: nil)
        }
        func feedPage(scope: String, client: String, request: ObjectFeedRequest, snapshot: Bool) throws -> ObjectFeedPage {
            let observation = NASObjectObservation(path: "", kind: "directory", device: 1, inode: 3, size: 0,
                                                  mtime_ns: 1, ctime_ns: 1, sha256: "", md5: "")
            let record = NASObjectRecord(id: object, client: client, native_id: "root", parent: "",
                                         revision: String(repeating: snapshot ? "b" : "c", count: 64), observation: observation, deleted: false)
            if snapshot && request.after_id == object {
                if breakPage { breakPage = false; throw KernelError.busy }
                guard request.through == 0 else { throw KernelError.conflict }
                return .init(epoch: epoch, through: 0, next_id: object, next_sequence: 0, complete: true, rows: [])
            }
            return .init(epoch: epoch, through: request.through, next_id: snapshot ? object : nil,
                         next_sequence: snapshot ? 0 : 1, complete: !snapshot,
                         rows: [.init(id: object, sequence: snapshot ? nil : 1, record: record)])
        }
    }

    func testRestartPreservesSnapshotThenAppliesLaterRevision() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("shadow.sqlite")
        let source = Source()
        let initial = try ObjectFeedShadow(url: url, scope: "scope", client: "mac")
        do { _ = try await initial.receive(source); XCTFail("expected interrupted page") }
        catch KernelError.busy {}
        await source.advance()
        let restarted = try ObjectFeedShadow(url: url, scope: "scope", client: "mac")
        let first = try await restarted.receive(source)
        let next = try await restarted.receive(source)
        XCTAssertEqual(first,1)
        XCTAssertEqual(next,1)
        let db = try SQLiteConnection(url: url, create: false)
        XCTAssertEqual(try db.scalar("SELECT count(*) FROM shadow_rows"), "1")
        XCTAssertEqual(try db.scalar("SELECT json_extract(payload,'$.revision') FROM shadow_rows"), String(repeating:"c",count:64))
        XCTAssertThrowsError(try ObjectFeedShadow(url: url, scope: "other", client: "mac"))
    }
}
