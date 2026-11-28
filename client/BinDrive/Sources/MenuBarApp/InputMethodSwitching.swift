import AppKit
import Carbon
import Foundation
import Observation
import UniformTypeIdentifiers

struct InputMethodRulePolicy: Equatable {
    static let sogouPinyinSourceID = "com.sogou.inputmethod.sogou.pinyin"
    static let abcSourceID = "com.apple.keylayout.ABC"
    static let initialEnglishBundleIDs: Set<String> = [
        "com.505games.deathstranding",
        "com.cdprojektred.cyberpunk.steam",
        "com.factorio",
        "com.yonyou.UClient",
        "unity.Team Cherry.Hollow Knight",
    ]
    static let knownApplicationNames: [String: String] = [
        "com.505games.deathstranding": "Death Stranding",
        "com.cdprojektred.cyberpunk.steam": "Cyberpunk 2077",
        "com.factorio": "Factorio",
        "com.yonyou.UClient": "UClient",
        "unity.Team Cherry.Hollow Knight": "Hollow Knight",
    ]

    var englishBundleIDs: Set<String>
    /// 非英文例外应用的目标输入法。老版本硬编码搜狗拼音，现可在页签内更换；
    /// 未设置时仍默认搜狗拼音（已安装的情况下）。
    var defaultSourceID: String = sogouPinyinSourceID

    func targetSourceID(for bundleIdentifier: String) -> String {
        englishBundleIDs.contains(bundleIdentifier)
            ? Self.abcSourceID
            : defaultSourceID
    }
}

@MainActor
@Observable
final class InputMethodSwitchingModel: NSObject {
    enum DefaultsKey {
        static let enabled = "input-switching.enabled"
        static let englishBundleIDs = "input-switching.english-bundle-identifiers"
        static let defaultSourceID = "input-switching.default-source-id"
    }

    struct SelectableInputSource: Identifiable, Equatable {
        let id: String
        let name: String
    }

    private(set) var currentApplicationName = "等待前台应用"
    private(set) var currentBundleIdentifier = ""
    private(set) var currentInputSourceName = "正在读取"
    private(set) var currentInputSourceID = ""
    private(set) var targetInputSourceName = "正在读取"
    private(set) var lastActionMessage = "尚未执行切换"
    private(set) var lastError: String?
    private(set) var switchCount = 0
    private(set) var perDocumentInputSourceEnabled = false
    private(set) var isRunning = false
    private(set) var defaultSourceID: String

