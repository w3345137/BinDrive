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
    /// 外网访问开关：开 = 启动应用内 Tailscale 节点；关 = 停节点、清授权状态、
    /// 删除 runtime.json（还在用 loopback 代理的服务立刻失效，不等 20 秒自然过期）。
    func setRemoteAccessEnabled(_ enabled: Bool) {
        guard enabled != isRemoteAccessEnabled else { return }
        isRemoteAccessEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.remoteAccessEnabledDefaultsKey)
        if enabled {
            tailscaleConnectionMessage = "正在启动应用内连接"
            startTailscaleHelper()
        } else {
            tailscaleMonitorTask?.cancel()
            tailscaleMonitorTask = nil
            tailscaleRestartTask?.cancel()
            tailscaleRestartTask = nil
            tailscaleHelperProcess?.terminate()
            tailscaleHelperProcess = nil
            tailscaleAuthorizationURL = nil
            tailscaleConnectionMessage = "外网访问已关闭"
            Task.detached {
                try? await Task.sleep(for: .seconds(1))
                if let url = try? BinDrivePaths.tailscaleRuntimeURL() {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    /// 智能体 CLI（--agent-set-feature / --agent-set-remote-access）改写
    /// defaults 后发来通知，这里重读并执行与面板开关一致的启停路径。
    /// 同时回读 tailnet 地址：--agent-set-remote-target 直写 target 文件，
    /// 卡片里的输入框借此保持同步。
    func reloadRemoteAccessFromDefaults() {
        let stored = UserDefaults.standard.object(forKey: Self.remoteAccessEnabledDefaultsKey) as? Bool
        if let stored { setRemoteAccessEnabled(stored) }
        let target = (try? String(contentsOf: BinDrivePaths.tailscaleTargetURL(), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if target != tailscaleTarget { tailscaleTarget = target }
    }

    /// 保存 NAS 的 tailnet 地址。helper 每次连接都重读 target 文件，无需重启。
    @discardableResult
    func saveTailscaleTarget(_ raw: String) -> Bool {
        guard let normalized = Self.normalizedTailscaleTarget(raw) else { return false }
        do {
            try BinDriveTailscaleRuntimeStore.saveTarget(normalized)
            tailscaleTarget = normalized
            return true
        } catch {
            reportTelemetryFailure(error, source: "外网访问")
            return false
        }
    }

    func startTailscaleHelper() {
        guard !isQuitting, tailscaleHelperProcess?.isRunning != true else { return }
        do {
            let helper = Bundle.main.bundleURL
                .appendingPathComponent("Contents/Helpers/bindrive-tsnet")
            guard FileManager.default.isExecutableFile(atPath: helper.path) else {
                tailscaleConnectionMessage = "应用内连接组件尚未安装"
                return
            }
            let process = Process()
            process.executableURL = helper
            process.arguments = [
                "--state-dir", try BinDrivePaths.tailscaleStateDirectoryURL().path,
                "--runtime", try BinDrivePaths.tailscaleRuntimeURL().path,
                "--target-file", try BinDrivePaths.tailscaleTargetURL().path,
                "--listen", Self.helperListenAddress,
                "--smb-port", "445",
                "--smb-listen", Self.helperSMBListenAddress,
                "--ssh-port", "22",
                "--ssh-listen", Self.helperSSHListenAddress,
                "--sync-port", "9443",
                "--sync-listen", Self.helperSyncListenAddress,
                "--parent-pid", String(ProcessInfo.processInfo.processIdentifier)
            ]
            if let proxy = Self.tailscaleHelperProxyArgument() {
                process.arguments! += ["--proxy", proxy]
            }
            process.environment = Self.tailscaleHelperEnvironment()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            tailscaleHelperProcess = process
            tailscaleRecovery.helperStarted()
            monitorTailscaleRuntime()
        } catch {
            tailscaleConnectionMessage = "应用内连接启动失败：\(error.localizedDescription)"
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

    func monitorTailscaleRuntime() {
        tailscaleMonitorTask?.cancel()
        tailscaleMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.isQuitting else { return }
                if self.tailscaleHelperProcess?.isRunning != true {
                    self.scheduleTailscaleRestart()
                } else {
                    let runtime = try? BinDriveTailscaleRuntimeStore.load()
                    if let runtime {
                        self.tailscaleAuthorizationURL = runtime.authURL.flatMap(URL.init(string:))
                        self.tailscaleConnectionMessage = runtime.connectionSummary
                        if runtime.isReadyForTraffic { NASRequestGate.open() }
                    }
                    if let reason = self.tailscaleRecovery.observe(runtime, now: ProcessInfo.processInfo.systemUptime) {
                        self.scheduleTailscaleRestart(reason: reason)
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func scheduleTailscaleRestart(reason: String = "连接组件已退出") {
        guard !isQuitting, tailscaleRestartTask == nil else { return }
        guard let delay = tailscaleRecovery.reserveRestart(now: ProcessInfo.processInfo.systemUptime) else {
            tailscaleConnectionMessage = "NAS 暂不可达 · 自动恢复已限频，稍后重试"
            return
        }
        tailscaleConnectionMessage = "\(reason) · \(Int(delay)) 秒后恢复"
        NSLog("BinDrive Tailscale recovery: %@; delay %.0fs", reason, delay)
        // Close the shared request gate before the listener disappears, so
        // requests landing in the rebuild window fail as a retryable condition
        // rather than as a reset socket in the middle of a transfer.
        NASRequestGate.close(for: delay + NASRequestGate.restartBudget)
        tailscaleHelperProcess?.terminate()
        tailscaleRestartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, !self.isQuitting else { return }
            self.tailscaleRestartTask = nil
            // Never launch a second node while the old process still owns its state.
            guard self.tailscaleHelperProcess?.isRunning != true else { return }
            self.startTailscaleHelper()
        }
    }

    static func tailscaleHelperEnvironment(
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
        // The helper also binds its network sockets using Tailscale netns.
        return environment
    }

    /// 用户在 macOS 中显式开启 HTTP/HTTPS 代理时，把代理作为显式参数传给连接组件；
    /// 控制面与 DERP 中继经代理连通（代理地址是 loopback，不受物理接口绑定影响），
    /// WireGuard 数据面仍绑定物理接口直连。返回 nil 表示直连。
    static func tailscaleHelperProxyArgument(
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

}
