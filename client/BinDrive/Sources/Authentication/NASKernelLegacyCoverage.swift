import Foundation
import BinDriveCore
import BinDriveSyncKernel

public enum NASKernelLegacyCoverage {
    /// Explicit handoff only, after the external shutdown and journal check.
    /// The kernel permit prevents the old cooperating engine from restarting.
    /// MetadataStore rechecks the exact facts atomically with owner publication.
    public static func activate(facts: KernelCatalogLegacyFacts, ledger: SyncKernelStore,
                                catalog: MetadataStore, rootIdentity: String,
                                permit: SyncWriterPermit) async throws {
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        try await verify(facts, ledger: ledger, owner: owner, rootIdentity: rootIdentity)
        guard let migration = try await ledger.legacyMigration() else { throw KernelError.notReady }
        let handoff = try KernelCatalogHandoff(owner: owner, migrationID: migration.id,
            backupManifestSHA256: migration.backupManifestSHA256, obligationsSHA256: migration.obligationsSHA256,
            facts: facts, permit: permit)
        try await catalog.activateQuarantinedKernelCatalog(handoff, facts: facts, permit: permit)
    }
    /// Proves coverage of this exact catalog observation by the sealed ledger.
    /// This alone does not prove the upload journal is unchanged, the old
    /// binaries have exited, or remote requests have drained; no activation.
    public static func verify(_ facts: KernelCatalogLegacyFacts, ledger: SyncKernelStore,
                              owner: KernelCatalogOwner, rootIdentity: String) async throws {
        guard owner.scopeID == (await ledger.scopeID), owner.domainID == (await ledger.domainID),
              owner.ledgerID == (await ledger.ledgerID), try await ledger.legacyMigrationSealed(),
              let migration = try await ledger.legacyMigration(), migration.rootIdentity == rootIdentity else { throw KernelError.wrongScope }
        for (key, bytes) in facts.metadata {
            let source: String
            if key.hasPrefix("namespace-operation:") { source = "namespace-operation" }
            else if key.hasPrefix("file-generation-v1:") || key.hasPrefix("file-generation-archive-v1:") { source = "file-generation" }
            else { throw KernelError.notReady } // Content replacement needs explicit body coverage.
            guard let obligation = try await ledger.legacyObligation(key), obligation.source == source,
                  obligation.originalPayload == bytes else { throw KernelError.conflict }
        }
        guard Set(facts.locks.map(\.itemID)).count == facts.locks.count else { throw KernelError.invalidInput }
        for lock in facts.locks {
            guard let obligation = try await ledger.legacyObligation("legacy-lock:" + lock.itemID),
                  obligation.source == "legacy-lock",
                  try JSONDecoder().decode(KernelCatalogLegacyFacts.Lock.self, from: obligation.originalPayload) == lock else { throw KernelError.conflict }
        }
    }
}
