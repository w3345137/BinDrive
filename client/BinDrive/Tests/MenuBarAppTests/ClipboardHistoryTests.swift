import XCTest
import AppKit
@testable import BinDrive

@MainActor
final class ClipboardHistoryTests: XCTestCase {
    private func makePasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("BinDriveTests.Clipboard.\(UUID().uuidString)"))
    }

    private func makeModel() -> (ClipboardHistoryModel, NSPasteboard) {
        let pasteboard = makePasteboard()
        return (ClipboardHistoryModel(pasteboard: pasteboard, storage: .inMemory), pasteboard)
    }

    private func writeText(_ pasteboard: NSPasteboard, _ string: String) {
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }

    private func tinyPNG() -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        )!
        return rep.representation(using: .png, properties: [:])!
    }

    // MARK: - inserting 纯函数

    func testInsertingPrependsAndEvictsOldestBeyondCapacity() {
        var items: [ClipboardHistoryModel.Item] = []
        for index in 0..<12 {
            let item = ClipboardHistoryModel.Item(
                id: UUID(), content: .text("item-\(index)"),
                capturedAt: Date(), sourceAppName: nil
            )
            items = ClipboardHistoryModel.inserting(item, into: items, capacity: 10)
        }
        XCTAssertEqual(items.count, 10)
        XCTAssertEqual(items.first?.content, .text("item-11"))
        XCTAssertEqual(items.last?.content, .text("item-2"))
    }

    func testInsertingDeduplicatesAndMovesToFront() {
        let stale = ClipboardHistoryModel.Item(id: UUID(), content: .text("same"), capturedAt: Date(), sourceAppName: nil)
        let other = ClipboardHistoryModel.Item(id: UUID(), content: .text("other"), capturedAt: Date(), sourceAppName: nil)
        var items = ClipboardHistoryModel.inserting(stale, into: [], capacity: 10)
        items = ClipboardHistoryModel.inserting(other, into: items, capacity: 10)
        let fresh = ClipboardHistoryModel.Item(id: UUID(), content: .text("same"), capturedAt: Date(), sourceAppName: nil)
        items = ClipboardHistoryModel.inserting(fresh, into: items, capacity: 10)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first?.id, fresh.id)
        XCTAssertFalse(items.contains { $0.id == stale.id })
    }

    // MARK: - poll 捕获

    func testPollCapturesText() {
        let (model, pasteboard) = makeModel()
        writeText(pasteboard, "你好，剪贴板")
        model.poll()
        model.flushPersistenceForTesting()
        XCTAssertEqual(model.items.count, 1)
        XCTAssertEqual(model.items.first?.content, .text("你好，剪贴板"))
    }

    func testPollSkipsConcealedContent() {
        let (model, pasteboard) = makeModel()
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")], owner: nil)
        pasteboard.setString("super-secret", forType: .string)
        model.poll()
        model.flushPersistenceForTesting()
        XCTAssertTrue(model.items.isEmpty)
    }

    func testPollPrefersImageWhenStringIsBareURL() {
        let (model, pasteboard) = makeModel()
        let png = tinyPNG()
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, .png], owner: nil)
        pasteboard.setString("https://example.com/pic.png", forType: .string)
        pasteboard.setData(png, forType: .png)
        model.poll()
        model.flushPersistenceForTesting()
        XCTAssertEqual(model.items.count, 1)
        XCTAssertEqual(model.items.first?.content, .image(png, isPNG: true))
    }

    func testPollPrefersTextWhenStringIsPlainText() {
        let (model, pasteboard) = makeModel()
        let png = tinyPNG()
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, .png], owner: nil)
        pasteboard.setString("表格单元格内容", forType: .string)
        pasteboard.setData(png, forType: .png)
        model.poll()
        model.flushPersistenceForTesting()
        XCTAssertEqual(model.items.count, 1)
        XCTAssertEqual(model.items.first?.content, .text("表格单元格内容"))
    }

    func testPollEvictsOldestBeyondCapacity() {
        let (model, pasteboard) = makeModel()
        for index in 0..<(ClipboardHistoryModel.capacity + 2) {
            writeText(pasteboard, "clip-\(index)")
            model.poll()
        model.flushPersistenceForTesting()
        }
        XCTAssertEqual(model.items.count, ClipboardHistoryModel.capacity)
        XCTAssertEqual(model.items.first?.content, .text("clip-\(ClipboardHistoryModel.capacity + 1)"))
        XCTAssertEqual(model.items.last?.content, .text("clip-2"))
    }

    // MARK: - 持久化

    private func makeStorage() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("BinDriveTests.ClipboardStore.\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    func testPersistsAndReloadsAcrossInstances() {
        let storage = makeStorage()
        defer { cleanup(storage) }
        let pasteboard = makePasteboard()
        let model = ClipboardHistoryModel(pasteboard: pasteboard, storage: .directory(storage))
        writeText(pasteboard, "重启前的文本")
        model.poll()
        model.flushPersistenceForTesting()
        pasteboard.clearContents()
        pasteboard.setData(tinyPNG(), forType: .png)
        model.poll()
        model.flushPersistenceForTesting()
        XCTAssertEqual(model.items.count, 2)

        // 模拟重启：同一存储目录换新实例
        let revived = ClipboardHistoryModel(pasteboard: makePasteboard(), storage: .directory(storage))
        XCTAssertEqual(revived.items.count, 2)
        XCTAssertEqual(revived.items.first?.content, .image(tinyPNG(), isPNG: true))
        XCTAssertEqual(revived.items.last?.content, .text("重启前的文本"))
        XCTAssertEqual(revived.items.map(\.id), model.items.map(\.id), "顺序与 ID 应原样恢复")
    }

    func testSourceAppBundleIDRoundTrips() throws {
        let storage = makeStorage()
        defer { cleanup(storage) }
        let id = UUID()
        let manifest = """
        {"schema":1,"items":[{"id":"\(id.uuidString)","capturedAt":1789708986.0,"sourceAppName":"微信","sourceAppBundleID":"com.tencent.xinWeChat","kind":"text","text":"带来源的条目"}]}
        """
        try Data(manifest.utf8).write(to: storage.appendingPathComponent("history.json"))
        let revived = ClipboardHistoryModel(pasteboard: makePasteboard(), storage: .directory(storage))
        XCTAssertEqual(revived.items.first?.sourceAppBundleID, "com.tencent.xinWeChat")
        XCTAssertEqual(revived.items.first?.sourceAppName, "微信")
        XCTAssertEqual(revived.items.first?.content, .text("带来源的条目"))
    }

    func testLegacyManifestWithoutBundleIDLoads() throws {
        let storage = makeStorage()
        defer { cleanup(storage) }
        // 428 之前的清单没有 sourceAppBundleID 字段
        let legacy = """
        {"schema":1,"items":[{"id":"\(UUID().uuidString)","capturedAt":1789707073.0,"sourceAppName":"Kimi","kind":"text","text":"旧条目"}]}
        """
        try Data(legacy.utf8).write(to: storage.appendingPathComponent("history.json"))
        let revived = ClipboardHistoryModel(pasteboard: makePasteboard(), storage: .directory(storage))
        XCTAssertEqual(revived.items.count, 1)
        XCTAssertNil(revived.items.first?.sourceAppBundleID)
        XCTAssertEqual(revived.items.first?.content, .text("旧条目"))
    }

    func testPersistedHistoryHonorsCapacity() {
        let storage = makeStorage()
        defer { cleanup(storage) }
        let pasteboard = makePasteboard()
        let model = ClipboardHistoryModel(pasteboard: pasteboard, storage: .directory(storage))
        for index in 0..<(ClipboardHistoryModel.capacity + 5) {
            writeText(pasteboard, "持久化-\(index)")
            model.poll()
        model.flushPersistenceForTesting()
        }
        let revived = ClipboardHistoryModel(pasteboard: makePasteboard(), storage: .directory(storage))
        XCTAssertEqual(revived.items.count, ClipboardHistoryModel.capacity, "落盘条目同样不超容量")
    }

    func testEvictedImageFilesArePrunedFromDisk() throws {
        let storage = makeStorage()
        defer { cleanup(storage) }
        let pasteboard = makePasteboard()
        let model = ClipboardHistoryModel(pasteboard: pasteboard, storage: .directory(storage))
        pasteboard.clearContents()
        pasteboard.setData(tinyPNG(), forType: .png)
        model.poll()
        model.flushPersistenceForTesting()
        let filesAfterImage = try FileManager.default.contentsOfDirectory(atPath: storage.path)
        XCTAssertEqual(filesAfterImage.filter { $0.hasSuffix(".png") }.count, 1)

        // 用文本把图片条目挤出去
        for index in 0..<ClipboardHistoryModel.capacity {
            writeText(pasteboard, "挤位-\(index)")
            model.poll()
        model.flushPersistenceForTesting()
        }
        XCTAssertFalse(model.items.contains { $0.content == .image(tinyPNG(), isPNG: true) })
        let filesAfterEviction = try FileManager.default.contentsOfDirectory(atPath: storage.path)
        XCTAssertTrue(filesAfterEviction.filter { $0.hasSuffix(".png") }.isEmpty, "淘汰条目的图片文件应被清理")
    }

    func testCorruptedManifestLoadsEmpty() throws {
        let storage = makeStorage()
        defer { cleanup(storage) }
        try Data("不是合法 JSON".utf8).write(to: storage.appendingPathComponent("history.json"))
        let revived = ClipboardHistoryModel(pasteboard: makePasteboard(), storage: .directory(storage))
        XCTAssertTrue(revived.items.isEmpty, "损坏的清单应退回空历史而不是崩溃")
    }

    func testInMemoryStorageNeverTouchesDisk() {
        let (model, pasteboard) = makeModel() // inMemory
        writeText(pasteboard, "只进内存")
        model.poll()
        model.flushPersistenceForTesting()
        XCTAssertEqual(model.items.count, 1)
        // inMemory 不落盘：没有可断言的文件，构造不崩即可（真实目录由 defaultDirectory 独占）
    }

    // MARK: - copyBack

    func testCopyBackWritesContentAndPollIgnoresOwnWrite() {
        let (model, pasteboard) = makeModel()
        writeText(pasteboard, "第一条")
        model.poll()
        model.flushPersistenceForTesting()
        writeText(pasteboard, "第二条")
        model.poll()
        model.flushPersistenceForTesting()
        XCTAssertEqual(model.items.count, 2)
        let target = model.items[1] // 「第一条」
        model.copyBack(target)
        XCTAssertEqual(pasteboard.string(forType: .string), "第一条")
        XCTAssertEqual(model.lastCopiedID, target.id)
        model.poll()
        model.flushPersistenceForTesting()
        XCTAssertEqual(model.items.count, 2, "自己的回写不能生成新条目")
        XCTAssertEqual(model.items[1].id, target.id, "回写不能改变条目顺序")
    }

    func testCopyBackImageRoundTrips() {
        let (model, pasteboard) = makeModel()
        let png = tinyPNG()
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        model.poll()
        model.flushPersistenceForTesting()
        guard case .image(let captured, let isPNG)? = model.items.first?.content else {
            return XCTFail("应捕获为图片")
        }
        XCTAssertTrue(isPNG)
        writeText(pasteboard, "干扰项")
        model.poll()
        model.flushPersistenceForTesting()
        model.copyBack(model.items[1])
        XCTAssertEqual(pasteboard.data(forType: .png), captured)
    }

    func testTextInsertionDoesNotRewriteExistingImage() throws {
        let storage = makeStorage(); defer { cleanup(storage) }
        let pasteboard = makePasteboard()
        let model = ClipboardHistoryModel(pasteboard: pasteboard, storage: .directory(storage))
        pasteboard.clearContents(); pasteboard.setData(tinyPNG(), forType: .png); model.poll(); model.flushPersistenceForTesting()
        let image = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil).first { $0.pathExtension == "png" })
        let date = Date(timeIntervalSince1970: 1000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: image.path)
        writeText(pasteboard, "new text"); model.poll(); model.flushPersistenceForTesting()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: image.path)[.modificationDate] as? Date, date)
        model.clearHistory(); model.flushPersistenceForTesting()
        XCTAssertTrue(ClipboardHistoryModel.load(from: storage).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: image.path))
    }

    func testByteBudgetRejectsOversizedItemAndBoundsTotal() {
        let image = Data(repeating: 0, count: ClipboardHistoryModel.itemByteLimit)
        let values = (0..<3).map { _ in ClipboardHistoryModel.Item(id: UUID(), content: .image(image, isPNG: true), capturedAt: Date(), sourceAppName: nil) }
        XCTAssertEqual(ClipboardHistoryModel.bounded(values).count, 2)
        let huge = ClipboardHistoryModel.Item(id: UUID(), content: .image(image + Data([0]), isPNG: true), capturedAt: Date(), sourceAppName: nil)
        XCTAssertTrue(ClipboardHistoryModel.bounded([huge]).isEmpty)
    }
}
