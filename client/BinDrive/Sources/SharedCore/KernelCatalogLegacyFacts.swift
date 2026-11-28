import Foundation

/// A dated, transactionally consistent view, not cutover authorization.
/// Opaque metadata retains its exact bytes so a changed legacy intention
/// cannot be mistaken for an already quarantined intention at the same key.
public struct KernelCatalogLegacyFacts: Codable, Equatable, Sendable {
    public struct Lock: Codable, Equatable, Sendable {
        public let itemID, owner: String
        public let ownerPID: Int64
        public init(itemID: String, owner: String, ownerPID: Int64) {
            self.itemID = itemID; self.owner = owner; self.ownerPID = ownerPID
        }
    }
    public let metadata: [String: Data]
    public let locks: [Lock]
    public init(metadata: [String: Data], locks: [Lock]) {
        self.metadata = metadata; self.locks = locks
    }
}
