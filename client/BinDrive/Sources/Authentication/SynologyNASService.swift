import BinDriveCore
import BinDriveSyncKernel
import CryptoKit
import Darwin
import FileProvider
import Foundation
import Security

public enum NASRecoveryControlError: Error {
    case paused
}

public struct SynologyNASConfiguration: Codable, Equatable, Sendable {
    public let localBaseURL: URL
    public let remoteBaseURL: URL?
    public let sharePath: String
    public let account: String
    public let pinnedCertificateSHA256: String
    public let trustedServerName: String?

    /// Routes and certificate renewals do not grant an old payload to a new
    /// account/share. Runtime tunnel overrides must retain this saved scope.
    public var localUploadScopeID: String {
        let identity = [localBaseURL.absoluteString, remoteBaseURL?.absoluteString ?? "", account, sharePath]
        let data = (try? JSONEncoder().encode(identity)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public init(
        localBaseURL: URL,
        remoteBaseURL: URL?,
        sharePath: String,
        account: String,
        pinnedCertificateSHA256: String,
        trustedServerName: String? = nil
    ) {
        self.localBaseURL = localBaseURL
        self.remoteBaseURL = remoteBaseURL
        self.sharePath = sharePath
        self.account = account
        self.pinnedCertificateSHA256 = pinnedCertificateSHA256.lowercased()
        self.trustedServerName = trustedServerName
    }


    public func withRemoteBaseURL(_ url: URL?) -> SynologyNASConfiguration {
        SynologyNASConfiguration(
            localBaseURL: localBaseURL,
            remoteBaseURL: url,
            sharePath: sharePath,
            account: account,
            pinnedCertificateSHA256: pinnedCertificateSHA256,
            trustedServerName: trustedServerName
        )
    }

    /// Older saved configurations predate `trustedServerName`. Migrate the
    /// known NAS identity without weakening validation for arbitrary servers.
    public var effectiveTrustedServerName: String? {
        if let trustedServerName, !trustedServerName.isEmpty { return trustedServerName }
        return nil
    }

    /// Rotation helper: a TOFU re-trust changes only the certificate pin.
    public func withPin(_ pin: String) -> SynologyNASConfiguration {
        SynologyNASConfiguration(
            localBaseURL: localBaseURL,
            remoteBaseURL: remoteBaseURL,
            sharePath: sharePath,
            account: account,
            pinnedCertificateSHA256: pin,
            trustedServerName: trustedServerName
        )
    }

    public func permitsPinRefresh(from newer: SynologyNASConfiguration) -> Bool {
        account == newer.account && sharePath == newer.sharePath
            && localBaseURL == newer.localBaseURL && remoteBaseURL == newer.remoteBaseURL
            && effectiveTrustedServerName == newer.effectiveTrustedServerName
    }
}

/// 手机端扫码配对的二维码内容。字段名与移动端（iOS/Android）解析保持一致。
public struct MobilePairing: Codable, Equatable, Sendable {
    /// 载荷格式版本，当前为 1。
    public var bindrivePair: Int
    public var peer: String
    public var serverName: String
    public var root: String
    public var account: String
    public var password: String
    /// Tailscale 授权密钥（可选）：带它手机端免浏览器授权直接入 Tailnet。
    public var authKey: String?
    /// 局域网地址（可选）：手机与 NAS 同网时直连，完全不需要 Tailscale。
    public var lanPeer: String?
    public init(bindrivePair: Int, peer: String, serverName: String, root: String, account: String, password: String, authKey: String? = nil, lanPeer: String? = nil) {
        self.bindrivePair = bindrivePair
        self.peer = peer
        self.serverName = serverName
        self.root = root
        self.account = account
        self.password = password
        self.authKey = authKey
        self.lanPeer = lanPeer
    }
}

public enum SharedNASConfigurationStore {
    private static let defaultsKey = "synology-nas-configuration-v1"
    private static let accessGroup = BinDrivePaths.keychainAccessGroupIdentifier
    private static let credentialService = "com.workbuddy.bindrive.synology-credential"
    // Constructing a suite-scoped UserDefaults repeatedly crosses the app-group
    // container boundary and creates two unified-log events per archived file.
    // The suite location is immutable for the lifetime of a signed process.
    // UserDefaults is documented for concurrent reads/writes; Swift 6 does
    // not yet declare it Sendable, so isolate this immutable shared handle.
    private nonisolated(unsafe) static let sharedDefaults = UserDefaults(
        suiteName: BinDrivePaths.applicationGroupIdentifier
    )

    public static func saveConfiguration(_ configuration: SynologyNASConfiguration) throws {
        guard let defaults = sharedDefaults else {
            throw SynologyNASError.configurationUnavailable
        }
        defaults.set(try JSONEncoder().encode(configuration), forKey: defaultsKey)
    }

    /// One-use local pairing server calls this only after validating its ticket;
    /// the QR itself never contains the password or auth key.
    public static func mobilePairingPayload(authKey: String = "") -> Data? {
        guard let configuration = try? loadConfiguration(),
              let password = try? loadPassword(account: configuration.account) else { return nil }
        let target = (try? String(contentsOf: BinDrivePaths.tailscaleTargetURL(), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let peer: String
        if !target.isEmpty {
            peer = target
        } else if let host = configuration.localBaseURL.host,
                  let port = configuration.localBaseURL.port {
            peer = "\(host):\(port)"
        } else {
            peer = ""
        }
        let lanPeer: String?
        if let host = configuration.localBaseURL.host, let port = configuration.localBaseURL.port {
            lanPeer = "\(host):\(port)"
        } else {
            lanPeer = nil
        }
        let payload = MobilePairing(
            bindrivePair: 1,
            peer: peer,
            serverName: configuration.effectiveTrustedServerName ?? "",
            root: configuration.sharePath,
            account: configuration.account,
            password: password,
            authKey: authKey.isEmpty ? nil : authKey,
            lanPeer: lanPeer
        )
        return try? JSONEncoder().encode(payload)
    }

    public static func loadConfiguration() throws -> SynologyNASConfiguration? {
        guard let defaults = sharedDefaults else {
            throw SynologyNASError.configurationUnavailable
        }
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        // The saved pin is authoritative. When the server certificate rotates
        // the app detects the mismatch and asks the user to re-trust (TOFU)
        // instead of silently overriding the pin with a bundled constant.
        return try JSONDecoder().decode(SynologyNASConfiguration.self, from: data)
    }

    public static func savePassword(_ password: String, account: String) throws {
        guard !password.isEmpty else { throw SynologyNASError.missingCredential }
        let query = credentialQuery(account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw SynologyNASError.keychain(updateStatus)
        }
        var insertion = query
        attributes.forEach { insertion[$0.key] = $0.value }
        let status = SecItemAdd(insertion as CFDictionary, nil)
        guard status == errSecSuccess else { throw SynologyNASError.keychain(status) }
    }

    public static func loadPassword(account: String) throws -> String? {
        var query = credentialQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let data = result as? Data,
              let password = String(data: data, encoding: .utf8),
              !password.isEmpty else {
            throw SynologyNASError.keychain(status)
        }
        return password
    }

    /// DSM trusted-device authorization is secret and scoped to NAS identity + account.
    public static func deviceAuthorizationKey(for configuration: SynologyNASConfiguration) -> String {
        let identity = configuration.pinnedCertificateSHA256 + "|" + configuration.account
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func deviceAuthorizationQuery(_ configuration: SynologyNASConfiguration) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.workbuddy.bindrive.synology-device-authorization",
         kSecAttrAccount as String: deviceAuthorizationKey(for: configuration),
         kSecAttrAccessGroup as String: accessGroup]
    }

    public static func loadDeviceAuthorization(for configuration: SynologyNASConfiguration) throws -> String? {
        var query = deviceAuthorizationQuery(configuration)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8), !token.isEmpty else {
            throw SynologyNASError.keychain(status)
        }
        return token
    }

    public static func saveDeviceAuthorization(_ token: String, for configuration: SynologyNASConfiguration) throws {
        guard !token.isEmpty else { return }
        let query = deviceAuthorizationQuery(configuration)
        let attributes: [String: Any] = [kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw SynologyNASError.keychain(status) }
        var insertion = query
        attributes.forEach { insertion[$0.key] = $0.value }
        let added = SecItemAdd(insertion as CFDictionary, nil)
        guard added == errSecSuccess else { throw SynologyNASError.keychain(added) }
    }

    private static func credentialQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: credentialService,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup
        ]
    }

    /// Tailscale OAuth 客户端凭据（用于自动铸授权密钥），JSON 存共享钥匙串。
    private static let oauthService = "com.workbuddy.bindrive.tailscale-oauth"

    public static func saveTailscaleOAuth(clientID: String, clientSecret: String,
                                          tag: String = "tag:bindrive-mobile") throws {
        let data = try JSONEncoder().encode(["clientID": clientID, "clientSecret": clientSecret, "tag": tag])
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: oauthService,
            kSecAttrAccount as String: "default",
            kSecAttrAccessGroup as String: accessGroup
        ]
        let attributes = [kSecValueData as String: data,
                          kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock] as [String: Any]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw SynologyNASError.keychain(updateStatus) }
        var insertion = query
        attributes.forEach { insertion[$0.key] = $0.value }
        let status = SecItemAdd(insertion as CFDictionary, nil)
        guard status == errSecSuccess else { throw SynologyNASError.keychain(status) }
    }

    public static func loadTailscaleOAuth() -> (clientID: String, clientSecret: String, tag: String)? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: oauthService,
            kSecAttrAccount as String: "default",
            kSecAttrAccessGroup as String: accessGroup
        ]
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let decoded = try? JSONDecoder().decode([String: String].self, from: data),
              let id = decoded["clientID"], !id.isEmpty,
              let secret = decoded["clientSecret"], !secret.isEmpty else { return nil }
        return (id, secret, decoded["tag"] ?? "tag:bindrive-mobile")
    }
}

