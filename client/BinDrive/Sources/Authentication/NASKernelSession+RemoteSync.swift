import Foundation
import CryptoKit
import Darwin
import FileProvider
import BinDriveCore
import BinDriveSyncKernel
import os

extension NASKernelSession {

    public func keepHeldDirectory(operationID: String, root: URL, publishToFinder: Bool = false) async throws -> String {
        guard let request = try await ledger.boundObjectMutation(operationID: operationID),
              request.scope == profile.scope, request.client == profile.clientID,
              let item = try await catalog.item(id: request.native_id), item.isFolder, !item.isDeleted,
              let parent = item.parentID else { throw KernelError.conflict }
        let status = try await client.objectMutationStatus(request)
        guard status.confirmsNoDeleteApplied else { throw KernelError.conflict }
        let head = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: request.object_id)
        guard item.relativePath.utf8.elementsEqual(head.observation.path.utf8) else { throw KernelError.conflict }
        var restored: String?
        if try await ledger.shouldRestoreKeptDirectory(nativeID: item.id, baseToken: "") {
            let domain = await ledger.domainID
            let identity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
            try await requireBaselineRoot(root: root, identity: identity)
            let entry = try await NASNativeIdentityInventory.inspect(root: root, paths: [item.fileProviderRelativePath], domainID: domain)[0]
            if entry.status == "nativeIdentityObserved" {
                guard entry.nativeID == item.id, entry.local.kind == .directory,
                      entry.local.rootIdentity == identity else { throw KernelError.conflict }
                restored = entry.nativeID
            }
        }
        try await ledger.keepHeldDirectory(operationID: operationID, status: status, head: head, restoredNativeID: restored)
        try? await catalog.cancelNamespaceActivity(id: "kernel:" + operationID, note: "已按要求保留目录")
        if publishToFinder && restored == nil {
            _ = try await catalog.recordRemoteChangeIDs([item.id])
        }
        return parent
    }

    public func shouldRestoreKeptDirectory(nativeID: String, baseToken: String) async throws -> Bool {
        try await ledger.shouldRestoreKeptDirectory(nativeID: nativeID, baseToken: baseToken)
    }

    /// Receive an existing NAS commit; this entry point has no mutation transport call.
    public func receiveDirectoryDeletion(_ request: NASObjectMutation, root: URL) async throws -> String {
        guard request.scope == profile.scope, request.client == profile.clientID, request.action == "delete",
              let namespace, let rootEntry = try await namespace.entry(nativeID: request.native_id),
              let parentPath = rootEntry.parentPath, !rootEntry.path.isEmpty else { throw KernelError.conflict }
        try await requireCleanupClear(paths: [rootEntry.path])
        let status = try await client.objectMutationStatus(request)
        guard status.state == "committed", let receipt = status.receipt else { throw KernelError.notReady }
        try receipt.validate(for: request)
        guard try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: receipt.object.id) == receipt.object else {
            throw KernelError.conflict
        }
        if try await ledger.objectMutationReceipt(operationID: request.operation) == nil {
            let rows = try await catalog.deletionProjectionRows(nativeID: request.native_id)
            guard let top = rows.first, top.relativePath == rootEntry.path, let parentID = top.parentID,
                  let parent = try await catalog.item(id: parentID), parent.relativePath == parentPath else { throw KernelError.conflict }
            var prior: [NASObjectRecord] = []
            for row in rows {
                guard let entry = try await namespace.entry(nativeID: row.id), let record = entry.nasReference,
                      entry.matches(record.observation), row.relativePath == entry.path, row.eTag == entry.versionHint,
                      row.cTag == entry.versionHint, row.size == record.observation.size else { throw KernelError.conflict }
                prior.append(record)
            }
            let identity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID)
            try await requireBaselineRoot(root: root, identity: identity)
            let current = LocalInventory.inspect(root: root, relativePath: top.fileProviderRelativePath)
            guard current.status == "absent", current.rootIdentity == identity else { throw KernelError.conflict }
            try await ledger.receiveCommittedDirectoryDeletion(request: request, receipt: receipt, prior: prior,
                parentID: parentID, rootIdentity: identity)
        } else {
            guard try await ledger.objectMutationReceipt(operationID: request.operation) == receipt,
                  try await ledger.boundObjectMutation(operationID: request.operation) == request else { throw KernelError.conflict }
        }
        let item = try await projectPending(request.operation)
        guard item.isDeleted, let parentID = item.parentID else { throw KernelError.conflict }
        return parentID
    }

    func projectPending(_ operationID: String) async throws -> RemoteDriveItem {
        if let incoming = try await ledger.discoveryPublication(operationID: operationID) {
            try await requireCleanupClear(paths: [incoming.receipt.object.observation.path])
            guard let publication = try await ledger.publication(operationID: operationID) else { throw KernelError.notReady }
            let previous = try await catalog.kernelObject(itemID: incoming.receipt.object.native_id)
            if previous == nil || previous!.sequence < publication.projection.sequence {
                guard let root = observationRoot else { throw KernelError.notReady }
                try await verifyDiscoveryProjection(incoming, root: root)
            }
            return try await NASKernelObjectAdapter.projectDiscovery(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit)
        }
        if let remote = try await ledger.remotePublication(operationID: operationID) {
            try await requireCleanupClear(paths: [remote.before.observation.path, remote.after.observation.path])
            guard let publication = try await ledger.publication(operationID: operationID) else { throw KernelError.notReady }
            let published = try await catalog.kernelObject(itemID: remote.after.native_id)
            if published == nil || published!.sequence < publication.projection.sequence {
                guard let root = observationRoot else { throw KernelError.notReady }
                _ = try await observeRemoteLocal(remote.before, destination: remote.after.observation.path, root: root, retained: remote.local)
            }
            return try await NASKernelObjectAdapter.projectRemote(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit)
        }
        if let operation = try await ledger.operation(operationID), operation.action == .deleteRemote,
           operation.generation.hasPrefix("remote:") {
            try await requireCleanupClear(operation: operation)
            guard let root = observationRoot, let context = try await ledger.publicationContext(operationID: operationID) else {
                throw KernelError.notReady
            }
            let domain = await ledger.domainID
            let verifiedRoot = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
            let path = RemoteDriveItem.presentationPath(relativePath: context.relativePath, isFolder: true)
            return try await NASKernelObjectAdapter.project(operationID: operationID, ledger: ledger, catalog: catalog,
                permit: permit, deletionNamespace: namespace, verifyDeletionAbsence: {
                    let current = LocalInventory.inspect(root: root, relativePath: path)
                    guard current.status == "absent", current.rootIdentity == verifiedRoot else { throw KernelError.conflict }
                })
        }
        if operationID.hasPrefix("rebuild-local-") || operationID.hasPrefix("rebuild-conflict-") { return try await projectObjectOperation(operationID) }
        if let operation = try await ledger.operation(operationID) { try await requireCleanupClear(operation: operation) }
        return try await NASKernelNativeAdapter.project(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit)
    }

    func projectObjectOperation(_ operationID: String,
                                        directSourceProof: (@Sendable () async throws -> Void)? = nil) async throws -> RemoteDriveItem {
        if let operation = try await ledger.operation(operationID) { try await requireCleanupClear(operation: operation) }
        if operationID.hasPrefix("rebuild-conflict-") {
            guard let namespace, let plan = namespace.importPlan,
                  let operation = try await ledger.operation(operationID), operation.action == .uploadNew,
                  let context = try await ledger.publicationContext(operationID: operationID), let conflict = context.rebuildConflict,
                  conflict.epoch == namespace.epoch, conflict.planSHA256 == plan.sourceSHA256,
                  let entry = try await plan.entry(path: conflict.sourcePath), entry.mayMatchExisting else { throw KernelError.notReady }
            if let head = try await ledger.objectState(operation.objectID), !head.pendingProjection {
                guard head.currentOperation == operationID, head.remoteConfirmed,
                      let version = try await ledger.objectVersion(operation.objectID), version.operationID == operationID,
                      let current = try await catalog.kernelObject(itemID: operation.objectID), current.operationID == operationID,
                      current.item.eTag == version.record.revision else { throw KernelError.notReady }
                return current.item
            }
            if let directSourceProof { try await directSourceProof() }
            else { try await verifyRebuildConflictBeforeSend(operation) }
            let rebuildContext = RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256)
            return try await NASKernelObjectAdapter.project(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit,
                rebuildHidden: rebuildContext, beforeAcknowledge: { [self] item in
                    if let directSourceProof { try await directSourceProof() }
                    else { try await self.verifyRebuildConflictBeforeSend(operation) }
                    guard let policy = AvailabilityPolicy(rawValue: entry.policy) else { throw KernelError.invalidInput }
                    let sourceRule = try await plan.availabilityRule(path: conflict.sourcePath)
                    let rule = sourceRule.map { PreparedAvailabilityRule(remoteID: item.id, expectedPath: item.relativePath,
                        policy: policy, recursive: false, updatedAt: $0.updatedAt) }
                    let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
                    return try await catalog.restoreRebuildCreatedPolicy(item, policy: policy, rule: rule,
                        context: rebuildContext, owner: owner, permit: permit, resident: true)
                })
        }
        guard operationID.hasPrefix("rebuild-local-") else {
            return try await NASKernelObjectAdapter.project(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit)
        }
        guard let namespace, let plan = namespace.importPlan,
              let operation = try await ledger.operation(operationID),
              [.uploadNew, .createDirectory].contains(operation.action),
              let sourceNativeID = operation.sourceNativeID,
              let context = try await ledger.publicationContext(operationID: operationID),
              let entry = try await plan.entry(path: context.relativePath), entry.mayCreateLocalOnly,
              let root = observationRoot else { throw KernelError.notReady }
        guard let frozenLocal = entry.local else { throw KernelError.notReady }
        try requireNoHistoricalIdentityConflict(frozenLocal)
        guard try await ledger.hasObservedCreationCallback(operationID: operationID) else { throw KernelError.notReady }
        if let directSourceProof { try await directSourceProof() }
        if let head = try await ledger.objectState(operation.objectID), !head.pendingProjection {
            guard head.currentOperation == operationID, head.remoteConfirmed,
                  let version = try await ledger.objectVersion(operation.objectID), version.operationID == operationID,
                  let current = try await catalog.kernelObject(itemID: operation.objectID), current.operationID == operationID,
                  current.item.eTag == version.record.revision else { throw KernelError.notReady }
            // The original policy was restored before acknowledging this
            // projection. Do not overwrite a later user policy change.
            return current.item
        }
        if let directSourceProof { try await directSourceProof() }
        else { try await verifyRebuildSourceBeforeSend(operation) }
        let rebuildContext = RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256)
        return try await NASKernelObjectAdapter.project(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit, rebuildHidden: rebuildContext,
            beforeAcknowledge: { [self] item in
                let path = RemoteDriveItem.presentationPath(relativePath: context.relativePath, isFolder: operation.action == .createDirectory)
                let local = LocalInventory.inspect(root: root, relativePath: path)
                guard local.status == "present", local.rootIdentity == plan.rootIdentity, let identity = local.identity,
                      (operation.action == .createDirectory ? local.identity : local.generation) == operation.generation,
                      try await ledger.nativeIdentityOwner(rootIdentity: plan.rootIdentity, localIdentity: identity) == operation.objectID else { throw KernelError.conflict }
                if let directSourceProof { try await directSourceProof() }
                else {
                    let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: ledger.domainID)[0]
                    let checked = try await self.requireNewRebuildSource(observed, isFolder: operation.action == .createDirectory,
                        rootIdentity: plan.rootIdentity, localIdentity: identity, generation: operation.generation, namespace: namespace)
                    guard checked == sourceNativeID else { throw KernelError.conflict }
                }
                return try await self.restoreReimportPolicy(item, entry: entry, namespace: namespace, plan: plan)
            })
    }

    /// A legacy local observation may already have a durable NAS receipt but
    /// no Finder callback and no surviving source inode. Reuse that exact NAS
    /// object as a placeholder; do not synthesize a native acknowledgement.
    func projectVanishedRebuildSource(_ operation: KernelOperation) async throws -> RemoteDriveItem {
        try await requireCleanupClear(operation: operation)
        guard operation.id.hasPrefix("rebuild-local-"), operation.action == .uploadNew,
              operation.sourceNativeID == nil, let root = observationRoot,
              let namespace, let plan = namespace.importPlan,
              let context = try await ledger.publicationContext(operationID: operation.id),
              let entry = try await plan.entry(path: context.relativePath), entry.action == "uploadLocalOnlyCandidate",
              let original = entry.local, original.presence == .materialized, original.kind == .file,
              original.rootIdentity == plan.rootIdentity, let identity = original.identity,
              original.generation == operation.generation,
              let receipt = try await ledger.objectMutationReceipt(operationID: operation.id),
              let request = try await ledger.boundObjectMutation(operationID: operation.id) else { throw KernelError.notReady }
        try requireNoHistoricalIdentityConflict(original)
        try receipt.validate(for: request)
        let record = receipt.object
        guard record.native_id == operation.objectID, record.observation.path == context.relativePath,
              record.observation.kind == "file", !record.deleted,
              record.observation.physical_id != nil,
              let parent = try await catalog.item(id: operation.parentID), parent.isFolder, !parent.isDeleted else { throw KernelError.conflict }
        let rebuildContext = RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256)
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        let verify: @Sendable () async throws -> Void = { [self] in
            try Task.checkCancellation(); guard mayRun(),
                  try await !ledger.hasObservedCreationCallback(operationID: operation.id),
                  try await ledger.nativeIdentityOwner(rootIdentity: plan.rootIdentity, localIdentity: identity) == operation.objectID,
                  let head = try await ledger.objectState(operation.objectID), head.currentOperation == operation.id, head.remoteConfirmed,
                  let version = try await ledger.objectVersion(operation.objectID), version.operationID == operation.id, version.record == record,
                  let currentParent = try await catalog.item(id: parent.id), currentParent == parent else { throw KernelError.conflict }
            let (local, rootID, _) = try await discoveryLocal(path: context.relativePath, parent: parent, root: root)
            guard local.status == "absent", rootID == plan.rootIdentity,
                  LocalInventory.confirmsMissingInode(root: root, expectedRootIdentity: plan.rootIdentity, localIdentity: identity),
                  try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: record.id) == record,
                  try await client.observeObject(scope: profile.scope, client: profile.clientID, path: context.relativePath) == record.observation else { throw KernelError.conflict }
            let (finalLocal, finalRoot, _) = try await discoveryLocal(path: context.relativePath, parent: parent, root: root)
            guard finalLocal.status == "absent", finalRoot == plan.rootIdentity,
                  LocalInventory.confirmsMissingInode(root: root, expectedRootIdentity: plan.rootIdentity, localIdentity: identity),
                  try await !ledger.hasObservedCreationCallback(operationID: operation.id), mayRun() else { throw KernelError.conflict }
            try Task.checkCancellation()
        }
        return try await NASKernelObjectAdapter.projectMissingRebuildSource(operationID: operation.id, record: record,
            ledger: ledger, catalog: catalog, permit: permit, context: rebuildContext, owner: owner, verify: verify,
            restore: { [self] item in try await restoreReimportPolicy(item, entry: entry, namespace: namespace, plan: plan, resident: false) })
    }


    func observeRemoteLocal(_ before: NASObjectRecord, destination: String, root: URL,
                                    retained: KernelRemoteLocalEvidence? = nil) async throws -> KernelRemoteLocalEvidence {
        let domain = await ledger.domainID, scope = await ledger.scopeID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        // Remote publication walks the imported parent chain. Restore this
        // session's root proof after a remount before admitting its receipt.
        try await requireBaselineRoot(root: root, identity: rootIdentity)
        guard let item = try await catalog.item(id: before.native_id), item.eTag == before.revision,
              item.relativePath == before.observation.path || item.relativePath == destination,
              let state = try await catalog.kernelObject(itemID: item.id), state.owner.ledgerID == (await ledger.ledgerID) else { throw KernelError.conflict }
        let expectedHead = try await ledger.objectState(item.id)?.currentOperation
        let folder = before.observation.kind == "directory"
        let oldPath = RemoteDriveItem.presentationPath(relativePath: before.observation.path, isFolder: folder)
        var paths = [item.fileProviderRelativePath]
        if oldPath != paths[0] { paths.append(oldPath) }
        var selected: NASNativeIdentityObservation?
        for path in paths {
            let value = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: domain)[0]
            if value.status == "absent" { continue }
            guard value.status == "nativeIdentityObserved", value.nativeID == before.native_id else { throw KernelError.notReady }
            selected = value; break
        }
        guard let first = selected, first.local.rootIdentity == rootIdentity,
              let presence = first.local.presence, let kind = first.local.kind,
              kind == (folder ? .directory : .file),
              let generation = folder ? first.local.identity : first.local.generation else { throw KernelError.notReady }
        var protected: String?
        if !folder, presence == .materialized {
            if let retained, retained.generation == generation, retained.rootIdentity == rootIdentity,
               let bodyID = retained.protectedPayloadID, let body = try await ledger.nativePayload(bodyID),
               before.observation.matchesBody(sha256: body.sha256, size: body.byteCount, md5: body.md5) {
                protected = bodyID
            } else {
                let storage = captures, path = first.path
                let body = try await LocalFileWork.run { try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: path, storage: storage, expectedRootIdentity: rootIdentity) }
                let payload = try await NASKernelNativeAdapter.retain(body, requestID: "remote-observation:" + before.native_id,
                    origin: .localObservation, storage: storage, ledger: ledger)
                guard body.sourceGeneration == generation, before.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5) else { throw KernelError.conflict }
                protected = payload.id
            }
        }
        let final = try await NASNativeIdentityInventory.inspect(root: root, paths: [first.path], domainID: domain)[0]
        guard final.status == "nativeIdentityObserved", final.nativeID == before.native_id, final.local.rootIdentity == rootIdentity,
              (folder ? final.local.identity : final.local.generation) == generation else { throw KernelError.conflict }
        return .init(domainID: domain, rootIdentity: rootIdentity, nativeID: before.native_id, path: before.observation.path,
            generation: generation, presence: presence, kind: kind, protectedPayloadID: protected, expectedCurrentOperationID: expectedHead)
    }



    @discardableResult
    func fetchRemoteChanges() async throws -> Bool {
        let cursor = try await ledger.remoteCursor(clientID: profile.clientID)
        let page: NASObjectChangePage
        do {
            page = try await client.objectChanges(scope: profile.scope, client: profile.clientID, after: cursor, limit: 16)
        } catch {
            let failure = error as NSError
            Self.baselineLog.error("remote fetch failed cursor=\(cursor) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
            throw error
        }
        do {
            try await ledger.receiveRemoteChanges(page, clientID: profile.clientID, limit: 16)
        } catch {
            // The page position is the only evidence that tells a stale cursor
            // apart from a rebuilt remote log; keep it without leaking payloads.
            let failure = error as NSError
            Self.baselineLog.error("remote ingress refused cursor=\(cursor) after=\(page.after) next=\(page.next) events=\(page.events.count) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
            throw error
        }
        return !page.events.isEmpty || page.next != cursor
    }


    func reconcileRestoredDirectory(root: URL) async throws {
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= nextKeptDirectoryCheck else { return }
        nextKeptDirectoryCheck = now + 30
        guard let pending = try await ledger.nextKeptDirectoryAwaitingFinder(after: keptDirectoryCursor) else { return }
        keptDirectoryCursor = pending.id
        guard let item = try await catalog.item(id: pending.nativeID), item.isFolder, !item.isDeleted,
              LocalInventory.inspect(root: root, relativePath: item.fileProviderRelativePath).status == "present" else { return }
        _ = try await keepHeldDirectory(operationID: pending.id, root: root)
    }

    @discardableResult
    func drainRemote(root: URL, committed: @Sendable (RemoteDriveItem) -> Void) async throws -> Bool {
        try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
        var didWork = try await fetchRemoteChanges()
        var failure: Error?
        var sentRefresh = false
        let now = ProcessInfo.processInfo.systemUptime
        if remoteObservationInterval <= 0 || now >= nextRemoteObservationAt {
            if remoteObservationInterval > 0 {
                nextRemoteObservationAt = now + remoteObservationInterval
            }
            // Metadata manifests are a cheap change hint. Full observation/hash is
            // requested only for changed metadata, identity enrichment, or a move
            // candidate. A dev/inode match only chooses a candidate; the NAS refresh
            // still requires its durable physical identity before accepting a move.
            let candidates = try await ledger.remoteObservationCandidates(clientID: profile.clientID, afterID: observationCursor, limit: 4)
            observationCursor = candidates.last?.record.native_id ?? ""
            let unclaimed = try await catalog.unclaimedRebuildItemIDs(candidates.map { $0.record.native_id })
            let heldObservations = try await ledger.objectsUnderHeldDeletion(candidates.map { $0.record.native_id })
            var manifests: [String: NASDirectoryManifest] = [:]
            for version in candidates {
                if heldObservations.contains(version.record.native_id) || unclaimed.contains(version.record.native_id) { continue }
                do {
                    try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
                    try await requireCleanupClear(paths: [version.record.observation.path])
                    let state = try await ledger.objectState(version.record.native_id)
                    guard state == nil || (state!.remoteConfirmed && !state!.pendingProjection), let parentID = version.parentID,
                          let parent = try await ledger.objectVersion(parentID) else { continue }
                    let old = version.record.observation, parentPath = parent.record.observation.path
                    let manifest: NASDirectoryManifest
                    if let cached = manifests[parentPath] { manifest = cached }
                    else { manifest = try await NASDirectoryManifest.read(scope: profile.scope, client: profile.clientID, path: parentPath, transport: client); manifests[parentPath] = manifest }
                    let exact = manifest.entries.first { $0.name == (old.path as NSString).lastPathComponent }
                    let matches = manifest.entries.filter { $0.kind == old.kind && $0.device == old.device && $0.inode == old.inode }
                    guard let entry = exact ?? (matches.count == 1 ? matches[0] : nil) else { continue }
                    let candidatePath = [parentPath, entry.name].filter { !$0.isEmpty }.joined(separator: "/")
                    try await requireCleanupClear(paths: [candidatePath])
                    if old.physical_id != nil, candidatePath == old.path, entry.device == old.device, entry.inode == old.inode,
                       entry.kind == old.kind, old.kind == "directory" || (entry.size == old.size && entry.mtime_ns == old.mtime_ns && entry.ctime_ns == old.ctime_ns) { continue }
                    let fresh = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: candidatePath)
                    guard fresh != old, fresh.physical_id != nil else { continue }
                    let draft = NASObjectRefresh(scope: profile.scope, client: profile.clientID, operation: "scheduled-observation", objectID: version.record.id,
                        expectedRevision: version.record.revision, parent: parent.record.id, expected: fresh)
                    let request = NASObjectRefresh(scope: profile.scope, client: profile.clientID, operation: "observe-" + (try draft.requestDigest()),
                        objectID: draft.object_id, expectedRevision: draft.expected_revision, parent: draft.parent, expected: fresh)
                    sentRefresh = true
                    _ = try await client.refreshObject(request)
                } catch { failure = error }
            }
        }
        // Only re-fetch changes when a refresh was actually attempted in this pass.
        if sentRefresh {
            if try await fetchRemoteChanges() { didWork = true }
        }
        let events = try await ledger.pendingRemoteChanges(clientID: profile.clientID, afterSequence: incomingCursor, limit: 8)
        if !events.isEmpty { didWork = true }
        incomingCursor = events.last?.sequence ?? 0
        let timestamps = events.filter(\.updatesOnlyDirectoryTimes)
        let heldTimestamps = try await ledger.objectsUnderHeldDeletion(timestamps.map { $0.before[0].native_id })
        for event in events {
            if event.updatesOnlyDirectoryTimes && heldTimestamps.contains(event.before[0].native_id) { continue }
            if !(try await catalog.unclaimedRebuildItemIDs(event.before.map(\.native_id))).isEmpty { continue }
            do {
                try await requireCleanupClear(paths: event.before.map(\.observation.path) + event.after.map(\.observation.path))
                if event.after.count == 1, let after = event.after.first,
                   let item = try await catalog.item(id: after.native_id),
                   !item.isDeleted, item.eTag == after.revision, item.relativePath == after.observation.path,
                   let state = try await catalog.kernelObject(itemID: item.id),
                   state.owner.ledgerID == (await ledger.ledgerID),
                   try await ledger.resolveRemoteCoveredByBaseline(event) { continue }
                var local: [KernelRemoteLocalEvidence] = []
                for (old, new) in zip(event.before, event.after) {
                    try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
                    local.append(try await observeRemoteLocal(old, destination: new.observation.path, root: root))
                }
                let operations = try await ledger.admitRemoteChange(event, local: local)
                for operation in operations { committed(try await projectPending(operation)) }
            } catch { failure = error }
        }
        try await reconcileRestoredDirectory(root: root)
        if let failure { throw failure }
        return didWork
    }

    func execute(_ lease: KernelLease, recovery: Bool,
                         committed: @Sendable (RemoteDriveItem) -> Void,
                         directSourceProof: (@Sendable () async throws -> Void)? = nil) async throws {
        let operation = lease.operation
        let activityID = await beginMutationActivity(operation)
        do {
            if lease.operation.action.mutatesRemote { try await requireCleanupClear(operation: lease.operation) }
            if lease.operation.action.mutatesRemote, let plan = namespace?.importPlan, plan.hasCleanupHolds {
                guard let parent = try await catalog.item(id: lease.operation.parentID), parent.isFolder, !parent.isDeleted else { throw KernelError.notReady }
                let path = [parent.isRoot ? "" : parent.relativePath, lease.operation.name].filter { !$0.isEmpty }.joined(separator: "/")
                guard try await !plan.isCleanupHeld(path: path) else { throw KernelError.notReady }
            }
            if try await ledger.boundObjectMutation(operationID: lease.operation.id) != nil {
                let mayRun = self.mayRun
                let operation = lease.operation
                let check: @Sendable () async throws -> Void = { [self] in
                    try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
                    try await self.requireCleanupClear(operation: operation)
                    if operation.id.hasPrefix("rebuild-conflict-") {
                        if let directSourceProof { try await directSourceProof() }
                        else { try await self.verifyRebuildConflictBeforeSend(operation) }
                    }
                    if operation.id.hasPrefix("rebuild-local-") {
                        if let directSourceProof { try await directSourceProof() }
                        else { try await self.verifyRebuildSourceBeforeSend(operation) }
                    }
                    if operation.action == .deleteRemote,
                       let change = try await self.ledger.nativeDeletionChange(operationID: operation.id) {
                        guard change.original.record.native_id == operation.objectID,
                              let root = self.observationRoot,
                              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: self.ledger.domainID) == change.rootIdentity else {
                            throw KernelError.notReady
                        }
                        NSLog("BinDrive deletion replay root verified")
                        let kind: ObjectKind = change.original.record.observation.kind == "directory" ? .directory : .file
                        // Re-establish the same native Trash proof at every send/replay.
                        // Never persist a boolean exemption: Finder may restore or replace
                        // the item while this durable operation is waiting.
                        let trashPath = ".Trash/" + (change.original.record.observation.path as NSString).lastPathComponent
                        let trash = try await NASNativeIdentityInventory.inspect(root: root, paths: [trashPath], domainID: self.ledger.domainID)[0]
                        let trashIdentity: String? = trash.status == "nativeIdentityObserved"
                            && trash.nativeID == operation.objectID
                            && trash.local.rootIdentity == change.rootIdentity
                            && trash.local.kind == kind ? trash.local.identity : nil
                        try await self.verifyDeletionSources(root: root, expectedRootIdentity: change.rootIdentity,
                            originalPath: RemoteDriveItem.presentationPath(relativePath: change.original.record.observation.path, isFolder: kind == .directory), kind: kind,
                            nativeID: operation.objectID,
                            verifiedTrashIdentity: trashIdentity)
                        NSLog("BinDrive deletion replay source verified trash=%d", trashIdentity != nil)
                    }
                }
                let body: URL?
                if let capture = lease.operation.captureID {
                    guard !capture.contains("/"), capture != ".", capture != ".." else { throw KernelError.invalidInput }
                    body = captures.appendingPathComponent(capture)
                } else { body = nil }
                let progress: (@Sendable (Int64) -> Void)?
                if let activityID, body != nil {
                    progress = { [catalog] bytes in
                        Task { try? await catalog.updateTransfer(id: activityID, transferredBytes: bytes) }
                    }
                } else { progress = nil }
                if recovery {
                    try await NASObjectExecution.recover(lease, store: ledger, transport: client, protectedBody: body,
                        progress: progress, checkWriterFence: check)
                } else {
                    try await NASObjectExecution.run(lease, store: ledger, protectedBody: body, transport: client,
                        progress: progress, checkWriterFence: check)
                }
                await completeMutationActivity(operation, id: activityID)
                var canPublish = true
                if lease.operation.id.hasPrefix("rebuild-local-") { canPublish = try await ledger.hasObservedCreationCallback(operationID: lease.operation.id) }
                if canPublish {
                    committed(try await projectObjectOperation(lease.operation.id, directSourceProof: directSourceProof))
                }
                return
            }
            if namespace?.isFreshRemoteNamespace == true {
                if !recovery { try await ledger.holdConflict(lease, reason: "missing-object-mutation") }
                throw KernelError.notReady
            }
            if recovery {
                switch lease.operation.action {
                case .uploadNew: try await NASFileExecution.recover(lease, store: ledger, transport: client)
                case .createDirectory: try await NASDirectoryExecution.recover(lease, store: ledger, transport: client)
                default: throw KernelError.notReady
                }
            } else {
                guard let parent = try await catalog.item(id: lease.operation.parentID), parent.isFolder, !parent.isDeleted else { throw KernelCatalogError.parentChanged }
                guard let context = try await ledger.publicationContext(operationID: lease.operation.id),
                      [parent.isRoot ? "" : parent.relativePath, lease.operation.name].filter({ !$0.isEmpty }).joined(separator: "/") == context.relativePath else {
                    try await ledger.holdConflict(lease, reason: "parent publication context changed")
                    throw KernelCatalogError.parentChanged
                }
                let remoteParent: String
                if parent.isRoot { remoteParent = "nas-root" }
                else {
                    guard let projection = try await catalog.kernelCatalogProjection(itemID: parent.id), projection.isFolder,
                          projection.owner.ledgerID == (await ledger.ledgerID) else { throw KernelCatalogError.parentChanged }
                    try projection.validate(item: parent)
                    remoteParent = projection.remoteID
                }
                let mayRun = self.mayRun
                let check: @Sendable () async throws -> Void = {
                    try Task.checkCancellation()
                    guard mayRun() else { throw CancellationError() }
                }
                switch lease.operation.action {
                case .uploadNew:
                    guard let capture = lease.operation.captureID, !capture.contains("/"), capture != ".", capture != ".." else { throw KernelError.invalidInput }
                    try await NASFileExecution.run(lease, store: ledger, clientID: profile.clientID, remoteParentID: remoteParent,
                        captureID: capture, protectedBody: captures.appendingPathComponent(capture), transport: client, checkWriterFence: check)
                case .createDirectory:
                    try await NASDirectoryExecution.run(lease, store: ledger, clientID: profile.clientID, remoteParentID: remoteParent,
                        transport: client, checkWriterFence: check)
                default: throw KernelError.notReady
                }
            }
            await completeMutationActivity(operation, id: activityID)
            committed(try await NASKernelNativeAdapter.project(operationID: lease.operation.id, ledger: ledger, catalog: catalog, permit: permit))
        } catch {
            try? await ledger.requestFailed(lease)
            try? await ledger.deferRetry(operationID: lease.operation.id, waitingForSourceIdentity: error is RebuildSourceWait)
            if let activityID {
                let message = mutationActivityError(error)
                if operation.action == .uploadNew || operation.action == .uploadChange {
                    try? await catalog.failTransfer(id: activityID, error: message)
                } else {
                    try? await catalog.failNamespaceActivity(id: activityID, error: message)
                }
            }
            throw error
        }
    }

    func beginMutationActivity(_ operation: KernelOperation) async -> String? {
        switch operation.action {
        case .uploadNew, .uploadChange:
            guard let context = try? await ledger.publicationContext(operationID: operation.id) else { return nil }
            return try? await catalog.startTransfer(direction: .upload, relativePath: context.relativePath,
                totalBytes: context.byteCount, operationID: operation.id)
        case .deleteRemote, .moveRemote:
            guard let context = try? await ledger.publicationContext(operationID: operation.id) else { return nil }
            let change = try? await ledger.nativeChange(operationID: operation.id)
            let kind: NamespaceActivityKind
            if operation.action == .deleteRemote { kind = .delete }
            else if let change, change.original.parentID != operation.parentID { kind = .move }
            else { kind = .rename }
            return try? await catalog.startNamespaceActivity(kind: kind, relativePath: context.relativePath,
                previousPath: kind == .delete ? nil : change?.original.record.observation.path, operationID: operation.id)
        default:
            return nil
        }
    }

    func completeMutationActivity(_ operation: KernelOperation, id: String?) async {
        guard let id else { return }
        if operation.action == .uploadNew || operation.action == .uploadChange {
            guard let context = try? await ledger.publicationContext(operationID: operation.id) else { return }
            try? await catalog.completeTransfer(id: id, transferredBytes: context.byteCount)
        } else {
            try? await catalog.completeNamespaceActivity(id: id)
        }
    }

    func mutationActivityError(_ error: Error) -> String {
        let mapped = NASProviderErrorPolicy.map(error) as NSError
        if error is CancellationError || (error as? KernelError) == .staleLease || error is RebuildSourceWait
            || (mapped.domain == NSCocoaErrorDomain && [NSFileWriteUnknownError, NSUserCancelledError].contains(mapped.code))
            || (mapped.domain == NSFileProviderErrorDomain && mapped.code == NSFileProviderError.serverUnreachable.rawValue) {
            return NASActivityMessage.waitingForRetry + " · " + mapped.localizedDescription
        }
        return mapped.localizedDescription
    }
}
