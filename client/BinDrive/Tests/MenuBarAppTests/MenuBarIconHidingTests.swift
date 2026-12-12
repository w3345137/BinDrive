import XCTest
import AppKit
import CoreGraphics
@testable import BinDrive

final class MenuBarIconHidingTests: XCTestCase {
    func testUnreadCountAndDescriptionCannotChangePersistentIdentity() {
        for title in ["", " 1", " 99+", "微信"] {
            XCTAssertEqual(MenuBarIconHidingModel.stableMenuIdentity(bundleID:"com.tencent.xinWeChat", identifier:"", title:title, description:"动态说明", index:0), "com.tencent.xinWeChat|item-0")
        }
        XCTAssertEqual(MenuBarIconHidingModel.stableMenuIdentity(bundleID:"example", identifier:"stable", title:"1", description:"", index:0), "example|stable")
    }

    func testPhysicalWindowDuplicatesPreserveConfiguredIdentityWithoutMergingDistinctItems() {
        func icon(_ id: String, pid: Int32 = 619, window: UInt32) -> ManagedMenuBarIcon {
            ManagedMenuBarIcon(id:id, ownerPID:pid, bundleIdentifier:"com.tencent.xinWeChat",
                applicationName:"WeChat", itemName:id, frame:CGRect(x:-4414,y:0,width:54,height:33),
                windowID:window, windowTitle:"", mode:id == "saved" ? .drawer : .visible)
        }
        let fresh = icon("unread-label",window:99), saved = icon("saved",window:99)
        for candidates in [[fresh,saved],[saved,fresh]] {
            let result = MenuBarIconHidingModel.canonicalMenuIcons(candidates,modes:["saved":.drawer])
            XCTAssertEqual(result.map(\.id),["saved"])
            XCTAssertEqual(result.first?.mode,.drawer)
        }
        let distinct = MenuBarIconHidingModel.canonicalMenuIcons([saved,icon("second",window:100),icon("other-pid",pid:620,window:99)],modes:["saved":.drawer])
        XCTAssertEqual(distinct.count,3)
    }

    @MainActor
    func testAlreadyHiddenReconciliationNeverRevealsOrRecreatesAnchor() async throws {
        let host = FakeHiddenAnchorHost(length: 10_000)
        let controller = MenuBarHiddenAnchorController(host: host)
        for _ in 0..<100 { controller.configure(hasPermanentItems: false) }
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(host.length, 10_000)
        XCTAssertEqual(host.writes, [])
        XCTAssertEqual(host.ensureCount, 0)
        XCTAssertEqual(host.removeCount, 0)
    }

