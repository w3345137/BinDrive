import AppKit
import Carbon.HIToolbox
import FileProvider
import Observation
import SwiftUI

@MainActor
@Observable
final class SearchFeature {
    private(set) var query = ""
    private(set) var results: [LauncherResult] = []
    private(set) var isSearching = false
    private(set) var customActionRunning = false
    private(set) var customSearchSummary = "尚未添加自定义搜索"
    private(set) var customSearchProviders: [CustomSearchProvider] = []
    private(set) var customSearchErrors: [String] = []

    func refreshCustomSearch() {
        Task {
            let snapshot = await Task.detached(priority: .utility) { CustomSearchStore.scan() }.value
            customSearchProviders = snapshot.providers
            customSearchErrors = snapshot.errors
            let names = snapshot.providers.map { "\($0.name)：\($0.keyword) 查询" }.joined(separator: " · ")
            customSearchSummary = (names.isEmpty ? "尚未添加自定义搜索" : names)
                + (snapshot.errors.isEmpty ? "" : " · \(snapshot.errors.count) 项配置需修正：\(snapshot.errors[0])")
        }
    }
    private(set) var message = "输入文件名；输入 in 关键词搜索本机正文"
    private(set) var lastDownloadedURL: URL?
    private(set) var shortcutReady = false
    let clipboard: ClipboardHistoryModel
    /// ⌘Space 面板右栏（剪贴板列）是否显示；由功能开关驱动，关闭后整列从面板消失
    private(set) var clipboardEnabled = true

    private let service = SearchService()
    private var panelController: SearchPanelController?
    private var searchTask: Task<Void, Never>?
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var lastShortcutAt = Date.distantPast

    init(clipboard: ClipboardHistoryModel = ClipboardHistoryModel()) {
        self.clipboard = clipboard
    }

