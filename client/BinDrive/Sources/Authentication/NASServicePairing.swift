import Foundation
import Security
import CryptoKit
import BinDriveCore

public struct NASServicePairingProfile: Codable, Equatable, Sendable {
    public let schema: Int
    public let scope, clientID, serviceID, host, serverName: String
    public let port: Int
    public let serverCertificate: Data
    public let clientCertificateSHA256, expiresAt: String
    /// Missing on older profiles means the original self-hosted tsnet tunnel route.
    public let transport: String?
    /// New confined services bind the client to an explicitly paired state epoch.
    public let stateEpoch: String?

    public init(schema: Int, scope: String, clientID: String, serviceID: String, host: String, serverName: String,
                port: Int, serverCertificate: Data, clientCertificateSHA256: String, expiresAt: String, transport: String? = nil,
                stateEpoch: String? = nil) {
        self.schema = schema; self.scope = scope; self.clientID = clientID; self.serviceID = serviceID
        self.host = host; self.serverName = serverName; self.port = port; self.serverCertificate = serverCertificate
        self.clientCertificateSHA256 = clientCertificateSHA256; self.expiresAt = expiresAt; self.transport = transport; self.stateEpoch = stateEpoch
    }

    public func validate(expectedScope: String) throws {
        guard schema == 1, scope == expectedScope, !scope.isEmpty,
              [scope, clientID, serviceID, host, serverName].allSatisfy({
                  !$0.isEmpty && $0.utf8.count <= 256 && !$0.contains(where: { $0.isNewline || $0 == "\0" })
              }), (1...65535).contains(port),
              clientCertificateSHA256.count == 64,
              clientCertificateSHA256.allSatisfy({ "0123456789abcdef".contains($0) }),
              let expiry = ISO8601DateFormatter().date(from: expiresAt), expiry > Date(),
              SecCertificateCreateWithData(nil, serverCertificate as CFData) != nil,
              NASServiceEpochBinding.valid(stateEpoch) else {
            throw NASServiceError.invalidConfiguration
        }
        switch transport ?? "tsnet" {
        case "tsnet": break
        case "lan": _ = try NASServiceDirectRoute.endpoint(host: host, serverName: serverName, port: port)
        default: throw NASServiceError.invalidConfiguration
        }
    }
}

/// Stored only in the device's shared Keychain. Never serialize to preferences,
/// diagnostics, a QR code or the server. The NAS only receives a public cert.
public struct NASServicePairingMaterial: Codable, Equatable, Sendable {
    public let profile: NASServicePairingProfile
    public let identityPKCS12: Data
    public let identityPassphrase: String

    public func identity(expectedScope: String) throws -> SecIdentity {
        try profile.validate(expectedScope: expectedScope)
        // Older systems need a separate reviewed identity import path. Never
        // silently fall back to importing a private key into the login keychain.
        guard #available(macOS 15, *) else { throw NASServiceError.invalidConfiguration }
        var items: CFArray?
        let options: [String: Any] = [kSecImportExportPassphrase as String: identityPassphrase,
                                     kSecImportToMemoryOnly as String: true]
        guard SecPKCS12Import(identityPKCS12 as CFData, options as CFDictionary, &items) == errSecSuccess,
              let entry = (items as? [[String: Any]])?.first,
              let value = entry[kSecImportItemIdentity as String] else { throw NASServiceError.invalidConfiguration }
        let identity = value as! SecIdentity
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate,
              SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map({ String(format: "%02x", $0) }).joined()
                == profile.clientCertificateSHA256 else { throw NASServiceError.invalidConfiguration }
        return identity
    }

    public func client(runtime: BinDriveTunnelRuntime, expectedScope: String) throws -> NASServiceClient {
        guard (profile.transport ?? "tsnet") == "tsnet" else { throw NASServiceError.invalidConfiguration }
        let identity = try identity(expectedScope: expectedScope)
        guard let anchor = SecCertificateCreateWithData(nil, profile.serverCertificate as CFData) else {
            throw NASServiceError.invalidConfiguration
        }
        return try NASServiceClient(tsnetRuntime: runtime, pairedNASHost: profile.host, servicePort: profile.port,
            identity: identity, anchor: anchor, serverDigest: Data(SHA256.hash(data: profile.serverCertificate)), serverName: profile.serverName,
            stateEpoch: profile.stateEpoch)
    }

