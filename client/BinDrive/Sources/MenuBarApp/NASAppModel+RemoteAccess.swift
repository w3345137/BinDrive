import AppKit
import CFNetwork
@preconcurrency import FileProvider
import Foundation
import Observation
import OSLog
import BinDriveAuth
import BinDriveCore
import BinDriveSyncKernel

extension AppModel {
    /// 外网访问开关：开 = 启动应用内自建隧道（tsnet）节点；关 = 停节点、清授权状态、
    /// 删除 runtime.json（还在用 loopback 代理的服务立刻失效，不等 20 秒自然过期）。
    func setRemoteAccessEnabled(_ enabled: Bool) {
        guard enabled != isRemoteAccessEnabled else { return }
        isRemoteAccessEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.remoteAccessEnabledDefaultsKey)
        if enabled {
            tunnelConnectionMessage = "正在启动应用内连接"
            startTunnelHelper()
        } else {
            tunnelLaunchTask?.cancel()
            tunnelLaunchTask = nil
            tunnelMonitorTask?.cancel()
            tunnelMonitorTask = nil
            tunnelRestartTask?.cancel()
            tunnelRestartTask = nil
            // Keep ownership until the old listener exits. A fast off/on
            // must never race a second node against the same state directory.
            if let process = tunnelHelperProcess, process.isRunning {
                process.terminationHandler = { [weak self] finished in
                    Task { @MainActor in
                        guard let self, self.tunnelHelperProcess === finished else { return }
                        self.tunnelHelperProcess = nil
                        if self.isRemoteAccessEnabled { self.startTunnelHelper() }
                        else { self.clearTunnelRuntime() }
                    }
                }
                process.terminate()
            } else {
                tunnelHelperProcess = nil
                clearTunnelRuntime()
            }
            tunnelAuthorizationURL = nil
            tunnelConnectionMessage = "外网访问已关闭"
        }
    }

    private func clearTunnelRuntime() {
        guard !isRemoteAccessEnabled, tunnelHelperProcess == nil,
              let url = try? BinDrivePaths.remoteTunnelRuntimeURL() else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 智能体 CLI（--agent-set-feature / --agent-set-remote-access）改写
    /// defaults 后发来通知，这里重读并执行与面板开关一致的启停路径。
    /// 同时回读组网目标地址：--agent-set-remote-target 直写 target 文件，
    /// 卡片里的输入框借此保持同步。
    func reloadRemoteAccessFromDefaults() {
        let stored = UserDefaults.standard.object(forKey: Self.remoteAccessEnabledDefaultsKey) as? Bool
        if let stored { setRemoteAccessEnabled(stored) }
        let target = (try? String(contentsOf: BinDrivePaths.remoteTunnelTargetURL(), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if target != tunnelTarget { tunnelTarget = target }
    }

    /// 保存 NAS 的远程组网地址。helper 每次连接都重读 target 文件，无需重启。
    @discardableResult
    func saveTunnelTarget(_ raw: String) -> Bool {
        guard let normalized = Self.normalizedTunnelTarget(raw) else { return false }
        do {
            try BinDriveTunnelRuntimeStore.saveTarget(normalized)
            tunnelTarget = normalized
            return true
        } catch {
            reportTelemetryFailure(error, source: "外网访问")
            return false
        }
    }

    static let defaultTunnelControlURL = "https://controlplane.tailscale.com"

    static func activeTunnelControlURL() -> String {
        if let file = try? BinDrivePaths.remoteTunnelControlURLFile(),
           let raw = try? String(contentsOf: file, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
                return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
            }
        }
        return defaultTunnelControlURL
    }

    func startTunnelHelper() {
        guard isRemoteAccessEnabled, !isQuitting, tunnelHelperProcess?.isRunning != true, tunnelLaunchTask == nil else { return }
        let controlURL = Self.activeTunnelControlURL()
        if let systemProxy = Self.tunnelHelperProxyArgument() {
            tunnelLaunchTask = Task { [weak self] in
                let directReachable = await Self.probeDirectTunnelControl(controlURL: controlURL)
                await MainActor.run {
                    guard let self, !Task.isCancelled else { return }
                    self.tunnelLaunchTask = nil
                    guard !self.isQuitting, self.isRemoteAccessEnabled,
                          self.tunnelHelperProcess?.isRunning != true else { return }
                    let chosenProxy = Self.resolveTunnelHelperProxy(
                        systemProxy: systemProxy,
                        directControlReachable: directReachable
                    )
                    NSLog("BinDrive tunnel control plane=%@ mode=%@", controlURL, chosenProxy == nil ? "direct" : "system-proxy-fallback")
                    self.launchTunnelHelperProcess(proxy: chosenProxy, controlURL: controlURL)
                }
            }
            return
        }
        launchTunnelHelperProcess(proxy: nil, controlURL: controlURL)
    }

    private func launchTunnelHelperProcess(proxy: String?, controlURL: String = AppModel.activeTunnelControlURL()) {
        guard isRemoteAccessEnabled, !isQuitting, tunnelHelperProcess?.isRunning != true else { return }
        do {
            let helper = Bundle.main.bundleURL
                .appendingPathComponent("Contents/Helpers/bindrive-tsnet")
            guard FileManager.default.isExecutableFile(atPath: helper.path) else {
                tunnelConnectionMessage = "应用内连接组件尚未安装"
                return
            }
            let process = Process()
            process.executableURL = helper
            process.arguments = [
                "--control-url", controlURL,
                "--state-dir", try BinDrivePaths.remoteTunnelStateDirectoryURL().path,
                "--runtime", try BinDrivePaths.remoteTunnelRuntimeURL().path,
                "--target-file", try BinDrivePaths.remoteTunnelTargetURL().path,
                "--listen", Self.helperListenAddress,
                "--smb-port", "445",
                "--smb-listen", Self.helperSMBListenAddress,
                "--ssh-port", "22",
                "--ssh-listen", Self.helperSSHListenAddress,
                "--sync-port", "9443",
                "--sync-listen", Self.helperSyncListenAddress,
                "--parent-pid", String(ProcessInfo.processInfo.processIdentifier)
            ]
            if let proxy {
                process.arguments! += ["--proxy", proxy]
            }
            process.environment = Self.tunnelHelperEnvironment()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            tunnelHelperProcess = process
            tunnelRecovery.helperStarted()
            monitorTunnelRuntime()
        } catch {
            tunnelConnectionMessage = "应用内连接启动失败：\(error.localizedDescription)"
            monitorTunnelRuntime()
        }
    }

    #if APP_STORE
    static let helperListenAddress = "127.0.0.1:56446"
    static let helperSMBListenAddress = "127.0.0.1:56445"
    static let helperSSHListenAddress = "127.0.0.1:56422"
    static let helperSyncListenAddress = "127.0.0.1:56447"
    #else
    static let helperListenAddress = "127.0.0.1:55446"
    static let helperSMBListenAddress = "127.0.0.1:55445"
    static let helperSSHListenAddress = "127.0.0.1:55422"
    static let helperSyncListenAddress = "127.0.0.1:55447"
    #endif

    func monitorTunnelRuntime() {
        tunnelMonitorTask?.cancel()
        tunnelMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.isQuitting else { return }
                var readyForTraffic = false
                if self.tunnelHelperProcess?.isRunning != true {
                    if self.tunnelLaunchTask == nil {
                        self.scheduleTunnelRestart()
                    }
                } else {
                    let runtime = try? BinDriveTunnelRuntimeStore.load()
                    if let runtime {
                        self.tunnelAuthorizationURL = runtime.authURL.flatMap(URL.init(string:))
                        self.tunnelConnectionMessage = runtime.connectionSummary
                        if runtime.isReadyForTraffic {
                            NASRequestGate.open()
                            readyForTraffic = true
                        }
                    }
                    if let reason = self.tunnelRecovery.observe(runtime, now: ProcessInfo.processInfo.systemUptime) {
                        self.scheduleTunnelRestart(reason: reason)
                    }
                }
                let sleepDuration: Duration = (readyForTraffic && !self.isMenuPopoverOpen) ? .seconds(5) : .seconds(1)
                try? await Task.sleep(for: sleepDuration)
            }
        }
    }

    func scheduleTunnelRestart(reason: String = "连接组件已退出") {
        guard isRemoteAccessEnabled, !isQuitting, tunnelRestartTask == nil else { return }
        guard let delay = tunnelRecovery.reserveRestart(now: ProcessInfo.processInfo.systemUptime) else {
            tunnelConnectionMessage = "NAS 暂不可达 · 自动恢复已限频，稍后重试"
            return
        }
        tunnelConnectionMessage = "\(reason) · \(Int(delay)) 秒后恢复"
        NSLog("BinDrive tunnel recovery: %@; delay %.0fs", reason, delay)
        // Close the shared request gate before the listener disappears, so
        // requests landing in the rebuild window fail as a retryable condition
        // rather than as a reset socket in the middle of a transfer.
        NASRequestGate.close(for: delay + NASRequestGate.restartBudget)
        tunnelHelperProcess?.terminate()
        tunnelRestartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, !self.isQuitting else { return }
            self.tunnelRestartTask = nil
            // Never launch a second node while the old process still owns its state.
            guard self.tunnelHelperProcess?.isRunning != true else { return }
            self.startTunnelHelper()
        }
    }

    static func tunnelHelperEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        systemProxySettings: [String: Any] = (CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]) ?? [:]
    ) -> [String: String] {
        var environment = base
        for key in [
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
            "http_proxy", "https_proxy", "all_proxy"
        ] {
            environment.removeValue(forKey: key)
        }
        environment["NO_PROXY"] = "*"
        environment["no_proxy"] = "*"
        // Control and relay must not silently depend on a user's proxy.
        // The helper also binds its network sockets using tsnet netns.
        return environment
    }

    /// 用户在 macOS 中显式开启 HTTP/HTTPS 代理时，解析显式代理地址；
    /// 实际启动时优先尝试直连控制面，仅在直连不可达时再回退到此代理。
    static func tunnelHelperProxyArgument(
        systemProxySettings: [String: Any] = (CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]) ?? [:]
    ) -> String? {
        func proxyURL(enableKey: String, hostKey: String, portKey: String) -> String? {
            guard (systemProxySettings[enableKey] as? NSNumber)?.boolValue == true,
                  let host = systemProxySettings[hostKey] as? String, !host.isEmpty,
                  let port = systemProxySettings[portKey] as? NSNumber, port.intValue > 0
            else { return nil }
            return "http://\(host):\(port.intValue)"
        }
        return proxyURL(enableKey: "HTTPSEnable", hostKey: "HTTPSProxy", portKey: "HTTPSPort")
            ?? proxyURL(enableKey: "HTTPEnable", hostKey: "HTTPProxy", portKey: "HTTPPort")
    }

    /// 直连优先策略：当自建控制面可以直连时，不绑定本机系统代理，
    /// 避免本机代理软件切换节点或重启引发控制面掉线；仅在直连不通时自动回退系统代理。
    static func resolveTunnelHelperProxy(
        systemProxy: String?,
        directControlReachable: Bool
    ) -> String? {
        directControlReachable ? nil : systemProxy
    }

    static func probeDirectTunnelControl(
        controlURL: String = AppModel.activeTunnelControlURL(),
        timeoutSeconds: TimeInterval = 2.0
    ) async -> Bool {
        let base = controlURL.hasSuffix("/") ? String(controlURL.dropLast()) : controlURL
        guard let url = URL(string: "\(base)/key?v=130") else { return false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = timeoutSeconds
        configuration.timeoutIntervalForResource = timeoutSeconds
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0,
            "HTTPSEnable": 0,
            "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0,
            "ProxyAutoDiscoveryEnable": 0
        ]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return (200...499).contains(http.statusCode)
        } catch {
            return false
        }
    }
}
