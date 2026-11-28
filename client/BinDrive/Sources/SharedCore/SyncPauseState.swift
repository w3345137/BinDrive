import Foundation

public enum SyncPauseState {
    private static let key = "nas-sync-paused-v1"
    private static let licenseKey = "nas-license-paused-v1"
    private static let configurationChangeKey = "nas-configuration-changing-v1"
    /// Incident guard: prior releases could classify an access error as
    /// excludedFromSync, which may generate provider delete callbacks. Keep
    /// those callbacks pending until the exclusion recovery is audited.
    public static var legacyExclusionDeleteHold: Bool {
        guard let defaults = UserDefaults(suiteName: BinDrivePaths.applicationGroupIdentifier) else { return true }
        return defaults.bool(forKey: "nas-legacy-exclusion-delete-hold-v1")
    }

    public static var isPaused: Bool {
        let defaults = UserDefaults(suiteName: BinDrivePaths.applicationGroupIdentifier)
        return defaults?.bool(forKey: key) == true
            || defaults?.bool(forKey: licenseKey) == true
            || defaults?.bool(forKey: configurationChangeKey) == true
    }

    public static var isUserPaused: Bool {
        UserDefaults(suiteName: BinDrivePaths.applicationGroupIdentifier)?.bool(forKey: key) == true
    }

    public static var isLicensePaused: Bool {
        UserDefaults(suiteName: BinDrivePaths.applicationGroupIdentifier)?.bool(forKey: licenseKey) == true
    }

    /// User pause stops synchronization writes, not an explicit Finder read.
    /// Licence and configuration transitions still gate reads independently.
    public static var isReadRestricted: Bool {
        guard let defaults = UserDefaults(suiteName: BinDrivePaths.applicationGroupIdentifier) else { return true }
        return defaults.bool(forKey: licenseKey) || defaults.bool(forKey: configurationChangeKey)
    }

    public static func setPaused(_ paused: Bool) {
        UserDefaults(suiteName: BinDrivePaths.applicationGroupIdentifier)?.set(paused, forKey: key)
    }

    public static func setLicensePaused(_ paused: Bool) {
        UserDefaults(suiteName: BinDrivePaths.applicationGroupIdentifier)?.set(paused, forKey: licenseKey)
    }

    #if APP_STORE
    /// The Mac App Store purchase grants access to this target. No website
    /// licence or trial code is compiled into the store framework.
    @discardableResult
    public static func refreshLicenseAccess() -> Bool {
        applyLicenseAccess(true)
    }
    #else
    /// Re-evaluate the signed Mac entitlement in the process that is about to
    /// touch the NAS. The File Provider extension can outlive the menu-bar app,
    /// so a pause bit written only by the app is not an authorization boundary.
    /// This method keeps the shared pause reason in sync while preserving the
    /// user's independent pause preference.
    @discardableResult
    public static func refreshLicenseAccess(
        now: Date = Date(),
        gate: LicenseGate = .shared
    ) -> Bool {
        let allowed = gate.currentStatus(now: now).hasAccess
        return applyLicenseAccess(allowed)
    }
    #endif

    /// Apply an entitlement decision without modifying the user's own pause
    /// choice. The app and extension use this same state transition.
    @discardableResult
    public static func applyLicenseAccess(_ allowed: Bool) -> Bool {
        setLicensePaused(!allowed)
        return allowed
    }

    public static func setConfigurationChanging(_ changing: Bool) {
        UserDefaults(suiteName: BinDrivePaths.applicationGroupIdentifier)?.set(changing, forKey: configurationChangeKey)
    }
}

/// Narrow, expiring authority for a verified OS database-loss incident.
/// Never follows a new scope, domain database, or moved/replaced local root.
public struct SystemImportRecoveryPermit: Codable, Sendable {
    public let scope, domain, backingStoreIdentity, rootIdentity: String
    public let expiresAt: Double
    public init(scope: String, domain: String, backingStoreIdentity: String, rootIdentity: String, expiresAt: Double) {
        self.scope = scope; self.domain = domain; self.backingStoreIdentity = backingStoreIdentity
        self.rootIdentity = rootIdentity; self.expiresAt = expiresAt
    }
    public func allows(scope: String, domain: String, backingStoreIdentity: Data?, rootIdentity: String,
                       now: Double = Date().timeIntervalSince1970) -> Bool {
        guard let backingStoreIdentity, !backingStoreIdentity.isEmpty else { return false }
        return !scope.isEmpty && !rootIdentity.isEmpty && self.scope == scope && self.domain == domain
            && self.backingStoreIdentity == backingStoreIdentity.base64EncodedString()
            && self.rootIdentity == rootIdentity && now < expiresAt && expiresAt <= now + 86_400
    }
}
