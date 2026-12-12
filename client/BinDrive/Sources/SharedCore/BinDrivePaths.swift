import Foundation

public enum BinDrivePaths {
    public static let productionApplicationGroupIdentifier = "YOUR_TEAM_ID.com.workbuddy.bindrive.shared"
    public static let productionKeychainAccessGroupIdentifier = "YOUR_TEAM_ID.com.workbuddy.bindrive.credentials"
    #if APP_STORE
    public static let applicationGroupIdentifier = "YOUR_TEAM_ID.com.workbuddy.bindrive.store"
    public static let keychainAccessGroupIdentifier = "YOUR_TEAM_ID.com.workbuddy.bindrive.ios"
    public static let nasDomainIdentifier = "bindrive-nas-fileprovider-store"
    #elseif DEBUG
    public static let applicationGroupIdentifier = "YOUR_TEAM_ID.com.workbuddy.bindrive.shared.debug"
    public static let keychainAccessGroupIdentifier = "YOUR_TEAM_ID.com.workbuddy.bindrive.credentials.debug"
    public static let nasDomainIdentifier = "bindrive-nas-fileprovider-debug"
    #else
    public static let applicationGroupIdentifier = productionApplicationGroupIdentifier
    public static let keychainAccessGroupIdentifier = productionKeychainAccessGroupIdentifier
    public static let nasDomainIdentifier = "bindrive-nas-fileprovider"
    #endif
    public static let nasStandaloneBundleIdentifier = "com.workbuddy.bindrive.nasstandalone"

