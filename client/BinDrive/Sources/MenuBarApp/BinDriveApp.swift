import AppKit
import Observation
import SwiftUI
import BinDriveCore

@main
enum BinDriveEntryPoint {
    @MainActor static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        #if APP_STORE
        let commandArgumentCounts: [String: Int] = [:]
        let isAppStore = true
        #else
        let commandArgumentCounts = AppCLI.argumentCounts
        let isAppStore = false
        #endif
        let route = BinDriveLaunchPolicy.route(arguments: arguments,
            commandArgumentCounts: commandArgumentCounts, isAppStore: isAppStore,
            isTestHost: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil)
        switch route {
        case .application:
            BinDriveApp.main()
        case .menuMaintenance:
            if let bundleID = Bundle.main.bundleIdentifier,
               NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains(where: {
                   $0.processIdentifier != getpid()
               }) {
                fputs("菜单栏维护需要先退出 BinDrive 主进程，避免建立重复边界\n", stderr)
                exit(2)
            }
            BinDriveApp.main()
        case .help:
            print(commandArgumentCounts.keys.sorted().joined(separator: "\n"))
        case .commandLine:
            BinDriveCommandLineLifetime(start: { AppModel() }).run()
        case .rejected(let reason):
            let message = reason == .storeArgumentsUnsupported
                ? "此版本不支持命令行参数\n" : "未知参数或参数数量错误；使用 --help 查看可用命令\n"
            fputs(message, stderr)
            exit(2)
        }
    }
}

struct BinDriveApp: App {
    @NSApplicationDelegateAdaptor(BinDriveAppDelegate.self) private var appDelegate

    var body: some Scene {
        // The user interface is owned by the AppKit status item below. Keeping
        // an empty Settings scene lets SwiftUI provide the application lifetime
        // without creating a normal app window.
        Settings {
            EmptyView()
        }
    }
}

