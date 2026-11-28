import Foundation
import Darwin
import BinDriveCore

/// Classifies durable filesystem candidates before capturing any body. The
/// native provider still owns modifications/deletes of known remote objects;
/// this lane discovers missing local creations, not every hydration event.
public actor LocalUploadDiscovery {
    public enum Outcome: Sendable {
        case idle, handled, deferred, captured(LocalUploadIntent), directoryQueued
    }
    private let store: MetadataStore
    private let journal: LocalUploadIntentJournal
    private let scopeID: String
    private let root: URL
    private let rootKey: String
    private let captures: URL
    private let reconcileAllFiles: Bool
    private let mayRun: @Sendable () -> Bool

    public init(store: MetadataStore, journal: LocalUploadIntentJournal, scopeID: String,
                root: URL, rootKey: String, captures: URL, reconcileAllFiles: Bool = false,
                mayRun: @escaping @Sendable () -> Bool = { true }) {
        self.store = store; self.journal = journal; self.scopeID = scopeID
        self.reconcileAllFiles = reconcileAllFiles
        self.root = root; self.rootKey = rootKey; self.captures = captures; self.mayRun = mayRun
    }

    public func runOne(realtimeOnly: Bool = false, eventFence: UInt64? = nil, priorityEpoch: Int64? = nil) async throws -> Outcome {
        guard mayRun(), !Task.isCancelled else { return .idle }
        let root = root
        let actualRoot = try await LocalFileWork.run {
            try LocalUploadSnapshotter.metadata(root: root, relativePath: "")
        }
        guard actualRoot.kind == .directory, actualRoot.identity == rootKey else { throw LocalUploadExecutionIssue.scopeChanged }
        guard let observation = try await journal.claimFileObservation(rootKey: rootKey, realtimeOnly: realtimeOnly, afterEventID: realtimeOnly ? eventFence : nil) else { return .idle }
        let path = observation.relativePath
        let fresh = eventFence.map { observation.priorityEventID > $0 } ?? observation.isLive
        do {
            guard mayRun() else { throw CancellationError() }
            try Task.checkCancellation()
            let local = try await LocalFileWork.run {
                try LocalUploadSnapshotter.metadata(root: root, relativePath: path)
            }
            // In particular, do not clone/read a placeholder in response to its
            // create/metadata events. Its own native request will materialize it.
            guard !local.isDataless, local.kind != .other else {
                try await journal.finishFileObservation(observation, rootKey: rootKey, detail: "placeholder or unsupported local object; no body read")
                return .handled
            }
            if local.kind == .directory {
                if !path.isEmpty, let known = try await store.item(relativePath: path), known.isFolder,
                   try await journal.parentAvailabilityRevision(relativePath: path) == 0 {
                    try await journal.parentDirectoryAvailable(rootKey: rootKey, relativePath: path)
                }
                // Persist the local namespace before any parent NAS request.
                // Offline directories must not prevent discovery/capture of
                // their children. A revision receipt avoids rescanning the
                // same directory on every network retry.
                if try await !journal.directoryChildrenRecorded(observation, rootKey: rootKey) {
                    let parentID = path.isEmpty ? try await store.rootID() : try await store.item(relativePath: path)?.id
                    let knownFiles = if let parentID, !reconcileAllFiles { try await store.knownChildFileNameKeys(parentID: parentID) } else { Set<String>() }
                    let names = try await LocalFileWork.run {
                        try LocalUploadSnapshotter.childNames(root: root, relativePath: path, expected: local)
                    }
                    for offset in stride(from: 0, to: names.count, by: 256) {
                        try Task.checkCancellation()
                        let children = names[offset..<min(offset + 256, names.count)].filter {
                            !NASUploadPolicy.keepsLocalOnly(name: $0, isFolder: false) &&
                                !knownFiles.contains($0.precomposedStringWithCanonicalMapping.lowercased())
                        }.map { LocalFileEvent(relativePath: path.isEmpty ? $0 : path + "/" + $0,
                            eventID: observation.eventID, flags: 0, isLive: observation.isLive,
                            priorityEventID: observation.priorityEventID) }
                        try await journal.recordFileEvents(children, rootKey: rootKey, through: observation.eventID)
                    }
                    try await journal.recordDirectoryChildren(observation, rootKey: rootKey)
                }
                if !path.isEmpty, try await store.item(relativePath: path) == nil {
                    let parentPath = (path as NSString).deletingLastPathComponent
                    if !parentPath.isEmpty,
                       let parent = try await store.item(relativePath: parentPath), parent.isFolder,
                       try await journal.parentAvailabilityRevision(relativePath: parentPath) == 0 {
                        try await journal.parentDirectoryAvailable(rootKey: rootKey, relativePath: parent.relativePath)
                    }
                    if !parentPath.isEmpty, try await store.item(relativePath: parentPath) == nil {
                        try await journal.requestDirectoryObservation(relativePath: parentPath, rootKey: rootKey)
                    }
                    let intent = LocalDirectoryIntent(scopeID: scopeID, rootKey: rootKey, relativePath: path, localIdentity: local.identity)
                    try await journal.enqueueDirectory(intent, realtime: fresh, eventID: observation.priorityEventID)
                    try await journal.finishFileObservation(observation, rootKey: rootKey,
                        detail: "directory intent durably queued; discovery has no network dependency")
                    return .directoryQueued
                }
                try await journal.finishFileObservation(observation, rootKey: rootKey)
                return .handled
            }
            if let captured = try await journal.capturedIntent(relativePath: path, sourceGeneration: local.generation) {
                try await journal.admitReconciledCapture(captured)
                try await journal.finishFileObservation(observation, rootKey: rootKey,
                    detail: "current local generation reconciled with retained capture")
                return try await journal.state(of: captured.id) == "remoteCommitted" ? .handled : .captured(captured)
            }
            if try await store.item(relativePath: path) != nil {
                let owned = try await store.fileGenerationRecord(scopeID: scopeID, relativePath: path)
                guard owned?.rootIdentity == rootKey, owned?.localIdentity == local.identity,
                      owned?.baseline?.hasMutationAuthority == true else {
                    try await journal.finishFileObservation(observation, rootKey: rootKey, detail: "known remote identity without shared generation ownership; native modification/hydration lane")
                    return .handled
                }
                if owned?.baseline?.sourceGeneration == local.generation {
                    try await journal.finishFileObservation(observation, rootKey: rootKey, detail: "already confirmed local generation; no new capture")
                    return .handled
                }
            }
            if try await journal.capturedIntent(relativePath: path, sourceGeneration: local.generation) != nil {
                try await journal.finishFileObservation(observation, rootKey: rootKey,
                    detail: "exact local generation already captured; reuse durable ownership without recloning")
                return .handled
            }
            let scope = scopeID, captures = captures
            let intent = try await LocalFileWork.run {
                try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: path, storage: captures, expectedRootIdentity: self.rootKey)
            }
            let retained = try await journal.enqueue(intent, isLive: fresh, priorityEpoch: fresh ? priorityEpoch : nil)
            if retained.snapshotName != intent.snapshotName {
                // This exact UUID capsule was just created here, never a user
                // path or the canonical capsule already owned by the journal.
                let redundant = captures.appendingPathComponent(intent.snapshotName)
                var value = stat()
                if lstat(redundant.path, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
                   value.st_nlink == 1, value.st_uid == geteuid() {
                    try FileManager.default.removeItem(at: redundant)
                }
            }
            try await journal.finishFileObservation(observation, rootKey: rootKey)
            return .captured(retained)
        } catch {
            let gone: Bool
            if case LocalUploadCaptureError.system(ENOENT) = error { gone = true } else { gone = false }
            if gone { try await journal.suspendUploadsBelowMissingPath(path) }
            let excluded: Bool
            if case LocalUploadCaptureError.unsafePath = error { excluded = true } else { excluded = false }
            if case LocalUploadCaptureError.dataless = error {
                try await journal.finishFileObservation(observation, rootKey: rootKey,
                    detail: "cloud-only ancestor; no traversal or body read; retained captures unchanged")
                return .handled
            }
            let failure = error as NSError
            let explanation = gone ? "本地路径已移除或移动；未读取正文" : excluded ? "本地路径不适合捕获；未读取正文" : "等待本地发现重试"
            try await journal.finishFileObservation(observation, rootKey: rootKey,
                detail: "\(explanation)：\(failure.domain) (\(failure.code))",
                retryAt: gone || excluded ? nil : Date().addingTimeInterval(15))
            return gone || excluded ? .handled : .deferred
        }
    }
}