    func start() {
        guard hotKeyHandler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        let handlerStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr,
                  identifier.signature == SearchFeature.hotKeySignature else { return OSStatus(eventNotHandledErr) }
            let feature = Unmanaged<SearchFeature>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { feature.handleShortcut() }
            return noErr
        }, 1, &eventType, pointer, &hotKeyHandler)
        guard handlerStatus == noErr else {
            recordShortcutStatus(handlerStatus)
            return
        }
        let identifier = EventHotKeyID(signature: Self.hotKeySignature, id: 1)
        let status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(cmdKey), identifier,
                                         GetApplicationEventTarget(), 0, &hotKeyRef)
        recordShortcutStatus(status)
        if !shortcutReady {
            message = "⌘Space 被其他应用占用，请先释放该快捷键"
            if let hotKeyHandler { RemoveEventHandler(hotKeyHandler) }
            hotKeyHandler = nil
        }
    }

    func stop() {
        searchTask?.cancel()
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let hotKeyHandler { RemoveEventHandler(hotKeyHandler) }
        hotKeyRef = nil; hotKeyHandler = nil; shortcutReady = false
        UserDefaults.standard.set(false, forKey: "BinDrive.Search.shortcutReady")
        panelController?.close()
    }

    /// 剪贴板历史有独立的功能开关，生命周期不由搜索热键托管。
    /// 注意 start/stop 里都不再碰 clipboard，由 AppDelegate 按开关驱动。
    func setClipboardEnabled(_ enabled: Bool) {
        clipboardEnabled = enabled
        if enabled { clipboard.start() } else { clipboard.stop() }
    }

    func togglePanel() {
        if panelController?.isVisible == true { panelController?.close(); return }
        if panelController == nil { panelController = SearchPanelController(feature: self) }
        refreshCustomSearch()
        setQuery("")
        panelController?.show()
    }

    private func handleShortcut() {
        let now = Date()
        guard now.timeIntervalSince(lastShortcutAt) > 1 else { return }
        lastShortcutAt = now
        togglePanel()
    }

    func closePanel() {
        panelController?.close()
    }

    func setQuery(_ value: String) {
        query = value
        searchTask?.cancel()
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            results = []; isSearching = false; message = "输入文件名；输入 in 关键词搜索本机正文"
            return
        }
        isSearching = true
        results = []
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self else { return }
            do {
                let snapshot = await Task.detached(priority: .userInitiated) { CustomSearchStore.scan() }.value
                guard !Task.isCancelled, self.query == value else { return }
                if let error = snapshot.error(for: value) { throw CustomSearchFailure(text: error) }
                let parsed = LauncherQuery(rawValue: value, providers: snapshot.providers)
                message = parsed.statusMessage
                let found = try await service.search(parsed)
                guard !Task.isCancelled, self.query == value else { return }
                results = found
                message = found.isEmpty ? "没有找到结果" : "找到 \(found.count) 项"
            } catch {
                guard !Task.isCancelled else { return }
                results = []
                message = error.localizedDescription
            }
            isSearching = false
        }
    }

    func openCustomSearchFolder() {
        do {
            try FileManager.default.createDirectory(at: CustomSearchStore.directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            if let guide = Bundle.main.url(forResource: "CustomSearchGuide", withExtension: "md") {
                let target = CustomSearchStore.directory.appendingPathComponent("使用说明.md")
                if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: guide, to: target) }
            }
            NSWorkspace.shared.open(CustomSearchStore.directory)
        } catch { message = "无法打开自定义搜索文件夹" }
    }

    func performCustomAction(_ result: LauncherResult) {
        guard !customActionRunning else { return }
        customActionRunning = true
        message = "正在执行 \(result.customItem?.actionTitle ?? "动作")…"
        Task {
            defer { customActionRunning = false }
            do {
                let response = try await service.performCustomAction(result)
                if let raw = response.fileURL, let url = URL(string: raw), url.isFileURL,
                   FileManager.default.fileExists(atPath: url.path) {
                    lastDownloadedURL = url
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                message = response.message ?? "动作已完成"
            } catch { message = error.localizedDescription }
        }
    }

    func open(_ result: LauncherResult) {
        if let url = result.url { NSWorkspace.shared.open(url); panelController?.close(); return }
        guard let path = result.remotePath else { return }
        Task {
            guard let manager = NSFileProviderManager(for: AppModel.nasDomain),
                  let root = try? await manager.getUserVisibleURL(for: .rootContainer) else { return }
            NSWorkspace.shared.open(root.appending(path: path))
            panelController?.close()
        }
    }


    private static let hotKeySignature: OSType = 0x42445352 // BDSR

    private func recordShortcutStatus(_ status: OSStatus) {
        shortcutReady = status == noErr
        UserDefaults.standard.set(shortcutReady, forKey: "BinDrive.Search.shortcutReady")
        UserDefaults.standard.set(Int(status), forKey: "BinDrive.Search.shortcutStatus")
        if status != noErr { NSLog("BinDrive Search hotkey registration failed: %d", status) }
    }

}

private extension LauncherQuery {
    var statusMessage: String {
        switch self {
        case .name: "正在搜索本机与 NAS 文件名…"
        case .contents: "正在搜索本机已索引文件的正文…"
        case .custom: "正在执行自定义搜索…"
        }
    }
}

@MainActor
final class SearchPanelController: NSWindowController, NSWindowDelegate {
    private let feature: SearchFeature

    init(feature: SearchFeature) {
        self.feature = feature
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 500),
                            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .windowBackgroundColor
        panel.contentViewController = NSHostingController(rootView: SearchWindowView(feature: feature))
        super.init(window: panel)
        panel.delegate = self
    }

    required init?(coder: NSCoder) { nil }

    func windowDidResignKey(_ notification: Notification) {
        // Spotlight 式行为：焦点离开即关闭，避免面板沉底残留后
        // 被 NSApp.activate 带到前台，造成"点菜单栏图标弹出搜索框"的错觉
        window?.close()
    }

    var isVisible: Bool { window?.isVisible == true }
    func show() {
        guard let window else { return }
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
        if let visibleFrame = screen?.visibleFrame {
            // 剪贴板开关关掉时右栏整列不渲染，窗口收窄到纯搜索列宽度
            let size = NSSize(width: feature.clipboardEnabled ? 1000 : 720, height: 500)
            window.setFrame(NSRect(origin: Self.centeredOrigin(windowSize: size, visibleFrame: visibleFrame), size: size),
                            display: true)
        } else {
            window.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }


    nonisolated static func centeredOrigin(windowSize: NSSize, visibleFrame: NSRect) -> NSPoint {
        NSPoint(x: visibleFrame.midX - windowSize.width / 2,
                y: visibleFrame.midY - windowSize.height / 2)
    }
}
