import Foundation
import BinDriveCore

public enum NASDirectoryMoveReconciler {
    public static func reconcile(backend: any NASNewFileBackend, store: MetadataStore,
                                 journal: LocalUploadIntentJournal, parent: RemoteDriveItem?,
                                 context: LocalDirectoryContext) async throws -> RemoteDriveItem? {
        let candidates = try await journal.directoryMoveCandidates(rootKey: context.rootKey,
            localIdentity: context.localIdentity, excludingPath: context.relativePath)
        guard !candidates.isEmpty else { return nil }
        guard candidates.count == 1, let candidate = candidates.first,
              let original = candidate.receipt.remote, original.isFolder,
              original.createdAt != nil else { throw NASDirectoryCommitError.ownershipUncertain }
        let oldPath = original.relativePath
        let newPath = context.relativePath
        guard let rootID = try await store.rootID() else { throw NASDirectoryCommitError.parentNotReady }
        let parentID = parent?.id ?? rootID
        guard try await localMoveIsCurrent(context, oldPath: oldPath) else {
            throw NASDirectoryCommitError.ownershipUncertain
        }

        let source = try await backend.itemAtExactPath(relativePath: oldPath)
        let destination = try await backend.itemAtExactPath(relativePath: newPath)
        let pending = try await store.namespaceOperation(itemID: original.id)
        let catalog = try await store.item(id: original.id)
        if let source {
            guard NASDirectoryCommitter.matchesOwnedDirectory(source, receipt: candidate.receipt),
                  destination == nil else { throw NASDirectoryCommitError.ownershipUncertain }
        } else {
            guard let destination, destination.isFolder, !destination.isDeleted,
                  destination.createdAt == original.createdAt else {
                throw NASDirectoryCommitError.ownershipUncertain
            }
            let recoverable = pending?.stepTargetPath == newPath || pending?.current.relativePath == newPath
            guard recoverable || catalog?.relativePath == newPath else {
                throw NASDirectoryCommitError.ownershipUncertain
            }
            if pending == nil {
                let moved = destination.rebased(id: original.id, parentID: parentID,
                    policy: original.availabilityPolicy)
                try await journal.rebindDirectoryAfterConfirmedMove(rootKey: context.rootKey,
                    from: oldPath, to: newPath, localIdentity: context.localIdentity, remote: moved)
                return moved
            }
        }

        let moved: RemoteDriveItem
        do {
            moved = try await backend.moveDirectory(original, to: parent,
                name: (newPath as NSString).lastPathComponent, store: store, rootID: rootID)
        } catch {
            let moveError = error
            let remaining = try await backend.itemAtExactPath(relativePath: oldPath)
            let confirmed = try await backend.itemAtExactPath(relativePath: newPath)
            guard remaining == nil, let confirmed, confirmed.isFolder, !confirmed.isDeleted,
                  confirmed.createdAt == original.createdAt else { throw moveError }
            moved = confirmed
            NSLog("BinDrive recovered directory move from exact source and destination checks")
        }
        guard moved.isFolder, !moved.isDeleted, moved.relativePath == newPath,
              moved.createdAt == original.createdAt,
              try await localMoveIsCurrent(context, oldPath: oldPath) else {
            throw NASDirectoryCommitError.invalidResponse
        }
        let effective = moved.rebased(id: original.id, parentID: parentID,
            policy: original.availabilityPolicy)
        try await journal.rebindDirectoryAfterConfirmedMove(rootKey: context.rootKey,
            from: oldPath, to: newPath, localIdentity: context.localIdentity, remote: effective)
        return effective
    }

    private static func localMoveIsCurrent(_ context: LocalDirectoryContext, oldPath: String) async throws -> Bool {
        try await LocalFileWork.run {
            let root = try LocalUploadSnapshotter.metadata(root: context.root, relativePath: "")
            let current = try LocalUploadSnapshotter.metadata(root: context.root, relativePath: context.relativePath)
            guard root.identity == context.rootKey, current.kind == .directory,
                  !current.isDataless, current.identity == context.localIdentity else {
                NSLog("BinDrive directory move local verification failed rootMatch=%d directory=%d materialized=%d identityMatch=%d",
                      root.identity == context.rootKey, current.kind == .directory, !current.isDataless,
                      current.identity == context.localIdentity)
                return false
            }
            do {
                let previous = try LocalUploadSnapshotter.metadata(root: context.root, relativePath: oldPath)
                guard previous.identity != context.localIdentity else {
                    NSLog("BinDrive directory move rejected because the original identity still occupies its old path")
                    return false
                }
                return true
            } catch LocalUploadCaptureError.system(ENOENT) {
                return true
            }
        }
    }
}
