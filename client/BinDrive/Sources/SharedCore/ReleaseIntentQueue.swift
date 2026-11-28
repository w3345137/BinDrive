import Foundation

/// A release request written by a Finder Quick Action. The app imports these
/// files into the SQLite release queue so the Quick Action never contends with
/// the menu app or File Provider for the database writer lock.
public struct PendingReleaseIntent: Codable, Sendable, Equatable {
    public let itemID: String
    public let relativePath: String
    public let createdAt: Date

    public init(itemID: String, relativePath: String, createdAt: Date = Date()) {
        self.itemID = itemID
        self.relativePath = relativePath
        self.createdAt = createdAt
    }
}

public enum ReleaseIntentQueue {
    public static func enqueue(
        _ intent: PendingReleaseIntent,
        directory: URL? = nil
    ) throws -> URL {
        let directory = try directory ?? BinDrivePaths.releaseIntentDirectoryURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(UUID().uuidString + ".json")
        let data = try JSONEncoder().encode(intent)
        try data.write(to: url, options: .atomic)
        return url
    }

    /// Malformed files are returned separately so the app can retire them
    /// instead of retrying a poison intent forever.
    public static func pending(
        directory: URL? = nil
    ) throws -> (intents: [(url: URL, intent: PendingReleaseIntent)], malformed: [URL]) {
        let directory = try directory ?? BinDrivePaths.releaseIntentDirectoryURL()
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return ([], [])
        }
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        .filter { $0.pathExtension.lowercased() == "json" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var intents: [(url: URL, intent: PendingReleaseIntent)] = []
        var malformed: [URL] = []
        for url in urls {
            do {
                let data = try Data(contentsOf: url)
                intents.append((url, try JSONDecoder().decode(PendingReleaseIntent.self, from: data)))
            } catch {
                malformed.append(url)
            }
        }
        return (intents, malformed)
    }

    public static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