public actor SynologyNASService {
    public static let rootID = "nas-root"

    private let configuration: SynologyNASConfiguration
    public nonisolated let newFileScopeID: String
    private let remoteEndpointProvider: (@Sendable () -> URL?)?
    private let password: String
    private var oneTimeCode: String?
    private var deviceAuthorization: String?
    private let rememberDevice: Bool
    private let forceRemoteOnly: Bool
    private let localEligibilityOverride: Bool?
    private let writerFence: SyncWriterFence?
    private let requestGateClosed: @Sendable () -> Bool
    private let certificatePinProvider: (@Sendable () -> String?)?
    private let trustDelegate: SynologyPinnedTrustDelegate
    private let transportConfiguration: URLSessionConfiguration?
    private let session: URLSession
    /// Uploads share one session so macOS can keep the TCP/TLS connection to
    /// the NAS helper alive across files. A fresh per-upload session forced a
    /// new handshake for every file, which dominated small-file latency.
    private let uploadSession: URLSession
    private var activeBaseURL: URL?
    private var sid: String?
    private var authenticationTask: Task<(sid: String, endpoint: URL), Error>?

    public init(
        configuration: SynologyNASConfiguration,
        password: String,
        oneTimeCode: String? = nil,
        deviceAuthorization: String? = nil,
        rememberDevice: Bool = false,
        forceRemoteOnly: Bool = false,
        transportConfiguration: URLSessionConfiguration? = nil,
        localEligibilityOverride: Bool? = nil,
        writerFence: SyncWriterFence? = nil,
        remoteEndpointProvider: (@Sendable () -> URL?)? = nil,
        requestGateClosed: @escaping @Sendable () -> Bool = { NASRequestGate.isClosed() },
        certificatePinProvider: (@Sendable () -> String?)? = nil,
        localUploadScopeID: String? = nil
    ) {
        self.configuration = configuration
        self.newFileScopeID = localUploadScopeID ?? configuration.localUploadScopeID
        self.remoteEndpointProvider = remoteEndpointProvider
        self.password = password
        self.requestGateClosed = requestGateClosed
        self.certificatePinProvider = certificatePinProvider
        self.oneTimeCode = oneTimeCode
        self.deviceAuthorization = deviceAuthorization
        self.rememberDevice = rememberDevice
        self.forceRemoteOnly = forceRemoteOnly
        self.localEligibilityOverride = localEligibilityOverride
        self.writerFence = writerFence
        self.transportConfiguration = transportConfiguration
        let trustDelegate = SynologyPinnedTrustDelegate(
            pinnedSHA256: configuration.pinnedCertificateSHA256,
            trustedServerName: configuration.effectiveTrustedServerName,
            pinProvider: certificatePinProvider
        )
        self.trustDelegate = trustDelegate
        let sessionConfiguration = transportConfiguration?.copy() as? URLSessionConfiguration ?? .ephemeral
        sessionConfiguration.timeoutIntervalForRequest = 60
        sessionConfiguration.timeoutIntervalForResource = 60 * 60
        sessionConfiguration.waitsForConnectivity = false
        sessionConfiguration.httpMaximumConnectionsPerHost = 24
        session = URLSession(
            configuration: sessionConfiguration,
            delegate: trustDelegate,
            delegateQueue: nil
        )
        let uploadConfiguration = transportConfiguration?.copy() as? URLSessionConfiguration ?? .ephemeral
        uploadConfiguration.timeoutIntervalForRequest = 60 * 60
        uploadConfiguration.timeoutIntervalForResource = 24 * 60 * 60
        uploadConfiguration.waitsForConnectivity = false
        uploadConfiguration.httpMaximumConnectionsPerHost = UploadAdmissionController.maximumConcurrentUploads
        uploadConfiguration.httpShouldUsePipelining = false
        uploadSession = URLSession(
            configuration: uploadConfiguration,
            delegate: trustDelegate,
            delegateQueue: nil
        )
    }

    deinit {
        session.invalidateAndCancel()
        uploadSession.invalidateAndCancel()
    }

    private func makeTransportConfiguration() -> URLSessionConfiguration {
        transportConfiguration?.copy() as? URLSessionConfiguration ?? .ephemeral
    }

    public nonisolated static func makeConfigured() throws -> SynologyNASService {
        guard var configuration = try SharedNASConfigurationStore.loadConfiguration(),
              let password = try SharedNASConfigurationStore.loadPassword(
                account: configuration.account
              ) else {
            throw SynologyNASError.missingCredential
        }
        let savedIdentity = configuration
        if let runtime = try? BinDriveTailscaleRuntimeStore.load(),
           let remoteBaseURL = runtime.remoteBaseURL {
            configuration = configuration.withRemoteBaseURL(remoteBaseURL)
        }
        return SynologyNASService(
            configuration: configuration,
            password: password,
            deviceAuthorization: try SharedNASConfigurationStore.loadDeviceAuthorization(for: configuration),
            forceRemoteOnly: BinDriveNASRouteOverrideStore.isRemoteOnlyEnabled(),
            remoteEndpointProvider: {
                (try? BinDriveTailscaleRuntimeStore.load())?.remoteBaseURL
            },
            certificatePinProvider: {
                // Only a pin explicitly saved for this same configured server
                // may refresh a long-lived extension's TLS delegate. Observing
                // a different network certificate never grants trust.
                guard let latest = try? SharedNASConfigurationStore.loadConfiguration(),
                      savedIdentity.permitsPinRefresh(from: latest) else { return nil }
                return latest.pinnedCertificateSHA256
            },
            localUploadScopeID: Self.kernelScopeIdentifier() ?? savedIdentity.localUploadScopeID
        )
    }

    /// The kernel ledger and its NAS pairing use the scope frozen at rebuild
    /// time. The FileStation configuration hash changes when its LAN URL
    /// changes and must not be used to open an existing kernel.
    public static func kernelScopeIdentifier() -> String? {
        struct Source: Decodable { let scope: String }
        guard let kernel = try? BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel", isDirectory: true),
              let data = try? Data(contentsOf: kernel.appendingPathComponent("rebuild-source.json")),
              let source = try? JSONDecoder().decode(Source.self, from: data), !source.scope.isEmpty else { return nil }
        return source.scope
    }

    public func verifyConnection() async throws -> URL {
        _ = try await authenticatedSID(force: true)
        guard let activeBaseURL else { throw SynologyNASError.noReachableEndpoint }
        return activeBaseURL
    }

    public var trustedDeviceAuthorization: String? { deviceAuthorization }

    public var configuredSharePath: String { configuration.sharePath }
    public var configuredLocalBaseURL: URL { configuration.localBaseURL }
    public var connectedEndpoint: URL? { activeBaseURL }

    /// Shared folders visible to the configured account. Used by first-run
    /// onboarding so the user can pick which share BinDrive manages.
    public func listShares() async throws -> [String] {
        let response = try await jsonRequest(
            api: "SYNO.FileStation.List",
            version: "2",
            method: "list_share",
            parameters: ["offset": "0", "limit": "1000"]
        )
        guard let shares = response.data?.shares else {
            throw SynologyNASError.invalidResponse
        }
        return shares.map(\.name).sorted()
    }

    /// Volume capacity for the configured Synology share, queried via standard
    /// FileStation `list_share` with `additional=["volume_status"]`.
    public func fetchConfiguredShareVolumeSpace() async throws -> SynologyVolumeSpace? {
        let shareName = configuration.sharePath
            .split(separator: "/")
            .first
            .map(String.init) ?? ""
        guard !shareName.isEmpty else { return nil }
        let response = try await jsonRequest(
            api: "SYNO.FileStation.List",
            version: "2",
            method: "list_share",
            parameters: [
                "offset": "0",
                "limit": "1000",
                "additional": "[\"volume_status\"]"
            ]
        )
        guard let shares = response.data?.shares else {
            throw SynologyNASError.invalidResponse
        }
        guard let matched = shares.first(where: { $0.name == shareName })
            ?? shares.first(where: { $0.name.caseInsensitiveCompare(shareName) == .orderedSame }),
            let status = matched.additional?.volume_status,
            let total = status.totalspace, total > 0,
            let free = status.freespace, free >= 0
        else { return nil }
        return SynologyVolumeSpace(shareName: matched.name, totalBytes: total, freeBytes: min(free, total))
    }

    /// Top-level folders inside a share, for the onboarding sync-scope picker.
    /// System directories are excluded; returns folder names only.
    public func listFolders(inShare share: String) async throws -> [String] {
        var offset = 0
        var names: [String] = []
        while true {
            let response = try await jsonRequest(
                api: "SYNO.FileStation.List",
                version: "2",
                method: "list",
                parameters: [
                    "folder_path": "/" + share,
                    "offset": String(offset),
                    "limit": "1000",
                    "additional": "[\"type\"]"
                ]
            )
            guard let data = response.data,
                  let files = data.files else {
                throw SynologyNASError.invalidResponse
            }
            names += files.filter(\.isdir).map(\.name).filter {
                !["#recycle", ".bindrive-system", ".bindrive-backup", "@eaDir"].contains($0)
            }
            offset += files.count
            if files.isEmpty || offset >= (data.total ?? offset) { break }
        }
        return names.sorted()
    }

    public func bootstrapItems() async throws -> [RemoteDriveItem] {
        [rootItem()] + (try await listDirectory(remotePath: configuration.sharePath))
    }

    public func childNames(in parent: RemoteDriveItem) async throws -> Set<String> {
        Set(try await listChildren(of: parent).map(\.name))
    }

    public func listChildren(of item: RemoteDriveItem?) async throws -> [RemoteDriveItem] {
        let path: String
        if let item {
            guard item.isFolder else { throw SynologyNASError.invalidPath(item.relativePath) }
            path = remotePath(relativePath: item.relativePath)
        } else {
            path = configuration.sharePath
        }
        return try await listDirectory(remotePath: path)
    }

    public func download(
        item: RemoteDriveItem, to destination: URL,
        progressHandler: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        for attempt in 0...1 {
            do {
                try Task.checkCancellation()
                try await downloadOnce(item: item, to: destination, progressHandler: progressHandler)
                try Task.checkCancellation()
                return
            } catch {
                let recoverable = Self.isSessionFailure(error)
                if recoverable { invalidateSession() }
                guard attempt == 0, recoverable, !Task.isCancelled else { throw error }
            }
        }
    }

    private func downloadOnce(
        item: RemoteDriveItem,
        to destination: URL,
        progressHandler: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        guard !item.isFolder else { throw SynologyNASError.invalidPath(item.relativePath) }
        if requestGateClosed() { throw SynologyNASError.tunnelRestarting }
        let sid = try await authenticatedSID()
        let baseURL = try activeEndpoint()
        var request = URLRequest(url: baseURL.appendingPathComponent("webapi/entry.cgi"))
        request.httpMethod = "POST"
        request.timeoutInterval = 60 * 60
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formBody([
            "api": "SYNO.FileStation.Download",
            "version": "2",
            "method": "download",
            "path": remotePath(relativePath: item.relativePath),
            "mode": "download",
            "_sid": sid
        ])
        let downloadDelegate = SynologyDownloadDelegate(
            pinnedSHA256: configuration.pinnedCertificateSHA256,
            trustedServerName: configuration.effectiveTrustedServerName,
            destination: destination,
            expectedBytes: item.size,
            progressHandler: progressHandler
        )
        // Share the authenticated transport pool. Each download still owns its
        // destination, continuation and progress; cancellation affects one task.
        let task = session.downloadTask(with: request)
        trustDelegate.register(task: task, download: downloadDelegate)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                downloadDelegate.start(continuation)
                task.resume()
            }
            try Task.checkCancellation()
        } onCancel: { task.cancel() }
        let size = Int64(
            (try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        )
        progressHandler?(size, item.size)
    }

    /// Bounded comparison for stale File Provider versions. The caller still
    /// performs the normal optimistic-concurrency check before any write.
    public func canRebaseStaleContents(of item: RemoteDriveItem, with contents: URL) async throws -> Bool {
        let limit = 16 * 1024 * 1024
        let size = try contents.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? limit + 1
        guard size <= limit, item.size <= Int64(limit) else { return false }
        try await ensureRemoteVersionMatches(item)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await download(item: item, to: temporary)
        let remote = try Data(contentsOf: temporary)
        guard remote.count == Int(item.size), remote.count <= limit else { return false }
        // Check again after fetching; replaceContents repeats this before commit.
        try await ensureRemoteVersionMatches(item)
        return NASContentCompatibility.canRebase(local: try Data(contentsOf: contents), remote: remote, filename: item.name)
    }

    public func downloadExactFile(relativePath: String, to destination: URL) async throws -> RemoteDriveItem {
        guard let item = try await itemAtExactPath(relativePath: relativePath),
              !item.isFolder else {
            throw SynologyNASError.remoteItemMissing
        }
        try await download(item: item, to: destination)
        return item
    }

    /// Ensures every directory on the way to `relativePath` exists on the NAS.
    /// A single `CreateFolder` with `force_parent` covers the whole chain, so a
    /// deep path costs one create plus one confirm instead of one round trip
    /// per level. Existing directories are never overwritten or merged.
    public func ensureDirectoryPath(relativePath: String) async throws -> RemoteDriveItem {
        let writerPermit = try (writerFence ?? SyncWriterFence.production()).acquire(.legacy)
        defer { withExtendedLifetime(writerPermit) {} }
        guard !relativePath.isEmpty else {
            throw SynologyNASError.invalidPath(relativePath)
        }
        if let existing = try await itemAtExactPath(relativePath: relativePath), existing.isFolder {
            return existing
        }
        let shareRoot = remotePath(relativePath: "")
        _ = try await jsonRequest(
            api: "SYNO.FileStation.CreateFolder",
            version: "2",
            method: "create",
            parameters: [
                "folder_path": jsonArray([shareRoot]),
                "name": jsonArray([relativePath]),
                "force_parent": "true",
                "additional": jsonArray(["size", "time", "perm", "type"])
            ]
        )
        guard let created = try await itemAtExactPath(relativePath: relativePath), created.isFolder else {
            throw SynologyNASError.invalidResponse
        }
        return created
    }

    public func createFolder(
        in parent: RemoteDriveItem?,
        name: String
    ) async throws -> RemoteDriveItem {
        let writerPermit = try (writerFence ?? SyncWriterFence.production()).acquire(.legacy)
        defer { withExtendedLifetime(writerPermit) {} }
        let resolvedName = Self.fileStationSafeName(name)
        let parentPath = remotePath(relativePath: parent?.relativePath ?? "")
        let response: SynologyAPIResponse
        do {
            response = try await jsonRequest(
                api: "SYNO.FileStation.CreateFolder",
                version: "2",
                method: "create",
                parameters: [
                    "folder_path": jsonArray([parentPath]),
                    "name": jsonArray([resolvedName]),
                    "force_parent": "false",
                    "additional": jsonArray(["size", "time", "perm", "type"])
                ]
            )
        } catch {
            // DSM's 1100 means "create folder failed", not "item missing".
            // A stale local index can miss an existing sibling, so confirm
            // the exact path before reporting a filename collision.
            let parentRelativePath = parent?.relativePath ?? ""
            let relativePath = parentRelativePath.isEmpty
                ? resolvedName : parentRelativePath + "/" + resolvedName
            if (try? await itemAtExactPath(relativePath: relativePath)) != nil {
                throw SynologyNASError.api(414)
            }
            throw error
        }
        guard let file = response.data?.folders?.first else {
            throw SynologyNASError.invalidResponse
        }
        return remoteItem(from: file)
    }

    public func upload(
        in parent: RemoteDriveItem?,
        name: String,
        contents: URL,
        overwrite: Bool,
        progressHandler: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> RemoteDriveItem {
        let writerPermit = try (writerFence ?? SyncWriterFence.production()).acquire(.legacy)
        defer { withExtendedLifetime(writerPermit) {} }
        try await UploadAdmissionController.shared.acquire()
        do {
            try Task.checkCancellation()
            let item = try await uploadFromTemporaryBody(in: parent, name: name, contents: contents,
                overwrite: overwrite, progressHandler: progressHandler)
            await UploadAdmissionController.shared.finish(error: nil)
            return item
        } catch {
            await UploadAdmissionController.shared.finish(error: error)
            throw error
        }
    }

    private func uploadFromTemporaryBody(
        in parent: RemoteDriveItem?, name: String, contents: URL, overwrite: Bool,
        progressHandler: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> RemoteDriveItem {
        let resolvedName = overwrite ? name : Self.fileStationSafeName(name)
        let sid = try await authenticatedSID()
        let baseURL = try activeEndpoint()
        let parentPath = remotePath(relativePath: parent?.relativePath ?? "")
        let contentSize = Int64(
            try contents.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        )
        let boundary = "BinDrive-\(UUID().uuidString)"
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("bindrive-nas-upload-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }

        let prefix = multipartPrefix(
            boundary: boundary,
            fields: [
                ("api", "SYNO.FileStation.Upload"),
                ("version", "2"),
                ("method", "upload"),
                ("path", parentPath),
                ("create_parents", "false"),
                ("overwrite", overwrite ? "true" : "false"),
                ("_sid", sid)
            ],
            filename: resolvedName
        )
        let suffix = Data("\r\n--\(boundary)--\r\n".utf8)
        try writeMultipartFile(
            to: temporary,
            prefix: prefix,
            contents: contents,
            suffix: suffix
        )

        var uploadComponents = URLComponents(
            url: baseURL.appendingPathComponent("webapi/entry.cgi"),
            resolvingAgainstBaseURL: false
        )
        uploadComponents?.queryItems = [URLQueryItem(name: "_sid", value: sid)]
        guard let uploadURL = uploadComponents?.url else {
            throw SynologyNASError.invalidResponse
        }
        var request = URLRequest(url: uploadURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 60 * 60
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("id=\(sid)", forHTTPHeaderField: "Cookie")
        let uploadDelegate = SynologyUploadDelegate(
            pinnedSHA256: certificatePinProvider?() ?? configuration.pinnedCertificateSHA256,
            trustedServerName: configuration.effectiveTrustedServerName,
            prefixBytes: Int64(prefix.count),
            contentBytes: contentSize,
            progressHandler: progressHandler
        )
        progressHandler?(0, contentSize)
        let (data, response) = try await uploadSession.upload(
            for: request, fromFile: temporary, delegate: uploadDelegate
        )
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw SynologyNASError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let payload = try JSONDecoder().decode(SynologyAPIResponse.self, from: data)
        guard payload.success else {
            NSLog("BinDrive NAS API failure api=SYNO.FileStation.Upload method=upload code=%ld", payload.error?.code ?? -1)
            throw SynologyNASError.api(payload.error?.code ?? -1)
        }
        progressHandler?(contentSize, contentSize)
        let uploadedPath = [parent?.relativePath ?? "", resolvedName].filter { !$0.isEmpty }.joined(separator: "/")
        guard let uploaded = try await itemAtExactPath(relativePath: uploadedPath) else {
            throw SynologyNASError.invalidResponse
        }
        return uploaded
    }

    /// Uploads a local file without first constructing a second, full-sized
    /// multipart body on the Mac. File Provider uses this path for creates,
    /// replacements and conflict copies.
    public func uploadStreaming(
        in parent: RemoteDriveItem?, name: String, contents: URL, overwrite: Bool,
        allowReconciledReadback: Bool = true,
        progressHandler: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> RemoteDriveItem {
        let writerPermit = try (writerFence ?? SyncWriterFence.production()).acquire(.legacy)
        defer { withExtendedLifetime(writerPermit) {} }
        try await UploadAdmissionController.shared.acquire()
        do {
            try Task.checkCancellation()
            let item = try await uploadStreamingWithRecovery(in: parent, name: name, contents: contents,
                overwrite: overwrite, allowReconciledReadback: allowReconciledReadback, progressHandler: progressHandler)
            await UploadAdmissionController.shared.finish(error: nil)
            return item
        } catch {
            await UploadAdmissionController.shared.finish(error: error)
            throw error
        }
    }

    private func uploadStreamingWithRecovery(
        in parent: RemoteDriveItem?, name: String, contents: URL, overwrite: Bool,
        allowReconciledReadback: Bool,
        progressHandler: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> RemoteDriveItem {
        for attempt in 0...1 {
            do {
                try Task.checkCancellation()
                return try await uploadStreamingOnce(in: parent, name: name, contents: contents,
                    overwrite: overwrite, requireCollisionError: !allowReconciledReadback, progressHandler: progressHandler)
            } catch {
                guard Self.isSessionFailure(error), !Task.isCancelled else { throw error }
                invalidateSession()
                if attempt == 0, Self.isAuthenticationFailure(error) { continue }
                // A transport failure may follow a successful server commit. Reconcile
                // the exact destination before returning; never blindly repeat a write.
                let safeName = overwrite ? name : Self.fileStationSafeName(name)
                let path = [parent?.relativePath ?? "", safeName].filter { !$0.isEmpty }.joined(separator: "/")
                var confirmedAbsent = false
                do {
                    if let committed = try await itemAtExactPath(relativePath: path) {
                        if allowReconciledReadback, let remoteHash = try? await serverMD5(item: committed),
                           let localHash = try? Self.fileMD5(contents), remoteHash == localHash {
                            return committed
                        }
                    } else { confirmedAbsent = true }
                } catch {
                    // An unavailable existence read is UNKNOWN, never absence.
                }
                if attempt == 0, !overwrite, confirmedAbsent, allowReconciledReadback {
                    // One fresh-session retry, still overwrite=false. A writer
                    // racing this successful absence check gets a collision,
                    // never replacement. Occupied/unknown targets stay held.
                    try await Task.sleep(for: .milliseconds(500))
                    continue
                }
                throw error
            }
        }
        throw SynologyNASError.invalidResponse
    }

    private func uploadStreamingOnce(
        in parent: RemoteDriveItem?,
        name: String,
        contents: URL,
        overwrite: Bool,
        requireCollisionError: Bool,
        progressHandler: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> RemoteDriveItem {
        let resolvedName = overwrite ? name : Self.fileStationSafeName(name)
        let sid = try await authenticatedSID()
        let baseURL = try activeEndpoint()
        let parentPath = remotePath(relativePath: parent?.relativePath ?? "")
        let contentSize = Int64(
            try contents.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        )
        let boundary = "BinDrive-\(UUID().uuidString)"
        let prefix = multipartPrefix(
            boundary: boundary,
            fields: Self.streamingUploadFields(parentPath: parentPath, sid: sid,
                overwrite: overwrite, requireCollisionError: requireCollisionError),
            filename: resolvedName
        )
        let suffix = Data("\r\n--\(boundary)--\r\n".utf8)
        var components = URLComponents(
            url: baseURL.appendingPathComponent("webapi/entry.cgi"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [URLQueryItem(name: "_sid", value: sid)]
        guard let uploadURL = components?.url else { throw SynologyNASError.invalidResponse }

        let delegate = SynologyStreamingUploadDelegate(
            pinnedSHA256: certificatePinProvider?() ?? configuration.pinnedCertificateSHA256,
            trustedServerName: configuration.effectiveTrustedServerName,
            prefix: prefix,
            contents: contents,
            suffix: suffix,
            contentBytes: contentSize,
            progressHandler: progressHandler
        )
        var request = URLRequest(url: uploadURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(String(prefix.count + Int(contentSize) + suffix.count), forHTTPHeaderField: "Content-Length")
        request.setValue("id=\(sid)", forHTTPHeaderField: "Cookie")
        request.httpBodyStream = delegate.makeBodyStream()
        progressHandler?(0, contentSize)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await uploadSession.data(for: request, delegate: delegate)
        } catch {
            delegate.cancelBodyStreams()
            throw error
        }
        delegate.cancelBodyStreams()
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw SynologyNASError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let payload = try JSONDecoder().decode(SynologyAPIResponse.self, from: data)
        guard payload.success else {
            NSLog("BinDrive NAS API failure api=SYNO.FileStation.Upload method=upload code=%ld", payload.error?.code ?? -1)
            throw SynologyNASError.api(payload.error?.code ?? -1)
        }
        progressHandler?(contentSize, contentSize)
        let uploadedPath = [parent?.relativePath ?? "", resolvedName].filter { !$0.isEmpty }.joined(separator: "/")
        guard let uploaded = try await itemAtExactPath(relativePath: uploadedPath) else {
            throw SynologyNASError.invalidResponse
        }
        return uploaded
    }

    static func streamingUploadFields(parentPath: String, sid: String, overwrite: Bool,
                                      requireCollisionError: Bool) -> [(String, String)] {
        var fields = [("api", "SYNO.FileStation.Upload"), ("version", "2"), ("method", "upload"),
                      ("path", parentPath), ("create_parents", "false")]
        // File Station v2's false value means *skip* an existing target. An
        // omitted value instead requests an error on collision, so success is
        // evidence of a create rather than a potentially successful skip.
        if overwrite || !requireCollisionError { fields.append(("overwrite", overwrite ? "true" : "false")) }
        fields.append(("_sid", sid))
        return fields
    }

    public func ensureDirectory(relativePath: String) async throws -> RemoteDriveItem? {
        let components = relativePath.split(separator: "/").map(String.init)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw SynologyNASError.invalidPath(relativePath)
        }
        var parent: RemoteDriveItem?
        for component in components {
            let children = try await listChildren(of: parent)
            if let existing = children.first(where: { $0.name == component }) {
                guard existing.isFolder else { throw SynologyNASError.invalidPath(relativePath) }
                parent = existing
            } else {
                parent = try await createFolder(in: parent, name: component)
            }
        }
        return parent
    }

    public func item(relativePath: String) async throws -> RemoteDriveItem? {
        let parentPath = (relativePath as NSString).deletingLastPathComponent
        let name = (relativePath as NSString).lastPathComponent
        let parent = parentPath.isEmpty ? nil : try await ensureDirectory(relativePath: parentPath)
        return try await listChildren(of: parent).first { $0.name == name }
    }

    /// Looks up one known path without enumerating its entire parent directory.
    /// DSM returns a per-file error entry when the path does not exist while the
    /// outer request still succeeds, so treat that entry as an exact miss.
    public func itemAtExactPath(relativePath: String) async throws -> RemoteDriveItem? {
        let response = try await jsonRequest(
            api: "SYNO.FileStation.List",
            version: "2",
            method: "getinfo",
            parameters: [
                "path": jsonArray([remotePath(relativePath: relativePath)]),
                "additional": jsonArray(["size", "time", "perm", "type"])
            ]
        )
        guard let file = response.data?.files?.first else {
            throw SynologyNASError.invalidResponse
        }
        if let code = file.code {
            // Only an explicit missing-path result establishes absence. Treating
            // permission or busy errors as nil could falsely acknowledge a delete.
            guard code == 408 else { throw SynologyNASError.api(code) }
            return nil
        }
        return remoteItem(from: file)
    }

    public nonisolated static func fileMD5(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = Insecure.MD5()
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty else { return false }
            digest.update(data: bytes)
            return true
        }) {}
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public func serverMD5(item: RemoteDriveItem) async throws -> String {
        guard !item.isFolder else { throw SynologyNASError.invalidPath(item.relativePath) }
        // DSM may accept `start` for a path that has already been atomically
        // moved, return a task id, and then answer status with API 599 forever.
        // Resolve the exact input before creating the background MD5 task.
        guard let exactItem = try await itemAtExactPath(relativePath: item.relativePath) else {
            throw SynologyNASError.remoteItemMissing
        }
        guard !exactItem.isFolder, exactItem.size == item.size else {
            throw SynologyNASError.invalidResponse
        }
        let response = try await jsonRequest(
            api: "SYNO.FileStation.MD5",
            version: "2",
            method: "start",
            parameters: ["file_path": remotePath(relativePath: item.relativePath)]
        )
        guard let taskID = response.data?.taskid else { throw SynologyNASError.invalidResponse }
        do {
            // A 30-minute ceiling remains only as a final DSM worker safety
            // guard. Missing/moved paths exit immediately from exact evidence.
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(30 * 60))
            while clock.now < deadline {
                try Task.checkCancellation()
                let status = try await jsonRequest(
                    api: "SYNO.FileStation.MD5",
                    version: "2",
                    method: "status",
                    parameters: ["taskid": taskID]
                )
                guard let finished = status.data?.finished else {
                    throw SynologyNASError.invalidResponse
                }
                if finished {
                    guard let md5 = status.data?.md5, !md5.isEmpty else {
                        throw SynologyNASError.invalidResponse
                    }
                    await finishMD5Task(taskID)
                    return md5.lowercased()
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw SynologyNASError.taskTimedOut
        } catch {
            await finishMD5Task(taskID)
            throw error
        }
    }

    private func finishMD5Task(_ taskID: String) async {
        // Cancellation of the caller must not cancel the server-side cleanup.
        // A separate task gives cleanup its own bounded cancellation budget.
        await Task.detached(priority: .utility) { [self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await self.stopMD5Task(taskID) }
                group.addTask { try? await Task.sleep(for: .seconds(5)) }
                _ = await group.next()
                group.cancelAll()
            }
        }.value
    }

    private func stopMD5Task(_ taskID: String) async throws {
        _ = try await jsonRequest(
            api: "SYNO.FileStation.MD5",
            version: "2",
            method: "stop",
            parameters: ["taskid": taskID]
        )
    }

    /// Preserve the previous bytes under a unique recovery name, then create
    /// without overwrite. A concurrent writer can cause a conflict, never an
    /// unconditional overwrite. The journal survives a lost response/restart.
    public func replaceContents(
        of item: RemoteDriveItem, with contents: URL, recoveryStore: MetadataStore,
        progressHandler: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> RemoteDriveItem {
        let writerPermit = try (writerFence ?? SyncWriterFence.production()).acquire(.legacy)
        defer { withExtendedLifetime(writerPermit) {} }
        return try await recoveryStore.withOperationLease(itemID: item.id) { [self] in
            try await replaceContentsLocked(of: item, with: contents, recoveryStore: recoveryStore, progressHandler: progressHandler)
        }
    }

    private func replaceContentsLocked(
        of item: RemoteDriveItem, with contents: URL, recoveryStore: MetadataStore,
        progressHandler: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> RemoteDriveItem {
        let newHash = try Self.fileMD5(contents)
        let parentPath = (item.relativePath as NSString).deletingLastPathComponent
        let parent = parentPath.isEmpty ? nil : RemoteDriveItem(id: "nas-upload-parent", parentID: nil,
            name: (parentPath as NSString).lastPathComponent, relativePath: parentPath,
            isFolder: true, isRoot: false, isDeleted: false, size: 0, modifiedAt: nil,
            eTag: nil, cTag: nil, quickXorHash: nil)
        let operation: NASContentReplacement
        if let pending = try await recoveryStore.contentReplacement(itemID: item.id) {
            operation = pending
        } else {
            try await ensureRemoteVersionMatches(item)
            let oldHash = try await serverMD5(item: item)
            if oldHash == newHash, let current = try await itemAtExactPath(relativePath: item.relativePath) { return current }
            operation = NASContentReplacement(itemID: item.id, sourcePath: item.relativePath,
                originalHash: oldHash, newHash: newHash)
            try await recoveryStore.saveContentReplacement(operation)
        }
        let backupPath = [parentPath, operation.backupName].filter { !$0.isEmpty }.joined(separator: "/")
        var backup = try await itemAtExactPath(relativePath: backupPath)
        var current = try await itemAtExactPath(relativePath: item.relativePath)
        if let current, try await serverMD5(item: current) == operation.newHash {
            if let backup {
                try await recoveryStore.recordRetainedRecoveryCopy(path: backupPath, bytes: backup.size, originalHash: operation.originalHash)
            }
            try await recoveryStore.clearContentReplacement(itemID: item.id)
            if newHash == operation.newHash { return current }
            throw SynologyNASError.versionConflict(item.relativePath)
        }
        guard operation.newHash == newHash else {
            // Restore a displaced original before declining a different replay.
            if current == nil, let backup { _ = try await renameExactPath(item: backup, to: item.name) }
            try await recoveryStore.clearContentReplacement(itemID: item.id)
            throw SynologyNASError.versionConflict(item.relativePath)
        }
        // Upload and verify while the original remains available. The final
        // move omits overwrite: File Station must fail if another writer won.
        let stagingPath = [parentPath, operation.backupName + ".work"].filter { !$0.isEmpty }.joined(separator: "/")
        let stagingDirectory: RemoteDriveItem
        if let existing = try await itemAtExactPath(relativePath: stagingPath) {
            guard existing.isFolder else { throw SynologyNASError.versionConflict(stagingPath) }
            stagingDirectory = existing
        } else {
            stagingDirectory = try await createFolder(in: parent, name: operation.backupName + ".work")
        }
        let stagedPath = stagingPath + "/" + item.name
        let staged: RemoteDriveItem
        if let existing = try await itemAtExactPath(relativePath: stagedPath) {
            guard try await serverMD5(item: existing) == newHash else { throw SynologyNASError.versionConflict(stagedPath) }
            staged = existing
        } else {
            staged = try await uploadStreaming(in: stagingDirectory, name: item.name, contents: contents,
                overwrite: false, progressHandler: progressHandler)
            guard try await serverMD5(item: staged) == newHash else { throw SynologyNASError.invalidResponse }
        }
        // Re-read after the potentially long upload, before moving any bytes.
        current = try await itemAtExactPath(relativePath: item.relativePath)
        if backup == nil {
            guard let original = current, try await serverMD5(item: original) == operation.originalHash else {
                try await recoveryStore.clearContentReplacement(itemID: item.id)
                throw SynologyNASError.versionConflict(item.relativePath)
            }
            backup = try await renameExactPath(item: original, to: operation.backupName)
            current = nil
        }
        guard let backup else { throw SynologyNASError.invalidResponse }
        guard try await serverMD5(item: backup) == operation.originalHash else {
            if current == nil { _ = try await renameExactPath(item: backup, to: item.name) }
            try await recoveryStore.clearContentReplacement(itemID: item.id)
            throw SynologyNASError.versionConflict(item.relativePath)
        }
        guard current == nil else {
            try await recoveryStore.clearContentReplacement(itemID: item.id)
            throw SynologyNASError.versionConflict(item.relativePath)
        }
        try await moveExactPath(item: staged, to: parent)
        guard let uploaded = try await itemAtExactPath(relativePath: item.relativePath),
              try await serverMD5(item: uploaded) == newHash else { throw SynologyNASError.invalidResponse }
        try await recoveryStore.recordRetainedRecoveryCopy(path: backupPath, bytes: item.size, originalHash: operation.originalHash)
        try await recoveryStore.clearContentReplacement(itemID: item.id)
        // Recovery copies are intentionally retained; automatic deletion could
        // discard another writer's bytes after an ambiguous operation.
        return uploaded
    }

    public func executeNamespaceOperation(
        _ saved: NASNamespaceOperation, recoveryStore store: MetadataStore, rootID: String,
        shouldStartOperation: @Sendable () -> Bool = { true }
    ) async throws -> RemoteDriveItem {
        let writerPermit = try (writerFence ?? SyncWriterFence.production()).acquire(.legacy)
        defer { withExtendedLifetime(writerPermit) {} }
        return try await store.withOperationLease(itemID: saved.original.id) { [self] in
            guard shouldStartOperation(), !Task.isCancelled else { throw NASRecoveryControlError.paused }
            var pending = try await store.namespaceOperation(itemID: saved.original.id) ?? saved
            guard pending.desiredName == saved.desiredName, pending.desiredParentID == saved.desiredParentID,
                  pending.baseVersion == saved.baseVersion else { throw SynologyNASError.versionConflict(saved.original.relativePath) }
            pending.recoveryBlockedReason = nil
            try await store.saveNamespaceOperation(pending)
            do {
                return try await executeNamespaceOperationLocked(pending, recoveryStore: store, rootID: rootID)
            } catch SynologyNASError.versionConflict(let path) {
                // A remote version that can never match the index would retry
                // every 30 s forever. Retire the operation once the remote
                // disagrees; the activity row already records the failure.
                if var blocked = try? await store.namespaceOperation(itemID: saved.original.id),
                   blocked.recoveryBlockedReason == nil {
                    blocked.recoveryBlockedReason = "远端版本与索引不一致，已停止自动重试"
                    try? await store.saveNamespaceOperation(blocked)
                }
                throw SynologyNASError.versionConflict(path)
            }
        }
    }

    public func recoverContentReplacements(store: MetadataStore,
                                           shouldStartOperation: @Sendable () -> Bool = { true }) async throws {
        let pending = try await store.pendingContentReplacements()
        for operation in pending {
            // Finish an already-started recovery transaction, but never begin
            // another after sync has been paused.
            guard shouldStartOperation(), !Task.isCancelled else { return }
            do {
                try await store.withOperationLease(itemID: operation.itemID) { [self] in
                    guard shouldStartOperation(), !Task.isCancelled else { return }
                    guard try await store.contentReplacement(itemID: operation.itemID) != nil else { return }
                    let active = try await store.activeTransfers(limit: 1024)
                    guard !active.contains(where: { $0.direction == .upload && $0.relativePath == operation.sourcePath }) else { return }
                    let parentPath = (operation.sourcePath as NSString).deletingLastPathComponent
                    let backupPath = [parentPath, operation.backupName].filter { !$0.isEmpty }.joined(separator: "/")
                    let current: RemoteDriveItem
                    if let found = try await itemAtExactPath(relativePath: operation.sourcePath) { current = found }
                    else {
                        guard let backup = try await itemAtExactPath(relativePath: backupPath) else { throw SynologyNASError.invalidResponse }
                        current = try await renameExactPath(item: backup, to: (operation.sourcePath as NSString).lastPathComponent)
                    }
                    if let original = try await store.item(id: operation.itemID) {
                        try await store.applyRemoteMutation(current.rebased(id: original.id, parentID: original.parentID,
                            policy: original.availabilityPolicy), replacing: original)
                    }
                    if let retained = try await itemAtExactPath(relativePath: backupPath) {
                        try await store.recordRetainedRecoveryCopy(path: backupPath, bytes: retained.size, originalHash: operation.originalHash)
                    }
                    try await store.clearContentReplacement(itemID: operation.itemID)
                }
            } catch MetadataStoreError.operationBusy { continue }
        }
    }

    private func executeNamespaceOperationLocked(
        _ saved: NASNamespaceOperation, recoveryStore store: MetadataStore, rootID: String
    ) async throws -> RemoteDriveItem {
        let service = self
        var operation = saved
        // A stored step may have committed remotely before the connection/process died.
        if let path = operation.stepTargetPath {
            let source = try await service.itemAtExactPath(relativePath: operation.current.relativePath)
            let destination = try await service.itemAtExactPath(relativePath: path)
            if source == nil, let destination,
               destination.isFolder == operation.current.isFolder,
               destination.isFolder || destination.size == operation.current.size {
                if !destination.isFolder {
                    guard let expected = operation.current.contentFingerprint else {
                        operation.recoveryBlockedReason = "旧请求没有内容指纹，无法确认目标归属"
                        try await store.saveNamespaceOperation(operation)
                        throw SynologyNASError.versionConflict(path)
                    }
                    guard try await serverMD5(item: destination) == expected else {
                        operation.recoveryBlockedReason = "目标内容与原请求不一致，已保留文件并停止重试"
                        try await store.saveNamespaceOperation(operation)
                        throw SynologyNASError.versionConflict(path)
                    }
                }
                let result = destination.rebased(id: operation.current.id,
                    parentID: operation.stepParentID, policy: operation.current.availabilityPolicy, fingerprint: operation.current.contentFingerprint)
                try await store.applyRemoteMutation(result, replacing: operation.current)
                operation.current = result
                operation.stepTargetPath = nil
                operation.stepParentID = nil
                try await store.saveNamespaceOperation(operation)
            } else if let source, destination != nil {
                // A definitive occupied destination is not an ambiguous lost
                // response. Preserve both paths and retire this recovery step.
                guard operation.current.hasSameRemoteVersion(as: source) else {
                    operation.recoveryBlockedReason = "源文件版本已变化，需重新确认"
                    try await store.saveNamespaceOperation(operation)
                    throw SynologyNASError.versionConflict(operation.current.relativePath)
                }
                try await store.recordNamespaceCollision(operation)
                throw SynologyNASError.api(414)
            } else if source == nil {
                operation.recoveryBlockedReason = "无法核实更名是否提交，已停止自动重试"
                try await store.saveNamespaceOperation(operation)
                throw SynologyNASError.versionConflict(path)
            }
        }
        if !operation.current.isFolder, operation.current.contentFingerprint == nil {
            try await ensureRemoteVersionMatches(operation.current)
            let fingerprint = try await serverMD5(item: operation.current)
            operation.current = operation.current.rebased(fingerprint: fingerprint)
            try await store.saveNamespaceOperation(operation)
        }
        if operation.current.name != operation.desiredName {
            let parentPath = (operation.current.relativePath as NSString).deletingLastPathComponent
            operation.stepTargetPath = [parentPath, operation.desiredName].filter { !$0.isEmpty }.joined(separator: "/")
            operation.stepParentID = operation.current.parentID
            try await store.saveNamespaceOperation(operation)
            if try await service.itemAtExactPath(relativePath: operation.stepTargetPath!) != nil {
                try await ensureRemoteVersionMatches(operation.current)
                try await store.recordNamespaceCollision(operation)
                throw SynologyNASError.api(414)
            }
            let result = try await service.rename(item: operation.current, to: operation.desiredName)
                .rebased(id: operation.current.id, parentID: operation.current.parentID, policy: operation.current.availabilityPolicy, fingerprint: operation.current.contentFingerprint)
            try await store.applyRemoteMutation(result, replacing: operation.current)
            operation.current = result
            operation.stepTargetPath = nil
            try await store.saveNamespaceOperation(operation)
        }
        if operation.current.parentID != operation.desiredParentID {
            let parent = operation.desiredParentID == rootID ? nil : try await store.item(id: operation.desiredParentID)
            guard operation.desiredParentID == rootID || parent?.isFolder == true else { throw SynologyNASError.invalidResponse }
            operation.stepTargetPath = [parent?.relativePath ?? "", operation.current.name].filter { !$0.isEmpty }.joined(separator: "/")
            operation.stepParentID = operation.desiredParentID
            try await store.saveNamespaceOperation(operation)
            if try await service.itemAtExactPath(relativePath: operation.stepTargetPath!) != nil {
                try await ensureRemoteVersionMatches(operation.current)
                try await store.recordNamespaceCollision(operation)
                throw SynologyNASError.api(414)
            }
            let result = try await service.move(item: operation.current, to: parent)
                .rebased(id: operation.current.id, parentID: operation.desiredParentID, policy: operation.current.availabilityPolicy, fingerprint: operation.current.contentFingerprint)
            try await store.applyRemoteMutation(result, replacing: operation.current)
            operation.current = result
            operation.stepTargetPath = nil
            try await store.saveNamespaceOperation(operation)
        }
        try await store.clearNamespaceOperation(itemID: operation.original.id)
        if operation.desiredName != operation.original.name {
            try await store.completeNamespaceActivity(id: "rename:" + operation.original.id,
                relativePath: operation.current.relativePath)
        }
        return operation.current
    }

    public func confirmRecoveredNamespaceActivities(store: MetadataStore) async throws {
        for candidate in try await store.namespaceActivitiesAwaitingConfirmation() {
            guard let remote = try await itemAtExactPath(relativePath: candidate.item.relativePath),
                  candidate.item.hasSameRemoteVersion(as: remote) else { continue }
            // The changed canonical path already records a committed mutation,
            // unlike an ambiguous pending intent. Retain a stronger byte check
            // whenever its fingerprint is available (older builds omitted it).
            if !remote.isFolder, let fingerprint = candidate.item.contentFingerprint {
                guard try await serverMD5(item: remote) == fingerprint else { continue }
            }
            try await store.confirmRecoveredNamespaceActivity(itemID: candidate.item.id, confirmedPath: remote.relativePath)
        }
    }

    public func rename(
        item: RemoteDriveItem,
        to name: String
    ) async throws -> RemoteDriveItem {
        let writerPermit = try (writerFence ?? SyncWriterFence.production()).acquire(.legacy)
        defer { withExtendedLifetime(writerPermit) {} }
        try await ensureRemoteVersionMatches(item)
        return try await renameExactPath(item: item, to: name)
    }

    /// Renames a path that the caller has just verified. This intentionally
    /// skips the generic optimistic-version preflight, which otherwise lists
    /// every sibling in large archive directories for each committed file.
    public func renameExactPath(
        item: RemoteDriveItem,
        to name: String
    ) async throws -> RemoteDriveItem {
        let writerPermit = try (writerFence ?? SyncWriterFence.production()).acquire(.legacy)
        defer { withExtendedLifetime(writerPermit) {} }
        let resolvedName = Self.fileStationSafeName(name)
        let response = try await jsonRequest(
            api: "SYNO.FileStation.Rename",
            version: "2",
            method: "rename",
            parameters: [
                "path": jsonArray([remotePath(relativePath: item.relativePath)]),
                "name": jsonArray([resolvedName]),
                "additional": jsonArray(["size", "time", "perm", "type"])
            ]
        )
        guard let file = response.data?.files?.first else {
            throw SynologyNASError.invalidResponse
        }
        return remoteItem(from: file)
    }

    public func move(
        item: RemoteDriveItem,
        to parent: RemoteDriveItem?
    ) async throws -> RemoteDriveItem {
        let writerPermit = try (writerFence ?? SyncWriterFence.production()).acquire(.legacy)
        defer { withExtendedLifetime(writerPermit) {} }
        try await ensureRemoteVersionMatches(item)
        let destinationPath = remotePath(relativePath: parent?.relativePath ?? "")
        let response = try await jsonRequest(
            api: "SYNO.FileStation.CopyMove",
            version: "3",
            method: "start",
            parameters: [
                "path": jsonArray([remotePath(relativePath: item.relativePath)]),
                "dest_folder_path": destinationPath,
                "remove_src": "true",
                "accurate_progress": "false"
            ]
        )
        guard let taskID = response.data?.taskid else {
            throw SynologyNASError.invalidResponse
        }
        try await waitForTask(
            api: "SYNO.FileStation.CopyMove",
            version: "3",
            taskID: taskID
        )
        guard let moved = try await listDirectory(remotePath: destinationPath)
            .first(where: { $0.name == item.name }) else {
            throw SynologyNASError.invalidResponse
        }
        return moved
    }

    /// Moves an exact path to an already resolved directory without listing
    /// the source or destination. Version archive names are UUID-qualified, so
    /// the destination is deterministic and does not need rediscovery here.
    public func moveExactPath(
        item: RemoteDriveItem,
        to parent: RemoteDriveItem?
    ) async throws {
        let writerPermit = try (writerFence ?? SyncWriterFence.production()).acquire(.legacy)
        defer { withExtendedLifetime(writerPermit) {} }
        let response = try await jsonRequest(
            api: "SYNO.FileStation.CopyMove",
            version: "3",
            method: "start",
            parameters: [
                "path": jsonArray([remotePath(relativePath: item.relativePath)]),
                "dest_folder_path": remotePath(relativePath: parent?.relativePath ?? ""),
                "remove_src": "true",
                "accurate_progress": "false"
            ]
        )
        guard let taskID = response.data?.taskid else {
            throw SynologyNASError.invalidResponse
        }
        try await waitForTask(
            api: "SYNO.FileStation.CopyMove",
            version: "3",
            taskID: taskID
        )
    }

    public func delete(item: RemoteDriveItem, recursive: Bool = true) async throws {
        let writerPermit = try (writerFence ?? SyncWriterFence.production()).acquire(.legacy)
        defer { withExtendedLifetime(writerPermit) {} }
        // A delete is idempotent once the exact remote path is gone. The
        // File Provider may replay a local deletion after another device (or
        // a previous request with a lost response) already removed the item.
        guard let current = try await itemAtExactPath(relativePath: item.relativePath) else { return }
        guard item.hasSameRemoteVersion(as: current) else {
            throw SynologyNASError.versionConflict(item.relativePath)
        }
        if !item.isFolder, let fingerprint = item.contentFingerprint,
           try await serverMD5(item: current) != fingerprint {
            throw SynologyNASError.versionConflict(item.relativePath)
        }
        do {
            try await deleteExactPath(relativePath: item.relativePath, recursive: recursive)
        } catch {
            // Do not infer absence from a DSM error code: codes such as 1100
            // are API-specific. Confirm the exact path before acknowledging
            // an ambiguous failure, and otherwise preserve the original error.
            do {
                if try await itemAtExactPath(relativePath: item.relativePath) == nil { return }
            } catch { /* The second read could not establish absence. */ }
            throw error
        }
        guard try await itemAtExactPath(relativePath: item.relativePath) == nil else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                userInfo: [NSLocalizedDescriptionKey: "NAS 尚未确认删除，已保留同步记录等待重试"])
        }
    }

    /// Deletes one caller-owned staging path without a full sibling listing.
    public func deleteExactPath(relativePath: String, recursive: Bool = true) async throws {
        let writerPermit = try (writerFence ?? SyncWriterFence.production()).acquire(.legacy)
        defer { withExtendedLifetime(writerPermit) {} }
        _ = try await jsonRequest(
            api: "SYNO.FileStation.Delete",
            version: "2",
            method: "delete",
            parameters: [
                "path": jsonArray([remotePath(relativePath: relativePath)]),
                "recursive": recursive ? "true" : "false"
            ]
        )
    }

    public func remotePath(for item: RemoteDriveItem) -> String {
        remotePath(relativePath: item.relativePath)
    }

    private func listDirectory(remotePath: String) async throws -> [RemoteDriveItem] {
        var offset = 0
        var output: [RemoteDriveItem] = []
        while true {
            let response = try await jsonRequest(
                api: "SYNO.FileStation.List",
                version: "2",
                method: "list",
                parameters: [
                    "folder_path": remotePath,
                    "offset": String(offset),
                    "limit": "1000",
                    "additional": "[\"size\",\"time\",\"perm\",\"type\"]"
                ]
            )
            guard let data = response.data,
                  let files = data.files else {
                throw SynologyNASError.invalidResponse
            }
            for file in files {
                if file.name == "@eaDir" ||
                    file.name.contains(".bindrive-partial-") ||
                    file.name.contains(".bindrive-resumable-") {
                    continue
                }
                if remotePath == configuration.sharePath,
                   ["#recycle", ".bindrive-system", ".bindrive-backup"].contains(file.name) {
                    continue
                }
                output.append(remoteItem(from: file))
            }
            offset += files.count
            if files.isEmpty || offset >= (data.total ?? offset) { return output }
        }
    }

    /// Uses the existing authenticated NAS route and user-owned DSM task.
    /// The task's freshness guard prevents repeated requests from re-scanning.
    public func scheduledIndexTaskIdentifier() async throws -> Int {
        throw SynologyNASError.indexTaskUnavailable
    }

    public func requestScheduledIndexBuild() async throws {
        let id = try await scheduledIndexTaskIdentifier()
        let tasks = try JSONSerialization.data(withJSONObject: [["id": id, "real_owner": configuration.account]])
        _ = try await jsonRequest(api: "SYNO.Core.TaskScheduler", version: "1", method: "run",
            parameters: ["tasks": String(decoding: tasks, as: UTF8.self)])
    }

    static func isAuthenticationFailure(_ error: Error) -> Bool {
        if case SynologyNASError.api(let code) = error { return [105, 106, 107, 119].contains(code) }
        return false
    }

    static func isSessionFailure(_ error: Error) -> Bool {
        if isAuthenticationFailure(error) { return true }
        let e = error as NSError
        if e.domain == NSURLErrorDomain && [NSURLErrorTimedOut, NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
            NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet].contains(e.code) {
            return true
        }
        // A route/helper restart can close the TCP stream before TLS sends a
        // close-notify. CFNetwork exposes that transport reset as -1200, the
        // same outer code used by non-recoverable TLS failures. Retry only
        // when the underlying stream error proves that the peer disappeared;
        // certificate and trust failures must remain terminal.
        guard e.domain == NSURLErrorDomain, e.code == NSURLErrorSecureConnectionFailed else {
            return false
        }
        var current: NSError? = e
        for _ in 0..<4 {
            guard let candidate = current else { break }
            if (candidate.userInfo["_kCFStreamErrorCodeKey"] as? NSNumber)?.intValue
                == Int(errSSLClosedNoNotify) {
                return true
            }
            if candidate.domain == NSPOSIXErrorDomain,
               [ECONNRESET, ECONNABORTED, EPIPE].contains(Int32(candidate.code)) {
                return true
            }
            current = candidate.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private func invalidateSession() {
        sid = nil
        activeBaseURL = nil
    }

    private func jsonRequest(
        api: String, version: String, method: String, parameters: [String: String],
        allowRelogin: Bool = true
    ) async throws -> SynologyAPIResponse {
        try JSONDecoder().decode(SynologyAPIResponse.self, from: await jsonRequestData(
            api: api, version: version, method: method, parameters: parameters, allowRelogin: allowRelogin))
    }

    /// Same authenticated account/route as the old writer. No task is stopped
    /// or cleared; a complete empty list is only a dated drain observation.
    public func backgroundTaskInventory() async throws -> NASBackgroundTaskInventory {
        let data = try await jsonRequestData(api: "SYNO.FileStation.BackgroundTask", version: "3", method: "list",
            parameters: ["offset": "0", "limit": "0", "sort_by": "crtime", "sort_direction": "asc"])
        return try NASBackgroundTaskInventory.decode(data)
    }

    private func jsonRequestData(
        api: String, version: String, method: String, parameters: [String: String],
        allowRelogin: Bool = true
    ) async throws -> Data {
        do {
            return try await jsonRequestDataOnce(api: api, version: version, method: method,
                parameters: parameters, allowRelogin: allowRelogin)
        } catch {
            guard Self.isSessionFailure(error) else { throw error }
            invalidateSession()
            let isRead = ["list", "get", "getinfo", "status"].contains(method)
            guard allowRelogin, isRead, !Task.isCancelled else { throw error }
            return try await jsonRequestDataOnce(api: api, version: version, method: method,
                parameters: parameters, allowRelogin: false)
        }
    }

    private func jsonRequestDataOnce(
        api: String,
        version: String,
        method: String,
        parameters: [String: String],
        allowRelogin: Bool = true
    ) async throws -> Data {
        // The tunnel is being rebuilt; dialing now only produces a reset socket
        // in the middle of the restart. Report a retryable condition instead.
        if requestGateClosed() { throw SynologyNASError.tunnelRestarting }
        let sid = try await authenticatedSID()
        let baseURL = try activeEndpoint()
        var body = parameters
        body["api"] = api
        body["version"] = version
        body["method"] = method
        body["_sid"] = sid
        var request = URLRequest(url: baseURL.appendingPathComponent("webapi/entry.cgi"))
        // Metadata and hash polling must not inherit the one-hour resource
        // budget used for file bodies. An explicit deadline also bounds a
        // response which trickles bytes without ever finishing.
        request.timeoutInterval = 60
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formBody(body)
        let data: Data
        let response: URLResponse
        let started = Date()
        do {
            (data, response) = try await Self.dataWithDeadline(session: session, request: request)
        } catch {
            let failure = error as NSError
            // Never log body, path, SID or credentials.
            NSLog("BinDrive NAS metadata failed api=%@ method=%@ domain=%@ code=%ld elapsed=%.3f",
                  api, method, failure.domain, failure.code, Date().timeIntervalSince(started))
            throw error
        }
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw SynologyNASError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let payload = try JSONDecoder().decode(SynologyAPIHeader.self, from: data)
        if !payload.success {
            let code = payload.error?.code ?? -1
            // Keep the API operation for diagnosis without logging paths,
            // credentials, tokens or response contents.
            NSLog("BinDrive NAS API failure api=%@ method=%@ code=%ld", api, method, code)
            if allowRelogin, [105, 106, 107, 119].contains(code) {
                self.sid = nil
                return try await jsonRequestData(
                    api: api,
                    version: version,
                    method: method,
                    parameters: parameters,
                    allowRelogin: false
                )
            }
            throw SynologyNASError.api(code)
        }
        return data
    }

    private func waitForTask(
        api: String,
        version: String,
        taskID: String
    ) async throws {
        for _ in 0..<600 {
            try Task.checkCancellation()
            let response = try await jsonRequest(
                api: api,
                version: version,
                method: "status",
                parameters: ["taskid": taskID]
            )
            guard let finished = response.data?.finished else {
                throw SynologyNASError.invalidResponse
            }
            if finished { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw SynologyNASError.taskTimedOut
    }

    static func dataWithDeadline(session: URLSession, request: URLRequest) async throws -> (Data, URLResponse) {
        try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask { try await session.data(for: request) }
            group.addTask {
                try await Task.sleep(for: .seconds(request.timeoutInterval))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    private var localEligibilityCheckedAt: Date?
    private var localEligibilityCache = false

    /// Joining or leaving the NAS's subnet must change the route, otherwise a
    /// session opened on the public path keeps using it after the Mac comes
    /// home. The subnet scan is cached briefly because it runs per request.
    private func localEndpointIsEligible() -> Bool {
        if let override = localEligibilityOverride { return override }
        if let checkedAt = localEligibilityCheckedAt,
           Date().timeIntervalSince(checkedAt) < 10 {
            return localEligibilityCache
        }
        let eligible = Self.endpointIsOnActiveLocalSubnet(configuration.localBaseURL)
        localEligibilityCheckedAt = Date()
        localEligibilityCache = eligible
        return eligible
    }

    /// True when the cached session should be dropped before serving a request.
    /// Leaving the subnet invalidates a local session; re-entering it retires a
    /// public one so the faster direct path is preferred again.
    nonisolated static func routeNeedsReauthentication(
        activeEndpoint: URL?, local: URL, localIsEligible: Bool, remoteOnly: Bool
    ) -> Bool {
        guard let activeEndpoint, !remoteOnly else { return false }
        if activeEndpoint == local { return !localIsEligible }
        return localIsEligible
    }

    private func authenticatedSID(force: Bool = false) async throws -> String {
        if !force, let sid {
            if Self.routeNeedsReauthentication(
                activeEndpoint: activeBaseURL,
                local: configuration.localBaseURL,
                localIsEligible: localEndpointIsEligible(),
                remoteOnly: forceRemoteOnly
            ) {
                invalidateSession()
            } else {
                return sid
            }
        }
        if force { sid = nil }
        if let authenticationTask {
            let result = try await authenticationTask.value
            activeBaseURL = result.endpoint
            sid = result.sid
            return result.sid
        }
        // The File Provider can start before the connection helper. Read its
        // current listener on every authentication rather than keeping the
        // absent (or stale) listener captured when this service was created.
        // Keep the configured direct endpoint as the fallback.
        let currentRemoteEndpoint = remoteEndpointProvider?() ?? configuration.remoteBaseURL
        let endpoints = Self.connectionCandidates(
            local: configuration.localBaseURL,
            direct: currentRemoteEndpoint,
            // The provider is injectable so ordinary tests do not touch the
            // App Group. One authentication attempt uses one URL snapshot.
            overlay: nil,
            localIsEligible: localEndpointIsEligible(),
            remoteOnly: forceRemoteOnly
        )
        let code = oneTimeCode
        oneTimeCode = nil // Never replay a short-lived OTP during background reauthentication.
        let authenticationTask = Task { [self] () throws -> (sid: String, endpoint: URL) in
            var lastError: Error?
            for endpoint in endpoints {
                do {
                    var request = URLRequest(url: endpoint.appendingPathComponent("webapi/auth.cgi"))
                    request.httpMethod = "POST"
                    request.timeoutInterval = endpoint == configuration.localBaseURL ? 3 : 15
                    request.setValue(
                        "application/x-www-form-urlencoded",
                        forHTTPHeaderField: "Content-Type"
                    )
                    request.httpBody = formBody(SynologyLoginParameters.make(
                        account: configuration.account, password: password,
                        otp: code, deviceID: deviceAuthorization, rememberDevice: rememberDevice
                    ))
                    // Preserve a total login deadline while reusing the same
                    // pinned connection pool for the following metadata/body calls.
                    let (data, response) = try await Self.dataWithDeadline(session: session, request: request)
                    guard let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode) else {
                        throw SynologyNASError.http(
                            (response as? HTTPURLResponse)?.statusCode ?? -1
                        )
                    }
                    let payload = try JSONDecoder().decode(SynologyAPIResponse.self, from: data)
                    guard payload.success, let newSID = payload.data?.sid else {
                        let code = payload.error?.code ?? -1
                        if [403, 404, 406].contains(code) {
                            throw SynologyNASError.otpRequired(invalidCode: code == 404)
                        }
                        throw SynologyNASError.api(code)
                    }
                    if let token = payload.data?.did, !token.isEmpty { deviceAuthorization = token }
                    if code != nil && rememberDevice && deviceAuthorization == nil {
                        throw SynologyNASError.deviceAuthorizationUnavailable
                    }
                    return (newSID, endpoint)
                } catch {
                    if case SynologyNASError.otpRequired = error { throw error }
                    if case SynologyNASError.deviceAuthorizationUnavailable = error { throw error }
                    if case SynologyNASError.api(let code) = error, (400...410).contains(code) { throw error }
                    lastError = error
                }
            }
            throw lastError ?? SynologyNASError.noReachableEndpoint
        }
        self.authenticationTask = authenticationTask
        do {
            let result = try await authenticationTask.value
            self.authenticationTask = nil
            activeBaseURL = result.endpoint
            sid = result.sid
            return result.sid
        } catch {
            self.authenticationTask = nil
            throw error
        }
    }

    public nonisolated static func connectionCandidates(
        local: URL, direct: URL?, overlay: URL?, localIsEligible: Bool, remoteOnly: Bool
    ) -> [URL] {
        var candidates: [URL] = []
        for url in [!remoteOnly && localIsEligible ? local : nil, direct, overlay].compactMap({ $0 }) {
            if !candidates.contains(url) { candidates.append(url) }
        }
        return candidates
    }

    private func activeEndpoint() throws -> URL {
        guard let activeBaseURL else { throw SynologyNASError.noReachableEndpoint }
        return activeBaseURL
    }

    private nonisolated static func endpointIsOnActiveLocalSubnet(_ endpoint: URL) -> Bool {
        guard let host = endpoint.host else { return true }
        var targetAddress = in_addr()
        guard inet_pton(AF_INET, host, &targetAddress) == 1 else { return true }
        let target = targetAddress.s_addr
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return true }
        defer { freeifaddrs(interfaces) }
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = current {
            defer { current = interface.pointee.ifa_next }
            let flags = Int32(interface.pointee.ifa_flags)
            guard flags & IFF_UP != 0,
                  flags & IFF_LOOPBACK == 0,
                  let address = interface.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  let netmask = interface.pointee.ifa_netmask else { continue }
            let local = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
            let mask = UnsafeRawPointer(netmask).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
            if local & mask == target & mask { return true }
        }
        return false
    }

    private func rootItem() -> RemoteDriveItem {
        RemoteDriveItem(
            id: Self.rootID,
            parentID: nil,
            name: "NAS",
            relativePath: "",
            isFolder: true,
            isRoot: true,
            isDeleted: false,
            size: 0,
            modifiedAt: nil,
            eTag: "nas-root-v1",
            cTag: "nas-root-v1",
            quickXorHash: nil,
            availabilityPolicy: .cloudOnly
        )
    }

    private func remoteItem(from file: SynologyFile) -> RemoteDriveItem {
        let relativePath = stripSharePrefix(file.path)
        let parentRemotePath = (file.path as NSString).deletingLastPathComponent
        let parentID = parentRemotePath == configuration.sharePath
            ? Self.rootID
            : Self.identifier(forRemotePath: parentRemotePath)
        let size = Int64(file.additional?.size ?? 0)
        let modified = file.additional?.time?.mtime.map {
            Date(timeIntervalSince1970: TimeInterval($0))
        }
        let created = file.additional?.time?.crtime.map {
            Date(timeIntervalSince1970: TimeInterval($0))
        }
        let version = NASRemoteVersion.make(
            remotePath: file.path,
            isFolder: file.isdir,
            modifiedTime: file.additional?.time?.mtime,
            size: size
        )
        return RemoteDriveItem(
            id: Self.identifier(forRemotePath: file.path),
            parentID: parentID,
            name: file.name,
            relativePath: relativePath,
            isFolder: file.isdir,
            isRoot: false,
            isDeleted: false,
            size: file.isdir ? 0 : size,
            modifiedAt: modified,
            eTag: version,
            cTag: version,
            quickXorHash: nil,
            availabilityPolicy: .cloudOnly,
            createdAt: created,
            permissions: file.additional?.perm?.projected
        )
    }

    private func ensureRemoteVersionMatches(_ expected: RemoteDriveItem) async throws {
        let parentRelativePath = (expected.relativePath as NSString).deletingLastPathComponent
        let parentRemotePath = remotePath(relativePath: parentRelativePath)
        guard let current = try await listDirectory(remotePath: parentRemotePath)
            .first(where: { $0.name == expected.name }),
              expected.hasSameRemoteVersion(as: current) else {
            throw SynologyNASError.versionConflict(expected.relativePath)
        }
        if !expected.isFolder, let fingerprint = expected.contentFingerprint,
           try await serverMD5(item: current) != fingerprint {
            throw SynologyNASError.versionConflict(expected.relativePath)
        }
    }

    private func remotePath(relativePath: String) -> String {
        guard !relativePath.isEmpty else { return configuration.sharePath }
        return configuration.sharePath + "/" + relativePath
    }

    private func stripSharePrefix(_ path: String) -> String {
        let prefix = configuration.sharePath + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    public nonisolated static func identifier(forRemotePath path: String) -> String {
        let digest = SHA256.hash(data: Data(path.precomposedStringWithCanonicalMapping.utf8))
        return "nas-" + String(
            digest.map { String(format: "%02x", $0) }.joined().prefix(40)
        )
    }

    /// DSM File Station rejects Windows-reserved filename characters with API
    /// error 418. Preserve readability by replacing them with visually close
    /// full-width forms before a new item reaches the server.
    public nonisolated static func fileStationSafeName(_ name: String) -> String {
        let replacements: [Character: Character] = [
            "<": "＜", ">": "＞", ":": "：", "\"": "＂", "/": "／",
            "\\": "＼", "|": "｜", "?": "？", "*": "＊"
        ]
        var output = String()
        output.reserveCapacity(name.count)
        for character in name {
            if let replacement = replacements[character] {
                output.append(replacement)
            } else if character.unicodeScalars.allSatisfy({ $0.value < 0x20 }) {
                output.append("＿")
            } else {
                output.append(character)
            }
        }
        while output.last == "." || output.last == " " {
            if output.removeLast() == "." { output.append("．") }
            else { output.append("　") }
        }
        if output == "." { return "．" }
        if output == ".." { return "．．" }
        return output.isEmpty ? "未命名" : output
    }

    private nonisolated func formBody(_ values: [String: String]) -> Data {
        SynologyFormEncoding.body(values)
    }

    private nonisolated func jsonArray(_ values: [String]) -> String {
        guard let data = try? JSONEncoder().encode(values),
              let text = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return text
    }

    private nonisolated func multipartPrefix(
        boundary: String,
        fields: [(String, String)],
        filename: String
    ) -> Data {
        var data = Data()
        for (name, value) in fields {
            data.append(Data("--\(boundary)\r\n".utf8))
            data.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            data.append(Data(value.utf8))
            data.append(Data("\r\n".utf8))
        }
        let safeFilename = filename
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
        data.append(Data("--\(boundary)\r\n".utf8))
        data.append(Data(
            "Content-Disposition: form-data; name=\"file\"; filename=\"\(safeFilename)\"\r\n".utf8
        ))
        data.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
        return data
    }

    private nonisolated func writeMultipartFile(
        to destination: URL,
        prefix: Data,
        contents: URL,
        suffix: Data
    ) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        let input = try FileHandle(forReadingFrom: contents)
        defer {
            try? input.close()
            try? output.close()
        }
        try output.write(contentsOf: prefix)
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            let chunk = try input.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { return false }
            try output.write(contentsOf: chunk)
            return true
        }) {}
        try output.write(contentsOf: suffix)
    }
}

/// Trust evaluation shared by every NAS URL session delegate.
///
/// The pinned leaf SHA-256 fingerprint is always enforced. A configured
/// `trustedServerName` adds an SSL hostname-policy check on top of the pin;
/// it never replaces it. Without this, any system-trusted CA certificate
/// issued for the same hostname would silently pass once a server name was
/// configured, leaving `pinnedCertificateSHA256` unused.
enum PinnedTrustEvaluator {
    static func accepts(
        serverTrust trust: SecTrust,
        pinnedSHA256: String,
        trustedServerName: String?
    ) -> Bool {
        if let trustedServerName {
            let policy = SecPolicyCreateSSL(true, trustedServerName as CFString)
            SecTrustSetPolicies(trust, policy)
            var trustError: CFError?
            guard SecTrustEvaluateWithError(trust, &trustError) else { return false }
        }
        guard let fingerprint = leafFingerprintSHA256(trust: trust) else { return false }
        return fingerprint == pinnedSHA256.lowercased()
    }

    static func leafFingerprintSHA256(trust: SecTrust) -> String? {
        guard let certificates = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let certificate = certificates.first else { return nil }
        let certificateData = SecCertificateCopyData(certificate) as Data
        return SHA256.hash(data: certificateData)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

/// A presented server certificate observed by a TOFU probe.
public struct SynologyCertificateProbe: Equatable, Sendable {
    public let endpoint: URL
    public let leafSHA256: String
}

extension SynologyNASService {
    /// Connects to the first reachable endpoint and reports the leaf
    /// certificate it presents. The probe sends no credentials and ignores
    /// the response body; its only job is to surface the fingerprint so the
    /// user can explicitly trust it (first run) or confirm a rotation.
    public nonisolated static func probeServerCertificate(
        endpoints: [URL],
        timeout: TimeInterval = 6
    ) async -> SynologyCertificateProbe? {
        for endpoint in endpoints where endpoint.scheme == "https" {
            if let probe = await probeEndpointCertificate(endpoint: endpoint, timeout: timeout) {
                return probe
            }
        }
        return nil
    }

    private nonisolated static func probeEndpointCertificate(
        endpoint: URL,
        timeout: TimeInterval
    ) async -> SynologyCertificateProbe? {
        let delegate = SynologyProbeTrustDelegate()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: endpoint.appendingPathComponent("webapi/query.cgi"))
        request.timeoutInterval = timeout
        _ = try? await session.data(for: request)
        guard let fingerprint = delegate.leafSHA256 else { return nil }
        return SynologyCertificateProbe(endpoint: endpoint, leafSHA256: fingerprint)
    }
}

/// Records the presented leaf fingerprint and accepts ANY server trust. Used
/// exclusively by the read-only TOFU probe above — never by sessions that
/// carry credentials or file data, which stay pinned via
/// `SynologyPinnedTrustDelegate`.
private final class SynologyProbeTrustDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private(set) var leafSHA256: String?

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        leafSHA256 = PinnedTrustEvaluator.leafFingerprintSHA256(trust: trust)
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

class SynologyPinnedTrustDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let downloadLock = NSLock()
    private var downloads: [ObjectIdentifier: SynologyDownloadDelegate] = [:]

    fileprivate func register(task: URLSessionDownloadTask, download: SynologyDownloadDelegate) {
        downloadLock.withLock { downloads[ObjectIdentifier(task)] = download }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let handler = downloadLock.withLock { downloads[ObjectIdentifier(downloadTask)] }
        handler?.urlSession(session, downloadTask: downloadTask, didWriteData: bytesWritten,
            totalBytesWritten: totalBytesWritten, totalBytesExpectedToWrite: totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let handler = downloadLock.withLock { downloads[ObjectIdentifier(downloadTask)] }
        handler?.urlSession(session, downloadTask: downloadTask, didFinishDownloadingTo: location)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let handler = downloadLock.withLock { downloads.removeValue(forKey: ObjectIdentifier(task)) }
        handler?.urlSession(session, task: task, didCompleteWithError: error)
    }

    private let pinnedSHA256: String
    private let trustedServerName: String?
    private let pinProvider: (@Sendable () -> String?)?

    init(pinnedSHA256: String, trustedServerName: String?, pinProvider: (@Sendable () -> String?)? = nil) {
        self.pinnedSHA256 = pinnedSHA256.lowercased()
        self.trustedServerName = trustedServerName
        self.pinProvider = pinProvider
    }

    func acceptsServerTrust(_ trust: SecTrust) -> Bool {
        PinnedTrustEvaluator.accepts(serverTrust: trust,
            pinnedSHA256: pinProvider?() ?? pinnedSHA256, trustedServerName: trustedServerName)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard acceptsServerTrust(trust) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

private final class SynologyUploadDelegate: SynologyPinnedTrustDelegate, @unchecked Sendable {
    private let prefixBytes: Int64
    private let contentBytes: Int64
    private let progressHandler: (@Sendable (Int64, Int64) -> Void)?

    init(
        pinnedSHA256: String,
        trustedServerName: String?,
        prefixBytes: Int64,
        contentBytes: Int64,
        progressHandler: (@Sendable (Int64, Int64) -> Void)?
    ) {
        self.prefixBytes = prefixBytes
        self.contentBytes = contentBytes
        self.progressHandler = progressHandler
        super.init(pinnedSHA256: pinnedSHA256, trustedServerName: trustedServerName)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let uploaded = min(max(totalBytesSent - prefixBytes, 0), contentBytes)
        progressHandler?(uploaded, contentBytes)
    }
}

private final class SynologyStreamingUploadDelegate: SynologyPinnedTrustDelegate, @unchecked Sendable {
    private let producerLock = NSLock()
    private var producers: [MultipartBodyProducer] = []
    private let prefix: Data
    private let contents: URL
    private let suffix: Data
    private let contentBytes: Int64
    private let progressHandler: (@Sendable (Int64, Int64) -> Void)?

    init(
        pinnedSHA256: String,
        trustedServerName: String?,
        prefix: Data,
        contents: URL,
        suffix: Data,
        contentBytes: Int64,
        progressHandler: (@Sendable (Int64, Int64) -> Void)?
    ) {
        self.prefix = prefix
        self.contents = contents
        self.suffix = suffix
        self.contentBytes = contentBytes
        self.progressHandler = progressHandler
        super.init(pinnedSHA256: pinnedSHA256, trustedServerName: trustedServerName)
    }

    func makeBodyStream() -> InputStream {
        let producer = MultipartBodyProducer(prefix: prefix, contents: contents, suffix: suffix)
        producerLock.lock()
        let previous = producers
        producers = [producer]
        producerLock.unlock()
        previous.forEach { $0.cancel() }
        producer.start()
        return producer.input
    }

    func cancelBodyStreams() {
        producerLock.lock()
        let active = producers
        producers = []
        producerLock.unlock()
        active.forEach { $0.cancel() }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        needNewBodyStream completionHandler: @escaping (InputStream?) -> Void
    ) {
        completionHandler(makeBodyStream())
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let uploaded = min(max(totalBytesSent - Int64(prefix.count), 0), contentBytes)
        progressHandler?(uploaded, contentBytes)
    }
}

enum MultipartBodyInputStream {
    static func make(prefix: Data, contents: URL, suffix: Data) -> InputStream {
        let producer = MultipartBodyProducer(prefix: prefix, contents: contents, suffix: suffix)
        producer.start()
        return producer.input
    }
}

/// Owns the bounded pipe for one upload attempt. A cancelled consumer must not
/// leave its writer retrying forever against a full or closed pipe.
final class MultipartBodyProducer: @unchecked Sendable {
    let input: InputStream
    private let output: OutputStream
    private let prefix: Data
    private let contents: URL
    private let suffix: Data
    private let lock = NSLock()
    private var cancelled = false
    private var finished = false
    private var started = false

    var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }

    init(prefix: Data, contents: URL, suffix: Data) {
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 64 * 1_024, inputStream: &input, outputStream: &output)
        self.input = input ?? InputStream(data: Data())
        self.output = output ?? OutputStream.toMemory()
        self.prefix = prefix
        self.contents = contents
        self.suffix = suffix
    }

    func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [self] in
            output.open()
            defer {
                output.close()
                lock.lock(); finished = true; lock.unlock()
            }
            do {
                try write(prefix)
                let source = try FileHandle(forReadingFrom: contents)
                defer { try? source.close() }
                while try autoreleasepool(invoking: {
                    try checkCancellation()
                    let chunk = try source.read(upToCount: 256 * 1_024) ?? Data()
                    if chunk.isEmpty { return false }
                    try write(chunk)
                    return true
                }) {}
                try write(suffix)
            } catch {
                // Closing the output makes a truncated body fail Content-Length
                // validation at the HTTP layer; it can never become a success.
            }
        }
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        input.close()
    }

    private func checkCancellation() throws {
        lock.lock(); let stop = cancelled; lock.unlock()
        if stop { throw CancellationError() }
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0
            while offset < data.count {
                try checkCancellation()
                let written = output.write(base.advanced(by: offset), maxLength: data.count - offset)
                if written < 0 { throw output.streamError ?? SynologyNASError.invalidResponse }
                if written == 0 {
                    if output.streamStatus == .closed || output.streamStatus == .error || output.streamStatus == .atEnd {
                        throw CancellationError()
                    }
                    Thread.sleep(forTimeInterval: 0.002)
                    continue
                }
                offset += written
            }
        }
    }
}

private final class SynologyDownloadDelegate: SynologyPinnedTrustDelegate, @unchecked Sendable {
    private let destination: URL
    private let expectedBytes: Int64
    private let progressHandler: (@Sendable (Int64, Int64) -> Void)?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var terminalResult: Result<Void, Error>?

    init(
        pinnedSHA256: String,
        trustedServerName: String?,
        destination: URL,
        expectedBytes: Int64,
        progressHandler: (@Sendable (Int64, Int64) -> Void)?
    ) {
        self.destination = destination
        self.expectedBytes = expectedBytes
        self.progressHandler = progressHandler
        super.init(pinnedSHA256: pinnedSHA256, trustedServerName: trustedServerName)
    }

    func start(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if let terminalResult {
            lock.unlock()
            continuation.resume(with: terminalResult)
            return
        }
        self.continuation = continuation
        lock.unlock()
        progressHandler?(0, expectedBytes)
    }

    override func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = expectedBytes > 0 ? expectedBytes : max(totalBytesExpectedToWrite, 0)
        progressHandler?(totalBytesWritten, total)
    }

    override func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        do {
            guard let http = downloadTask.response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                throw SynologyNASError.http(
                    (downloadTask.response as? HTTPURLResponse)?.statusCode ?? -1
                )
            }
            let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            let attachment = http.value(forHTTPHeaderField: "Content-Disposition") ?? ""
            let responseSize = (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
            if contentType.contains("application/json"), attachment.isEmpty, responseSize <= 65_536 {
                let data = try Data(contentsOf: location)
                if let payload = try? JSONDecoder().decode(SynologyAPIResponse.self, from: data),
                   !payload.success, let code = payload.error?.code {
                    throw SynologyNASError.api(code)
                }
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            let size = Int64(
                (try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            )
            progressHandler?(size, expectedBytes > 0 ? expectedBytes : size)
            finish(.success(()))
        } catch {
            finish(.failure(error))
        }
    }

    override func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        // If no file callback arrived, do not leave the continuation pending.
        finish(.failure(error ?? SynologyNASError.invalidResponse))
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard terminalResult == nil else { lock.unlock(); return }
        terminalResult = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        guard let continuation else { return }
        switch result {
        case .success:
            continuation.resume(returning: ())
        case let .failure(error):
            continuation.resume(throwing: error)
        }
    }
}

private struct SynologyAPIHeader: Decodable {
    let success: Bool
    let error: SynologyAPIError?
}

private struct SynologyAPIResponse: Decodable {
    let success: Bool
    let data: SynologyAPIData?
    let error: SynologyAPIError?
}

private struct SynologyAPIData: Decodable {
    let did: String?
    let sid: String?
    let total: Int?
    let offset: Int?
    let files: [SynologyFile]?
    let folders: [SynologyFile]?
    let shares: [SynologyShare]?
    let taskid: String?
    let finished: Bool?
    let md5: String?
    let tasks: [SynologyScheduledTask]?
    let id: Int?
    let name: String?
    let owner: String?
    let type: String?
    let enable: Bool?
    let extra: SynologyScheduledTaskExtra?
}

private struct SynologyScheduledTaskExtra: Decodable {
    let script: String?
}

public struct SynologyVolumeSpace: Equatable, Sendable {
    public let shareName: String
    public let totalBytes: Int64
    public let freeBytes: Int64

    public var usedBytes: Int64 { max(0, totalBytes - freeBytes) }
    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(usedBytes) / Double(totalBytes)))
    }

    public init(shareName: String, totalBytes: Int64, freeBytes: Int64) {
        self.shareName = shareName
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
    }
}

private struct SynologyShare: Decodable {
    let name: String
    let additional: SynologyShareAdditional?
}

private struct SynologyShareAdditional: Decodable {
    let volume_status: SynologyVolumeStatus?
}

private struct SynologyVolumeStatus: Decodable {
    let freespace: Int64?
    let totalspace: Int64?
}

struct SynologyScheduledTask: Decodable {
    let id: Int
    let name: String
    let owner: String
    let type: String
    let enable: Bool
    let can_run: Bool

    func isEligible(account: String) -> Bool {
        name == NASIndexMaintenancePolicy.taskName && owner == account &&
            type == "script" && enable && can_run
    }
}

private struct SynologyAPIError: Decodable {
    let code: Int
}

private struct SynologyFile: Decodable {
    let code: Int?
    let isdir: Bool
    let name: String
    let path: String
    let additional: SynologyFileAdditional?

    private enum CodingKeys: String, CodingKey {
        case code, isdir, name, path, additional
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decodeIfPresent(Int.self, forKey: .code)
        path = try container.decode(String.self, forKey: .path)
        isdir = try container.decodeIfPresent(Bool.self, forKey: .isdir) ?? false
        name = try container.decodeIfPresent(String.self, forKey: .name)
            ?? (path as NSString).lastPathComponent
        additional = try container.decodeIfPresent(
            SynologyFileAdditional.self,
            forKey: .additional
        )
    }
}

private struct SynologyFileAdditional: Decodable {
    let size: Int?
    let time: SynologyFileTime?
    let perm: SynologyFilePermissions?
}

private struct SynologyFilePermissions: Decodable {
    struct ACL: Decodable {
        let append: Bool?
        let del: Bool?
        let exec: Bool?
        let read: Bool?
        let write: Bool?
    }

    let acl: ACL?

    var projected: NASItemPermissions? {
        guard let acl,
              let append = acl.append,
              let del = acl.del,
              let exec = acl.exec,
              let read = acl.read,
              let write = acl.write else { return nil }
        return NASItemPermissions(
            canRead: read, canWrite: write, canDelete: del,
            canAppend: append, canExecute: exec)
    }
}

private struct SynologyFileTime: Decodable {
    let mtime: Int?
    let crtime: Int?
}

public enum SynologyNASError: LocalizedError {
    case configurationUnavailable
    case missingCredential
    case otpRequired(invalidCode: Bool)
    case deviceAuthorizationUnavailable
    case keychain(OSStatus)
    case noReachableEndpoint
    case invalidResponse
    case invalidPath(String)
    case versionConflict(String)
    /// An exact lookup succeeded but found no remote item; this is local
    /// interpretation, not a File Station error response.
    case remoteItemMissing
    case http(Int)
    case api(Int)
    case taskTimedOut
    case indexTaskUnavailable
    case tailscaleAPI(Int)
    /// The local tunnel helper is being rebuilt; the request never left the app.
    case tunnelRestarting

    public var errorDescription: String? {
        switch self {
        case .configurationUnavailable:
            "NAS 配置存储不可用"
        case .missingCredential:
            "NAS 凭据尚未配置"
        case .otpRequired(let invalid):
            invalid ? "验证码错误或已过期，请输入最新验证码" : "NAS 需要两步验证码，请在 NAS 连接设置中重新验证"
        case .deviceAuthorizationUnavailable:
            "NAS 未返回设备授权，无法保持后台同步。请确认 DSM 支持受信任设备后重试。"
        case let .keychain(status):
            "NAS 共享钥匙串访问失败（\(status)）"
        case .noReachableEndpoint:
            "局域网和 Tailscale 均无法连接 NAS"
        case .invalidResponse:
            "NAS 返回了无效响应"
        case let .invalidPath(path):
            "NAS 路径无效：\(path)"
        case let .versionConflict(path):
            "NAS 文件已在其他位置更改：\(path)"
        case .remoteItemMissing:
            "NAS 原路径未找到该文件，等待核对"
        case let .http(status):
            "NAS HTTP 请求失败（\(status)）"
        case let .api(code):
            "NAS File Station 请求失败（\(code)）"
        case .taskTimedOut:
            "NAS 文件操作等待超时"
        case .indexTaskUnavailable:
            "NAS 索引计划任务缺失、停用或配置不匹配"
        case .tailscaleAPI(let status):
            "Tailscale API 请求失败（\(status)）"
        case .tunnelRestarting:
            "NAS 链路正在重建，稍后自动重试"
        }
    }
}

/// Percent-encodes File Station form bodies so `+` stays a plus and is not
/// decoded as a space by DSM's application/x-www-form-urlencoded parser.
public enum SynologyFormEncoding {
    private static let allowedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/"
    )

    public static func encodeComponent(_ string: String) -> String {
        string.addingPercentEncoding(withAllowedCharacters: allowedCharacters) ?? ""
    }

    public static func body(_ values: [String: String]) -> Data {
        Data(
            values.sorted(by: { $0.key < $1.key }).map { key, value in
                encodeComponent(key) + "=" + encodeComponent(value)
            }.joined(separator: "&").utf8
        )
    }
}

/// File Station errors are scoped to the affected item unless they establish
/// a connection/authentication failure. See the official File Station guide.
public enum NASProviderErrorPolicy {
    /// A rebuild catalog can be incomplete even after the system finishes its
    /// traversal. An absent row alone cannot authorize removing a local item.
    public static func missingCatalogItem(rebuildActive: Bool, hasVerifiedTombstone: Bool = false) -> Error {
        if rebuildActive && !hasVerifiedTombstone {
            return NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                           userInfo: [NSLocalizedDescriptionKey: "文件身份正在核对，请稍后重试"])
        }
        return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.noSuchItem.rawValue)
    }

    public static func map(_ error: Error) -> Error {
        let ns = error as NSError
        func fp(_ code: NSFileProviderError.Code) -> NSError {
            NSError(domain: NSFileProviderErrorDomain, code: code.rawValue,
                    userInfo: [NSLocalizedDescriptionKey: error.localizedDescription])
        }
        if error is CancellationError || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) {
            return NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
        }
        if ns.domain == "com.workbuddy.bindrive.FileProvider", ns.code == 2 {
            // A user pause is temporary. cannotSynchronize is a permanent
            // per-item hold, which can survive resume and strand a whole
            // local parent subtree. The resume health path explicitly signals
            // serverUnreachable as resolved; preserve the real pause message.
            return fp(.serverUnreachable)
        }
        if (error as? LocalUploadExecutionIssue) == .remoteParentMissing {
            // A missing folder is not a server-wide outage or proof that this
            // local file should be deleted. Keep the system write retryable.
            return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                userInfo: [NSLocalizedDescriptionKey: "NAS 父目录暂不可用，文件内容已保留，等待路径核对"])
        }
        if ns.domain == NSFileProviderErrorDomain || ns.domain == NSCocoaErrorDomain { return error }
        // Kernel/tsnet waits must not become permanent per-item failures. A
        // quarantined inFlight or a version conflict remains held; only known
        // transient states are retried, without acknowledging the local copy.
        if let service = error as? NASServiceError {
            switch service {
            case .unauthorized: return fp(.notAuthenticated)
            case .retry: return fp(.serverUnreachable)
            case .scope:
                return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.cannotSynchronize.rawValue,
                    userInfo: [NSLocalizedDescriptionKey: "NAS 同步身份已变化，文件已保留，请先完成核对"])
            case .pending:
                return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                    userInfo: [NSLocalizedDescriptionKey: "NAS 正在确认此操作，内容已保留，稍后重试"])
            default: return fp(.cannotSynchronize)
            }
        }
        if let kernel = error as? KernelError, kernel == .busy || kernel == .notReady {
            return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                userInfo: [NSLocalizedDescriptionKey: "同步操作等待就绪，内容已保留，稍后重试"])
        }
        if let fence = error as? SyncWriterFenceError, case .busy = fence {
            return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                userInfo: [NSLocalizedDescriptionKey: "同步写入权正在切换，内容已保留，稍后重试"])
        }
        if let store = error as? MetadataStoreError,
           store.isTransientContention || { if case .operationBusy = store { return true }; return false }() {
            // A writer lock is temporary, not an item-level refusal. Returning
            // cannotSynchronize permanently throttles a perfectly valid upload.
            return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                userInfo: [NSLocalizedDescriptionKey: error.localizedDescription])
        }
        if ns.domain == NSURLErrorDomain {
            if SynologyNASService.isSessionFailure(error) { return fp(.serverUnreachable) }
            switch ns.code {
            case NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                 NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet:
                return fp(.serverUnreachable)
            default: return fp(.cannotSynchronize)
            }
        }
        guard let nas = error as? SynologyNASError else { return fp(.cannotSynchronize) }
        switch nas {
        case .configurationUnavailable, .missingCredential, .keychain, .otpRequired, .deviceAuthorizationUnavailable: return fp(.notAuthenticated)
        case .invalidPath: return fp(.cannotSynchronize)
        // Strict downloads choose versionNoLongerAvailable at their callback.
        // A mutation conflict is an item-level conflict, not a missing version
        // to fetch; -2009 leaves namespace writes in an unsupported retry state.
        case .versionConflict: return fp(.cannotSynchronize)
        case .remoteItemMissing: return fp(.noSuchItem)
        case .noReachableEndpoint, .tunnelRestarting: return fp(.serverUnreachable)
        case .http(let code):
            if code == 401 { return fp(.notAuthenticated) }
            if code == 507 { return fp(.insufficientQuota) }
            if code == 408 || code == 429 || code >= 500 { return fp(.serverUnreachable) }
            return fp(.cannotSynchronize)
        case .api(let code):
            switch code {
            case 106, 107, 119: return fp(.notAuthenticated)
            case 414, 1003, 1004, 1805, 1806: return fp(.filenameCollision)
            case 408: return fp(.noSuchItem)
            case 415, 416: return fp(.insufficientQuota)
            case 402, 410, 421: return fp(.serverUnreachable)
            default: return fp(.cannotSynchronize)
            }
        case .invalidResponse, .taskTimedOut, .indexTaskUnavailable, .tailscaleAPI: return fp(.cannotSynchronize)
        }
    }
}

/// DSM Auth v6: OTP and device IDs are submitted only to the pinned NAS over HTTPS.
public enum SynologyLoginParameters {
    public static func make(account: String, password: String, otp: String?, deviceID: String?, rememberDevice: Bool) -> [String: String] {
        var values = ["api": "SYNO.API.Auth", "version": "6", "method": "login",
                      "account": account, "passwd": password, "session": "BinDriveNAS", "format": "sid"]
        if let otp, !otp.isEmpty {
            values["otp_code"] = otp
            if rememberDevice { values["enable_device_token"] = "yes"; values["device_name"] = "BinDrive Mac" }
        } else if let deviceID, !deviceID.isEmpty {
            values["device_id"] = deviceID; values["device_name"] = "BinDrive Mac"
        }
        return values
    }
}
