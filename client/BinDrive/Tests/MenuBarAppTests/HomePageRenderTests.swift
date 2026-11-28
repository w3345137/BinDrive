import AppKit
import SwiftUI
import XCTest
@testable import BinDrive

/// 首页卡片墙的渲染冒烟测试：真实宿主到离屏窗口、跑两个采样周期、
/// 输出 PNG 供人工/脚本验收。产物路径由 BINDRIVE_HOME_RENDER_PATH 指定，
/// 未指定时仅做内存渲染与基础断言。
final class HomePageRenderTests: XCTestCase {
    @MainActor
    func testHomePageRendersPopulatedCards() throws {
        _ = NSApplication.shared
        let tabVisibility = MenuTabVisibilityStore(
            defaults: UserDefaults(suiteName: "HomePageRenderTests")!
        )
        let hosting = NSHostingView(rootView: HomePageView(
            tabVisibility: tabVisibility,
            searchFeature: SearchFeature(clipboard: ClipboardHistoryModel(storage: .inMemory)),
            menuBarIconModel: MenuBarIconHidingModel(anchorController: MenuBarHiddenAnchorController()),
            stripDragging: .constant(false)
        ))
        hosting.frame = NSRect(x: 0, y: 0, width: 548, height: 720)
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

        // 让 onAppear 触发采样并跑两轮 1 Hz Timer，卡片拿到真实数据
        RunLoop.current.run(until: Date().addingTimeInterval(2.5))
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            XCTFail("无法创建位图表示")
            return
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            XCTFail("无法编码 PNG")
            return
        }

        // 渲染结果应非空白：正常卡片墙 PNG 远大于纯底色图
        XCTAssertGreaterThan(png.count, 20_000, "PNG 体积过小，疑似空白渲染")

        // 固定输出到 /tmp（每次运行覆盖），供渲染验收查看
        try png.write(to: URL(fileURLWithPath: "/tmp/bindrive-home-render.png"))
        window.orderOut(nil)
    }
}
