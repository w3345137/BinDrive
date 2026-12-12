import Foundation
import CryptoKit
import Darwin
import FileProvider
import BinDriveCore
import BinDriveSyncKernel
import os

extension NASKernelSession {

    func verifyDiscoveryProjection(_ incoming: KernelDiscoveryPublication, root: URL) async throws {
        let evidence = incoming.intent.evidence, record = incoming.receipt.object
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID) == evidence.rootIdentity,
              let parent = try await catalog.item(id: evidence.parentID), parent.isFolder, !parent.isDeleted,
              [parent.isRoot ? "" : parent.relativePath, (evidence.path as NSString).lastPathComponent].filter({ !$0.isEmpty }).joined(separator: "/") == evidence.path else { throw KernelError.conflict }
        if parent.isRoot { guard evidence.parentLocalIdentity == evidence.rootIdentity else { throw KernelError.conflict } }
        else {
            let current = try await NASNativeIdentityInventory.inspect(root: root, paths: [parent.fileProviderRelativePath], domainID: ledger.domainID)[0]
            guard current.status == "nativeIdentityObserved", current.nativeID == parent.id,
                  current.local.rootIdentity == evidence.rootIdentity, current.local.identity == evidence.parentLocalIdentity,
                  current.local.kind == .directory else { throw KernelError.conflict }
        }
        let local = LocalInventory.inspect(root: root, relativePath: evidence.path)
        guard local.status == "absent", local.rootIdentity == evidence.rootIdentity,
              try await client.observeObject(scope: profile.scope, client: profile.clientID, path: evidence.path) == record.observation else { throw KernelError.conflict }
        // A local file can appear while NAS is being observed; repeat the
        // metadata-only check immediately before the catalog CAS.
        let final = LocalInventory.inspect(root: root, relativePath: evidence.path)
        guard final.status == "absent", final.rootIdentity == evidence.rootIdentity else { throw KernelError.conflict }
    }

    /// Apply one already received directory timestamp refresh using the normal
    /// publication and writer fences. This entry point never dispatches deletes.
    public func applyDirectoryRefresh(sequence: Int64, root: URL) async throws -> RemoteDriveItem {
        guard sequence > 0, let event = try await ledger.pendingRemoteChanges(clientID: profile.clientID,
            afterSequence: sequence - 1, limit: 1).first, event.sequence == sequence,
            event.before.count == 1, event.after.count == 1 else { throw KernelError.notReady }
        try event.validate()
        let old = event.before[0], new = event.after[0]
        guard old.parent == new.parent, old.id == new.id, old.native_id == new.native_id,
              old.observation.isSameDirectoryIgnoringTimes(as: new.observation),
              !old.deleted, !new.deleted, !old.observation.path.isEmpty,
              try await catalog.unclaimedRebuildItemIDs([old.native_id]).isEmpty,
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: new.id) == new
        else { throw KernelError.conflict }
        try await requireCleanupClear(paths: [old.observation.path])
        let evidence = try await observeRemoteLocal(old, destination: new.observation.path, root: root)
        let operations = try await ledger.admitRemoteChange(event, local: [evidence])
        guard operations.count == 1 else { throw KernelError.notReady }
        return try await projectPending(operations[0])
    }


    func discoveryLocal(path: String, parent: RemoteDriveItem, root: URL) async throws -> (LocalInventoryResult, String, String) {
        let domain = await ledger.domainID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        let parentIdentity: String
        if parent.isRoot { parentIdentity = rootIdentity }
        else {
            let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [parent.fileProviderRelativePath], domainID: domain)[0]
            guard observed.status == "nativeIdentityObserved", observed.nativeID == parent.id,
                  observed.local.rootIdentity == rootIdentity, observed.local.kind == .directory,
                  let identity = observed.local.identity else { throw KernelError.notReady }
            parentIdentity = identity
        }
        let local = LocalInventory.inspect(root: root, relativePath: path)
        guard local.status == "absent", local.rootIdentity == rootIdentity else { throw KernelError.conflict }
        return (local, rootIdentity, parentIdentity)
    }

    func resumeDiscoveryImport(_ intent: KernelDiscoveryImportIntent, root: URL,
                                       committed: @Sendable (RemoteDriveItem) -> Void) async throws {
        let e = intent.evidence, r = intent.request
        try await requireCleanupClear(paths: [e.path])
        guard let parent = try await catalog.item(id: e.parentID), parent.isFolder, !parent.isDeleted else { throw KernelError.notReady }
        let (_, rootIdentity, parentIdentity) = try await discoveryLocal(path: e.path, parent: parent, root: root)
        guard rootIdentity == e.rootIdentity, parentIdentity == e.parentLocalIdentity else { throw KernelError.conflict }
        let receipt = try await client.importBaseline(r)
        try receipt.validate(for: r)
        let current = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: e.path)
        let (local, finalRoot, finalParent) = try await discoveryLocal(path: e.path, parent: parent, root: root)
        guard finalRoot == rootIdentity, finalParent == parentIdentity else { throw KernelError.conflict }
        let operation = try await ledger.confirmDiscoveryImport(intent, receipt: receipt, local: local,
            parentLocalIdentity: finalParent, currentRemote: current)
        committed(try await projectPending(operation))
    }

    @discardableResult
    func drainDiscovery(root: URL, committed: @Sendable (RemoteDriveItem) -> Void) async throws -> Bool {
        var stage = "enter"
        do {
            stage = "guard"
            guard let namespace, let index = discoveryIndex else { return false }
            try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
            stage = "health"
            let health = try await cachedHealth(maxAge: 15)
            guard health.writeEnabled, Set(["directory-discovery", "remote-only-baseline-v1"]).isSubset(of: Set(health.capabilities)) else {
                invalidateHealthCache()
                throw NASServiceError.retry
            }
            stage = "receive"
            let receivedCount = try await NASDirectoryDiscoveryReceiver.receiveNext(scope: profile.scope, client: profile.clientID, limit: 32, ledger: ledger, transport: client)
            var didWork = receivedCount > 0
            var failure: (stage: String, error: Error)?
            stage = "imports"
            var recovery = try await ledger.pendingDiscoveryImports(clientID: profile.clientID, afterSequence: discoveryRecoveryCursor, limit: 4)
            if recovery.isEmpty, discoveryRecoveryCursor > 0 {
                recovery = try await ledger.pendingDiscoveryImports(clientID: profile.clientID, limit: 4)
            }
            if !recovery.isEmpty { didWork = true }
            discoveryRecoveryCursor = recovery.last?.evidence.eventSequence ?? 0
            for intent in recovery {
                do { try await resumeDiscoveryImport(intent, root: root, committed: committed) }
                catch is CancellationError { throw CancellationError() }
                catch { failure = ("imports:\(intent.evidence.eventSequence)", error) }
            }
            stage = "changes"
            // An empty tail can still leave an older failed hint. Wrap in
            // this pass so the supervisor doesn't announce a false recovery.
            var events = try await ledger.pendingDiscoveryChanges(clientID: profile.clientID,
                afterSequence: discoveryScanCursor, limit: 8, wrapAround: true)
            if !events.isEmpty { didWork = true }
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextDiscoveryWitnessScan, let first = events.first,
               discoveryScanCursor == 0 || first.sequence <= discoveryScanCursor {
                if try await ledger.coalesceSettledFileHints(clientID: profile.clientID) > 0 {
                    events = try await ledger.pendingDiscoveryChanges(clientID: profile.clientID, afterSequence: discoveryScanCursor, limit: 8, wrapAround: true)
                }
                discoveryWitnesses = try await ledger.laterDiscoveryResolutions(clientID: profile.clientID)
                nextDiscoveryWitnessScan = now + 300
            }
            discoveryScanCursor = events.last?.sequence ?? 0
            for event in events {
                do {
                    try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
                    stage = "changes:\(event.kind):\(event.sequence)"
                    try await requireCleanupClear(paths: [[event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")])
                    if try await ledger.resolveReplacedGeneration(event, clientID: profile.clientID) { continue }
                    let hint = event.kind == "missing" ? event.before : event.after
                    if hint?.kind == "file", hint?.links == 1 {
                        let oldPath = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
                        if let candidate = try await ledger.movedFileHead(from: oldPath, clientID: profile.clientID),
                           let absence = try await discoveryAppearanceAbsence(oldPath),
                           try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: candidate.id) == candidate,
                           try await ledger.resolveHistoricalFileMove(event, head: candidate, absence: absence) { continue }
                    }
                    if event.kind == "missing" {
                        if let witness = discoveryWitnesses.removeValue(forKey: event.sequence) {
                            let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
                            if let version = try await ledger.liveObjectVersion(path: path), version.record.client == profile.clientID,
                               let item = try await catalog.item(id: version.record.native_id), item.relativePath == path,
                               item.eTag == version.record.revision, try await catalog.unclaimedRebuildItemIDs([item.id]).isEmpty,
                               try await ledger.resolveSupersededDiscovery(event, through: witness, head: version.record) { continue }
                        }
                        do { try await ledger.resolveDiscoveryCommittedDeletion(event, clientID: profile.clientID) }
                        catch KernelError.notReady {
                            do { try await ledger.resolveDiscoveryCommittedMove(event, clientID: profile.clientID) }
                            catch {
                                guard try await reconcileDiscoveryByCurrentState(event) else { throw error }
                            }
                        }
                        continue
                    }
                    guard event.kind == "appeared" || event.kind == "changed" else { continue }
                    guard try await ledger.discoveryImport(clientID: profile.clientID, sequence: event.sequence) == nil,
                          let entry = event.after, ["file", "directory"].contains(entry.kind) else { continue }
                    let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
                    if try await catalog.item(relativePath: path) != nil {
                        // An appearance may arrive after an existing object's
                        // baseline was imported, then its metadata changes again.
                        // Use the same authenticated refresh/receipt path as a
                        // changed hint instead of waiting for the old version to
                        // become current again.
                        do { try await reconcileDiscoveredChange(event) }
                        catch {
                            guard try await reconcileDiscoveryByCurrentState(event) else { throw error }
                        }
                        continue
                    }
                    // A background rebuild create can already be committed on the
                    // NAS while its native callback has not yet allowed projection.
                    // Never reimport that same object as a remote-only creation.
                    if try await ledger.liveObjectVersion(path: path) != nil {
                        if event.kind == "changed" { throw KernelError.notReady }
                        continue
                    }
                    let hasDeletion = try await ledger.hasDiscoveryTombstone(path: path, clientID: profile.clientID)
                    let hasMove = event.kind == "appeared" ? try await ledger.hasDiscoveryCommittedMove(from: path, clientID: profile.clientID) : false
                    if hasDeletion || hasMove, let absence = try await discoveryAppearanceAbsence(path) {
                        if hasDeletion {
                            do {
                                try await ledger.resolveDiscoveryCommittedDeletion(event, clientID: profile.clientID, authoritativeAbsence: absence)
                                continue
                            } catch KernelError.notReady { }
                        }
                        if hasMove {
                            try await ledger.resolveDiscoveryCommittedMove(event, clientID: profile.clientID, authoritativeAbsence: absence)
                            continue
                        }
                    }
                    // A change to an absent path can be covered by an exact later deletion
                    // or by proving both Mac and live NAS agree the path is absent.
                    // Only an appearance may start a remote-only baseline import.
                    guard event.kind == "appeared" else {
                        guard try await reconcileDiscoveryByCurrentState(event) else { throw KernelError.notReady }
                        continue
                    }
                    let parentID: String
                    if event.directory.isEmpty { guard let id = try await catalog.rootID() else { throw KernelError.notReady }; parentID = id }
                    else {
                        if let row = try await catalog.item(relativePath: event.directory), row.isFolder, !row.isDeleted {
                            parentID = row.id
                        } else if try await reconcileDiscoveryByCurrentState(event) {
                            continue
                        } else {
                            throw KernelError.notReady
                        }
                    }
                    try await ensureDirectoryBaseline(nativeID: parentID, root: root)
                    guard let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted,
                          let remoteParent = try await ledger.objectVersion(parentID) else { throw KernelError.notReady }
                    let (_, rootIdentity, parentIdentity) = try await discoveryLocal(path: path, parent: parent, root: root)
                    let remote: NASObjectObservation
                    do {
                        remote = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: path)
                    } catch {
                        if try await reconcileDiscoveryByCurrentState(event) { continue }
                        throw error
                    }
                    try await namespace.requireUnownedRemoteCandidate(remote, index: index)
                    let (local, finalRoot, finalParent) = try await discoveryLocal(path: path, parent: parent, root: root)
                    guard finalRoot == rootIdentity, finalParent == parentIdentity,
                          try await catalog.item(relativePath: path) == nil else { throw KernelError.conflict }
                    let evidence = KernelDiscoveryImportEvidence(domainID: await ledger.domainID, rootIdentity: rootIdentity,
                        parentID: parentID, parentLocalIdentity: parentIdentity, namespaceSHA256: namespace.sourceSHA256,
                        namespaceEpoch: namespace.epoch, path: path, eventSequence: event.sequence)
                    let key = Data((profile.scope + "\0" + profile.clientID + "\0" + String(event.sequence)).utf8)
                    let identifier = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
                    let request = NASBaselineImport(scope: profile.scope, client: profile.clientID, decision: "discovery-" + identifier,
                        nativeID: "nas-discovered-" + identifier, parent: remoteParent.record.id,
                        localGeneration: "absence:" + (try evidence.digest()), localPresence: "absent", localSHA256: "",
                        evidenceDigest: try evidence.digest(), expected: remote)
                    let intent = KernelDiscoveryImportIntent(evidence: evidence, request: request)
                    try await ledger.prepareDiscoveryImport(intent, local: local, index: index)
                    try await resumeDiscoveryImport(intent, root: root, committed: committed)
                } catch is CancellationError { throw CancellationError() }
                catch { failure = (stage, error) }
            }
            if let failure {
                stage = failure.stage
                throw failure.error
            }
            await pruneSettledDiscoveryHistoryIfDue()
            return didWork
        } catch {
            invalidateHealthCache()
            let failure = error as NSError
            Self.baselineLog.error("discovery stage=\(stage, privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code) cancelled=\(Task.isCancelled)")
            throw error
        }
    }

    /// State-based fallback reconciliation (Stage A): when historical timestamp
    /// proof chains cannot explain an old discovery hint, verify live NAS state
    /// once. Never mutates files; settles the hint only when live NAS and Mac
    /// independently agree 100% (both absent or both converged on the exact head).
    func reconcileDiscoveryByCurrentState(_ event: NASDirectoryDiscoveryEvent) async throws -> Bool {
        let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
        guard !path.isEmpty else { return false }
        try await requireCleanupClear(paths: [path])

        let catalogItem = try await catalog.item(relativePath: path)
        if catalogItem == nil || catalogItem?.isDeleted == true {
            guard try await ledger.liveObjectVersion(path: path) == nil,
                  let absence = try await discoveryAppearanceAbsence(path) else { return false }
            return try await ledger.resolveDiscoveryByAbsentState(event, clientID: profile.clientID, absence: absence)
        }

        guard let item = catalogItem, !item.isDeleted,
              try await catalog.unclaimedRebuildItemIDs([item.id]).isEmpty,
              let version = try await ledger.objectVersion(item.id), !version.record.deleted,
              version.record.client == profile.clientID,
              version.record.observation.path == path,
              item.eTag == version.record.revision else { return false }
        let state = try await ledger.objectState(item.id)
        guard state == nil || (state!.remoteConfirmed && !state!.pendingProjection) else { return false }
        guard let fresh = try? await client.observeObject(scope: profile.scope, client: profile.clientID, path: path),
              let head = try? await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id),
              head == version.record else { return false }
        return try await ledger.resolveDiscoveryByConvergedState(
            event, clientID: profile.clientID, nativeID: item.id, fresh: fresh, confirmedHead: head
        )
    }

    func pruneSettledDiscoveryHistoryIfDue() async {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        guard nowUptime >= nextDiscoveryPruneAt else { return }
        nextDiscoveryPruneAt = nowUptime + 3_600
        do {
            let pruned = try await ledger.pruneSettledDiscoveryHistory(
                clientID: profile.clientID,
                keepRecent: 2_000,
                batchLimit: 2_000
            )
            if pruned >= 2_000 {
                // Drain remaining historical backlog gently in subsequent passes.
                nextDiscoveryPruneAt = nowUptime + 15
            }
            if pruned > 0 {
                Self.baselineLog.info("discovery history pruned=\(pruned)")
            }
        } catch {
            if !Task.isCancelled {
                Self.baselineLog.error("discovery history prune error=\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func discoveryAppearanceAbsence(_ path: String) async throws -> NASMissingDescendantProof? {
        var ancestorPath = (path as NSString).deletingLastPathComponent
        while true {
            let ancestor: RemoteDriveItem?
            if ancestorPath.isEmpty, let root = try await catalog.rootID() {
                ancestor = try await catalog.item(id: root)
            } else {
                ancestor = try await catalog.item(relativePath: ancestorPath)
            }
            if let ancestor, ancestor.isFolder, !ancestor.isDeleted,
               let version = try await ledger.objectVersion(ancestor.id), !version.record.deleted,
               version.record.observation.path == ancestorPath,
               ancestor.eTag == version.record.revision {
                return try await NASKernelRecoveryAncestor.read(targetPath: path, ancestor: version.record.observation,
                    scope: profile.scope, clientID: profile.clientID, transport: client)
            }
            guard !ancestorPath.isEmpty else { return nil }
            ancestorPath = (ancestorPath as NSString).deletingLastPathComponent
        }
    }

    /// A hint only selects a known object for a fresh authenticated read.
    /// Replaced inodes, unknown identities, or an incomplete receipt remain
    /// pending instead of being turned into a move, create, or deletion.
    func reconcileDiscoveredChange(_ event: NASDirectoryDiscoveryEvent) async throws {
        guard ["appeared", "changed"].contains(event.kind), let after = event.after,
              let before = event.before ?? (event.kind == "appeared" ? after : nil) else { throw KernelError.conflict }
        let path = [event.directory, event.name].filter { !$0.isEmpty }.joined(separator: "/")
        try await requireCleanupClear(paths: [path])
        guard let item = try await catalog.item(relativePath: path), !item.isDeleted,
              try await catalog.unclaimedRebuildItemIDs([item.id]).isEmpty,
              let version = try await ledger.objectVersion(item.id), !version.record.deleted,
              version.record.observation.path == path, let parentID = version.parentID,
              let parent = try await ledger.objectVersion(parentID) else { throw KernelError.notReady }
        let old = version.record.observation
        if let witness = discoveryWitnesses.removeValue(forKey: event.sequence),
           version.record.client == profile.clientID, item.eTag == version.record.revision,
           try await ledger.resolveSupersededDiscovery(event, through: witness, head: version.record) { return }
        let replacement = before.kind != after.kind || before.device != after.device || before.inode != after.inode
        guard !replacement || (old.kind == "file" && item.eTag == version.record.revision),
              old.kind == after.kind, old.device == after.device, old.inode == after.inode,
              let physical = old.physical_id else { throw KernelError.conflict }
        let state = try await ledger.objectState(item.id)
        guard state == nil || (state!.remoteConfirmed && !state!.pendingProjection) else { throw KernelError.inFlight }
        let fresh = try await client.observeObject(scope: profile.scope, client: profile.clientID, path: path)
        guard fresh.path == path, fresh.kind == old.kind, fresh.device == old.device,
              fresh.inode == old.inode, fresh.physical_id == physical else { throw KernelError.conflict }
        if replacement || (fresh != old && fresh.receiptFormat(of: old) == old) {
            // An older discovery hint may already be represented by an issued
            // head. Verify its live body and the exact head before consuming
            // the hint; a mismatch must never generate a refresh or a rebind.
            guard fresh.receiptFormat(of: old) == old else { throw KernelError.conflict }
            let head = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id)
            guard head == version.record else { throw KernelError.conflict }
            try await ledger.resolveDiscoveryAlreadyCurrent(event, clientID: profile.clientID, nativeID: item.id,
                                                             current: old, confirmedHead: head)
            return
        }
        if fresh == old {
            try await ledger.resolveDiscoveryAlreadyCurrent(event, clientID: profile.clientID, nativeID: item.id, current: fresh)
            return
        }
        if fresh.isSameDirectoryIgnoringTimes(as: old) {
            let head = try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id)
            guard head == version.record else { throw KernelError.conflict }
            try await ledger.resolveDiscoveryAlreadyCurrent(event, clientID: profile.clientID, nativeID: item.id,
                                                             current: fresh, confirmedHead: head)
            return
        }
        try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
        let draft = NASObjectRefresh(scope: profile.scope, client: profile.clientID, operation: "scheduled-observation",
            objectID: version.record.id, expectedRevision: version.record.revision, parent: parent.record.id, expected: fresh)
        let request = NASObjectRefresh(scope: draft.scope, client: draft.client, operation: "observe-" + (try draft.requestDigest()),
            objectID: draft.object_id, expectedRevision: draft.expected_revision, parent: draft.parent, expected: fresh)
        let receipt = try await client.refreshObject(request)
        try await fetchRemoteChanges()
        try await ledger.resolveDiscoveryChange(event, clientID: profile.clientID, receipt: receipt)
    }
}