    /// The route is explicit in the pairing; never silently fall back to a
    /// different address or drop the pinned mutual TLS identity.
    public func routedClient(runtime: BinDriveTunnelRuntime?, expectedScope: String) throws -> NASServiceClient {
        try profile.validate(expectedScope: expectedScope)
        if (profile.transport ?? "tsnet") == "tsnet" {
            guard let runtime else { throw NASServiceError.retry }
            return try client(runtime: runtime, expectedScope: expectedScope)
        }
        guard profile.transport == "lan" else { throw NASServiceError.invalidConfiguration }
        let base = try NASServiceDirectRoute.endpoint(host: profile.host, serverName: profile.serverName, port: profile.port)
        let identity = try identity(expectedScope: expectedScope)
        guard let anchor = SecCertificateCreateWithData(nil, profile.serverCertificate as CFData) else { throw NASServiceError.invalidConfiguration }
        return try NASServiceClient(base: base, identity: identity, anchor: anchor,
            serverDigest: Data(SHA256.hash(data: profile.serverCertificate)), serverName: profile.serverName, stateEpoch: profile.stateEpoch)
    }
}

public enum NASServicePairingStore {
    private static func query(scopeID: String, accessGroup: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.workbuddy.bindrive.nas-sync-pairing-v1",
         kSecAttrAccount as String: scopeID, kSecAttrAccessGroup as String: accessGroup,
         kSecUseDataProtectionKeychain as String: true]
    }

    public static func load(scopeID: String, accessGroup: String = BinDrivePaths.keychainAccessGroupIdentifier) throws -> NASServicePairingMaterial? {
        var q = query(scopeID: scopeID, accessGroup: accessGroup)
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw SynologyNASError.keychain(status) }
        let material = try JSONDecoder().decode(NASServicePairingMaterial.self, from: data)
        try material.profile.validate(expectedScope: scopeID)
        return material
    }

    /// First pairing is explicit. Repeating the exact material is idempotent;
    /// replacement requires a future verified rotation, never silent overwrite.
    public static func install(_ material: NASServicePairingMaterial, expectedScope: String,
                               accessGroup: String = BinDrivePaths.keychainAccessGroupIdentifier) throws {
        _ = try material.identity(expectedScope: expectedScope)
        var q = query(scopeID: expectedScope, accessGroup: accessGroup)
        q[kSecValueData as String] = try JSONEncoder().encode(material)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        if status == errSecDuplicateItem {
            guard try load(scopeID: expectedScope, accessGroup: accessGroup) == material else { throw NASServiceError.conflict }
        } else if status != errSecSuccess { throw SynologyNASError.keychain(status) }
    }

    /// Explicit, paused-only replacement used when the NAS route changes.
    /// Callers must validate the new material before removing the old pin.
    public static func remove(scopeID: String, accessGroup: String = BinDrivePaths.keychainAccessGroupIdentifier) throws {
        let status = SecItemDelete(query(scopeID: scopeID, accessGroup: accessGroup) as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound { throw SynologyNASError.keychain(status) }
    }
}

public struct NASServiceHealth: Decodable, Equatable, Sendable {
    public let protocolVersion: Int
    public let serviceID, scope: String
    public let writeEnabled: Bool
    public let capabilities: [String]
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol", serviceID = "service_id", scope, writeEnabled = "write_enabled", capabilities
    }
}

/// One paired transport per scope/route in a process. Finder callbacks must
/// share the actual HTTP request budget, including HTTP/2 multiplexed requests.
actor NASServiceConnectionPool {
    static let shared = NASServiceConnectionPool()
    private struct Entry {
        let material: NASServicePairingMaterial
        let endpoint: URL
        let client: NASServiceClient
    }
    private var entries: [String:Entry] = [:]
    func client(material: NASServicePairingMaterial, runtime: BinDriveTunnelRuntime?, expectedScope: String) throws -> NASServiceClient {
        try material.profile.validate(expectedScope: expectedScope)
        let endpoint: URL
        if material.profile.transport == "lan" {
            endpoint = try NASServiceDirectRoute.endpoint(host: material.profile.host, serverName: material.profile.serverName, port: material.profile.port)
        } else {
            guard let runtime else { throw NASServiceError.retry }
            endpoint = try NASServiceRelayRoute.endpoint(runtime: runtime, pairedNASHost: material.profile.host, servicePort: material.profile.port)
        }
        if let entry = entries[expectedScope], entry.material == material, entry.endpoint == endpoint { return entry.client }
        let client = try material.routedClient(runtime: runtime, expectedScope: expectedScope)
        if entries.count >= 2, entries[expectedScope] == nil, let oldest = entries.keys.sorted().first { entries.removeValue(forKey: oldest) }
        entries[expectedScope] = Entry(material:material,endpoint:endpoint,client:client)
        return client
    }
}
