#if !APP_STORE
import CryptoKit
import Foundation
import Security

public enum BinDriveLicenseConstants {
    public static let isFreeDistribution = true
    public static let trialDays = 15
    public static let annualPriceCNY = 20
    public static let productIdentifier = "bindrive-macos"
    public static let purchaseURL = URL(string: "https://github.com/w3345137/BinDrive")!
    public static let publicKeyBase64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
}

public struct LicenseEntitlementPayload: Codable, Equatable, Sendable {
    public let schema: Int
    public let product: String
    public let licenseID: String
    public let issuedAt: TimeInterval
    public let expiresAt: TimeInterval
    public let maxDevices: Int

    public init(
        schema: Int = 1,
        product: String = BinDriveLicenseConstants.productIdentifier,
        licenseID: String,
        issuedAt: TimeInterval,
        expiresAt: TimeInterval,
        maxDevices: Int = 3
    ) {
        self.schema = schema
        self.product = product
        self.licenseID = licenseID
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.maxDevices = maxDevices
    }
}
public struct LicenseRecord: Codable, Equatable, Sendable {
    public let schema: Int
    public let installationID: String
    public var trialStartedAt: TimeInterval
    public var latestObservedAt: TimeInterval
    public var entitlementToken: String?

    public init(
        schema: Int = 1,
        installationID: String = UUID().uuidString,
        trialStartedAt: TimeInterval,
        latestObservedAt: TimeInterval,
        entitlementToken: String? = nil
    ) {
        self.schema = schema
        self.installationID = installationID
        self.trialStartedAt = trialStartedAt
        self.latestObservedAt = latestObservedAt
        self.entitlementToken = entitlementToken
    }
}

public enum LicenseAccessKind: String, Codable, Sendable {
    case free
    case trial
    case licensed
    case expired
    case unavailable
}

public struct LicenseAccessStatus: Equatable, Sendable {
    public let kind: LicenseAccessKind
    public let expiresAt: Date?
    public let installationID: String?
    public let licenseID: String?
    public let reason: String?

    public init(
        kind: LicenseAccessKind,
        expiresAt: Date?,
        installationID: String?,
        licenseID: String? = nil,
        reason: String?
    ) {
        self.kind = kind
        self.expiresAt = expiresAt
        self.installationID = installationID
        self.licenseID = licenseID
        self.reason = reason
    }

    public var hasAccess: Bool { kind == .free || kind == .trial || kind == .licensed }

    public var remainingDays: Int {
        guard let expiresAt else { return 0 }
        return max(0, Int(ceil(expiresAt.timeIntervalSinceNow / 86_400)))
    }
}

public enum LicenseTokenError: LocalizedError, Equatable {
    case malformed
    case invalidSignature
    case wrongProduct
    case expired

    public var errorDescription: String? {
        switch self {
        case .malformed: "授权码格式不正确"
        case .invalidSignature: "授权码签名无效"
        case .wrongProduct: "授权码不适用于 BinDrive"
        case .expired: "授权码已经到期"
        }
    }
}

public enum LicenseTokenCodec {
    public static func verify(
        _ token: String,
        publicKeyRaw: Data,
        now: Date = Date()
    ) throws -> LicenseEntitlementPayload {
        let parts = token.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
        guard parts.count == 2,
              let payloadData = decodeBase64URL(String(parts[0])),
              let signature = decodeBase64URL(String(parts[1])),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyRaw),
              key.isValidSignature(signature, for: payloadData),
              let payload = try? JSONDecoder().decode(LicenseEntitlementPayload.self, from: payloadData),
              payload.schema == 1
        else {
            if parts.count == 2 { throw LicenseTokenError.invalidSignature }
            throw LicenseTokenError.malformed
        }
        guard payload.product == BinDriveLicenseConstants.productIdentifier else {
            throw LicenseTokenError.wrongProduct
        }
        guard payload.expiresAt > now.timeIntervalSince1970 else {
            throw LicenseTokenError.expired
        }
        return payload
    }

    public static func sign(
        _ payload: LicenseEntitlementPayload,
        privateKeyRaw: Data
    ) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payloadData = try encoder.encode(payload)
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyRaw)
        let signature = try key.signature(for: payloadData)
        return encodeBase64URL(payloadData) + "." + encodeBase64URL(signature)
    }

    private static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decodeBase64URL(_ value: String) -> Data? {
        var base64 = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}

public enum LicensePolicy {
    public static let clockRollbackTolerance: TimeInterval = 6 * 60 * 60