    @MainActor
    func testRepeatedCollapseDoesNotRestartPendingAlignmentOrExposeIcons() async throws {
        let host = FakeHiddenAnchorHost(length: 18)
        let controller = MenuBarHiddenAnchorController(host: host)
        // Continuous notifications must not starve the original collapse task.
        for _ in 0..<12 {
            controller.collapse()
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(host.writes, [10_000])
        XCTAssertTrue(controller.isCollapsed)
    }

    @MainActor
    func testExplicitRevealCancelsPendingCollapseUntilInteractionFinishes() async throws {
        let host = FakeHiddenAnchorHost(length: 18)
        let controller = MenuBarHiddenAnchorController(host: host)
        controller.collapse()
        controller.prepare()
        try await Task.sleep(for: .milliseconds(170))
        XCTAssertEqual(host.length, 18)
        XCTAssertEqual(host.writes, [])
        controller.collapse()
        try await Task.sleep(for: .milliseconds(170))
        XCTAssertEqual(host.writes, [10_000])
        controller.prepare()
        controller.prepare()
        XCTAssertEqual(host.writes, [10_000, 18])
    }

    @MainActor
    func testRemoveCancelsCollapseAndCannotRecreateAnAnchorAfterShutdown() async throws {
        let host = FakeHiddenAnchorHost(length: 18)
        let controller = MenuBarHiddenAnchorController(host: host)
        controller.collapse()
        controller.remove()
        try await Task.sleep(for: .milliseconds(170))
        XCTAssertNil(host.length)
        XCTAssertEqual(host.writes, [])
        XCTAssertEqual(host.ensureCount, 1)
    }

    @MainActor
    func testUnalignedBoundaryDoesNotHideMainItemAndCanRetryAfterTimeout() async throws {
        let host = FakeHiddenAnchorHost(length: 18)
        host.boundary = CGRect(x: 624, y: 0, width: 18, height: 24)
        let controller = MenuBarHiddenAnchorController(host: host)
        controller.collapse()
        try await Task.sleep(for: .milliseconds(1000))
        XCTAssertEqual(host.writes, [])
        host.boundary = CGRect(x: 582, y: 0, width: 18, height: 24)
        controller.collapse()
        try await Task.sleep(for: .milliseconds(170))
        XCTAssertEqual(host.writes, [10_000])
    }

    @MainActor
    func testMainWindowBecomingAvailableDuringStartupCompletesCollapse() async throws {
        let host = FakeHiddenAnchorHost(length: nil)
        host.canCreate = false
        let controller = MenuBarHiddenAnchorController(host: host)
        controller.collapse()
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertFalse(controller.isPresent)
        host.canCreate = true
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(controller.isCollapsed)
        XCTAssertEqual(host.writes, [10_000])
    }

    func testBoundaryRepairRejectsTransientOverlapAndDifferentScreenRows() {
        let main = CGRect(x: 600, y: 0, width: 24, height: 24)
        XCTAssertTrue(MenuBarIconHidingModel.requiresBoundaryRepair(main: main,
            peer: CGRect(x: 570, y: 0, width: 24, height: 24)))
        XCTAssertFalse(MenuBarIconHidingModel.requiresBoundaryRepair(main: main,
            peer: CGRect(x: 599, y: 0, width: 24, height: 24)))
        XCTAssertFalse(MenuBarIconHidingModel.requiresBoundaryRepair(main: main,
            peer: CGRect(x: 570, y: 10, width: 24, height: 24)))
        XCTAssertFalse(MenuBarIconHidingModel.requiresBoundaryRepair(main: .zero,
            peer: CGRect(x: -24, y: 0, width: 24, height: 24)))
    }

    func testSpacerCannotCollapseToRightOfMainEntryOrBeforeAlignment() {
        let main = CGRect(x: 600, y: 0, width: 24, height: 24)
        XCTAssertTrue(MenuBarHiddenAnchorController.canCollapse(main: main,
            boundary: CGRect(x: 582, y: 0, width: 18, height: 24)))
        XCTAssertFalse(MenuBarHiddenAnchorController.canCollapse(main: main,
            boundary: CGRect(x: 624, y: 0, width: 18, height: 24)))
        XCTAssertFalse(MenuBarHiddenAnchorController.canCollapse(main: main,
            boundary: CGRect(x: 400, y: 0, width: 18, height: 24)))
        XCTAssertFalse(MenuBarHiddenAnchorController.canCollapse(main: main,
            boundary: CGRect(x: 582, y: 100, width: 18, height: 24)))
        XCTAssertFalse(MenuBarHiddenAnchorController.canCollapse(main: main,
            boundary: .zero))
    }

    func testInputStatusIdentityDoesNotChangeWithLanguageOrInputMethod() {
        for title in ["搜狗拼音", "ABC", "中", "英", ""] {
            XCTAssertEqual(MenuBarIconHidingModel.stableMenuIdentity(bundleID: "com.apple.TextInputMenuAgent", identifier: "", title: title, description: "", index: 0), "com.apple.TextInputMenuAgent|input-source-status")
        }
        let canonical = "com.apple.TextInputMenuAgent|input-source-status"
        let old = "com.apple.TextInputMenuAgent|搜狗拼音"
        let migration = MenuBarIconHidingModel.migratingStaleModes([canonical: .visible, old: .alwaysHidden], liveIDsByBundle: ["com.apple.TextInputMenuAgent": [canonical]])
        XCTAssertEqual(migration.modes[canonical], .visible)
        XCTAssertNil(migration.modes[old])
        XCTAssertTrue(migration.removedKeys.contains(old))
    }

    func testAllVisibleModesDoNotActivateHiddenSections() {
        let modes = [
            "one": MenuBarIconMode.visible,
            "two": MenuBarIconMode.visible,
        ]

        XCTAssertFalse(MenuBarIconHidingModel.hasHiddenItems(in: modes))
    }

    func testDrawerOrPermanentModeActivatesHiddenSections() {
        XCTAssertTrue(MenuBarIconHidingModel.hasHiddenItems(in: ["one": .drawer]))
        XCTAssertTrue(MenuBarIconHidingModel.hasHiddenItems(in: ["one": .alwaysHidden]))
    }

    func testDisplayOrderKeepsVisibleFirstThenDrawer() {
        XCTAssertEqual(MenuBarIconMode.displayOrder, [.visible, .drawer])
        XCTAssertEqual(MenuBarIconMode.alwaysHidden.normalized, .drawer)
        XCTAssertEqual(MenuBarIconMode.visible.normalized, .visible)
        XCTAssertTrue(MenuBarIconMode.alwaysHidden.isHidden)
        XCTAssertTrue(MenuBarIconMode.drawer.isHidden)
        XCTAssertFalse(MenuBarIconMode.visible.isHidden)
    }

    func testHiddenZoneRequiresOffScreenFrame() {
        let screens = [CGRect(x: 0, y: 0, width: 1280, height: 832)]

        XCTAssertTrue(MenuBarIconHidingModel.isInHiddenZone(
            CGRect(x: -4_400, y: 0, width: 38, height: 24),
            screens: screens
        ))
        XCTAssertTrue(MenuBarIconHidingModel.isInHiddenZone(
            CGRect(x: -20, y: 0, width: 18, height: 24),
            screens: screens
        ))
        XCTAssertFalse(MenuBarIconHidingModel.isInHiddenZone(
            CGRect(x: 320, y: 0, width: 38, height: 24),
            screens: screens
        ))
        XCTAssertFalse(MenuBarIconHidingModel.isInHiddenZone(
            CGRect(x: 1_166, y: 0, width: 38, height: 24),
            screens: screens
        ))
    }

    func testHiddenZoneAllowsItemOnAnyScreen() {
        let screens = [
            CGRect(x: 0, y: 0, width: 1280, height: 832),
            CGRect(x: -1_920, y: 0, width: 1_920, height: 1_080),
        ]

        XCTAssertFalse(MenuBarIconHidingModel.isInHiddenZone(
            CGRect(x: -300, y: 0, width: 38, height: 24),
            screens: screens
        ))
        XCTAssertTrue(MenuBarIconHidingModel.isInHiddenZone(
            CGRect(x: -4_400, y: 0, width: 38, height: 24),
            screens: screens
        ))
    }

    func testPreferredPositionBandsPreserveSectionOrder() {
        let visible = MenuBarPositionBands.targetPosition(
            for: .visible,
            identifier: "com.example.visible|Item-0",
            originalPosition: 420
        )
        let drawer = MenuBarPositionBands.targetPosition(
            for: .drawer,
            identifier: "com.example.drawer|Item-0",
            originalPosition: 420
        )
        let permanent = MenuBarPositionBands.targetPosition(
            for: .alwaysHidden,
            identifier: "com.example.permanent|Item-0",
            originalPosition: 420
        )

        XCTAssertEqual(visible, 420)
        XCTAssertLessThan(visible, MenuBarPositionBands.drawerBoundary)
        XCTAssertGreaterThan(drawer, MenuBarPositionBands.drawerBoundary)
        XCTAssertLessThan(drawer, MenuBarPositionBands.permanentBoundary)
        // 两态归并：遗留 alwaysHidden 也写回收纳带，不再进永久隐藏带
        XCTAssertGreaterThan(permanent, MenuBarPositionBands.drawerBoundary)
        XCTAssertLessThan(permanent, MenuBarPositionBands.permanentBoundary)
    }

    func testVisiblePositionFallsBackWhenLegacyValueBelongsToHiddenBand() {
        let restored = MenuBarPositionBands.targetPosition(
            for: .visible,
            identifier: "com.example.legacy|Item-0",
            originalPosition: 25_000
        )

        XCTAssertGreaterThanOrEqual(restored, 250)
        XCTAssertLessThan(restored, MenuBarPositionBands.drawerBoundary)
    }

    func testVisibleRelaunchCannotRestoreToLeftOfLiveBoundary() {
        XCTAssertEqual(MenuBarPositionBands.targetPosition(for: .visible,
            identifier: "legacy", originalPosition: 700, visibleBoundaryPosition: 450), 0)
        XCTAssertEqual(MenuBarPositionBands.targetPosition(for: .visible,
            identifier: "current", originalPosition: 200, visibleBoundaryPosition: 450), 200)
    }

    func testPreferredPositionKeyUsesWindowAutosaveName() {
        let domain: [String: Any] = [
            "NSStatusItem Preferred Position Item-0": 418,
            "NSStatusItem Preferred Position Item-1": 900,
        ]

        XCTAssertEqual(
            MenuBarPositionBands.preferredPositionKey(
                windowTitle: "Item-0",
                domain: domain,
                expectedPosition: 420
            ),
            "NSStatusItem Preferred Position Item-0"
        )
    }

    func testPreferredPositionKeyFallsBackToClosestRuntimeCoordinate() {
        let domain: [String: Any] = [
            "NSStatusItem Preferred Position Alpha": 150,
            "NSStatusItem Preferred Position Beta": 462,
        ]

        XCTAssertEqual(
            MenuBarPositionBands.preferredPositionKey(
                windowTitle: "",
                domain: domain,
                expectedPosition: 460
            ),
            "NSStatusItem Preferred Position Beta"
        )
    }

    // MARK: - 过期身份迁移

    func testStaleIdentitiesMigrateToSingleLiveItem() {
        // 微信在偏好里积累的三条僵尸身份合并到唯一存活图标上。
        let modes: [String: MenuBarIconMode] = [
            "com.tencent.xinWeChat| 1": .alwaysHidden,
            "com.tencent.xinWeChat| 2": .alwaysHidden,
            "com.tencent.xinWeChat|item-0": .alwaysHidden,
            "com.example.other|Item-0": .drawer,
        ]
        let migration = MenuBarIconHidingModel.migratingStaleModes(
            modes,
            liveIDsByBundle: [
                "com.tencent.xinWeChat": ["com.tencent.xinWeChat|Item-0"],
                "com.example.other": ["com.example.other|Item-0"],
            ],
            confirmedAliases: ["com.tencent.xinWeChat|item-0": "com.tencent.xinWeChat|Item-0"]
        )

        XCTAssertEqual(migration.modes["com.tencent.xinWeChat|Item-0"], .alwaysHidden)
        XCTAssertEqual(migration.modes.count, 5)
        XCTAssertTrue(migration.removedKeys.isEmpty)
        XCTAssertEqual(migration.modes["com.example.other|Item-0"], .drawer)
    }

    func testUnconfirmedIdentityChangePreservesAllSavedModes() {
        let modes: [String: MenuBarIconMode] = [
            "com.tencent.cscec|3": .alwaysHidden,
            "com.tencent.cscec|8": .visible,
        ]
        let migration = MenuBarIconHidingModel.migratingStaleModes(
            modes,
            liveIDsByBundle: ["com.tencent.cscec": ["com.tencent.cscec|item-9"]]
        )

        XCTAssertEqual(migration.modes, modes)
        XCTAssertTrue(migration.removedKeys.isEmpty)
    }

    func testStaleMigrationKeepsLiveItemsOwnClassification() {
        let modes: [String: MenuBarIconMode] = [
            "com.example.app|Item-0": .drawer,
            "com.example.app|legacy": .alwaysHidden,
        ]
        let migration = MenuBarIconHidingModel.migratingStaleModes(
            modes,
            liveIDsByBundle: ["com.example.app": ["com.example.app|Item-0"]]
        )

        XCTAssertEqual(migration.modes["com.example.app|Item-0"], .drawer)
        XCTAssertEqual(migration.modes.count, 2)
        XCTAssertTrue(migration.removedKeys.isEmpty)
        XCTAssertTrue(migration.preferenceRemap.isEmpty)
    }

    func testStaleMigrationSkipsAppsWithMultipleLiveItems() {
        let modes: [String: MenuBarIconMode] = [
            "com.example.multi|a": .drawer,
            "com.example.multi|b": .alwaysHidden,
        ]
        let migration = MenuBarIconHidingModel.migratingStaleModes(
            modes,
            liveIDsByBundle: ["com.example.multi": ["com.example.multi|a", "com.example.multi|c"]]
        )

        XCTAssertEqual(migration.modes, modes)
        XCTAssertTrue(migration.removedKeys.isEmpty)
    }

    func testStaleMigrationRemapsPreferenceRecordKey() {
        let modes: [String: MenuBarIconMode] = [
            "com.tencent.xinWeChat| 1": .alwaysHidden,
            "com.tencent.xinWeChat|item-0": .drawer,
        ]
        let migration = MenuBarIconHidingModel.migratingStaleModes(
            modes,
            liveIDsByBundle: ["com.tencent.xinWeChat": ["com.tencent.xinWeChat|Item-0"]],
            confirmedAliases: ["com.tencent.xinWeChat| 1": "com.tencent.xinWeChat|Item-0"]
        )

        let remapped = migration.preferenceRemap.first { $0.value == "com.tencent.xinWeChat|Item-0" }
        XCTAssertNotNil(remapped)
        if let remapped {
            XCTAssertEqual(modes[remapped.key], .alwaysHidden)
        }
    }

    func testTemporaryMissingControlCenterItemKeepsItsClassification() {
        let modes: [String: MenuBarIconMode] = [
            "com.apple.controlcenter|focus": .drawer,
            "com.apple.controlcenter|user": .alwaysHidden,
        ]
        let migration = MenuBarIconHidingModel.migratingStaleModes(
            modes, liveIDsByBundle: ["com.apple.controlcenter": ["com.apple.controlcenter|focus"]]
        )
        XCTAssertEqual(migration.modes, modes)
        XCTAssertTrue(migration.removedKeys.isEmpty)
    }

    func testConfirmedSingleAliasCopiesModeWithoutDeletingOriginal() {
        let migration = MenuBarIconHidingModel.migratingStaleModes(
            ["app|old": .drawer], liveIDsByBundle: ["app": ["app|new"]],
            confirmedAliases: ["app|old": "app|new"]
        )
        XCTAssertEqual(migration.modes, ["app|old": .drawer, "app|new": .drawer])
    }

    @MainActor
    func testDragTimeoutAlwaysReleases() async {
        var events: [String] = []
        do {
            try await MenuBarDragTransaction.perform {
                events.append("down")
            } release: {
                throw MenuBarEventRelay.RelayError.timedOut
            } cleanup: {
                events.append("cleanup-up")
            }
            XCTFail("Expected timeout")
        } catch {}
        XCTAssertEqual(events, ["down", "cleanup-up"])
    }

    @MainActor
    func testCancelledPressAlwaysReleases() async {
        var released = false
        do {
            try await MenuBarDragTransaction.perform {
                throw CancellationError()
            } release: {
                XCTFail("Normal release must not run after failed press")
            } cleanup: {
                released = true
            }
            XCTFail("Expected cancellation")
        } catch {}
        XCTAssertTrue(released)
    }

    @MainActor
    func testSuccessfulDragDoesNotDuplicateRelease() async throws {
        var events: [String] = []
        try await MenuBarDragTransaction.perform {
            events.append("down")
        } release: {
            events.append("up")
        } cleanup: {
            events.append("unexpected-up")
        }
        XCTAssertEqual(events, ["down", "up"])
    }

    // MARK: - 用户顺序（Bartender 式拖拽排序）

    private func makeIcon(_ id: String, mode: MenuBarIconMode = .visible, minX: CGFloat = 0,
                          windowID: CGWindowID? = nil) -> ManagedMenuBarIcon {
        ManagedMenuBarIcon(
            id: id,
            ownerPID: 1,
            bundleIdentifier: id.components(separatedBy: "|").first ?? id,
            applicationName: id,
            itemName: id,
            frame: CGRect(x: minX, y: 0, width: 24, height: 24),
            windowID: windowID,
            windowTitle: "",
            mode: mode
        )
    }

    func testSeededOrderFollowsZonesThenPhysicalPosition() {
        let icons = [
            makeIcon("b", minX: 300),
            makeIcon("a", minX: 100),
            makeIcon("d", mode: .drawer, minX: -2_000),
            makeIcon("c", minX: 200),
        ]
        let order = MenuBarIconHidingModel.seededOrder(icons: icons, modes: ["d": .drawer])
        XCTAssertEqual(order, ["a", "c", "b", "d"])
    }

    func testApplyingReorderWithinSameZoneAdjustsIndex() {
        let (order, modes) = MenuBarIconHidingModel.applyingReorder(
            order: ["a", "b", "c", "d"], modes: [:],
            iconID: "a", toZone: .visible, rawIndex: 3
        )
        XCTAssertEqual(order, ["b", "c", "a", "d"])
        XCTAssertEqual(modes["a"], .visible)
    }

    func testApplyingReorderAcrossZonesMovesToZoneFront() {
        let (order, modes) = MenuBarIconHidingModel.applyingReorder(
            order: ["a", "b", "c"], modes: ["c": .drawer],
            iconID: "a", toZone: .drawer, rawIndex: 0
        )
        XCTAssertEqual(modes["a"], .drawer)
        XCTAssertEqual(order, ["b", "a", "c"])
    }

    func testApplyingReorderToEmptyZoneKeepsZoneContiguous() {
        // 遗留 alwaysHidden 目标区归并为 drawer，写入的即是归并后的值
        let (order, modes) = MenuBarIconHidingModel.applyingReorder(
            order: ["a", "b"], modes: [:],
            iconID: "b", toZone: .alwaysHidden, rawIndex: 0
        )
        XCTAssertEqual(modes["b"], .drawer)
        XCTAssertEqual(order, ["a", "b"])
    }

    func testApplyingReorderCountsOnlyDisplayedIcons() {
        // 顺序表里夹着未运行应用的条目；面板只画 a、b、c，下标也只数这三个。
        let order = ["gone1", "a", "gone2", "gone3", "b", "c", "gone4"]
        let (moved, _) = MenuBarIconHidingModel.applyingReorder(
            order: order, modes: [:], iconID: "c", toZone: .visible, rawIndex: 0,
            displayedIDs: ["a", "b", "c"]
        )
        XCTAssertEqual(moved.filter { ["a", "b", "c"].contains($0) }, ["c", "a", "b"])
        XCTAssertEqual(moved.filter { $0.hasPrefix("gone") }, ["gone1", "gone2", "gone3", "gone4"])

        let (toEnd, _) = MenuBarIconHidingModel.applyingReorder(
            order: order, modes: [:], iconID: "a", toZone: .visible, rawIndex: 3,
            displayedIDs: ["a", "b", "c"]
        )
        XCTAssertEqual(toEnd.filter { ["a", "b", "c"].contains($0) }, ["b", "c", "a"])
    }

    func testApplyingReorderIgnoresAbsentEntriesWhenDroppedBackHome() {
        let order = ["a", "gone", "b"]
        for rawIndex in [1, 2] {
            let (same, _) = MenuBarIconHidingModel.applyingReorder(
                order: order, modes: [:], iconID: "b", toZone: .visible, rawIndex: rawIndex,
                displayedIDs: ["a", "b"]
            )
            XCTAssertEqual(same, order)
        }
    }

    func testApplyingReorderAcrossZonesUsesDisplayedNeighbors() {
        let (order, modes) = MenuBarIconHidingModel.applyingReorder(
            order: ["a", "b", "goneDrawer", "x", "y"],
            modes: ["goneDrawer": .drawer, "x": .drawer, "y": .drawer],
            iconID: "a", toZone: .drawer, rawIndex: 1, displayedIDs: ["a", "b", "x", "y"]
        )
        XCTAssertEqual(modes["a"], .drawer)
        XCTAssertEqual(order, ["b", "goneDrawer", "x", "a", "y"])
    }

    func testVisibleOrderFollowsPhysicalMenuBar() {
        // 物理顺序 c(849) s(889) t(930)；顺序表仍是旧的 s、c、t，中间夹着不在场条目和隐藏项。
        let icons = [
            makeIcon("s", minX: 889, windowID: 1), makeIcon("c", minX: 849, windowID: 2),
            makeIcon("t", minX: 930, windowID: 3), makeIcon("h", mode: .drawer, minX: -4_000, windowID: 4),
        ]
        let aligned = MenuBarIconHidingModel.aligningVisibleOrder(
            order: ["gone", "s", "c", "other", "t", "h"], modes: ["h": .drawer],
            icons: icons, isOffScreen: { $0.minX < 0 }
        )
        XCTAssertEqual(aligned, ["gone", "c", "s", "other", "t", "h"])
    }

    func testVisibleOrderLeavesStrandedAndWindowlessIconsInPlace() {
        // 分类为可见但被甩到屏外、或窗口暂时读不到的图标位置未知，不能参与重排。
        let icons = [
            makeIcon("a", minX: 300, windowID: 1), makeIcon("stranded", minX: -4_500, windowID: 2),
            makeIcon("unknown", minX: 100), makeIcon("b", minX: 200, windowID: 3),
        ]
        let aligned = MenuBarIconHidingModel.aligningVisibleOrder(
            order: ["a", "stranded", "unknown", "b"], modes: [:], icons: icons, isOffScreen: { $0.minX < 0 }
        )
        XCTAssertEqual(aligned, ["b", "stranded", "unknown", "a"])
    }

    func testPruningKeepsClassifiedAndPresentEntries() {
        let pruned = MenuBarIconHidingModel.pruningUnclassifiedAbsentIDs(
            order: ["app|同步 39%", "present", "app|同步 40%", "hiddenAbsent", "shownAbsent"],
            modes: ["hiddenAbsent": .drawer, "shownAbsent": .visible], presentIDs: ["present"]
        )
        XCTAssertEqual(pruned, ["present", "hiddenAbsent", "shownAbsent"])
    }

    func testApplyingReorderSamePositionKeepsOrder() {
        let (order, _) = MenuBarIconHidingModel.applyingReorder(
            order: ["a", "b", "c"], modes: [:],
            iconID: "b", toZone: .visible, rawIndex: 1
        )
        XCTAssertEqual(order, ["a", "b", "c"])
    }

    func testApplyingReorderPreservesAllEntries() {
        // d 的遗留 alwaysHidden 归并进 drawer 区；c 拖入该区排在 d 之后
        let (order, modes) = MenuBarIconHidingModel.applyingReorder(
            order: ["a", "b", "c", "d"], modes: ["d": .alwaysHidden],
            iconID: "c", toZone: .alwaysHidden, rawIndex: 1
        )
        XCTAssertEqual(order, ["a", "b", "d", "c"])
        XCTAssertEqual(Set(order), ["a", "b", "c", "d"])
        XCTAssertEqual(modes["c"], .drawer)
        XCTAssertEqual(modes["d"], .alwaysHidden)
    }

    func testIndexBasedVisiblePositionsDecreaseStrictlyAndRespectBoundary() {
        let boundary = 500.0
        var positions: [Double] = []
        for index in 0..<6 {
            positions.append(MenuBarPositionBands.targetPosition(
                for: .visible, identifier: "app|\(index)", originalPosition: nil,
                visibleBoundaryPosition: boundary, orderIndex: index, orderCount: 6))
        }
        for (index, position) in positions.enumerated() {
            XCTAssertLessThan(position, boundary)
            XCTAssertGreaterThanOrEqual(position, 1)
            if index > 0 { XCTAssertLessThan(position, positions[index - 1]) }
        }
    }

    func testIndexBasedVisiblePositionsClampForCrowdedZone() {
        let last = MenuBarPositionBands.targetPosition(
            for: .visible, identifier: "app|last", originalPosition: nil,
            visibleBoundaryPosition: 120, orderIndex: 19, orderCount: 20)
        XCTAssertGreaterThanOrEqual(last, 1)
        XCTAssertLessThan(last, 120)
    }

    func testIndexBasedDrawerPositionsStayInsideBand() {
        for index in 0..<5 {
            let position = MenuBarPositionBands.targetPosition(
                for: .drawer, identifier: "app|\(index)", originalPosition: nil,
                orderIndex: index, orderCount: 5)
            XCTAssertGreaterThan(position, MenuBarPositionBands.drawerBoundary)
            XCTAssertLessThan(position, MenuBarPositionBands.permanentBoundary)
        }
    }

    func testIndexBasedAlwaysHiddenPositionsInheritDrawerBand() {
        // 两态归并：alwaysHidden 的按序位置同样落在收纳带内
        for index in 0..<5 {
            let position = MenuBarPositionBands.targetPosition(
                for: .alwaysHidden, identifier: "app|\(index)", originalPosition: nil,
                orderIndex: index, orderCount: 5)
            XCTAssertGreaterThan(position, MenuBarPositionBands.drawerBoundary)
            XCTAssertLessThan(position, MenuBarPositionBands.permanentBoundary)
        }
    }

    func testLegacyPositionsUnchangedWithoutOrderIndex() {
        XCTAssertEqual(MenuBarPositionBands.targetPosition(
            for: .visible, identifier: "legacy", originalPosition: 700, visibleBoundaryPosition: 450), 0)
        let drawer = MenuBarPositionBands.targetPosition(
            for: .drawer, identifier: "app|x", originalPosition: nil)
        XCTAssertGreaterThan(drawer, MenuBarPositionBands.drawerBoundary)
        XCTAssertLessThan(drawer, MenuBarPositionBands.permanentBoundary)
    }

    func testOrderPositionsReflectZoneSequence() {
        let positions = MenuBarIconHidingModel.orderPositions(
            order: ["a", "b", "c", "d"], modes: ["c": .drawer, "d": .drawer])
        XCTAssertEqual(positions["a"]?.index, 0)
        XCTAssertEqual(positions["b"]?.index, 1)
        XCTAssertEqual(positions["a"]?.count, 2)
        XCTAssertEqual(positions["c"]?.index, 0)
        XCTAssertEqual(positions["d"]?.index, 1)
        XCTAssertEqual(positions["d"]?.count, 2)
    }

    func testInsertionIndexPlacesNewVisibleIconByPhysicalPosition() {
        let icons = [makeIcon("a", minX: 100), makeIcon("b", minX: 300), makeIcon("new", minX: 200)]
        let index = MenuBarIconHidingModel.insertionIndex(
            in: ["a", "b"], modes: [:], icons: icons, for: icons[2])
        XCTAssertEqual(index, 1)
    }

    func testInsertionIndexAppendsHiddenIconToZoneEnd() {
        let hidden = makeIcon("h", mode: .drawer)
        let modes: [String: MenuBarIconMode] = ["h": .drawer, "d": .drawer]
        let index = MenuBarIconHidingModel.insertionIndex(
            in: ["a", "d"], modes: modes, icons: [makeIcon("a"), hidden], for: hidden)
        XCTAssertEqual(index, 2)
    }

    func testInsertionIndexIntoEmptyZoneStaysAfterEarlierZones() {
        let icon = makeIcon("x")
        let modes: [String: MenuBarIconMode] = ["x": .alwaysHidden, "d": .drawer]
        let index = MenuBarIconHidingModel.insertionIndex(
            in: ["a", "d"], modes: modes, icons: [icon], for: icon)
        XCTAssertEqual(index, 2)
    }

    func testInsertionIndexForVisibleIconGoesBeforeHiddenZones() {
        let icon = makeIcon("v", minX: 50)
        let index = MenuBarIconHidingModel.insertionIndex(
            in: ["d"], modes: ["d": .drawer], icons: [icon], for: icon)
        XCTAssertEqual(index, 0)
    }

    // MARK: - 自定义 autosaveName 与拖放抗抖动恢复

    func testPreferredPositionKeyPrefersCustomAutosaveNameOverSyntheticItemZero() {
        // 干净域：只有自定义 autosaveName，窗口标题是 Item-0 时绝不能造假 Item-0 键。
        let cleanKimi: [String: Any] = [
            "NSStatusItem Preferred Position KimiCU.StatusItem": 387.0,
        ]
        XCTAssertEqual(
            MenuBarPositionBands.preferredPositionKey(
                windowTitle: "Item-0",
                domain: cleanKimi,
                expectedPosition: 617,
                appItemCount: 1
            ),
            "NSStatusItem Preferred Position KimiCU.StatusItem"
        )

        // 被旧版污染过的域：同时存在 Item-0 和单自定义键，哪怕图标刚移出屏外（expectedPosition == 0）也选自定义键。
        let pollutedTinyCal: [String: Any] = [
            "NSStatusItem Preferred Position Item-0": 120.0,
            "NSStatusItem Preferred Position TinyCalX": 196.0,
        ]
        XCTAssertEqual(
            MenuBarPositionBands.preferredPositionKey(
                windowTitle: "Item-0",
                domain: pollutedTinyCal,
                expectedPosition: 0,
                appItemCount: 1
            ),
            "NSStatusItem Preferred Position TinyCalX"
        )

        // 全新匿名状态项（域内无任何键）：仍回退到 Item-0。
        XCTAssertEqual(
            MenuBarPositionBands.preferredPositionKey(
                windowTitle: "Item-0",
                domain: [:],
                expectedPosition: 300,
                appItemCount: 1
            ),
            "NSStatusItem Preferred Position Item-0"
        )
    }

    func testShouldInvalidateStoredPreferredKeyUpgradesPollutedItemZeroAndProtectsCustomKey() {
        let domain: [String: Any] = [
            "NSStatusItem Preferred Position Item-0": 16928.0,
            "NSStatusItem Preferred Position KimiCU.StatusItem": 387.0,
        ]
        XCTAssertTrue(
            MenuBarPositionBands.shouldInvalidateStoredPreferredKey(
                storedKey: "NSStatusItem Preferred Position Item-0",
                windowTitle: "",
                domain: domain,
                appItemCount: 1
            )
        )
        XCTAssertFalse(
            MenuBarPositionBands.shouldInvalidateStoredPreferredKey(
                storedKey: "NSStatusItem Preferred Position KimiCU.StatusItem",
                windowTitle: "Item-0",
                domain: domain,
                appItemCount: 1
            )
        )
    }

    func testResolveScannedIdentityRecoversSingleItemAppNameLegacyMode() {
        let modes: [String: MenuBarIconMode] = ["ai.kimi.cu|KimiCU": .drawer]
        XCTAssertEqual(
            MenuBarIconHidingModel.resolveScannedIdentity(
                bundleID: "ai.kimi.cu",
                identifier: "",
                title: "",
                description: "",
                appName: "KimiCU",
                index: 0,
                itemCount: 1,
                modes: modes
            ),
            "ai.kimi.cu|KimiCU"
        )
        // 多图标应用绝不猜测 appName 迁移
        XCTAssertEqual(
            MenuBarIconHidingModel.resolveScannedIdentity(
                bundleID: "ai.kimi.cu",
                identifier: "",
                title: "",
                description: "",
                appName: "KimiCU",
                index: 0,
                itemCount: 2,
                modes: modes
            ),
            "ai.kimi.cu|item-0"
        )
        // canonicalID 已存在时优先使用 canonicalID
        XCTAssertEqual(
            MenuBarIconHidingModel.resolveScannedIdentity(
                bundleID: "ai.kimi.cu",
                identifier: "",
                title: "",
                description: "",
                appName: "KimiCU",
                index: 0,
                itemCount: 1,
                modes: ["ai.kimi.cu|KimiCU": .drawer, "ai.kimi.cu|item-0": .visible]
            ),
            "ai.kimi.cu|item-0"
        )
    }

    func testLifecycleApplicationEventDoesNotCancelManualArrangement() {
        XCTAssertFalse(MenuBarIconHidingModel.shouldCancelMoveExecutor(for: .application, manualArrangementActive: true))
        XCTAssertTrue(MenuBarIconHidingModel.shouldCancelMoveExecutor(for: .application, manualArrangementActive: false))
        for event in [
            MenuBarLayoutLifecycle.Event.sleep, .wake, .screenWake, .space, .screen,
            .displayReconfigurationBegan, .displayReconfigurationEnded
        ] {
            XCTAssertTrue(MenuBarIconHidingModel.shouldCancelMoveExecutor(for: event, manualArrangementActive: true))
        }
    }

    @MainActor
    func testDisplayReconfigurationLifecycleEmitsPairedBeginAndEndEvents() {
        var received: [MenuBarLayoutLifecycle.Event] = []
        let lifecycle = MenuBarLayoutLifecycle(
            workspace: NotificationCenter(),
            application: NotificationCenter(),
            registerDisplayCallback: false
        ) { received.append($0) }
        lifecycle.start()
        // End before begin is a no-op.
        lifecycle.handleDisplayReconfiguration(isBegin: false)
        XCTAssertEqual(received, [])
        // Repeated begin emits only one began event.
        lifecycle.handleDisplayReconfiguration(isBegin: true)
        lifecycle.handleDisplayReconfiguration(isBegin: true)
        XCTAssertEqual(received, [.displayReconfigurationBegan])
        // Matching end emits ended event.
        lifecycle.handleDisplayReconfiguration(isBegin: false)
        XCTAssertEqual(received, [.displayReconfigurationBegan, .displayReconfigurationEnded])
        // Stale generation after stop is ignored.
        lifecycle.stop()
        lifecycle.handleDisplayReconfiguration(isBegin: true, generation: 0)
        XCTAssertEqual(received, [.displayReconfigurationBegan, .displayReconfigurationEnded])
    }

    @MainActor
    func testPerformManualMoveWaitsForQuietAfterSettlingAndRetriesOnPointerYield() async throws {
        let candidate = MenuBarIconHidingModel.ManualMoveCandidate(
            source: MenuBarWindowReference(windowID: 10, ownerPID: 100, frame: CGRect(x: 857, y: 0, width: 38, height: 33), title: ""),
            destination: MenuBarWindowReference(windowID: 20, ownerPID: 200, frame: CGRect(x: -4238, y: 0, width: 5016, height: 33), title: "BinDriveHiddenAnchor"),
            x: -4236
        )
        var quietChecks = 0
        var executeAttempts = 0
        try await MenuBarIconHidingModel.performManualMoveWithQuietRetry(
            overallTimeout: .seconds(2),
            settleInterval: .milliseconds(5),
            quietPollInterval: .milliseconds(5),
            isStillActive: { true },
            isInputQuiet: {
                quietChecks += 1
                // 前两次还在移动鼠标，之后静止；首次执行被触控板轻触打断后，下一次检查再度短暂移动再静止
                return quietChecks >= 3 && quietChecks != 4
            },
            sampleCandidate: { candidate },
            executeMove: { _ in
                executeAttempts += 1
                if executeAttempts == 1 {
                    throw CancellationError()
                }
            }
        )
        XCTAssertEqual(executeAttempts, 2)
        XCTAssertGreaterThanOrEqual(quietChecks, 5)
    }

    @MainActor
    func testPerformManualMoveReturnsClearErrorWhenPointerNeverSettles() async {
        let candidate = MenuBarIconHidingModel.ManualMoveCandidate(
            source: MenuBarWindowReference(windowID: 10, ownerPID: 100, frame: CGRect(x: 857, y: 0, width: 38, height: 33), title: ""),
            destination: MenuBarWindowReference(windowID: 20, ownerPID: 200, frame: CGRect(x: -4238, y: 0, width: 5016, height: 33), title: "BinDriveHiddenAnchor"),
            x: -4236
        )
        do {
            try await MenuBarIconHidingModel.performManualMoveWithQuietRetry(
                overallTimeout: .milliseconds(60),
                settleInterval: .milliseconds(5),
                quietPollInterval: .milliseconds(5),
                isStillActive: { true },
                isInputQuiet: { false },
                sampleCandidate: { candidate },
                executeMove: { _ in XCTFail("Should not execute while input is never quiet") }
            )
            XCTFail("Expected timeout error")
        } catch {
            XCTAssertEqual((error as NSError).code, 54)
        }
    }

    @MainActor
    func testPerformManualMoveStopsImmediatelyWhenNoLongerActive() async {
        let candidate = MenuBarIconHidingModel.ManualMoveCandidate(
            source: MenuBarWindowReference(windowID: 10, ownerPID: 100, frame: CGRect(x: 857, y: 0, width: 38, height: 33), title: ""),
            destination: MenuBarWindowReference(windowID: 20, ownerPID: 200, frame: CGRect(x: -4238, y: 0, width: 5016, height: 33), title: "BinDriveHiddenAnchor"),
            x: -4236
        )
        var active = true
        do {
            try await MenuBarIconHidingModel.performManualMoveWithQuietRetry(
                overallTimeout: .seconds(2),
                settleInterval: .milliseconds(5),
                quietPollInterval: .milliseconds(5),
                isStillActive: { active },
                isInputQuiet: { true },
                sampleCandidate: { candidate },
                executeMove: { _ in
                    active = false
                    throw CancellationError()
                }
            )
            XCTFail("Expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testPeriodicReconciliationDoesNotSpinWhenWaitingForUserArrangement() {
        XCTAssertFalse(MenuBarIconHidingModel.shouldRunPeriodicReconciliation(
            inventoryChanged: false,
            policySatisfied: false,
            layoutPhase: "needs-user-arrangement",
            inputIsQuiet: true
        ))
        XCTAssertTrue(MenuBarIconHidingModel.shouldRunPeriodicReconciliation(
            inventoryChanged: true,
            policySatisfied: false,
            layoutPhase: "needs-user-arrangement",
            inputIsQuiet: false
        ))
        XCTAssertTrue(MenuBarIconHidingModel.shouldRunPeriodicReconciliation(
            inventoryChanged: false,
            policySatisfied: false,
            layoutPhase: "observing",
            inputIsQuiet: true
        ))
        XCTAssertFalse(MenuBarIconHidingModel.shouldRunPeriodicReconciliation(
            inventoryChanged: false,
            policySatisfied: true,
            layoutPhase: "healthy",
            inputIsQuiet: true
        ))
        XCTAssertTrue(MenuBarIconHidingModel.shouldRunPeriodicReconciliation(
            inventoryChanged: false,
            policySatisfied: true,
            layoutPhase: "deferred-auto-recovery",
            inputIsQuiet: true,
            hasActionableRecovery: true
        ))
        XCTAssertFalse(MenuBarIconHidingModel.shouldRunPeriodicReconciliation(
            inventoryChanged: false,
            policySatisfied: true,
            layoutPhase: "deferred-auto-recovery",
            inputIsQuiet: false,
            hasActionableRecovery: true
        ))
    }

    func testSystemUIServerGetsCleanStatusSymbols() {
        XCTAssertEqual(
            MenuBarIconHidingModel.statusSymbol(bundleID: "com.apple.systemuiserver", identity: "com.apple.systemuiserver|item-0 时间机器"),
            "clock.arrow.circlepath"
        )
        XCTAssertEqual(
            MenuBarIconHidingModel.statusSymbol(bundleID: "com.apple.systemuiserver", identity: "com.apple.systemuiserver|vpn"),
            "network.badge.shield.half.filled"
        )
        XCTAssertEqual(
            MenuBarIconHidingModel.statusSymbol(bundleID: "com.apple.systemuiserver", identity: "com.apple.systemuiserver|item-0"),
            "menubar.rectangle"
        )
    }
}

@MainActor
private final class FakeHiddenAnchorHost: MenuBarHiddenAnchorHosting {
    var length: Double?
    var writes: [Double] = []
    var ensureCount = 0
    var removeCount = 0
    var canCreate = true
    var boundary = CGRect(x: 582, y: 0, width: 18, height: 24)
    init(length: Double?) { self.length = length }
    func ensure(mainStatusItem: NSStatusItem?) {
        ensureCount += 1
        if length == nil && canCreate { length = 18 }
    }
    func setLength(_ length: Double) { self.length = length; writes.append(length) }
    func geometry(mainStatusItem: NSStatusItem?) -> (main: CGRect, boundary: CGRect)? {
        guard length != nil else { return nil }
        return (CGRect(x: 600, y: 0, width: 24, height: 24), boundary)
    }
    func frame() -> CGRect? { length == nil ? nil : boundary }
    func remove() { length = nil; removeCount += 1 }
}
