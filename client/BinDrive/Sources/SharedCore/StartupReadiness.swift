import Foundation

/// A process-specific handshake written only after the installed menu-bar app
/// has attached and rendered its user entry point. The updater uses this in
/// addition to File Provider checks before committing an installation.
public struct StartupReadiness: Codable, Equatable, Sendable {
    public let schema: Int
    public let processIdentifier: Int32
    public let build: String
    public let checkedAt: Date
    public let statusItemAttached: Bool
    public let imageHasVisiblePixels: Bool
    public let mainItemVisible: Bool
    public let boundaryReady: Bool
    public let actionConfigured: Bool

    public init(
        processIdentifier: Int32,
        build: String,
        checkedAt: Date = Date(),
        statusItemAttached: Bool,
        imageHasVisiblePixels: Bool,
        mainItemVisible: Bool,
        boundaryReady: Bool,
        actionConfigured: Bool = true
    ) {
        self.schema = 1
        self.processIdentifier = processIdentifier
        self.build = build
        self.checkedAt = checkedAt
        self.statusItemAttached = statusItemAttached
        self.imageHasVisiblePixels = imageHasVisiblePixels
        self.mainItemVisible = mainItemVisible
        self.boundaryReady = boundaryReady
        self.actionConfigured = actionConfigured
    }

    public var isReady: Bool {
        statusItemAttached && imageHasVisiblePixels && mainItemVisible && boundaryReady && actionConfigured
    }
}

public enum StartupReadinessStore {
    public static func load(fileManager: FileManager = .default) -> StartupReadiness? {
        guard let url = try? BinDrivePaths.startupReadinessURL(fileManager: fileManager),
              let data = fileManager.contents(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(StartupReadiness.self, from: data)
    }

    public static func save(_ readiness: StartupReadiness, fileManager: FileManager = .default) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(readiness).write(
            to: BinDrivePaths.startupReadinessURL(fileManager: fileManager),
            options: .atomic
        )
    }

    public static func clear(fileManager: FileManager = .default) throws {
        let url = try BinDrivePaths.startupReadinessURL(fileManager: fileManager)
        guard fileManager.fileExists(atPath: url.path) else { return }
        try fileManager.removeItem(at: url)
    }
}
