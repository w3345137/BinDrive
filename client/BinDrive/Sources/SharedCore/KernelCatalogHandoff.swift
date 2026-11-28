import Foundation
import CryptoKit

public struct KernelCatalogHandoff: Codable, Equatable, Sendable {
    public let owner: KernelCatalogOwner
    public let migrationID, backupManifestSHA256, obligationsSHA256, catalogFactsSHA256, fenceEpoch: String
    public init(owner: KernelCatalogOwner, migrationID: String, backupManifestSHA256: String,
                obligationsSHA256: String, facts: KernelCatalogLegacyFacts, permit: SyncWriterPermit) throws {
        self.owner = owner; self.migrationID = migrationID; self.backupManifestSHA256 = backupManifestSHA256
        self.obligationsSHA256 = obligationsSHA256; fenceEpoch = permit.state.epoch
        catalogFactsSHA256 = try Self.digest(facts)
        try validate(facts: facts, permit: permit)
    }
    private static func digest(_ facts: KernelCatalogLegacyFacts) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(facts)).map { String(format: "%02x", $0) }.joined()
    }
    func validate(facts: KernelCatalogLegacyFacts, permit: SyncWriterPermit) throws {
        try owner.validate()
        guard permit.state.mode == .kernel, permit.state.epoch == fenceEpoch,
              !migrationID.isEmpty, !migrationID.contains("\0"),
              [backupManifestSHA256, obligationsSHA256].allSatisfy({ value in
                  value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
              }), try Self.digest(facts) == catalogFactsSHA256 else { throw KernelCatalogError.invalidEvidence }
    }
}
