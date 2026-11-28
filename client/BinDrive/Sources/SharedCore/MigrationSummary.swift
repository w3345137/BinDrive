import Foundation

public struct MigrationSummary: Codable, Equatable, Sendable {
    public let generatedAt: String
    public let remoteItems: Int
    public let matchedItems: Int
    public let remoteOnlyItems: Int
    public let localProtectedFiles: Int
    public let localProtectedBytes: Int64
    public let availableEvictableFolders: Int
    public let cloudOnlyFolders: Int
    public let keepDownloadedFolders: Int

    public init(
        generatedAt: String,
        remoteItems: Int,
        matchedItems: Int,
        remoteOnlyItems: Int,
        localProtectedFiles: Int,
        localProtectedBytes: Int64,
        availableEvictableFolders: Int,
        cloudOnlyFolders: Int,
        keepDownloadedFolders: Int
    ) {
        self.generatedAt = generatedAt
        self.remoteItems = remoteItems
        self.matchedItems = matchedItems
        self.remoteOnlyItems = remoteOnlyItems
        self.localProtectedFiles = localProtectedFiles
        self.localProtectedBytes = localProtectedBytes
        self.availableEvictableFolders = availableEvictableFolders
        self.cloudOnlyFolders = cloudOnlyFolders
        self.keepDownloadedFolders = keepDownloadedFolders
    }

    public static let empty = MigrationSummary(
        generatedAt: "",
        remoteItems: 0,
        matchedItems: 0,
        remoteOnlyItems: 0,
        localProtectedFiles: 0,
        localProtectedBytes: 0,
        availableEvictableFolders: 0,
        cloudOnlyFolders: 0,
        keepDownloadedFolders: 0
    )

    public static func load(from url: URL) throws -> MigrationSummary {
        try JSONDecoder().decode(MigrationSummary.self, from: Data(contentsOf: url))
    }
}

