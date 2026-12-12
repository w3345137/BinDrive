import AppKit
import ApplicationServices
import BinDriveCore
import Foundation

/// 面向智能体的 JSON 命令行接口。与图形界面并行存在：
///
///   BinDrive --agent-status                      只读状态快照（JSON）
///   BinDrive --agent-nas-dashboard               读取运行中的 NAS 看板（JSON）
///   BinDrive --agent-set-feature nas off         关/开某个功能页签
///   BinDrive --agent-set-remote-access on        开/关外网访问（自建远程组网）
///   BinDrive --agent-set-remote-target 100.x.x.x:5001   设 NAS 的 tailnet 地址
///
/// 外网访问配置链是为智能体驱动设计的主线：status 里的
/// remoteAccess.nextStep 直接给出机读的下一步（disabled / set-target /
/// authorize / wait / ready），智能体按它轮询推进即可完成整条配置，
/// 不需要理解 helper 的内部状态机。
/// 设计约束：
/// - 全部是独立短进程，不与运行中的 App 抢端口、不启动任何网络服务；
/// - 写操作只改 UserDefaults，然后发 Darwin 通知，运行中的 App 收到后
///   重读并执行与用户在面板里点开关完全相同的启停路径；
/// - 授权类动作（组网授权链接）不代开浏览器，只在 status 里暴露
///   authURL，由智能体自己决定何时 `open`。
enum AgentInterface {
    /// 运行中的 App 收到此通知后重读功能开关与外网访问设置
    static let defaultsChangedNotification = Notification.Name("com.workbuddy.bindrive.agent.defaultsChanged")
    private static let dashboardRequest = Notification.Name(
        "com.workbuddy.bindrive.agent.nasDashboard.request"
    )

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        switch arguments.first {
        case "--agent-status":
            printJSON(statusReport())
            return 0
        case "--agent-nas-dashboard":
            return await readNASDashboard()
        case "--agent-custom-search":
            do {
                let query = LauncherQuery(rawValue: arguments[1])
                guard case .custom = query else {
                    printJSON(["ok": false, "error": "未配置对应的自定义搜索关键词"]); return 2
                }
                let results = try await SearchService().search(query)
                printJSON(["ok": true, "count": results.count, "items": results.map {
                    ["id": $0.id, "title": $0.title, "subtitle": $0.subtitle, "actionTitle": $0.customItem?.actionTitle ?? ""]
                }])
                return 0
            } catch {
                printJSON(["ok": false, "error": error.localizedDescription]); return 1
            }
        case "--agent-set-feature":
            return setFeature(arguments[1], arguments[2])
        case "--agent-set-remote-access":
            return setRemoteAccess(arguments[1])
        case "--agent-set-remote-target":
            return setRemoteTarget(arguments[1])
        case "--agent-set-sync-paused":
            return setSyncPaused(arguments[1])
        default:
            printJSON(["ok": false, "error": "未知命令。运行 --help 查看支持的命令。"])
            return 2
        }
    }

    // Notifications carry only the request identifier. The dashboard, which
    // can contain private filenames, stays inside the application's container.
    @MainActor
    static func observeNASDashboard(model: AppModel) -> NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(
            forName: dashboardRequest, object: nil, queue: .main
        ) { [weak model] note in
            guard let name = note.object as? String,
                  let id = UUID(uuidString: name) else { return }
            Task { @MainActor [weak model] in
                guard let model,
                      let directory = try? dashboardRequestDirectory(id),
                      FileManager.default.fileExists(atPath: directory.path) else { return }
                let response = directory.appendingPathComponent("snapshot.json")
                do {
                    let data = try JSONSerialization.data(withJSONObject: dashboardReport(model))
                    try data.write(to: response, options: .atomic)
                } catch {
                    // A caller that timed out may already have removed its directory.
                    return
                }
            }
        }
    }

    private static func dashboardRequestDirectory(_ id: UUID) throws -> URL {
        try BinDrivePaths.localUploadDirectoryURL().deletingLastPathComponent()
            .appendingPathComponent("DashboardRequests", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    @MainActor
    private static func readNASDashboard() async -> Int32 {
        guard menuAppIsRunning() else {
            printJSON(["ok": false, "error": "BinDrive 菜单栏应用未运行"])
            return 1
        }
        do {
            let id = UUID()
            let directory = try dashboardRequestDirectory(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let response = directory.appendingPathComponent("snapshot.json")
            DistributedNotificationCenter.default().postNotificationName(
                dashboardRequest, object: id.uuidString, userInfo: nil, deliverImmediately: true
            )
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if let data = try? Data(contentsOf: response) {
                    print(String(decoding: data, as: UTF8.self))
                    return 0
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            printJSON(["ok": false, "error": "运行中的 BinDrive 未在 5 秒内返回看板数据"])
            return 1
        } catch {
            printJSON(["ok": false, "error": error.localizedDescription])
            return 1
        }
    }

    private static func nullable<T>(_ value: T?) -> Any {
        value.map { $0 as Any } ?? NSNull()
    }

    @MainActor
    private static func dashboardReport(_ model: AppModel) -> [String: Any] {
        let status = model.dashboardSyncStatus
        let pinned = model.overallDownloadProgress.map { progress -> [String: Any] in
            [
                "totalFiles": progress.totalFiles, "localFiles": progress.localFiles,
                "totalBytes": progress.totalBytes, "localBytes": progress.localBytes,
                "remainingFiles": progress.remainingFiles, "fractionCompleted": progress.fractionCompleted,
            ]
        }
        let pending = model.pendingTransferSummary.map { summary -> [String: Int64] in
            [
                "totalFiles": Int64(summary.totalFiles), "totalBytes": summary.totalBytes,
                "downloadFiles": Int64(summary.downloadFiles), "downloadBytes": summary.downloadBytes,
                "uploadFiles": Int64(summary.uploadFiles), "uploadBytes": summary.uploadBytes,
                "queuedUploadFiles": Int64(summary.queuedUploadFiles), "queuedUploadBytes": summary.queuedUploadBytes,
                "failedFiles": Int64(summary.failedFiles),
            ]
        }
        let active = model.dashboardActivities.filter { $0.status == .active }
        return [
            "schema": 1, "ok": true, "capturedAt": Date().timeIntervalSince1970,
            "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
            "connection": [
                "configured": model.hasStoredNASConfiguration, "ready": model.isNASConnectionReady,
                "status": model.nasConnectionStatus, "message": model.nasConnectionMessage,
                "location": model.nasConnectionLocation, "needsOTP": model.nasNeedsOTP,
                "certificateTrustRequired": model.nasCertificateChange != nil,
            ],
            "sync": [
                "phase": model.phase.rawValue, "title": status.title, "detail": status.detail,
                "paused": model.isPaused, "licenseBlocked": model.isLicenseBlocked,
                "systemPendingCount": nullable(model.dashboardSystemPendingCount),
                "finderFailedFiles": model.finderUploadErrors.count,
                "finderUploadErrors": model.finderUploadErrors,
                "systemUploadPendingCount": nullable(model.dashboardSystemUploadPendingCount),
                "systemPendingCountIsLimited": model.systemPendingCountIsLimited,
                "systemTransferInProgress": model.systemTransferInProgress,
                "issue": nullable(model.syncIssueText),
                "availabilityActionMessage": nullable(model.availabilityActionMessage),
                "telemetryErrors": model.telemetryErrors,
            ],
            "menuBar": ["symbol": model.menuBarSymbol, "label": model.menuBarAccessibilityStatus],
            "index": [
                "itemCount": nullable(model.nasIndexedItemCount),
                "totalBytes": nullable(model.nasIndexedTotalBytes),
                "message": model.placeholderIndexMessage,
            ],
            "nasVolume": nullable(model.nasVolumeSpace.map { space -> [String: Any] in
                [
                    "shareName": space.shareName,
                    "usedBytes": space.usedBytes,
                    "freeBytes": space.freeBytes,
                    "totalBytes": space.totalBytes,
                ]
            }),
            "speed": ["downloadBytesPerSecond": model.nasDownloadBytesPerSecond,
                      "uploadBytesPerSecond": model.nasUploadBytesPerSecond],
            "pinned": nullable(pinned),
            "pendingTransfers": nullable(pending),
            "localDownloaded": ["files": Int64(model.localDownloadedFileCount), "bytes": model.localDownloadedBytes],
            "remoteAccess": ["enabled": model.isRemoteAccessEnabled, "message": model.tunnelConnectionMessage],
            "fileActivity": ["activeCount": active.count, "recent": model.visibleDashboardActivities.map(activityReport)],
        ]
    }

    private static func activityReport(_ activity: NASDashboardActivity) -> [String: Any] {
        var fields: [String: Any] = [
            "id": activity.id, "relativePath": activity.relativePath,
            "status": activity.status.rawValue, "updatedAt": activity.updatedAt.timeIntervalSince1970,
            "waitingForRetry": activity.isWaitingForRetry, "heldForReview": activity.isHeldForReview,
        ]
        switch activity {
        case let .transfer(item):
            fields["kind"] = item.direction.rawValue
            fields["totalBytes"] = item.totalBytes
            fields["transferredBytes"] = item.transferredBytes
            fields["requestSource"] = item.requestSource.rawValue
            fields["requestSourceLabel"] = item.requestSource.label
            fields["startedAt"] = item.startedAt.timeIntervalSince1970
            fields["completedAt"] = nullable(item.completedAt?.timeIntervalSince1970)
            fields["error"] = nullable(item.errorMessage)
        case let .namespace(item):
            fields["kind"] = item.kind.rawValue
            fields["previousPath"] = nullable(item.previousPath)
            fields["startedAt"] = item.startedAt.timeIntervalSince1970
            fields["completedAt"] = nullable(item.completedAt?.timeIntervalSince1970)
            fields["error"] = nullable(item.errorMessage)
            if let release = item.releaseProgress {
                fields["releaseProgress"] = [
                    "total": release.total, "completed": release.completed, "waiting": release.waiting,
                    "failed": release.failed, "awaitingSystem": release.awaitingSystem, "runnable": release.runnable,
                    "nextRetry": nullable(release.nextRetry?.timeIntervalSince1970), "status": release.statusText,
                ] as [String: Any]
            }
            fields["releaseIssues"] = item.releaseIssues.map {
                ["relativePath": $0.relativePath, "reason": $0.reason.rawValue,
                 "errorDomain": $0.errorDomain, "errorCode": $0.errorCode, "detail": $0.detail] as [String: Any]
            }
        }
        return fields
    }

    /// Pauses or resumes NAS sync for the local update flow. The running app
    /// observes `defaultsChangedNotification` and applies the same path as the
    /// menu button, so scripts never have to drive the UI.
    static func setSyncPaused(_ stateArgument: String,
                              notify: (Notification.Name) -> Void = postDefaultsChanged) -> Int32 {
        guard let paused = parseOnOff(stateArgument) else {
            printJSON(["ok": false, "error": "状态只接受 on / off"])
            return 2
        }
        SyncPauseState.setPaused(paused)
        // This CLI exits immediately; flush the shared preference before the
        // running app receives the notification or this process terminates.
        UserDefaults(suiteName: BinDrivePaths.applicationGroupIdentifier)?.synchronize()
        notify(defaultsChangedNotification)
        printJSON(["ok": true, "syncPaused": paused])
        return 0
    }

    // MARK: - 只读状态

    struct StatusSnapshot {
        let bundleIdentifier: String
        let version: String
        let build: String
        let menuAppRunning: Bool
        let accessibility: Bool
        let fullDiskAccess: Bool?
        let spotlightOccupiesCmdSpace: Bool
        let remoteAccessEnabled: Bool
        let target: String
        let runtime: BinDriveTunnelRuntime?
        let nasConfigured: Bool
        let clipboardCount: Int

        @MainActor
        static func live(defaults: UserDefaults) -> Self {
            let bundle = Bundle.main
            let target = (try? String(contentsOf: BinDrivePaths.remoteTunnelTargetURL(), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let clipboardCount = (try? BinDrivePaths.clipboardHistoryDirectoryURL())
                .map { ClipboardHistoryModel.load(from: $0).count } ?? 0
            return Self(
                bundleIdentifier: bundle.bundleIdentifier ?? "",
                version: bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
                build: bundle.infoDictionary?["CFBundleVersion"] as? String ?? "",
                menuAppRunning: AgentInterface.menuAppIsRunning(),
                accessibility: AXIsProcessTrusted(),
                // This CLI runs as a separate process. TCC may attribute its file
                // access to the launching terminal, so probing here can report
                // true while the menu app's own Full Disk Access is disabled.
                fullDiskAccess: nil,
                spotlightOccupiesCmdSpace: SetupChecklistModel.probeSpotlightCmdSpace(),
                remoteAccessEnabled: AppModel.resolveRemoteAccessEnabled(defaults: defaults),
                target: target,
                runtime: try? BinDriveTunnelRuntimeStore.load(),
                nasConfigured: AppModel.storedNASConfigurationIsComplete(),
                clipboardCount: clipboardCount
            )
        }
    }

    @MainActor
    static func statusReport(defaults: UserDefaults = .standard) -> [String: Any] {
        statusReport(defaults: defaults, snapshot: .live(defaults: defaults))
    }

    @MainActor
    static func statusReport(defaults: UserDefaults, snapshot: StatusSnapshot) -> [String: Any] {
        let hidden = MenuTabVisibilityStore.hiddenTabs(defaults: defaults)

        var features: [String: Bool] = [:]
        for section in MenuSection.allCases where section != .home {
            features[section.agentKey] = !hidden.contains(section)
        }

        var remoteAccess: [String: Any] = [
            "enabled": snapshot.remoteAccessEnabled,
        ]
        if !snapshot.target.isEmpty {
            remoteAccess["target"] = snapshot.target
        }
        if let runtime = snapshot.runtime {
            remoteAccess["state"] = runtime.status
            remoteAccess["summary"] = runtime.connectionSummary
            if let dataPath = runtime.dataPath { remoteAccess["dataPath"] = dataPath }
            if let ips = runtime.tunnelIPs { remoteAccess["tunnelIPs"] = ips }
            if let backendState = runtime.backendState { remoteAccess["backendState"] = backendState }
            if let controlStatus = runtime.controlStatus { remoteAccess["controlStatus"] = controlStatus }
            if let latency = runtime.latencyMS { remoteAccess["latencyMS"] = latency }
            if let authURL = runtime.authURL { remoteAccess["authURL"] = authURL }
        }
        remoteAccess["nextStep"] = remoteNextStep(
            enabled: snapshot.remoteAccessEnabled,
            target: snapshot.target,
            runtime: snapshot.runtime
        )

        return [
            "schema": 1,
            "app": [
                "bundleIdentifier": snapshot.bundleIdentifier,
                "version": snapshot.version,
                "build": snapshot.build,
                "menuAppRunning": snapshot.menuAppRunning,
            ],
            "permissions": [
                "accessibility": snapshot.accessibility,
                "fullDiskAccess": snapshot.fullDiskAccess.map { $0 as Any } ?? NSNull(),
                "fullDiskAccessSource": snapshot.fullDiskAccess == nil
                    ? "unavailableInHelperProcess" : "injectedSnapshot",
                "spotlightOccupiesCmdSpace": snapshot.spotlightOccupiesCmdSpace,
                "shortcutReady": defaults.bool(forKey: "BinDrive.Search.shortcutReady"),
            ],
            "features": features,
            "inputMethod": [
                "enabled": defaults.object(forKey: InputMethodSwitchingModel.DefaultsKey.enabled) as? Bool ?? true,
                "defaultSourceID": defaults.string(forKey: InputMethodSwitchingModel.DefaultsKey.defaultSourceID)
                    ?? InputMethodRulePolicy.sogouPinyinSourceID,
            ],
            "remoteAccess": remoteAccess,
            "nas": ["configured": snapshot.nasConfigured],
            "clipboard": [
                "enabled": !hidden.contains(.clipboard),
                "itemCount": snapshot.clipboardCount,
            ],
        ]
    }

    /// 同 bundle 的其他运行实例 = 菜单栏 App 本体在跑（本进程是 CLI 短进程）
    private static func menuAppIsRunning() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let pid = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains { $0.processIdentifier != pid }
    }

    // MARK: - 写操作

    static func setFeature(
        _ sectionArgument: String, _ stateArgument: String,
        defaults: UserDefaults = .standard,
        notify: (Notification.Name) -> Void = postDefaultsChanged
    ) -> Int32 {
        guard let section = MenuSection.agentSection(for: sectionArgument), section != .home else {
            printJSON(["ok": false, "error": "未知页签「\(sectionArgument)」；可选：nas / input-method / scroll-optimization / time-machine / search / clipboard"])
            return 2
        }
        guard let visible = parseOnOff(stateArgument) else {
            printJSON(["ok": false, "error": "状态只接受 on / off"])
            return 2
        }
        var hidden = MenuTabVisibilityStore.hiddenTabs(defaults: defaults)
        if visible { hidden.remove(section) } else { hidden.insert(section) }
        defaults.set(hidden.map(\.rawValue).sorted(), forKey: MenuTabVisibilityStore.storageKey)
        notify(defaultsChangedNotification)
        printJSON(["ok": true, "section": section.agentKey, "visible": visible])
        return 0
    }

    static func setRemoteAccess(
        _ stateArgument: String,
        defaults: UserDefaults = .standard,
        notify: (Notification.Name) -> Void = postDefaultsChanged
    ) -> Int32 {
        guard let enabled = parseOnOff(stateArgument) else {
            printJSON(["ok": false, "error": "状态只接受 on / off"])
            return 2
        }
        defaults.set(enabled, forKey: AppModel.remoteAccessEnabledDefaultsKey)
        notify(defaultsChangedNotification)
        printJSON(["ok": true, "remoteAccessEnabled": enabled])
        return 0
    }

    /// 机读的下一步指引：智能体轮询 status 后按此推进，不必理解内部状态机。
    /// disabled → 先 --agent-set-remote-access on；
    /// set-target → 先 --agent-set-remote-target host:port；
    /// authorize → authURL 已给出，open 它完成登录授权；
    /// wait → helper 正在启动/重连，稍后重新轮询；ready → 配置完成。
    nonisolated static func remoteNextStep(
        enabled: Bool, target: String, runtime: BinDriveTunnelRuntime?
    ) -> String {
        guard enabled else { return "disabled" }
        guard !target.isEmpty else { return "set-target" }
        if let runtime, let authURL = runtime.authURL, !authURL.isEmpty { return "authorize" }
        if let runtime, runtime.status == "ready", runtime.isCurrent { return "ready" }
        return "wait"
    }

    static func setRemoteTarget(
        _ targetArgument: String,
        write: (String) throws -> Void = { try BinDriveTunnelRuntimeStore.saveTarget($0) },
        notify: (Notification.Name) -> Void = postDefaultsChanged
    ) -> Int32 {
        guard let normalized = AppModel.normalizedTunnelTarget(targetArgument) else {
            printJSON(["ok": false, "error": "格式应为「主机:端口」，例如 100.64.0.1:5001"])
            return 2
        }
        do {
            try write(normalized)
        } catch {
            printJSON(["ok": false, "error": "写入 target 文件失败：\(error.localizedDescription)"])
            return 1
        }
        // helper 每次连接都重读 target 文件，无需重启；通知运行中的 App 回读显示
        notify(defaultsChangedNotification)
        printJSON(["ok": true, "target": normalized])
        return 0
    }

    private static func parseOnOff(_ raw: String) -> Bool? {
        switch raw.lowercased() {
        case "on", "1", "true", "yes": true
        case "off", "0", "false", "no": false
        default: nil
        }
    }

    private static func postDefaultsChanged(_ name: Notification.Name) {
        // The menu-bar process can be inactive. Pause/resume is a control
        // message, not a cosmetic notification that may wait for activation.
        DistributedNotificationCenter.default().postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: true)
    }

    private static func printJSON(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        print(String(decoding: data, as: UTF8.self))
    }
}
