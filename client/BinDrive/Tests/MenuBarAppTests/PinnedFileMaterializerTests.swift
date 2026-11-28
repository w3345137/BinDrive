import XCTest
import BinDriveCore
@testable import BinDrive
@MainActor final class PinnedFileMaterializerTests: XCTestCase {
    func testPinRepairWorkersShareAnIndependentStoreAndRetryAnOpenFailure() async throws {
        actor Opener {
            var calls = 0
            let url: URL
            init(url: URL) { self.url = url }
            func open() async throws -> MetadataStore {
                calls += 1
                let attempt = calls
                try await Task.sleep(for: .milliseconds(30))
                if attempt == 1 { throw CocoaError(.fileReadUnknown) }
                return try MetadataStore(databaseURL: url)
            }
            func count() -> Int { calls }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("catalog.sqlite"), kernelStore = try MetadataStore(databaseURL: url)
        let opener = Opener(url: url)
        let provider = PinnedRepairStoreProvider(open: { try await opener.open() })
        do { _ = try await provider.store(); XCTFail("the first failed open must be reported") } catch {}
        let stores = try await withThrowingTaskGroup(of: MetadataStore.self) { group in
            for _ in 0..<6 { group.addTask { try await provider.store() } }
            var values: [MetadataStore] = []
            for try await value in group { values.append(value) }
            return values
        }
        XCTAssertEqual(stores.count, 6)
        XCTAssertTrue(stores.allSatisfy { $0 === stores[0] })
        XCTAssertFalse(stores[0] === kernelStore)
        let calls = await opener.count()
        XCTAssertEqual(calls, 2, "a failed open may retry, but concurrent workers share the retry")
    }

    func testSystemDownloadCallbacksMayArriveOffMainQueue() async throws {
        let expected = URL(fileURLWithPath: "/tmp/bindrive-test")
        let actual: URL = try await withCheckedThrowingContinuation { continuation in
            PinnedSystemDownload.start(download: { callback in
                DispatchQueue.global().async { callback(nil) }
            }, resolve: { callback in
                DispatchQueue.global().async { callback(expected, nil) }
            }, completion: { url, error in
                if let error { continuation.resume(throwing: error) }
                else if let url { continuation.resume(returning: url) }
                else { continuation.resume(throwing: CocoaError(.fileReadUnknown)) }
            })
        }
        XCTAssertEqual(actual, expected)
    }
    func testReadConfirmsLocalSizeWithoutChangingContents() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let content = Data("pinned repair test".utf8)
        try content.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try await PinnedFileMaterializer(url: url, expectedSize: Int64(content.count)).materialize()
        XCTAssertEqual(try Data(contentsOf: url), content)
        do {
            try await PinnedFileMaterializer(url: url, expectedSize: 999).materialize()
            XCTFail("Size mismatch must not be acknowledged as complete")
        } catch { XCTAssertEqual(try Data(contentsOf: url), content) }
    }
    func testTimeoutScalesWithExpectedFileSize() {
        XCTAssertEqual(PinnedFileMaterializer.timeoutSeconds(forExpectedSize: 0), 45)
        XCTAssertEqual(PinnedFileMaterializer.timeoutSeconds(forExpectedSize: 1_024), 45 + 1_024.0 / (256 * 1024), accuracy: 0.01)
        XCTAssertLessThan(PinnedFileMaterializer.timeoutSeconds(forExpectedSize: 3_000_000), 60)
        XCTAssertEqual(PinnedFileMaterializer.timeoutSeconds(forExpectedSize: 500_000_000), 600)
    }
}
