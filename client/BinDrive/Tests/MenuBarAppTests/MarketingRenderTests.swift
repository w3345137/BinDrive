import AppKit
import SwiftUI
import XCTest
@testable import BinDrive

/// 官网素材渲染：把完整的菜单面板（含页签栏）离屏渲染成 PNG，
/// 输出到 /tmp/bindrive-marketing-<section>.png 供官网使用。
/// 与 HomePageRenderTests 同套路：真实宿主 + 两个采样周期 + 位图回读。
final class MarketingRenderTests: XCTestCase {
    @MainActor
    func testPanelRendersForMarketing() throws {
        // This is a manual asset capture using the live NAS model and App Group.
        // Do not access the user's production data during ordinary unit tests.
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["BINDRIVE_MARKETING_RENDER"] == "1",
            "官网素材渲染需要显式设置 BINDRIVE_MARKETING_RENDER=1"
        )
        _ = NSApplication.shared
        let suite = "MarketingRenderTests"
        let tabVisibility = MenuTabVisibilityStore(defaults: UserDefaults(suiteName: suite)!)
        let defaults = UserDefaults.standard

        for (section, filename) in [
            ("Nas云盘", "nas"),
            ("首页", "home"),
        ] {
            defaults.set(section, forKey: "BinDrive.Menu.selectedSection")
            let view = MenuContentView(
                model: AppModel(),
                inputMethodModel: InputMethodSwitchingModel(
                    defaults: UserDefaults(suiteName: suite)!
                ),
                menuBarIconModel: MenuBarIconHidingModel(
                    anchorController: MenuBarHiddenAnchorController()
                ),
                scrollOptimizationModel: ScrollOptimizationModel(
                    defaults: UserDefaults(suiteName: suite)!
                ),
                timeMachineModel: TimeMachineManagementModel(),
                searchFeature: SearchFeature(clipboard: ClipboardHistoryModel(storage: .inMemory)),
                tabVisibility: tabVisibility,
                licenseModel: LicenseModel()
            )
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(x: 0, y: 0, width: 548, height: 640)
            let window = NSWindow(
                contentRect: hosting.frame,
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.contentView = hosting
            window.orderBack(nil)
            window.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(2.5))
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()

            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
                XCTFail("\(section)：无法创建位图表示")
                continue
            }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else {
                XCTFail("\(section)：无法编码 PNG")
                continue
            }
            XCTAssertGreaterThan(png.count, 15_000, "\(section) PNG 体积过小，疑似空白渲染")
            try png.write(to: URL(fileURLWithPath: "/tmp/bindrive-marketing-\(filename).png"))
            window.orderOut(nil)
        }
        defaults.removeObject(forKey: "BinDrive.Menu.selectedSection")
    }
}
