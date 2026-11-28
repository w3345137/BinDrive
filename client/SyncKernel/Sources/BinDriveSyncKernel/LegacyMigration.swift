import Foundation

/// An immutable obligation, not a replay request or a successful operation.
/// The importer preserves original bytes plus all observed source/destination
/// candidates. Backup verification happens before the importer creates these.
public struct KernelLegacyObligation: Codable, Equatable, Sendable {
    public let key, source, reason: String
    public let originalPayload: Data
    public let objectIDs, paths: [String]
    public init(key: String, source: String, reason: String, originalPayload: Data, objectIDs: [String], paths: [String]) {
        self.key = key; self.source = source; self.reason = reason; self.originalPayload = originalPayload
        self.objectIDs = objectIDs; self.paths = paths
    }
    public func evidenceDigest() throws -> String { try validate(); return try KernelEncoding.digest(self) }
    func validate() throws {
        guard [key, source, reason].allSatisfy(KernelEncoding.validToken), !originalPayload.isEmpty,
              originalPayload.count <= 16 * 1024 * 1024, !paths.isEmpty || !objectIDs.isEmpty,
              objectIDs.allSatisfy(KernelEncoding.validToken), Set(objectIDs).count == objectIDs.count,
              paths.allSatisfy({ !$0.isEmpty && KernelEncoding.validPath($0) }), Set(paths).count == paths.count else { throw KernelError.invalidInput }
    }
    public static func collectionDigest(_ values: [KernelLegacyObligation]) throws -> String {
        guard Set(values.map(\.key)).count == values.count else { throw KernelError.invalidInput }
        return KernelEncoding.hash(Data(try values.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.map { try $0.evidenceDigest() + "\n" }.joined().utf8))
    }
}

public struct KernelLegacyMigration: Codable, Equatable, Sendable {
    public let id, scope, domain, rootIdentity, backupManifestSHA256, obligationsSHA256: String
    public let count: Int
    public init(id: String, scope: String, domain: String, rootIdentity: String, backupManifestSHA256: String, obligationsSHA256: String, count: Int) {
        self.id = id; self.scope = scope; self.domain = domain; self.rootIdentity = rootIdentity
        self.backupManifestSHA256 = backupManifestSHA256; self.obligationsSHA256 = obligationsSHA256; self.count = count
    }
    func validate() throws {
        guard [id, scope, domain, rootIdentity].allSatisfy(KernelEncoding.validToken),
              KernelEncoding.validHash(backupManifestSHA256), KernelEncoding.validHash(obligationsSHA256),
              (0...1_000_000).contains(count) else { throw KernelError.invalidInput }
    }
}