    public static func evaluate(
        record: LicenseRecord,
        now: Date,
        publicKeyRaw: Data
    ) -> LicenseAccessStatus {
        let timestamp = now.timeIntervalSince1970
        if timestamp + clockRollbackTolerance < record.latestObservedAt {
            return LicenseAccessStatus(
                kind: .expired,
                expiresAt: nil,
                installationID: record.installationID,
                reason: "系统时间明显回退，请校正时间后重试"
            )
        }
        if let token = record.entitlementToken,
           let payload = try? LicenseTokenCodec.verify(token, publicKeyRaw: publicKeyRaw, now: now) {
            return LicenseAccessStatus(
                kind: .licensed,
                expiresAt: Date(timeIntervalSince1970: payload.expiresAt),
                installationID: record.installationID,
                licenseID: payload.licenseID,
                reason: nil
            )
        }
        let trialEnd = record.trialStartedAt + TimeInterval(BinDriveLicenseConstants.trialDays * 86_400)
        if timestamp < trialEnd {
            return LicenseAccessStatus(
                kind: .trial,
                expiresAt: Date(timeIntervalSince1970: trialEnd),
                installationID: record.installationID,
                reason: nil
            )
        }
        return LicenseAccessStatus(
            kind: .expired,
            expiresAt: Date(timeIntervalSince1970: trialEnd),
            installationID: record.installationID,
            reason: "15 天试用期已结束"
        )
    }
}

public final class LicenseGate: @unchecked Sendable {
    public static let shared = LicenseGate()

    private let lock = NSLock()
    private let service = "com.workbuddy.bindrive.license"
    private let account = "entitlement-v1"
    private let publicKeyRaw: Data
    private var cached: (status: LicenseAccessStatus, checkedAt: Date)?

    public init(publicKeyRaw: Data? = Data(base64Encoded: BinDriveLicenseConstants.publicKeyBase64)) {
        self.publicKeyRaw = publicKeyRaw ?? Data()
    }

    public func currentStatus(now: Date = Date(), refresh: Bool = false) -> LicenseAccessStatus {
        // App and File Provider bypass legacy trial records and keychain access.
        if BinDriveLicenseConstants.isFreeDistribution {
            return LicenseAccessStatus(kind: .free, expiresAt: nil, installationID: nil, reason: nil)
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return LicenseAccessStatus(kind: .licensed, expiresAt: nil, installationID: "tests", reason: nil)
        }
        #endif
        lock.lock()
        defer { lock.unlock() }
        if !refresh, let cached, Self.canUseCachedStatus(cached, now: now) {
            return cached.status
        }
        do {
            var record = try loadOrCreateRecord(now: now)
            let status = LicensePolicy.evaluate(record: record, now: now, publicKeyRaw: publicKeyRaw)
            if now.timeIntervalSince1970 > record.latestObservedAt + 6 * 60 * 60 {
                record.latestObservedAt = now.timeIntervalSince1970
                try save(record)
            }
            cached = (status, now)
            return status
        } catch {
            let status = LicenseAccessStatus(
                kind: .unavailable,
                expiresAt: nil,
                installationID: nil,
                reason: "无法读取本机授权：\(error.localizedDescription)"
            )
            cached = (status, now)
            return status
        }
    }

    /// An authorization cache must not extend a trial or paid term past its
    /// signed expiry. A clock moving backwards also needs a fresh policy
    /// evaluation instead of keeping a previously allowed result indefinitely.
    static func canUseCachedStatus(
        _ cached: (status: LicenseAccessStatus, checkedAt: Date),
        now: Date
    ) -> Bool {
        let age = now.timeIntervalSince(cached.checkedAt)
        guard age >= 0, age < 60 else { return false }
        if cached.status.hasAccess, let expiresAt = cached.status.expiresAt {
            return now < expiresAt
        }
        return true
    }

    @discardableResult
    public func activate(token: String, now: Date = Date()) throws -> LicenseAccessStatus {
        lock.lock()
        defer { lock.unlock() }
        _ = try LicenseTokenCodec.verify(token, publicKeyRaw: publicKeyRaw, now: now)
        var record = try loadOrCreateRecord(now: now)
        record.entitlementToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        record.latestObservedAt = max(record.latestObservedAt, now.timeIntervalSince1970)
        try save(record)
        let status = LicensePolicy.evaluate(record: record, now: now, publicKeyRaw: publicKeyRaw)
        cached = (status, now)
        return status
    }

    private func loadOrCreateRecord(now: Date) throws -> LicenseRecord {
        if let data = try readKeychainItem() {
            return try JSONDecoder().decode(LicenseRecord.self, from: data)
        }
        let timestamp = now.timeIntervalSince1970
        let record = LicenseRecord(trialStartedAt: timestamp, latestObservedAt: timestamp)
        do {
            try save(record, addOnly: true)
            return record
        } catch let error as NSError where error.code == Int(errSecDuplicateItem) {
            guard let data = try readKeychainItem() else { throw error }
            return try JSONDecoder().decode(LicenseRecord.self, from: data)
        }
    }

    private func keychainBaseQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        #if !DEBUG
        query[kSecAttrAccessGroup as String] = BinDrivePaths.keychainAccessGroupIdentifier
        #endif
        return query
    }

    private func readKeychainItem() throws -> Data? {
        var query = keychainBaseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return data
    }

    private func save(_ record: LicenseRecord, addOnly: Bool = false) throws {
        let data = try JSONEncoder().encode(record)
        let base = keychainBaseQuery()
        let status: OSStatus
        if addOnly {
            var item = base
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
        } else {
            status = SecItemUpdate(
                base as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            )
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
#endif
