import Foundation
import Darwin
import BinDriveCore

/// Directory network work has its own durable admission and ownership. The
/// filesystem discovery lane never waits for NAS creation/acknowledgement.
public actor LocalDirectoryExecutor {
    public enum Outcome: Sendable { case idle, deferred, blocked, committed(RemoteDriveItem) }
    private let backend: any NASNewFileBackend
    private let store: MetadataStore
    private let journal: LocalUploadIntentJournal
    private let root: URL
    private let rootKey: String
    private let scope: String
    private let mayRun: @Sendable () -> Bool
    private let transport: LocalUploadTransport?

    public init(backend: any NASNewFileBackend, store: MetadataStore, journal: LocalUploadIntentJournal,
                root: URL, rootKey: String, scope: String, transport: LocalUploadTransport? = nil,
                mayRun: @escaping @Sendable () -> Bool = { true }) {
        self.backend = backend; self.store = store; self.journal = journal
        self.root = root; self.rootKey = rootKey; self.scope = scope; self.transport = transport; self.mayRun = mayRun
    }

    public func runOne(realtimeOnly: Bool = false, afterEventID: UInt64? = nil) async throws -> Outcome {
        guard mayRun(), !Task.isCancelled else { return .idle }
        if let transport, !(await transport.mayStartNetworkWork()) { return .idle }
        guard let lease = try await journal.claimDirectory(rootKey: rootKey, realtimeOnly: realtimeOnly, afterEventID: afterEventID) else { return .idle }
        let intent = lease.intent
        let parentPath = (intent.relativePath as NSString).deletingLastPathComponent
        var parentRevision: Int64?
        do {
            guard mayRun(), !Task.isCancelled else { throw CancellationError() }
            guard intent.scopeID == scope, await backend.newFileScopeID == scope,
                  intent.rootKey == rootKey, let rootID = try await store.rootID() else { throw LocalUploadExecutionIssue.scopeChanged }
            let metadata = try await LocalFileWork.run {
                guard try LocalUploadSnapshotter.metadata(root: self.root, relativePath: "").identity == self.rootKey
                    else { throw LocalUploadExecutionIssue.scopeChanged }
                return try LocalUploadSnapshotter.metadata(root: self.root, relativePath: intent.relativePath)
            }
            guard metadata.kind == .directory, !metadata.isDataless, metadata.identity == intent.localIdentity else {
                throw NASDirectoryCommitError.localDirectoryChanged
            }
            // A native creation may have already published this namespace.
            // Do not issue a second create or merge arbitrary NAS lookup results.
            if let known = try await store.item(relativePath: intent.relativePath), known.isFolder {
                try await journal.finishDirectory(lease, detail: "catalog identity acknowledged by native lane", publishParent: true)
                return .committed(known)
            }
            parentRevision = try await journal.parentAvailabilityRevision(relativePath: parentPath)
            let parent: RemoteDriveItem?
            if parentPath.isEmpty { parent = nil }
            else {
                guard let known = try await store.item(relativePath: parentPath), known.isFolder else {
                    throw NASDirectoryCommitError.parentNotReady
                }
                if let remote = try await backend.itemAtExactPath(relativePath: parentPath), remote.isFolder {
                    guard remote.relativePath == parentPath, try await store.resolvingNASIdentity(remote).id == known.id else { throw NASDirectoryCommitError.parentNotReady }
                    parent = known
                } else {
                    // Absence at an old path does not prove it was not moved.
                    // Keep the child intent until its parent is reconciled.
                    throw NASDirectoryCommitError.parentNotReady
                }
            }
            guard mayRun(), !Task.isCancelled else { throw CancellationError() }
            let created = try await NASDirectoryCommitter.commit(backend: backend, store: store, journal: journal,
                parent: parent, name: (intent.relativePath as NSString).lastPathComponent,
                context: LocalDirectoryContext(root: root, rootKey: rootKey,
                    relativePath: intent.relativePath, localIdentity: intent.localIdentity))
            let effective = try await store.applyNASCreation(created.rebased(parentID: parent?.id ?? rootID,
                policy: parent?.availabilityPolicy ?? .cloudOnly), creationRequestID: "local-directory:" + intent.localIdentity)
            try await journal.finishDirectory(lease, publishParent: true)
            return .committed(effective)
        } catch {
            NSLog("BinDrive dirExec fail path=%@ error=%@", intent.relativePath,
                  String(describing: type(of: error)) + ":" + String(describing: error))
            let dependency = (error as? NASDirectoryCommitError) == .parentNotReady
            if let issue = error as? NASDirectoryCommitError, issue == .ownershipUncertain {
                try await journal.finishDirectory(lease, detail: issue.errorDescription, blocked: true)
                return .blocked
            }
            let held: Bool
            if let issue = error as? NASDirectoryCommitError {
                held = [.ownershipUncertain, .removedOwnedDirectory, .localDirectoryChanged].contains(issue)
            } else if case SynologyNASError.api(414) = error { held = true }
            else if case SynologyNASError.invalidPath = error { held = true }
            else if case LocalUploadCaptureError.system(ENOENT) = error { held = true }
            else if let issue = error as? LocalUploadExecutionIssue { held = issue == .scopeChanged }
            else { held = false }
            let detail: String
            if let issue = error as? NASDirectoryCommitError { detail = issue.errorDescription ?? "目录状态等待核对" }
            else if case LocalUploadCaptureError.system(ENOENT) = error { detail = "原本地目录已移动或删除，等待命名空间核对，未创建旧路径" }
            else if LocalUploadTransport.isConnectionFailure(error) { detail = "等待 NAS 连接恢复，目录意图和子文件已保留" }
            else { let ns = error as NSError; detail = "目录提交等待重试：\(ns.domain) (\(ns.code))" }
            try await journal.finishDirectory(lease, detail: detail,
                retryAt: held ? nil : Date().addingTimeInterval(15), blocked: held,
                parentPath: dependency ? parentPath : nil, parentRevision: parentRevision)
            return held ? .blocked : .deferred
        }
    }
}