extension SyncKernelStore {
    /// Does not authorize production cutover. That also requires a joined old
    /// writer shutdown and exact coverage of the actual legacy stores/captures.
    public func beginLegacyMigration(_ migration: KernelLegacyMigration) throws {
        try migration.validate()
        guard migration.scope == scopeID, migration.domain == domainID else { throw KernelError.wrongScope }
        try db.transaction {
            if let previous = try legacyMigration() {
                guard previous == migration else { throw KernelError.conflict }; return
            }
            // Installing guards after dispatch has started cannot make an
            // already sent request safe. A cutover ledger must be quiescent.
            guard try db.scalar("SELECT COUNT(*) FROM operations") == "0" else { throw KernelError.inFlight }
            for row in try db.rows("SELECT payload FROM imported_baselines") {
                guard let raw = row[0],
                      try JSONDecoder().decode(KernelImportedBaseline.self, from: Data(raw.utf8)).observation.rootIdentity == migration.rootIdentity else { throw KernelError.wrongScope }
            }
            try db.execute("INSERT INTO legacy_migration VALUES(1,?,0)", [.text(try KernelEncoding.encode(migration))])
        }
    }
    public func legacyMigration() throws -> KernelLegacyMigration? {
        guard let raw = try db.scalar("SELECT payload FROM legacy_migration WHERE slot=1") else { return nil }
        return try JSONDecoder().decode(KernelLegacyMigration.self, from: Data(raw.utf8))
    }
    public func stageLegacyObligations(_ values: [KernelLegacyObligation], migrationID: String) throws {
        guard values.count <= 512 else { throw KernelError.invalidInput }
        try db.transaction {
            guard let migration = try legacyMigration(), migration.id == migrationID else { throw KernelError.wrongScope }
            for value in values {
                let digest = try value.evidenceDigest(), encoded = try KernelEncoding.encode(value)
                if let previous = try db.scalar("SELECT digest FROM legacy_obligations WHERE key=?", [.text(value.key)]) {
                    guard previous == digest else { throw KernelError.conflict }; continue
                }
                guard try db.scalar("SELECT sealed FROM legacy_migration WHERE slot=1") == "0" else { throw KernelError.conflict }
                try db.execute("INSERT INTO legacy_obligations VALUES(?,?,?,'quarantined')", [.text(value.key), .text(digest), .text(encoded)])
                for id in value.objectIDs {
                    try db.execute("INSERT INTO legacy_obligation_objects VALUES(?,?)", [.text(value.key), .text(id)])
                }
                for path in Set(value.paths.map(Self.legacyPathKey)) {
                    try db.execute("INSERT INTO legacy_obligation_paths VALUES(?,?)", [.text(value.key), .text(path)])
                }
            }
            guard let raw = try db.scalar("SELECT COUNT(*) FROM legacy_obligations"), let count = Int(raw), count <= migration.count else { throw KernelError.conflict }
        }
    }
    public func sealLegacyMigration(migrationID: String) throws {
        try db.transaction {
            guard let migration = try legacyMigration(), migration.id == migrationID else { throw KernelError.wrongScope }
            let rows = try db.rows("SELECT digest FROM legacy_obligations ORDER BY key")
            guard rows.count == migration.count else { throw KernelError.notReady }
            let bytes = try rows.map { row -> String in
                guard let digest = row[0], KernelEncoding.validHash(digest) else { throw KernelError.schemaMismatch }
                return digest + "\n"
            }.joined()
            guard KernelEncoding.hash(Data(bytes.utf8)) == migration.obligationsSHA256 else { throw KernelError.conflict }
            try db.execute("UPDATE legacy_migration SET sealed=1 WHERE slot=1")
        }
    }
    public func legacyMigrationSealed() throws -> Bool {
        try db.scalar("SELECT sealed FROM legacy_migration WHERE slot=1") == "1"
    }
    public func legacyObligation(_ key: String) throws -> KernelLegacyObligation? {
        guard let raw = try db.scalar("SELECT payload FROM legacy_obligations WHERE key=?", [.text(key)]) else { return nil }
        return try JSONDecoder().decode(KernelLegacyObligation.self, from: Data(raw.utf8))
    }
    public func requireLegacyBaselineAccess(nativeID: String, path: String) throws {
        try requireLegacyAccess(objectID: nativeID, paths: [path], includeDescendants: false)
    }
    private static func legacyPathKey(_ path: String) -> String {
        path.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")).precomposedStringWithCanonicalMapping
    }
    /// Baseline reads may establish an unaffected ancestor without granting a
    /// move/delete over its held descendants. Mutations check both directions.
    func requireLegacyAccess(objectID: String, paths: [String], includeDescendants: Bool) throws {
        guard try legacyMigration() != nil else { return }
        guard try legacyMigrationSealed() else { throw KernelError.notReady }
        if try db.scalar("SELECT 1 FROM legacy_obligation_objects i JOIN legacy_obligations o ON o.key=i.obligation_key WHERE i.object_id=? AND o.state='quarantined' LIMIT 1", [.text(objectID)]) != nil { throw KernelError.inFlight }
        for path in Set(paths.map(Self.legacyPathKey)) {
            guard !path.isEmpty else {
                if includeDescendants, try db.scalar("SELECT 1 FROM legacy_obligations WHERE state='quarantined' LIMIT 1") != nil { throw KernelError.inFlight }
                continue
            }
            let components = path.split(separator: "/")
            let ancestors = (1...components.count).map { components.prefix($0).joined(separator: "/") }
            let placeholders = Array(repeating: "?", count: ancestors.count).joined(separator: ",")
            guard try db.scalar("SELECT 1 FROM legacy_obligation_paths p JOIN legacy_obligations o ON o.key=p.obligation_key WHERE o.state='quarantined' AND p.path IN (" + placeholders + ") LIMIT 1", ancestors.map(SQLValue.text)) == nil else { throw KernelError.inFlight }
            // Binary range for exactly the slash-prefixed descendants. This
            // uses the path index instead of scanning every historical row on
            // every native callback (large migrations have 100k+ obligations).
            if includeDescendants,
               try db.scalar("SELECT 1 FROM legacy_obligation_paths p JOIN legacy_obligations o ON o.key=p.obligation_key WHERE o.state='quarantined' AND p.path>=? AND p.path<? LIMIT 1", [.text(path + "/"), .text(path + "0")]) != nil { throw KernelError.inFlight }
        }
    }
    func requireLegacyOperationAccess(_ operation: KernelOperation) throws {
        guard try legacyMigration() != nil else { return }
        guard let parent = try objectVersion(operation.parentID), !parent.record.deleted, parent.record.observation.kind == "directory" else { throw KernelError.notReady }
        let destination = [parent.record.observation.path, operation.name].filter { !$0.isEmpty }.joined(separator: "/")
        let source = try objectVersion(operation.objectID)?.record.observation.path
        try requireLegacyAccess(objectID: operation.objectID, paths: [source, destination].compactMap { $0 }, includeDescendants: true)
    }
}
