import AppKit
import ApplicationServices
import Darwin
import Observation
import os
import BinDriveCore

@MainActor
enum MenuBarDragTransaction {
    /// press 也可能在事件送达后才报告超时，所有异常出口都执行释放。
    static func perform(
        press: () async throws -> Void,
        release: () async throws -> Void,
        cleanup: () async -> Void
    ) async throws {
        do {
            try await press()
            try await release()
        } catch {
            await cleanup()
            throw error
        }
    }
}

enum MenuBarIconMode: String, Codable, CaseIterable {
    case visible
    case drawer
    /// 旧版三级分类的遗留值。载入时统一归并到 drawer，界面与写入路径不再产生它。
    case alwaysHidden

    var title: String {
        switch self {
        case .visible: "始终显示"
        case .drawer: "隐藏显示"
        case .alwaysHidden: "隐藏显示"
        }
    }

    /// 拖拽分区的栏目标题。
    var zoneTitle: String {
        switch self {
        case .visible: "始终显示"
        case .drawer: "隐藏显示"
        case .alwaysHidden: "隐藏显示"
        }
    }

    var isHidden: Bool { self != .visible }

    /// 两态归并：遗留的 alwaysHidden 一律视作 drawer。
    var normalized: MenuBarIconMode {
        self == .alwaysHidden ? .drawer : self
    }

    static let displayOrder: [MenuBarIconMode] = [.visible, .drawer]
}

/// 页内镜像菜单由哪一种鼠标键打开；执行菜单项时必须用同一种按键重放。
enum MenuActivationButton: String, Sendable {
    case primary
    case secondary

    var mouseButton: CGMouseButton {
        self == .primary ? .left : .right
    }

    var downType: CGEventType {
        self == .primary ? .leftMouseDown : .rightMouseDown
    }

    var upType: CGEventType {
        self == .primary ? .leftMouseUp : .rightMouseUp
    }
}

enum MenuBarPositionBands {
    static let drawerBoundary = 10_000.0
    static let permanentBoundary = 20_000.0

    /// 段内目标位置。提供 orderIndex/orderCount 时按用户排序等距铺开，
    /// 不再使用哈希偏移；可见区以 BinDrive 主图标保存位置为左锚自适应步长。
    static func targetPosition(
        for mode: MenuBarIconMode,
        identifier: String,
        originalPosition: Double?,
        visibleBoundaryPosition: Double? = nil,
        orderIndex: Int? = nil,
        orderCount: Int = 0
    ) -> Double {
        let offset = Double(stableHash(identifier))
        switch mode {
        case .visible:
            if let orderIndex, orderCount > 0,
               let boundary = visibleBoundaryPosition, boundary > 40 {
                let gap = 8.0
                let step = max(4.0, (boundary - gap - 1) / Double(orderCount))
                return max(1, boundary - gap - Double(orderIndex) * step)
            }
            if let originalPosition,
               originalPosition >= 0,
               originalPosition < min(drawerBoundary - 250, visibleBoundaryPosition ?? drawerBoundary) {
                return originalPosition
            }
            if visibleBoundaryPosition != nil { return 0 }
            return 250 + offset.truncatingRemainder(dividingBy: 8_500)
        case .drawer, .alwaysHidden:
            // 遗留 alwaysHidden 也写回收纳带，永久隐藏带不再产生新位置。
            if let orderIndex, orderCount > 0 {
                let step = min(100.0, 5_800.0 / Double(orderCount))
                return 12_100 + Double(orderIndex) * step
            }
            return 12_000 + offset.truncatingRemainder(dividingBy: 6_000)
        }
    }

    static func preferredPositionKey(
        windowTitle: String,
        domain: [String: Any],
        expectedPosition: Double,
        appItemCount: Int? = nil
    ) -> String? {
        let prefix = "NSStatusItem Preferred Position "
        let candidates = domain.compactMap { pair -> (String, Double)? in
            guard pair.key.hasPrefix(prefix), let position = numericValue(pair.value) else { return nil }
            return (pair.key, position)
        }
        let customCandidates = candidates.filter { !$0.0.hasPrefix(prefix + "Item-") }
        if !windowTitle.isEmpty {
            let exact = prefix + windowTitle
            if !windowTitle.hasPrefix("Item-") {
                if domain[exact] != nil { return exact }
            } else if domain[exact] != nil {
                // Only trust an anonymous Item-N key directly when the app has no
                // custom autosaveName keys (which could otherwise be masked by a
                // stale Item-0 key written alongside a custom key like KimiCU.StatusItem).
                if customCandidates.isEmpty { return exact }
            } else if candidates.isEmpty {
                // Brand-new default status item that has not yet persisted a key.
                return exact
            }
        }
        if appItemCount == 1, customCandidates.count == 1 {
            return customCandidates[0].0
        }
        if candidates.count == 1 { return candidates[0].0 }
        return candidates.min { lhs, rhs in
            let leftDistance = abs(lhs.1 - expectedPosition)
            let rightDistance = abs(rhs.1 - expectedPosition)
            if leftDistance != rightDistance { return leftDistance < rightDistance }
            let leftCustom = !lhs.0.hasPrefix(prefix + "Item-")
            let rightCustom = !rhs.0.hasPrefix(prefix + "Item-")
            if leftCustom != rightCustom { return leftCustom }
            return lhs.0 < rhs.0
        }?.0
    }

    static func shouldInvalidateStoredPreferredKey(
        storedKey: String,
        windowTitle: String,
        domain: [String: Any],
        appItemCount: Int? = nil
    ) -> Bool {
        guard domain[storedKey] != nil else { return true }
        let prefix = "NSStatusItem Preferred Position "
        guard storedKey.hasPrefix(prefix + "Item-") else { return false }
        let customKeys = domain.keys.filter { $0.hasPrefix(prefix) && !$0.hasPrefix(prefix + "Item-") }
        if appItemCount == 1, customKeys.count == 1 {
            return true
        }
        if windowTitle.hasPrefix("Item-"),
           domain[prefix + windowTitle] != nil,
           storedKey != prefix + windowTitle {
            return true
        }
        return false
    }

    static func numericValue(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: number.doubleValue
        case let string as String: Double(string)
        default: nil
        }
    }

    private static func stableHash(_ value: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }
}

private struct MenuBarPositionPreferenceRecord: Codable, Equatable, Sendable {
    let applicationIdentifier: String
    let key: String
    var containerPath: String?
    var originalPosition: Double?
    var desiredMode: MenuBarIconMode
}

private enum MenuBarContainerPreferences {
    private typealias CopyAppValue = @convention(c) (
        CFString,
        CFString,
        CFString
    ) -> Unmanaged<CFPropertyList>?
    private typealias SetAppValue = @convention(c) (
        CFString,
        CFPropertyList?,
        CFString,
        CFString
    ) -> Void
    private typealias SynchronizeApp = @convention(c) (CFString, CFString) -> Bool
    private typealias CopyKeyList = @convention(c) (
        CFString,
        CFString,
        CFString,
        CFString
    ) -> Unmanaged<CFArray>?

    private static let copyAppValue: CopyAppValue? = function(named: "_CFPreferencesCopyAppValueWithContainer")
    private static let setAppValue: SetAppValue? = function(named: "_CFPreferencesSetAppValueWithContainer")
    private static let synchronizeApp: SynchronizeApp? = function(named: "_CFPreferencesAppSynchronizeWithContainer")
    private static let copyKeyList: CopyKeyList? = function(named: "_CFPreferencesCopyKeyListWithContainer")

    static func path(for applicationIdentifier: String) -> String? {
        let dataURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers", isDirectory: true)
            .appendingPathComponent(applicationIdentifier, isDirectory: true)
            .appendingPathComponent("Data", isDirectory: true)
        guard FileManager.default.fileExists(atPath: dataURL.path) else { return nil }
        return dataURL.path
    }

    static func domain(
        applicationIdentifier: String,
        containerPath: String?
    ) -> [String: Any] {
        guard let containerPath,
              let copyKeyList else {
            return UserDefaults.standard.persistentDomain(forName: applicationIdentifier) ?? [:]
        }
        guard let keys = copyKeyList(
            applicationIdentifier as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost,
            containerPath as CFString
        )?.takeRetainedValue() as? [String] else { return [:] }
        return keys.reduce(into: [:]) { result, key in
            if let value = read(
                applicationIdentifier: applicationIdentifier,
                key: key,
                containerPath: containerPath
            ) {
                result[key] = value
            }
        }
    }