@MainActor
final class BinDriveAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private lazy var model = AppModel()
    private lazy var desktopFeatures = DesktopFeatures()
    private lazy var tabVisibilityStore = MenuTabVisibilityStore()
    private lazy var licenseModel = LicenseModel()
    private var inputMethodModel: InputMethodSwitchingModel { desktopFeatures.inputMethod }
    private var menuBarIconModel: MenuBarIconHidingModel { desktopFeatures.menuBar }
    private var scrollOptimizationModel: ScrollOptimizationModel { desktopFeatures.scroll }
    private var timeMachineModel: TimeMachineManagementModel { desktopFeatures.timeMachine }
    private var searchFeature: SearchFeature { desktopFeatures.search }
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var lastStatusSymbol: String?
    private var statusItemGeneration = 0
    private var startupRecoveryPerformed = false
    private var displayObservers: [NSObjectProtocol] = []
    private var agentDefaultsObserver: NSObjectProtocol?
    private var agentDashboardObserver: NSObjectProtocol?
    private var terminationPending = false
    private var terminationPrepared = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        #if !APP_STORE
        let rawArguments = Array(CommandLine.arguments.dropFirst())
        guard AppCLI.isValid(rawArguments) else {
            fputs("未知参数或参数数量错误；使用 --help 查看可用命令\n", stderr)
            exit(2)
        }
        let arguments = Set(rawArguments)
        if arguments.contains("--validate-menu-move-transaction") {
            Task { @MainActor in
                let report = await MenuBarMoveValidation.run()
                if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
                    print(String(decoding: data, as: UTF8.self))
                }
                NSApp.terminate(nil)
            }
            return
        }
        let arrangeOnce = arguments.contains("--arrange-menu-bar-once")
        if arrangeOnce || arguments.contains("--menu-bar-smoke-test") {
            guard !NSWorkspace.shared.runningApplications.contains(where: {
                $0.bundleIdentifier == Bundle.main.bundleIdentifier && $0.processIdentifier != getpid()
            }) else {
                fputs("菜单栏维护需要先退出 BinDrive 主进程，避免建立重复边界\n", stderr)
                exit(2)
            }
            let bundleIdentifier = arrangeOnce ? "all" : rawArguments[1]
            Task { @MainActor in
                let boundaryPosition = await menuBarIconModel.resolveMainBoundaryPosition()
                UserDefaults.standard.set(boundaryPosition, forKey: "NSStatusItem Preferred Position BinDriveSmokeMain")
                let smokeAnchor = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
                smokeAnchor.autosaveName = "BinDriveSmokeMain"
                smokeAnchor.button?.setAccessibilityLabel("BinDrive")
                statusItem = smokeAnchor
                menuBarIconModel.attachMainStatusItem(smokeAnchor)
                try? await Task.sleep(for: .milliseconds(100))
                menuBarIconModel.prepareForLaunch()
                let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
                var report: [String: Any] = ["bundleIdentifier": bundleIdentifier, "build": build]
                let pointerBefore = CGEvent(source: nil)?.location
                do {
                    if arrangeOnce { try await menuBarIconModel.arrangeMenuBarOnce() }
                    else { try await menuBarIconModel.runMovementSmokeTest(bundleIdentifier: bundleIdentifier) }
                    report["success"] = true
                } catch {
                    report["success"] = false
                    report["error"] = error.localizedDescription
                }
                if let before = pointerBefore, let after = CGEvent(source: nil)?.location {
                    report["pointerBefore"] = [before.x, before.y]
                    report["pointerAfter"] = [after.x, after.y]
                    report["pointerUnchanged"] = before == after
                }
                report["dragAttemptCount"] = menuBarIconModel.movementAttemptCount
                report["operation"] = arrangeOnce ? "arrangeOnce" : "refreshOnly"
                report["icons"] = menuBarIconModel.icons.map { icon in
                    ["id": icon.id, "mode": icon.mode.rawValue,
                     "hidden": MenuBarIconHidingModel.isInHiddenZone(icon.frame),
                     "windowID": icon.windowID ?? 0] as [String: Any]
                }
                if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: URL(fileURLWithPath: "/tmp/bindrive-menu-bar-smoke.json"), options: .atomic)
                }
                NSApp.terminate(nil)
            }
            return
        }
        if !arguments.isEmpty {
            // AppModel owns CLI dispatch; tests return above without creating it.
            _ = model
            return
        }
        #endif
        // Never wait for another app's accessibility server before publishing
        // our own entry point. Reconciliation runs after this item is visible.
        let saved = UserDefaults.standard.double(forKey: "NSStatusItem Preferred Position BinDriveMain")
        let width = NSScreen.main?.frame.width ?? 1280
        let position = saved.isFinite && saved >= 0 && saved < width - 80 ? saved : 0
        try? StartupReadinessStore.clear()
        installMainStatusItem(preferredPosition: position)
        #if DEBUG && APP_STORE
        if ProcessInfo.processInfo.environment["BINDRIVE_STORE_CAPTURE"] == "1" {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                if let button = statusItem?.button { togglePopover(button) }
            }
        }
        #endif
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        #if !APP_STORE
        guard let activationURL = urls.first(where: {
            $0.scheme?.lowercased() == "bindrive" && $0.host?.lowercased() == "activate"
        }) else { return }
        // LicenseModel notifies the already-running app when access changes;
        // during cold launch, start() below publishes the freshly activated
        // state after callbacks are installed. Avoid starting features twice.
        _ = licenseModel.handleActivationURL(activationURL)
        #endif
    }

    private func installMainStatusItem(preferredPosition: Double) {
        replaceMainStatusItem(preferredPosition: preferredPosition)
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self

        menuBarIconModel.onBoundaryPositionRequired = { [weak self] position in
            guard let self else { return }
            self.replaceMainStatusItem(preferredPosition: position)
            self.scheduleStartupReadinessCheck()
        }
        menuBarIconModel.onLayoutChanged = { [weak self] in self?.scheduleStartupReadinessCheck() }
        menuBarIconModel.onWillActivate = { [weak self] in self?.popover.performClose(nil) }
        menuBarIconModel.onActivationFailed = { [weak self] in
            guard let self, let button = self.statusItem?.button else { return }
            // Let the activation cleanup restore the boundary before anchoring.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
                if !self.popover.isShown { self.togglePopover(button) }
            }
        }
        Task { @MainActor in
            // AppKit attaches the status button to its window on the next
            // run-loop pass; the hidden spacer needs that real frame.
            try? await Task.sleep(for: .milliseconds(100))
            guard let button = self.statusItem?.button else { return }
            configureStatusImage(for: button, force: true)
            observeStatusImage()
            tabVisibilityStore.onFeatureToggle = { [weak self] section, enabled in
                self?.applyFeatureToggle(section, enabled: enabled)
            }
            licenseModel.onAccessChange = { [weak self] allowed in
                self?.applyLicenseAccess(allowed)
            }
            // 智能体 CLI（--agent-set-feature / --agent-set-remote-access）改写
            // defaults 后发来通知，这里重读并执行与面板开关一致的启停路径
            #if !APP_STORE
            agentDashboardObserver = AgentInterface.observeNASDashboard(model: model)
            agentDefaultsObserver = DistributedNotificationCenter.default().addObserver(
                forName: AgentInterface.defaultsChangedNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tabVisibilityStore.reloadFromDefaults()
                    self?.model.reloadRemoteAccessFromDefaults()
                    self?.model.applyExternalSyncPause()
                }
            }
            #endif
            licenseModel.start()
            #if !APP_STORE
            UpdateCheckingModel.shared.startScheduledChecks()
            #endif
            installDisplayObservers()
            scheduleStartupReadinessCheck()
        }
    }

    /// All status-item creation and recreation passes through this method so
    /// action, accessibility, rendering and cache state cannot drift apart.
    private func replaceMainStatusItem(preferredPosition: Double? = nil) {
        let key = "NSStatusItem Preferred Position BinDriveMain"
        let position = preferredPosition ?? UserDefaults.standard.double(forKey: key)
        // AppKit removes autosaved preferences with the old item. Restore
        // ordering only after removal, before attaching the replacement.
        if let old = statusItem { NSStatusBar.system.removeStatusItem(old) }
        UserDefaults.standard.set(position, forKey: key)
        UserDefaults.standard.set(true, forKey: "NSStatusItem Visible BinDriveMain")
        statusItemGeneration += 1
        lastStatusSymbol = nil
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "BinDriveMain"
        item.isVisible = true
        guard let button = item.button else {
            statusItem = item
            return
        }
        button.target = self
        button.action = #selector(togglePopover(_:))
        button.sendAction(on: [.leftMouseUp])
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.toolTip = "BinDrive"
        button.setAccessibilityLabel("BinDrive 正在启动")
        statusItem = item
        menuBarIconModel.attachMainStatusItem(item)
        configureStatusImage(for: button, force: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationPrepared { return .terminateNow }
        guard !terminationPending else { return .terminateLater }
        terminationPending = true
        Task { [self] in
            await model.prepareForTermination()
            terminationPrepared = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        #if !APP_STORE
        if let agentDashboardObserver {
            DistributedNotificationCenter.default().removeObserver(agentDashboardObserver)
        }
        #endif
        for observer in displayObservers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        displayObservers.removeAll()
        searchFeature.stop()
        desktopFeatures.stop(waitForMenuCleanup: true)
        licenseModel.stop()
    }

    private func observeStatusImage() {
        withObservationTracking {
            _ = model.menuBarSymbol
            _ = model.menuBarAccessibilityStatus
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let button = self.statusItem?.button {
                    self.configureStatusImage(for: button)
                }
                self.observeStatusImage()
            }
        }
    }

    /// 页签功能开关的启停联动：关掉页签 = 停掉对应功能，打开 = 恢复。
    /// 时间机器没有后台活动（只在页签可见时读状态），首页常驻，两者无需动作。
    private func applyFeatureToggle(_ section: MenuSection, enabled: Bool) {
        guard licenseModel.hasAccess else { return }
        switch section {
        case .home, .timeMachine:
            break
        case .nas:
            // 关 NAS = 暂停同步（File Provider 域断开，上传下载目录维护全停）
            model.setSyncPaused(!enabled)
        case .inputMethod:
            inputMethodModel.isEnabled = enabled
            if enabled { inputMethodModel.start() } else { inputMethodModel.stop() }
        case .scrollOptimization:
            scrollOptimizationModel.isEnabled = enabled
            if enabled { scrollOptimizationModel.start() } else { scrollOptimizationModel.stop() }
        case .search:
            if enabled { searchFeature.start() } else { searchFeature.stop() }
        case .clipboard:
            searchFeature.setClipboardEnabled(enabled)
        }
    }

    /// 授权是一层独立的总开关。它不改用户的页签和功能偏好，只暂停运行；
    /// 续费后按原偏好恢复，NAS 的本地数据与 File Provider 元数据始终保留。
    private func applyLicenseAccess(_ allowed: Bool) {
        model.setLicenseAccessAllowed(allowed)
        if allowed {
            desktopFeatures.start(visibility: tabVisibilityStore)
            searchFeature.setClipboardEnabled(tabVisibilityStore.isVisible(.clipboard))
        } else {
            desktopFeatures.stop()
        }
    }

    private func preparePopoverContent() {
        guard popover.contentViewController == nil else { return }
        let hostingController = NSHostingController(
            rootView: MenuContentView(
                model: model,
                inputMethodModel: inputMethodModel,
                menuBarIconModel: menuBarIconModel,
                scrollOptimizationModel: scrollOptimizationModel,
                timeMachineModel: timeMachineModel,
                searchFeature: searchFeature,
                tabVisibility: tabVisibilityStore,
                licenseModel: licenseModel
            )
        )
        hostingController.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hostingController
    }

    func popoverDidClose(_ notification: Notification) {
        // Hidden SwiftUI trees still react to transfer telemetry. Release the
        // tree while closed and restore the selected tab on the next opening.
        popover.contentViewController = nil
    }

    @objc
    private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(sender)
            return
        }

        // 图标点击只出气泡泡卡；搜索小窗若浮在屏上先关掉，
        // 避免激活 App 时把它一起带到前台（搜索框只允许 ⌘Space 唤起）。
        searchFeature.closePanel()
        // NSPopover has an explicit shown/closed lifecycle. This avoids the
        // hidden presentation window that SwiftUI MenuBarExtra could retain,
        // where every later status-item click only ordered out an invisible
        // window and the menu appeared permanently unresponsive.
        preparePopoverContent()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func configureStatusImage(for button: NSStatusBarButton, force: Bool = false) {
        let symbol = model.menuBarSymbol
        guard force || lastStatusSymbol != symbol || button.image == nil else {
            button.toolTip = model.menuBarAccessibilityStatus
            button.setAccessibilityLabel(model.menuBarAccessibilityStatus)
            return
        }
        let image = MenuBarStatusImage.make(symbol: symbol)
        button.imageScaling = .scaleProportionallyDown
        button.imagePosition = .imageOnly
        button.image = image
        button.needsDisplay = true
        button.toolTip = model.menuBarAccessibilityStatus
        button.setAccessibilityLabel(model.menuBarAccessibilityStatus)
        lastStatusSymbol = symbol
    }

    private func installDisplayObservers() {
        guard displayObservers.isEmpty else { return }
        let center = NotificationCenter.default
        displayObservers.append(center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshStatusItemAfterDisplayChange() }
        })
        displayObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshStatusItemAfterDisplayChange() }
        })
    }

    private func refreshStatusItemAfterDisplayChange() {
        guard let button = statusItem?.button else { return }
        startupRecoveryPerformed = false
        configureStatusImage(for: button, force: true)
        button.window?.displayIfNeeded()
        scheduleStartupReadinessCheck()
    }

    private func scheduleStartupReadinessCheck() {
        let generation = statusItemGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self else { return }
            // Reassign after AppKit has attached the status window. This is a
            // bounded late draw, part of startup, rather than a polling loop.
            if let button = self.statusItem?.button {
                self.configureStatusImage(for: button, force: true)
                button.window?.displayIfNeeded()
            }
            try? await Task.sleep(for: .milliseconds(100))
            var readiness = self.currentStartupReadiness()
            for _ in 0..<6 where generation == self.statusItemGeneration && !readiness.isReady {
                if let button = self.statusItem?.button {
                    self.configureStatusImage(for: button, force: true)
                    button.window?.displayIfNeeded()
                }
                try? await Task.sleep(for: .milliseconds(500))
                readiness = self.currentStartupReadiness()
                try? StartupReadinessStore.save(readiness)
            }
            guard generation == self.statusItemGeneration else { return }
            let itemNeedsRecreation = !readiness.statusItemAttached || !readiness.imageHasVisiblePixels || !readiness.actionConfigured
            if itemNeedsRecreation && !self.startupRecoveryPerformed && !self.menuBarIconModel.isLayoutRecoveryActive {
                self.startupRecoveryPerformed = true
                // Topology recovery owns placement. A clipped menu bar must
                // not reset the position to zero and fight its boundary.
                self.replaceMainStatusItem()
                self.scheduleStartupReadinessCheck()
                return
            }
            try? StartupReadinessStore.save(readiness)
        }
    }

    private func currentStartupReadiness() -> StartupReadiness {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let button = statusItem?.button
        let attached = button?.window != nil
        let pixels = button?.image.map(Self.hasVisiblePixels) ?? false
        let windows = MenuBarWindowBridge.windows().filter { $0.ownerPID == getpid() }
        let main = windows.first { $0.title == "BinDriveMain" }
        let anchor = windows.first { $0.title == "BinDriveHiddenAnchor" }
        let visible = main.map { item in
            NSScreen.screens.contains {
                item.onScreen && item.frame.width > 0 && item.frame.maxX > $0.frame.minX && item.frame.minX < $0.frame.maxX
            }
        } ?? false
        let modes = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "com.workbuddy.bindrive")?["menu-bar-icon-hiding.modes"] as? [String: String] ?? [:]
        let hiding = licenseModel.hasAccess
            && modes.values.contains { $0 != "visible" }
        let boundaryReady = !hiding || (menuBarIconModel.layoutHealth?.boundaryReady == true && main != nil && anchor != nil
            && abs(main!.frame.minX - anchor!.frame.maxX) < 2
            && abs(main!.frame.midY - anchor!.frame.midY) < 2)
        return StartupReadiness(
            processIdentifier: getpid(), build: build,
            statusItemAttached: attached, imageHasVisiblePixels: pixels,
            mainItemVisible: visible, boundaryReady: boundaryReady,
            actionConfigured: button?.target === self && button?.action == #selector(togglePopover(_:))
        )
    }

    private static func hasVisiblePixels(_ image: NSImage) -> Bool {
        guard let data = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: data) else { return false }
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 {
                return true
            }
        }
        return false
    }

}

