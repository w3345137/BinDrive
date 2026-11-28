import Foundation
import BinDriveCore

// Opt-in, bounded repair of the application's own catalog. macOS's private
// File Provider database is never edited. Preserve local pending files first.
@main
struct RepairNASIdentity {
    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 5, args[0] == "--restore" else {
            throw NSError(domain: "BinDriveRepair", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Usage: --restore database relativePath expectedCurrentID publishedID"
            ])
        }
        let store = try MetadataStore(databaseURL: URL(fileURLWithPath: args[1]))
        try await store.restorePublishedNASIdentity(relativePath: args[2], expectedCurrentID: args[3], publishedID: args[4])
        print("已恢复原有 File Provider 身份：\(args[2])")
    }
}
