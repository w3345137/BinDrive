import Foundation

public struct FolderPolicyRecord: Codable, Equatable, Sendable {
    public let path: String
    public let pathKey: String
    public let desiredAvailability: AvailabilityPolicy
    public let remoteID: String?
    public let migrationStatus: String?

    enum CodingKeys: String, CodingKey {
        case path
        case pathKey = "path_key"
        case desiredAvailability = "desired_availability"
        case remoteID = "remote_id"
        case migrationStatus = "migration_status"
    }

    public init(
        path: String,
        pathKey: String,
        desiredAvailability: AvailabilityPolicy,
        remoteID: String? = nil,
        migrationStatus: String? = nil
    ) {
        self.path = path
        self.pathKey = pathKey
        self.desiredAvailability = desiredAvailability
        self.remoteID = remoteID
        self.migrationStatus = migrationStatus
    }
}

public struct MigrationPolicyDocument: Codable, Equatable, Sendable {
    public let folders: [FolderPolicyRecord]

    public init(folders: [FolderPolicyRecord]) {
        self.folders = folders
    }

    public static func load(from url: URL) throws -> MigrationPolicyDocument {
        try JSONDecoder().decode(MigrationPolicyDocument.self, from: Data(contentsOf: url))
    }
}

public struct MigrationPolicyStore: Sendable {
    private let policiesByPathKey: [String: AvailabilityPolicy]
    private let policiesByRemoteID: [String: AvailabilityPolicy]
    private let exactFilePoliciesByPathKey: [String: AvailabilityPolicy]
    private let exactFilePoliciesByRemoteID: [String: AvailabilityPolicy]

    public init(
        document: MigrationPolicyDocument,
        fileExceptions: [FolderPolicyRecord] = []
    ) {
        policiesByPathKey = Dictionary(
            uniqueKeysWithValues: document.folders.map { ($0.pathKey, $0.desiredAvailability) }
        )
        policiesByRemoteID = Dictionary(
            uniqueKeysWithValues: document.folders.compactMap { record in
                record.remoteID.map { ($0, record.desiredAvailability) }
            }
        )
        exactFilePoliciesByPathKey = Dictionary(
            uniqueKeysWithValues: fileExceptions.map { ($0.pathKey, $0.desiredAvailability) }
        )
        exactFilePoliciesByRemoteID = Dictionary(
            uniqueKeysWithValues: fileExceptions.compactMap { record in
                record.remoteID.map { ($0, record.desiredAvailability) }
            }
        )
    }

    public func policy(forRelativePath path: String, remoteID: String? = nil) -> AvailabilityPolicy {
        var candidate = Self.normalize(path)
        if let remoteID, let exactFilePolicy = exactFilePoliciesByRemoteID[remoteID] {
            return exactFilePolicy
        }
        if let remoteID, let remotePolicy = policiesByRemoteID[remoteID] {
            return remotePolicy
        }
        if let exactFilePolicy = exactFilePoliciesByPathKey[candidate] {
            return exactFilePolicy
        }
        while !candidate.isEmpty {
            if let policy = policiesByPathKey[candidate] {
                return policy
            }
            guard let separator = candidate.lastIndex(of: "/") else { break }
            candidate = String(candidate[..<separator])
        }
        return policiesByPathKey[candidate] ?? .availableEvictable
    }

    private static func normalize(_ path: String) -> String {
        path
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
    }
}
