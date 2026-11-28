import XCTest
@testable import BinDrive

@MainActor
final class MenuTabVisibilityStoreTests: XCTestCase {
    private func makeStore(suite: String) -> MenuTabVisibilityStore {
        MenuTabVisibilityStore(defaults: UserDefaults(suiteName: suite)!)
    }

    func testAllTabsVisibleByDefault() {
        let store = makeStore(suite: UUID().uuidString)
        XCTAssertEqual(store.visibleSections, MenuSection.allCases.filter { $0 != .clipboard })
    }

    func testHidingTabRemovesItFromVisibleList() {
        let store = makeStore(suite: UUID().uuidString)
        store.setVisible(false, for: .nas)
        XCTAssertFalse(store.isVisible(.nas))
        XCTAssertFalse(store.visibleSections.contains(.nas))
        XCTAssertTrue(store.visibleSections.contains(.home))
    }

    func testHiddenTabsPersistAcrossInstances() {
        let suite = UUID().uuidString
        makeStore(suite: suite).setVisible(false, for: .nas)
        makeStore(suite: suite).setVisible(false, for: .search)
        let reloaded = makeStore(suite: suite)
        XCTAssertFalse(reloaded.isVisible(.nas))
        XCTAssertFalse(reloaded.isVisible(.search))
        XCTAssertTrue(reloaded.isVisible(.timeMachine))
    }

    func testHomeTabCannotBeHidden() {
        let store = makeStore(suite: UUID().uuidString)
        store.setVisible(false, for: .home)
        XCTAssertTrue(store.isVisible(.home))
        XCTAssertFalse(store.hiddenTabs.contains(.home))
    }

    func testFallbackSelectionKeepsVisibleCurrent() {
        let store = makeStore(suite: UUID().uuidString)
        XCTAssertEqual(store.fallbackSelection(for: .nas), .nas)
    }

    func testFallbackSelectionDropsHiddenCurrentToHome() {
        let store = makeStore(suite: UUID().uuidString)
        store.setVisible(false, for: .nas)
        XCTAssertEqual(store.fallbackSelection(for: .nas), .home)
    }

    func testShowingTabAgainRestoresIt() {
        let suite = UUID().uuidString
        let store = makeStore(suite: suite)
        store.setVisible(false, for: .nas)
        store.setVisible(true, for: .nas)
        XCTAssertTrue(store.isVisible(.nas))
        XCTAssertTrue(makeStore(suite: suite).isVisible(.nas))
    }

    func testCorruptEntriesInDefaultsAreIgnored() {
        let suite = UUID().uuidString
        UserDefaults(suiteName: suite)!.set(["不存在的页签", "时间机器"], forKey: "BinDrive.Menu.hiddenTabs")
        let store = makeStore(suite: suite)
        XCTAssertFalse(store.isVisible(.timeMachine))
        XCTAssertEqual(store.hiddenTabs.count, 1, "无法解析的项应被丢弃")
    }

    func testFeatureToggleCallbackFiresOnlyOnActualChange() {
        let store = makeStore(suite: UUID().uuidString)
        var events: [(section: MenuSection, enabled: Bool)] = []
        store.onFeatureToggle = { events.append(($0, $1)) }
        store.setVisible(false, for: .nas)   // 有效关闭
        store.setVisible(false, for: .nas)   // 重复关闭不触发
        store.setVisible(true, for: .nas)    // 有效打开
        store.setVisible(true, for: .nas)    // 重复打开不触发
        store.setVisible(false, for: .home)  // 首页不可关，不触发
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.first?.section, .nas)
        XCTAssertEqual(events.first?.enabled, false)
        XCTAssertEqual(events.last?.section, .nas)
        XCTAssertEqual(events.last?.enabled, true)
    }

    func testClipboardDefaultsVisibleButHasNoTabPage() {
        let store = makeStore(suite: UUID().uuidString)
        XCTAssertFalse(store.isVisible(.clipboard), "公开版首次安装需要主动开启")
        XCTAssertFalse(MenuSection.clipboard.hasTabPage, "剪贴板没有自己的页签")
    }

    func testNewPublicInstallRequiresClipboardOptInButPreservesExistingChoice() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let publicDefault: Set<MenuSection> = [.clipboard]
        XCTAssertTrue(MenuTabVisibilityStore.hiddenTabs(
            defaults: defaults, firstLaunchDefault: publicDefault
        ).contains(.clipboard))

        defaults.set([], forKey: MenuTabVisibilityStore.storageKey)
        XCTAssertFalse(MenuTabVisibilityStore.hiddenTabs(
            defaults: defaults, firstLaunchDefault: publicDefault
        ).contains(.clipboard), "已有用户显式开启的设置不能被首次安装默认值覆盖")
    }

    func testFallbackSelectionNeverReturnsClipboard() {
        let store = makeStore(suite: UUID().uuidString)
        XCTAssertEqual(store.fallbackSelection(for: .clipboard), .home,
                       "剪贴板可见但没有页签，不能作为选中项")
    }

    func testClipboardTogglePersistsAndFiresCallback() {
        let suite = UUID().uuidString
        let store = makeStore(suite: suite)
        store.setVisible(true, for: .clipboard)
        var fired: Bool?
        store.onFeatureToggle = { section, enabled in
            if section == .clipboard { fired = enabled }
        }
        store.setVisible(false, for: .clipboard)
        XCTAssertEqual(fired, false)
        XCTAssertFalse(makeStore(suite: suite).isVisible(.clipboard))
    }
}
