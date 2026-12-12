import Foundation

/// Persistent coordination independent of Finder, transport and UI. This
/// component never sends network requests and never deletes captured content.
/// The current CLI only writes shadow plans; production activation is not wired.
public actor SyncKernelStore {
    public nonisolated static let currentSchemaVersion = 14
    var nativeDispatchCursor: Int64 = 0
    let db: SQLiteConnection
    public let scopeID: String
    public let domainID: String
    public let ledgerID: String
    public nonisolated let databaseURL: URL
    var verifiedBaselineRootMount: (record: NASObjectRecord, receiptDigest: String, identity: String)?

    static let schemaV1 = """
        CREATE TABLE kernel_identity(slot INTEGER PRIMARY KEY CHECK(slot=1),scope TEXT NOT NULL,domain TEXT NOT NULL,epoch INTEGER NOT NULL CHECK(epoch>0));
        CREATE TABLE scans(id TEXT PRIMARY KEY,source_digest TEXT NOT NULL,expected_count INTEGER NOT NULL,complete INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE plans(scan_id TEXT NOT NULL REFERENCES scans(id),item_key TEXT NOT NULL,input TEXT NOT NULL,decision TEXT NOT NULL,digest TEXT NOT NULL,action TEXT NOT NULL,PRIMARY KEY(scan_id,item_key));
        CREATE TABLE objects(id TEXT PRIMARY KEY,current_operation TEXT NOT NULL);
        CREATE TABLE operations(sequence INTEGER PRIMARY KEY AUTOINCREMENT,id TEXT NOT NULL UNIQUE,object_id TEXT NOT NULL,generation TEXT NOT NULL,action TEXT NOT NULL,work_digest TEXT NOT NULL UNIQUE,request_digest TEXT NOT NULL,payload TEXT NOT NULL,state TEXT NOT NULL,epoch INTEGER NOT NULL,parent_id TEXT NOT NULL,owner TEXT,token TEXT,receipt TEXT,reason TEXT,native_ack INTEGER NOT NULL DEFAULT 0,UNIQUE(object_id,generation,action));
        CREATE INDEX operations_ready ON operations(state,sequence);
        CREATE INDEX operations_object_order ON operations(object_id,sequence,state);
        CREATE TABLE aliases(request_id TEXT PRIMARY KEY,operation_id TEXT NOT NULL REFERENCES operations(id));
        CREATE TABLE protected_captures(operation_id TEXT NOT NULL REFERENCES operations(id),capture_id TEXT NOT NULL,PRIMARY KEY(operation_id,capture_id));
        CREATE TABLE parents(object_id TEXT PRIMARY KEY,revision TEXT NOT NULL);
        CREATE TABLE outbox(sequence INTEGER PRIMARY KEY AUTOINCREMENT,operation_id TEXT NOT NULL UNIQUE REFERENCES operations(id),delivered INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX outbox_pending ON outbox(delivered,sequence);
        PRAGMA user_version=1;
        """
    private static let bindingSchema = "CREATE TABLE transport_bindings(operation_id TEXT PRIMARY KEY REFERENCES operations(id),protocol TEXT NOT NULL,payload TEXT NOT NULL);"
    private static let schemaV2 = schemaV1.replacingOccurrences(of: "PRAGMA user_version=1;", with: bindingSchema + "PRAGMA user_version=2;")

    private static let ingressSchema = """
        CREATE TABLE adapter_identity(slot INTEGER PRIMARY KEY CHECK(slot=1),ledger_id TEXT NOT NULL UNIQUE);
        CREATE TABLE native_payloads(id TEXT PRIMARY KEY,payload TEXT NOT NULL,operation_id TEXT REFERENCES operations(id),response TEXT);
        CREATE TABLE publication_contexts(operation_id TEXT PRIMARY KEY REFERENCES operations(id),payload TEXT NOT NULL);
        """
    private static let schemaV3 = schemaV2.replacingOccurrences(of: "PRAGMA user_version=2;", with: ingressSchema + "PRAGMA user_version=3;")

    private static let dispatchSchema = "CREATE TABLE dispatch_schedule(operation_id TEXT PRIMARY KEY REFERENCES operations(id),not_before INTEGER NOT NULL,attempt INTEGER NOT NULL);"
    static let schemaV4 = schemaV3.replacingOccurrences(of: "PRAGMA user_version=3;", with: dispatchSchema + "PRAGMA user_version=4;")

    private static let baselineSchema = "CREATE TABLE imported_baselines(object_id TEXT PRIMARY KEY,remote_id TEXT NOT NULL UNIQUE,path TEXT NOT NULL UNIQUE,decision TEXT NOT NULL UNIQUE,payload TEXT NOT NULL); CREATE TABLE baseline_intents(object_id TEXT PRIMARY KEY,payload TEXT NOT NULL);"
    private static let schemaV5 = schemaV4.replacingOccurrences(of: "PRAGMA user_version=4;", with: baselineSchema + "PRAGMA user_version=5;")

    private static let objectSchema = """
        CREATE TABLE object_versions(object_id TEXT PRIMARY KEY,remote_id TEXT NOT NULL UNIQUE,path TEXT NOT NULL,deleted INTEGER NOT NULL,payload TEXT NOT NULL);
        CREATE UNIQUE INDEX object_version_live_paths ON object_versions(path) WHERE deleted=0;
        CREATE TABLE object_receipts(operation_id TEXT PRIMARY KEY REFERENCES operations(id),payload TEXT NOT NULL);
        """
    private static let schemaV6 = schemaV5.replacingOccurrences(of: "PRAGMA user_version=5;", with: objectSchema + "PRAGMA user_version=6;")

    private static let nativeChangeSchema = "CREATE TABLE native_changes(id TEXT PRIMARY KEY,request_key TEXT NOT NULL UNIQUE,object_id TEXT NOT NULL,payload TEXT NOT NULL,complete INTEGER NOT NULL);"
    static let schemaV7 = schemaV6.replacingOccurrences(of: "PRAGMA user_version=6;", with: nativeChangeSchema + "PRAGMA user_version=7;")

    private static let remoteInboxSchema = """
        CREATE TABLE remote_cursors(client TEXT PRIMARY KEY,sequence INTEGER NOT NULL CHECK(sequence>=0));
        CREATE TABLE remote_inbox(client TEXT NOT NULL,sequence INTEGER NOT NULL,payload TEXT NOT NULL,admitted INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(client,sequence));
        CREATE TABLE remote_publications(operation_id TEXT PRIMARY KEY REFERENCES operations(id),client TEXT NOT NULL,event_sequence INTEGER NOT NULL,local_evidence TEXT NOT NULL,FOREIGN KEY(client,event_sequence) REFERENCES remote_inbox(client,sequence));
        """
    private static let schemaV8 = schemaV7.replacingOccurrences(of: "PRAGMA user_version=7;", with: remoteInboxSchema + "PRAGMA user_version=8;")

    private static let legacyMigrationSchema = """
        CREATE TABLE legacy_migration(slot INTEGER PRIMARY KEY CHECK(slot=1),payload TEXT NOT NULL,sealed INTEGER NOT NULL CHECK(sealed IN (0,1)));
        CREATE TABLE legacy_obligations(key TEXT PRIMARY KEY,digest TEXT NOT NULL,payload TEXT NOT NULL,state TEXT NOT NULL);
        CREATE TABLE legacy_obligation_objects(obligation_key TEXT NOT NULL REFERENCES legacy_obligations(key),object_id TEXT NOT NULL,PRIMARY KEY(obligation_key,object_id));
        CREATE INDEX legacy_obligation_object_lookup ON legacy_obligation_objects(object_id);
        CREATE TABLE legacy_obligation_paths(obligation_key TEXT NOT NULL REFERENCES legacy_obligations(key),path TEXT NOT NULL,PRIMARY KEY(obligation_key,path));
        CREATE INDEX legacy_obligation_path_lookup ON legacy_obligation_paths(path);
        """
    private static let schemaV9 = schemaV8.replacingOccurrences(of: "PRAGMA user_version=8;", with: legacyMigrationSchema + "PRAGMA user_version=9;")

    private static let nativeIdentitySchema = "CREATE TABLE native_identity_bindings(root_identity TEXT NOT NULL,local_identity TEXT NOT NULL,object_id TEXT NOT NULL,PRIMARY KEY(root_identity,local_identity));"
    private static let schemaV10 = schemaV9.replacingOccurrences(of: "PRAGMA user_version=9;", with: nativeIdentitySchema + "PRAGMA user_version=10;")
    private static let discoveryInboxSchema = """
        CREATE TABLE discovery_cursors(client TEXT PRIMARY KEY,sequence INTEGER NOT NULL CHECK(sequence>=0),source_digest TEXT NOT NULL,initial_sequence INTEGER NOT NULL CHECK(initial_sequence>=0));
        CREATE TABLE discovery_inbox(client TEXT NOT NULL,sequence INTEGER NOT NULL,payload TEXT NOT NULL,admitted INTEGER NOT NULL DEFAULT 0 CHECK(admitted IN (0,1)),PRIMARY KEY(client,sequence));
        CREATE INDEX discovery_inbox_pending ON discovery_inbox(client,admitted,sequence);
        CREATE TABLE discovery_resolutions(client TEXT NOT NULL,sequence INTEGER NOT NULL,kind TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(client,sequence),FOREIGN KEY(client,sequence) REFERENCES discovery_inbox(client,sequence));
        CREATE TABLE discovery_imports(client TEXT NOT NULL,sequence INTEGER NOT NULL,path TEXT NOT NULL,native_id TEXT NOT NULL UNIQUE,payload TEXT NOT NULL,receipt TEXT,operation_id TEXT UNIQUE,PRIMARY KEY(client,sequence),FOREIGN KEY(client,sequence) REFERENCES discovery_inbox(client,sequence));
        CREATE UNIQUE INDEX discovery_imports_pending_path ON discovery_imports(path) WHERE receipt IS NULL;
        """
    private static let schemaV11 = schemaV10.replacingOccurrences(of: "PRAGMA user_version=10;", with: discoveryInboxSchema + "PRAGMA user_version=11;")
    private static let provisionalSchema = """
        CREATE INDEX object_version_live_parent ON object_versions(json_extract(payload,'$.parentID')) WHERE deleted=0;
        CREATE TABLE provisional_contexts(context_id TEXT PRIMARY KEY,payload TEXT NOT NULL);
        CREATE TABLE provisional_reservations(context_id TEXT NOT NULL REFERENCES provisional_contexts(context_id),request_id TEXT NOT NULL,native_id TEXT NOT NULL UNIQUE,parent_id TEXT NOT NULL,presentation_key TEXT NOT NULL,payload_id TEXT REFERENCES native_payloads(id),payload TEXT NOT NULL,observation TEXT,PRIMARY KEY(context_id,request_id));
        CREATE INDEX provisional_observed_parent ON provisional_reservations(context_id,parent_id,native_id) WHERE observation IS NOT NULL;
        CREATE UNIQUE INDEX provisional_observed_local_identity ON provisional_reservations(context_id,json_extract(observation,'$.localIdentity')) WHERE observation IS NOT NULL;
        CREATE INDEX provisional_parent_presentation ON provisional_reservations(context_id,parent_id,presentation_key);
        CREATE TABLE provisional_replay_conflicts(context_id TEXT NOT NULL,request_id TEXT NOT NULL,digest TEXT NOT NULL,parent_id TEXT NOT NULL,payload_id TEXT REFERENCES native_payloads(id),payload TEXT NOT NULL,PRIMARY KEY(context_id,request_id,digest),FOREIGN KEY(context_id,request_id) REFERENCES provisional_reservations(context_id,request_id));
        CREATE INDEX provisional_conflicts_parent ON provisional_replay_conflicts(context_id,parent_id);
        CREATE TABLE provisional_identity_conflicts(context_id TEXT NOT NULL,owner_request_id TEXT NOT NULL,request_id TEXT NOT NULL,digest TEXT NOT NULL,observation TEXT NOT NULL,PRIMARY KEY(context_id,owner_request_id,request_id,digest),FOREIGN KEY(context_id,owner_request_id) REFERENCES provisional_reservations(context_id,request_id),FOREIGN KEY(context_id,request_id) REFERENCES provisional_reservations(context_id,request_id));
        CREATE INDEX provisional_identity_conflicts_request ON provisional_identity_conflicts(context_id,request_id);
        CREATE TABLE provisional_object_bindings(context_id TEXT NOT NULL,provider_id TEXT NOT NULL,canonical_id TEXT NOT NULL REFERENCES object_versions(object_id),request_id TEXT NOT NULL,proof TEXT NOT NULL,PRIMARY KEY(context_id,provider_id),UNIQUE(context_id,canonical_id),UNIQUE(context_id,request_id),FOREIGN KEY(context_id,request_id) REFERENCES provisional_reservations(context_id,request_id));
        CREATE TABLE provisional_local_creations(context_id TEXT NOT NULL,request_id TEXT NOT NULL,operation_id TEXT NOT NULL UNIQUE REFERENCES operations(id),proof TEXT NOT NULL,ready INTEGER NOT NULL DEFAULT 0 CHECK(ready IN (0,1)),PRIMARY KEY(context_id,request_id),FOREIGN KEY(context_id,request_id) REFERENCES provisional_reservations(context_id,request_id));
        CREATE TABLE provisional_presentations(context_id TEXT NOT NULL,request_id TEXT NOT NULL,content_version TEXT NOT NULL,metadata_version TEXT NOT NULL,PRIMARY KEY(context_id,request_id,content_version,metadata_version),FOREIGN KEY(context_id,request_id) REFERENCES provisional_reservations(context_id,request_id));
        CREATE TABLE provisional_capture_slots(context_id TEXT NOT NULL REFERENCES provisional_contexts(context_id),request_id TEXT NOT NULL,capture_name TEXT NOT NULL UNIQUE,attempt INTEGER NOT NULL CHECK(attempt>=0),byte_count INTEGER NOT NULL CHECK(byte_count>=0),payload_id TEXT REFERENCES native_payloads(id),PRIMARY KEY(context_id,request_id));
        CREATE TABLE provisional_capture_retirements(capture_name TEXT PRIMARY KEY,context_id TEXT NOT NULL,request_id TEXT NOT NULL,payload_id TEXT NOT NULL REFERENCES native_payloads(id),proof TEXT NOT NULL,phase TEXT NOT NULL CHECK(phase IN ('prepared','completed')),FOREIGN KEY(context_id,request_id) REFERENCES provisional_reservations(context_id,request_id));
        CREATE INDEX provisional_capture_retirement_request ON provisional_capture_retirements(context_id,request_id,phase);
        CREATE TRIGGER provisional_retired_protected_capture BEFORE INSERT ON protected_captures WHEN EXISTS(SELECT 1 FROM provisional_capture_retirements r WHERE r.capture_name=NEW.capture_id) BEGIN SELECT RAISE(ABORT,'retired provisional capture'); END;
        CREATE TRIGGER provisional_retired_operation BEFORE INSERT ON operations WHEN EXISTS(SELECT 1 FROM provisional_capture_retirements r WHERE r.capture_name=json_extract(NEW.payload,'$.captureID')) BEGIN SELECT RAISE(ABORT,'retired provisional capture'); END;
        CREATE TRIGGER provisional_retired_native_change BEFORE INSERT ON native_changes WHEN EXISTS(SELECT 1 FROM provisional_capture_retirements r WHERE r.payload_id=json_extract(NEW.payload,'$.payloadID')) BEGIN SELECT RAISE(ABORT,'retired provisional capture'); END;
        CREATE TRIGGER provisional_retired_payload_attach BEFORE UPDATE OF operation_id ON native_payloads WHEN NEW.operation_id IS NOT NULL AND EXISTS(SELECT 1 FROM provisional_capture_retirements r WHERE r.payload_id=NEW.id) BEGIN SELECT RAISE(ABORT,'retired provisional capture'); END;
        CREATE TRIGGER provisional_retired_payload_insert BEFORE INSERT ON native_payloads WHEN EXISTS(SELECT 1 FROM provisional_capture_retirements r WHERE r.capture_name=json_extract(NEW.payload,'$.captureID')) BEGIN SELECT RAISE(ABORT,'retired provisional capture'); END;
        CREATE TRIGGER provisional_retired_baseline BEFORE INSERT ON baseline_intents WHEN EXISTS(SELECT 1 FROM provisional_capture_retirements r WHERE r.payload_id=json_extract(NEW.payload,'$.observation.protectedPayloadID') OR r.payload_id=json_extract(NEW.payload,'$.observation.nativeCallbackPayloadID')) BEGIN SELECT RAISE(ABORT,'retired provisional capture'); END;
        """
    static let schemaV12 = schemaV11.replacingOccurrences(of: "PRAGMA user_version=11;", with: provisionalSchema + "PRAGMA user_version=12;")

    /// A rename does not change the local identity token (dev;ino;birth), so the
    /// original table-level UNIQUE(object_id,generation,action) rejected every
    /// rename after the first one. The table is rebuilt without that constraint
    /// and the invariant is kept for every other action through a partial index.
    /// Rename operations stay unique by intent: `work_digest` already covers the
    /// destination, so a retry reuses the committed row instead of a second op.
    private static let repeatableMoveOperationsTable = """
        CREATE TABLE "operations"(sequence INTEGER PRIMARY KEY AUTOINCREMENT,id TEXT NOT NULL UNIQUE,object_id TEXT NOT NULL,generation TEXT NOT NULL,action TEXT NOT NULL,work_digest TEXT NOT NULL UNIQUE,request_digest TEXT NOT NULL,payload TEXT NOT NULL,state TEXT NOT NULL,epoch INTEGER NOT NULL,parent_id TEXT NOT NULL,owner TEXT,token TEXT,receipt TEXT,reason TEXT,native_ack INTEGER NOT NULL DEFAULT 0)
        """
    private static let repeatableMoveIndexes = """
        CREATE UNIQUE INDEX operations_single_mutation ON operations(object_id,generation,action) WHERE action<>'moveRemote';
        CREATE INDEX operations_ready ON operations(state,sequence);
        CREATE INDEX operations_object_order ON operations(object_id,sequence,state);
        """
    /// Dropping the rebuilt table also drops its trigger; the migration has to
    /// restore the exact text the canonical schema still declares elsewhere.
    private static let retiredOperationTrigger = """
        CREATE TRIGGER provisional_retired_operation BEFORE INSERT ON operations WHEN EXISTS(SELECT 1 FROM provisional_capture_retirements r WHERE r.capture_name=json_extract(NEW.payload,'$.captureID')) BEGIN SELECT RAISE(ABORT,'retired provisional capture'); END;
        """
    /// Rebuilt copy, index set and trigger text must match the canonical v13
    /// definitions byte for byte; the next open validates them.
    static let repeatableMoveSchema = """
        CREATE TABLE operations_migrate_v13(sequence INTEGER PRIMARY KEY AUTOINCREMENT,id TEXT NOT NULL UNIQUE,object_id TEXT NOT NULL,generation TEXT NOT NULL,action TEXT NOT NULL,work_digest TEXT NOT NULL UNIQUE,request_digest TEXT NOT NULL,payload TEXT NOT NULL,state TEXT NOT NULL,epoch INTEGER NOT NULL,parent_id TEXT NOT NULL,owner TEXT,token TEXT,receipt TEXT,reason TEXT,native_ack INTEGER NOT NULL DEFAULT 0);
        INSERT INTO operations_migrate_v13 SELECT sequence,id,object_id,generation,action,work_digest,request_digest,payload,state,epoch,parent_id,owner,token,receipt,reason,native_ack FROM operations;
        DROP TABLE operations;
        ALTER TABLE operations_migrate_v13 RENAME TO operations;
        """ + repeatableMoveIndexes + retiredOperationTrigger + "\n        PRAGMA user_version=13;"

    private static let legacyOperationsTable = """
        CREATE TABLE operations(sequence INTEGER PRIMARY KEY AUTOINCREMENT,id TEXT NOT NULL UNIQUE,object_id TEXT NOT NULL,generation TEXT NOT NULL,action TEXT NOT NULL,work_digest TEXT NOT NULL UNIQUE,request_digest TEXT NOT NULL,payload TEXT NOT NULL,state TEXT NOT NULL,epoch INTEGER NOT NULL,parent_id TEXT NOT NULL,owner TEXT,token TEXT,receipt TEXT,reason TEXT,native_ack INTEGER NOT NULL DEFAULT 0,UNIQUE(object_id,generation,action))
        """
    private static let schemaV13 = schemaV12
        .replacingOccurrences(of: legacyOperationsTable, with: repeatableMoveOperationsTable)
        .replacingOccurrences(of: "CREATE INDEX operations_ready ON operations(state,sequence);\nCREATE INDEX operations_object_order ON operations(object_id,sequence,state);",
                              with: repeatableMoveIndexes)
        .replacingOccurrences(of: "PRAGMA user_version=12;", with: "PRAGMA user_version=13;")
    private static let deletedPathMigration = """
        CREATE INDEX object_version_deleted_paths ON object_versions(path) WHERE deleted=1;
        PRAGMA user_version=14;
        """
    private static let schema = schemaV13 + "\n" + deletedPathMigration
    // The expected SQL schema is immutable for this process. Rebuilding it in
    // a temporary SQLite database for every Finder callback causes needless
    // CPU work; actual on-disk definitions are still checked on every open.
    static let relocatedBaselineAuditSchema = "CREATE TABLE relocated_baseline_intents(decision TEXT PRIMARY KEY,payload TEXT NOT NULL);"
    private static let currentSchemaDefinitions = try? SQLiteConnection.schemaDefinitions(schema)
    private static let auditedSchemaDefinitions = try? SQLiteConnection.schemaDefinitions(schema + relocatedBaselineAuditSchema)
    private static let auditedV13SchemaDefinitions = try? SQLiteConnection.schemaDefinitions(schemaV13 + relocatedBaselineAuditSchema)
    private static let auditedV12SchemaDefinitions = try? SQLiteConnection.schemaDefinitions(schemaV12 + relocatedBaselineAuditSchema)

    public init(url: URL, scopeID: String, domainID: String, create: Bool = false,
                migrateV1: Bool = false, migrateV2: Bool = false, migrateV3: Bool = false, migrateV4: Bool = false, migrateV5: Bool = false, migrateV6: Bool = false, migrateV7: Bool = false, migrateV8: Bool = false, migrateV9: Bool = false, migrateV10: Bool = false, migrateV11: Bool = false, migrateV12: Bool = false) throws {
        guard KernelEncoding.validToken(scopeID), KernelEncoding.validToken(domainID) else { throw KernelError.invalidInput }
        let connection = try SQLiteConnection(url: url, create: create)
        if create {
            try connection.transaction {
                try connection.script(Self.schema)
                try connection.execute("INSERT INTO kernel_identity VALUES(1,?,?,1)", [.text(scopeID), .text(domainID)])
                try connection.execute("INSERT INTO adapter_identity VALUES(1,?)", [.text(UUID().uuidString)])
            }
        } else {
            let version = try connection.scalar("PRAGMA user_version")
            guard version == "14" || version == "13" || version == "12" || (version == "11" && migrateV11) || (version == "10" && migrateV10) || (version == "9" && migrateV9) || (version == "8" && migrateV8) || (version == "7" && migrateV7) || (version == "6" && migrateV6) || (version == "5" && migrateV5) || (version == "4" && migrateV4) || (version == "3" && migrateV3) || (version == "2" && migrateV2) || (version == "1" && migrateV1) else { throw KernelError.schemaMismatch }
            let identity = try connection.rows("SELECT scope,domain FROM kernel_identity WHERE slot=1")
            guard identity.count == 1, identity[0] == [scopeID, domainID] else { throw KernelError.wrongScope }
            // Validate the required uniqueness contracts, not just table names.
            let schemas = ["1": Self.schemaV1, "2": Self.schemaV2, "3": Self.schemaV3, "4": Self.schemaV4, "5": Self.schemaV5, "6": Self.schemaV6, "7": Self.schemaV7, "8": Self.schemaV8, "9": Self.schemaV9, "10": Self.schemaV10, "11": Self.schemaV11, "12": Self.schemaV12, "13": Self.schemaV13, "14": Self.schema]
            guard let expectedSchema = schemas[version ?? ""] else { throw KernelError.schemaMismatch }
            let expected: [[String?]]
            if version == "14" {
                guard let cached = Self.currentSchemaDefinitions else { throw KernelError.schemaMismatch }
                expected = cached
            } else { expected = try SQLiteConnection.schemaDefinitions(expectedSchema) }
            let actual = try connection.rows("SELECT name,sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' AND type IN ('table','index','trigger') ORDER BY name")
            if actual != expected {
                // The optional relocation audit predates the v13 migration.
                // Validate its exact schema as well; never accept arbitrary drift.
                guard (version == "14" && actual == Self.auditedSchemaDefinitions) ||
                      (version == "13" && actual == Self.auditedV13SchemaDefinitions) ||
                      (version == "13" && (actual == Self.currentSchemaDefinitions || actual == Self.auditedSchemaDefinitions)) ||
                      (version == "12" && actual == Self.auditedV12SchemaDefinitions) else {
                    throw KernelError.schemaMismatch
                }
            }
            if !["12", "13", "14"].contains(version) {
                try connection.transaction {
                    guard try connection.scalar("PRAGMA user_version") == version else { throw KernelError.schemaMismatch }
                    if version != "11" {
                    if version != "10" {
                    if version != "9" {
                    if version == "1" { try connection.script(Self.bindingSchema) }
                    if version == "1" || version == "2" {
                        try connection.script(Self.ingressSchema)
                        try connection.execute("INSERT INTO adapter_identity VALUES(1,?)", [.text(UUID().uuidString)])
                    }
                    if ["1", "2", "3"].contains(version) { try connection.script(Self.dispatchSchema) }
                    if ["1", "2", "3", "4"].contains(version) { try connection.script(Self.baselineSchema) }
                    if ["1", "2", "3", "4", "5"].contains(version) {
                        try connection.script(Self.objectSchema)
                        for row in try connection.rows("SELECT payload FROM imported_baselines") {
                            guard let raw = row[0] else { throw KernelError.schemaMismatch }
                            let baseline = try JSONDecoder().decode(KernelImportedBaseline.self, from: Data(raw.utf8))
                            let value = KernelObjectVersion(record: baseline.receipt.object, parentID: baseline.observation.parentID,
                                localGeneration: baseline.request.legacy_base?.generation ?? baseline.request.local_generation, operationID: nil)
                            try connection.execute("INSERT INTO object_versions VALUES(?,?,?,?,?)", [.text(baseline.request.native_id),
                                .text(value.record.id), .text(value.record.observation.path), .integer(0), .text(try KernelEncoding.encode(value))])
                            if value.record.observation.kind == "directory" {
                                try connection.execute("INSERT OR REPLACE INTO parents VALUES(?,?)", [.text(baseline.request.native_id), .text(value.record.revision)])
                            }
                        }
                    }
                    if !["7", "8"].contains(version) { try connection.script(Self.nativeChangeSchema) }
                    if version != "8" { try connection.script(Self.remoteInboxSchema) }
                    try connection.script(Self.legacyMigrationSchema)
                    }
                    try connection.script(Self.nativeIdentitySchema)
                    }
                    try connection.script(Self.discoveryInboxSchema)
                    }
                    try connection.script(Self.provisionalSchema)
                    try connection.script("PRAGMA user_version=12;")
                }
            }
            if !["13", "14"].contains(version) {
                // Child tables reference operations(id), and SQLite refuses to
                // drop a referenced parent inside a transaction. The pragma is
                // toggled outside it and restored on both paths.
                try connection.execute("PRAGMA foreign_keys=OFF")
                do {
                    try connection.transaction {
                        guard try connection.scalar("PRAGMA user_version") == "12" else { throw KernelError.schemaMismatch }
                        try connection.script(Self.repeatableMoveSchema)
                    }
                } catch {
                    try? connection.execute("PRAGMA foreign_keys=ON")
                    throw error
                }
                try connection.execute("PRAGMA foreign_keys=ON")
            }
            if version != "14" {
                try connection.transaction {
                    // Another opener may already have installed the index.
                    switch try connection.scalar("PRAGMA user_version") {
                    case "13": try connection.script(Self.deletedPathMigration)
                    case "14": break
                    default: throw KernelError.schemaMismatch
                    }
                    let migrated = try connection.rows("SELECT name,sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' AND type IN ('table','index','trigger') ORDER BY name")
                    guard migrated == Self.currentSchemaDefinitions ||
                          migrated == Self.auditedSchemaDefinitions else { throw KernelError.schemaMismatch }
                }
            }
        }
        try connection.execute("PRAGMA journal_mode=WAL")
        try connection.execute("PRAGMA synchronous=FULL")
        guard let identity = try connection.scalar("SELECT ledger_id FROM adapter_identity WHERE slot=1"), UUID(uuidString: identity) != nil else { throw KernelError.schemaMismatch }
        ledgerID = identity
        self.db = connection; self.scopeID = scopeID; self.domainID = domainID; self.databaseURL = url.standardizedFileURL
    }

    public func baselineIntent(objectID: String) throws -> KernelBaselineIntent? {
        guard let raw = try db.scalar("SELECT payload FROM baseline_intents WHERE object_id=?", [.text(objectID)]) else { return nil }
        return try JSONDecoder().decode(KernelBaselineIntent.self, from: Data(raw.utf8))
    }
    public func prepareBaselineImport(_ intent: KernelBaselineIntent) throws {
        try db.transaction {
            try prepareBaselineImportInTransaction(intent)
        }
    }

    func prepareBaselineImportInTransaction(_ intent: KernelBaselineIntent) throws {
        try intent.validate(scope: scopeID, domain: domainID)
        try requireLegacyAccess(objectID: intent.request.native_id, paths: [intent.request.expected.path], includeDescendants: false)
        if intent.request.legacy_base != nil {
            guard let id = intent.observation.protectedPayloadID, let payload = try nativePayload(id),
                  payload.sha256 == intent.observation.local.sha256 else { throw KernelError.notReady }
            if let callbackID = intent.observation.nativeCallbackPayloadID {
                guard let callback = try nativePayload(callbackID), callback.origin == .nativeCallback,
                      callback.requestID == intent.request.native_id, callback.sha256 == payload.sha256,
                      callback.md5 == payload.md5, callback.byteCount == payload.byteCount else { throw KernelError.conflict }
            }
        }
        if let old = try baselineIntent(objectID: intent.request.native_id) {
            guard old == intent else { throw KernelError.conflict }
            return
        }
        guard try objectState(intent.request.native_id) == nil,
              try importedBaseline(objectID: intent.request.native_id) == nil,
              try objectVersion(intent.request.native_id) == nil else { throw KernelError.inFlight }
        try db.execute("INSERT INTO baseline_intents VALUES(?,?)", [.text(intent.request.native_id), .text(try KernelEncoding.encode(intent))])
    }

    public struct BaselinePruneReport: Codable, Equatable, Sendable {
        public let importedPruned: Int
        public let intentsPruned: Int
        public init(importedPruned: Int, intentsPruned: Int) {
            self.importedPruned = importedPruned
            self.intentsPruned = intentsPruned
        }
    }

    public struct BaselineCompactionCounts: Codable, Equatable, Sendable {
        public let importedBaselinesTotal: Int
        public let importedBaselinesPrunable: Int
        public let baselineIntentsTotal: Int
        public let baselineIntentsPrunable: Int
        public let rootBaselinePresent: Bool
        public let objectVersionsTotal: Int
        public let discoveryInboxTotal: Int
        public let discoveryResolutionsTotal: Int
    }

    // A pre-upgrade version may still rely on the original namespace proof.
    // Only retire it after that evidence is part of the canonical version.
    private static let settledBaseline = """
        ib.path != ''
        AND EXISTS (SELECT 1 FROM object_versions v WHERE v.object_id = ib.object_id
            AND (json_extract(ib.payload,'$.observation.namespaceBase') IS NULL
              OR json_extract(v.payload,'$.namespaceBase') = json_extract(ib.payload,'$.observation.namespaceBase')))
        AND NOT EXISTS (SELECT 1 FROM operations o WHERE o.object_id = ib.object_id AND o.state != 'committed')
        """

    public func baselineCompactionCounts() throws -> BaselineCompactionCounts {
        func count(_ sql: String) throws -> Int {
            try db.scalar(sql).flatMap(Int.init) ?? 0
        }
        return BaselineCompactionCounts(
            importedBaselinesTotal: try count("SELECT COUNT(*) FROM imported_baselines"),
            importedBaselinesPrunable: try count("""
                SELECT COUNT(*) FROM imported_baselines ib
                 WHERE \(Self.settledBaseline)
                """),
            baselineIntentsTotal: try count("SELECT COUNT(*) FROM baseline_intents"),
            baselineIntentsPrunable: try count("""
                SELECT COUNT(*) FROM baseline_intents bi
                 WHERE EXISTS (SELECT 1 FROM object_versions v WHERE v.object_id = bi.object_id)
                   AND NOT EXISTS (SELECT 1 FROM operations o WHERE o.object_id = bi.object_id AND o.state != 'committed')
                   AND NOT EXISTS (
                       SELECT 1 FROM native_payloads np
                        WHERE np.operation_id IS NULL
                          AND np.id IN (
                              json_extract(bi.payload, '$.observation.protectedPayloadID'),
                              json_extract(bi.payload, '$.observation.nativeCallbackPayloadID')
                          )
                   )
                """),
            rootBaselinePresent: try count("SELECT COUNT(*) FROM imported_baselines WHERE path = ''") > 0,
            objectVersionsTotal: try count("SELECT COUNT(*) FROM object_versions"),
            discoveryInboxTotal: try count("SELECT COUNT(*) FROM discovery_inbox"),
            discoveryResolutionsTotal: try count("SELECT COUNT(*) FROM discovery_resolutions")
        )
    }

    /// Prunes one-time historical baseline import receipts and intents whose
    /// canonical versions are already durable in `object_versions` and have no
    /// active operations or unbound protected payloads. Always preserves the
    /// root baseline row (`path = ''`) required by discovery namespace proofs.
    @discardableResult
    public func pruneSettledBaselines(batchLimit: Int = 20_000) throws -> BaselinePruneReport {
        guard (1...100_000).contains(batchLimit) else { throw KernelError.invalidInput }
        return try db.transaction {
            try db.execute("""
                DELETE FROM imported_baselines
                 WHERE rowid IN (
                     SELECT ib.rowid FROM imported_baselines ib
                      WHERE \(Self.settledBaseline)
                      LIMIT ?
                 )
                """, [.integer(Int64(batchLimit))])
            let importedPruned = db.changes

            try db.execute("""
                DELETE FROM baseline_intents
                 WHERE rowid IN (
                     SELECT bi.rowid FROM baseline_intents bi
                      WHERE EXISTS (SELECT 1 FROM object_versions v WHERE v.object_id = bi.object_id)
                        AND NOT EXISTS (SELECT 1 FROM operations o WHERE o.object_id = bi.object_id AND o.state != 'committed')
                        AND NOT EXISTS (
                            SELECT 1 FROM native_payloads np
                             WHERE np.operation_id IS NULL
                               AND np.id IN (
                                   json_extract(bi.payload, '$.observation.protectedPayloadID'),
                                   json_extract(bi.payload, '$.observation.nativeCallbackPayloadID')
                               )
                        )
                      LIMIT ?
                 )
                """, [.integer(Int64(batchLimit))])
            let intentsPruned = db.changes
            return BaselinePruneReport(importedPruned: importedPruned, intentsPruned: intentsPruned)
        }
    }

    /// Truncates the WAL, compacts freed pages via VACUUM, and verifies database
    /// integrity. Intended for paused maintenance windows (e.g. `--compact-databases`).
    @discardableResult
    public func vacuumAndVerify() throws -> String {
        try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try db.execute("VACUUM")
        try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        guard let result = try db.scalar("PRAGMA integrity_check"), result == "ok" else {
            throw KernelError.schemaMismatch
        }
        return result
    }

    public func importedBaseline(objectID: String) throws -> KernelImportedBaseline? {
        guard let raw = try db.scalar("SELECT payload FROM imported_baselines WHERE object_id=?", [.text(objectID)]) else { return nil }
        return try JSONDecoder().decode(KernelImportedBaseline.self, from: Data(raw.utf8))
    }

    /// Durable common ancestry, separate from a mutation receipt. Import does
    /// not complete old operations, acknowledge Finder or authorize eviction.
    public func importBaseline(_ baseline: KernelImportedBaseline, online: Bool = false) throws {
        try db.transaction {
            if online { try requireOnlineNamespaceBaselineClear(.init(observation: baseline.observation, request: baseline.request)) }
            try importBaselineInTransaction(baseline)
        }
    }

    public func heldDeletionIDs(_ candidates: [String]) throws -> Set<String> {
        guard !candidates.isEmpty else { return [] }
        let slots = Array(repeating: "?", count: candidates.count).joined(separator: ",")
        let rows = try db.rows("""
            SELECT o.id FROM dispatch_schedule s JOIN operations o ON o.id=s.operation_id
            WHERE s.operation_id IN (\(slots)) AND s.not_before=?
              AND o.state='uncertain' AND o.action='deleteRemote'
            """, candidates.map(SQLValue.text) + [.integer(.max)])
        return Set(rows.compactMap { $0[0] })
    }

    public func archivedOperationIDs(_ candidates: [String]) throws -> Set<String> {
        guard !candidates.isEmpty else { return [] }
        let slots = Array(repeating: "?", count: candidates.count).joined(separator: ",")
        let rows = try db.rows(
            "SELECT id FROM operations WHERE id IN (\(slots)) AND state = 'archived'",
            candidates.map(SQLValue.text)
        )
        return Set(rows.compactMap { $0[0] })
    }

    /// Only a scheduling decision: keep dependent receipts in their inbox until
    /// the durable deletion hold is released. Follow catalog IDs, never names.
    public func objectsUnderHeldDeletion(_ ids: [String]) throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        guard ids.count <= 64 else { throw KernelError.invalidInput }
        let starts = Array(repeating: "SELECT ?", count: ids.count).joined(separator: " UNION ALL ")
        let rows = try db.rows("""
            WITH RECURSIVE candidates(id) AS (\(starts)),
            ancestors(candidate,id) AS (
                SELECT id,id FROM candidates
                UNION
                SELECT a.candidate,json_extract(v.payload,'$.parentID')
                FROM ancestors a JOIN object_versions v ON v.object_id=a.id
                WHERE v.deleted=0 AND json_extract(v.payload,'$.parentID') IS NOT NULL
            )
            SELECT DISTINCT a.candidate FROM ancestors a
            JOIN objects x ON x.id=a.id JOIN operations o ON o.id=x.current_operation
            JOIN dispatch_schedule s ON s.operation_id=o.id
            WHERE o.action='deleteRemote' AND o.state='uncertain' AND s.not_before=?
            """, ids.map(SQLValue.text) + [.integer(.max)])
        return Set(rows.compactMap { $0[0] })
    }

    public func importBaselineBatch(_ baselines: [KernelImportedBaseline], online: Bool = false) throws {
        guard (1...64).contains(baselines.count),
              Set(baselines.map { $0.request.native_id }).count == baselines.count else { throw KernelError.invalidInput }
        try db.transaction {
            if online { try requireOnlineNamespaceBaselinesClear(baselines.map { .init(observation: $0.observation, request: $0.request) }) }
            for baseline in baselines {
                try importBaselineInTransaction(baseline)
            }
        }
    }

    private func importBaselineInTransaction(_ baseline: KernelImportedBaseline) throws {
        try baseline.validate(scope: scopeID, domain: domainID)
        try requireLegacyAccess(objectID: baseline.request.native_id, paths: [baseline.request.expected.path], includeDescendants: false)
        let id = baseline.request.native_id, encoded = try KernelEncoding.encode(baseline)
        guard try baselineIntent(objectID: id) == KernelBaselineIntent(observation: baseline.observation, request: baseline.request) else { throw KernelError.notReady }
        if let existing = try importedBaseline(objectID: id) {
            guard existing == baseline else { throw KernelError.conflict }
            return
        }
        guard try objectState(id) == nil else { throw KernelError.inFlight }
        if let parentID = baseline.observation.parentID {
            guard try objectVersion(parentID) != nil else { throw KernelError.conflict }
            let currentParent = try baselineParent(parentID, rootIdentity: baseline.observation.rootIdentity, clientID: baseline.request.client)
            guard !currentParent.record.deleted,
                  currentParent.record.observation.kind == "directory", currentParent.record.id == baseline.request.parent,
                  [currentParent.record.observation.path, (baseline.request.expected.path as NSString).lastPathComponent].filter({ !$0.isEmpty }).joined(separator: "/") == baseline.request.expected.path else { throw KernelError.conflict }
            if let parentState = try objectState(parentID) {
                guard parentState.remoteConfirmed, !parentState.pendingProjection else { throw KernelError.inFlight }
            }
        } else { guard baseline.request.parent.isEmpty else { throw KernelError.conflict } }
        try db.execute("INSERT INTO imported_baselines VALUES(?,?,?,?,?)", [.text(id), .text(baseline.receipt.object.id),
            .text(baseline.request.expected.path), .text(baseline.request.decision), .text(encoded)])
        try saveObjectVersion(.init(record: baseline.receipt.object, parentID: baseline.observation.parentID,
            localGeneration: baseline.request.legacy_base?.generation ?? baseline.request.local_generation, operationID: nil,
            namespaceBase: baseline.observation.namespaceBase))
        if baseline.receipt.object.observation.kind == "directory" {
            try registerConfirmedParent(objectID: id, revision: baseline.receipt.object.revision)
        }
    }

    public func beginScan(id: String, sourceDigest: String, expectedCount: Int) throws {
        guard KernelEncoding.validToken(id), KernelEncoding.validHash(sourceDigest), expectedCount >= 0 else { throw KernelError.invalidInput }
        try db.transaction {
            if let row = try db.rows("SELECT source_digest,expected_count FROM scans WHERE id=?", [.text(id)]).first {
                guard row == [sourceDigest, String(expectedCount)] else { throw KernelError.conflict }
                return
            }
            try db.execute("INSERT INTO scans(id,source_digest,expected_count) VALUES(?,?,?)", [.text(id), .text(sourceDigest), .integer(Int64(expectedCount))])
        }
    }

    @discardableResult
    public func recordPlan(scanID: String, input: ReconciliationInput) throws -> ReconciliationDecision {
        let decision = try ReconciliationPlanner.evaluate(input)
        return try db.transaction {
            guard let complete = try db.scalar("SELECT complete FROM scans WHERE id=?", [.text(scanID)]) else { throw KernelError.notReady }
            if let old = try db.scalar("SELECT digest FROM plans WHERE scan_id=? AND item_key=?", [.text(scanID), .text(input.key)]) {
                guard old == decision.evidenceDigest else { throw KernelError.conflict }
                return decision
            }
            guard complete == "0" else { throw KernelError.conflict }
            try db.execute("INSERT INTO plans VALUES(?,?,?,?,?,?)", [.text(scanID), .text(input.key), .text(try KernelEncoding.encode(input)),
                .text(try KernelEncoding.encode(decision)), .text(decision.evidenceDigest), .text(decision.action.rawValue)])
            return decision
        }
    }

    public func finishScan(id: String) throws {
        try db.transaction {
            guard let expected = try db.scalar("SELECT expected_count FROM scans WHERE id=?", [.text(id)]),
                  expected == (try db.scalar("SELECT COUNT(*) FROM plans WHERE scan_id=?", [.text(id)])) else { throw KernelError.notReady }
            try db.execute("UPDATE scans SET complete=1 WHERE id=?", [.text(id)])
        }
    }

    public func planSummary(scanID: String) throws -> [String: Int] {
        Dictionary(uniqueKeysWithValues: try db.rows("SELECT action,COUNT(*) FROM plans WHERE scan_id=? GROUP BY action", [.text(scanID)])
            .compactMap { row in guard let key = row[0], let text = row[1], let value = Int(text) else { return nil }; return (key, value) })
    }

    /// Both ingress paths bind to one operation. Replayed aliases never bump an
    /// old generation back to current and never erase a previous protected body.
    @discardableResult
    public func enqueue(_ request: KernelOperation, requestAlias: String,
                        expectedCurrentOperationID: String? = nil) throws -> String {
        try db.transaction { try enqueueInTransaction(request, requestAlias: requestAlias, expectedCurrentOperationID: expectedCurrentOperationID) }
    }

    @discardableResult
    func enqueueInTransaction(_ request: KernelOperation, requestAlias: String,
                        expectedCurrentOperationID: String? = nil, allowRemotePublication: Bool = false) throws -> String {
        try request.validate()
        try requireLegacyOperationAccess(request)
        guard request.action.mutatesRemote || (allowRemotePublication && [.publishRemoteChange, .publishPlaceholder].contains(request.action)) else { throw KernelError.invalidInput }
        guard KernelEncoding.validToken(requestAlias) else { throw KernelError.invalidInput }
        let work = try request.workDigest()
        if let existing = try db.scalar("SELECT operation_id FROM aliases WHERE request_id=?", [.text(requestAlias)]) {
            guard try db.scalar("SELECT work_digest FROM operations WHERE id=?", [.text(existing)]) == work else { throw KernelError.conflict }
            try retainCapture(request.captureID, operation: existing)
            return existing
        }
        if let existing = try db.scalar("SELECT id FROM operations WHERE work_digest=?", [.text(work)]) {
            try db.execute("INSERT INTO aliases VALUES(?,?)", [.text(requestAlias), .text(existing)])
            try retainCapture(request.captureID, operation: existing)
            return existing
        }
        // A rename keeps the same local identity token, so one generation can
        // legitimately carry more than one rename. Intent deduplication above
        // keys on work_digest, which includes the destination, so a retry still
        // reuses the committed row while a second, different rename is admitted.
        // Every other action keeps the one-mutation-per-generation invariant.
        let collision: String?
        if request.action == .moveRemote {
            collision = try db.scalar("SELECT id FROM operations WHERE id=?", [.text(request.id)])
        } else {
            collision = try db.scalar("SELECT id FROM operations WHERE id=? OR (object_id=? AND generation=? AND action=?)", [
                .text(request.id), .text(request.objectID), .text(request.generation), .text(request.action.rawValue)])
        }
        guard collision == nil else { throw KernelError.conflict }
        // A generation is an opaque observation, not a sortable timestamp.
        // Admission must compare the head observed before capture. Otherwise
        // a delayed, previously unseen scan can replace a newer native edit.
        guard try db.scalar("SELECT current_operation FROM objects WHERE id=?", [.text(request.objectID)])
                == expectedCurrentOperationID else { throw KernelError.conflict }
        let epoch = try currentEpoch()
        let digest = try requestDigest(request)
        try db.execute("""
            INSERT INTO operations(id,object_id,generation,action,work_digest,request_digest,payload,state,epoch,parent_id)
            VALUES(?,?,?,?,?,?,?,'ready',?,?)
            """, [.text(request.id), .text(request.objectID), .text(request.generation), .text(request.action.rawValue),
                   .text(work), .text(digest), .text(try KernelEncoding.encode(request)), .integer(epoch), .text(request.parentID)])
        try db.execute("INSERT INTO aliases VALUES(?,?)", [.text(requestAlias), .text(request.id)])
        try retainCapture(request.captureID, operation: request.id)
        try db.execute("INSERT INTO objects VALUES(?,?) ON CONFLICT(id) DO UPDATE SET current_operation=excluded.current_operation", [.text(request.objectID), .text(request.id)])
        return request.id
    }

    public func retainNativePayload(_ payload: KernelNativePayload) throws {
        try payload.validate()
        let encoded = try KernelEncoding.encode(payload)
        try db.transaction {
            if let old = try db.scalar("SELECT payload FROM native_payloads WHERE id=?", [.text(payload.id)]) {
                guard old == encoded else { throw KernelError.conflict }
            } else {
                try db.execute("INSERT INTO native_payloads(id,payload) VALUES(?,?)", [.text(payload.id), .text(encoded)])
            }
        }
    }

    public func nativePayload(_ id: String) throws -> KernelNativePayload? {
        guard let raw = try db.scalar("SELECT payload FROM native_payloads WHERE id=?", [.text(id)]) else { return nil }
        return try JSONDecoder().decode(KernelNativePayload.self, from: Data(raw.utf8))
    }

    public func unboundNativeCallbackPayloads(requestID: String) throws -> [KernelNativePayload] {
        guard !requestID.isEmpty, !requestID.contains("\0") else { return [] }
        let rows = try db.rows("""
            SELECT np.payload FROM native_payloads np
            WHERE np.operation_id IS NULL AND np.response IS NULL
              AND json_extract(np.payload,'$.requestID')=?
              AND json_extract(np.payload,'$.origin')='nativeCallback'
              AND NOT EXISTS (SELECT 1 FROM provisional_capture_slots s WHERE s.payload_id=np.id)
              AND NOT EXISTS (SELECT 1 FROM provisional_reservations r WHERE r.payload_id=np.id)
              AND NOT EXISTS (SELECT 1 FROM provisional_replay_conflicts c WHERE c.payload_id=np.id)
              AND NOT EXISTS (SELECT 1 FROM provisional_capture_retirements t WHERE t.payload_id=np.id)
            ORDER BY np.rowid DESC LIMIT 16
            """, [.text(requestID)])
        return try rows.map { row in
            guard let raw = row[0] else { throw KernelError.schemaMismatch }
            return try JSONDecoder().decode(KernelNativePayload.self, from: Data(raw.utf8))
        }
    }

    /// Capture retention precedes identity lookup. Admission atomically binds
    /// that body, the generation operation, its aliases and catalog context.
    @discardableResult
    public func admitNativeFile(_ operation: KernelOperation, payloadID: String,
                                context: KernelPublicationContext, expectedCurrentOperationID: String?) throws -> String {
        try context.validate(for: operation)
        return try db.transaction {
            guard let payload = try nativePayload(payloadID), operation.action == .uploadNew,
                  operation.captureID == payload.captureID, operation.contentSHA256 == payload.sha256,
                  context.byteCount == payload.byteCount, context.md5 == payload.md5 else { throw KernelError.invalidInput }
            try requireSameCreationOrNewObject(operation)
            // A retried callback can have a new capture reference, but its work
            // digest and publication context must agree with the original.
            let id = try enqueueInTransaction(operation, requestAlias: "native:" + payloadID,
                                               expectedCurrentOperationID: expectedCurrentOperationID)
            if let bound = try db.scalar("SELECT operation_id FROM native_payloads WHERE id=?", [.text(payloadID)]), bound != id {
                throw KernelError.conflict
            }
            try bindPublicationContext(context, operationID: id)
            try db.execute("UPDATE native_payloads SET operation_id=? WHERE id=?", [.text(id), .text(payloadID)])
            return id
        }
    }

    @discardableResult
    public func admitDirectory(_ operation: KernelOperation, requestAlias: String, context: KernelPublicationContext,
                               expectedCurrentOperationID: String?) throws -> String {
        guard operation.action == .createDirectory else { throw KernelError.invalidInput }
        try context.validate(for: operation)
        return try db.transaction {
            try requireSameCreationOrNewObject(operation)
            let id = try enqueueInTransaction(operation, requestAlias: requestAlias, expectedCurrentOperationID: expectedCurrentOperationID)
            try bindPublicationContext(context, operationID: id)
            return id
        }
    }

    func bindPublicationContext(_ context: KernelPublicationContext, operationID: String) throws {
        let encoded = try KernelEncoding.encode(context)
        if let old = try db.scalar("SELECT payload FROM publication_contexts WHERE operation_id=?", [.text(operationID)]) {
            guard old == encoded else { throw KernelError.conflict }
        } else {
            try db.execute("INSERT INTO publication_contexts VALUES(?,?)", [.text(operationID), .text(encoded)])
        }
    }

    private func requireSameCreationOrNewObject(_ request: KernelOperation) throws {
        if let head = try db.scalar("SELECT current_operation FROM objects WHERE id=?", [.text(request.objectID)]),
           let existing = try operation(head) {
            guard try existing.workDigest() == request.workDigest() else { throw KernelError.conflict }
        }
    }

    public func publicationContext(operationID: String) throws -> KernelPublicationContext? {
        guard let raw = try db.scalar("SELECT payload FROM publication_contexts WHERE operation_id=?", [.text(operationID)]) else { return nil }
        return try JSONDecoder().decode(KernelPublicationContext.self, from: Data(raw.utf8))
    }

    public func publication(operationID: String) throws -> KernelPublication? {
        guard let row = try db.rows("""
            SELECT b.sequence,o.payload,o.receipt,c.payload FROM operations o
            JOIN outbox b ON b.operation_id=o.id JOIN publication_contexts c ON c.operation_id=o.id
            WHERE o.id=? AND o.state='committed'
            """, [.text(operationID)]).first,
              let sequence = row[0].flatMap(Int64.init), let operation = row[1], let receipt = row[2], let context = row[3] else { return nil }
        return .init(ledgerID: ledgerID, scopeID: scopeID, domainID: domainID,
            projection: .init(sequence: sequence, operation: try JSONDecoder().decode(KernelOperation.self, from: Data(operation.utf8)),
                evidence: try JSONDecoder().decode(RemoteCommitEvidence.self, from: Data(receipt.utf8))),
            context: try JSONDecoder().decode(KernelPublicationContext.self, from: Data(context.utf8)))
    }

    /// This records eligibility to return a callback, never OS acceptance. A
    /// changed local generation or newer admitted head leaves its body retained.
    public func prepareNativeResponse(payloadID: String, objectID: String, observedGeneration: String) throws -> KernelNativeResponse {
        try db.transaction {
            guard let row = try db.rows("SELECT payload,operation_id FROM native_payloads WHERE id=?", [.text(payloadID)]).first,
                  let raw = row[0], let id = row[1], let publication = try publication(operationID: id),
                  try db.scalar("SELECT current_operation FROM objects WHERE id=?", [.text(objectID)]) == id,
                  try db.scalar("SELECT delivered FROM outbox WHERE operation_id=?", [.text(id)]) == "1" else { throw KernelError.notReady }
            let payload = try JSONDecoder().decode(KernelNativePayload.self, from: Data(raw.utf8))
            let op = publication.projection.operation, proof = publication.projection.evidence
            guard payload.origin == .nativeCallback, op.objectID == objectID, op.generation == observedGeneration, payload.sha256 == proof.contentSHA256,
                  payload.byteCount == publication.context.byteCount else { throw KernelError.conflict }
            let response = KernelNativeResponse(payloadID: payloadID, operationID: id, objectID: objectID,
                generation: op.generation, revision: proof.revision)
            try db.execute("UPDATE native_payloads SET response=? WHERE id=?", [.text(try KernelEncoding.encode(response)), .text(payloadID)])
            return response
        }
    }

    public func registerConfirmedParent(objectID: String, revision: String) throws {
        guard KernelEncoding.validToken(objectID), KernelEncoding.validToken(revision) else { throw KernelError.invalidInput }
        try db.execute("INSERT INTO parents VALUES(?,?) ON CONFLICT(object_id) DO UPDATE SET revision=excluded.revision", [.text(objectID), .text(revision)])
    }

    public func invalidateParent(objectID: String) throws { try db.execute("DELETE FROM parents WHERE object_id=?", [.text(objectID)]) }

    public func bindDirectoryRequest(_ lease: KernelLease, clientID: String, remoteParentID: String) throws -> NASDirectoryRequest {
        let request = try NASDirectoryRequest(operation: lease.operation, scope: scopeID, clientID: clientID, remoteParentID: remoteParentID)
        return try db.transaction {
            try verify(lease, states: ["leased"])
            let encoded = try KernelEncoding.encode(request)
            if let row = try db.rows("SELECT protocol,payload FROM transport_bindings WHERE operation_id=?", [.text(lease.operation.id)]).first {
                guard row == ["nas-directory-v1", encoded] else { throw KernelError.conflict }
                return request
            }
            try db.execute("INSERT INTO transport_bindings VALUES(?,'nas-directory-v1',?)", [.text(lease.operation.id), .text(encoded)])
            return request
        }
    }

    public func boundDirectoryRequest(_ lease: KernelLease) throws -> NASDirectoryRequest {
        try verify(lease, states: ["checking"])
        guard let raw = try db.scalar("SELECT payload FROM transport_bindings WHERE operation_id=? AND protocol='nas-directory-v1'", [.text(lease.operation.id)]) else { throw KernelError.notReady }
        return try JSONDecoder().decode(NASDirectoryRequest.self, from: Data(raw.utf8))
    }

    public func bindFileRequest(_ lease: KernelLease, clientID: String, remoteParentID: String, byteCount: Int64) throws -> NASFileRequest {
        let request = try NASFileRequest(operation: lease.operation, scope: scopeID, clientID: clientID, remoteParentID: remoteParentID, byteCount: byteCount)
        return try db.transaction {
            try verify(lease, states: ["leased"])
            let encoded = try KernelEncoding.encode(request)
            if let row = try db.rows("SELECT protocol,payload FROM transport_bindings WHERE operation_id=?", [.text(lease.operation.id)]).first {
                guard row == ["nas-file-v1", encoded] else { throw KernelError.conflict }
                return request
            }
            try db.execute("INSERT INTO transport_bindings VALUES(?,'nas-file-v1',?)", [.text(lease.operation.id), .text(encoded)])
            return request
        }
    }

    public func boundFileRequest(_ lease: KernelLease) throws -> NASFileRequest {
        try verify(lease, states: ["checking"])
        guard let raw = try db.scalar("SELECT payload FROM transport_bindings WHERE operation_id=? AND protocol='nas-file-v1'", [.text(lease.operation.id)]) else { throw KernelError.notReady }
        return try JSONDecoder().decode(NASFileRequest.self, from: Data(raw.utf8))
    }

    public func committedFileRequest(operationID: String) throws -> NASFileRequest {
        guard try operationState(operationID) == "committed",
              let raw = try db.scalar("SELECT payload FROM transport_bindings WHERE operation_id=? AND protocol='nas-file-v1'", [.text(operationID)]) else { throw KernelError.notReady }
        let request = try JSONDecoder().decode(NASFileRequest.self, from: Data(raw.utf8))
        guard request.operation == operationID, request.scope == scopeID else { throw KernelError.unverifiedReceipt }
        return request
    }

    /// Owner must identify a process instance, not just a reusable PID. No time
    /// expiry can steal a sent request. A transport adapter must additionally
    /// pass the migration writer fence before sending anything to the NAS.
    public func claim(owner: String, operationID: String? = nil, now: Date = Date()) throws -> KernelLease? {
        guard KernelEncoding.validToken(owner) else { throw KernelError.invalidInput }
        return try db.transaction {
            let epoch = try currentEpoch()
            let rows = try db.rows("""
                SELECT payload FROM operations candidate
                WHERE state='ready' AND epoch=?
                  AND (? IS NULL OR id=?)
                  AND NOT EXISTS(SELECT 1 FROM provisional_local_creations p WHERE p.operation_id=candidate.id AND p.ready=0)
                  AND NOT EXISTS(SELECT 1 FROM dispatch_schedule d WHERE d.operation_id=candidate.id AND d.not_before>?)
                  AND EXISTS(SELECT 1 FROM parents WHERE object_id=candidate.parent_id)
                  AND NOT EXISTS(SELECT 1 FROM operations prior WHERE prior.object_id=candidate.object_id
                    AND prior.sequence<candidate.sequence AND prior.state NOT IN ('committed','archived'))
                ORDER BY sequence LIMIT 1
                """, [.integer(epoch), operationID.map(SQLValue.text) ?? .null, operationID.map(SQLValue.text) ?? .null, .integer(Int64(now.timeIntervalSince1970))])
            guard let raw = rows.first?.first ?? nil else { return nil }
            let operation = try JSONDecoder().decode(KernelOperation.self, from: Data(raw.utf8))
            let token = UUID().uuidString
            try db.execute("UPDATE operations SET state='leased',owner=?,token=? WHERE id=? AND state='ready' AND epoch=?", [.text(owner), .text(token), .text(operation.id), .integer(epoch)])
            guard db.changes == 1 else { throw KernelError.staleLease }
            return .init(operation: operation, token: token, owner: owner, epoch: epoch)
        }
    }

    /// A real callback can resolve an identity that made a previous attempt
    /// wait. Wake only that exact operation; network failures retain backoff.
    /// The caller must independently validate the live callback proof before
    /// requesting this lease and again before sending or projecting.
    public func claimForObservedSourceCallback(owner: String, operationID: String, requestID: String,
                                                rootIdentity: String, localIdentity: String) throws -> (lease: KernelLease, recovery: Bool)? {
        guard KernelEncoding.validToken(owner), KernelEncoding.validToken(requestID) else { throw KernelError.invalidInput }
        return try db.transaction {
            let epoch = try currentEpoch()
            let rows = try db.rows("SELECT payload,state FROM operations WHERE id=? AND epoch=? AND reason='waiting-source-identity' AND state IN ('ready','uncertain')",
                                   [.text(operationID), .integer(epoch)])
            guard let row = rows.first, let raw = row[0], let state = row[1] else { return nil }
            let operation = try JSONDecoder().decode(KernelOperation.self, from: Data(raw.utf8))
            let callbackMatches: Bool
            if operation.id.hasPrefix("rebuild-local-") {
                let alias = "rebuild-native-callback:" + KernelEncoding.hash(Data(requestID.utf8))
                let recorded = try db.scalar("SELECT 1 FROM aliases WHERE operation_id=? AND request_id=?", [.text(operation.id), .text(alias)]) != nil
                callbackMatches = operation.sourceNativeID == requestID && recorded
            } else if operation.id.hasPrefix("rebuild-conflict-"),
                      let context = try publicationContext(operationID: operation.id), let conflict = context.rebuildConflict,
                      conflict.requestID == requestID, conflict.rootIdentity == rootIdentity, conflict.localIdentity == localIdentity {
                let payloadRows = try db.rows("SELECT payload FROM native_payloads WHERE operation_id=?", [.text(operation.id)])
                callbackMatches = try payloadRows.contains { row in
                    guard let raw = row[0] else { throw KernelError.schemaMismatch }
                    let payload = try JSONDecoder().decode(KernelNativePayload.self, from: Data(raw.utf8))
                    return payload.origin == .nativeCallback && payload.requestID == requestID && payload.sha256 == operation.contentSHA256
                }
            } else { callbackMatches = false }
            guard callbackMatches, try nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: localIdentity) == operation.objectID,
                  let head = try objectState(operation.objectID), head.currentOperation == operation.id else { return nil }
            if state == "ready" {
                guard try db.scalar("SELECT 1 FROM parents WHERE object_id=?", [.text(operation.parentID)]) != nil,
                      try db.scalar("SELECT 1 FROM operations WHERE object_id=? AND sequence<(SELECT sequence FROM operations WHERE id=?) AND state NOT IN ('committed','archived') LIMIT 1",
                                    [.text(operation.objectID), .text(operation.id)]) == nil else { return nil }
            }
            let token = UUID().uuidString, next = state == "ready" ? "leased" : "checking"
            try db.execute("UPDATE operations SET state=?,owner=?,token=?,reason=NULL WHERE id=? AND state=? AND epoch=? AND reason='waiting-source-identity'",
                           [.text(next), .text(owner), .text(token), .text(operation.id), .text(state), .integer(epoch)])
            guard db.changes == 1 else { throw KernelError.staleLease }
            return (.init(operation: operation, token: token, owner: owner, epoch: epoch), state == "uncertain")
        }
    }

    /// The durable sent boundary is crossed BEFORE invoking a network mutation.
    public func markSent(_ lease: KernelLease) throws {
        try db.transaction {
            try verify(lease, states: ["leased"])
            try db.execute("UPDATE operations SET state='sent' WHERE id=?", [.text(lease.operation.id)])
        }
    }

    public func requestFailed(_ lease: KernelLease) throws {
        try db.transaction {
            let state = try verify(lease, states: ["leased", "sent", "checking"])
            try db.execute("UPDATE operations SET state=?,owner=NULL,token=NULL WHERE id=?", [
                .text(state == "leased" ? "ready" : "uncertain"), .text(lease.operation.id)])
        }
    }

    /// Recovery leases query status first. Object-v2 can replay the exact same
    /// digest-bound operation after an explicit remote absence response. No
    /// path absence or recovery lease permits a fresh identity or operation.
    public func claimUncertain(owner: String, operationID: String? = nil, now: Date = Date()) throws -> KernelLease? {
        guard KernelEncoding.validToken(owner) else { throw KernelError.invalidInput }
        return try db.transaction {
            let epoch = try currentEpoch()
            guard let raw = try db.scalar("SELECT payload FROM operations candidate WHERE state='uncertain' AND epoch=? AND (? IS NULL OR id=?) AND NOT EXISTS(SELECT 1 FROM dispatch_schedule d WHERE d.operation_id=candidate.id AND d.not_before>?) ORDER BY sequence LIMIT 1", [.integer(epoch), operationID.map(SQLValue.text) ?? .null, operationID.map(SQLValue.text) ?? .null, .integer(Int64(now.timeIntervalSince1970))]) else { return nil }
            let operation = try JSONDecoder().decode(KernelOperation.self, from: Data(raw.utf8))
            let token = UUID().uuidString
            try db.execute("UPDATE operations SET state='checking',owner=?,token=? WHERE id=? AND state='uncertain'", [.text(owner), .text(token), .text(operation.id)])
            guard db.changes == 1 else { throw KernelError.staleLease }
            return .init(operation: operation, token: token, owner: owner, epoch: epoch)
        }
    }

    public func activeOwners() throws -> [String] {
        try db.rows("SELECT DISTINCT owner FROM operations WHERE owner IS NOT NULL").compactMap { $0[0] }
    }

    /// Backoff survives relaunch and lets independent objects progress. Sent
    /// requests stay uncertain; this never authorizes another create.
    public func deferRetry(operationID: String, now: Date = Date(), waitingForSourceIdentity: Bool = false) throws {
        try db.transaction {
            guard let state = try operationState(operationID), ["ready", "uncertain"].contains(state) else { throw KernelError.inFlight }
            let attempt = min(10, Int(try db.scalar("SELECT attempt FROM dispatch_schedule WHERE operation_id=?", [.text(operationID)]) ?? "0") ?? 0) + 1
            let delay = min(300, 1 << attempt)
            try db.execute("INSERT INTO dispatch_schedule VALUES(?,?,?) ON CONFLICT(operation_id) DO UPDATE SET not_before=excluded.not_before,attempt=excluded.attempt",
                [.text(operationID), .integer(Int64(now.timeIntervalSince1970) + Int64(delay)), .integer(Int64(attempt))])
            if waitingForSourceIdentity {
                try db.execute("UPDATE operations SET reason='waiting-source-identity' WHERE id=?", [.text(operationID)])
            } else {
                try db.execute("UPDATE operations SET reason=NULL WHERE id=? AND reason='waiting-source-identity'", [.text(operationID)])
            }
        }
    }

    /// A verified process-instance exit fences its late callbacks. A timeout by
    /// itself cannot construct the required proof through the public API.
    public func recoverExitedOwner(_ evidence: VerifiedOwnerExit) throws {
        try db.execute("""
            UPDATE operations SET state=CASE WHEN state='leased' THEN 'ready' ELSE 'uncertain' END,
                owner=NULL,token=NULL,reason=? WHERE owner=? AND state IN ('leased','sent','checking')
            """, [.text("owner instance exited; sent work requires status query"), .text(evidence.owner)])
    }

    public func confirmRemote(_ lease: KernelLease, evidence: RemoteCommitEvidence) throws {
        guard KernelEncoding.validToken(evidence.remoteID), KernelEncoding.validToken(evidence.revision) else { throw KernelError.unverifiedReceipt }
        try db.transaction { try confirmRemoteInTransaction(lease, evidence: evidence) }
    }

    func confirmRemoteInTransaction(_ lease: KernelLease, evidence: RemoteCommitEvidence) throws {
            try verify(lease, states: ["sent", "checking"])
            guard evidence.operationID == lease.operation.id,
                  evidence.requestDigest == (try requestDigest(lease.operation)),
                  evidence.contentSHA256 == lease.operation.contentSHA256 else { throw KernelError.unverifiedReceipt }
            try recordCommitAndEnqueueProjection(evidence)
            if lease.operation.action == .createDirectory {
                try registerConfirmedParent(objectID: lease.operation.objectID, revision: evidence.revision)
            }
    }

    /// Caller verifies the receipt and operation ownership inside the same transaction.
    func recordCommitAndEnqueueProjection(_ evidence: RemoteCommitEvidence) throws {
        let id = evidence.operationID
        try db.execute("UPDATE operations SET state='committed',receipt=?,owner=NULL,token=NULL WHERE id=?",
                       [.text(try KernelEncoding.encode(evidence)), .text(id)])
        try db.execute("INSERT INTO outbox(operation_id) VALUES(?)", [.text(id)])
    }

    public func holdConflict(_ lease: KernelLease, reason: String) throws {
        guard KernelEncoding.validToken(reason) else { throw KernelError.invalidInput }
        try db.transaction {
            // A local conflict cannot erase uncertainty about a sent mutation.
            try verify(lease, states: ["leased"])
            try db.execute("UPDATE operations SET state='conflict',reason=?,owner=NULL,token=NULL WHERE id=?", [.text(reason), .text(lease.operation.id)])
        }
    }

    /// These are refresh hints with durable proof, never permission to overwrite
    /// current catalog state with an older payload. A projection consumer reads
    /// current object state and applies its own version-checked transaction.
    public func pendingProjections(limit: Int = 128, afterSequence: Int64 = 0) throws -> [KernelProjection] {
        guard limit > 0 && limit <= 1000 else { throw KernelError.invalidInput }
        return try db.rows("SELECT b.sequence,o.payload,o.receipt FROM outbox b JOIN operations o ON o.id=b.operation_id WHERE b.delivered=0 AND b.sequence>? ORDER BY b.sequence LIMIT ?", [.integer(afterSequence), .integer(Int64(limit))]).map { row in
            guard let sequence = row[0].flatMap(Int64.init), let payload = row[1], let receipt = row[2] else { throw KernelError.schemaMismatch }
            return .init(sequence: sequence, operation: try JSONDecoder().decode(KernelOperation.self, from: Data(payload.utf8)),
                         evidence: try JSONDecoder().decode(RemoteCommitEvidence.self, from: Data(receipt.utf8)))
        }
    }

    public func acknowledgeProjection(sequence: Int64, operationID: String) throws {
        try db.execute("UPDATE outbox SET delivered=1 WHERE sequence=? AND operation_id=?", [.integer(sequence), .text(operationID)])
        guard db.changes == 1 else { throw KernelError.conflict }
    }

    public func acknowledgeNative(operationID: String, objectID: String, generation: String, remoteRevision: String) throws {
        try db.transaction {
            guard let raw = try db.scalar("SELECT receipt FROM operations WHERE id=? AND object_id=? AND generation=? AND state='committed'", [.text(operationID), .text(objectID), .text(generation)]),
                  try JSONDecoder().decode(RemoteCommitEvidence.self, from: Data(raw.utf8)).revision == remoteRevision,
                  try db.scalar("SELECT delivered FROM outbox WHERE operation_id=?", [.text(operationID)]) == "1" else { throw KernelError.unverifiedReceipt }
            try db.execute("UPDATE operations SET native_ack=1 WHERE id=?", [.text(operationID)])
        }
    }

    public func objectState(_ id: String) throws -> KernelObjectState? {
        guard let row = try db.rows("""
            SELECT o.id,o.state,o.native_ack,COALESCE(b.delivered,0)
            FROM objects x JOIN operations o ON o.id=x.current_operation
            LEFT JOIN outbox b ON b.operation_id=o.id WHERE x.id=?
            """, [.text(id)]).first, let operation = row[0] else { return nil }
        return .init(objectID: id, currentOperation: operation, remoteConfirmed: row[1] == "committed",
                     systemConfirmed: row[2] == "1", pendingProjection: row[3] != "1",
                     unresolved: row[1] != "committed")
    }

    public func operationState(_ id: String) throws -> String? { try db.scalar("SELECT state FROM operations WHERE id=?", [.text(id)]) }
    public func operation(_ id: String) throws -> KernelOperation? {
        guard let raw = try db.scalar("SELECT payload FROM operations WHERE id=?", [.text(id)]) else { return nil }
        return try JSONDecoder().decode(KernelOperation.self, from: Data(raw.utf8))
    }
    public func protectedCaptureCount() throws -> Int { Int(try db.scalar("SELECT COUNT(*) FROM protected_captures") ?? "0") ?? 0 }
    /// Includes unbound native/observation bodies; operation references alone
    /// are not a complete retention inventory after capture-before-admission.
    /// Not a cleanup allowlist: interrupted captures can still have only a
    /// durable filesystem sidecar and must be recovered before any collection.
    public func retainedCaptureIDs() throws -> Set<String> {
        var ids = Set(try db.rows("SELECT DISTINCT capture_id FROM protected_captures").compactMap { $0[0] })
        for row in try db.rows("SELECT payload FROM native_payloads") {
            guard let raw = row[0] else { throw KernelError.schemaMismatch }
            ids.insert(try JSONDecoder().decode(KernelNativePayload.self, from: Data(raw.utf8)).captureID)
        }
        return ids
    }

    /// Returns the subset of candidate capture IDs that belong exclusively to
    /// fully committed and delivered operations (with NAS receipt and delivered
    /// outbox) and have no unbound payloads, incomplete native changes,
    /// provisional references, or baseline payload references. Archived or
    /// uncommitted operations are never auto-reclaimed. Audit rows in SQLite
    /// remain untouched.
    public func filterReclaimableCommittedCaptureIDs(_ candidates: [String]) throws -> Set<String> {
        let valid = Array(Set(candidates.filter { KernelEncoding.validToken($0) }))
        guard !valid.isEmpty else { return [] }
        var globallyUnsafe = Set<String>()
        for row in try db.rows("SELECT DISTINCT json_extract(payload,'$.captureID') FROM native_payloads WHERE operation_id IS NULL") {
            if let id = row[0] { globallyUnsafe.insert(id) }
        }
        for row in try db.rows("""
            SELECT DISTINCT json_extract(np.payload,'$.captureID')
              FROM native_changes nc
              JOIN native_payloads np ON np.id=json_extract(nc.payload,'$.payloadID')
             WHERE nc.complete=0
            """) {
            if let id = row[0] { globallyUnsafe.insert(id) }
        }
        var reclaimable = Set<String>()
        for offset in stride(from: 0, to: valid.count, by: 400) {
            let batch = Array(valid[offset..<min(offset + 400, valid.count)]).filter { !globallyUnsafe.contains($0) }
            guard !batch.isEmpty else { continue }
            let placeholders = batch.map { _ in "?" }.joined(separator: ",")
            let params = batch.map { SQLValue.text($0) }
            var owned = Set(try db.rows("SELECT DISTINCT capture_id FROM protected_captures WHERE capture_id IN (\(placeholders))", params).compactMap { $0[0] })
            guard !owned.isEmpty else { continue }
            for row in try db.rows("""
                SELECT DISTINCT pc.capture_id
                  FROM protected_captures pc
                  JOIN operations o ON o.id=pc.operation_id
                  LEFT JOIN outbox b ON b.operation_id=o.id
                 WHERE pc.capture_id IN (\(placeholders))
                   AND (o.state!='committed' OR o.receipt IS NULL OR COALESCE(b.delivered,0)!=1)
                """, params) {
                if let id = row[0] { owned.remove(id) }
            }
            guard !owned.isEmpty else { continue }
            for row in try db.rows("""
                SELECT capture_name FROM provisional_capture_slots WHERE capture_name IN (\(placeholders))
                UNION
                SELECT capture_name FROM provisional_capture_retirements WHERE capture_name IN (\(placeholders))
                """, params + params) {
                if let id = row[0] { owned.remove(id) }
            }
            guard !owned.isEmpty else { continue }
            for row in try db.rows("""
                SELECT DISTINCT pc.capture_id
                  FROM protected_captures pc
                  JOIN operations o ON o.id=pc.operation_id
                  JOIN baseline_intents bi ON bi.object_id=o.object_id
                 WHERE pc.capture_id IN (\(placeholders))
                   AND (json_extract(bi.payload,'$.observation.protectedPayloadID') IS NOT NULL
                        OR json_extract(bi.payload,'$.observation.nativeCallbackPayloadID') IS NOT NULL)
                """, params) {
                if let id = row[0] { owned.remove(id) }
            }
            reclaimable.formUnion(owned)
        }
        return reclaimable
    }

    public func isCaptureSafeToReclaim(_ captureID: String) throws -> Bool {
        try filterReclaimableCommittedCaptureIDs([captureID]).contains(captureID)
    }
    public func requestDigest(_ operation: KernelOperation) throws -> String {
        struct Binding: Encodable { let scope: String; let operation: KernelOperation }
        return try KernelEncoding.digest(Binding(scope: scopeID, operation: operation))
    }

    /// Retires scheduling only. Native/system work and NAS state are not reset.
    /// Unknown or in-flight remote results must be reconciled before retirement.
    public func retireSchedulingEpoch() throws -> Int64 {
        try db.transaction {
            guard try db.scalar("SELECT COUNT(*) FROM operations WHERE state IN ('leased','sent','uncertain','checking')") == "0" else { throw KernelError.inFlight }
            let epoch = try currentEpoch()
            guard epoch < Int64.max else { throw KernelError.invalidInput }
            try db.execute("UPDATE operations SET state='archived' WHERE epoch=? AND state IN ('ready','conflict')", [.integer(epoch)])
            try db.execute("UPDATE kernel_identity SET epoch=epoch+1 WHERE slot=1")
            return epoch + 1
        }
    }

    @discardableResult
    func verify(_ lease: KernelLease, states: [String]) throws -> String {
        guard lease.epoch == (try currentEpoch()),
              let row = try db.rows("SELECT state,owner,token,payload FROM operations WHERE id=? AND epoch=?", [.text(lease.operation.id), .integer(lease.epoch)]).first,
              let state = row[0], states.contains(state), row[1] == lease.owner, row[2] == lease.token,
              row[3] == (try KernelEncoding.encode(lease.operation)) else { throw KernelError.staleLease }
        return state
    }
    private func currentEpoch() throws -> Int64 {
        guard let value = try db.scalar("SELECT epoch FROM kernel_identity WHERE slot=1").flatMap(Int64.init) else { throw KernelError.schemaMismatch }
        return value
    }
    func retainCapture(_ capture: String?, operation: String) throws {
        if let capture { try db.execute("INSERT OR IGNORE INTO protected_captures VALUES(?,?)", [.text(operation), .text(capture)]) }
    }
}

private extension SQLiteConnection {
    /// SQLite normalizes stored CREATE text. Validate against its own normalized
    /// representation using an in-memory database, not a brittle whitespace test.
    static func schemaDefinitions(_ schema: String) throws -> [[String?]] {
        var handle: OpaquePointer?
        guard sqlite3_open(":memory:", &handle) == SQLITE_OK, let handle else { throw KernelError.schemaMismatch }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else { throw KernelError.schemaMismatch }
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT name,sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' AND type IN ('table','index','trigger') ORDER BY name", -1, &query, nil) == SQLITE_OK, let query else { throw KernelError.schemaMismatch }
        defer { sqlite3_finalize(query) }
        var rows: [[String?]] = []
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return rows }
            guard step == SQLITE_ROW else { throw KernelError.schemaMismatch }
            rows.append((0..<2).map { sqlite3_column_text(query, Int32($0)).map { String(cString: $0) } })
        }
    }
}

import SQLite3