    static func read(
        applicationIdentifier: String,
        key: String,
        containerPath: String?
    ) -> Any? {
        if let containerPath,
           let copyAppValue {
            return copyAppValue(
                key as CFString,
                applicationIdentifier as CFString,
                containerPath as CFString
            )?.takeRetainedValue()
        }
        return CFPreferencesCopyValue(
            key as CFString,
            applicationIdentifier as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
    }

    static func write(
        _ position: Double,
        applicationIdentifier: String,
        key: String,
        containerPath: String?
    ) -> Bool {
        if let containerPath,
           let setAppValue,
           let synchronizeApp {
            setAppValue(
                key as CFString,
                NSNumber(value: position),
                applicationIdentifier as CFString,
                containerPath as CFString
            )
            guard synchronizeApp(
                applicationIdentifier as CFString,
                containerPath as CFString
            ) else { return false }
        } else {
            CFPreferencesSetValue(
                key as CFString,
                NSNumber(value: position),
                applicationIdentifier as CFString,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
            guard CFPreferencesSynchronize(
                applicationIdentifier as CFString,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            ) else { return false }
        }
        guard let stored = read(
            applicationIdentifier: applicationIdentifier,
            key: key,
            containerPath: containerPath
        ) else { return false }
        return abs((MenuBarPositionBands.numericValue(stored) ?? -.infinity) - position) < 0.5
    }

    static func removeGlobalShadow(
        applicationIdentifier: String,
        key: String,
        expectedPosition: Double
    ) {
        guard let current = MenuBarPositionBands.numericValue(
            CFPreferencesCopyValue(
                key as CFString,
                applicationIdentifier as CFString,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
        ), abs(current - expectedPosition) < 0.5 else { return }
        CFPreferencesSetValue(
            key as CFString,
            nil,
            applicationIdentifier as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        CFPreferencesSynchronize(
            applicationIdentifier as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
    }

    private static func function<T>(named name: String) -> T? {
        guard let processHandle = dlopen(nil, RTLD_LAZY),
              let symbol = dlsym(processHandle, name) else { return nil }
        return unsafeBitCast(symbol, to: T.self)
    }
}

struct ManagedMenuBarIcon: Identifiable, Equatable, Sendable {
    let id: String
    let ownerPID: pid_t
    let bundleIdentifier: String
    let applicationName: String
    let itemName: String
    let frame: CGRect
    let windowID: CGWindowID?
    let windowTitle: String
    var mode: MenuBarIconMode
}

/// Separates AppKit storage from the hide/show lifecycle so transitions can be
/// exercised without changing the user's actual menu bar.
@MainActor
protocol MenuBarHiddenAnchorHosting: AnyObject {
    var length: Double? { get }
    func ensure(mainStatusItem: NSStatusItem?)
    func setLength(_ length: Double)
    func geometry(mainStatusItem: NSStatusItem?) -> (main: CGRect, boundary: CGRect)?
    func frame() -> CGRect?
    func remove()
}

@MainActor
private final class AppKitMenuBarHiddenAnchorHost: MenuBarHiddenAnchorHosting {
    private var anchor: NSStatusItem?
    var length: Double? { anchor.map { Double($0.length) } }
    func setLength(_ length: Double) { anchor?.length = length }
    func frame() -> CGRect? { anchor?.button?.window?.frame }
    func geometry(mainStatusItem: NSStatusItem?) -> (main: CGRect, boundary: CGRect)? {
        guard let mainWindow = mainStatusItem?.button?.window,
              let anchorWindow = anchor?.button?.window,
              let main = MenuBarWindowBridge.frame(for: CGWindowID(mainWindow.windowNumber)),
              let boundary = MenuBarWindowBridge.frame(for: CGWindowID(anchorWindow.windowNumber)) else { return nil }
        return (main, boundary)
    }
    func remove() {
        if let anchor { NSStatusBar.system.removeStatusItem(anchor) }
        anchor = nil
    }
    func ensure(mainStatusItem: NSStatusItem?) {
        guard anchor == nil else { return }
        // A large saved position cannot restore a live layout: other apps
        // compact their windows when our spacer disappears. Insert immediately
        // to the left of our visible main item using current screen geometry.
        guard let window = mainStatusItem?.button?.window,
              let frame = MenuBarWindowBridge.frame(for: CGWindowID(window.windowNumber)),
              let bounds = NSScreen.screens.compactMap({ screen -> CGRect? in
                  guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
                  let bounds = CGDisplayBounds(number.uint32Value)
                  return bounds.intersects(frame) ? bounds : nil
              }).first else { return }
        // AppKit can still be resizing the main status button here. Its
        // saved ordering position must also be respected, otherwise a short
        // early frame can insert the spacer to the right of our main icon.
        let mainPosition = UserDefaults.standard.double(forKey: "NSStatusItem Preferred Position BinDriveMain")
        // Preferred positions are ordering hints, not window-left coordinates.
        // Leave no third-party ordering slot between our main item and anchor.
        let base = mainPosition.isFinite && mainPosition >= 0 ? mainPosition : Double(bounds.maxX - frame.maxX)
        let position = MenuBarLayoutHealth.anchorPosition(mainPosition: base)
        UserDefaults.standard.set(position, forKey: "NSStatusItem Preferred Position " + MenuBarHiddenAnchorController.autosaveName)
        let item = NSStatusBar.system.statusItem(withLength: MenuBarHiddenAnchorController.preparedLength)
        item.autosaveName = MenuBarHiddenAnchorController.autosaveName
        item.button?.image = nil
        item.button?.title = ""
        item.button?.setAccessibilityLabel("BinDrive 收纳区边界")
        anchor = item
    }
}

/// The wide spacer stays wide during background reconciliation. Only explicit
/// interaction may prepare (reveal) it; requesting collapse is idempotent.
@MainActor
final class MenuBarHiddenAnchorController {
    static let autosaveName = "BinDriveHiddenAnchor"
    static let preferredPosition = MenuBarPositionBands.drawerBoundary
    static let collapsedLength = 10_000.0
    static let preparedLength = 18.0
    private let host: any MenuBarHiddenAnchorHosting
    private var collapseTask: Task<Void, Never>?
    private var generation = 0
    weak var mainStatusItem: NSStatusItem?
    private let logger = Logger(subsystem: "com.workbuddy.bindrive", category: "MenuBarIconHiding")

    init(host: (any MenuBarHiddenAnchorHosting)? = nil) {
        self.host = host ?? AppKitMenuBarHiddenAnchorHost()
    }
    func configure(hasPermanentItems: Bool) {
        _ = hasPermanentItems
        collapse()
    }
    private func cancelCollapse() {
        generation += 1
        collapseTask?.cancel()
        collapseTask = nil
    }
    func prepare() {
        cancelCollapse()
        host.ensure(mainStatusItem: mainStatusItem)
        if host.length != Self.preparedLength {
            logger.info("Anchor reveal: explicit interaction")
            host.setLength(Self.preparedLength)
        }
    }
    func collapse() {
        // Do not prepare here: doing so exposes every hidden icon for at least
        // one WindowServer layout pass on every application-launch notification.
        guard !isCollapsed, collapseTask == nil else { return }
        host.ensure(mainStatusItem: mainStatusItem)
        let request = generation
        collapseTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.generation == request { self.collapseTask = nil }
            }
            for _ in 0..<8 {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, self.generation == request else { return }
                // The main item may not have a window on the first launch pass.
                self.host.ensure(mainStatusItem: self.mainStatusItem)
                guard let frames = self.host.geometry(mainStatusItem: self.mainStatusItem),
                      Self.canCollapse(main: frames.main, boundary: frames.boundary) else { continue }
                self.host.setLength(Self.collapsedLength)
                self.logger.info("Anchor collapsed after alignment")
                return
            }
            self?.logger.notice("Anchor collapse deferred: boundary not aligned")
        }
    }
    nonisolated static func canCollapse(main: CGRect, boundary: CGRect) -> Bool {
        main.width > 0 && boundary.width > 0
            && abs(main.midY - boundary.midY) < 2
            && abs(main.minX - boundary.maxX) < 2
    }
    func remove() {
        cancelCollapse()
        if isPresent { logger.info("Anchor removed") }
        host.remove()
    }
    func recreate() { remove(); host.ensure(mainStatusItem: mainStatusItem) }
    func suspend() { cancelCollapse() }
    func settle() async { collapse(); await collapseTask?.value }
    var isPresent: Bool { host.length != nil }
    var isCollapsed: Bool { (host.length ?? 0) > 100 }
    func frame() -> CGRect? { host.frame() }
}

@MainActor
@Observable
final class MenuBarIconHidingModel {
    private enum DefaultsKey {
        static let modes = "menu-bar-icon-hiding.modes"
        static let positionPreferences = "menu-bar-icon-hiding.position-preferences.v1"
        static let order = "menu-bar-icon-hiding.order.v1"
    }
    private enum LegacyDefaultsKey {
        static let boundariesConfigured = "menu-bar-icon-hiding.boundaries-configured"
        static let permanentBoundaryPosition = "NSStatusItem Preferred Position BinDrivePermanentBoundary"
        static let drawerBoundaryPosition = "NSStatusItem Preferred Position BinDriveDrawerBoundary"
    }
    private struct ApplicationSnapshot: Sendable {
        let pid: pid_t
        let bundleIdentifier: String
        let name: String
    }
    private struct ScanResult: @unchecked Sendable {
        let icons: [ManagedMenuBarIcon]
        let elements: [String: AXUIElement]
    }

    private(set) var icons: [ManagedMenuBarIcon] = []
    private(set) var isAccessibilityTrusted = AXIsProcessTrusted()
    private(set) var isRefreshing = false
    private(set) var statusMessage = "等待扫描菜单栏图标"
    private(set) var lastError: String?
    private(set) var updatingIconID: String?
    /// 分类已保存但尚未完成位置调整的图标，由自动恢复流程继续处理。
    private(set) var moveFailedIconIDs: Set<String> = []

    private let anchorController: MenuBarHiddenAnchorController
    private var elements: [String: AXUIElement] = [:]
    private var modes: [String: MenuBarIconMode]
    private var positionPreferences: [String: MenuBarPositionPreferenceRecord]
    /// 用户定义的全局图标顺序（跨三个分区）；列表渲染与位置写入都以它为准。
    private var order: [String] = []
    private var orderSeeded = false
    /// 本次运行内首次出现的图标，列表里打“新”徽标；不做任何物理移动。
    private(set) var newIconIDs: Set<String> = []
    private var applicationIcons: [String: NSImage] = [:]
    private var modesNormalizedAtLoad = false
    private var shouldRestoreConfiguredLayout = false
    private var reconciliationRequested = false
    private var scanGeneration = 0
    private var preferenceWork: Task<Void, Never>?
    private var startupWork: Task<Void, Never>?
    private var backgroundReconciliationWork: Task<Void, Never>?
    private var backgroundReconciliationIsRunning = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var lifecycleObserver: MenuBarLayoutLifecycle?
    private var lifecycleEvents: [String: Int] = [:]
    private var statusWindowObservers: [NSObjectProtocol] = []
    private var topologyWatch: Task<Void, Never>?
    private var started = false
    private var manualArrangementActive = false
    private var systemSleeping = false
    private var displayReconfiguring = false
    private var recoveryRelayWork: Task<Void, Never>?
    private(set) var layoutHealth: MenuBarLayoutHealth?
    /// 用户刚完成一次拖动；短暂抑制自动恢复，避免和用户动作抢跑。
    private var lastUserReorderAt: TimeInterval = 0
    /// 拖放落下时另一项布局操作正在进行；操作结束后若目标分区没有变化就补做。
    private struct DeferredUserReorder {
        let iconID: String
        let zone: MenuBarIconMode
        let rawIndex: Int
        let zoneSnapshot: [String]
        let requestedAt: TimeInterval
    }
    private var deferredUserReorder: DeferredUserReorder?
    private(set) var boundaryRepairCount = 0
    private var layoutReason = "startup"
    private var layoutPhase = "observing"
    private var lastRepairDecision: [String: String] = [:]
    var onLayoutChanged: (() -> Void)?
    var isLayoutRecoveryActive: Bool { updatingIconID == "__reconciling_menu_bar_layout__" }
    private(set) var movementAttemptCount = 0
    private let moveExecutor = MenuBarMoveExecutor()
    private var automaticRecoveryActive = false
    private var recoveryEpoch: UInt64 = 0
    private var lastTransitionAt = ProcessInfo.processInfo.systemUptime
    private var recoveryAttempts: [String: (count: Int, next: Double)] = [:]
    private var lastAutomaticAction: [String: String] = [:]
    private var activationWork: Task<Void, Never>?
    var onBoundaryPositionRequired: ((Double) -> Void)?
    var onActivationFailed: (() -> Void)?
    var onWillActivate: (() -> Void)?
    private let logger = Logger(subsystem: "com.workbuddy.bindrive", category: "MenuBarIconHiding")

    init(anchorController: MenuBarHiddenAnchorController) {
        self.anchorController = anchorController
        Self.removeLegacyBoundaryArtifacts()
        let raw = UserDefaults.standard.dictionary(forKey: DefaultsKey.modes) as? [String: String] ?? [:]
        var didNormalizeLegacyModes = false
        modes = raw.reduce(into: [:]) { result, pair in
            guard let mode = MenuBarIconMode(rawValue: pair.value) else { return }
            if mode == .alwaysHidden { didNormalizeLegacyModes = true }
            result[pair.key] = mode.normalized
        }
        modesNormalizedAtLoad = didNormalizeLegacyModes
        if let data = UserDefaults.standard.data(forKey: DefaultsKey.positionPreferences),
           let decoded = try? PropertyListDecoder().decode(
               [String: MenuBarPositionPreferenceRecord].self,
               from: data
           ) {
            positionPreferences = decoded.mapValues { record in
                var copy = record
                copy.desiredMode = copy.desiredMode.normalized
                return copy
            }
        } else {
            positionPreferences = [:]
        }
        if let savedOrder = UserDefaults.standard.array(forKey: DefaultsKey.order) as? [String],
           !savedOrder.isEmpty {
            order = savedOrder
            orderSeeded = true
        }
        // 跨进程偏好写入可能因 cfprefsd 忙碌而长时间阻塞；一律放到后台，
        // 绝不在 init/主线程里同步执行（Build 334 启动卡死即此原因）。
    }

    /// 清理双分隔器时代遗留的自有偏好；分类与第三方首选位置全部保留。
    private nonisolated static func removeLegacyBoundaryArtifacts() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: LegacyDefaultsKey.boundariesConfigured)
        defaults.removeObject(forKey: LegacyDefaultsKey.permanentBoundaryPosition)
        defaults.removeObject(forKey: LegacyDefaultsKey.drawerBoundaryPosition)
    }

    var hiddenCount: Int { icons.filter { $0.mode != .visible }.count }

    func icons(in mode: MenuBarIconMode) -> [ManagedMenuBarIcon] {
        icons.filter { $0.mode == mode }
    }

    func moveFailed(for icon: ManagedMenuBarIcon) -> Bool {
        moveFailedIconIDs.contains(icon.id)
    }

    nonisolated static func statusSymbol(bundleID: String, identity: String) -> String? {
        let value = identity.lowercased()
        if bundleID == "com.apple.TextInputMenuAgent" { return "character.cursor.ibeam" }
        guard bundleID == "com.apple.controlcenter" else { return nil }
        if value.contains("wifi") || value.contains("wi-fi") { return "wifi" }
        if value.contains("battery") || value.contains("电池") { return "battery.100" }
        if value.contains("sound") || value.contains("声音") { return "speaker.wave.2" }
        if value.contains("bluetooth") { return "bluetooth" }
        if value.contains("focus") || value.contains("专注") { return "moon.fill" }
        if value.contains("clock") || value.contains("时钟") { return "clock" }
        if value.contains("nowplaying") || value.contains("播放") { return "play.circle" }
        if value.contains("user") || value.contains("用户") { return "person.crop.circle" }
        if value.contains("display") || value.contains("screen") { return "display" }
        if value.contains("音频和视频") { return "video" }
        return "switch.2"
    }

    func applicationIcon(for icon: ManagedMenuBarIcon) -> NSImage {
        if let symbol = Self.statusSymbol(bundleID: icon.bundleIdentifier, identity: icon.id + " " + icon.itemName),
           let image = NSImage(systemSymbolName: symbol, accessibilityDescription: icon.itemName) {
            return image
        }
        if let cached = applicationIcons[icon.bundleIdentifier] { return cached }
        let image: NSImage
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: icon.bundleIdentifier) {
            image = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            image = NSImage(systemSymbolName: "app", accessibilityDescription: icon.applicationName) ?? NSImage()
        }
        applicationIcons[icon.bundleIdentifier] = image
        return image
    }

