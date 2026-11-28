import Foundation
import BinDriveCore

public enum NASDirectoryCommitError: LocalizedError, Equatable {
    case ownershipUncertain, removedOwnedDirectory, localDirectoryChanged, parentNotReady, invalidResponse
    public var errorDescription: String? {
        switch self {
        case .ownershipUncertain: "无法核实同名 NAS 目录属于这次本地创建，已保留双方内容"
        case .removedOwnedDirectory: "此前创建的 NAS 目录已不存在，等待核对，未自动重建或合并"
        case .localDirectoryChanged: "本地目录身份已变化，等待重新核对"
        case .parentNotReady: "父目录尚未完成同步，其他目录继续处理"
        case .invalidResponse: "NAS 目录创建结果尚未核实，未标记完成"
        }
    }
}

/// The physical identity ties a local directory to the positive NAS create
/// response. An existing pathname alone never authorizes a directory merge.
public struct LocalDirectoryContext: Sendable {
    public let root: URL
    public let rootKey: String
    public let relativePath: String
    public let localIdentity: String
    public let access: NASLocalRootAccess?
    public init(root: URL, rootKey: String, relativePath: String, localIdentity: String, access: NASLocalRootAccess? = nil) {
        self.root = root; self.rootKey = rootKey; self.relativePath = relativePath; self.localIdentity = localIdentity
        self.access = access
    }
}

public enum NASDirectoryCommitter {
    public static func matchesOwnedDirectory(_ remote: RemoteDriveItem, receipt: LocalDirectoryCreation) -> Bool {
        guard receipt.state == "created", let original = receipt.remote,
              remote.isFolder, !remote.isDeleted, original.isFolder,
              remote.id == original.id, remote.relativePath == original.relativePath,
              let created = original.createdAt, remote.createdAt == created else { return false }
        // Child writes legitimately change folder mtime/eTag. Creation time,
        // scope and the actual local inode/birth identity form this receipt;
        // unknown server creation time stays unproven, never an implicit merge.
        return true
    }

    public static func commit(backend: any NASNewFileBackend, store: MetadataStore,
                              journal: LocalUploadIntentJournal?, parent: RemoteDriveItem?, name: String,
                              context: LocalDirectoryContext?) async throws -> RemoteDriveItem {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0"),
              SynologyNASService.fileStationSafeName(name) == name,
              parent == nil || parent?.isFolder == true else { throw SynologyNASError.invalidPath(name) }
        let path = [parent?.relativePath ?? "", name].filter { !$0.isEmpty }.joined(separator: "/")
        if let context {
            guard context.relativePath == path, journal != nil else { throw NASDirectoryCommitError.localDirectoryChanged }
            try await validate(context)
        }
        let scope = await backend.newFileScopeID
        if let journal, await journal.namespaceScopeID() != scope { throw LocalUploadExecutionIssue.scopeChanged }
        let key = NASNewFileCommitter.creationLeaseKey(scopeID: scope, relativePath: path)
        return try await store.withOperationLease(itemID: key) {
            try Task.checkCancellation()
            if let context, let journal,
               let moved = try await NASDirectoryMoveReconciler.reconcile(backend: backend,
                   store: store, journal: journal, parent: parent, context: context) {
                return moved
            }
            let receipt: LocalDirectoryCreation?
            if let context, let journal {
                receipt = try await journal.directoryCreation(rootKey: context.rootKey, relativePath: path, localIdentity: context.localIdentity)
            } else { receipt = nil }
            if let existing = try await backend.itemAtExactPath(relativePath: path) {
                if let receipt {
                    guard matchesOwnedDirectory(existing, receipt: receipt) else { throw NASDirectoryCommitError.ownershipUncertain }
                } else {
                    // Existing directories enter the v2 kernel through an
                    // explicit baseline import. A matching pathname is not a
                    // positive creation receipt for this legacy writer.
                    throw SynologyNASError.api(414)
                }
                if let context { try await validate(context) }
                return existing
            }
            if receipt?.state == "created" { NSLog("BinDrive dirCommit block=removedOwned path=%@", path); throw NASDirectoryCommitError.removedOwnedDirectory }
            if receipt?.state == "planned" { NSLog("BinDrive dirCommit block=plannedReceipt path=%@", path); throw NASDirectoryCommitError.ownershipUncertain }
            if let context, let journal {
                guard try await journal.planDirectoryCreation(rootKey: context.rootKey, relativePath: path, localIdentity: context.localIdentity)
                    else { throw NASDirectoryCommitError.ownershipUncertain }
                do { try await validate(context); try Task.checkCancellation() }
                catch {
                    // No create call has been made. Retire only this call's
                    // preparation so a later safe attempt can proceed.
                    try await journal.withdrawUnsentDirectoryPlan(rootKey: context.rootKey, relativePath: path, localIdentity: context.localIdentity)
                    throw error
                }
            }
            if context == nil { try Task.checkCancellation() }
            let created: RemoteDriveItem
            do { created = try await backend.createNewDirectory(in: parent, name: name) }
            catch {
                // Only a gate that rejected the call before sending proves
                // it was unsent. A lost response retains the original plan
                // for handoff; absence cannot rule out a delayed NAS commit.
                if error is LocalUploadConnectionWait, let context, let journal {
                    try? await journal.withdrawUnsentDirectoryPlan(rootKey: context.rootKey,
                        relativePath: path, localIdentity: context.localIdentity)
                }
                throw error
            }
            guard created.isFolder, !created.isDeleted, created.relativePath == path else { NSLog("BinDrive dirCommit block=badCreateResponse path=%@", path); throw NASDirectoryCommitError.invalidResponse }
            if let context, let journal {
                try await journal.confirmDirectoryCreation(rootKey: context.rootKey, relativePath: path, localIdentity: context.localIdentity, remote: created)
            }
            try Task.checkCancellation()
            guard let current = try await backend.itemAtExactPath(relativePath: path), current.isFolder,
                  current.id == created.id, current.relativePath == path,
                  current.createdAt == created.createdAt else { throw NASDirectoryCommitError.invalidResponse }
            if let context { try await validate(context) }
            return current
        }
    }

    private static func validate(_ context: LocalDirectoryContext) async throws {
        let valid = try await LocalFileWork.run {
            let root = try LocalUploadSnapshotter.metadata(root: context.root, relativePath: "")
            let local = try LocalUploadSnapshotter.metadata(root: context.root, relativePath: context.relativePath)
            return root.identity == context.rootKey && local.kind == .directory && !local.isDataless && local.identity == context.localIdentity
        }
        guard valid else { throw NASDirectoryCommitError.localDirectoryChanged }
    }
}
