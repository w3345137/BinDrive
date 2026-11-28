import XCTest
@testable import BinDrive

@MainActor
final class SearchFeatureSwitchTests: XCTestCase {
    func testClipboardEnabledDefaultsToTrue() {
        XCTAssertTrue(SearchFeature(clipboard: ClipboardHistoryModel(storage: .inMemory)).clipboardEnabled)
    }

    func testSetClipboardEnabledFlipsPanelColumnFlag() {
        let feature = SearchFeature(clipboard: ClipboardHistoryModel(storage: .inMemory))
        feature.setClipboardEnabled(false)
        XCTAssertFalse(feature.clipboardEnabled, "关闭后 ⌘Space 面板右栏应整列消失")
        feature.setClipboardEnabled(true)
        XCTAssertTrue(feature.clipboardEnabled)
    }
}
