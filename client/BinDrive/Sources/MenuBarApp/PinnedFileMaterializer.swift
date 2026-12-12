import Foundation
import Darwin
import BinDriveCore

/// Pin repair can spend time scanning a large catalog. Keep that work on a
/// separate actor/connection so the sync kernel's catalog actor remains free;
/// both connections still reserve under the same SQLite transaction fence.
actor PinnedRepairStoreProvider {
    private let open: @Sendable () async throws -> MetadataStore
    private var cached: MetadataStore?
    private var opening: (id: UUID, task: Task<MetadataStore, Error>)?

    init(open: @escaping @Sendable () async throws -> MetadataStore = {
        try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(domainIdentifier: BinDrivePaths.nasDomainIdentifier))
    }) { self.open = open }

    func store() async throws -> MetadataStore {
        if let cached { return cached }
        let current: (id: UUID, task: Task<MetadataStore, Error>)
        if let opening { current = opening }
        else {
            current = (UUID(), Task { try await open() })
            opening = current
        }
        do {
            let value = try await current.task.value
            if opening?.id == current.id { cached = value; opening = nil }
            return value
        } catch {
            if opening?.id == current.id { opening = nil }
            throw error
        }
    }
}

/// File Provider invokes its completion on an arbitrary XPC queue. Keep the
/// entire callback chain nonisolated; inheriting AppModel's MainActor here
/// traps when the system replies off the main queue.
enum PinnedSystemDownload {
    static func start(
        download: @escaping @Sendable (@escaping @Sendable (Error?) -> Void) -> Void,
        resolve: @escaping @Sendable (@escaping @Sendable (URL?, Error?) -> Void) -> Void,
        completion: @escaping @Sendable (URL?, Error?) -> Void
    ) {
        download { @Sendable error in
            if let error { completion(nil, error); return }
            resolve(completion)
        }
    }
}

/// A user's persistent offline request must not depend on discretionary
/// background download scheduling (for example on a phone hotspot).
final class PinnedFileMaterializer: @unchecked Sendable {
    private let coordinator = NSFileCoordinator(filePresenter: nil)
    private let url: URL
    private let expectedSize: Int64
    private let timeoutSeconds: TimeInterval

    /// Scale timeout with file size so a stalled small file or `.pkgf`
    /// placeholder never head-of-line blocks the pinned repair queue for 10 min.
    static func timeoutSeconds(forExpectedSize expectedSize: Int64) -> TimeInterval {
        let clampedBytes = Double(max(0, expectedSize))
        return min(600, max(45, 45 + clampedBytes / (256 * 1024)))
    }

    init(url: URL, expectedSize: Int64, timeoutSeconds: TimeInterval? = nil) {
        self.url = url
        self.expectedSize = expectedSize
        self.timeoutSeconds = timeoutSeconds ?? Self.timeoutSeconds(forExpectedSize: expectedSize)
    }

    @MainActor func materialize() async throws {
        defer { coordinator.cancel() }
        let timeout = timeoutSeconds
        try await withTaskCancellationHandler {
            try await BoundedCallback.wait(seconds: timeout) { completion in
                DispatchQueue.global(qos: .utility).async { completion(self.read()) }
            }
        } onCancel: { self.coordinator.cancel() }
    }

    private func read() -> Error? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // The native request may have finished before we resolve its URL.
        // A metadata-only check avoids reopening a file that is already local.
        var resident = stat()
        if lstat(url.path, &resident) == 0, (resident.st_mode & S_IFMT) == S_IFREG,
           resident.st_flags & UInt32(SF_DATALESS) == 0, resident.st_size == expectedSize { return nil }
        var coordinationError: NSError?
        var readError: Error?
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readableURL in
            do {
                let handle = try FileHandle(forReadingFrom: readableURL)
                defer { try? handle.close() }
                // Trigger File Provider's normal foreground fetch, but don't
                // read the whole file into RAM or expose its contents.
                _ = try handle.read(upToCount: 1)
                var info = stat()
                guard lstat(readableURL.path, &info) == 0,
                      info.st_flags & UInt32(SF_DATALESS) == 0,
                      info.st_size == expectedSize else { throw CocoaError(.fileReadUnknown) }
            } catch { readError = error }
        }
        return coordinationError ?? readError
    }
}
