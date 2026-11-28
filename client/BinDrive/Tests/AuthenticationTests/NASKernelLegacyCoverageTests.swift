import XCTest
import BinDriveCore
import BinDriveSyncKernel
@testable import BinDriveAuth

final class NASKernelLegacyCoverageTests: XCTestCase {
    func testCoverageRejectsChangedMissingAndWrongOwnerEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try SyncKernelStore(url: root.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain", create: true)
        let owner = KernelCatalogOwner(scopeID: "scope", domainID: "domain", ledgerID: await ledger.ledgerID)
        let lock = KernelCatalogLegacyFacts.Lock(itemID: "hashed-lease", owner: "old-process", ownerPID: 42)
        let bytes = Data("original-intention".utf8)
        let values: [KernelLegacyObligation] = [
            .init(key: "namespace-operation:item", source: "namespace-operation", reason: "held", originalPayload: bytes, objectIDs: ["item"], paths: ["source", "destination"]),
            .init(key: "legacy-lock:hashed-lease", source: "legacy-lock", reason: "unmappedCreationLeaseRequiresJoinedShutdown", originalPayload: try JSONEncoder().encode(lock), objectIDs: [lock.itemID], paths: [])
        ]
        try await ledger.beginLegacyMigration(.init(id: "migration", scope: "scope", domain: "domain", rootIdentity: "root", backupManifestSHA256: String(repeating: "a", count: 64), obligationsSHA256: try KernelLegacyObligation.collectionDigest(values), count: values.count))
        try await ledger.stageLegacyObligations(values, migrationID: "migration")
        let facts = KernelCatalogLegacyFacts(metadata: ["namespace-operation:item": bytes], locks: [lock])
        do { try await NASKernelLegacyCoverage.verify(facts, ledger: ledger, owner: owner, rootIdentity: "root"); XCTFail("unsealed") } catch { }
        try await ledger.sealLegacyMigration(migrationID: "migration")
        try await NASKernelLegacyCoverage.verify(facts, ledger: ledger, owner: owner, rootIdentity: "root")
        for changed in [
            KernelCatalogLegacyFacts(metadata: ["namespace-operation:item": Data("new-intention".utf8)], locks: [lock]),
            KernelCatalogLegacyFacts(metadata: ["namespace-operation:new": bytes], locks: [lock]),
            KernelCatalogLegacyFacts(metadata: facts.metadata, locks: [.init(itemID: lock.itemID, owner: "new-owner", ownerPID: 42)]),
            KernelCatalogLegacyFacts(metadata: ["content-replacement:item": bytes], locks: [lock])
        ] {
            do { try await NASKernelLegacyCoverage.verify(changed, ledger: ledger, owner: owner, rootIdentity: "root"); XCTFail("changed evidence accepted") } catch { }
        }
        do { try await NASKernelLegacyCoverage.verify(facts, ledger: ledger, owner: owner, rootIdentity: "other"); XCTFail("wrong root") } catch { }
        let reopened = try SyncKernelStore(url: root.appendingPathComponent("kernel.sqlite"), scopeID: "scope", domainID: "domain")
        try await NASKernelLegacyCoverage.verify(facts, ledger: reopened, owner: owner, rootIdentity: "root")
    }
}