    /// Accessibility exposes the live positions without screen-recording
    /// permission; WindowServer titles may be redacted during app launch.
    func resolveMainBoundaryPosition() async -> Double {
        await rescan(retaining: modes)
        let candidates = icons.filter { $0.mode != .visible && !Self.isInHiddenZone($0.frame) }
        guard let firstHidden = candidates.max(by: { $0.frame.maxX < $1.frame.maxX }) else {
            return MenuBarPositionBands.drawerBoundary - 1
        }
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let bounds = CGDisplayBounds(number.uint32Value)
            if bounds.intersects(firstHidden.frame) {
                return max(0, Double(bounds.maxX - firstHidden.frame.maxX)) + Double(NSStatusBar.system.thickness) + 14
            }
        }
        return MenuBarPositionBands.drawerBoundary - 1
    }

    func attachMainStatusItem(_ item: NSStatusItem) {
        anchorController.mainStatusItem = item
    }

    func prepareForLaunch() {
        shouldRestoreConfiguredLayout = Self.hasHiddenItems(in: modes)
        if shouldRestoreConfiguredLayout {
            anchorController.configure(hasPermanentItems: modes.values.contains(.alwaysHidden))
        } else { anchorController.remove() }
    }

    nonisolated static func hasHiddenItems(in modes: [String: MenuBarIconMode]) -> Bool {
        modes.values.contains { $0 != .visible }
    }

    func start() {
        guard !started else { return }
        started = true
        systemSleeping = false
        displayReconfiguring = false
        if modesNormalizedAtLoad {
            modesNormalizedAtLoad = false
            persistModes()
            persistPositionPreferences()
        }
        let lifecycle = MenuBarLayoutLifecycle { [weak self] event in
            guard let self, self.started else { return }
            self.lifecycleEvents[event.rawValue, default: 0] += 1
            self.layoutReason = event.rawValue
            self.recoveryEpoch &+= 1
            self.lastTransitionAt = ProcessInfo.processInfo.systemUptime
            if Self.shouldCancelMoveExecutor(for: event, manualArrangementActive: self.manualArrangementActive) {
                self.moveExecutor.cancel()
            }
            switch event {
            case .sleep:
                self.systemSleeping = true
                self.backgroundReconciliationWork?.cancel()
                self.recoveryRelayWork?.cancel()
                self.anchorController.suspend()
                self.layoutPhase = "sleeping"
                self.publishLayoutReport()
            case .wake, .screenWake:
                self.systemSleeping = false
                self.scheduleBackgroundReconciliation(reason: event.rawValue)
            case .displayReconfigurationBegan:
                self.displayReconfiguring = true
                self.backgroundReconciliationWork?.cancel()
                self.recoveryRelayWork?.cancel()
                self.layoutPhase = "display-reconfiguring"
                self.publishLayoutReport()
            case .displayReconfigurationEnded:
                self.displayReconfiguring = false
                self.scheduleBackgroundReconciliation(reason: event.rawValue)
            case .space, .screen, .application:
                self.scheduleBackgroundReconciliation(reason: event.rawValue)
            }
        }
        lifecycleObserver = lifecycle
        lifecycle.start()
        for name in [NSWindow.didMoveNotification, NSWindow.didChangeScreenNotification,
                     NSWindow.didChangeOcclusionStateNotification] {
            statusWindowObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let window = notification.object as? NSWindow else { return }
                Task { @MainActor in
                    guard let self, self.started, self.updatingIconID == nil,
                          self.anchorController.mainStatusItem?.button?.window?.windowNumber == window.windowNumber else { return }
                    self.scheduleBackgroundReconciliation(reason: "status item geometry")
                }
            })
        }
        topologyWatch = Task { @MainActor [weak self] in
            var previous = ""
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, self.started else { return }
                guard !self.systemSleeping, !self.displayReconfiguring, self.updatingIconID == nil else { continue }
                // Cheap WindowServer inventory only; AX scans occur on change.
                let current = MenuBarWindowBridge.windows().map {
                    "\($0.windowID):\($0.frame):\($0.onScreen)"
                }.joined(separator: "|")
                if (!previous.isEmpty && previous != current)
                    || (self.layoutHealth?.policySatisfied == false && MenuBarPointerLease.inputIsQuiet) {
                    self.scheduleBackgroundReconciliation(reason: "status item inventory changed")
                }
                previous = current
            }
        }
        if shouldRestoreConfiguredLayout {
            startupWork = Task { @MainActor [weak self] in
                guard let self, self.started, !Task.isCancelled else { return }
                await reconcileLayout()
                shouldRestoreConfiguredLayout = false
                // Cold launch can precede AppKit's final item attachment.
                self.scheduleBackgroundReconciliation(reason: "startup settled")
            }
        } else {
            refresh()
        }
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.started else { return }
                if Self.hasHiddenItems(in: self.modes) {
                    self.scheduleBackgroundReconciliation(reason: "application launched")
                } else {
                    self.refresh()
                }
            }
        })
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.started, !Task.isCancelled else { return }
                self.scheduleBackgroundReconciliation(reason: "application terminated")
            }
        })
    }

    /// Called only by application termination, after stop cancelled scheduling.
    func finishMovementShutdown() -> Bool { moveExecutor.finishShutdown() }

    func stop() {
        started = false
        recoveryEpoch &+= 1
        moveExecutor.cancel()
        lifecycleObserver?.stop()
        lifecycleObserver = nil
        statusWindowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        statusWindowObservers.removeAll()
        topologyWatch?.cancel()
        topologyWatch = nil
        activationWork?.cancel()
        startupWork?.cancel()
        startupWork = nil
        mirroredMenuWork?.cancel()
        mirroredMenuWork = nil
        expandedMenuIconID = nil
        mirroredMenuItems = []
        isLoadingMirroredMenu = false
        backgroundReconciliationWork?.cancel()
        backgroundReconciliationWork = nil
        recoveryRelayWork?.cancel()
        recoveryRelayWork = nil
        displayReconfiguring = false
        reconciliationRequested = false
        preferenceWork?.cancel()
        preferenceWork = nil
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        scanGeneration += 1
        isRefreshing = false
        newIconIDs.removeAll()
        anchorController.remove()
        layoutPhase = "stopped"
        layoutHealth = nil
        publishLayoutReport()
    }

    private func scheduleBackgroundReconciliation(reason: String) {
        guard started, !systemSleeping, !displayReconfiguring else { return }
        layoutReason = reason
        // A new notification may debounce a pending check, but must never
        // cancel a boundary repair halfway through removing/recreating items.
        if backgroundReconciliationIsRunning {
            reconciliationRequested = true
            return
        }
        backgroundReconciliationWork?.cancel()
        backgroundReconciliationWork = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            guard let self, self.started, !self.systemSleeping, !self.displayReconfiguring else { return }
            self.backgroundReconciliationIsRunning = true
            defer {
                self.backgroundReconciliationIsRunning = false
                self.backgroundReconciliationWork = nil
            }
            self.logger.info("Background layout check: \(reason, privacy: .public)")
            await self.reconcileLayout()
            // Layout after wake/Space transitions can settle after the first
            // notification. Recheck in a bounded window, never reveal to poll.
            for delay in [1.0, 2.0] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard self.started, !self.systemSleeping, !self.displayReconfiguring else { return }
                await self.reconcileLayout()
            }
        }
    }

    func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        isAccessibilityTrusted = AXIsProcessTrustedWithOptions(options)
        if !isAccessibilityTrusted { statusMessage = "请在系统设置中允许 BinDrive 使用辅助功能" }
    }

    func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func refresh() {
        isAccessibilityTrusted = AXIsProcessTrusted()
        guard isAccessibilityTrusted else {
            icons = []
            elements = [:]
            statusMessage = "需要辅助功能权限，不会申请屏幕录制"
            return
        }
        guard !isRefreshing, updatingIconID == nil else { return }
        isRefreshing = true
        let generation = scanGeneration
        let applications = applicationSnapshots()
        let savedModes = modes
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .utility) {
                Self.scan(applications: applications, modes: savedModes)
            }.value
            guard let self else { return }
            guard generation == scanGeneration else { return }
            applyScanResult(result)
            refreshLayoutHealth()
            updateLayoutStatus()
            lastError = nil
            isRefreshing = false
            publishLayoutReport()
        }
    }

    private func applicationSnapshots() -> [ApplicationSnapshot] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
            return ApplicationSnapshot(
                pid: app.processIdentifier,
                bundleIdentifier: app.bundleIdentifier ?? "pid.\(app.processIdentifier)",
                name: app.localizedName ?? app.bundleIdentifier ?? "未知应用"
            )
        }
    }

    nonisolated static func shouldCancelMoveExecutor(
        for event: MenuBarLayoutLifecycle.Event,
        manualArrangementActive: Bool
    ) -> Bool {
        if event == .application && manualArrangementActive {
            return false
        }
        return true
    }

    nonisolated static func stableMenuIdentity(bundleID: String, identifier: String, title: String, description: String, index: Int) -> String {
        if bundleID == "com.apple.TextInputMenuAgent", index == 0 {
            return bundleID + "|input-source-status"
        }
        // Titles/descriptions include unread counts and other dynamic text.
        // They label an item; they cannot establish its persistent identity.
        return bundleID + "|" + (identifier.isEmpty ? "item-\(index)" : identifier)
    }

    /// Preserve an exact historical configured label without guessing a
    /// migration when multiple items belong to an app.
    nonisolated static func resolveScannedIdentity(
        bundleID: String,
        identifier: String,
        title: String,
        description: String,
        appName: String,
        index: Int,
        itemCount: Int,
        modes: [String: MenuBarIconMode]
    ) -> String {
        let canonicalID = stableMenuIdentity(
            bundleID: bundleID,
            identifier: identifier,
            title: title,
            description: description,
            index: index
        )
        guard identifier.isEmpty, modes[canonicalID] == nil else { return canonicalID }
        let legacyID = bundleID + "|" + ([title, description].first { !$0.isEmpty } ?? "item-\(index)")
        if modes[legacyID] != nil { return legacyID }
        if itemCount == 1, !appName.isEmpty {
            let appNameLegacyID = bundleID + "|" + appName
            if modes[appNameLegacyID] != nil { return appNameLegacyID }
        }
        return canonicalID
    }

    nonisolated static func canonicalMenuIcons(_ candidates: [ManagedMenuBarIcon], modes: [String: MenuBarIconMode]) -> [ManagedMenuBarIcon] {
        var result: [ManagedMenuBarIcon] = []
        for icon in candidates {
            if let windowID = icon.windowID,
               let index = result.firstIndex(where: { $0.ownerPID == icon.ownerPID && $0.windowID == windowID }) {
                // A retained, explicitly classified identity wins over a new
                // AX label for the same physical status-item window.
                if modes[result[index].id] == nil && modes[icon.id] != nil { result[index] = icon }
            } else { result.append(icon) }
        }
        return result
    }

    nonisolated private static func scan(
        applications: [ApplicationSnapshot],
        modes: [String: MenuBarIconMode]
    ) -> ScanResult {
        var found: [ManagedMenuBarIcon] = []
        var foundElements: [String: AXUIElement] = [:]
        let menuBarWindows = MenuBarWindowBridge.windows()

        for app in applications {
            let root = AXUIElementCreateApplication(app.pid)
            AXUIElementSetMessagingTimeout(root, 0.08)
            guard let extras: AXUIElement = value(root, attribute: "AXExtrasMenuBar"),
                  let children: [AXUIElement] = value(extras, attribute: kAXChildrenAttribute) else { continue }
            let menuItems = children.filter { element in
                let role: String = value(element, attribute: kAXRoleAttribute) ?? ""
                return role == kAXMenuBarItemRole as String || role == "AXMenuExtra"
            }
            for (index, element) in menuItems.enumerated() {
                guard let frame = elementFrame(element), frame.width > 0 else { continue }
                let identifier: String = value(element, attribute: kAXIdentifierAttribute) ?? ""
                let title: String = value(element, attribute: kAXTitleAttribute) ?? ""
                let description: String = value(element, attribute: kAXDescriptionAttribute) ?? ""
                let appName = app.name
                let name = app.bundleIdentifier == "com.apple.TextInputMenuAgent" && index == 0
                    ? "系统输入法切换"
                    : ([title, description, appName].first { !$0.isEmpty } ?? appName)
                let bundleID = app.bundleIdentifier
                let id = resolveScannedIdentity(
                    bundleID: bundleID,
                    identifier: identifier,
                    title: title,
                    description: description,
                    appName: appName,
                    index: index,
                    itemCount: menuItems.count,
                    modes: modes
                )
                let matchedWindow = MenuBarWindowBridge.bestMatch(
                    ownerPID: app.pid,
                    frame: frame,
                    in: menuBarWindows
                )
                let icon = ManagedMenuBarIcon(
                    id: id,
                    ownerPID: app.pid,
                    bundleIdentifier: bundleID,
                    applicationName: appName,
                    itemName: name,
                    frame: matchedWindow?.frame ?? frame,
                    windowID: matchedWindow?.windowID,
                    windowTitle: matchedWindow?.title ?? "",
                    mode: modes[id] ?? .visible
                )
                found.append(icon)
                foundElements[id] = element
            }
        }
        let canonical = canonicalMenuIcons(found, modes: modes)
        let ids = Set(canonical.map(\.id))
        return ScanResult(icons: canonical.sorted { $0.frame.minX < $1.frame.minX }, elements: foundElements.filter { ids.contains($0.key) })
    }

    // MARK: - 隐藏区判定（与屏幕几何直接比较，不再依赖共享分隔器）

    /// 菜单栏项目窗口不与任何屏幕相交即视为已隐藏。
    nonisolated static func isInHiddenZone(_ frame: CGRect, screens: [CGRect]) -> Bool {
        !screens.contains { $0.intersects(frame) }
    }

    nonisolated static func isInHiddenZone(_ frame: CGRect) -> Bool {
        let screens = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return CGDisplayBounds(display.uint32Value)
        }
        return isInHiddenZone(frame, screens: screens)
    }

    // MARK: - 用户顺序（纯函数，可单测）

    /// 首次升级生成初始顺序：分区优先级 + 段内物理从左到右，即“当前菜单栏的样子”。
    nonisolated static func seededOrder(
        icons: [ManagedMenuBarIcon],
        modes: [String: MenuBarIconMode]
    ) -> [String] {
        var result: [String] = []
        for mode in MenuBarIconMode.displayOrder {
            let zoneIcons = icons
                .filter { (modes[$0.id] ?? .visible) == mode }
                .sorted { $0.frame.minX < $1.frame.minX }
            result.append(contentsOf: zoneIcons.map(\.id))
        }
        return result
    }

    /// 拖放落点 → 新顺序与新分类。rawIndex 是目标分区移除被拖项之前的展示下标；
    /// 同区内向后移动时按惯例减一。纯函数，不触碰任何运行状态。
    ///
    /// `displayedIDs` 是面板当前真正画出来的图标。顺序表里还留着未运行应用的条目，
    /// 面板的下标只数在场的图标；两者混用会把图标插进一堆不可见条目中间，落点错位。
    /// 这里先在“在场图标”里确定左右邻居，再把被拖项挪到邻居旁边，其余条目相对顺序不变。
    /// 传 nil 表示顺序表里的条目全部在场。
    nonisolated static func applyingReorder(
        order: [String],
        modes: [String: MenuBarIconMode],
        iconID: String,
        toZone: MenuBarIconMode,
        rawIndex: Int,
        displayedIDs: Set<String>? = nil
    ) -> (order: [String], modes: [String: MenuBarIconMode]) {
        // 两态归并：落区比较与写入一律使用归并后的模式，遗留 alwaysHidden 视作 drawer。
        let targetZone = toZone.normalized
        let currentZone = (modes[iconID] ?? .visible).normalized
        let isDisplayed: (String) -> Bool = { id in displayedIDs?.contains(id) ?? true }
        let shownBefore = order.filter { (modes[$0] ?? .visible).normalized == targetZone && isDisplayed($0) }
        var target = max(0, rawIndex)
        if currentZone == targetZone, let oldIndex = shownBefore.firstIndex(of: iconID), oldIndex < target {
            target -= 1
        }
        let shownNeighbors = shownBefore.filter { $0 != iconID }
        target = min(target, shownNeighbors.count)
        if currentZone == targetZone, shownBefore.firstIndex(of: iconID) == target {
            // 在场图标的相对位置没变：不改顺序表，也不触发物理移动。
            return (order, modes)
        }
        var newModes = modes
        newModes[iconID] = targetZone
        var newOrder: [String] = []
        for mode in MenuBarIconMode.displayOrder {
            var zoneIDs = order.filter { (newModes[$0] ?? .visible).normalized == mode && $0 != iconID }
            if mode == targetZone {
                let insertion: Int
                if target < shownNeighbors.count, let successor = zoneIDs.firstIndex(of: shownNeighbors[target]) {
                    insertion = successor
                } else if target > 0, let predecessor = zoneIDs.firstIndex(of: shownNeighbors[target - 1]) {
                    insertion = predecessor + 1
                } else {
                    insertion = min(target, zoneIDs.count)
                }
                zoneIDs.insert(iconID, at: insertion)
            }
            newOrder.append(contentsOf: zoneIDs)
        }
        // order 里从未见过的 id（理论上不发生）兜底追加，绝不丢条目。
        for id in order where !newOrder.contains(id) {
            newOrder.append(id)
        }
        return (newOrder, newModes)
    }

    /// 新出现的图标插入顺序数组的位置：可见区按物理 minX 找到对应邻里，
    /// 其他分区追加到该分区末尾。插入本身不触发任何物理移动。
    nonisolated static func insertionIndex(
        in order: [String],
        modes: [String: MenuBarIconMode],
        icons: [ManagedMenuBarIcon],
        for newIcon: ManagedMenuBarIcon
    ) -> Int {
        let zone = modes[newIcon.id] ?? .visible
        let zoneIDs = order.filter { (modes[$0] ?? .visible) == zone }
        if zone == .visible {
            let framesByID = Dictionary(uniqueKeysWithValues: icons.map { ($0.id, $0.frame.minX) })
            for id in zoneIDs {
                guard let memberX = framesByID[id] else { continue }
                if memberX > newIcon.frame.minX {
                    return order.firstIndex(of: id) ?? order.count
                }
            }
        }
        if let lastZoneID = zoneIDs.last, let lastIndex = order.firstIndex(of: lastZoneID) {
            return lastIndex + 1
        }
        // 分区为空：插到下一个非空分区之前，否则追加到末尾。
        guard let zonePosition = MenuBarIconMode.displayOrder.firstIndex(of: zone) else { return order.count }
        for laterMode in MenuBarIconMode.displayOrder[(zonePosition + 1)...] {
            if let firstLater = order.first(where: { (modes[$0] ?? .visible) == laterMode }),
               let index = order.firstIndex(of: firstLater) {
                return index
            }
        }
        return order.count
    }

    /// 顺序数组 → 每个 id 的 (段内下标, 段内总数)，供首选位置写入使用。
    nonisolated static func orderPositions(
        order: [String],
        modes: [String: MenuBarIconMode]
    ) -> [String: (index: Int, count: Int)] {
        var result: [String: (index: Int, count: Int)] = [:]
        for mode in MenuBarIconMode.displayOrder {
            let zoneIDs = order.filter { (modes[$0] ?? .visible) == mode }
            for (index, id) in zoneIDs.enumerated() {
                result[id] = (index, zoneIDs.count)
            }
        }
        return result
    }

    /// “始终显示”一行以菜单栏真实的左右顺序为准。系统自己挪位、自动恢复、用户在
    /// 菜单栏里 ⌘ 拖动都会改变物理顺序；顺序表若不跟随，面板画的就不是菜单栏的样子，
    /// 之后的拖动会按一组互相矛盾的邻居去校验，必然失败并回滚。
    /// 只重排在屏上的可见图标，它们在顺序表里占用的槽位不变，其余条目原地不动。
    nonisolated static func aligningVisibleOrder(
        order: [String],
        modes: [String: MenuBarIconMode],
        icons: [ManagedMenuBarIcon],
        isOffScreen: (CGRect) -> Bool
    ) -> [String] {
        var minXByID: [String: CGFloat] = [:]
        for icon in icons where icon.windowID != nil && !isOffScreen(icon.frame)
            && (modes[icon.id] ?? .visible).normalized == .visible {
            minXByID[icon.id] = icon.frame.minX
        }
        let slots = order.indices.filter { minXByID[order[$0]] != nil }
        guard slots.count > 1 else { return order }
        let current = slots.map { order[$0] }
        let physical = current.enumerated().sorted { lhs, rhs in
            let left = minXByID[lhs.element]!, right = minXByID[rhs.element]!
            return left != right ? left < right : lhs.offset < rhs.offset
        }.map(\.element)
        guard physical != current else { return order }
        var result = order
        for (slot, id) in zip(slots, physical) { result[slot] = id }
        return result
    }

    /// 既不在场、用户也从未分类过的条目不承载任何意图：重新出现时本来就按物理位置插入。
    /// 身份里带动态文字的图标（同步进度、未读数）每变一次就留下一条，这里一并清掉。
    nonisolated static func pruningUnclassifiedAbsentIDs(
        order: [String],
        modes: [String: MenuBarIconMode],
        presentIDs: Set<String>
    ) -> [String] {
        order.filter { presentIDs.contains($0) || modes[$0] != nil }
    }

    // MARK: - 打开收纳图标

    func activate(_ icon: ManagedMenuBarIcon, button: MenuActivationButton = .primary) {
        guard updatingIconID == nil else { return }
        guard NSRunningApplication(processIdentifier: icon.ownerPID)?.bundleIdentifier == icon.bundleIdentifier else {
            lastError = "应用已重新启动，请刷新收纳列表"
            refresh()
            return
        }
        updatingIconID = icon.id
        onWillActivate?()
        activationWork = Task { @MainActor [weak self] in
            guard let self else { return }
            let pointerBefore = CGEvent(source: nil)?.location
            var route = "prepare"
            var opened = false
            defer {
                if started && Self.hasHiddenItems(in: modes) { anchorController.collapse() }
                else { anchorController.remove() }
                let pointerAfter = CGEvent(source: nil)?.location
                UserDefaults.standard.set([
                    "item": icon.id, "route": route, "opened": opened,
                    "button": button.rawValue,
                    "pointerUnchanged": pointerBefore == pointerAfter,
                    "dragAttemptCount": movementAttemptCount,
                    "date": Date().description,
                ], forKey: "menu-bar-icon-hiding.last-activation")
                activationWork = nil
                finishLayoutOperation()
            }
            do {
                // Native menus need an on-screen anchor. Only change our own
                // spacer width; never drag or change another app's saved order.
                anchorController.prepare()
                try await Task.sleep(for: .milliseconds(250))
                await rescan(retaining: modes)
                guard let latest = icons.first(where: { $0.id == icon.id }),
                      latest.ownerPID == icon.ownerPID,
                      !Self.isInHiddenZone(latest.frame) else {
                    throw NSError(domain: "BinDrive.MenuBar", code: 33,
                                  userInfo: [NSLocalizedDescriptionKey: "屏幕空间不足，无法显示该图标的原生菜单"])
                }
                let baseline = MenuBarWindowBridge.visibleContentWindowIDs(ownerPID: icon.ownerPID)
                func presentedWindows() -> Set<CGWindowID> {
                    MenuBarWindowBridge.visibleContentWindowIDs(ownerPID: icon.ownerPID).subtracting(baseline)
                }
                if button == .primary {
                    route = "accessibility"
                    let result = elements[icon.id].map { AXUIElementPerformAction($0, kAXPressAction as CFString) }
                    logger.info("Menu activation AX result: \(result?.rawValue ?? -1), item: \(icon.id, privacy: .public)")
                    if result == .success { try await Task.sleep(for: .milliseconds(350)) }
                }
                if presentedWindows().isEmpty {
                    route = "window-event"
                    try await clickMenuBarWindow(for: latest, button: button)
                }
                for _ in 0..<12 {
                    try await Task.sleep(for: .milliseconds(100))
                    if !presentedWindows().isEmpty { opened = true; break }
                }
                guard opened else {
                    throw NSError(domain: "BinDrive.MenuBar", code: 34,
                                  userInfo: [NSLocalizedDescriptionKey: "未能打开“\(icon.applicationName)”的菜单，请重试"])
                }
                lastError = nil
                logger.info("Native menu opened using \(route, privacy: .public): \(icon.id, privacy: .public)")
                // Keep the native anchor visible while its menu is being used.
                // Do not collapse on a fixed timeout during user interaction.
                let initialMenuWindows = presentedWindows()
                var absentCount = 0
                while absentCount < 2 {
                    try await Task.sleep(for: .milliseconds(200))
                    absentCount = MenuBarWindowBridge.visibleContentWindowIDs(ownerPID: icon.ownerPID).isDisjoint(with: initialMenuWindows) ? absentCount + 1 : 0
                }
            } catch is CancellationError {
                // Shutdown owns removal of the boundary.
            } catch {
                lastError = error.localizedDescription
                logger.error("Native menu activation failed: \(error.localizedDescription, privacy: .public)")
                onActivationFailed?()
            }
        }
    }

    // MARK: - 页签内展开的原生菜单镜像

    /// 隐藏图标的原生菜单镜像项。常驻菜单（NSMenu 即时填充）的 element 一直有效；
    /// “开屏抓拍”来的菜单在取消后 element 失效，靠 indexPath 重开菜单导航执行。
    struct MirroredMenuItem: Identifiable, @unchecked Sendable {
        /// 在真实菜单子数组里的原始下标路径（分隔线也占下标，保证重开导航对齐）。
        let indexPath: [Int]
        var id: Int { indexPath.reduce(3) { $0 &* 31 &+ $1 } }
        let title: String
        let isEnabled: Bool
        let isChecked: Bool
        let isSeparator: Bool
        var children: [MirroredMenuItem]
        let element: AXUIElement
    }

    /// AXUIElement 跨并发隔离域的装箱；HIServices 的 AX 调用本身可在任意线程安全执行。
    struct SendableAXElement: @unchecked Sendable {
        let element: AXUIElement
    }

    private(set) var expandedMenuIconID: String?
    private(set) var mirroredMenuButton: MenuActivationButton = .primary
    private(set) var mirroredMenuItems: [MirroredMenuItem] = []
    private(set) var isLoadingMirroredMenu = false
    private var mirroredMenuWork: Task<Void, Never>?

    /// 点图标：左键先读常驻菜单树，右键的副菜单通常只在真正右键时生成，直接抓拍。
    /// 抓拍失败时回退屏上原生菜单，按键类型保持一致。
    func toggleMirroredMenu(for icon: ManagedMenuBarIcon, button: MenuActivationButton = .primary) {
        if expandedMenuIconID == icon.id, mirroredMenuButton == button {
            collapseMirroredMenu()
            return
        }
        collapseMirroredMenu()
        guard icon.mode != .visible, updatingIconID == nil else { return }
        expandedMenuIconID = icon.id
        mirroredMenuButton = button
        isLoadingMirroredMenu = true
        updatingIconID = icon.id
        let iconID = icon.id
        var route = button == .primary ? "snapshot" : "capture-secondary"
        mirroredMenuWork = Task { @MainActor [weak self] in
            guard let self else { return }
            var handedOffToActivation = false
            defer {
                UserDefaults.standard.set(
                    ["item": iconID, "route": route, "button": button.rawValue, "date": Date().description],
                    forKey: "menu-bar-icon-hiding.last-mirrored-menu"
                )
                if self.expandedMenuIconID == iconID { self.isLoadingMirroredMenu = false }
                if !handedOffToActivation {
                    self.finishLayoutOperation()
                }
            }
            if button == .primary, let element = self.elements[iconID],
               let items = await Self.mirroredMenuSnapshotOffMain(SendableAXElement(element: element)) {
                self.presentMirroredMenu(items, for: iconID)
                return
            }
            route = button == .primary ? "capture-offscreen" : "capture-secondary-offscreen"
            if let items = await self.captureMirroredMenu(iconID: iconID, button: button, useAnchor: false) {
                self.presentMirroredMenu(items, for: iconID)
                return
            }
            route = button == .primary ? "capture-anchor" : "capture-secondary-anchor"
            if let items = await self.captureMirroredMenu(iconID: iconID, button: button, useAnchor: true) {
                self.presentMirroredMenu(items, for: iconID)
                return
            }
            route = "fallback-native"
            guard self.expandedMenuIconID == iconID, !Task.isCancelled else { return }
            self.collapseMirroredMenu()
            handedOffToActivation = true
            self.finishLayoutOperation()
            self.activate(icon, button: button)
        }
    }

    private func presentMirroredMenu(_ items: [MirroredMenuItem], for iconID: String) {
        guard expandedMenuIconID == iconID else { return }
        mirroredMenuItems = items
        isLoadingMirroredMenu = false
    }

    func collapseMirroredMenu() {
        mirroredMenuWork?.cancel()
        mirroredMenuWork = nil
        expandedMenuIconID = nil
        mirroredMenuItems = []
        isLoadingMirroredMenu = false
    }

    /// 执行镜像菜单项：常驻菜单直接按；抓拍菜单按原始下标路径重开导航按下（先离屏后上屏）。
    /// 全部失败退回屏上原生菜单。
    func performMirroredMenuItem(_ item: MirroredMenuItem) {
        guard let iconID = expandedMenuIconID,
              let icon = icons.first(where: { $0.id == iconID }) else {
            collapseMirroredMenu()
            return
        }
        let button = mirroredMenuButton
        collapseMirroredMenu()
        guard updatingIconID == nil else { return }
        updatingIconID = icon.id
        mirroredMenuWork = Task { @MainActor [weak self] in
            guard let self else { return }
            var handedOffToActivation = false
            defer {
                if !handedOffToActivation {
                    self.finishLayoutOperation()
                }
            }
            if button == .primary,
               AXUIElementPerformAction(item.element, kAXPressAction as CFString) == .success {
                handedOffToActivation = true
                self.finishLayoutOperation()
                self.refresh()
                return
            }
            var pressed = await self.pressMirroredItem(icon: icon, indexPath: item.indexPath,
                title: item.title, button: button, useAnchor: false)
            if !pressed, !Task.isCancelled {
                pressed = await self.pressMirroredItem(icon: icon, indexPath: item.indexPath,
                    title: item.title, button: button, useAnchor: true)
            }
            guard !Task.isCancelled else { return }
            if pressed {
                handedOffToActivation = true
                self.finishLayoutOperation()
                self.refresh()
                return
            }
            handedOffToActivation = true
            self.finishLayoutOperation()
            self.activate(icon, button: button)
        }
    }

    /// 抓拍菜单：按下状态项等菜单填充，读出后立刻取消。useAnchor 时先展开隐藏锚点把图标送上屏。
    private func captureMirroredMenu(iconID: String, button: MenuActivationButton, useAnchor: Bool) async -> [MirroredMenuItem]? {
        if useAnchor {
            anchorController.prepare()
            try? await Task.sleep(for: .milliseconds(250))
            await rescan(retaining: modes)
        }
        defer {
            if useAnchor {
                if Self.hasHiddenItems(in: modes) { anchorController.collapse() } else { anchorController.remove() }
            }
        }
        guard !Task.isCancelled, let element = elements[iconID] else { return nil }
        let box = SendableAXElement(element: element)
        if button == .primary {
            if let items = await Self.mirroredMenuSnapshotOffMain(box) { return items }
            _ = AXUIElementPerformAction(element, kAXPressAction as CFString)
            if let items = await pollMirroredMenu(box) { return items }
        }
        // 右键副菜单通常只在真正收到右键后生成；定向右键对屏外图标同样有效。
        if let icon = icons.first(where: { $0.id == iconID }), !Task.isCancelled {
            try? await clickMenuBarWindow(for: icon, button: button)
            if let items = await pollMirroredMenu(box) { return items }
        }
        await Self.cancelMirroredMenu(box)
        return nil
    }

    /// 轮询等菜单出现；出现即取消并返回抓拍到的条目。
    private func pollMirroredMenu(_ box: SendableAXElement) async -> [MirroredMenuItem]? {
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return nil }
            if let items = await Self.mirroredMenuSnapshotOffMain(box) {
                await Self.cancelMirroredMenu(box)
                return items
            }
        }
        return nil
    }

    /// 重开菜单并按下原始下标路径对应的菜单项；成功时菜单随动作自行关闭。
    /// 按下前核对标题，菜单内容变化时宁可失败回退，也不误点另一项。
    private func pressMirroredItem(icon: ManagedMenuBarIcon, indexPath: [Int], title: String,
                                   button: MenuActivationButton, useAnchor: Bool) async -> Bool {
        if useAnchor {
            anchorController.prepare()
            try? await Task.sleep(for: .milliseconds(250))
            await rescan(retaining: modes)
        }
        defer {
            if useAnchor {
                if Self.hasHiddenItems(in: modes) { anchorController.collapse() } else { anchorController.remove() }
            }
        }
        guard !Task.isCancelled, let element = elements[icon.id] else { return false }
        let box = SendableAXElement(element: element)
        if button == .primary {
            _ = AXUIElementPerformAction(element, kAXPressAction as CFString)
        } else {
            try? await clickMenuBarWindow(for: icon, button: button)
        }
        if await pressMirroredItemWhenMenuAppears(element: box, indexPath: indexPath, expectedTitle: title) {
            return true
        }
        if useAnchor {
            try? await clickMenuBarWindow(for: icon, button: button)
            if await pressMirroredItemWhenMenuAppears(element: box, indexPath: indexPath, expectedTitle: title) {
                return true
            }
        }
        await Self.cancelMirroredMenu(box)
        return false
    }

    private func pressMirroredItemWhenMenuAppears(element box: SendableAXElement, indexPath: [Int],
                                                  expectedTitle: String) async -> Bool {
        for _ in 0..<8 {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return false }
            if await Self.pressMirroredMenuItem(itemElement: box, indexPath: indexPath, expectedTitle: expectedTitle) {
                return true
            }
        }
        return false
    }

    /// 在刚打开的真实菜单里按原始下标路径定位并按下菜单项（单次尝试）。
    nonisolated private static func pressMirroredMenuItem(itemElement box: SendableAXElement,
                                                          indexPath: [Int], expectedTitle: String) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            guard let target = Self.menuItemElement(itemElement: box.element, indexPath: indexPath) else { return false }
            if !expectedTitle.isEmpty {
                let title: String = value(target, attribute: kAXTitleAttribute) ?? ""
                guard title == expectedTitle else { return false }
            }
            return AXUIElementPerformAction(target, kAXPressAction as CFString) == .success
        }.value
    }

    /// 取消已打开的菜单：先 AXCancel，仍开着则向属主进程补一个 ESC。
    nonisolated private static func cancelMirroredMenu(_ box: SendableAXElement) async {
        let itemElement = box.element
        _ = AXUIElementPerformAction(itemElement, kAXCancelAction as CFString)
        if let menu = menuElement(of: itemElement) {
            _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
        }
        try? await Task.sleep(for: .milliseconds(150))
        guard menuElement(of: itemElement) != nil else { return }
        var pid: pid_t = 0
        guard AXUIElementGetPid(itemElement, &pid) == .success else { return }
        let escapeDown = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true)
        let escapeUp = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: false)
        escapeDown?.postToPid(pid)
        try? await Task.sleep(for: .milliseconds(60))
        escapeUp?.postToPid(pid)
    }

    /// 状态项当前可读的菜单项（含一层子菜单）；菜单不存在、未填充或为空时返回 nil。
    nonisolated private static func mirroredMenuSnapshot(itemElement: AXUIElement) -> [MirroredMenuItem]? {
        guard let menu = menuElement(of: itemElement),
              let children: [AXUIElement] = value(menu, attribute: kAXChildrenAttribute) else { return nil }
        let items = children.enumerated().compactMap {
            mirroredItem(from: $0.element, indexPath: [$0.offset], depth: 0)
        }
        return items.isEmpty ? nil : items
    }

    nonisolated private static func mirroredMenuSnapshotOffMain(_ box: SendableAXElement) async -> [MirroredMenuItem]? {
        await Task.detached(priority: .userInitiated) {
            Self.mirroredMenuSnapshot(itemElement: box.element)
        }.value
    }

    /// 菜单元素：标准结构是状态项 AXChildren 里 role==AXMenu 的子节点；再试 AXMenu 属性兜底。
    nonisolated private static func menuElement(of itemElement: AXUIElement) -> AXUIElement? {
        if let children: [AXUIElement] = value(itemElement, attribute: kAXChildrenAttribute) {
            for child in children {
                let childRole: String = value(child, attribute: kAXRoleAttribute) ?? ""
                if childRole == kAXMenuRole as String { return child }
            }
        }
        return value(itemElement, attribute: "AXMenu")
    }

    nonisolated private static func mirroredItem(
        from element: AXUIElement,
        indexPath: [Int],
        depth: Int
    ) -> MirroredMenuItem? {
        let role: String = value(element, attribute: kAXRoleAttribute) ?? ""
        guard role == kAXMenuItemRole as String else {
            guard role == "AXSeparator" else { return nil }
            return MirroredMenuItem(indexPath: indexPath, title: "", isEnabled: false, isChecked: false,
                                    isSeparator: true, children: [], element: element)
        }
        let title: String = value(element, attribute: kAXTitleAttribute) ?? ""
        if title.isEmpty {
            // NSMenu 的分隔线在 AX 里是空标题菜单项。
            return MirroredMenuItem(indexPath: indexPath, title: "", isEnabled: false, isChecked: false,
                                    isSeparator: true, children: [], element: element)
        }
        let enabled: Bool = value(element, attribute: kAXEnabledAttribute) ?? true
        let mark: String = value(element, attribute: "AXMenuItemMarkChar") ?? ""
        var children: [MirroredMenuItem] = []
        if depth < 1, let submenuElements = submenuChildElements(of: element) {
            children = submenuElements.enumerated().compactMap {
                mirroredItem(from: $0.element, indexPath: indexPath + [$0.offset], depth: depth + 1)
            }
        }
        return MirroredMenuItem(indexPath: indexPath, title: title, isEnabled: enabled, isChecked: !mark.isEmpty,
                                isSeparator: false, children: children, element: element)
    }

    nonisolated private static func submenuChildElements(of element: AXUIElement) -> [AXUIElement]? {
        guard let children: [AXUIElement] = value(element, attribute: kAXChildrenAttribute) else { return nil }
        for child in children {
            let childRole: String = value(child, attribute: kAXRoleAttribute) ?? ""
            if childRole == kAXMenuRole as String {
                return value(child, attribute: kAXChildrenAttribute)
            }
        }
        return nil
    }

    /// 按原始下标路径在刚打开的真实菜单里定位菜单项元素。
    nonisolated private static func menuItemElement(itemElement: AXUIElement, indexPath: [Int]) -> AXUIElement? {
        guard let first = indexPath.first,
              let menu = menuElement(of: itemElement),
              let children: [AXUIElement] = value(menu, attribute: kAXChildrenAttribute),
              children.indices.contains(first) else { return nil }
        var element = children[first]
        for index in indexPath.dropFirst() {
            guard let submenu = submenuChildElements(of: element), submenu.indices.contains(index) else { return nil }
            element = submenu[index]
        }
        return element
    }

    // MARK: - 分类持久化；异常位置由自动恢复处理

    func setMode(_ mode: MenuBarIconMode, for icon: ManagedMenuBarIcon) {
        guard mode != icon.mode else { return }
        let previousMode = icon.mode
        modes[icon.id] = mode
        // 菜单改分类等价于拖到目标分区末尾，保持顺序数组与分类一致。
        order.removeAll { $0 == icon.id }
        let insertion = Self.insertionIndex(in: order, modes: modes, icons: icons, for: icon)
        order.insert(icon.id, at: min(insertion, order.count))
        if let index = icons.firstIndex(where: { $0.id == icon.id }) { icons[index].mode = mode }
        icons.sort(by: iconSortComparator)
        persistModes()
        persistOrder()
        statusMessage = "分类已保存；点击 BinDrive 主图标访问收纳区"
        Task { @MainActor [weak self] in
            guard let self else { return }
            let written = await savePreferredPosition(for: icon, mode: mode, previousMode: previousMode)
            if !written { lastError = "分类已保存，暂时未完成位置调整；稍后自动恢复" }
            await reconcileLayout()
        }
    }

    // MARK: - 用户拖拽重排（面板手势触发，非自动路径）

    func containsIcon(_ id: String) -> Bool {
        icons.contains { $0.id == id }
    }

    /// 面板拖放的统一入口：先落状态（顺序+分类持久化、列表立即重排），
    /// 再按需执行一次定向 ⌘ 拖动并整段重写首选位置。
    func userReordered(iconID: String, toZone: MenuBarIconMode, rawIndex: Int) {
        guard updatingIconID == nil else {
            // 后台核对随前台应用切换频繁运行。直接丢弃这次拖放，用户只会看到图标弹回去、
            // 没有任何提示；记下来，等当前操作结束后再应用。
            deferredUserReorder = DeferredUserReorder(iconID: iconID, zone: toZone, rawIndex: rawIndex,
                zoneSnapshot: icons(in: toZone).map(\.id), requestedAt: ProcessInfo.processInfo.systemUptime)
            statusMessage = "正在核对菜单栏，随后应用本次拖动"
            return
        }
        lastUserReorderAt = ProcessInfo.processInfo.systemUptime
        guard let icon = icons.first(where: { $0.id == iconID }) else { return }
        let previousZone = modes[iconID] ?? .visible
        let result = Self.applyingReorder(
            order: order, modes: modes,
            iconID: iconID, toZone: toZone, rawIndex: rawIndex,
            displayedIDs: Set(icons.map(\.id))
        )
        guard result.order != order || result.modes[iconID] != previousZone else { return }
        let previousOrder = order
        let previousModes = modes
        order = result.order
        modes = result.modes
        newIconIDs.remove(iconID)
        if let index = icons.firstIndex(where: { $0.id == iconID }) {
            icons[index].mode = toZone
        }
        icons.sort(by: iconSortComparator)
        persistOrder()
        persistModes()
        updateLayoutStatus()
        // 在同一次主线程调用里占住操作标记并作废在途扫描。物理阶段若等到 Task 启动后
        // 才去占，中间插进来的核对会让它直接返回：顺序表已改、菜单栏没动，两边从此不一致。
        updatingIconID = icon.id
        scanGeneration += 1
        Task { @MainActor [weak self] in
            guard let self else { return }
            await applyReorderPhysically(icon: icon, from: previousZone, to: toZone,
                previousOrder: previousOrder, previousModes: previousModes)
        }
    }

    /// 拖放手势的物理阶段，调用方已占住 `updatingIconID`。仅本函数与首次整理命令会打开
    /// manualArrangementActive；自动恢复另有单项错侧事务，不执行全量排序；
    /// 两个分区都在屏外时此处不移动。
    private func applyReorderPhysically(icon: ManagedMenuBarIcon, from previousZone: MenuBarIconMode,
                                        to newZone: MenuBarIconMode,
                                        previousOrder: [String], previousModes: [String: MenuBarIconMode]) async {
        guard updatingIconID == icon.id else { return }
        let needsPhysicalMove = previousZone == .visible || newZone == .visible
        var moveFailure: String?
        if needsPhysicalMove {
            manualArrangementActive = true
            do {
                if previousZone != newZone {
                    try await moveOne(icon, to: newZone)
                }
                if newZone == .visible {
                    try await performVisibleReorderDrag(icon)
                }
                moveFailedIconIDs.remove(icon.id)
                lastError = nil
                statusMessage = "菜单栏顺序已更新"
            } catch {
                moveFailure = error is CancellationError ? "移动已取消" : error.localizedDescription
                logger.error("User-initiated reorder move failed for \(icon.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            manualArrangementActive = false
        } else {
            lastError = nil
            moveFailedIconIDs.remove(icon.id)
            statusMessage = "顺序已保存"
        }
        // 物理移动失败时回滚分类与顺序：分类和实际位置不一致会触发后续边界重建，
        // 连带把一批可见图标判成错侧，再逐个恢复。
        if let moveFailure {
            order = previousOrder
            modes = previousModes
            if let index = icons.firstIndex(where: { $0.id == icon.id }) {
                icons[index].mode = previousZone
            }
            icons.sort(by: iconSortComparator)
            persistOrder()
            persistModes()
            lastError = "“\(icon.applicationName)”排序未完成（\(moveFailure)），已恢复原设置"
            statusMessage = "菜单栏布局未变化"
            finishLayoutOperation()
            return
        }
        finishLayoutOperation()
        // 整段重写首选位置，App 重启后布局与面板顺序一致。
        for zone in Set([previousZone, newZone]) {
            for member in icons where member.mode == zone {
                let memberPreviousMode = member.id == icon.id ? previousZone : member.mode
                _ = await savePreferredPosition(for: member, mode: zone, previousMode: memberPreviousMode)
            }
        }
        await reconcileLayout()
    }

    /// 可见区内重排：落到新邻居的左缘（优先）或右缘，落点参照均为真实窗口。
    private func performVisibleReorderDrag(_ icon: ManagedMenuBarIcon) async throws {
        await rescan(retaining: modes)
        // 分类为可见但物理被甩进屏外隐藏区（App 重启落在折叠锚点左侧等）：
        // 先恢复到可见区再完成用户请求的排序。
        if let stranded = icons.first(where: { $0.id == icon.id }),
           stranded.windowID != nil,
           Self.isInHiddenZone(stranded.frame) {
            logger.info("Visible-classified icon is off-screen; bringing back before reorder: \(icon.id, privacy: .public)")
            try await performShowDrag(stranded)
        }
        if isVisibleOrderSatisfied(iconID: icon.id) { return }
        do {
            try await moveVisibleIconToOrder(iconID: icon.id, interEventDelay: 0.015)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // 邻居窗口可能在拖动期间重建或目标主线程短暂繁忙；刷新后拉长 down→up 保持时间再试一次。
            await rescan(retaining: modes)
            guard started, icons.contains(where: { $0.id == icon.id }) else { throw error }
            try await moveVisibleIconToOrder(iconID: icon.id, interEventDelay: 0.035)
        }
    }

    private func moveVisibleIconToOrder(iconID: String, interEventDelay: Double = 0.015) async throws {
        try await moveMenuBarWindow(iconID: iconID, target: .visibleOrder, interEventDelay: interEventDelay)
        let settled = try await waitForLayoutCondition {
            self.isVisibleOrderSatisfied(iconID: iconID)
        }
        guard settled else {
            throw NSError(domain: "BinDrive.MenuBar", code: 53,
                          userInfo: [NSLocalizedDescriptionKey: "系统没有接受本次顺序调整"])
        }
    }

    private func visibleReorderDestination(for iconID: String, windows: [MenuBarWindowReference]) -> (MenuBarWindowReference, CGFloat)? {
        let sequence = movableVisibleSequence()
        guard let index = sequence.firstIndex(where: { $0.id == iconID }) else { return nil }
        func window(_ icon: ManagedMenuBarIcon) -> MenuBarWindowReference? {
            windows.first { $0.windowID == icon.windowID && $0.ownerPID == icon.ownerPID && !Self.isInHiddenZone($0.frame) }
        }
        if let successor = sequence.dropFirst(index + 1).compactMap(window).first {
            return (successor, successor.frame.minX + 1)
        }
        if let predecessor = sequence.prefix(index).reversed().compactMap(window).first {
            return (predecessor, predecessor.frame.maxX - 1)
        }
        return mainMenuWindow(in: windows).map { ($0, $0.frame.maxX + 2) }
    }

    /// 时钟和控制中心由系统钉在最右侧，既不能当落点参照，也不可能被排到别的图标左边。
    /// 把它们算作邻居时，拖到行尾会以“时钟右侧”为落点，系统必然拒绝。
    private func movableVisibleSequence() -> [ManagedMenuBarIcon] {
        icons.filter { $0.mode == .visible && !MenuBarLayoutHealth.isFixedSystemItem(id: $0.id) }
    }

    /// 只与屏上真实邻居比较：被拖图标已在新顺序的相对位置上即视为满足，
    /// 满足时跳过物理拖动（面板顺序变化但物理布局已一致的情形）。
    private func isVisibleOrderSatisfied(iconID: String) -> Bool {
        let sequence = movableVisibleSequence()
        guard let sequenceIndex = sequence.firstIndex(where: { $0.id == iconID }) else { return false }
        let me = sequence[sequenceIndex]
        guard !Self.isInHiddenZone(me.frame) else { return false }
        if sequenceIndex > 0 {
            let predecessor = sequence[sequenceIndex - 1]
            if !Self.isInHiddenZone(predecessor.frame), predecessor.frame.minX >= me.frame.minX { return false }
        }
        if sequenceIndex + 1 < sequence.count {
            let successor = sequence[sequenceIndex + 1]
            if !Self.isInHiddenZone(successor.frame), me.frame.minX >= successor.frame.minX { return false }
        }
        return true
    }

    // MARK: - 布局读取（启动、App 启动/退出、刷新均不移动鼠标）

    /// 更新已保存的分区和列表；整体折叠只改变自有状态项宽度。
    func reconcileLayout() async {
        guard updatingIconID == nil else {
            reconciliationRequested = true
            return
        }
        updatingIconID = "__reconciling_menu_bar_layout__"
        scanGeneration += 1
        defer { finishLayoutOperation() }
        await reconcileLayoutWhileLocked()
    }

    private func finishLayoutOperation() {
        updatingIconID = nil
        isRefreshing = false
        if let deferred = deferredUserReorder {
            deferredUserReorder = nil
            // 下标是按落下那一刻的面板算的；分区内容变了就不能再套用，请用户重拖一次。
            let unchanged = icons(in: deferred.zone).map(\.id) == deferred.zoneSnapshot
                && containsIcon(deferred.iconID)
                && ProcessInfo.processInfo.systemUptime - deferred.requestedAt < 10
            if unchanged {
                userReordered(iconID: deferred.iconID, toZone: deferred.zone, rawIndex: deferred.rawIndex)
                // 补做的拖放占住了操作标记；它结束时会再走到这里处理待办的核对。
                if updatingIconID != nil { return }
            } else {
                lastError = "菜单栏刚刚发生变化，请重新拖动一次"
            }
        }
        if reconciliationRequested {
            reconciliationRequested = false
            Task { @MainActor [weak self] in
                guard let self, self.started else { return }
                await self.reconcileLayout()
            }
        }
    }

    /// 调用方持有操作标记；单项修改与全局核对共用同一操作生命周期。
    private func reconcileLayoutWhileLocked() async {
        reconciliationRequested = false
        guard started, !systemSleeping, !displayReconfiguring, !Task.isCancelled else { return }
        layoutPhase = "observing"
        let savedModes = modes
        guard AXIsProcessTrusted() else {
            layoutPhase = "permission-required"
            layoutHealth = MenuBarLayoutHealth(mainVisible: true, gateAdjacent: false,
                exposedHiddenIDs: [], misplacedVisibleIDs: [], fixedSystemIDs: [])
            statusMessage = "收纳需要辅助功能权限"
            publishLayoutReport()
            return
        }
        guard Self.hasHiddenItems(in: savedModes) else {
            anchorController.remove()
            await rescan(retaining: savedModes)
            statusMessage = "菜单栏图标全部显示"
            refreshLayoutHealth()
            publishLayoutReport()
            return
        }
        // Reposition only our own main item when visible peers ended up on
        // its left. No synthesized mouse movement is involved in this repair.
        await repairOwnBoundaryIfNeeded(retaining: savedModes)
        guard started, !systemSleeping, !displayReconfiguring, !Task.isCancelled else { return }
        anchorController.configure(hasPermanentItems: savedModes.values.contains(.alwaysHidden))
        await anchorController.settle()
        guard started, !systemSleeping, !displayReconfiguring, !Task.isCancelled else { return }
        await rescan(retaining: savedModes)
        guard started, !systemSleeping, !displayReconfiguring, !Task.isCancelled else { return }
        refreshLayoutHealth()
        var recoveredAny = false
        if !(layoutHealth?.misplacedVisibleIDs.isEmpty ?? true) {
            recoveredAny = await recoverMisplacedVisibleItem(retaining: savedModes)
            refreshLayoutHealth()
        }
        // 同一次核对里只移动一项；刚恢复过可见项就让下一轮处理其余异常。
        if !recoveredAny, layoutHealth?.policySatisfied != true {
            recoveredAny = await recoverOneMisplacedItem(retaining: savedModes)
            refreshLayoutHealth()
        }
        layoutPhase = layoutHealth?.policySatisfied == true ? "healthy"
            : (lastAutomaticAction["result"] == "deferred-input" ? "waiting-for-input" : "recovery-pending")
        // A background geometry check cannot erase a failed user operation.
        // Explicit success/retry owns clearing its failure state.
        updateLayoutStatus()
        publishLayoutReport()
        if recoveredAny, layoutHealth?.policySatisfied == false {
            scheduleRecoveryRelay()
        }
    }

    /// 连续存在多项错侧时，每成功提交一项后间隔 1.5s 接力处理下一项，不必干等 15s 巡检。
    private func scheduleRecoveryRelay() {
        recoveryRelayWork?.cancel()
        recoveryRelayWork = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            guard let self, self.started, !self.systemSleeping, !self.displayReconfiguring else { return }
            self.recoveryRelayWork = nil
            if self.layoutHealth?.policySatisfied == false {
                await self.reconcileLayout()
            }
        }
    }

    private func repairOwnBoundaryIfNeeded(retaining savedModes: [String: MenuBarIconMode]) async {
        guard onBoundaryPositionRequired != nil, !manualArrangementActive else { return }
        await rescan(retaining: savedModes)
        for _ in 0..<3 {
            guard started, !systemSleeping, !Task.isCancelled else { return }
            refreshLayoutHealth()
            guard let mainWindow = anchorController.mainStatusItem?.button?.window,
                  let main = MenuBarWindowBridge.frame(for: CGWindowID(mainWindow.windowNumber)) else { return }
            let peers = icons.filter { $0.mode == .visible && !Self.isInHiddenZone($0.frame) && abs($0.frame.midY - main.midY) < 8 }
            let exposedIDs = Set(layoutHealth?.exposedHiddenIDs ?? [])
            let exposed = icons.filter { exposedIDs.contains($0.id) }
            guard let first = peers.min(by: { $0.frame.minX < $1.frame.minX }) else { return }
            let needsRepair = Self.requiresBoundaryRepair(main: main, peer: first.frame)
                || !exposed.isEmpty || layoutHealth?.mainVisible == false || layoutHealth?.gateAdjacent == false
            guard needsRepair else { return }
            // One spacer cannot separate interleaved third-party groups.
            // Preserve their positions and ask for an explicit arrangement.
            guard exposed.allSatisfy({ $0.frame.maxX <= first.frame.minX + 1 }) else { return }
            layoutPhase = "settling"
            // AppKit can briefly report intermediate positions while an app
            // starts or a display changes. Recheck the same obstruction before
            // removing the spacer and exposing the entire hidden group.
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await rescan(retaining: savedModes)
            guard started, !systemSleeping, !Task.isCancelled,
                  let latestMainWindow = anchorController.mainStatusItem?.button?.window,
                  let latestMain = MenuBarWindowBridge.frame(for: CGWindowID(latestMainWindow.windowNumber)),
                  let latestPeer = icons.first(where: { $0.id == first.id && $0.mode == .visible }),
                  !Self.isInHiddenZone(latestPeer.frame),
                  abs(latestPeer.frame.minX - first.frame.minX) < 2 else { return }
            refreshLayoutHealth()
            guard Self.requiresBoundaryRepair(main: latestMain, peer: latestPeer.frame)
                || !(layoutHealth?.exposedHiddenIDs.isEmpty ?? true) || layoutHealth?.mainVisible == false
                || layoutHealth?.gateAdjacent == false else { return }
            if layoutHealth?.mainVisible == true, layoutHealth?.exposedHiddenIDs.isEmpty == true,
               !Self.requiresBoundaryRepair(main: latestMain, peer: latestPeer.frame) {
                layoutPhase = "repairing"
                boundaryRepairCount += 1
                anchorController.recreate()
                await anchorController.settle()
                await rescan(retaining: savedModes)
                continue
            }
            let current = UserDefaults.standard.double(forKey: "NSStatusItem Preferred Position BinDriveMain")
            let key = MenuBarLayoutHealth.systemPositionKey(id: latestPeer.id) ?? positionPreferences[latestPeer.id]?.key
            let preferred = await Task.detached(priority: .utility) { () -> Double? in
                // Read the verified key directly. Enumerating another app's
                // cached UserDefaults domain can omit keys even when a direct
                // CFPreferences read succeeds.
                let exact = latestPeer.windowTitle.isEmpty ? nil : "NSStatusItem Preferred Position " + latestPeer.windowTitle
                for candidate in [key, exact].compactMap({ $0 }) {
                    if let value = MenuBarPositionBands.numericValue(MenuBarContainerPreferences.read(
                        applicationIdentifier: latestPeer.bundleIdentifier, key: candidate,
                        containerPath: MenuBarContainerPreferences.path(for: latestPeer.bundleIdentifier))) {
                        return value
                    }
                }
                return nil as Double?
            }.value
            guard started, !systemSleeping, !Task.isCancelled else { return }
            lastRepairDecision = ["peer": latestPeer.id, "key": key ?? "unavailable",
                "current": String(current), "preferred": preferred.map { String($0) } ?? "unavailable"]
            // Physical pixels and AppKit ordering preferences are different
            // coordinate systems. Never combine them in a guessed placement.
            guard let preferred, preferred.isFinite, preferred >= 0,
                  preferred < (NSScreen.main?.frame.width ?? 1280) - 80 else {
                lastRepairDecision["result"] = "position-unavailable"
                return
            }
            let corrected = MenuBarLayoutHealth.ownPosition(nextToVisible: preferred)
            lastRepairDecision["target"] = String(corrected)
            guard corrected.isFinite else { return }
            if abs(corrected - current) < 0.01, layoutHealth?.gateAdjacent == true { return }
            layoutPhase = "repairing"
            boundaryRepairCount += 1
            logger.notice("Boundary repair: verified partition mismatch; moving own items only")
            // Removing/recreating our own items lets AppKit apply their saved
            // placement; third-party status items and their order are untouched.
            anchorController.remove()
            onBoundaryPositionRequired?(corrected)
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard started, !systemSleeping, !Task.isCancelled else { return }
            await anchorController.settle()
            await rescan(retaining: savedModes)
        }
    }

    private func recoveryObservation() -> MenuBarRecoveryObservation {
        let windows = MenuBarWindowBridge.windows()
        let ownID = anchorController.mainStatusItem?.button?.window?.windowNumber
        let screens = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return CGDisplayBounds(id.uint32Value)
        }
        let peers = layoutPeers().map { peer in
            let live = windows.first { $0.ownerPID == peer.ownerPID && $0.windowID == peer.windowID }
            return MenuBarLayoutPeer(id: peer.id, windowID: live?.windowID,
                ownerPID: peer.ownerPID, mode: peer.mode, fixedSystemItem: peer.fixedSystemItem,
                frame: live?.frame ?? peer.frame)
        }
        return MenuBarRecoveryObservation(generation: recoveryEpoch,
            main: windows.first { Int($0.windowID) == ownID },
            anchor: windows.first { $0.ownerPID == getpid() && $0.title == MenuBarHiddenAnchorController.autosaveName },
            peers: peers, screens: screens)
    }

    /// 分类为“始终显示”却落在隐藏区的图标（常见于输入法等会重建状态项的 App）。
    /// 主恢复计划要求全体拓扑身份已知且稳定，一个无关项身份未解析就会永久推迟；
    /// 这里只强校验目标自身与主项几何，用同一个移动执行器把它送回主项右侧。
    @discardableResult
    private func recoverMisplacedVisibleItem(retaining savedModes: [String: MenuBarIconMode]) async -> Bool {
        guard !manualArrangementActive, !automaticRecoveryActive, started, !systemSleeping, !displayReconfiguring else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastUserReorderAt >= 2 else {
            lastAutomaticAction["result"] = "deferred-user-reorder"
            return false
        }
        guard now - lastTransitionAt >= 1, MenuBarPointerLease.inputIsQuiet else {
            lastAutomaticAction["result"] = "deferred-input"
            return false
        }
        guard let misplacedID = layoutHealth?.misplacedVisibleIDs.first else { return false }
        await rescan(retaining: savedModes)
        guard started, !systemSleeping, !displayReconfiguring, !Task.isCancelled,
              let icon = icons.first(where: { $0.id == misplacedID }),
              icon.mode == .visible,
              let sourceWindowID = icon.windowID, sourceWindowID > 0,
              icon.ownerPID > 0,
              let mainWindow = anchorController.mainStatusItem?.button?.window,
              let main = MenuBarWindowBridge.frame(for: CGWindowID(mainWindow.windowNumber)) else { return false }
        let initialFrame = icon.frame
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return false }
        await rescan(retaining: savedModes)
        guard started, !systemSleeping, !displayReconfiguring, !Task.isCancelled,
              let stable = icons.first(where: { $0.id == misplacedID }),
              stable.windowID == sourceWindowID, stable.ownerPID == icon.ownerPID,
              abs(stable.frame.minX - initialFrame.minX) <= 1,
              abs(stable.frame.minY - initialFrame.minY) <= 1 else {
            lastAutomaticAction["result"] = "deferred-topologyUnstable"
            return false
        }
        let successor = icons
            .filter { $0.id != misplacedID && $0.mode == .visible && $0.windowID != nil
                && !MenuBarLayoutHealth.isFixedSystemItem(id: $0.id)
                && $0.frame.minX >= main.maxX - 1 }
            .min { $0.frame.minX < $1.frame.minX }
        let destinationWindowID = successor?.windowID ?? CGWindowID(mainWindow.windowNumber)
        let destinationPoint = CGPoint(x: (successor?.frame.minX ?? (main.maxX + 2)) + 1,
                                       y: stable.frame.midY)
        let key = "misplaced-visible:\(misplacedID):\(icon.ownerPID):\(sourceWindowID)"
        let clock = ProcessInfo.processInfo.systemUptime
        var attempts = recoveryAttempts[key] ?? (count: 0, next: 0)
        if attempts.count >= 3, clock >= attempts.next { attempts = (0, 0) }
        guard clock >= attempts.next else { return false }
        guard MenuBarPointerLease.inputIsQuiet else {
            lastAutomaticAction["result"] = "deferred-input"; return false
        }
        automaticRecoveryActive = true
        defer { automaticRecoveryActive = false }
        lastAutomaticAction = ["item": misplacedID, "sourcePID": String(icon.ownerPID),
            "sourceWindowID": String(sourceWindowID), "reason": layoutReason,
            "startedAt": ISO8601DateFormatter().string(from: Date()), "result": "moving"]
        layoutPhase = "recovering"
        movementAttemptCount += 1
        publishLayoutReport()
        do {
            let holdDelay = attempts.count == 0 ? 0.015 : 0.035
            _ = try await moveExecutor.perform(sourcePID: icon.ownerPID,
                sourceWindowID: sourceWindowID, destinationWindowID: destinationWindowID,
                destinationPoint: destinationPoint, interEventDelay: holdDelay)
            for _ in 0..<5 {
                try await Task.sleep(for: .milliseconds(120))
                guard started, !systemSleeping, !displayReconfiguring else { throw CancellationError() }
                await rescan(retaining: savedModes)
                guard let moved = icons.first(where: { $0.id == misplacedID }) else {
                    throw NSError(domain: "BinDrive.MenuBar", code: 66,
                        userInfo: [NSLocalizedDescriptionKey: "恢复后找不到该图标"])
                }
                // 主项会随被移动项一起平移，每次都用当前几何判断，避免用移动前的坐标误报失败。
                guard let currentMainWindow = anchorController.mainStatusItem?.button?.window,
                      let currentMain = MenuBarWindowBridge.frame(for: CGWindowID(currentMainWindow.windowNumber)) else {
                    throw NSError(domain: "BinDrive.MenuBar", code: 66,
                        userInfo: [NSLocalizedDescriptionKey: "恢复后读不到主图标位置"])
                }
                if moved.frame.minX >= currentMain.maxX - 1, !Self.isInHiddenZone(moved.frame) {
                    lastAutomaticAction["result"] = "committed"
                    recoveryAttempts.removeValue(forKey: key)
                    moveFailedIconIDs.remove(misplacedID)
                    logger.notice("Misplaced visible item recovered: \(misplacedID, privacy: .public)")
                    return true
                }
            }
            throw NSError(domain: "BinDrive.MenuBar", code: 67,
                userInfo: [NSLocalizedDescriptionKey: "目标应用尚未接受菜单栏排列"])
        } catch is CancellationError {
            lastAutomaticAction["result"] = "deferred-input"
        } catch {
            attempts.count += 1
            attempts.next = ProcessInfo.processInfo.systemUptime + (attempts.count >= 3 ? 300 : Double(attempts.count) * 5)
            recoveryAttempts[key] = attempts
            lastAutomaticAction["result"] = "retry-deferred"
            lastAutomaticAction["error"] = error.localizedDescription
            logger.warning("Misplaced visible item recovery deferred: \(error.localizedDescription, privacy: .public)")
        }
        return false
    }

    @discardableResult
    private func recoverOneMisplacedItem(retaining savedModes: [String: MenuBarIconMode]) async -> Bool {
        guard !manualArrangementActive, !automaticRecoveryActive, started, !systemSleeping, !displayReconfiguring else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastUserReorderAt >= 2 else {
            lastAutomaticAction["result"] = "deferred-user-reorder"
            return false
        }
        guard now - lastTransitionAt >= 1, MenuBarPointerLease.inputIsQuiet else {
            lastAutomaticAction["result"] = "deferred-input"
            return false
        }
        let previous = recoveryObservation()
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return false }
        await rescan(retaining: savedModes)
        guard started, !systemSleeping, !displayReconfiguring, !Task.isCancelled else { return false }
        let current = recoveryObservation()
        guard current.peers.allSatisfy({ $0.windowID != nil }) else {
            lastAutomaticAction["result"] = "deferred-unknown-identity"
            return false
        }
        let plan = MenuBarRecoveryPlan.evaluate(previous: previous, current: current,
            visibleOrder: order.filter { savedModes[$0] == .visible },
            eligibleIDs: MenuBarRecoveryPlan.eligibleIDs(configuredIDs: Set(savedModes.keys), peers: current.peers))
        guard case .move(let move) = plan else {
            if case .deferred(let reason) = plan { lastAutomaticAction["result"] = "deferred-" + reason.rawValue }
            return false
        }
        let key = "\(move.id):\(move.sourcePID):\(move.sourceWindowID):\(savedModes[move.id]?.rawValue ?? "")"
        let clock = ProcessInfo.processInfo.systemUptime
        var attempts = recoveryAttempts[key] ?? (count: 0, next: 0)
        if attempts.count >= 3, clock >= attempts.next { attempts = (0, 0) }
        guard clock >= attempts.next else { return false }
        guard MenuBarPointerLease.inputIsQuiet, previous.generation == recoveryEpoch else {
            lastAutomaticAction["result"] = "deferred-input"; return false
        }
        func otherOrder(_ peers: [MenuBarLayoutPeer]) -> [String] {
            peers.filter { $0.id != move.id && abs($0.frame.midY - move.sourcePoint.y) < 2 }
                .sorted { $0.frame.minX < $1.frame.minX }.map(\.id)
        }
        let beforeOrder = otherOrder(current.peers)
        automaticRecoveryActive = true
        defer { automaticRecoveryActive = false }
        lastAutomaticAction = ["item": move.id, "sourcePID": String(move.sourcePID),
            "sourceWindowID": String(move.sourceWindowID), "reason": layoutReason,
            "startedAt": ISO8601DateFormatter().string(from: Date()), "result": "moving"]
        layoutPhase = "recovering"
        movementAttemptCount += 1
        publishLayoutReport()
        do {
            let holdDelay = attempts.count == 0 ? 0.015 : 0.035
            let milliseconds = try await moveExecutor.perform(sourcePID: move.sourcePID,
                sourceWindowID: move.sourceWindowID, destinationWindowID: move.destinationWindowID,
                destinationPoint: move.destinationPoint, interEventDelay: holdDelay)
            lastAutomaticAction["pointerLeaseMilliseconds"] = String(format: "%.2f", milliseconds)
            // Pointer ownership ended inside perform. Only read/observe now.
            var settledFrame: CGRect?
            for _ in 0..<4 {
                try await Task.sleep(for: .milliseconds(120))
                guard started, !systemSleeping, !displayReconfiguring, recoveryEpoch == current.generation else { throw CancellationError() }
                await rescan(retaining: savedModes)
                let after = recoveryObservation()
                guard let peer = after.peers.first(where: { $0.id == move.id }),
                      peer.windowID == move.sourceWindowID, peer.ownerPID == move.sourcePID,
                      let main = after.main, let anchor = after.anchor,
                      main.windowID == current.main?.windowID,
                      anchor.windowID == current.anchor?.windowID,
                      anchor.frame.width > 100,
                      abs(anchor.frame.maxX - main.frame.minX) < 2 else { throw CancellationError() }
                let onScreen = after.screens.contains { $0.intersects(peer.frame) }
                let correct = peer.mode == "visible"
                    ? (onScreen && peer.frame.minX >= main.frame.maxX - 1) : !onScreen
                if correct {
                    guard otherOrder(after.peers) == beforeOrder else {
                        throw NSError(domain: "BinDrive.MenuBar", code: 62,
                            userInfo: [NSLocalizedDescriptionKey: "移动后其他图标顺序发生变化，已停止恢复"])
                    }
                    guard let settledFrame, settledFrame == peer.frame else {
                        settledFrame = peer.frame
                        continue
                    }
                    lastAutomaticAction["result"] = "committed"
                    recoveryAttempts.removeValue(forKey: key)
                    moveFailedIconIDs.remove(move.id)
                    logger.notice("Automatic item recovery committed: \(move.id, privacy: .public)")
                    return true
                } else { settledFrame = nil }
            }
            throw NSError(domain: "BinDrive.MenuBar", code: 63,
                userInfo: [NSLocalizedDescriptionKey: "目标应用尚未接受菜单栏排列"])
        } catch is CancellationError {
            lastAutomaticAction["result"] = "deferred-input"
            // User input/lifecycle interruption consumes no failure budget.
        } catch {
            attempts.count += 1
            attempts.next = ProcessInfo.processInfo.systemUptime + (attempts.count >= 3 ? 300 : Double(attempts.count) * 5)
            recoveryAttempts[key] = attempts
            lastAutomaticAction["result"] = "retry-deferred"
            lastAutomaticAction["error"] = error.localizedDescription
            logger.warning("Automatic item recovery deferred: \(error.localizedDescription, privacy: .public)")
        }
        return false
    }

    private func layoutPeers() -> [MenuBarLayoutPeer] {
        icons.map { icon in
            MenuBarLayoutPeer(id: icon.id, windowID: icon.windowID, ownerPID: icon.ownerPID,
                mode: icon.mode.normalized.rawValue,
                fixedSystemItem: MenuBarLayoutHealth.isFixedSystemItem(id: icon.id), frame: icon.frame)
        }
    }

    private func refreshLayoutHealth() {
        let windows = MenuBarWindowBridge.windows()
        let number = anchorController.mainStatusItem?.button?.window?.windowNumber
        let main = windows.first { Int($0.windowID) == number }
        let anchor = windows.first { $0.ownerPID == getpid() && $0.title == MenuBarHiddenAnchorController.autosaveName }
        let screens = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return CGDisplayBounds(id.uint32Value)
        }
        layoutHealth = MenuBarLayoutHealth.evaluate(main: main?.frame, anchor: anchor?.frame,
            mainOnScreen: main?.onScreen == true, peers: layoutPeers(), screens: screens,
            enabled: started && Self.hasHiddenItems(in: modes))
    }

    private func publishLayoutReport() {
        guard let path = try? BinDrivePaths.startupReadinessURL().deletingLastPathComponent()
            .appendingPathComponent("menu-bar-layout.json") else { return }
        let own = MenuBarWindowBridge.windows().filter { $0.ownerPID == getpid() }
        let report = MenuBarLayoutReport(build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            processIdentifier: getpid(), checkedAt: Date(), reason: layoutReason, phase: layoutPhase,
            enabled: started && Self.hasHiddenItems(in: modes), dragAttemptCount: movementAttemptCount,
            repairCount: boundaryRepairCount, lifecycleEvents: lifecycleEvents, mainWindowID: own.first { $0.title == "BinDriveMain" }?.windowID,
            anchorWindowID: own.first { $0.title == MenuBarHiddenAnchorController.autosaveName }?.windowID,
            peers: layoutPeers(), health: layoutHealth ?? MenuBarLayoutHealth(mainVisible: false,
                gateAdjacent: false, exposedHiddenIDs: [], misplacedVisibleIDs: [], fixedSystemIDs: []),
            lastRepairDecision: lastRepairDecision,
            lastAutomaticAction: lastAutomaticAction)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(report) { try? data.write(to: path, options: .atomic) }
        onLayoutChanged?()
    }

    nonisolated static func requiresBoundaryRepair(main: CGRect, peer: CGRect) -> Bool {
        main.width > 0 && peer.width > 0 && abs(peer.midY - main.midY) < 2
            && peer.maxX <= main.minX + 1 && peer.minX < main.minX - 2
    }

    private func updateLayoutStatus() {
        let classified = icons.filter { $0.mode != .visible }
        let pending = classified.filter { !Self.isInHiddenZone($0.frame) }.count
        let exposed = layoutHealth?.exposedHiddenIDs.count ?? pending
        let misplaced = layoutHealth?.misplacedVisibleIDs.count ?? 0
        if layoutHealth?.mainVisible == false {
            statusMessage = "菜单栏空间不足，BinDrive 图标暂被系统遮挡"
        } else if !(layoutHealth?.unresolvedIDs?.isEmpty ?? true) {
            statusMessage = "正在确认菜单栏图标状态"
        } else if classified.isEmpty {
            statusMessage = "发现 \(icons.count) 个菜单栏图标"
        } else if exposed > 0 || misplaced > 0 {
            statusMessage = "\(layoutPhase == "waiting-for-input" ? "等待空闲恢复" : "正在核对排列")：\(exposed) 个隐藏项 · \(misplaced) 个显示项"
        } else {
            let fixed = layoutHealth?.fixedSystemIDs.count ?? 0
            statusMessage = "已收纳 \(classified.count - fixed) 个菜单栏图标"
                + (fixed > 0 ? " · \(fixed) 个系统固定项" : "")
        }
    }

    private func rescan(retaining savedModes: [String: MenuBarIconMode]) async {
        let generation = scanGeneration
        let applications = applicationSnapshots()
        let result = await Task.detached(priority: .userInitiated) {
            Self.scan(applications: applications, modes: savedModes)
        }.value
        guard generation == scanGeneration, !Task.isCancelled else { return }
        applyScanResult(result, retainingWith: savedModes)
    }

    /// Explicit maintenance command only. Startup, refresh and app relaunch
    /// never enter this scope and cannot synthesize a drag.
    func arrangeMenuBarOnce() async throws {
        guard AXIsProcessTrusted(), updatingIconID == nil else {
            throw NSError(domain: "BinDrive.MenuBar", code: 42)
        }
        updatingIconID = "__manual_arrangement__"
        manualArrangementActive = true
        defer { manualArrangementActive = false; finishLayoutOperation() }
        await rescan(retaining: modes)
        let targets = icons
        var failures: [String] = []
        for icon in targets {
            do { try await moveOne(icon, to: icon.mode) }
            catch { failures.append(icon.itemName + ": " + error.localizedDescription) }
            _ = await savePreferredPosition(for: icon, mode: icon.mode, previousMode: icon.mode)
        }
        await rescan(retaining: modes)
        updateLayoutStatus()
        if !failures.isEmpty {
            throw NSError(domain: "BinDrive.MenuBar", code: 43,
                userInfo: [NSLocalizedDescriptionKey: failures.joined(separator: "；")])
        }
    }

    private func moveOne(_ icon: ManagedMenuBarIcon, to mode: MenuBarIconMode) async throws {
        try await rescanAndLocate(icon, retaining: modes) { latest in
            switch mode {
            case .visible:
                guard Self.isInHiddenZone(latest.frame) else { return }
                try await performShowDrag(latest)
            case .drawer, .alwaysHidden:
                guard !Self.isInHiddenZone(latest.frame) else { return }
                try await performHideDrag(latest)
            }
        }
    }

    private func rescanAndLocate(
        _ icon: ManagedMenuBarIcon,
        retaining savedModes: [String: MenuBarIconMode],
        operation: (ManagedMenuBarIcon) async throws -> Void
    ) async throws {
        await rescan(retaining: savedModes)
        guard let latest = icons.first(where: { $0.id == icon.id })
                ?? refreshedIcon(icon, mode: icon.mode) else {
            throw NSError(domain: "BinDrive.MenuBar", code: 2, userInfo: [NSLocalizedDescriptionKey: "图标刷新后不可用"])
        }
        try await operation(latest)
    }

    /// 轮询确认手动拖动结果：快应用 ~100ms 即返回，重负载/Electron 应用最长给足 600ms 避免误回滚。
    private func waitForLayoutCondition(
        maxPolls: Int = 6,
        interval: Duration = .milliseconds(100),
        condition: () -> Bool
    ) async throws -> Bool {
        for _ in 0..<maxPolls {
            try await Task.sleep(for: interval)
            try Task.checkCancellation()
            await rescan(retaining: modes)
            if condition() { return true }
        }
        return false
    }

    /// 可见项必须在 BinDrive 右侧；左侧属于隔离区，重建边界后会再次隐藏。
    private func performShowDrag(_ icon: ManagedMenuBarIcon) async throws {
        do {
            try await showDragOnce(icon, interEventDelay: 0.015)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // 主项窗口可能在准备期间被重建或目标主线程短暂繁忙；刷新后拉长 down→up 保持时间再试一次。
            await rescan(retaining: modes)
            guard started, let latest = icons.first(where: { $0.id == icon.id }) else { throw error }
            try await showDragOnce(latest, interEventDelay: 0.035)
        }
    }

    private func showDragOnce(_ icon: ManagedMenuBarIcon, interEventDelay: Double = 0.015) async throws {
        try await moveMenuBarWindow(iconID: icon.id, target: .visibleZone, interEventDelay: interEventDelay)
        let settled = try await waitForLayoutCondition {
            guard let moved = self.icons.first(where: { $0.id == icon.id }) else { return false }
            return !Self.isInHiddenZone(moved.frame)
        }
        guard settled else {
            throw NSError(domain: "BinDrive.MenuBar", code: 4, userInfo: [NSLocalizedDescriptionKey: "系统没有接受本次图标移动"])
        }
    }

    /// 把图标直接投进屏外隐藏区，统一落在
    /// 折叠锚点窗口内。锚点尚未折叠时退化为“先落锚点左侧、由折叠推入”。
    private func performHideDrag(_ icon: ManagedMenuBarIcon) async throws {
        if let anchorID = ownAnchorWindowID(), let frame = MenuBarWindowBridge.frame(for: anchorID), frame.width > 100 {
            for delay in [0.015, 0.035] {
                do {
                    try await moveMenuBarWindow(iconID: icon.id, target: .insideAnchor, interEventDelay: delay)
                    let settled = try await waitForLayoutCondition {
                        guard let moved = self.icons.first(where: { $0.id == icon.id }) else { return false }
                        return Self.isInHiddenZone(moved.frame)
                    }
                    if settled { return }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    logger.info("Hidden drop for \(icon.id, privacy: .public) (delay=\(delay)) failed: \(error.localizedDescription, privacy: .public)")
                    if delay == 0.015 { continue }
                }
            }
        }
        // 退化路径：锚点以 18 点出现在可见区最左，图标落到它左侧，
        // 由随后的折叠把图标推入屏外隐藏区。
        anchorController.prepare()
        var completed = false
        defer {
            // 失败时收回折叠态，而不是移除锚点：移除会让整条菜单栏重排，
            // 把本不该移动的可见图标甩到隐藏侧，再触发逐个恢复。
            if !completed {
                if Self.hasHiddenItems(in: modes) { anchorController.collapse() }
                else { anchorController.remove() }
            }
        }
        try await Task.sleep(for: .milliseconds(180))
        try await moveMenuBarWindow(iconID: icon.id, target: .beforeAnchor, interEventDelay: 0.035)
        try await Task.sleep(for: .milliseconds(200))
        anchorController.collapse()
        let settled = try await waitForLayoutCondition {
            guard let moved = self.icons.first(where: { $0.id == icon.id }) else { return false }
            return Self.isInHiddenZone(moved.frame)
        }
        guard settled else {
            throw NSError(domain: "BinDrive.MenuBar", code: 4, userInfo: [NSLocalizedDescriptionKey: "系统没有接受本次图标移动"])
        }
        completed = true
    }

    private func ownAnchorWindowID() -> CGWindowID? {
        MenuBarWindowBridge.windows().first {
            $0.ownerPID == getpid() && $0.title == MenuBarHiddenAnchorController.autosaveName
        }?.windowID
    }

    private func mainMenuWindow(in windows: [MenuBarWindowReference]) -> MenuBarWindowReference? {
        let mainNumber = anchorController.mainStatusItem?.button?.window?.windowNumber
        return windows.first { window in
            window.ownerPID == getpid() && window.frame.width > 0 &&
                (Int(window.windowID) == mainNumber || window.title == "BinDriveMain")
        }
    }

    private enum ManualDrop { case visibleZone, visibleOrder, insideAnchor, beforeAnchor }

    struct ManualMoveCandidate: Equatable, Sendable {
        let source: MenuBarWindowReference
        let destination: MenuBarWindowReference
        let x: CGFloat

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.source.windowID == rhs.source.windowID
                && lhs.source.ownerPID == rhs.source.ownerPID
                && lhs.source.frame == rhs.source.frame
                && lhs.destination.windowID == rhs.destination.windowID
                && lhs.destination.ownerPID == rhs.destination.ownerPID
                && lhs.destination.frame == rhs.destination.frame
                && lhs.x == rhs.x
        }
    }

    /// Runs read-only geometry settling before waiting for quiet pointer input,
    /// and retries cleanly if normal post-drop trackpad/mouse motion yields the
    /// pointer lease before or during the synthetic drag.
    static func performManualMoveWithQuietRetry(
        overallTimeout: Duration = .seconds(6),
        settleInterval: Duration = .milliseconds(65),
        quietPollInterval: Duration = .milliseconds(35),
        isStillActive: () -> Bool,
        isInputQuiet: () -> Bool,
        onWaitingForQuiet: () -> Void = {},
        sampleCandidate: () -> ManualMoveCandidate?,
        executeMove: (ManualMoveCandidate) async throws -> Void
    ) async throws {
        let clock = ContinuousClock()
        let overallDeadline = clock.now + overallTimeout
        var previous: ManualMoveCandidate?
        var waitingNotified = false
        var waitingStartedAt: ContinuousClock.Instant?

        while clock.now < overallDeadline {
            try Task.checkCancellation()
            guard isStillActive() else { throw CancellationError() }

            // 1. Settle read-only window geometry (never fails on cursor motion).
            let settleDeadline = min(overallDeadline, clock.now + .seconds(1))
            var settled: ManualMoveCandidate?
            while clock.now < settleDeadline {
                try Task.checkCancellation()
                guard isStillActive() else { throw CancellationError() }
                if let candidate = sampleCandidate() {
                    if let old = previous, old == candidate {
                        settled = candidate
                        break
                    }
                    previous = candidate
                } else {
                    previous = nil
                }
                try await Task.sleep(for: settleInterval)
            }
            guard settled != nil else {
                throw NSError(
                    domain: "BinDrive.MenuBar",
                    code: 52,
                    userInfo: [NSLocalizedDescriptionKey: "菜单栏位置尚未稳定，未能确认排序落点"]
                )
            }

            // 2. Wait for brief quiet input right before acquiring the pointer.
            while !isInputQuiet() {
                try Task.checkCancellation()
                guard isStillActive() else { throw CancellationError() }
                if clock.now >= overallDeadline {
                    throw NSError(
                        domain: "BinDrive.MenuBar",
                        code: 54,
                        userInfo: [NSLocalizedDescriptionKey: "鼠标正在移动，松手稍停后再试"]
                    )
                }
                let startedAt = waitingStartedAt ?? clock.now
                waitingStartedAt = startedAt
                if !waitingNotified, clock.now - startedAt >= .milliseconds(450) {
                    waitingNotified = true
                    onWaitingForQuiet()
                }
                try await Task.sleep(for: quietPollInterval)
            }

            // 3. Synchronously re-sample geometry right after quiet input so
            // there is no async AX-rescan gap before pointer acquisition.
            guard let fresh = sampleCandidate() else {
                previous = nil
                continue
            }
            if fresh != settled {
                previous = fresh
                continue
            }

            // 4. Execute synthetic drag; retry if hardware pointer input yielded it.
            do {
                try await executeMove(fresh)
                return
            } catch is CancellationError {
                try Task.checkCancellation()
                guard isStillActive() else { throw CancellationError() }
                previous = nil
                if clock.now >= overallDeadline {
                    throw NSError(
                        domain: "BinDrive.MenuBar",
                        code: 54,
                        userInfo: [NSLocalizedDescriptionKey: "鼠标正在移动，松手稍停后再试"]
                    )
                }
                try await Task.sleep(for: quietPollInterval)
            }
        }
        throw NSError(
            domain: "BinDrive.MenuBar",
            code: 54,
            userInfo: [NSLocalizedDescriptionKey: "鼠标正在移动，松手稍停后再试"]
        )
    }

    private func moveMenuBarWindow(iconID: String, target: ManualDrop, interEventDelay: Double = 0.015) async throws {
        guard manualArrangementActive, !systemSleeping, !displayReconfiguring else { throw CancellationError() }
        // Run read-only AX rescan immediately after drop (in parallel with
        // the user lifting their finger) rather than after waiting for quiet input.
        await rescan(retaining: modes)
        try Task.checkCancellation()
        guard manualArrangementActive, !systemSleeping, !displayReconfiguring else { throw CancellationError() }
        guard let icon = icons.first(where: { $0.id == iconID }) else {
            throw NSError(domain: "BinDrive.MenuBar", code: 51, userInfo: [NSLocalizedDescriptionKey: "待移动图标已退出"])
        }
        try await Self.performManualMoveWithQuietRetry(
            isStillActive: { [weak self] in
                guard let self else { return false }
                return self.started && self.manualArrangementActive && !self.systemSleeping && !self.displayReconfiguring
            },
            isInputQuiet: { MenuBarPointerLease.inputIsQuiet },
            onWaitingForQuiet: { [weak self] in
                self?.statusMessage = "等待鼠标静止后完成移动…"
            },
            sampleCandidate: { [weak self] in
                guard let self else { return nil }
                let windows = MenuBarWindowBridge.windows()
                guard let source = windows.first(where: { $0.windowID == icon.windowID && $0.ownerPID == icon.ownerPID }),
                      let (destination, x) = self.manualDestination(for: target, iconID: iconID, windows: windows),
                      MenuBarWindowBridge.sharesMenuRow(source.frame, destination.frame) else {
                    return nil
                }
                return ManualMoveCandidate(source: source, destination: destination, x: x)
            },
            executeMove: { [weak self] candidate in
                guard let self else { throw CancellationError() }
                self.movementAttemptCount += 1
                _ = try await self.moveExecutor.perform(
                    sourcePID: candidate.source.ownerPID,
                    sourceWindowID: candidate.source.windowID,
                    destinationWindowID: candidate.destination.windowID,
                    destinationPoint: CGPoint(x: candidate.x, y: candidate.destination.frame.midY),
                    expectedDestination: candidate.destination,
                    interEventDelay: interEventDelay
                )
            }
        )
    }

    private func manualDestination(for target: ManualDrop, iconID: String,
                                   windows: [MenuBarWindowReference]) -> (MenuBarWindowReference, CGFloat)? {
        let drop: (MenuBarWindowReference, CGFloat)?
        switch target {
        case .visibleOrder:
            drop = visibleReorderDestination(for: iconID, windows: windows)
        case .visibleZone:
            drop = mainMenuWindow(in: windows).map { ($0, $0.frame.maxX + 2) }
        case .insideAnchor, .beforeAnchor:
            drop = windows.first { $0.ownerPID == getpid() && $0.title == MenuBarHiddenAnchorController.autosaveName }
                .map { ($0, $0.frame.minX + (target == .insideAnchor ? 2 : -2)) }
        }
        return drop
    }

    // MARK: - 身份迁移（仅接受已确认别名，扫描缺项始终保留分类）

    struct StaleModeMigration: Equatable, Sendable {
        var modes: [String: MenuBarIconMode]
        var removedKeys: Set<String>
        /// 旧键 → 存活键，用于迁移首选位置记录。
        var preferenceRemap: [String: String]
    }

    nonisolated static func migratingStaleModes(
        _ modes: [String: MenuBarIconMode],
        liveIDsByBundle: [String: [String]],
        confirmedAliases: [String: String] = [:]
    ) -> StaleModeMigration {
        var result = modes
        var remap: [String: String] = [:]
        let liveIDs = Set(liveIDsByBundle.values.flatMap { $0 })
        let inputID = "com.apple.TextInputMenuAgent|input-source-status"
        var removed = Set<String>()
        if liveIDs.contains(inputID) {
            for old in ["com.apple.TextInputMenuAgent|item-0", "com.apple.TextInputMenuAgent|搜狗拼音"] {
                if let mode = result.removeValue(forKey: old) {
                    if result[inputID] == nil { result[inputID] = mode; remap[old] = inputID }
                    removed.insert(old)
                }
            }
        }

        // 单次缺项不足以证明身份失效。仅接受调用方确认的别名，旧配置始终保留。
        for (old, new) in confirmedAliases.sorted(by: { $0.key < $1.key }) {
            guard liveIDs.contains(new), result[new] == nil,
                  old.split(separator: "|").first == new.split(separator: "|").first,
                  let mode = modes[old] else { continue }
            result[new] = mode
            remap[old] = new
        }
        return StaleModeMigration(modes: result, removedKeys: removed, preferenceRemap: remap)
    }

    private func applyStaleModeMigration() {
        let liveIDsByBundle = Dictionary(grouping: icons, by: \.bundleIdentifier).mapValues { $0.map(\.id) }
        let migration = Self.migratingStaleModes(modes, liveIDsByBundle: liveIDsByBundle)
        guard !migration.removedKeys.isEmpty || !migration.preferenceRemap.isEmpty else { return }
        modes = migration.modes
        for (oldKey, newKey) in migration.preferenceRemap {
            if let record = positionPreferences[oldKey] {
                positionPreferences[newKey] = record
            }
        }
        for key in migration.removedKeys {
            positionPreferences.removeValue(forKey: key)
        }
        // 顺序数组随身份迁移：被移除的旧键直接替换为新键；别名共存时新键插到旧键旁边。
        var orderChanged = false
        for (oldKey, newKey) in migration.preferenceRemap where !order.contains(newKey) {
            guard let index = order.firstIndex(of: oldKey) else { continue }
            if migration.removedKeys.contains(oldKey) {
                order[index] = newKey
            } else {
                order.insert(newKey, at: index)
            }
            orderChanged = true
        }
        let beforeRemoval = order.count
        order.removeAll { migration.removedKeys.contains($0) }
        if orderChanged || order.count != beforeRemoval { persistOrder() }
        persistModes()
        persistPositionPreferences()
        logger.info("Migrated stale menu-bar identities: removed \(migration.removedKeys.count), remapped \(migration.preferenceRemap.count)")
    }

    // MARK: - 冒烟测试（CLI 验收入口）

    func runMovementSmokeTest(bundleIdentifier: String) async throws {
        guard AXIsProcessTrusted() else {
            throw NSError(domain: "BinDrive.MenuBar", code: 20, userInfo: [NSLocalizedDescriptionKey: "未授予辅助功能权限"])
        }
        let savedModes = modes
        await rescan(retaining: savedModes)
        guard icons.contains(where: { $0.bundleIdentifier == bundleIdentifier }) else {
            throw NSError(domain: "BinDrive.MenuBar", code: 21, userInfo: [NSLocalizedDescriptionKey: "未找到目标菜单栏图标"])
        }
        for _ in 0..<3 { await reconcileLayout() }
        guard movementAttemptCount == 0 else {
            throw NSError(domain: "BinDrive.MenuBar", code: 44)
        }
        guard modes == savedModes else {
            throw NSError(domain: "BinDrive.MenuBar", code: 27, userInfo: [NSLocalizedDescriptionKey: "刷新意外改变了分类"])
        }
    }

    // Targeted clicks only: no Command-modified or drag events are generated.
    private func menuBarClickEvent(
        source: CGEventSource,
        type: CGEventType,
        point: CGPoint,
        sourcePID: pid_t,
        windowID: CGWindowID,
        mouseButton: CGMouseButton = .left
    ) -> CGEvent? {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: mouseButton),
              let privateWindowField = CGEventField(rawValue: 0x33) else { return nil }
        event.flags = []
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(sourcePID))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(windowID))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(windowID))
        event.setIntegerValueField(privateWindowField, value: Int64(windowID))
        return event
    }

    private func clickMenuBarWindow(for icon: ManagedMenuBarIcon,
                                    button: MenuActivationButton = .primary) async throws {
        guard let windowID = icon.windowID,
              let window = MenuBarWindowBridge.reference(for: windowID),
              window.ownerPID == icon.ownerPID,
              let source = CGEventSource(stateID: .hidSystemState) else {
            throw NSError(
                domain: "BinDrive.MenuBar",
                code: 31,
                userInfo: [NSLocalizedDescriptionKey: "无法连接该图标的菜单栏窗口"]
            )
        }
        let point = CGPoint(x: window.frame.midX, y: window.frame.midY)
        guard let down = menuBarClickEvent(
            source: source,
            type: button.downType,
            point: point,
            sourcePID: window.ownerPID,
            windowID: window.windowID,
            mouseButton: button.mouseButton
        ), let up = menuBarClickEvent(
            source: source,
            type: button.upType,
            point: point,
            sourcePID: window.ownerPID,
            windowID: window.windowID,
            mouseButton: button.mouseButton
        ) else {
            throw NSError(
                domain: "BinDrive.MenuBar",
                code: 32,
                userInfo: [NSLocalizedDescriptionKey: "无法创建图标打开事件"]
            )
        }
        down.postToPid(window.ownerPID)
        try? await Task.sleep(for: .milliseconds(80))
        up.postToPid(window.ownerPID)
    }

    // MARK: - 首选位置（跨 App 重启持久化）

    private func savePreferredPosition(
        for icon: ManagedMenuBarIcon,
        mode: MenuBarIconMode,
        previousMode: MenuBarIconMode
    ) async -> Bool {
        // 时钟/控制中心由系统固定，写它们的首选位置没有意义，还可能干扰系统布局。
        guard !MenuBarLayoutHealth.isFixedSystemItem(id: icon.id) else { return false }
        let predecessor = preferenceWork
        let expectedPosition = Self.expectedPreferredPosition(for: icon.frame)
        let positions = Self.orderPositions(order: order, modes: modes)
        let appItemCount = icons.filter { $0.bundleIdentifier == icon.bundleIdentifier }.count
        let work = Task { @MainActor in
            await predecessor?.value
            let stored = self.positionPreferences[icon.id]
            let result = await Task.detached(priority: .utility) {
                Self.writeResolvedPreferredPosition(
                    for: icon, mode: mode, previousMode: previousMode,
                    storedRecord: stored, expectedPosition: expectedPosition,
                    orderIndex: positions[icon.id]?.index, orderCount: positions[icon.id]?.count ?? 0,
                    appItemCount: appItemCount
                )
            }.value
            if let record = result.record {
                self.positionPreferences[icon.id] = record
                self.persistPositionPreferences()
            }
            return result.success
        }
        preferenceWork = Task { _ = await work.value }
        return await work.value
    }

    nonisolated private static func writeResolvedPreferredPosition(
        for icon: ManagedMenuBarIcon,
        mode: MenuBarIconMode,
        previousMode: MenuBarIconMode,
        storedRecord: MenuBarPositionPreferenceRecord?,
        expectedPosition: Double,
        orderIndex: Int?,
        orderCount: Int,
        appItemCount: Int
    ) -> (record: MenuBarPositionPreferenceRecord?, success: Bool) {
        guard !icon.bundleIdentifier.hasPrefix("pid."),
              !MenuBarLayoutHealth.isFixedSystemItem(id: icon.id) else { return (nil, false) }
        let logger = Logger(subsystem: "com.workbuddy.bindrive", category: "MenuBarIconHiding")
        var record = storedRecord
        let containerPath = MenuBarContainerPreferences.path(for: icon.bundleIdentifier)
        let domain = MenuBarContainerPreferences.domain(
            applicationIdentifier: icon.bundleIdentifier,
            containerPath: containerPath
        )
        let shouldResolveKey: Bool
        if let existing = record {
            shouldResolveKey = existing.containerPath != containerPath
                || MenuBarPositionBands.shouldInvalidateStoredPreferredKey(
                    storedKey: existing.key,
                    windowTitle: icon.windowTitle,
                    domain: domain,
                    appItemCount: appItemCount
                )
        } else {
            shouldResolveKey = true
        }
        if shouldResolveKey {
            guard let key = MenuBarPositionBands.preferredPositionKey(
                windowTitle: icon.windowTitle,
                domain: domain,
                expectedPosition: expectedPosition,
                appItemCount: appItemCount
            ) else {
                logger.error("Unable to resolve preferred-position key for \(icon.id, privacy: .public)")
                return (nil, false)
            }
            let currentPosition = MenuBarPositionBands.numericValue(domain[key])
                ?? Self.readPreferredPosition(
                    applicationIdentifier: icon.bundleIdentifier,
                    key: key,
                    containerPath: containerPath
                )
            let originalPosition: Double?
            if previousMode == .visible
                || (currentPosition ?? expectedPosition) < MenuBarPositionBands.drawerBoundary {
                originalPosition = currentPosition ?? expectedPosition
            } else {
                originalPosition = nil
            }
            record = MenuBarPositionPreferenceRecord(
                applicationIdentifier: icon.bundleIdentifier,
                key: key,
                containerPath: containerPath,
                originalPosition: originalPosition,
                desiredMode: mode
            )
        }

        guard var record else { return (nil, false) }
        if record.originalPosition == nil, previousMode == .visible {
            record.originalPosition = Self.readPreferredPosition(
                applicationIdentifier: record.applicationIdentifier,
                key: record.key,
                containerPath: record.containerPath
            ) ?? expectedPosition
        }
        record.desiredMode = mode

        let target = MenuBarPositionBands.targetPosition(
            for: mode,
            identifier: icon.id,
            originalPosition: record.originalPosition,
            visibleBoundaryPosition: MenuBarPositionBands.numericValue(UserDefaults.standard.object(forKey: "NSStatusItem Preferred Position BinDriveMain")),
            orderIndex: orderIndex,
            orderCount: orderCount
        )
        let success = Self.writePreferredPosition(
            target,
            applicationIdentifier: record.applicationIdentifier,
            key: record.key,
            containerPath: record.containerPath
        )
        // Sogou recreates its single status item under Item-2/Item-3 while
        // WindowServer still calls the live window Item-0. Keep its existing
        // autosave aliases consistent with the explicitly selected mode.
        if icon.bundleIdentifier == "com.sogou.inputmethod.sogou" {
            for alias in domain.keys where alias.hasPrefix("NSStatusItem Preferred Position Item-") && alias != record.key {
                _ = Self.writePreferredPosition(target, applicationIdentifier: record.applicationIdentifier,
                                                key: alias, containerPath: record.containerPath)
            }
        }
        if success {
            logger.info("Saved preferred menu-bar position for \(icon.id, privacy: .public) in \(record.applicationIdentifier, privacy: .public)/\(record.key, privacy: .public): \(target)")
        } else {
            logger.error("Preferred menu-bar position did not persist for \(icon.id, privacy: .public)")
        }
        return (record, success)
    }

    // Foreign preferred-position writes belong only to explicit arrangement.
    // Replaying the entire historical order at startup both changes other
    // apps' preferences and contaminates our CFPreferences observation cache.
    nonisolated private static func readPreferredPosition(
        applicationIdentifier: String,
        key: String,
        containerPath: String?
    ) -> Double? {
        MenuBarPositionBands.numericValue(
            MenuBarContainerPreferences.read(
                applicationIdentifier: applicationIdentifier,
                key: key,
                containerPath: containerPath
            )
        )
    }

    nonisolated private static func writePreferredPosition(
        _ position: Double,
        applicationIdentifier: String,
        key: String,
        containerPath: String?
    ) -> Bool {
        MenuBarContainerPreferences.write(
            position,
            applicationIdentifier: applicationIdentifier,
            key: key,
            containerPath: containerPath
        )
    }

    private static func expectedPreferredPosition(for frame: CGRect) -> Double {
        let bounds = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
        }
        guard let screen = bounds.first(where: { $0.intersects(frame) }) else { return max(0, frame.minX) }
        return max(0, Double(screen.maxX - frame.maxX + 2))
    }

    // MARK: - 扫描结果与持久化

    private func persistModes() {
        UserDefaults.standard.set(modes.mapValues(\.rawValue), forKey: DefaultsKey.modes)
    }

    private func persistOrder() {
        UserDefaults.standard.set(order, forKey: DefaultsKey.order)
    }

    /// 分区优先，段内按用户顺序；顺序表外的条目按物理位置兜底。
    private func iconSortComparator(_ lhs: ManagedMenuBarIcon, _ rhs: ManagedMenuBarIcon) -> Bool {
        if lhs.mode != rhs.mode {
            return MenuBarIconMode.displayOrder.firstIndex(of: lhs.mode)! < MenuBarIconMode.displayOrder.firstIndex(of: rhs.mode)!
        }
        let leftIndex = order.firstIndex(of: lhs.id) ?? .max
        let rightIndex = order.firstIndex(of: rhs.id) ?? .max
        if leftIndex != rightIndex { return leftIndex < rightIndex }
        return lhs.frame.minX < rhs.frame.minX
    }

    private func persistPositionPreferences() {
        guard let data = try? PropertyListEncoder().encode(positionPreferences) else { return }
        UserDefaults.standard.set(data, forKey: DefaultsKey.positionPreferences)
    }

    private func applyScanResult(
        _ result: ScanResult,
        retainingWith retainedModes: [String: MenuBarIconMode]? = nil
    ) {
        let retentionModes = retainedModes ?? modes
        let scannedIDs = Set(result.icons.map(\.id))
        let retainedHiddenIcons = icons.compactMap { existing -> ManagedMenuBarIcon? in
            guard !scannedIDs.contains(existing.id),
                  let savedMode = retentionModes[existing.id],
                  NSRunningApplication(processIdentifier: existing.ownerPID)?.bundleIdentifier == existing.bundleIdentifier else { return nil }
            if let current = refreshedIcon(existing, mode: savedMode) { return current }
            // AX/window recreation is unknown, never a healthy disappearance.
            return ManagedMenuBarIcon(id: existing.id, ownerPID: existing.ownerPID,
                bundleIdentifier: existing.bundleIdentifier, applicationName: existing.applicationName,
                itemName: existing.itemName, frame: existing.frame, windowID: nil,
                windowTitle: existing.windowTitle, mode: savedMode)
        }
        let merged = Self.canonicalMenuIcons(result.icons + retainedHiddenIcons, modes: retentionModes)
        if !orderSeeded {
            // 首次升级：以当前物理布局生成初始顺序，迁移对用户不可见。
            order = Self.seededOrder(icons: merged, modes: retentionModes)
            orderSeeded = true
            persistOrder()
        } else {
            var insertedNew = false
            for icon in merged where !order.contains(icon.id) {
                let insertion = Self.insertionIndex(in: order, modes: retentionModes, icons: merged, for: icon)
                order.insert(icon.id, at: min(insertion, order.count))
                newIconIDs.insert(icon.id)
                insertedNew = true
            }
            if insertedNew { persistOrder() }
        }
        // 用户拖放和整理命令执行期间顺序表代表“要达到的样子”，不能被当前物理位置覆盖。
        if !manualArrangementActive {
            let presentIDs = Set(merged.map(\.id))
            let aligned = Self.aligningVisibleOrder(
                order: Self.pruningUnclassifiedAbsentIDs(order: order, modes: retentionModes, presentIDs: presentIDs),
                modes: retentionModes, icons: merged, isOffScreen: { Self.isInHiddenZone($0) })
            if aligned != order {
                order = aligned
                persistOrder()
            }
        }
        icons = merged.sorted(by: iconSortComparator)
        elements.merge(result.elements) { _, fresh in fresh }
        for icon in icons where result.elements[icon.id] == nil {
            if let windowID = icon.windowID,
               let fresh = result.icons.first(where: { $0.ownerPID == icon.ownerPID && $0.windowID == windowID }),
               let element = result.elements[fresh.id] {
                elements[icon.id] = element
            }
        }
        let retainedIDs = Set(icons.map(\.id))
        elements = elements.filter { retainedIDs.contains($0.key) }
        applyStaleModeMigration()
        // Scanning never rewrites another application's placement. Resolve
        // changed autosave keys only if the user explicitly arranges an item.
    }

    private func refreshedIcon(_ icon: ManagedMenuBarIcon, mode: MenuBarIconMode) -> ManagedMenuBarIcon? {
        guard let windowID = icon.windowID,
              let window = MenuBarWindowBridge.reference(for: windowID), window.ownerPID == icon.ownerPID else { return nil }
        return ManagedMenuBarIcon(
            id: icon.id,
            ownerPID: window.ownerPID,
            bundleIdentifier: icon.bundleIdentifier,
            applicationName: icon.applicationName,
            itemName: icon.itemName,
            frame: window.frame,
            windowID: window.windowID,
            windowTitle: window.title,
            mode: mode
        )
    }

    nonisolated private static func elementFrame(_ element: AXUIElement) -> CGRect? {
        guard let positionValue: AXValue = value(element, attribute: kAXPositionAttribute),
              let sizeValue: AXValue = value(element, attribute: kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &point), AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    nonisolated private static func value<T>(_ element: AXUIElement, attribute: String) -> T? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success else { return nil }
        return raw as? T
    }
}