    var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: DefaultsKey.enabled)
            if isEnabled {
                refreshAndEnforce(reason: "已启用")
            } else {
                pendingEnforcement?.cancel()
                lastActionMessage = "自动切换已暂停"
            }
        }
    }

    private(set) var englishBundleIDs: [String]

    private let defaults: UserDefaults
    private var policy: InputMethodRulePolicy
    private var pendingEnforcement: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: DefaultsKey.enabled) == nil {
            isEnabled = true
        } else {
            isEnabled = defaults.bool(forKey: DefaultsKey.enabled)
        }

        let stored = defaults.stringArray(forKey: DefaultsKey.englishBundleIDs)
        let initial = Set(stored ?? Array(InputMethodRulePolicy.initialEnglishBundleIDs))
        englishBundleIDs = initial.sorted()
        let resolvedDefault = defaults.string(forKey: DefaultsKey.defaultSourceID)
            ?? InputMethodRulePolicy.sogouPinyinSourceID
        defaultSourceID = resolvedDefault
        policy = InputMethodRulePolicy(englishBundleIDs: initial, defaultSourceID: resolvedDefault)
        super.init()
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        migrateUnavailableDefaultSource()
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(frontmostApplicationDidChange(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(selectedInputSourceDidChange(_:)),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil
        )
        refreshPerDocumentSetting()
        refreshAndEnforce(reason: "BinDrive 已接管输入法")
    }

    func stop() {
        guard isRunning else { return }
        pendingEnforcement?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        isRunning = false
    }

    func applyRuleNow() {
        refreshAndEnforce(reason: "手动校正")
    }

    /// 默认输入法的展示名：已安装则取系统本地化名称，否则退到内置别名。
    var defaultSourceName: String {
        Self.inputSourceName(for: defaultSourceID) ?? Self.friendlyName(for: defaultSourceID)
    }

    /// 本机已启用、可被选为默认目标的键盘输入源（英文例外专用的 ABC 除外）。
    func selectableInputSources() -> [SelectableInputSource] {
        Self.enumerateSelectableInputSources(excluding: [InputMethodRulePolicy.abcSourceID])
    }

    func setDefaultSource(_ identifier: String) {
        guard identifier != defaultSourceID else { return }
        defaultSourceID = identifier
        policy.defaultSourceID = identifier
        defaults.set(identifier, forKey: DefaultsKey.defaultSourceID)
        refreshAndEnforce(reason: "默认输入法已更新")
    }

    /// 老版本硬编码搜狗拼音：本机没装（或已卸载）搜狗时，自动落到系统简体拼音，
    /// 再不行就落到第一个可选的非 ABC 输入源，避免新用户默认规则即失效。
    private func migrateUnavailableDefaultSource() {
        guard Self.inputSource(withID: defaultSourceID) == nil else { return }
        let candidates = Self.enumerateSelectableInputSources(excluding: [InputMethodRulePolicy.abcSourceID])
        guard let fallback = candidates.first(where: { $0.id == "com.apple.inputmethod.SCIM.ITABC" })
            ?? candidates.first else { return }
        setDefaultSource(fallback.id)
    }

    func addEnglishApplications() {
        let panel = NSOpenPanel()
        panel.title = "选择固定使用 ABC 的应用"
        panel.prompt = "添加"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.resolvesAliases = true
        guard panel.runModal() == .OK else { return }

        var updated = policy.englishBundleIDs
        for url in panel.urls {
            if let identifier = Bundle(url: url)?.bundleIdentifier, !identifier.isEmpty {
                updated.insert(identifier)
            }
        }
        updateEnglishBundleIDs(updated)
    }

    func removeEnglishApplication(_ bundleIdentifier: String) {
        var updated = policy.englishBundleIDs
        updated.remove(bundleIdentifier)
        updateEnglishBundleIDs(updated)
        refreshAndEnforce(reason: "英文例外已更新")
    }

    func applicationDisplayName(for bundleIdentifier: String) -> String {
        if let knownName = InputMethodRulePolicy.knownApplicationNames[bundleIdentifier] {
            return knownName
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            return FileManager.default.displayName(atPath: url.path)
                .replacingOccurrences(of: ".app", with: "")
        }
        return bundleIdentifier.split(separator: ".").last.map(String.init)
            ?? "未知应用"
    }

    func openKeyboardSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    var statusTitle: String {
        if !isEnabled { return "已暂停" }
        if lastError != nil { return "需要检查" }
        return isRunning ? "自动切换运行中" : "正在启动"
    }

    var statusColor: NSColor {
        if !isEnabled { return .systemOrange }
        return lastError == nil ? .systemGreen : .systemRed
    }

    @objc
    private func frontmostApplicationDidChange(_ notification: Notification) {
        refreshAndEnforce(reason: "前台应用已切换")
    }

    @objc
    private func selectedInputSourceDidChange(_ notification: Notification) {
        refreshCurrentInputSource()
        guard isEnabled else { return }
        scheduleEnforcement(reason: "输入上下文已变化", delay: .milliseconds(80))
    }

    private func refreshAndEnforce(reason: String) {
        refreshPerDocumentSetting()
        refreshCurrentInputSource()
        guard let application = NSWorkspace.shared.frontmostApplication,
              let bundleIdentifier = application.bundleIdentifier,
              bundleIdentifier != Bundle.main.bundleIdentifier else { return }

        currentApplicationName = application.localizedName ?? bundleIdentifier
        currentBundleIdentifier = bundleIdentifier
        let targetID = policy.targetSourceID(for: bundleIdentifier)
        targetInputSourceName = Self.inputSourceName(for: targetID) ?? Self.friendlyName(for: targetID)
        guard isEnabled else { return }

        enforce(targetID: targetID, reason: reason)
        scheduleEnforcement(reason: "二次确认", delay: .milliseconds(260))
    }

    private func scheduleEnforcement(reason: String, delay: Duration) {
        pendingEnforcement?.cancel()
        pendingEnforcement = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.isEnabled,
                  let application = NSWorkspace.shared.frontmostApplication,
                  let bundleIdentifier = application.bundleIdentifier,
                  bundleIdentifier != Bundle.main.bundleIdentifier else { return }

            self.currentApplicationName = application.localizedName ?? bundleIdentifier
            self.currentBundleIdentifier = bundleIdentifier
            let targetID = self.policy.targetSourceID(for: bundleIdentifier)
            self.targetInputSourceName = Self.inputSourceName(for: targetID)
                ?? Self.friendlyName(for: targetID)
            self.enforce(targetID: targetID, reason: reason)
        }
    }

    private func enforce(targetID: String, reason: String) {
        refreshCurrentInputSource()
        guard currentInputSourceID != targetID else {
            lastError = nil
            lastActionMessage = "\(currentApplicationName) 已使用 \(targetInputSourceName)"
            return
        }
        guard let source = Self.inputSource(withID: targetID) else {
            lastError = "没有找到或尚未启用 \(Self.friendlyName(for: targetID))"
            lastActionMessage = "请先在系统键盘设置中启用该输入法"
            return
        }

        let result = TISSelectInputSource(source)
        guard result == noErr else {
            lastError = "切换 \(targetInputSourceName) 失败，系统返回 \(result)"
            lastActionMessage = reason
            return
        }
        switchCount += 1
        lastError = nil
        refreshCurrentInputSource()
        lastActionMessage = "已为 \(currentApplicationName) 切换到 \(targetInputSourceName)"
    }

    private func refreshCurrentInputSource() {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            currentInputSourceName = "无法读取"
            currentInputSourceID = ""
            return
        }
        currentInputSourceID = Self.stringProperty(source, key: kTISPropertyInputSourceID) ?? ""
        currentInputSourceName = Self.stringProperty(source, key: kTISPropertyLocalizedName)
            ?? Self.friendlyName(for: currentInputSourceID)
    }

    private func refreshPerDocumentSetting() {
        let domain = UserDefaults.standard.persistentDomain(forName: "com.apple.HIToolbox")
        let properties = domain?["AppleGlobalTextInputProperties"] as? [String: Any]
        perDocumentInputSourceEnabled = (properties?["TextInputGlobalPropertyPerContextInput"] as? Bool) == true
    }

    private func updateEnglishBundleIDs(_ identifiers: Set<String>) {
        policy.englishBundleIDs = identifiers
        englishBundleIDs = identifiers.sorted {
            applicationDisplayName(for: $0).localizedStandardCompare(applicationDisplayName(for: $1)) == .orderedAscending
        }
        defaults.set(englishBundleIDs, forKey: DefaultsKey.englishBundleIDs)
    }

    private static func inputSource(withID identifier: String) -> TISInputSource? {
        guard let values = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as NSArray? else {
            return nil
        }
        for item in values {
            let source = unsafeBitCast(item as AnyObject, to: TISInputSource.self)
            if stringProperty(source, key: kTISPropertyInputSourceID) == identifier {
                return source
            }
        }
        return nil
    }

    /// 枚举本机已启用且可选择的键盘输入源，按本地化名称排序、按 ID 去重。
    private static func enumerateSelectableInputSources(
        excluding excludedIDs: Set<String>
    ) -> [SelectableInputSource] {
        guard let values = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as NSArray? else {
            return []
        }
        var seen = Set<String>()
        var result: [SelectableInputSource] = []
        for item in values {
            let source = unsafeBitCast(item as AnyObject, to: TISInputSource.self)
            guard stringProperty(source, key: kTISPropertyInputSourceCategory)
                    == (kTISCategoryKeyboardInputSource as String),
                  boolProperty(source, key: kTISPropertyInputSourceIsSelectCapable),
                  let identifier = stringProperty(source, key: kTISPropertyInputSourceID),
                  !excludedIDs.contains(identifier),
                  seen.insert(identifier).inserted
            else { continue }
            let name = stringProperty(source, key: kTISPropertyLocalizedName) ?? identifier
            result.append(SelectableInputSource(id: identifier, name: name))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func boolProperty(_ source: TISInputSource, key: CFString) -> Bool {
        guard let raw = TISGetInputSourceProperty(source, key) else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue())
    }

    private static func inputSourceName(for identifier: String) -> String? {
        guard let source = inputSource(withID: identifier) else { return nil }
        return stringProperty(source, key: kTISPropertyLocalizedName)
    }

    private static func stringProperty(_ source: TISInputSource, key: CFString) -> String? {
        guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    private static func friendlyName(for identifier: String) -> String {
        switch identifier {
        case InputMethodRulePolicy.sogouPinyinSourceID: "搜狗拼音"
        case InputMethodRulePolicy.abcSourceID: "ABC"
        default: identifier.isEmpty ? "未知输入法" : identifier
        }
    }
}
