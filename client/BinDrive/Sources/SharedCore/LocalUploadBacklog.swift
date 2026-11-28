import Foundation
import SQLite3

/// Reads how much upload work the journal has already accepted but not started.
/// The dashboard lives in the app process, and opening the journal read-only is
/// cheaper than plumbing live counters across processes.
public enum LocalUploadBacklog {
    public struct Summary: Sendable, Equatable {
        public let files: Int
        public let bytes: Int64
    }

    /// Reads the active scope from the runtime state the engine writes.
    static func currentScope(storageDirectory: URL) -> String? {
        let state = storageDirectory.appendingPathComponent("runtime-state.json")
        guard let data = try? Data(contentsOf: state),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let scope = object["scope"] as? String, !scope.isEmpty else { return nil }
        return scope
    }

    public static func summary(storageDirectory: URL) -> Summary? {
        let database = storageDirectory.appendingPathComponent("uploads.sqlite")
        guard FileManager.default.fileExists(atPath: database.path) else { return nil }
        var raw: OpaquePointer?
        guard sqlite3_open_v2(database.path, &raw, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let raw else {
            sqlite3_close(raw)
            return nil
        }
        defer { sqlite3_close(raw) }
        // The scope predicate is what lets SQLite use the journal index; a bare
        // state filter scanned every historical row and took seconds.
        guard let scope = currentScope(storageDirectory: storageDirectory) else { return nil }
        var statement: OpaquePointer?
        // Only queued rows are counted: leased work already has a transfer row,
        // and retrying work is reported by the transfer table itself.
        let sql = """
            SELECT COUNT(*), COALESCE(SUM(CAST(json_extract(payload,'$.byteCount') AS INTEGER)),0)
              FROM local_upload_intents WHERE scope_id=? AND state='queued'
            """
        guard sqlite3_prepare_v2(raw, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, scope, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return Summary(files: Int(sqlite3_column_int64(statement, 0)),
                       bytes: sqlite3_column_int64(statement, 1))
    }
}
