import Foundation
import BinDriveCore

// Re-publish existing application-catalog records by explicit identity.
// Does not change identities, local files, NAS files or system databases.
@main
struct RepublishNASMetadata {
    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count >= 2 else {
            throw NSError(domain: "BinDriveMetadata", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Usage: database itemID [itemID ...]"
            ])
        }
        let store = try MetadataStore(databaseURL: URL(fileURLWithPath: args[0]))
        let count = try await store.recordRemoteChangeIDs(Array(args.dropFirst()))
        print("Republished existing records: \(count)")
    }
}
