import CryptoKit
import XCTest
@testable import BinDriveCore

final class LicenseEntitlementTests: XCTestCase {
    override func tearDown() {
        SyncPauseState.setPaused(false)
        SyncPauseState.setLicensePaused(false)
        SyncPauseState.setConfigurationChanging(false)
        super.tearDown()
    }

    func testFreeReleaseNeverRequiresKeychainOrExpires() {
        let gate = LicenseGate(publicKeyRaw: nil)
        for timestamp: TimeInterval in [0, 1_000_000, 9_000_000_000] {
            let status = gate.currentStatus(now: Date(timeIntervalSince1970: timestamp), refresh: true)
            XCTAssertEqual(status.kind, .free)
            XCTAssertTrue(status.hasAccess)
            XCTAssertNil(status.expiresAt)
            XCTAssertNil(status.installationID)
        }
    }

    func testFreeReleaseClearsLicensePauseButPreservesUserPause() {
        SyncPauseState.setPaused(true)
        SyncPauseState.setLicensePaused(true)
        XCTAssertTrue(SyncPauseState.refreshLicenseAccess(gate: LicenseGate(publicKeyRaw: nil)))
        XCTAssertFalse(SyncPauseState.isLicensePaused)
        XCTAssertTrue(SyncPauseState.isUserPaused)
    }

    func testUserPauseAllowsReadsButLicenseAndConfigurationStillRestrictThem() {
        SyncPauseState.setLicensePaused(false)
        SyncPauseState.setConfigurationChanging(false)
        SyncPauseState.setPaused(true)
        XCTAssertTrue(SyncPauseState.isPaused)
        XCTAssertFalse(SyncPauseState.isReadRestricted)
        SyncPauseState.setLicensePaused(true)
        XCTAssertTrue(SyncPauseState.isReadRestricted)
        SyncPauseState.setLicensePaused(false)
        SyncPauseState.setConfigurationChanging(true)
        XCTAssertTrue(SyncPauseState.isReadRestricted)
        XCTAssertTrue(SyncPauseState.isPaused)
    }

    func testTrialLastsExactlyFifteenDays() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let record = LicenseRecord(
            installationID: "install",
            trialStartedAt: start.timeIntervalSince1970,
            latestObservedAt: start.timeIntervalSince1970
        )
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation

        XCTAssertEqual(
            LicensePolicy.evaluate(
                record: record,
                now: start.addingTimeInterval(15 * 86_400 - 1),
                publicKeyRaw: key
            ).kind,
            .trial
        )
        XCTAssertEqual(
            LicensePolicy.evaluate(
                record: record,
                now: start.addingTimeInterval(15 * 86_400),
                publicKeyRaw: key
            ).kind,
            .expired
        )
    }

    func testValidAnnualEntitlementOverridesExpiredTrial() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let now = Date(timeIntervalSince1970: 2_000_000)
        let payload = LicenseEntitlementPayload(
            licenseID: "license-1",
            issuedAt: now.timeIntervalSince1970 - 100,
            expiresAt: now.timeIntervalSince1970 + 365 * 86_400
        )
        let token = try LicenseTokenCodec.sign(payload, privateKeyRaw: privateKey.rawRepresentation)
        let record = LicenseRecord(
            installationID: "install",
            trialStartedAt: now.timeIntervalSince1970 - 30 * 86_400,
            latestObservedAt: now.timeIntervalSince1970,
            entitlementToken: token
        )

        let status = LicensePolicy.evaluate(
            record: record,
            now: now,
            publicKeyRaw: privateKey.publicKey.rawRepresentation
        )
        XCTAssertEqual(status.kind, .licensed)
        XCTAssertTrue(status.hasAccess)
        XCTAssertEqual(status.licenseID, "license-1")
    }

    func testTamperedEntitlementDoesNotUnlockExpiredTrial() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let now = Date(timeIntervalSince1970: 3_000_000)
        let payload = LicenseEntitlementPayload(
            licenseID: "license-2",
            issuedAt: now.timeIntervalSince1970 - 100,
            expiresAt: now.timeIntervalSince1970 + 365 * 86_400
        )
        var token = try LicenseTokenCodec.sign(payload, privateKeyRaw: privateKey.rawRepresentation)
        token.replaceSubrange(token.startIndex...token.startIndex, with: token.first == "A" ? "B" : "A")
        let record = LicenseRecord(
            installationID: "install",
            trialStartedAt: now.timeIntervalSince1970 - 30 * 86_400,
            latestObservedAt: now.timeIntervalSince1970,
            entitlementToken: token
        )

        XCTAssertEqual(
            LicensePolicy.evaluate(
                record: record,
                now: now,
                publicKeyRaw: privateKey.publicKey.rawRepresentation
            ).kind,
            .expired
        )
    }

    func testLargeClockRollbackBlocksAccess() {
        let now = Date(timeIntervalSince1970: 4_000_000)
        let record = LicenseRecord(
            installationID: "install",
            trialStartedAt: now.timeIntervalSince1970,
            latestObservedAt: now.timeIntervalSince1970 + LicensePolicy.clockRollbackTolerance + 1
        )
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation

        let status = LicensePolicy.evaluate(record: record, now: now, publicKeyRaw: key)
        XCTAssertEqual(status.kind, .expired)
        XCTAssertTrue(status.reason?.contains("时间") == true)
    }

    func testAuthorizationCacheStopsAtTrialOrPaidExpiry() {
        let checkedAt = Date(timeIntervalSince1970: 5_000_000)
        let expiry = checkedAt.addingTimeInterval(20)
        for kind in [LicenseAccessKind.trial, .licensed] {
            let status = LicenseAccessStatus(
                kind: kind, expiresAt: expiry, installationID: "install", reason: nil
            )
            let cached = (status: status, checkedAt: checkedAt)
            XCTAssertTrue(LicenseGate.canUseCachedStatus(cached, now: expiry.addingTimeInterval(-1)))
            XCTAssertFalse(LicenseGate.canUseCachedStatus(cached, now: expiry))
        }
    }

    func testAuthorizationCacheRechecksWhenClockMovesBackwards() {
        let checkedAt = Date(timeIntervalSince1970: 5_000_000)
        let status = LicenseAccessStatus(
            kind: .licensed, expiresAt: checkedAt.addingTimeInterval(100),
            installationID: "install", reason: nil
        )
        XCTAssertFalse(LicenseGate.canUseCachedStatus(
            (status: status, checkedAt: checkedAt), now: checkedAt.addingTimeInterval(-1)
        ))
    }

    func testLicensePauseDoesNotOverwriteUserPausePreference() {
        SyncPauseState.setPaused(true)

        XCTAssertFalse(SyncPauseState.applyLicenseAccess(false))
        XCTAssertTrue(SyncPauseState.isUserPaused)
        XCTAssertTrue(SyncPauseState.isLicensePaused)
        XCTAssertTrue(SyncPauseState.isPaused)

        XCTAssertTrue(SyncPauseState.applyLicenseAccess(true))
        XCTAssertTrue(SyncPauseState.isUserPaused)
        XCTAssertFalse(SyncPauseState.isLicensePaused)
        XCTAssertTrue(SyncPauseState.isPaused)

        SyncPauseState.setPaused(false)
        XCTAssertFalse(SyncPauseState.isPaused)
    }
}
