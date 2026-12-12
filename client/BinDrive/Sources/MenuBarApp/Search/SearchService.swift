import Foundation
import BinDriveCore

actor SearchService {
    private let customService = CustomSearchService()

    func search(_ query: LauncherQuery) async throws -> [LauncherResult] {
        if case let .custom(providerID, term) = query {
            guard let provider = CustomSearchStore.scan().providers.first(where: { $0.id == providerID }) else { return [] }
            guard term.count >= provider.minQueryLength else { return [] }
        } else if query.term.count < 2 { return [] }
        switch query {
        case let .name(term):
            async let local = metadataSearch(term: term, contents: false)
            async let remote = remoteNameSearch(term: term)
            // Spotlight and the cached NAS catalog are independent sources.
            let localResults = try? await local
            try Task.checkCancellation()
            do {
                let remoteResults = try await remote
                try Task.checkCancellation()
                return deduplicate((localResults ?? []) + remoteResults)
            } catch {
                try Task.checkCancellation()
                guard let localResults, !(error is CancellationError) else { throw error }
                return localResults
            }
        case let .contents(term):
            return try await metadataSearch(term: term, contents: true)
        case let .custom(providerID, term):
            let response = try await customService.request(providerID: providerID, operation: "search", query: term)
            var seen = Set<String>()
            return (response.items ?? []).filter { !$0.id.isEmpty && seen.insert($0.id).inserted }.prefix(40).map {
                LauncherResult(id: "custom-\(providerID)-\($0.id)", title: $0.title, subtitle: $0.subtitle,
                    kind: .custom, url: nil, remotePath: nil, customProviderID: providerID, customItem: $0)
            }
        }
    }


    func performCustomAction(_ result: LauncherResult) async throws -> CustomSearchResponse {
        guard let provider = result.customProviderID, let item = result.customItem, item.actionTitle != nil else {
            throw CustomSearchFailure(text: "该搜索结果没有可执行动作")
        }
        return try await customService.request(providerID: provider, operation: "action", item: item)
    }

    private func remoteNameSearch(term: String) async throws -> [LauncherResult] {
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(
            domainIdentifier: BinDrivePaths.nasDomainIdentifier
        ), readOnly: true)
        return try await store.searchRemoteNames(term, limit: 40).map {
            LauncherResult(id: "nas-\($0.id)", title: $0.name, subtitle: "NAS · \($0.relativePath)",
                           kind: .nasFile, url: nil, remotePath: $0.relativePath)
        }
    }

    private func metadataSearch(term: String, contents: Bool) async throws -> [LauncherResult] {
        let paths = try await Self.runMetadataQuery(term: term, contents: contents)
        return paths.map { path in
            let url = URL(fileURLWithPath: path)
            let isApp = url.pathExtension.lowercased() == "app"
            return LauncherResult(id: "local-" + path, title: url.deletingPathExtension().lastPathComponent,
                                  subtitle: path, kind: isApp ? .application : .localFile,
                                  url: url, remotePath: nil)
        }
    }

    private static func runMetadataQuery(term: String, contents: Bool) async throws -> [String] {
        let cancellation = MetadataQueryCancellation()
        return try await withTaskCancellationHandler {
            let paths = try await Task.detached(priority: .userInitiated) {
                let escaped = term.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                let attribute = contents ? "kMDItemTextContent" : "kMDItemFSName"
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
                process.arguments = ["-0", "\(attribute) == \"*\(escaped)*\"cd"]
                return try collectPaths(from: process, limit: 60, cancellation: cancellation)
            }.value
            try Task.checkCancellation()
            return paths
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// Drain stdout while the child runs. Waiting first deadlocks once mdfind
    /// fills the pipe; a broad query must also stop after the results we show.
    nonisolated static func collectPaths(
        from process: Process, limit: Int, cancellation: MetadataQueryCancellation? = nil
    ) throws -> [String] {
        guard limit > 0 else { return [] }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        if let cancellation {
            try cancellation.launch(process)
        } else {
            try process.run()
        }
        defer { cancellation?.finish() }
        var paths: [String] = []
        var pending = Data()
        while let chunk = try pipe.fileHandleForReading.read(upToCount: 8_192), !chunk.isEmpty {
            pending.append(chunk)
            while let separator = pending.firstIndex(of: 0) {
                let path = String(decoding: pending[..<separator], as: UTF8.self)
                pending.removeSubrange(...separator)
                if !path.isEmpty { paths.append(path) }
                if paths.count == limit {
                    if process.isRunning { process.terminate() }
                    pipe.fileHandleForReading.closeFile()
                    process.waitUntilExit()
                    return paths
                }
            }
        }
        pipe.fileHandleForReading.closeFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return [] }
        if !pending.isEmpty { paths.append(String(decoding: pending, as: UTF8.self)) }
        return paths
    }

    private func deduplicate(_ values: [LauncherResult]) -> [LauncherResult] {
        let order: [LauncherResultKind: Int] = [.application: 0, .localFile: 1, .nasFile: 2]
        // Sort before merging so a File Provider item wins over the matching
        // NAS index row and remains directly openable from its local URL.
        let preferred = values.sorted { lhs, rhs in
            (order[lhs.kind] ?? 9, lhs.title.count) < (order[rhs.kind] ?? 9, rhs.title.count)
        }
        var seen = Set<String>()
        return Array(preferred.filter { seen.insert(Self.canonicalKey(for: $0)).inserted }.prefix(40))
    }

    nonisolated static func canonicalKey(for result: LauncherResult) -> String {
        if let remotePath = result.remotePath { return "nas:" + normalizedRelativePath(remotePath) }
        guard let url = result.url else { return result.id }
        let components = url.standardizedFileURL.pathComponents
        if let rootIndex = components.firstIndex(where: { $0.caseInsensitiveCompare("BinDrive-BinDrive") == .orderedSame }),
           rootIndex + 1 < components.count {
            return "nas:" + normalizedRelativePath(components[(rootIndex + 1)...].joined(separator: "/"))
        }
        return "local:" + url.standardizedFileURL.path.precomposedStringWithCanonicalMapping.lowercased()
    }

    private nonisolated static func normalizedRelativePath(_ path: String) -> String {
        path.removingPercentEncoding?.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
            .precomposedStringWithCanonicalMapping.lowercased()
        ?? path.precomposedStringWithCanonicalMapping.lowercased()
    }
}

/// Coordinates cancellation with Process.run(), including the race where the
/// query is cancelled immediately before the subprocess starts.
final class MetadataQueryCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return cancelled
    }

    func launch(_ process: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw CancellationError() }
        try process.run()
        self.process = process
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        lock.unlock()
        if running?.isRunning == true { running?.terminate() }
    }

    func finish() {
        lock.lock()
        process = nil
        lock.unlock()
    }
}
