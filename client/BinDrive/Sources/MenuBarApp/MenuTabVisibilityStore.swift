import Foundation

/// 页签功能开关：首页常驻不可隐藏，其余页签用户可关。
/// 关闭 = 页签消失 + 对应功能停止（NAS 暂停同步、搜索摘热键、输入法暂停接管等）；
/// 重新打开 = 页签恢复 + 功能重新启动。功能联动由 onFeatureToggle 注入。
@MainActor
@Observable
final class MenuTabVisibilityStore {
    nonisolated static let storageKey = "BinDrive.Menu.hiddenTabs"
    private let defaults: UserDefaults

    /// 被隐藏的页签（首页永不在内）
    private(set) var hiddenTabs: Set<MenuSection> {
        didSet {
            defaults.set(hiddenTabs.map(\.rawValue).sorted(), forKey: Self.storageKey)
        }
    }

    /// 从 defaults 读隐藏集；智能体 CLI 与 App 本体共用同一入口，避免两处解析漂移
    nonisolated static func hiddenTabs(
        defaults: UserDefaults,
        firstLaunchDefault: Set<MenuSection>? = nil
    ) -> Set<MenuSection> {
        guard let raw = defaults.stringArray(forKey: storageKey) else {
            if let firstLaunchDefault { return firstLaunchDefault }
            // New public installations must opt in before clipboard content is
            // captured and persisted. An explicit saved [] still keeps the
            // clipboard enabled for existing users.
            return [.clipboard]
        }
        return Set(raw.compactMap(MenuSection.init(rawValue:)).filter { $0 != .home })
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hiddenTabs = Self.hiddenTabs(defaults: defaults)
    }

    func isVisible(_ section: MenuSection) -> Bool {
        section == .home || !hiddenTabs.contains(section)
    }

    /// 按声明顺序返回可见页签
    var visibleSections: [MenuSection] {
        MenuSection.allCases.filter(isVisible)
    }

    /// 功能启停联动：开关变化时回调（section, 是否开启）。由 AppDelegate 注入，
    /// 负责真正停掉/恢复对应功能（关 NAS=暂停同步、关搜索=摘热键等）。
    var onFeatureToggle: ((MenuSection, Bool) -> Void)?

    func setVisible(_ visible: Bool, for section: MenuSection) {
        guard section != .home else { return }
        let changed: Bool
        if visible {
            changed = hiddenTabs.remove(section) != nil
        } else {
            changed = hiddenTabs.insert(section).inserted
        }
        guard changed else { return }
        onFeatureToggle?(section, visible)
    }

    /// 当前选中项被隐藏时回落到首页。剪贴板没有页签，永远不作为选中候选。
    func fallbackSelection(for current: MenuSection) -> MenuSection {
        (current.hasTabPage && isVisible(current)) ? current : .home
    }

    /// 外部（智能体 CLI）直接改写 defaults 后，由 Darwin 通知触发重读；
    /// 与当前值的差异项逐项触发启停联动，效果等同于用户在面板里点开关。
    func reloadFromDefaults() {
        let fresh = Self.hiddenTabs(defaults: defaults)
        guard fresh != hiddenTabs else { return }
        let previous = hiddenTabs
        hiddenTabs = fresh
        for section in MenuSection.allCases where section != .home {
            let wasVisible = !previous.contains(section)
            let nowVisible = !fresh.contains(section)
            if wasVisible != nowVisible { onFeatureToggle?(section, nowVisible) }
        }
    }
}