    // containerURL(forSecurityApplicationGroupIdentifier:) crosses into
    // containermanager and emits unified-log activity on every call. Paths are
    // immutable for a running signed process, so resolve the container once.
    private static let applicationGroupContainerURL: URL? = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: applicationGroupIdentifier
    )

    public static var isNASStandalone: Bool {
        Bundle.main.bundleIdentifier == nasStandaloneBundleIdentifier
            || CommandLine.arguments.contains("--nas-standalone")
    }

    /// Quick Actions cannot take the SQLite writer lock while the menu app or
    /// extension is in a long transaction. They drop small intent files here;
    /// the running app imports them into the release queue.
    public static func releaseIntentDirectoryURL(fileManager: FileManager = .default) throws -> URL {
        let directory = try applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("ReleaseIntents", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    public static func metadataDatabaseURL(fileManager: FileManager = .default) throws -> URL {
        try metadataDatabaseURL(
            domainIdentifier: nasDomainIdentifier,
            fileManager: fileManager
        )
    }

    public static func metadataDatabaseURL(
        domainIdentifier: String,
        fileManager: FileManager = .default
    ) throws -> URL {
        let filename = "metadata-nas.sqlite"
        return try applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent(filename)
    }

    public static func downloadDiagnosticURL(fileManager: FileManager = .default) throws -> URL {
        try applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("download-diagnostic.json")
    }

    public static func writeValidationDiagnosticURL(fileManager: FileManager = .default) throws -> URL {
        try applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("write-validation-diagnostic.json")
    }

    public static func localUploadDirectoryURL(fileManager: FileManager = .default) throws -> URL {
        try applicationSupportDirectory(fileManager: fileManager).appendingPathComponent("LocalUploads", isDirectory: true)
    }

    public static func migrationContentCacheURL(scope: String) throws -> URL {
        guard !scope.isEmpty, scope.utf8.count <= 256,
              scope.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return try applicationSupportDirectory(fileManager: .default)
            .appendingPathComponent("MigrationCaches", isDirectory: true)
            .appendingPathComponent(scope, isDirectory: true)
    }

    public static func nasWriteValidationDiagnosticURL(fileManager: FileManager = .default) throws -> URL {
        try applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("nas-write-validation-diagnostic.json")
    }

    public static func recoveryImportDirectoryURL(fileManager: FileManager = .default) throws -> URL {
        let directory = try applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("Recovery Import", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    public static func clipboardHistoryDirectoryURL(fileManager: FileManager = .default) throws -> URL {
        let directory = try applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("Clipboard History", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Preserves the legacy on-disk "Tailscale" folder name so existing
    /// self-hosted tsnet node state and upgrade snapshots stay compatible.
    public static func remoteTunnelDirectoryURL(fileManager: FileManager = .default) throws -> URL {
        let directory = try applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("Tailscale", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    public static func remoteTunnelStateDirectoryURL(fileManager: FileManager = .default) throws -> URL {
        let directory = try remoteTunnelDirectoryURL(fileManager: fileManager)
            .appendingPathComponent("State", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    public static func remoteTunnelRuntimeURL(fileManager: FileManager = .default) throws -> URL {
        try remoteTunnelDirectoryURL(fileManager: fileManager)
            .appendingPathComponent("runtime.json")
    }

    public static func remoteTunnelTargetURL(fileManager: FileManager = .default) throws -> URL {
        try remoteTunnelDirectoryURL(fileManager: fileManager)
            .appendingPathComponent("nas-target.txt")
    }

    public static func remoteTunnelControlURLFile(fileManager: FileManager = .default) throws -> URL {
        try remoteTunnelDirectoryURL(fileManager: fileManager)
            .appendingPathComponent("control-url.txt")
    }

    public static func nasRouteOverrideURL(fileManager: FileManager = .default) throws -> URL {
        try remoteTunnelDirectoryURL(fileManager: fileManager)
            .appendingPathComponent("nas-route-override.json")
    }

    public static func stabilityObservationURL(fileManager: FileManager = .default) throws -> URL {
        try applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("stability-observation.json")
    }

    public static func startupReadinessURL(fileManager: FileManager = .default) throws -> URL {
        try applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("startup-readiness.json")
    }

    public static func diagnosticsDirectoryURL(fileManager: FileManager = .default) throws -> URL {
        try applicationSupportDirectory(fileManager: fileManager)
    }

    public static func nasPublicStabilityObservationURL(
        fileManager: FileManager = .default
    ) throws -> URL {
        guard let base = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw BinDrivePathError.applicationGroupUnavailable
        }
        let directory = base
            .appendingPathComponent("BinDrive", isDirectory: true)
            .appendingPathComponent("NASFileProvider", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("stability-observation.json")
    }

    private static func applicationSupportDirectory(fileManager: FileManager) throws -> URL {
        if isNASStandalone {
            guard let base = fileManager.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first else {
                throw BinDrivePathError.applicationGroupUnavailable
            }
            let directory = base
                .appendingPathComponent("BinDrive", isDirectory: true)
                .appendingPathComponent("NASStandalone", isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }
        guard let container = applicationGroupContainerURL else {
            throw BinDrivePathError.applicationGroupUnavailable
        }
        let directory = container
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("BinDrive", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

public struct BinDriveTunnelRuntime: Codable, Equatable, Sendable {
    public let schema: Int
    public let status: String
    public let listen: String?
    public let target: String
    public let smbListen: String?
    public let smbTarget: String?
    public let sshListen: String?
    public let sshTarget: String?
    public var syncListen: String? = nil
    public var syncTarget: String? = nil
    public var syncStatus: String? = nil
    public let authURL: String?
    public let tunnelIPs: [String]?
    public let backendState: String?
    public let controlStatus: String?
    public let targetPeerOnline: Bool?
    public let dataPath: String?
    public let pathCheckedAt: String?
    public let latencyMS: Double?
    public let relayRegion: String?
    public let error: String?
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case schema, status, listen, target, error
        case authURL = "auth_url"
        case tunnelIPs = "tailscale_ips"
        case backendState = "backend_state"
        case controlStatus = "control_status"
        case targetPeerOnline = "target_peer_online"
        case dataPath = "data_path"
        case pathCheckedAt = "path_checked_at"
        case latencyMS = "latency_ms"
        case relayRegion = "relay_region"
        case smbListen = "smb_listen"
        case smbTarget = "smb_target"
        case sshListen = "ssh_listen"
        case sshTarget = "ssh_target"
        case syncListen = "sync_listen", syncTarget = "sync_target", syncStatus = "sync_status"
        case updatedAt = "updated_at"
    }

    public var isCurrent: Bool {
        // Legacy snapshots are accepted during an in-place helper upgrade.
        guard schema >= 4 else { return true }
        return Self.isRecent(updatedAt, maximumAge: 20)
    }

    /// True once the helper reports a data path that can actually carry NAS
    /// traffic. The request gate stays closed until this becomes true.
    /// Allow headroom beyond the 20s probe cadence plus slow WAN pings so one
    /// delayed tick never causes spurious 12ms transport rejections.
    public var isReadyForTraffic: Bool {
        guard isCurrent, status == "ready" else { return false }
        guard Self.isRecent(pathCheckedAt, maximumAge: 65) else { return false }
        return ["direct_ipv4", "direct_ipv6", "peer_relay", "derp"].contains(dataPath ?? "")
    }

    private static func isRecent(_ value: String?, maximumAge: TimeInterval) -> Bool {
        guard let value else { return false }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
        guard let date else { return false }
        let age = Date().timeIntervalSince(date)
        return age >= -5 && age <= maximumAge
    }

    public var connectionSummary: String {
        guard isCurrent else { return "连接组件无响应 · 等待恢复" }
        if status == "authorization_required" { return "等待设备授权" }
        guard status == "ready" else { return "公网连接未就绪 · 任务等待恢复" }
        let path: String
        if !Self.isRecent(pathCheckedAt, maximumAge: 65) {
            path = "正在验证 NAS 路径"
        } else {
            switch dataPath {
            case "direct_ipv6": path = "IPv6 直连"
            case "direct_ipv4": path = "IPv4 直连"
            case "peer_relay": path = "UDP 中继"
            case "derp": path = "TCP 中继" + (relayRegion.map { " · " + $0 } ?? "")
            case "unreachable": path = targetPeerOnline == false && controlStatus == "connected"
                ? "NAS 组网节点离线 · 文件等待连接" : "NAS 暂不可达 · 任务等待恢复"
            default: path = "正在验证 NAS 路径"
            }
        }
        return path + (controlStatus == "unavailable" ? " · 控制服务暂不可达" : "")
    }

    public var remoteBaseURL: URL? {
        guard status == "ready", isCurrent, let listen, !listen.isEmpty else { return nil }
        return URL(string: "https://\(listen)")
    }

    public var smbProxyAddress: String? {
        guard status == "ready", isCurrent, let smbListen, !smbListen.isEmpty else { return nil }
        return smbListen
    }

    public var sshProxyAddress: String? {
        guard status == "ready", isCurrent, let sshListen, !sshListen.isEmpty else { return nil }
        return sshListen
    }

    /// A byte relay, not proof of authentication. Callers still pin the paired
    /// NAS server certificate/name and verify the remote operation scope.
    public func syncServiceURL(expectedNASHost: String, port: Int = 9443) -> URL? {
        guard isReadyForTraffic else { return nil }
        return validatedSyncServiceRouteURL(expectedNASHost: expectedNASHost, port: port)
    }

    /// Validate the immutable route separately from the time-dependent helper
    /// readiness check, so a timestamp expiring between two checks is not
    /// incorrectly reported as a hostile/misconfigured target.
    public func validatedSyncServiceRouteURL(expectedNASHost: String, port: Int = 9443) -> URL? {
        guard let syncListen, let syncTarget,
              let local = URLComponents(string: "https://" + syncListen),
              let remote = URLComponents(string: "https://" + syncTarget),
              ["127.0.0.1", "[::1]", "::1"].contains(local.host ?? ""),
              local.port.map({ (1...65535).contains($0) }) == true,
              local.path.isEmpty, local.user == nil, local.password == nil, local.query == nil, local.fragment == nil,
              remote.host == expectedNASHost, remote.port == port, remote.path.isEmpty,
              remote.user == nil, remote.password == nil, remote.query == nil, remote.fragment == nil else { return nil }
        return local.url
    }
}

public enum BinDriveTunnelRuntimeStore {
    public static func load(fileManager: FileManager = .default) throws -> BinDriveTunnelRuntime? {
        let url = try BinDrivePaths.remoteTunnelRuntimeURL(fileManager: fileManager)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(BinDriveTunnelRuntime.self, from: Data(contentsOf: url))
    }

    public static func saveTarget(_ target: String, fileManager: FileManager = .default) throws {
        let url = try BinDrivePaths.remoteTunnelTargetURL(fileManager: fileManager)
        try Data(target.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
            .write(to: url, options: .atomic)
    }
}

public struct BinDriveNASRouteOverride: Codable, Equatable, Sendable {
    public let schema: Int
    public let mode: String
    public let expiresAt: Date

    public init(mode: String = "remote_only", expiresAt: Date) {
        self.schema = 1
        self.mode = mode
        self.expiresAt = expiresAt
    }

    public func isRemoteOnlyActive(at date: Date = Date()) -> Bool {
        mode == "remote_only" && expiresAt > date
    }
}

public enum BinDriveNASRouteOverrideStore {
    public static func enableRemoteOnly(
        duration: TimeInterval = 10 * 60,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) throws {
        let override = BinDriveNASRouteOverride(expiresAt: now.addingTimeInterval(duration))
        let data = try JSONEncoder().encode(override)
        try data.write(to: BinDrivePaths.nasRouteOverrideURL(fileManager: fileManager), options: .atomic)
    }

    public static func disable(fileManager: FileManager = .default) throws {
        let url = try BinDrivePaths.nasRouteOverrideURL(fileManager: fileManager)
        guard fileManager.fileExists(atPath: url.path) else { return }
        try fileManager.removeItem(at: url)
    }

    public static func isRemoteOnlyEnabled(
        now: Date = Date(),
        fileManager: FileManager = .default
    ) -> Bool {
        guard let url = try? BinDrivePaths.nasRouteOverrideURL(fileManager: fileManager),
              let data = try? Data(contentsOf: url),
              let override = try? JSONDecoder().decode(BinDriveNASRouteOverride.self, from: data)
        else { return false }
        guard override.isRemoteOnlyActive(at: now) else {
            try? fileManager.removeItem(at: url)
            return false
        }
        return true
    }
}

public enum BinDrivePathError: LocalizedError {
    case applicationGroupUnavailable

    public var errorDescription: String? {
        "无法访问 BinDrive App Group 数据目录"
    }
}
