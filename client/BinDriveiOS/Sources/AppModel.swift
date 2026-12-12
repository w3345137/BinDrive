import SwiftUI
import Mobile
import Network

private final class DownloadProgress: NSObject, MobileProgressProtocol {
    let onUpdate: (Int64, Int64) -> Void
    init(_ onUpdate: @escaping (Int64, Int64) -> Void) { self.onUpdate = onUpdate }
    func update(_ completed: Int64, total: Int64) { onUpdate(completed, total) }
}

enum PlaybackConnectionError: LocalizedError, Equatable {
    case httpStatus(Int)
    var errorDescription: String? {
        switch self {
        case .httpStatus(let code): return "NAS 视频流返回 HTTP \(code)"
        }
    }
    var connectionFailure: ConnectionFailure {
        switch self {
        case .httpStatus(401): return .session
        case .httpStatus(408), .httpStatus(429), .httpStatus(500), .httpStatus(502), .httpStatus(503), .httpStatus(504): return .network
        default: return .configuration
        }
    }
}

@MainActor final class AppModel: ObservableObject {
    @Published var settings = NASSettings.load()
    @Published var network = "尚未连接"
    @Published var authURL: URL?
    @Published var connected = false
    @Published var hasConnected = false
    @Published var connectionStatus = "尚未连接"
    @Published var diagnosticsURL: URL?
    @Published var busy = false { didSet { updateRecoverySuspension() } }
    @Published var reconnecting = false
    @Published var error: String?
    @Published var offline: [OfflineFile] = []
    var visibleOffline: [OfflineFile] { offline.filter { DirectoryVisibility.isVisible($0.remotePath) } }
    @Published var downloading: NASFile? { didSet { updateRecoverySuspension() } }
    @Published var completed: Int64 = 0
    @Published var downloadTotal: Int64 = 0
    @Published private(set) var preparingVideo: String?
    @Published var pairingStatus: String?
    @Published var showingPreview = false
    private(set) var managedMode = false
    private var managed: ManagedNAS?
    private var client: MobileClient
    private let queue = DispatchQueue(label: "bindrive.mobile.operations", qos: .userInitiated)
    private var started = false
    private var startupTask: Task<Void, Error>?
    private var activating = false
    private var recovery: ConnectionRecovery!
    private var recoveryError: String?
    private let diagnostics: ConnectionDiagnostics
    private var pairingInProgress = false { didSet { updateRecoverySuspension() } }
    private var tailnetState = ""
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "bindrive.mobile.network-path")
    private var pathMonitoring = false
    private var lastRoute: ConnectionRoute?
    private var needsForegroundRebind = false
    private let storage: URL
    private let statePath: URL
    private var progress: DownloadProgress?

    func logLine(_ message: String) {
        diagnostics.record(message)
        if message.hasPrefix("recovery result=") || message.hasPrefix("manual-login result=") || message.hasPrefix("stream prepared") {
            diagnostics.record("bridge=" + client.diagnostics())
        }
    }

    private func updateRecoverySuspension() {
        recovery?.setSuspended(busy || downloading != nil || pairingInProgress)
    }

    init() {
        showingPreview = ProcessInfo.processInfo.arguments.contains("-BinDriveProductPreview")
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        diagnostics = ConnectionDiagnostics(base: base)
        storage = base.appendingPathComponent("Offline", isDirectory: true)
        statePath = base.appendingPathComponent("Tailscale", isDirectory: true)
        try? FileManager.default.createDirectory(at: statePath, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: statePath.path)
        var excluded = base
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)
        let profile = base.appendingPathComponent("sync-reader.json")
        managedMode = FileManager.default.fileExists(atPath: profile.path)
        if managedMode {
            client = MobileNewManagedClient(statePath.path)!
            do {
                let service = try ManagedNAS(file: profile, client: client)
                managed = service
                settings = NASSettings(peer: service.profile.peer, serverName: service.profile.serverName, root: "/", account: service.profile.client)
            } catch { self.error = "设备配对资料暂不可用，请解锁后重新启动 BinDrive。" }
        } else {
            client = Self.makeClient(statePath: statePath)
        }
        if let data = try? Data(contentsOf: storage.appendingPathComponent("index.json")),
           let files = try? JSONDecoder().decode([OfflineFile].self, from: data) {
            offline = files.filter { FileManager.default.fileExists(atPath: storage.appendingPathComponent($0.localPath).path) }
        }
        recovery = ConnectionRecovery(cancel: { [weak self] in self?.client.cancelRequests() },
            attempt: { [weak self] resetTransport in
                guard let self else { throw CancellationError() }
                try await self.recoveryAttempt(resetTransport: resetTransport)
            })
        recovery.onEvent = { [weak self] in self?.logLine($0) }
        recovery.onChange = { [weak self] in self?.recoveryChanged() }
    }

    /// The review code never imports credentials or creates a NAS session.
    func enterDemo() {
        pairingStatus = nil
        error = nil
        showingPreview = true
    }
    /// 创建 tsnet 客户端；配对时保存的 Tailscale 授权密钥让新节点免浏览器授权入 Tailnet。
    private static func makeClient(statePath: URL) -> MobileClient {
        let c = MobileNewClient(statePath.path)!
        let key = CredentialStore.read("tailscale-auth-key")
        if !key.isEmpty { c.setAuthKey(key) }
        return c
    }
    private func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let result: T = try await withCheckedThrowingContinuation { continuation in
            queue.async { do { continuation.resume(returning: try work()) } catch { continuation.resume(throwing: error) } }
        }
        try Task.checkCancellation()
        return result
    }
    /// gobind 生成的 status/list/streamURL 返回 NSString*，不会桥接成 throws，手动包一层。
    private func call(_ body: (NSErrorPointer) -> String) throws -> String {
        var error: NSError?
        let result = body(&error)
        if let error { throw error }
        return result
    }
    private var hasSavedConnection: Bool {
        if managedMode { return managed != nil }
        return !settings.peer.isEmpty && !settings.serverName.isEmpty && !settings.root.isEmpty
            && !settings.account.isEmpty && !CredentialStore.read(settings.credentialKey).isEmpty
    }
    private func recoveryChanged() {
        connected = recovery.healthy
        reconnecting = recovery.running
        if connected {
            hasConnected = true; connectionStatus = "NAS 已连接"
            if let recoveryError, error == recoveryError { error = nil }
            recoveryError = nil
        }
        else if recovery.running { connectionStatus = "正在恢复 NAS 连接（第 \(max(1, recovery.attemptNumber)) 次）…" }
        else if recovery.pending { connectionStatus = "等待网络或当前操作完成后恢复连接…" }
        else if let failure = recovery.failure { connectionStatus = failure.message }
        else { connectionStatus = "尚未连接 NAS" }
    }
    private func ensureStarted() async throws {
        if started { return }
        if let startupTask { try await startupTask.value; return }
        let c = client
        let task = Task { try await self.run { try c.start() } }
        startupTask = task
        defer { startupTask = nil }
        try await task.value
        started = true
    }
    func start() async {
        recovery.setActive(true)
        guard !activating else { return }
        activating = true
        defer { activating = false }
        startPathMonitoring()
        do { try await ensureStarted() }
        catch { network = "组网启动失败"; self.error = ConnectionFailure.classify(error).message; return }
        guard !pairingInProgress, hasSavedConnection else { await refreshNetwork(); return }
        recovery.setEnabled(true)
        // A foreground transition always checks the actual NAS session, even
        // when the interface category and cached connected flag are unchanged.
        recovery.invalidate(reason: "foreground", resetTransport: false)
        _ = await recovery.recover(reason: "foreground")
    }
    func enteredBackground() {
        needsForegroundRebind = true
        recovery.setActive(false)
        logLine("lifecycle background")
    }
    private func startPathMonitoring() {
        guard !pathMonitoring else { return }
        pathMonitoring = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in self?.networkPathChanged(path) }
        }
        pathMonitor.start(queue: pathQueue)
    }
    private func networkPathChanged(_ path: NWPath) {
        // NWPath equality also changes for metadata that does not change the
        // active route. Cancelling on every callback starves cellular dials.
        let available = path.status == .satisfied
        if available, let active = path.availableInterfaces.first(where: { path.usesInterfaceType($0.type) }) {
            client.setDefaultInterface(active.name)
        }
        let interfaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
            .map { "\($0.type):\($0.name):\($0.index)" }.sorted()
        let route = ConnectionRoute(available: available, interfaces: interfaces)
        let previous = lastRoute
        lastRoute = route
        guard previous != route else { return }
        let category = path.usesInterfaceType(.cellular) ? "cellular" : path.usesInterfaceType(.wifi) ? "wifi" : "other"
        logLine("network available=\(available) interface=\(category)")
        recovery.setAvailable(available)
        // setAvailable already handles loss/restoration, including same-interface
        // restoration. Only a live interface switch needs a second entry point.
        if let previous, previous.available && available && previous != route {
            recovery.invalidate(reason: "route-changed", resetTransport: true)
        }
    }
    /// Concurrent callers join one worker. Busy operations retain a pending
    /// recovery, instead of losing it after a fixed 15-second wait.
    func reconnect() async {
        guard hasSavedConnection else {
            error = "没有可用的已保存连接，请手动连接或扫描配对码。"
            return
        }
        recovery.setEnabled(true)
        _ = await recovery.recover(reason: "manual", explicit: true)
        if let failure = recovery.failure, !recovery.pending {
            recoveryError = failure.message; error = failure.message
        }
    }
    private func recoveryAttempt(resetTransport: Bool) async throws {
        do { try await performRecoveryAttempt(resetTransport: resetTransport) }
        catch {
            if ConnectionFailure.classify(error) == .network {
                try await waitForBackend()
                try Task.checkCancellation()
                let c = client
                let m = managed
                // Includes cold-start login failures as well as session probes.
                try await run {
                    m?.reader.refreshTransport(false)
                    try c.repairNetwork()
                }
            }
            throw error
        }
    }
    private func performRecoveryAttempt(resetTransport: Bool) async throws {
        try Task.checkCancellation()
        try await ensureStarted()
        if managedMode {
            guard let managed else { throw ConnectionFailure.configuration }
            let shouldRebind = resetTransport || needsForegroundRebind
            needsForegroundRebind = false
            if shouldRebind {
                try? await run { managed.reader.refreshTransport(true) }
            }
            if tailnetState != "Running" { try await waitForBackend() }
            guard tailnetState != "NeedsLogin" else { throw ConnectionFailure.authentication }
            try await run { try managed.reader.health() }
            network = "自建组网已连接"
            CredentialStore.delete("managed-headscale-enrollment")
            return
        }
        let c = client, s = settings
        do {
            try await run {
                if resetTransport { c.refreshTransport() }
                try c.checkSession()
            }
            return
        } catch {
            let kind = ConnectionFailure.classify(error)
            guard kind == .session else { throw error }
        }
        try Task.checkCancellation()
        // Refresh live backend state. Running alone is never accepted as NAS
        // health; success requires login AND a real FileStation request.
        try await waitForBackend()
        if tailnetState == "NeedsLogin" && s.lanPeer == nil { throw ConnectionFailure.authentication }
        if tailnetState != "Running" && s.lanPeer == nil { throw ConnectionFailure.network }
        let password = CredentialStore.read(s.credentialKey)
        guard !password.isEmpty else { throw ConnectionFailure.authentication }
        try await run {
            try c.setDirectPeer(s.lanPeer ?? "")
            try c.configure(s.peer, serverName: s.serverName, root: s.root)
            try c.login(s.account, password: password, otp: "")
            try c.checkSession()
        }
    }
    private func waitForBackend() async throws {
        await refreshNetwork()
        for _ in 0..<8 where tailnetState == "NoState" || tailnetState == "Starting" {
            try await Task.sleep(for: .seconds(1))
            await refreshNetwork()
        }
        try Task.checkCancellation()
    }
    func exportDiagnostics() async {
        let version = "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "?"))"
        do { diagnosticsURL = try await diagnostics.export(bridge: client.diagnostics(), version: version) }
        catch { self.error = "无法导出连接诊断，请稍后重试。" }
    }
    func refreshNetwork() async {
        // tsnet 刚启动时 authURL 要等控制面返回才出现，NeedsLogin 且无 URL 时轮询几次。
        for _ in 0..<2 {
            do {
                let c = client
                let json: String = try await run { try self.call({ c.status($0) }) }
                let status = try JSONDecoder().decode(NetworkStatus.self, from: Data(json.utf8))
                tailnetState = status.state
                switch status.state {
                case "Running":
                    network = managedMode ? "自建组网已连接" : "Tailscale 已连接"
                    CredentialStore.delete(managedMode ? "managed-headscale-enrollment" : "tailscale-auth-key")
                case "NeedsLogin": network = managedMode ? "此设备需要在自建组网重新登记" : "需要登录 Tailscale"
                case "NoState", "Starting": network = managedMode ? "正在连接自建组网…" : "正在恢复 Tailscale 连接…"
                default: network = managedMode ? "自建组网：\(status.state)" : "Tailscale：\(status.state)"
                }
                if let url = URL(string: status.authURL), url.scheme == "https", url.host == "login.tailscale.com" { authURL = url }
                else { authURL = nil }
                logLine("tailscale state=\(status.state) authURL=\(authURL != nil)")
                if status.state != "NeedsLogin" || authURL != nil { return }
            } catch {
                logLine("network status failed kind=\(ConnectionFailure.classify(error).rawValue)")
                tailnetState = "Unknown"
                return
            }
            try? await Task.sleep(for: .seconds(1.5))
        }
    }
    func connect(password: String, otp: String) async {
        guard !busy, downloading == nil, !reconnecting else { return }
        recovery.setEnabled(false)
        await recovery.waitForIdle()
        busy = true
        defer { busy = false }
        do {
            try settings.save()
            try await ensureStarted()
            let c = client, s = settings
            logLine("manual-login start otp=\(!otp.isEmpty)")
            try await run {
                try c.setDirectPeer(s.lanPeer ?? "")
                try c.configure(s.peer, serverName: s.serverName, root: s.root)
                try c.login(s.account, password: password, otp: otp)
                try c.checkSession()
            }
            var credentialSaveFailed = false
            do { try CredentialStore.save(password, account: s.credentialKey) }
            catch { credentialSaveFailed = true; logLine("credential-save result=failed") }
            recovery.setEnabled(true)
            recovery.acceptAuthenticated()
            recoveryError = nil
            self.error = credentialSaveFailed ? "NAS 已连接，但密码未能保存；下次连接可能需要重新输入。" : nil
            logLine("manual-login result=ready")
        } catch {
            let kind = ConnectionFailure.classify(error)
            recovery.setEnabled(hasSavedConnection)
            recovery.markFailed(kind)
            logLine("manual-login result=\(kind.rawValue)")
            recoveryError = kind.message
            self.error = kind.message
        }
    }
    /// 扫码配对：导入 Mac 端二维码里的连接设置与密码。
    /// 带 Tailscale 授权密钥时重建节点免授权入 Tailnet；否则未授权时打开授权页引导。
    func applyPairing(_ pairing: MobilePairing) async {
        guard !busy, !reconnecting, downloading == nil else { return }
        recovery.setEnabled(false)
        await recovery.waitForIdle()
        pairingInProgress = true
        pairingStatus = "正在导入 NAS 设置…"
        defer { pairingInProgress = false; pairingStatus = nil }
        logLine("pairing imported authKey=\(pairing.authKey?.isEmpty == false)")
        settings = pairing.settings
        try? settings.save()
        try? CredentialStore.save(pairing.password, account: settings.credentialKey)
        let hasAuthKey = pairing.authKey?.isEmpty == false
        if let key = pairing.authKey, !key.isEmpty {
            pairingStatus = "正在为这台 iPhone 建立独立连接…"
            try? CredentialStore.save(key, account: "tailscale-auth-key")
            let old = client
            await recovery.waitForIdle()
            try? await run { try old.close() }
            client = Self.makeClient(statePath: statePath)
            started = false
            tailnetState = ""
            await start()
            // The auth key is consumed while the phone joins the tailnet.
            // A saved NAS LAN hint may be stale on the current Wi-Fi, so don't
            // attempt a 40-second NAS request before the new node is ready.
            for _ in 0..<8 where tailnetState != "Running" {
                try? await Task.sleep(for: .seconds(1.5))
                await refreshNetwork()
            }
            if tailnetState != "Running" {
                self.error = "手机组网尚未就绪。请保持网络连接，稍后在设置中重试；无需重新扫描二维码。"
                return
            }
        }
        if connected { return }
        if !hasAuthKey { await refreshNetwork() }
        if tailnetState == "Running" || pairing.lanPeer != nil && !hasAuthKey {
            pairingStatus = "正在连接 NAS…"
            await connect(password: pairing.password, otp: "")
            if connected { return }
        }
        if let url = authURL {
            logLine("pairing waiting for tailscale auth")
            await UIApplication.shared.open(url)
            self.error = "设置已导入。已打开 Tailscale 授权页面，完成授权后回到这里点「连接」。"
            return
        }
        pairingStatus = "正在连接 NAS…"
        await connect(password: pairing.password, otp: "")
    }
    /// 断开连接并重建 Tailscale 客户端，用于修改设置后重新配置。
    func disconnect() {
        guard !busy, downloading == nil else { return }
        recovery.setEnabled(false)
        let previousSettings = settings
        settings = NASSettings()
        try? settings.save()
        CredentialStore.delete(previousSettings.credentialKey)
        busy = true
        let old = client
        connected = false
        hasConnected = false
        authURL = nil
        network = "正在断开…"
        started = false
        Task {
            await recovery.waitForIdle()
            try? await run { try old.close() }
            client = Self.makeClient(statePath: statePath)
            started = false
            busy = false
            await start()
        }
    }
    private func requireConnection() async throws {
        if recovery.healthy { return }
        guard hasSavedConnection else { throw ConnectionFailure.configuration }
        recovery.setEnabled(true)
        guard await recovery.recover(reason: "request") else { throw recovery.failure ?? .network }
    }
    func list(_ path: String, from cursor: DirectoryCursor) async throws -> VisibleDirectoryPage {
        guard DirectoryVisibility.isVisible(path) else { return VisibleDirectoryPage(files: [], next: nil) }
        return try await VisibleDirectoryPage.load(from: cursor) { cursor in
            try await self.listRaw(path, cursor: cursor)
        }
    }

    private func listRaw(_ path: String, cursor: DirectoryCursor) async throws -> Listing.Payload {
        try await requireConnection()
        do { return try await listOnce(path, cursor: cursor) }
        catch {
            let kind = ConnectionFailure.classify(error)
            guard kind.retryable || kind == .cancelled && recovery.pending else { throw error }
            if !recovery.pending && !recovery.running {
                recovery.invalidate(reason: "list-\(kind.rawValue)", resetTransport: true)
            }
            guard await recovery.recover(reason: "list") else { throw recovery.failure ?? kind }
            do { return try await listOnce(path, cursor: cursor) }
            catch { recovery.markFailed(ConnectionFailure.classify(error)); throw error }
        }
    }
    private func listOnce(_ path: String, cursor: DirectoryCursor) async throws -> Listing.Payload {
        let offset = cursor.offset
        if let managed {
            let generation = recovery.revision
            let snapshot = cursor.snapshot ?? ""
            guard offset == 0 || !snapshot.isEmpty else { throw ConnectionFailure.configuration }
            let relative = String(path.dropFirst())
            let raw = try await run { try self.call { managed.reader.list(relative, snapshot: snapshot, offset: offset, error: $0) } }
            let page = try JSONDecoder().decode(ReaderDirectory.self, from: Data(raw.utf8))
            guard generation == recovery.revision, offset == 0 || page.snapshot == snapshot else { throw ConnectionFailure.session }
            return Listing.Payload(files: try page.entries.map { try $0.file(in: path) }, total: page.total, snapshot: page.snapshot)
        }
        let c = client, revision = recovery.revision
        let json: String = try await run { try self.call({ c.list(path, offset: offset, error: $0) }) }
        guard revision == recovery.revision else { throw ConnectionFailure.session }
        return try JSONDecoder().decode(Listing.self, from: Data(json.utf8)).data
    }
    /// Verify upstream access before navigation, then recreate the stream URL
    /// after recovery (the bridge may have no valid session before the retry).
    func play(_ file: NASFile) async -> FileRoute? {
        guard preparingVideo == nil else { return nil }
        preparingVideo = file.path
        defer { preparingVideo = nil }
        #if !canImport(MobileVLCKit)
        guard file.nativeStreamable else {
            self.error = "当前版本暂不能在应用内流式播放这种格式。"
            return nil
        }
        #endif
        do {
            try await requireConnection()
            for attempt in 0..<2 {
                do {
                    let c = client
                    let raw: String
                    if let managed {
                        guard let version = file.readerVersion else { throw ConnectionFailure.configuration }
                        let ref = try version.encoded()
                        raw = try await run { try self.call { managed.reader.streamURL(ref, name: file.name, error: $0) } }
                    } else {
                        raw = try await run { try self.call { c.streamURL(file.path, error: $0) } }
                    }
                    guard let url = URL(string: raw) else { throw ConnectionFailure.other }
                    if managed == nil { try await Self.verifyStream(url) }
                    logLine("stream prepared decoder=" + (file.nativeStreamable ? "native" : "vlc"))
                    return .player(PlaybackItem(url: url, title: file.name, useVLC: !file.nativeStreamable))
                } catch {
                    let kind = ConnectionFailure.classify(error)
                    let reason = error.localizedDescription
                    let known = ["文件版本核对失败", "文件分段校验失败", "unexpected EOF", "EOF"]
                    if let index = known.firstIndex(of: reason) {
                        logLine("stream preparation check=" + ["version", "range", "short-read", "empty-read"][index])
                    } else if reason.hasPrefix("同步服务返回 HTTP "), let code = Int(reason.split(separator: " ").last ?? "") {
                        logLine("stream preparation HTTP=" + String(code))
                    } else {
                        let ns = error as NSError
                        logLine("stream preparation kind=" + kind.rawValue + " code=" + String(ns.code))
                    }
                    guard attempt == 0, kind.retryable || kind == .cancelled && recovery.pending else { throw error }
                    if !recovery.pending && !recovery.running {
                        recovery.invalidate(reason: "stream-unavailable", resetTransport: true)
                    }
                    guard await recovery.recover(reason: "stream") else { throw recovery.failure ?? .network }
                }
            }
        } catch {
            let kind = ConnectionFailure.classify(error)
            if kind.retryable { recovery.markFailed(kind) }
            logLine("stream result=\(kind.rawValue)")
            self.error = kind.message
        }
        return nil
    }
    func closePlayback(_ url: URL) {
        managed?.reader.endStream(url.absoluteString)
    }

    static func verifyStream(_ url: URL) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 12
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200 || http.statusCode == 206 else {
            throw PlaybackConnectionError.httpStatus((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }
    private func offlineKey(_ file: NASFile) -> String {
        let identity = file.readerVersion.map { "object:" + $0.object } ?? file.path
        return MobileCacheKey(settings.credentialKey + "|" + identity)
    }

    func cachedFile(_ file: NASFile) -> OfflineFile? {
        let key = offlineKey(file)
        if let current = offline.first(where: { $0.id == key }) { return current }
        // Preserve existing path-keyed offline files across this upgrade.
        let old = MobileCacheKey(settings.credentialKey + "|" + file.path)
        return offline.first { $0.id == old && $0.matches(file) }
    }

    func open(_ file: NASFile) async -> FileRoute? {
        if managedMode && file.readerVersion == nil { error = "该文件尚无可读取的已确认版本，请刷新目录后重试。"; return nil }
        if let cached = cachedFile(file) {
            if FileManager.default.fileExists(atPath: localURL(cached).path) {
                if cached.matches(file) { return openLocal(cached) }
                // Keep the last good offline copy until a replacement succeeds.
            } else {
                offline.removeAll { $0.localPath == cached.localPath }
                try? saveIndex()
            }
        }
        if file.streamable { return await play(file) }
        return await download(file)
    }

    func openLocal(_ file: OfflineFile) -> FileRoute? {
        let url = localURL(file)
        guard FileManager.default.fileExists(atPath: url.path) else {
            offline.removeAll { $0.localPath == file.localPath }
            try? saveIndex()
            error = "本地副本已不存在，请回到 NAS 文件列表重新下载。"
            return nil
        }
        let media = NASFile(name: file.name, path: file.remotePath, isdir: false, additional: nil)
        #if canImport(MobileVLCKit)
        if media.streamable {
            return .player(PlaybackItem(url: url, title: file.name, useVLC: !media.nativeStreamable))
        } else {
            return .preview(PreviewItem(url: url))
        }
        #else
        if media.nativeStreamable {
            return .player(PlaybackItem(url: url, title: file.name, useVLC: false))
        } else {
            return .preview(PreviewItem(url: url))
        }
        #endif
    }
    func download(_ file: NASFile) async -> FileRoute? {
        guard downloading == nil else { return nil }
        let key = offlineKey(file)
        if let cached = cachedFile(file),
           cached.matches(file), FileManager.default.fileExists(atPath: localURL(cached).path) {
            return openLocal(cached)
        }
        do { try await requireConnection() }
        catch { self.error = ConnectionFailure.classify(error).message; return nil }
        guard downloading == nil else { return nil }
        downloading = file; completed = 0; downloadTotal = file.size
        defer { downloading = nil; progress = nil }
        guard key == offlineKey(file), !file.name.isEmpty, ![".", ".."].contains(file.name),
              !file.name.contains("/") else { return nil }
        let relative = "body-" + UUID().uuidString + "/" + file.name
        let destination = storage.appendingPathComponent(relative)
        let handler = DownloadProgress { [weak self] count, total in
            Task { @MainActor in self?.completed = count; self?.downloadTotal = total }
        }
        progress = handler
        do {
            let c = client
            if let managed {
                guard let version = file.readerVersion else { throw ConnectionFailure.configuration }
                let ref = try version.encoded()
                try await run { try managed.reader.download(ref, destination: destination.path, progress: handler) }
                logLine("reader content verified")
            } else {
                try await run { try c.download(file.path, destination: destination.path, expected: file.size, progress: handler) }
            }
            let entry = OfflineFile(id: key, name: file.name, remotePath: file.path, localPath: relative,
                size: file.size, savedAt: Date(), remoteModifiedAt: file.modifiedAt, readerRevision: file.readerVersion?.revision)
            offline = try entry.publish(replacing: offline, storage: storage)
            return openLocal(entry)
        } catch {
            // Only this attempt owns this newly allocated directory.
            try? FileManager.default.removeItem(at: destination.deletingLastPathComponent())
            let kind = ConnectionFailure.classify(error)
            if kind.retryable { recovery.invalidate(reason: "download-failed", resetTransport: true) }
            self.error = kind == .cancelled ? nil : kind.message
            return nil
        }
    }
    func cancelDownload() { client.cancel() }
    func localURL(_ file: OfflineFile) -> URL { storage.appendingPathComponent(file.localPath) }
    func remove(_ file: OfflineFile) {
        do {
            guard offline.contains(where: { $0.localPath == file.localPath }) else { return }
            let retained = offline.filter { $0.localPath != file.localPath }
            try OfflineFile.save(retained, storage: storage)
            offline = retained
            try FileManager.default.removeItem(at: localURL(file))
        } catch { self.error = error.localizedDescription }
    }
    private func saveIndex() throws {
        try OfflineFile.save(offline, storage: storage)
    }
}
