import Foundation
import Sparkle

/// 官网直营版的更新通道：Sparkle 薄封装。
///
/// 私钥在本机登录钥匙串（Sparkle EdDSA，由 tools/sparkle/generate_keys 生成），
/// 公钥写在 Info.plist 的 SUPublicEDKey。appcast 由 scripts/package-release.sh
/// 生成。测试宿主不触碰 shared，避免任何网络与 UI 副作用。
@MainActor
final class UpdateCheckingModel {
    static let shared = UpdateCheckingModel()

    #if !DEBUG
    private let controller = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )
    #endif

    private init() {}

    /// 启动每日自动检查（SUFeedURL + SUScheduledCheckInterval 驱动）。
    func startScheduledChecks() {
        #if !DEBUG
        _ = controller
        #endif
    }

    /// 页脚「检查更新」按钮：立即检查并弹出 Sparkle 标准更新窗。
    func checkForUpdatesNow() {
        #if !DEBUG
        controller.checkForUpdates(nil)
        #endif
    }
}
