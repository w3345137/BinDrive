import Foundation
import OSLog
import SQLite3
import Darwin

public enum KernelError: Error, Equatable {
    case invalidInput, wrongScope, schemaMismatch, conflict, staleLease, unknownOperation
    case inFlight, unverifiedReceipt, notReady, busy, sqlite(Int32), unsafeDatabase
}

enum SQLValue { case text(String), integer(Int64), null }

/// Only the owning actor accesses this connection after construction.
final class SQLiteConnection: @unchecked Sendable {
    private static let log = Logger(subsystem: "com.workbuddy.bindrive", category: "KernelSQLite")
    let raw: OpaquePointer
    init(url: URL, create: Bool) throws {
        if create {
            let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw KernelError.unsafeDatabase }
            defer { Darwin.close(fd) }
            guard fsync(fd) == 0 else { throw KernelError.unsafeDatabase }
            let parent = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard parent >= 0 else { throw KernelError.unsafeDatabase }
            defer { Darwin.close(parent) }
            guard fsync(parent) == 0 else { throw KernelError.unsafeDatabase }
        }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw KernelError.unsafeDatabase
        }
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw KernelError.sqlite(result)
        }
        raw = handle
        sqlite3_busy_timeout(raw, 10_000)
        try execute("PRAGMA foreign_keys=ON")
        // WAL is enabled only after scope/schema validation by the caller.
    }
    deinit { sqlite3_close(raw) }

    func execute(_ sql: String, _ values: [SQLValue] = []) throws {
        let query = try prepare(sql, values); defer { sqlite3_finalize(query) }
        var step = sqlite3_step(query)
        while step == SQLITE_ROW { step = sqlite3_step(query) }
        guard step == SQLITE_DONE else { throw error(step) }
    }
    func script(_ sql: String) throws {
        let result = sqlite3_exec(raw, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw error(result) }
    }
    func rows(_ sql: String, _ values: [SQLValue] = []) throws -> [[String?]] {
        let query = try prepare(sql, values); defer { sqlite3_finalize(query) }
        var rows: [[String?]] = []
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return rows }
            guard step == SQLITE_ROW else { throw error(step) }
            rows.append((0..<sqlite3_column_count(query)).map { index in
                sqlite3_column_text(query, index).map { String(cString: $0) }
            })
        }
    }
    func scalar(_ sql: String, _ values: [SQLValue] = []) throws -> String? { try rows(sql, values).first?.first ?? nil }
    func transaction<T>(caller: StaticString = #function, _ body: () throws -> T) throws -> T {
        do { try execute("BEGIN IMMEDIATE") }
        catch KernelError.busy {
            // Only the static call site is logged; paths, bound parameters and
            // payloads never enter the diagnostic.
            Self.log.notice("writer busy at \(String(describing: caller), privacy: .public)")
            throw KernelError.busy
        }
        let acquired = ProcessInfo.processInfo.systemUptime
        var committing: TimeInterval?
        defer {
            let finished = ProcessInfo.processInfo.systemUptime
            if finished - acquired >= 0.5 {
                let workMS = Int(((committing ?? finished) - acquired) * 1000)
                let commitMS = Int((finished - (committing ?? finished)) * 1000)
                Self.log.notice("slow writer at \(String(describing: caller), privacy: .public) workMs=\(workMS) commitMs=\(commitMS)")
            }
        }
        do {
            let result = try body()
            committing = ProcessInfo.processInfo.systemUptime
            try execute("COMMIT")
            return result
        }
        catch { try? execute("ROLLBACK"); throw error }
    }
    var changes: Int { Int(sqlite3_changes(raw)) }
    var lastID: Int64 { sqlite3_last_insert_rowid(raw) }
    private func prepare(_ sql: String, _ values: [SQLValue]) throws -> OpaquePointer {
        var query: OpaquePointer?
        let result = sqlite3_prepare_v2(raw, sql, -1, &query, nil)
        guard result == SQLITE_OK, let query else { throw error(result) }
        do {
            guard sqlite3_bind_parameter_count(query) == values.count else { throw KernelError.invalidInput }
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1)
                let result: Int32
                switch value {
                case let .text(text): result = text.withCString { sqlite3_bind_text(query, index, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                case let .integer(number): result = sqlite3_bind_int64(query, index, number)
                case .null: result = sqlite3_bind_null(query, index)
                }
                guard result == SQLITE_OK else { throw error(result) }
            }
            return query
        } catch { sqlite3_finalize(query); throw error }
    }
    private func error(_ code: Int32) -> KernelError {
        code & 0xff == SQLITE_BUSY || code & 0xff == SQLITE_LOCKED ? .busy : .sqlite(code)
    }
}
