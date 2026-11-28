import Darwin
import Foundation
import FileProvider
import BinDriveCore

enum ReleaseFailureClassifier {
    static func classify(_ error: Error, linkCount: Int) -> (ReleaseIssueReason, NSError) {
        let failure = error as NSError
        // Preserve the underlying OS reason rather than collapsing every error
        // into the outer File Provider envelope. Depth is bounded defensively.
        var chain: [NSError] = [failure]
        var next = failure.userInfo[NSUnderlyingErrorKey] as? NSError
        while let item = next, chain.count < 8 {
            chain.append(item); next = item.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        for item in chain {
            if item.domain == NSFileProviderErrorDomain,
               item.code == NSFileProviderError.Code.unsyncedEdits.rawValue { return (.uploadConfirmation, item) }
            if item.domain == NSPOSIXErrorDomain, item.code == Int(EBUSY) { return (.fileInUse, item) }
            if item.domain == NSPOSIXErrorDomain, item.code == Int(EMLINK) { return (.hardLinksObserved, item) }
        }
        if failure.domain == NSFileProviderErrorDomain,
           failure.code == NSFileProviderError.Code.nonEvictable.rawValue {
            return (linkCount > 1 ? .hardLinksObserved : .systemNotEvictable, failure)
        }
        if failure.domain == NSURLErrorDomain { return (.transient, failure) }
        return (.unknown, failure)
    }

    static func linkCount(at url: URL) -> Int {
        var info = stat()
        return lstat(url.path, &info) == 0 ? Int(info.st_nlink) : 0
    }
}

enum EvictionCompletionVerifier {
    enum VerificationError: LocalizedError {
        case stillMaterialized

        var errorDescription: String? { "系统尚未完成释放空间，已保留请求等待重试" }
    }

    /// Inspect metadata only. Opening the file to check its contents would
    /// immediately download the placeholder we are trying to verify.
    static func isDataless(at url: URL) throws -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if info.st_flags & UInt32(SF_DATALESS) != 0 { return true }
        // A zero-byte regular file has no payload to evict. Do not apply this
        // exception to directories, whose descendants may still be local.
        return info.st_mode & S_IFMT == S_IFREG && info.st_size == 0 && info.st_blocks == 0
    }

    /// Metadata-only probe below the system-provided domain root. Never walk
    /// through a symlink, or into a dataless directory (that would materialize
    /// its namespace just to prove its children have no local payload).
    static func isAlreadyEvicted(root: URL, relativePath: String) throws -> Bool? {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw POSIXError(.ENOENT) // An unavailable domain is not a released file.
        }
        var path = root.path
        for (offset, component) in components.enumerated() {
            path += "/" + component
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT { return true }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if info.st_mode & S_IFMT == S_IFLNK { return nil }
            if info.st_flags & UInt32(SF_DATALESS) != 0 { return true }
            if offset == components.count - 1 {
                return info.st_mode & S_IFMT == S_IFREG && info.st_size == 0 && info.st_blocks == 0
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { return nil }
        }
        return false
    }

    /// Zero-byte files can be both fully local and have no bytes to release.
    /// Keep this fact separate from the eviction completion optimization.
    static func hasLocalBody(at url: URL) throws -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return info.st_mode & S_IFMT == S_IFREG && info.st_flags & UInt32(SF_DATALESS) == 0
    }

    @MainActor static func waitUntilEvicted(
        timeout: TimeInterval = 10,
        pollInterval: Duration = .milliseconds(250),
        check: @MainActor () async throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while true {
            try Task.checkCancellation()
            if try await check() { return }
            guard ContinuousClock.now < deadline else { throw VerificationError.stillMaterialized }
            try await Task.sleep(for: pollInterval)
        }
    }
}

/// A directory-wide changes barrier includes unrelated uploads and conflicts.
/// Native eviction is the per-item safety gate; retry only stale-policy refusal.
@MainActor enum PolicyRefreshEviction {
    static func perform(
        refresh: () async throws -> Void,
        evict: () async throws -> Void,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws {
        let delays: [Duration] = [.milliseconds(150), .milliseconds(300),
                                  .milliseconds(600), .seconds(1), .seconds(2)]
        for attempt in 0...delays.count {
            try Task.checkCancellation()
            do { try await evict(); return }
            catch {
                let failure = error as NSError
                guard failure.domain == NSFileProviderErrorDomain,
                      failure.code == NSFileProviderError.Code.nonEvictable.rawValue,
                      attempt < delays.count else { throw error }
                if attempt == 0 { try await refresh() }
                try await sleep(delays[attempt])
            }
        }
    }
}
