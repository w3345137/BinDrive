import Foundation
import CryptoKit
import Darwin
import SQLite3

/// Optional, scope-bound migration cache. A hit is an APFS clone whose complete
/// content matches the requested remote digest. Never downloads or byte-copies.
public enum MigrationContentCache {
    public static func restore(root: URL, scope: String, sha256: String, size: Int64, to destination: URL) throws -> Bool {
        guard !scope.isEmpty, size >= 0, sha256.count == 64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              destination.isFileURL else { return false }
        let database = root.appendingPathComponent("index.sqlite")
        var info = stat()
        guard lstat(database.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }; return false
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT path FROM bodies WHERE sha256=? AND size=? AND EXISTS (SELECT 1 FROM identity WHERE slot=1 AND scope=?) LIMIT 1", -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, sha256, -1, transient)
        sqlite3_bind_int64(statement, 2, size)
        sqlite3_bind_text(statement, 3, scope, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return false }
        let path = String(cString: text)
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else { return false }
        var directory = open(root.appendingPathComponent("data").path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        for part in parts.dropLast() {
            let next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { return false }
            close(directory); directory = next
        }
        let source = openat(directory, parts.last!, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else { return false }
        defer { close(source) }
        var sourceInfo = stat()
        guard fstat(source, &sourceInfo) == 0, sourceInfo.st_mode & S_IFMT == S_IFREG,
              sourceInfo.st_flags & 0x40000000 == 0, sourceInfo.st_size == size else { return false }
        let outputDirectory = open(destination.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard outputDirectory >= 0 else { return false }
        defer { close(outputDirectory) }
        // fclonefileat fails if the destination already exists. No overwrite,
        // hard-link mutation, or full-copy fallback is permitted here.
        guard fclonefileat(source, outputDirectory, destination.lastPathComponent, UInt32(CLONE_NOOWNERCOPY)) == 0 else { return false }
        var keep = false
        defer { if !keep { unlinkat(outputDirectory, destination.lastPathComponent, 0) } }
        let fd = openat(outputDirectory, destination.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var cloneInfo = stat()
        guard fstat(fd, &cloneInfo) == 0, cloneInfo.st_mode & S_IFMT == S_IFREG,
              cloneInfo.st_flags & 0x40000000 == 0, cloneInfo.st_size == size,
              cloneInfo.st_ino != sourceInfo.st_ino, cloneInfo.st_nlink == 1 else { return false }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty else { return false }
            hash.update(data: bytes); return true
        }) {}
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else { return false }
        // Do not transplant an old provider's identity into the new domain.
        // Preserve compression/resource-fork attributes, which may carry data.
        let count = flistxattr(fd, nil, 0, 0)
        if count > 0 {
            var names = [CChar](repeating: 0, count: count)
            guard flistxattr(fd, &names, count, 0) == count else { return false }
            for name in names.split(separator: 0).map({ String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }) {
                if name.hasPrefix("com.apple.fileprovider") || name.hasPrefix("com.apple.FileProvider") {
                    guard fremovexattr(fd, name, 0) == 0 else { return false }
                }
            }
        } else if count < 0 { return false }
        keep = true
        return true
    }
}
