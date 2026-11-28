import XCTest
@testable import BinDrive

final class AgentInterfaceTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "AgentInterfaceTests.\(UUID().uuidString)")!
    }

    // MARK: - 页签别名解析

    func testAgentSectionAcceptsEnglishKeyAndChineseName() {
        XCTAssertEqual(MenuSection.agentSection(for: "nas"), .nas)
        XCTAssertEqual(MenuSection.agentSection(for: "NAS 云盘"), .nas)
        XCTAssertEqual(MenuSection.agentSection(for: "Nas云盘"), .nas)
        XCTAssertEqual(MenuSection.nas.displayTitle, "NAS 云盘")
        XCTAssertEqual(MenuSection.agentSection(for: "input-method"), .inputMethod)
        XCTAssertEqual(MenuSection.agentSection(for: "搜索"), .search)
        XCTAssertEqual(MenuSection.agentSection(for: "剪贴板"), .clipboard)
        XCTAssertNil(MenuSection.agentSection(for: "nonexistent"))
    }

    // MARK: - set-feature

    func testSetFeatureOffHidesTabAndNotifies() {
        let defaults = makeDefaults()
        var posted: [Notification.Name] = []
        let code = AgentInterface.setFeature("nas", "off", defaults: defaults, notify: { posted.append($0) })

        XCTAssertEqual(code, 0)
        XCTAssertTrue(MenuTabVisibilityStore.hiddenTabs(defaults: defaults).contains(.nas))
        XCTAssertEqual(posted, [AgentInterface.defaultsChangedNotification])
    }

    func testSetFeatureOnRestoresTab() {
        let defaults = makeDefaults()
        _ = AgentInterface.setFeature("nas", "off", defaults: defaults, notify: { _ in })
        let code = AgentInterface.setFeature("nas", "on", defaults: defaults, notify: { _ in })

        XCTAssertEqual(code, 0)
        XCTAssertFalse(MenuTabVisibilityStore.hiddenTabs(defaults: defaults).contains(.nas))
    }

    func testSetFeatureRejectsHomeAndBadState() {
        let defaults = makeDefaults()
        XCTAssertEqual(AgentInterface.setFeature("home", "off", defaults: defaults, notify: { _ in }), 2)
        XCTAssertEqual(AgentInterface.setFeature("nas", "maybe", defaults: defaults, notify: { _ in }), 2)
    }

    // MARK: - set-remote-access

    func testSetRemoteAccessWritesDefaultsAndNotifies() {
        let defaults = makeDefaults()
        var posted = 0
        let code = AgentInterface.setRemoteAccess("on", defaults: defaults, notify: { _ in posted += 1 })

        XCTAssertEqual(code, 0)
        XCTAssertTrue(defaults.bool(forKey: AppModel.remoteAccessEnabledDefaultsKey))
        XCTAssertEqual(posted, 1)
        XCTAssertEqual(AgentInterface.setRemoteAccess("invalid", defaults: defaults, notify: { _ in }), 2)
    }

    // MARK: - set-remote-target

    func testSetRemoteTargetValidatesAndWrites() {
        var written: [String] = []
        var posted = 0
        let code = AgentInterface.setRemoteTarget(
            " 100.64.0.10:5001 ",
            write: { written.append($0) },
            notify: { _ in posted += 1 }
        )
        XCTAssertEqual(code, 0)
        XCTAssertEqual(written, ["100.64.0.10:5001"])
        XCTAssertEqual(posted, 1)

        XCTAssertEqual(AgentInterface.setRemoteTarget("no-port", write: { _ in }, notify: { _ in }), 2)
    }

    // MARK: - nextStep 机读指引

    func testRemoteNextStep() {
        XCTAssertEqual(AgentInterface.remoteNextStep(enabled: false, target: "", runtime: nil), "disabled")
        XCTAssertEqual(AgentInterface.remoteNextStep(enabled: true, target: "", runtime: nil), "set-target")
        XCTAssertEqual(AgentInterface.remoteNextStep(enabled: true, target: "h:1", runtime: nil), "wait")
    }

    // MARK: - 外网访问默认值迁移

    func testRemoteAccessDefaultFollowsStoredValueThenPriorState() {
        XCTAssertTrue(AppModel.resolveRemoteAccessEnabled(stored: true, priorStateExists: false))
        XCTAssertFalse(AppModel.resolveRemoteAccessEnabled(stored: false, priorStateExists: true))
        // 未存过值：老用户（已有组网状态）保持开启，新用户默认关闭
        XCTAssertTrue(AppModel.resolveRemoteAccessEnabled(stored: nil, priorStateExists: true))
        XCTAssertFalse(AppModel.resolveRemoteAccessEnabled(stored: nil, priorStateExists: false))
    }

    // MARK: - tailnet 地址规整

    func testNormalizedTailscaleTarget() {
        XCTAssertEqual(AppModel.normalizedTailscaleTarget("100.64.0.10:5001"), "100.64.0.10:5001")
        XCTAssertEqual(AppModel.normalizedTailscaleTarget("  nas.ts.net:5001 \n"), "nas.ts.net:5001")
        XCTAssertNil(AppModel.normalizedTailscaleTarget("no-port"))
        XCTAssertNil(AppModel.normalizedTailscaleTarget(":5001"))
        XCTAssertNil(AppModel.normalizedTailscaleTarget("host:"))
        XCTAssertNil(AppModel.normalizedTailscaleTarget("https://nas:5001"))
        XCTAssertNil(AppModel.normalizedTailscaleTarget("has space:5001"))
    }

    // MARK: - 功能开关外部重读

    @MainActor
    func testVisibilityStoreReloadAppliesOnlyDiffs() {
        let defaults = makeDefaults()
        let store = MenuTabVisibilityStore(defaults: defaults)
        var events: [(MenuSection, Bool)] = []
        store.onFeatureToggle = { events.append(($0, $1)) }

        defaults.set(store.hiddenTabs.union([.nas]).map(\.rawValue), forKey: MenuTabVisibilityStore.storageKey)
        store.reloadFromDefaults()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.0, .nas)
        XCTAssertEqual(events.first?.1, false)

        // 无变化时不触发任何联动
        events.removeAll()
        store.reloadFromDefaults()
        XCTAssertTrue(events.isEmpty)
    }

    // MARK: - 状态快照

    @MainActor
    func testStatusReportShape() {
        let snapshot = AgentInterface.StatusSnapshot(
            bundleIdentifier: "com.example.bindrive", version: "1.0", build: "450",
            menuAppRunning: true, accessibility: true, fullDiskAccess: false,
            spotlightOccupiesCmdSpace: false, remoteAccessEnabled: true,
            target: "nas.example:5001", runtime: nil, nasConfigured: true, clipboardCount: 3
        )
        let report = AgentInterface.statusReport(defaults: makeDefaults(), snapshot: snapshot)
        XCTAssertEqual(report["schema"] as? Int, 1)
        let permissions = report["permissions"] as? [String: Any]
        XCTAssertEqual(permissions?["accessibility"] as? Bool, true)
        XCTAssertEqual(permissions?["fullDiskAccess"] as? Bool, false)
        XCTAssertEqual(permissions?["fullDiskAccessSource"] as? String, "injectedSnapshot")
        let features = report["features"] as? [String: Bool]
        XCTAssertEqual(features?["nas"], true)
        let remoteAccess = report["remoteAccess"] as? [String: Any]
        XCTAssertEqual(remoteAccess?["target"] as? String, "nas.example:5001")
        XCTAssertEqual(remoteAccess?["nextStep"] as? String, "wait")
        XCTAssertNotNil(report["inputMethod"])
        let clipboard = report["clipboard"] as? [String: Any]
        XCTAssertEqual(clipboard?["itemCount"] as? Int, 3)
    }

    @MainActor
    func testStatusReportDoesNotGuessMenuAppFullDiskAccessFromHelper() {
        let snapshot = AgentInterface.StatusSnapshot(
            bundleIdentifier: "com.workbuddy.bindrive", version: "1.0", build: "450",
            menuAppRunning: true, accessibility: true, fullDiskAccess: nil,
            spotlightOccupiesCmdSpace: false, remoteAccessEnabled: false,
            target: "", runtime: nil, nasConfigured: false, clipboardCount: 0
        )
        let report = AgentInterface.statusReport(defaults: makeDefaults(), snapshot: snapshot)
        let permissions = report["permissions"] as? [String: Any]
        XCTAssertTrue(permissions?["fullDiskAccess"] is NSNull)
        XCTAssertEqual(permissions?["fullDiskAccessSource"] as? String, "unavailableInHelperProcess")
    }
}