/// Optional desktop adapters have one explicit lifecycle, separate from NAS setup.
/// CLI/test hosts never instantiate them or request accessibility capabilities.
@MainActor
final class DesktopFeatures {
    let inputMethod = InputMethodSwitchingModel()
    private let anchor = MenuBarHiddenAnchorController()
    lazy var menuBar = MenuBarIconHidingModel(anchorController: anchor)
    let scroll = ScrollOptimizationModel()
    let timeMachine = TimeMachineManagementModel()
    let search = SearchFeature()
    private var started = false

    func start() {
        guard !started else { return }
        start(visibility: nil)
    }

    /// 按页签开关启动对应功能；被用户关闭的功能不启动。
    /// visibility 为 nil 时全部启动（兼容旧调用与测试宿主）。
    func start(visibility: MenuTabVisibilityStore?) {
        guard !started else { return }
        started = true
        // 收纳条固定在首页，不再有独立页签；授权通过即启动。
        menuBar.prepareForLaunch()
        menuBar.start()
        if visibility?.isVisible(.inputMethod) ?? true { inputMethod.start() }
        if visibility?.isVisible(.scrollOptimization) ?? true { scroll.start() }
        if visibility?.isVisible(.search) ?? true { search.start() }
    }

    func stop(waitForMenuCleanup: Bool = false) {
        guard started else { return }
        started = false
        inputMethod.stop()
        menuBar.stop()
        scroll.stop()
        search.stop()
        search.setClipboardEnabled(false)
        if waitForMenuCleanup, !menuBar.finishMovementShutdown() {
            fputs("菜单栏退出清理未在450ms内确认\n", stderr)
        }
    }
}
