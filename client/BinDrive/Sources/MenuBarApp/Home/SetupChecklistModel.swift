import AppKit
import ApplicationServices
import Foundation
import Observation

/// 首页「设置检查」卡的数据源：把首次使用的三道门槛（辅助功能、完全磁盘访问、
/// ⌘Space 快捷键冲突）收编成一处状态 + 跳转入口。
///
/// 所有检测都是被动探测，不会主动弹出系统授权窗口；辅助功能的系统弹窗只在
/// 用户点击「去开启」时出现一次。
@MainActor
@Observable
final class SetupChecklistModel {
    private(set) var accessibilityTrusted = AXIsProcessTrusted()
    private(set) var fullDiskAccessTrusted = false
    private(set) var spotlightOccupiesCmdSpace = false
    private(set) var shortcutReady = false
    /// 搜索页签被功能开关关闭时，⌘Space 一项从清单隐藏（用户主动放弃该功能）
    private(set) var searchTabActive = true

    private let searchFeature: SearchFeature

    init(searchFeature: SearchFeature) {
        self.searchFeature = searchFeature
    }

    var allReady: Bool {
        accessibilityTrusted && fullDiskAccessTrusted && (!searchTabActive || shortcutReady)
    }

    /// 重新探测全部三项。快捷键注册失败后允许重试：
    /// SearchFeature.start() 在注册失败后会复位为可重入，用户关掉「聚焦」的
    /// ⌘Space 后点「重新检测」即可当场生效，不必重启 App。
    func refresh(searchActive: Bool) {
        searchTabActive = searchActive
        accessibilityTrusted = AXIsProcessTrusted()
        fullDiskAccessTrusted = Self.probeFullDiskAccess()
        spotlightOccupiesCmdSpace = Self.probeSpotlightCmdSpace()
        // 测试宿主里不碰全局热键，避免测试进程与运行中的 App 抢 ⌘Space
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
           searchActive, !searchFeature.shortcutReady {
            searchFeature.start()
        }
        shortcutReady = searchFeature.shortcutReady
    }

    // MARK: - 操作

    func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        accessibilityTrusted = AXIsProcessTrustedWithOptions(options)
        if !accessibilityTrusted {
            openAccessibilitySettings()
        }
    }

    func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    func openFullDiskAccessSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(url)
    }

    func openKeyboardSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - 被动探测

    /// 完全磁盘访问没有公开查询 API。只试读受保护文件的一个字节，绝不读取
    /// 用户内容或依赖「能列出目录」这种会误报成功的间接信号。无样本文件时
    /// 保守返回 false；真正的备份操作仍须独立处理系统拒绝错误。
    nonisolated static func probeFullDiskAccess(
        fileManager: FileManager = .default,
        home: String = NSHomeDirectory()
    ) -> Bool {
        for relative in ["Library/Messages/chat.db", "Library/Safari/History.db"] {
            let path = (home as NSString).appendingPathComponent(relative)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else { continue }
            do {
                let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
                defer { try? handle.close() }
                _ = try handle.read(upToCount: 1)
                return true
            } catch {
                return false
            }
        }
        return false
    }

    /// 「聚焦」（Spotlight）是否仍占用 ⌘Space：读符号快捷键配置第 64 项。
    /// ⌘Space 的参数签名是 (ASCII 32, keyCode 49, modifiers 1048576)；
    /// 用户把聚焦改成别的组合键后不算冲突。
    nonisolated static func probeSpotlightCmdSpace(defaults: UserDefaults = .standard) -> Bool {
        guard let domain = defaults.persistentDomain(forName: "com.apple.symbolichotkeys"),
              let hotKeys = domain["AppleSymbolicHotKeys"] as? [String: Any],
              let entry = hotKeys["64"] as? [String: Any],
              entry["enabled"] as? Bool == true,
              let value = entry["value"] as? [String: Any],
              let parameters = value["parameters"] as? [Int],
              parameters.count >= 3
        else { return false }
        return parameters[0] == 32 && parameters[1] == 49 && parameters[2] == 1_048_576
    }
}
