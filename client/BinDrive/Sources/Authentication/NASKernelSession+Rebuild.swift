import Foundation
import CryptoKit
import Darwin
import FileProvider
import BinDriveCore
import BinDriveSyncKernel
import os

extension NASKernelSession {
    /// Between the catalog swap and root reimport, old backing-store requests
    /// must get a retry, never an empty/new namespace or noSuchItem response.
    public static func requireCurrentRebuild(catalog: MetadataStore, scopeID: String?, backingStoreIdentity: Data?) async throws {
        guard let context = try await catalog.rebuildCatalogContext() else { return }
        let directory = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel")
        guard let sourceData = try? Data(contentsOf: directory.appendingPathComponent("rebuild-source.json")),
              let markerData = try? Data(contentsOf: directory.appendingPathComponent("reimport-epoch.json")),
              sourceData.count <= 65_536, markerData.count <= 16_384 else { throw KernelError.notReady }
        let source = try JSONDecoder().decode(RebuildReadSource.self, from: sourceData)
        let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: markerData)
        guard source.scope == scopeID, source.domain == BinDrivePaths.nasDomainIdentifier,
              source.epoch == context.epoch, source.sourceReconciliationSHA256 == context.sourceSHA256 else { throw KernelError.wrongScope }
        try marker.validate(epoch: source.epoch, scope: source.scope, domain: source.domain, rootIdentity: source.rootIdentity,
            namespaceSHA256: source.sourceNamespaceSHA256, reconciliationSHA256: source.sourceReconciliationSHA256, backingStoreIdentity: backingStoreIdentity)
    }

    /// Open the existing epoch-bound provisional view without a live NAS
    /// transport. This is used for Finder metadata queries, not admission or
    /// publication, and never upgrades an older production ledger.
    public static func openProvisionalJournal(catalog: MetadataStore, scopeID: String?, domainID: String,
                                              backingStoreIdentity: Data?) async throws -> RebuildProvisionalStore {
        guard let scopeID, let backingStoreIdentity, !backingStoreIdentity.isEmpty,
              domainID == BinDrivePaths.nasDomainIdentifier,
              let context = try await catalog.rebuildCatalogContext(),
              let owner = try await catalog.kernelCatalogOwner(), owner.scopeID == scopeID, owner.domainID == domainID else {
            throw KernelError.notReady
        }
        try await requireCurrentRebuild(catalog: catalog, scopeID: scopeID, backingStoreIdentity: backingStoreIdentity)
        let directory = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel", isDirectory: true)
        let data = try Data(contentsOf: directory.appendingPathComponent("reimport-epoch.json"))
        guard data.count <= 16_384 else { throw KernelError.invalidInput }
        let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: data)
        guard marker.epoch == context.epoch, marker.reconciliationSHA256 == context.sourceSHA256,
              marker.scope == scopeID, marker.domain == domainID else { throw KernelError.wrongScope }
        try marker.validate(epoch: context.epoch, scope: scopeID, domain: domainID, rootIdentity: marker.rootIdentity,
                            namespaceSHA256: marker.namespaceSHA256, reconciliationSHA256: context.sourceSHA256,
                            backingStoreIdentity: backingStoreIdentity)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: scopeID, domainID: domainID)
        guard await ledger.ledgerID == owner.ledgerID else { throw KernelError.wrongScope }
        let hash = SHA256.hash(data: backingStoreIdentity).map { String(format: "%02x", $0) }.joined()
        let journal = try await RebuildProvisionalStore(ledger: ledger, epoch: context.epoch, rootIdentity: marker.rootIdentity,
                                                        backingSHA256: hash, planSHA256: context.sourceSHA256)
        guard try await catalog.rebuildCatalogContext() == context, try await catalog.kernelCatalogOwner() == owner,
              try Data(contentsOf: directory.appendingPathComponent("reimport-epoch.json")) == data else { throw KernelError.conflict }
        try await requireCurrentRebuild(catalog: catalog, scopeID: scopeID, backingStoreIdentity: backingStoreIdentity)
        return journal
    }

    func requireProvisionalContext(journal: RebuildProvisionalStore, root: URL,
                                            backingStoreIdentity: Data?) async throws {
        guard mayRun(), permit.state.mode == .kernel, let namespace, let plan = namespace.importPlan,
              let backingStoreIdentity, !backingStoreIdentity.isEmpty else { throw KernelError.notReady }
        try plan.requireCleanupSnapshot()
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        let hash = SHA256.hash(data: backingStoreIdentity).map { String(format: "%02x", $0) }.joined()
        guard await journal.matchesRebuild(scope: scope, domain: domain, ledgerID: ledgerID, epoch: namespace.epoch,
                                           rootIdentity: plan.rootIdentity, backingSHA256: hash, planSHA256: plan.sourceSHA256),
              try await catalog.kernelCatalogOwner() == KernelCatalogOwner(scopeID: scope, domainID: domain, ledgerID: ledgerID) else { throw KernelError.wrongScope }
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: scope, backingStoreIdentity: backingStoreIdentity)
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == plan.rootIdentity,
              mayRun() else { throw KernelError.notReady }
    }

    public func protectProvisional(contents: URL, requestID: String, journal: RebuildProvisionalStore,
                                   root: URL, backingStoreIdentity: Data?, lock: RebuildProvisionalRequestLock) async throws -> KernelNativePayload {
        try lock.verify(requestID: requestID)
        try await requireProvisionalContext(journal: journal, root: root, backingStoreIdentity: backingStoreIdentity)
        return try await NASKernelNativeAdapter.protectBudgetedProvisional(contents: contents, requestID: requestID, root: root,
            storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock,
            windowBytes: 8 * 1_024 * 1_024 * 1_024, freeSpaceFloor: 5 * 1_024 * 1_024 * 1_024)
    }

    public func reserveProvisional(requestID: String, parentID: String, name: String,
                                   body: RebuildProvisionalReservation.Body, payload: KernelNativePayload?, template: Data,
                                   journal: RebuildProvisionalStore, root: URL, backingStoreIdentity: Data?,
                                   lock: RebuildProvisionalRequestLock) async throws -> RebuildProvisionalReservation {
        try lock.verify(requestID: requestID)
        try await requireProvisionalContext(journal: journal, root: root, backingStoreIdentity: backingStoreIdentity)
        // Provisional parents can lack a stable path. Do not enable this lane
        // for cleanup migrations until that path is independently bound.
        if namespace?.importPlan?.hasCleanupHolds == true { throw KernelError.notReady }
        return try await NASKernelNativeAdapter.reserveBudgetedProvisional(requestID: requestID, parentID: parentID, name: name,
            body: body, payload: payload, template: template, storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock)
    }

    /// This records Apple's traversal completion, not that every item synced.
    public static func noteReimportFinished(catalog: MetadataStore, scopeID: String?, backingStoreIdentity: Data?) async throws {
        guard try await catalog.rebuildCatalogContext() != nil else { return }
        try await requireCurrentRebuild(catalog: catalog, scopeID: scopeID, backingStoreIdentity: backingStoreIdentity)
        guard let backingStoreIdentity else { throw KernelError.notReady }
        let permit = try SyncWriterFence.production().acquire(.kernel)
        defer { withExtendedLifetime(permit) {} }
        let markerURL = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel/reimport-epoch.json")
        let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: Data(contentsOf: markerURL))
        let finished = try marker.markingImportFinished(backingStoreIdentity: backingStoreIdentity)
        try JSONEncoder().encode(finished).write(to: markerURL, options: .atomic)
        let fd = try FileHandle(forReadingFrom: markerURL); defer { try? fd.close() }; try fd.synchronize()
        try SyncFileDurability.synchronizeDirectory(markerURL.deletingLastPathComponent())
    }

    /// Process independent candidates fairly. A delayed system callback does
    /// not prove failure or acceptance, and must not block the other lanes.
    func drainProvisionalObservations(root: URL) async throws {
        guard hasRebuildImportPlan else { return }
        let domain = await ledger.domainID
        let backing = try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        let journal = try await Self.openProvisionalJournal(catalog: catalog, scopeID: ledger.scopeID, domainID: domain, backingStoreIdentity: backing)
        let candidates = try await journal.reservationsNeedingObservation(afterID: provisionalObservationCursor, limit: 16)
        if candidates.isEmpty { provisionalObservationCursor = ""; return }
        let now = Date()
        provisionalObservationRetryAfter = provisionalObservationRetryAfter.filter { $0.value > now }
        var attempted = 0
        for candidate in candidates {
            try Task.checkCancellation()
            guard mayRun() else { return }
            provisionalObservationCursor = candidate.provisionalID
            guard provisionalObservationRetryAfter[candidate.requestID] == nil else { continue }
            do {
                try await observeProvisionalIdentity(requestID: candidate.requestID, journal: journal, root: root, backingStoreIdentity: backing)
            } catch is CancellationError { throw CancellationError() }
            catch {
                // A timeout has no cancellation handle; the bounded system
                // coordinator retains the real outstanding request.
                provisionalObservationRetryAfter[candidate.requestID] = Date().addingTimeInterval(60)
                provisionalObservationDeferredCount += 1
                if provisionalObservationDeferredCount <= 8 || provisionalObservationDeferredCount.isMultiple(of: 100) {
                    let failure = error as NSError
                    Self.baselineLog.notice("Deferred provisional identity count=\(self.provisionalObservationDeferredCount) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                }
            }
            attempted += 1
            if attempted == 4 { break }
        }
    }

    /// Only candidates classified by the frozen plan as potentially existing
    /// can enter the existing-object path. This lane records an ID translation,
    /// not a claim, upload, deletion or permission to publish a remote item.
    func drainProvisionalBindings(root: URL) async throws {
        guard let namespace, let plan = namespace.importPlan else { return }
        let domain = await ledger.domainID
        let backing = try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        let journal = try await Self.openProvisionalJournal(catalog: catalog, scopeID: ledger.scopeID, domainID: domain, backingStoreIdentity: backing)
        let candidates = try await journal.observedReservationsNeedingBinding(afterID: provisionalBindingCursor, limit: 32)
        if candidates.isEmpty { provisionalBindingCursor = ""; return }
        let now = Date()
        provisionalBindingRetryAfter = provisionalBindingRetryAfter.filter { $0.value > now }
        for candidate in candidates {
            try Task.checkCancellation()
            guard mayRun() else { return }
            provisionalBindingCursor = candidate.provisionalID
            guard provisionalBindingRetryAfter[candidate.requestID] == nil,
                  let observation = try await journal.observation(requestID: candidate.requestID),
                  let entry = try await plan.entry(path: observation.path), entry.mayMatchExisting else { continue }
            do {
                _ = try await prepareProvisionalExistingBinding(requestID: candidate.requestID, journal: journal, root: root, backingStoreIdentity: backing)
            } catch is CancellationError { throw CancellationError() }
            catch {
                provisionalBindingRetryAfter[candidate.requestID] = Date().addingTimeInterval(60)
                provisionalBindingDeferredCount += 1
                if provisionalBindingDeferredCount <= 8 || provisionalBindingDeferredCount.isMultiple(of: 100) {
                    let failure = error as NSError
                    Self.baselineLog.notice("Deferred provisional binding count=\(self.provisionalBindingDeferredCount) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                }
            }
            // The current NAS observation hashes the body. Limit this lane to
            // one candidate per pass until a conditional metadata API exists.
            break
        }
    }

    func drainProvisionalRetirements(root: URL) async throws {
        guard hasRebuildImportPlan else { return }
        let domain = await ledger.domainID
        let backing = try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        let journal = try await Self.openProvisionalJournal(catalog: catalog, scopeID: ledger.scopeID, domainID: domain, backingStoreIdentity: backing)
        let pending = try await journal.pendingCaptureRetirements(limit: 128)
        let candidates = try await journal.captureRetirementCandidates(limit: 128)
        let now = Date()
        provisionalRetirementRetryAfter = provisionalRetirementRetryAfter.filter { $0.value > now }
        func deferred(_ name: String, _ error: Error) {
            provisionalRetirementRetryAfter[name] = Date().addingTimeInterval(60)
            provisionalRetirementDeferredCount += 1
            if provisionalRetirementDeferredCount <= 8 || provisionalRetirementDeferredCount.isMultiple(of: 100) {
                let failure = error as NSError
                Self.baselineLog.notice("Deferred provisional retirement count=\(self.provisionalRetirementDeferredCount) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
            }
        }
        for item in pending where provisionalRetirementRetryAfter[item.captureName] == nil {
            try Task.checkCancellation()
            guard mayRun() else { return }
            do { _ = try await resumeProvisionalRetirement(captureName: item.captureName, journal: journal, root: root, backingStoreIdentity: backing) }
            catch is CancellationError { throw CancellationError() }
            catch { deferred(item.captureName, error) }
            return
        }
        for item in candidates where provisionalRetirementRetryAfter[item.captureName] == nil {
            try Task.checkCancellation()
            guard mayRun() else { return }
            do {
                _ = try await retireProvisionalCapture(providerID: item.providerID, contentVersion: item.contentVersion,
                    metadataVersion: item.metadataVersion, journal: journal, root: root, backingStoreIdentity: backing)
            } catch is CancellationError { throw CancellationError() }
            catch { deferred(item.captureName, error) }
            return
        }
    }

    /// Prepare local-only files or directories without sending. Existing and
    /// ambiguous objects are handled by their own reconciliation paths.
    func drainProvisionalLocal(root: URL) async throws {
        guard let namespace, let plan = namespace.importPlan else { return }
        let domain = await ledger.domainID
        let backing = try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        let journal = try await Self.openProvisionalJournal(catalog: catalog, scopeID: ledger.scopeID, domainID: domain, backingStoreIdentity: backing)
        let candidates = try await journal.observedReservationsNeedingLocalCreation(afterID: provisionalLocalCursor, limit: 32)
        if candidates.isEmpty { provisionalLocalCursor = ""; return }
        let now = Date()
        provisionalLocalRetryAfter = provisionalLocalRetryAfter.filter { $0.value > now }
        for candidate in candidates {
            try Task.checkCancellation()
            guard mayRun() else { return }
            provisionalLocalCursor = candidate.provisionalID
            guard candidate.body != .dataless, provisionalLocalRetryAfter[candidate.requestID] == nil,
                  let observation = try await journal.observation(requestID: candidate.requestID),
                  let entry = try await plan.entry(path: observation.path), entry.mayCreateLocalOnly else { continue }
            do { _ = try await prepareProvisionalLocalCreation(requestID: candidate.requestID, journal: journal, root: root, backingStoreIdentity: backing) }
            catch is CancellationError { throw CancellationError() }
            catch {
                provisionalLocalRetryAfter[candidate.requestID] = Date().addingTimeInterval(60)
                provisionalLocalDeferredCount += 1
                if provisionalLocalDeferredCount <= 8 || provisionalLocalDeferredCount.isMultiple(of: 100) {
                    let failure = error as NSError
                    Self.baselineLog.notice("Deferred provisional local create count=\(self.provisionalLocalDeferredCount) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                }
            }
            return
        }
    }

    /// Prepare only remote baselines for existing objects whose native create
    /// callback has already reserved an identity. Network work need not keep
    /// the system callback open; the normal callback still owns the claim,
    /// body comparison, conflict handling and final native response.
    func drainReservedRebuildBaselines(root: URL,
        prepare: (@Sendable (RemoteDriveItem) async throws -> Void)? = nil,
        committed: @Sendable (RemoteDriveItem) -> Void = { _ in }) async throws {
        guard Date() >= baselineConnectionRetryAt, let namespace, let plan = namespace.importPlan else { return }
        let context = RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256)
        guard try await catalog.rebuildCatalogContext() == context else { throw KernelError.wrongScope }
        let candidates = try await catalog.reservedRebuildItemsNeedingBaseline(context: context, afterID: rebuildBaselineCursor, limit: 16)
        if candidates.isEmpty { rebuildBaselineCursor = ""; return }
        let now = Date()
        rebuildBaselineRetryAfter = rebuildBaselineRetryAfter.filter { $0.value > now }
        var processed = 0
        for item in candidates {
            try Task.checkCancellation()
            guard mayRun() else { return }
            rebuildBaselineCursor = item.id
            guard rebuildBaselineRetryAfter[item.id] == nil,
                  try await catalog.unclaimedRebuildItemIDs([item.id]).contains(item.id),
                  let entry = try await plan.entry(path: item.relativePath), entry.mayMatchExisting else { continue }
            do {
                let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
                if prepare == nil, try await catalog.deliveredRebuildNativeResponse(itemID: item.id, context: context, owner: owner) != nil {
                    let confirmed = try await confirmExistingReimport(itemID: item.id, root: root)
                    committed(confirmed)
                } else if let version = try await ledger.objectVersion(item.id),
                          let state = try await catalog.kernelObject(itemID: item.id),
                          state.remoteID == version.record.id, state.item.eTag == version.record.revision { continue }
                else if let prepare { try await prepare(item) }
                else { _ = try await prepareNamespaceObject(nativeID: item.id, root: root) }
                baselineConnectionDelay = 0
                rebuildBaselinePreparedCount += 1
                if rebuildBaselinePreparedCount <= 8 || rebuildBaselinePreparedCount.isMultiple(of: 100) {
                    Self.baselineLog.notice("Prepared reserved remote baseline count=\(self.rebuildBaselinePreparedCount)")
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                // A stale NAS version, contention or transport failure never
                // becomes an automatic claim. Back off this item so other
                // genuine callbacks continue to receive service.
                if LocalUploadTransport.isConnectionFailure(error) {
                    baselineConnectionDelay = min(300, max(5, baselineConnectionDelay * 2))
                    baselineConnectionRetryAt = Date().addingTimeInterval(baselineConnectionDelay)
                    Self.baselineLog.notice("Reserved baseline network retry deferred for \(self.baselineConnectionDelay)s")
                    return
                }
                rebuildBaselineRetryAfter[item.id] = Date().addingTimeInterval(60)
                rebuildBaselineDeferredCount += 1
                if rebuildBaselineDeferredCount <= 8 || rebuildBaselineDeferredCount.isMultiple(of: 100) {
                    let failure = error as NSError
                    Self.baselineLog.notice("Deferred reserved remote baseline count=\(self.rebuildBaselineDeferredCount) domain=\(failure.domain, privacy: .public) code=\(failure.code)")
                }
            }
            processed += 1
            if processed == 4 { break }
        }
    }


    static func bouncedDocument(root: URL, occupiedPath: String, documentID: UInt32) throws -> LocalInventoryResult? {
        let occupied = root.appendingPathComponent(occupiedPath)
        let directory = occupied.deletingLastPathComponent()
        let stem = occupied.deletingPathExtension().lastPathComponent + " "
        let parent = (occupiedPath as NSString).deletingLastPathComponent
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let candidate = name as NSString
            let base = candidate.deletingPathExtension
            guard candidate.pathExtension == occupied.pathExtension, base.hasPrefix(stem),
                  Int(base.dropFirst(stem.count)) != nil else { continue }
            let path = parent.isEmpty ? name : (parent as NSString).appendingPathComponent(name)
            guard let metadata = try? LocalUploadSnapshotter.metadata(root: root, relativePath: path),
                  metadata.kind == .file, !metadata.isDataless,
                  try LocalUploadSnapshotter.documentIdentifier(root: root, relativePath: path, expected: metadata) == documentID else { continue }
            let local = LocalInventory.inspect(root: root, relativePath: path)
            guard local.identity == metadata.identity, local.generation == metadata.generation else { throw KernelError.notReady }
            return local
        }
        return nil
    }

    /// A reimport callback's staging body must belong to the actual native
    /// source path, not merely to another same-named catalog item.
    func createReimportCallbackFile(contents: URL, requestID: String, parentID: String, name: String,
                                            root: URL, relativePath: String, local: LocalInventoryResult) async throws -> NASKernelCallbackReady {
        try await NASKernelNativeAdapter.preflightCreationRequest(requestID: requestID, parentID: parentID, name: name, ledger: ledger, catalog: catalog)
        let (staged, after) = try await NASKernelNativeAdapter.protectMatchingReimportCreation(contents: contents, requestID: requestID,
            root: root, relativePath: relativePath, local: local, storage: captures, ledger: ledger, permit: permit)
        let (item, objectID, admittedGeneration) = try await createCallback(requestID: requestID, parentID: parentID, name: name,
            isFolder: false, payload: staged, root: root, expectedLocal: after)
        let response = try await ledger.prepareNativeResponse(payloadID: staged.id, objectID: objectID, observedGeneration: admittedGeneration)
        return .init(item: item, response: response)
    }


    func claimReimport(_ item: RemoteDriveItem, namespace: PreparedNamespaceStore, plan: RebuildImportPlan, resident: Bool,
                               local: LocalInventoryResult) async throws {
        guard let identity = local.identity, local.rootIdentity == plan.rootIdentity else { throw KernelError.conflict }
        try await ledger.bindNativeIdentity(.init(rootIdentity: plan.rootIdentity, localIdentity: identity, nativeID: item.id))
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        try await catalog.claimRebuildItem(item, context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256), owner: owner, permit: permit, resident: resident)
    }

    /// Save an existing object's callback response without publishing it. The
    /// later observation uses the system's public ID, not completion() alone.
    func prepareExistingReimport(_ item: RemoteDriveItem, namespace: PreparedNamespaceStore, plan: RebuildImportPlan,
        requestID: String, root: URL, localPath: String, local: LocalInventoryResult, resident: Bool,
        remoteRevision: String?, contentSHA256: String?) async throws -> Bool {
        if !Self.verifiedExistingReimportHandoffEnabled {
            try await claimReimport(item, namespace: namespace, plan: plan, resident: resident, local: local)
            return false
        }
        guard try await catalog.unclaimedRebuildItemIDs([item.id]).contains(item.id) else {
            // A legacy catalog flag alone does not prove the current system
            // association. Hold mismatches rather than reinforcing a binding.
            let native = try await NASNativeIdentityInventory.inspect(root: root, paths: [localPath], domainID: ledger.domainID)[0]
            guard native.status == "nativeIdentityObserved", native.nativeID == item.id,
                  native.local.rootIdentity == local.rootIdentity, native.local.identity == local.identity,
                  item.isFolder || native.local.generation == local.generation else { throw KernelError.notReady }
            try await claimReimport(item, namespace: namespace, plan: plan, resident: resident, local: local)
            return false
        }
        guard let identity = local.identity, local.rootIdentity == plan.rootIdentity,
              let generation = item.isFolder ? local.identity : local.generation else { throw KernelError.conflict }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        let response = PreparedRebuildNativeResponse(itemID: item.id, requestID: requestID,
            rootIdentity: plan.rootIdentity, localIdentity: identity, localPath: localPath, generation: generation,
            isFolder: item.isFolder, resident: resident, remoteRevision: remoteRevision, contentSHA256: contentSHA256)
        try await catalog.prepareRebuildNativeResponse(response, item: item,
            context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256), owner: owner, permit: permit)
        return true
    }

    func confirmExistingReimport(itemID: String, root: URL) async throws -> RemoteDriveItem {
        guard let namespace, let plan = namespace.importPlan else { throw KernelError.notReady }
        let context = RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256)
        let domainID = await ledger.domainID
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: domainID, ledgerID: ledger.ledgerID)
        guard let response = try await catalog.deliveredRebuildNativeResponse(itemID: itemID, context: context, owner: owner),
              let initial = try await catalog.item(id: itemID), !initial.isDeleted,
              try await catalog.unclaimedRebuildItemIDs([itemID]).contains(itemID) else { throw KernelError.notReady }
        let backing = try await Self.reimportDomainQuery.request(key: domainID, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domainID })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: ledger.scopeID, backingStoreIdentity: backing)
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domainID) == response.rootIdentity else { throw KernelError.conflict }
        let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [response.localPath], domainID: domainID)[0]
        guard observed.status == "nativeIdentityObserved", observed.nativeID == itemID,
              observed.local.rootIdentity == response.rootIdentity, observed.local.identity == response.localIdentity,
              (response.isFolder ? observed.local.identity : observed.local.generation) == response.generation,
              observed.local.kind == (response.isFolder ? .directory : .file),
              response.isFolder || observed.local.presence == (response.resident ? .materialized : .placeholder) else { throw KernelError.notReady }
        let projected = try await prepareNamespaceObject(nativeID: itemID, root: root)
        guard projected.id == initial.id, Data(projected.relativePath.utf8) == Data(initial.relativePath.utf8),
              let version = try await ledger.objectVersion(itemID), !version.record.deleted,
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: version.record.id) == version.record,
              response.remoteRevision == nil || response.remoteRevision == version.record.revision,
              response.contentSHA256 == nil || response.contentSHA256 == version.record.observation.sha256 else { throw KernelError.conflict }
        let after = LocalInventory.inspect(root: root, relativePath: response.localPath)
        guard after.status == "present", after.rootIdentity == response.rootIdentity, after.identity == response.localIdentity,
              (response.isFolder ? after.identity : after.generation) == response.generation,
              response.isFolder || after.presence == (response.resident ? .materialized : .placeholder) else { throw KernelError.conflict }
        // Network and actor hops above may have allowed a fresh reimport or a
        // different native association. Recheck both before publishing.
        let finalNative = try await NASNativeIdentityInventory.inspect(root: root, paths: [response.localPath], domainID: domainID)[0]
        guard finalNative.status == "nativeIdentityObserved", finalNative.nativeID == itemID,
              finalNative.local.rootIdentity == response.rootIdentity, finalNative.local.identity == response.localIdentity,
              (response.isFolder ? finalNative.local.identity : finalNative.local.generation) == response.generation,
              response.isFolder || finalNative.local.presence == (response.resident ? .materialized : .placeholder) else { throw KernelError.notReady }
        let finalBacking = try await Self.reimportDomainQuery.request(key: domainID, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domainID })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        guard finalBacking == backing else { throw KernelError.conflict }
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: ledger.scopeID, backingStoreIdentity: finalBacking)
        try await ledger.bindNativeIdentity(.init(rootIdentity: response.rootIdentity, localIdentity: response.localIdentity, nativeID: itemID))
        if response.resident, let state = try await catalog.kernelObject(itemID: itemID) {
            try await catalog.recordKernelObjectResponse(state, permit: permit)
        }
        try await catalog.completeRebuildNativeResponse(response, item: projected, context: context, owner: owner, permit: permit,
            observedNativeID: itemID, observedRootIdentity: response.rootIdentity,
            observedLocalIdentity: response.localIdentity, observedGeneration: response.generation)
        return projected
    }

    /// A historical association is a reason to hold, not proof that either
    /// pathname owns the other. Do not create, project or acknowledge a new
    /// object for that physical source until it has been reconciled.
    func requireNoHistoricalIdentityConflict(_ local: LocalInventoryResult) throws {
        guard let review = historicalIdentityReview else { return }
        guard let identity = local.identity, let rootIdentity = local.rootIdentity, let kind = local.kind else { throw KernelError.notReady }
        try review.requireUnambiguous(kind: kind, rootIdentity: rootIdentity, localIdentity: identity, relativePath: local.path)
    }

    /// Observe the provider-owned ID only after replying to the real system
    /// callback. The URL alone is a candidate; the public identity API must
    /// independently confirm the object and its actual parent twice.
    public func observeProvisionalIdentity(requestID: String, journal: RebuildProvisionalStore,
                                           root: URL, backingStoreIdentity: Data) async throws {
        let lock = try await journal.acquireRequestLock(requestID: requestID)
        defer { withExtendedLifetime(lock) {} }
        try await observeProvisionalIdentity(requestID: requestID, journal: journal, root: root,
                                             backingStoreIdentity: backingStoreIdentity, lock: lock)
    }

    func observeProvisionalIdentity(requestID: String, journal: RebuildProvisionalStore,
                                            root: URL, backingStoreIdentity: Data,
                                            lock: RebuildProvisionalRequestLock) async throws {
        try lock.verify(requestID: requestID)
        try await requireProvisionalContext(journal: journal, root: root, backingStoreIdentity: backingStoreIdentity)
        guard let reservation = try await journal.reservation(requestID: requestID),
              let namespace, let plan = namespace.importPlan else { throw KernelError.notReady }
        let domain = await ledger.domainID
        guard let manager = NSFileProviderManager(for: NSFileProviderDomain(identifier: .init(domain), displayName: "BinDrive")) else { throw KernelError.notReady }
        func currentBacking() async throws -> Data {
            try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
                NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                    if let error { completion(nil, error); return }
                    guard let value = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                          !value.isEmpty else { completion(nil, KernelError.notReady); return }
                    completion(value, nil)
                }
            }
        }
        guard try await currentBacking() == backingStoreIdentity else { throw KernelError.wrongScope }
        let source = try await Self.provisionalURLQuery.request(key: domain + "|" + reservation.provisionalID, maximumForCaller: 4, seconds: 5) { completion in
            manager.getUserVisibleURL(for: .init(reservation.provisionalID), completionHandler: completion)
        }
        let rootPath = root.standardizedFileURL.path, sourcePath = source.standardizedFileURL.path
        guard source.isFileURL, sourcePath.hasPrefix(rootPath + "/") else { throw KernelError.conflict }
        let relative = String(sourcePath.dropFirst(rootPath.count + 1))
        guard !relative.isEmpty, !RebuildSourceIdentity.isSystemTrashPath(relative) else { throw KernelError.conflict }
        let parentPath = (relative as NSString).deletingLastPathComponent
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }

        func snapshot() async throws -> (RebuildProvisionalObservation, String) {
            let paths = parentPath.isEmpty ? [relative] : [relative, parentPath]
            let found = try await NASNativeIdentityInventory.inspect(root: root, paths: paths, domainID: domain)
            guard let item = found.first, item.status == "nativeIdentityObserved", item.domainID == domain,
                  item.nativeID == reservation.provisionalID, item.local.rootIdentity == plan.rootIdentity,
                  item.local.kind == (reservation.body == .directory ? .directory : .file),
                  let localIdentity = item.local.identity,
                  let generation = reservation.body == .directory ? item.local.identity : item.local.generation else { throw KernelError.notReady }
            let parentID: String, parentIdentity: String
            if parentPath.isEmpty {
                parentID = NSFileProviderItemIdentifier.rootContainer.rawValue
                parentIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
            } else {
                guard found.count == 2 else { throw KernelError.conflict }
                let parent = found[1]
                guard parent.status == "nativeIdentityObserved", parent.domainID == domain, parent.local.kind == .directory,
                      parent.local.rootIdentity == plan.rootIdentity, let id = parent.nativeID,
                      let identity = parent.local.identity else { throw KernelError.notReady }
                parentID = id; parentIdentity = identity
            }
            guard parentID == reservation.parentID else { throw KernelError.conflict }
            return (RebuildProvisionalObservation(nativeID: reservation.provisionalID, parentNativeID: parentID, path: relative,
                rootIdentity: plan.rootIdentity, localIdentity: localIdentity, generation: generation), parentIdentity)
        }
        let first = try await snapshot()
        guard first.0.rootIdentity == plan.rootIdentity else { throw KernelError.conflict }
        let second = try await snapshot()
        guard first.0 == second.0, first.1 == second.1,
              try await currentBacking() == backingStoreIdentity else { throw KernelError.conflict }
        try await requireProvisionalContext(journal: journal, root: root, backingStoreIdentity: backingStoreIdentity)
        try lock.verify(requestID: requestID)
        guard mayRun(), try await journal.reservation(requestID: requestID) == reservation else { throw KernelError.conflict }
        try await journal.observe(requestID: requestID, observation: second.0)
    }

    /// Prepare one local-only item under a single request lock. The database
    /// operation is held and cannot be dispatched until send-time verification
    /// and the post-receipt Finder projection have been wired.
    public func prepareProvisionalLocalCreation(requestID: String, journal: RebuildProvisionalStore,
                                                root: URL, backingStoreIdentity: Data) async throws -> RebuildProvisionalLocalCreation {
        let lock = try await journal.acquireRequestLock(requestID: requestID)
        defer { withExtendedLifetime(lock) {} }
        try await observeProvisionalIdentity(requestID: requestID, journal: journal, root: root,
                                             backingStoreIdentity: backingStoreIdentity, lock: lock)
        guard mayRun(), let namespace, let plan = namespace.importPlan,
              let reserved = try await journal.reservation(requestID: requestID),
              let observed = try await journal.observation(requestID: requestID),
              let entry = try await plan.entry(path: observed.path), entry.mayCreateLocalOnly,
              let frozen = entry.local, frozen.status == "present", frozen.rootIdentity == observed.rootIdentity,
              frozen.identity == observed.localIdentity, observed.rootIdentity == plan.rootIdentity else { throw KernelError.notReady }
        let local = LocalInventory.inspect(root: root, relativePath: observed.path)
        guard local.status == "present", local.rootIdentity == observed.rootIdentity, local.identity == observed.localIdentity,
              local.presence == .materialized, local.kind == (reserved.body == .directory ? .directory : .file),
              (reserved.body == .directory ? local.identity : local.generation) == observed.generation else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(local)
        let verifiedLocal: LocalInventoryResult
        if reserved.body == .protectedFile {
            verifiedLocal = try await NASKernelNativeAdapter.verifyProvisionalResidentBody(requestID: requestID, root: root, local: local,
                storage: captures, ledger: ledger, journal: journal, permit: permit, lock: lock,
                freeSpaceFloor: 5 * 1_024 * 1_024 * 1_024, mayCompare: mayRun)
        } else if reserved.body == .directory { verifiedLocal = local }
        else { throw KernelError.notReady }
        guard let canonicalRoot = try await catalog.rootID() else { throw KernelError.notReady }
        let providerRoot = NSFileProviderItemIdentifier.rootContainer.rawValue
        let parentID: String
        if reserved.parentID == providerRoot { parentID = canonicalRoot }
        else if reserved.parentID.hasPrefix(RebuildProvisionalStore.providerIDPrefix),
                let binding = try await journal.existingBinding(providerID: reserved.parentID) { parentID = binding.canonicalID }
        else { parentID = reserved.parentID }
        guard let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted,
              parent.relativePath == (observed.path as NSString).deletingLastPathComponent,
              let parentVersion = try await ledger.objectVersion(parentID), !parentVersion.record.deleted,
              parentVersion.record.observation.kind == "directory" else { throw KernelError.notReady }
        try await ledger.requireLegacyBaselineAccess(nativeID: reserved.provisionalID, path: observed.path)
        let manifest = try await verifyReimportAbsence(parent: parent, name: reserved.name)
        try await observeProvisionalIdentity(requestID: requestID, journal: journal, root: root,
                                             backingStoreIdentity: backingStoreIdentity, lock: lock)
        let final = LocalInventory.inspect(root: root, relativePath: observed.path)
        guard mayRun(), final.status == "present", final.rootIdentity == verifiedLocal.rootIdentity,
              final.identity == verifiedLocal.identity, final.kind == verifiedLocal.kind, final.presence == .materialized,
              (reserved.body == .directory ? final.identity == verifiedLocal.identity : final.generation == verifiedLocal.generation),
              try await catalog.item(id: parentID) == parent,
              try await ledger.objectVersion(parentID) == parentVersion else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(final)
        try lock.verify(requestID: requestID)
        return try await ledger.prepareProvisionalLocalCreation(contextID: journal.contextID, reservation: reserved,
            observation: observed, local: final, canonicalParentID: parentID, providerRootID: providerRoot,
            canonicalRootID: canonicalRoot, clientID: profile.clientID, manifest: manifest, lock: lock)
    }

    /// Reconcile one real Finder provisional identity with an already owned
    /// NAS object. This only records the translation; the provider must still
    /// gate enumeration and revalidate at each mutation/presentation boundary.
    public func prepareProvisionalExistingBinding(requestID: String, journal: RebuildProvisionalStore,
                                                   root: URL, backingStoreIdentity: Data) async throws -> RebuildProviderObjectBinding {
        // Hold the same cross-process request lock used by capture and Finder
        // completion throughout evidence collection and ledger binding.
        let requestLock = try await journal.acquireRequestLock(requestID: requestID)
        defer { withExtendedLifetime(requestLock) {} }
        guard mayRun(), !backingStoreIdentity.isEmpty, let namespace, let plan = namespace.importPlan,
              let reservation = try await journal.reservation(requestID: requestID),
              let prior = try await journal.observation(requestID: requestID),
              let entry = try await plan.entry(path: prior.path), entry.mayMatchExisting,
              let frozen = entry.local, frozen.status == "present", frozen.identity == prior.localIdentity,
              frozen.rootIdentity == prior.rootIdentity, prior.rootIdentity == plan.rootIdentity else { throw KernelError.notReady }
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        let backingHash = SHA256.hash(data: backingStoreIdentity).map { String(format: "%02x", $0) }.joined()
        guard await journal.matchesRebuild(scope: scope, domain: domain, ledgerID: ledgerID, epoch: namespace.epoch,
                                           rootIdentity: plan.rootIdentity, backingSHA256: backingHash, planSHA256: plan.sourceSHA256),
              try await catalog.kernelCatalogOwner() == KernelCatalogOwner(scopeID: scope, domainID: domain, ledgerID: ledgerID) else { throw KernelError.wrongScope }
        let actualBacking = try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        guard actualBacking == backingStoreIdentity else { throw KernelError.wrongScope }
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: scope, backingStoreIdentity: actualBacking)
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == plan.rootIdentity else { throw KernelError.conflict }
        let observations = try await NASNativeIdentityInventory.inspect(root: root, paths: [prior.path], domainID: domain)
        guard let current = observations.first, current.status == "nativeIdentityObserved", current.nativeID == reservation.provisionalID,
              current.domainID == domain, current.local.rootIdentity == prior.rootIdentity,
              current.local.identity == prior.localIdentity,
              (reservation.body == .directory ? current.local.identity : current.local.generation) == prior.generation else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(current.local)
        let parentPath = (prior.path as NSString).deletingLastPathComponent
        guard let canonicalRootID = try await catalog.rootID() else { throw KernelError.notReady }
        let providerRootID = NSFileProviderItemIdentifier.rootContainer.rawValue
        let parentIdentity: String
        if parentPath.isEmpty {
            guard prior.parentNativeID == providerRootID else { throw KernelError.conflict }
            parentIdentity = plan.rootIdentity
        } else {
            let parents = try await NASNativeIdentityInventory.inspect(root: root, paths: [parentPath], domainID: domain)
            guard let parent = parents.first, parent.status == "nativeIdentityObserved", parent.domainID == domain,
                  parent.nativeID == prior.parentNativeID, parent.local.kind == .directory,
                  parent.local.rootIdentity == prior.rootIdentity, let identity = parent.local.identity else { throw KernelError.conflict }
            parentIdentity = identity
        }
        guard let canonical = try await ledger.nativeIdentityOwner(rootIdentity: prior.rootIdentity, localIdentity: prior.localIdentity),
              let version = try await ledger.objectVersion(canonical), !version.record.deleted,
              let item = try await catalog.item(id: canonical), !item.isDeleted, item.relativePath == prior.path else { throw KernelError.conflict }
        let remote = try await client.objectRecord(scope: scope, client: profile.clientID, objectID: version.record.id)
        let physical = try await client.observeObject(scope: scope, client: profile.clientID, path: version.record.observation.path)
        let remoteAfter = try await client.objectRecord(scope: scope, client: profile.clientID, objectID: version.record.id)
        guard mayRun(), remote == version.record, remoteAfter == remote, physical == remote.observation,
              let final = try await NASNativeIdentityInventory.inspect(root: root, paths: [prior.path], domainID: domain).first,
              final.status == "nativeIdentityObserved", final.nativeID == prior.nativeID, final.domainID == domain,
              final.local.rootIdentity == prior.rootIdentity, final.local.identity == prior.localIdentity,
              (reservation.body == .directory ? final.local.identity : final.local.generation) == prior.generation else { throw KernelError.conflict }
        if parentPath.isEmpty {
            guard try await catalog.rootID() == canonicalRootID, prior.parentNativeID == providerRootID,
                  try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == parentIdentity else { throw KernelError.conflict }
        } else {
            guard let parent = try await NASNativeIdentityInventory.inspect(root: root, paths: [parentPath], domainID: domain).first,
                  parent.status == "nativeIdentityObserved", parent.nativeID == prior.parentNativeID,
                  parent.domainID == domain, parent.local.kind == .directory, parent.local.rootIdentity == prior.rootIdentity,
                  parent.local.identity == parentIdentity else { throw KernelError.conflict }
        }
        try requireNoHistoricalIdentityConflict(final.local)
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: scope, backingStoreIdentity: actualBacking)
        guard mayRun() else { throw KernelError.notReady }
        try requestLock.verify(requestID: requestID)
        return try await journal.bindExisting(requestID: requestID, canonicalID: canonical, clientID: profile.clientID,
                                              currentLocal: final.local, observedRemote: remote, observedPhysical: physical,
                                              providerRootID: providerRootID, canonicalRootID: canonicalRootID,
                                              lock: requestLock)
    }

    /// Resolve a previously prepared Finder base against the same physical
    /// source and unchanged NAS version. This does not acknowledge or submit
    /// a change; callers must still use a conditional mutation and reobserve.
    public func resolveProvisionalBaseline(providerID: String, contentVersion: Data, metadataVersion: Data,
                                            journal: RebuildProvisionalStore, root: URL,
                                            backingStoreIdentity: Data) async throws -> RebuildProviderObjectBinding? {
        guard let initial = try await journal.existingBinding(providerID: providerID) else { throw KernelError.notReady }
        let requestLock = try await journal.acquireRequestLock(requestID: initial.requestID)
        defer { withExtendedLifetime(requestLock) {} }
        return try await observeProvisionalBaseline(providerID: providerID, contentVersion: contentVersion, metadataVersion: metadataVersion,
            journal: journal, root: root, backingStoreIdentity: backingStoreIdentity, expected: initial, lock: requestLock)?.binding
    }

    func observeProvisionalBaseline(providerID: String, contentVersion: Data, metadataVersion: Data,
                                            journal: RebuildProvisionalStore, root: URL, backingStoreIdentity: Data,
                                            expected: RebuildProviderObjectBinding, lock requestLock: RebuildProvisionalRequestLock) async throws
        -> (binding: RebuildProviderObjectBinding, observation: RebuildRetirementObservation)? {
        guard mayRun(), let namespace, let plan = namespace.importPlan, !backingStoreIdentity.isEmpty,
              let binding = try await journal.existingBinding(providerID: providerID), binding == expected else { throw KernelError.notReady }
        try requestLock.verify(requestID: binding.requestID)
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        let backingHash = SHA256.hash(data: backingStoreIdentity).map { String(format: "%02x", $0) }.joined()
        guard await journal.matchesRebuild(scope: scope, domain: domain, ledgerID: ledgerID, epoch: namespace.epoch,
                                           rootIdentity: plan.rootIdentity, backingSHA256: backingHash, planSHA256: plan.sourceSHA256),
              try await catalog.kernelCatalogOwner() == KernelCatalogOwner(scopeID: scope, domainID: domain, ledgerID: ledgerID),
              let manager = NSFileProviderManager(for: NSFileProviderDomain(identifier: .init(domain), displayName: "BinDrive")) else { throw KernelError.wrongScope }
        let actualBacking = try await Self.reimportDomainQuery.request(key: domain, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domain })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        guard actualBacking == backingStoreIdentity else { throw KernelError.wrongScope }
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: scope, backingStoreIdentity: backingStoreIdentity)
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == plan.rootIdentity else { throw KernelError.conflict }
        // The source URL is queried only after the provider ID has been
        // independently observed. Keep timed-out system work in a bounded
        // process-wide slot until its actual callback arrives.
        let source = try await Self.provisionalURLQuery.request(key: domain + "|" + providerID, maximumForCaller: 4, seconds: 5) { completion in
            manager.getUserVisibleURL(for: .init(providerID), completionHandler: completion)
        }
        let rootPath = root.standardizedFileURL.path, sourcePath = source.standardizedFileURL.path
        guard source.isFileURL, sourcePath.hasPrefix(rootPath + "/") else { throw KernelError.conflict }
        let relative = String(sourcePath.dropFirst(rootPath.count + 1))
        guard !relative.isEmpty, !RebuildSourceIdentity.isSystemTrashPath(relative) else { throw KernelError.conflict }
        let found = try await NASNativeIdentityInventory.inspect(root: root, paths: [relative], domainID: domain)
        guard let current = found.first, current.status == "nativeIdentityObserved", current.domainID == domain,
              current.nativeID == providerID, current.local.rootIdentity == plan.rootIdentity,
              current.local.kind == (binding.initialRemote.observation.kind == "directory" ? .directory : .file),
              let localIdentity = current.local.identity, let generation = current.local.generation else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(current.local)
        let parentPath = (relative as NSString).deletingLastPathComponent
        let parentID: String
        let parentIdentity: String
        if parentPath.isEmpty {
            parentID = NSFileProviderItemIdentifier.rootContainer.rawValue; parentIdentity = plan.rootIdentity
        }
        else {
            guard let parent = try await NASNativeIdentityInventory.inspect(root: root, paths: [parentPath], domainID: domain).first,
                  parent.status == "nativeIdentityObserved", parent.domainID == domain, parent.local.kind == .directory,
                  parent.local.rootIdentity == plan.rootIdentity, let id = parent.nativeID,
                  let identity = parent.local.identity else { throw KernelError.conflict }
            parentID = id; parentIdentity = identity
        }
        let currentSystem = RebuildProvisionalObservation(nativeID: providerID, parentNativeID: parentID, path: relative,
            rootIdentity: plan.rootIdentity, localIdentity: localIdentity, generation: generation)
        let remote = try await client.objectRecord(scope: scope, client: profile.clientID, objectID: binding.initialRemote.id)
        let physical = try await client.observeObject(scope: scope, client: profile.clientID, path: binding.initialRemote.observation.path)
        let remoteAfter = try await client.objectRecord(scope: scope, client: profile.clientID, objectID: binding.initialRemote.id)
        guard mayRun(), remoteAfter == remote,
              let final = try await NASNativeIdentityInventory.inspect(root: root, paths: [relative], domainID: domain).first,
              final.status == "nativeIdentityObserved", final.domainID == domain, final.nativeID == providerID,
              final.local.rootIdentity == plan.rootIdentity, final.local.identity == localIdentity,
              final.local.generation == generation else { throw KernelError.conflict }
        if parentPath.isEmpty {
            guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain) == parentIdentity else { throw KernelError.conflict }
        } else {
            guard let parent = try await NASNativeIdentityInventory.inspect(root: root, paths: [parentPath], domainID: domain).first,
                  parent.status == "nativeIdentityObserved", parent.domainID == domain, parent.nativeID == parentID,
                  parent.local.kind == .directory, parent.local.rootIdentity == plan.rootIdentity,
                  parent.local.identity == parentIdentity else { throw KernelError.conflict }
        }
        try requireNoHistoricalIdentityConflict(final.local)
        try await Self.requireCurrentRebuild(catalog: catalog, scopeID: scope, backingStoreIdentity: backingStoreIdentity)
        guard mayRun() else { throw KernelError.notReady }
        try requestLock.verify(requestID: binding.requestID)
        guard let verified = try await journal.unchangedBaseline(providerID: providerID, contentVersion: contentVersion, metadataVersion: metadataVersion,
            observedDomainID: domain, currentSystem: currentSystem, currentRemote: remote, currentPhysical: physical) else { return nil }
        return (verified, RebuildRetirementObservation(contentVersion: contentVersion, metadataVersion: metadataVersion, domainID: domain,
            system: currentSystem, local: final.local, remote: remote, physical: physical))
    }

    /// The background lane is gated by the disabled provisional rebuild flag.
    @discardableResult
    public func retireProvisionalCapture(providerID: String, contentVersion: Data, metadataVersion: Data,
                                         journal: RebuildProvisionalStore, root: URL, backingStoreIdentity: Data) async throws -> Bool {
        guard mayRun(), let binding = try await journal.existingBinding(providerID: providerID) else { throw KernelError.notReady }
        let lock = try await journal.acquireRequestLock(requestID: binding.requestID)
        defer { withExtendedLifetime(lock) {} }
        guard let current = try await journal.existingBinding(providerID: providerID), current == binding else { throw KernelError.conflict }
        guard let slot = try await journal.captureSlot(requestID: binding.requestID) else { return false }
        guard let payloadID = slot.protectedPayloadID, let payload = try await ledger.nativePayload(payloadID),
              payload.captureID == slot.captureName else { throw KernelError.notReady }
        let mayRetire = mayRun
        return try await NASKernelNativeAdapter.retireBudgetedProvisional(payload: payload, storage: captures, ledger: ledger,
            journal: journal, permit: permit, lock: lock, mayRetire: mayRetire) { [self] in
                guard let observed = try await self.observeProvisionalBaseline(providerID: providerID, contentVersion: contentVersion,
                    metadataVersion: metadataVersion, journal: journal, root: root, backingStoreIdentity: backingStoreIdentity,
                    expected: binding, lock: lock) else { throw KernelError.conflict }
                return observed.observation
            }
    }

    /// Recover a committed retirement intent after a crash. If the body is
    /// still present the normal live identity/version verification runs; if
    /// it was already unlinked, only the recorded private sidecar is cleaned.
    @discardableResult
    public func resumeProvisionalRetirement(captureName: String, journal: RebuildProvisionalStore,
                                            root: URL, backingStoreIdentity: Data) async throws -> Bool {
        guard let pending = try await journal.captureRetirement(captureName: captureName), !pending.completed else { return false }
        let proof = pending.proof
        let lock = try await journal.acquireRequestLock(requestID: proof.requestID)
        defer { withExtendedLifetime(lock) {} }
        try await requireProvisionalContext(journal: journal, root: root, backingStoreIdentity: backingStoreIdentity)
        guard let slot = try await journal.captureSlot(requestID: proof.requestID), slot.captureName == captureName,
              slot.protectedPayloadID == proof.payloadID, let payload = try await ledger.nativePayload(proof.payloadID) else { throw KernelError.conflict }
        let mayRetire = mayRun
        return try await NASKernelNativeAdapter.retireBudgetedProvisional(payload: payload, storage: captures, ledger: ledger,
            journal: journal, permit: permit, lock: lock, mayRetire: mayRetire) { [self] in
                guard let binding = try await journal.existingBinding(providerID: proof.providerID),
                      binding.canonicalID == proof.canonicalID,
                      let observed = try await self.observeProvisionalBaseline(providerID: proof.providerID, contentVersion: proof.contentVersion,
                        metadataVersion: proof.metadataVersion, journal: journal, root: root, backingStoreIdentity: backingStoreIdentity,
                        expected: binding, lock: lock) else { throw KernelError.conflict }
                return observed.observation
            }
    }

    func restoreReimportPolicy(_ item: RemoteDriveItem, entry: RebuildImportEntry,
                                      namespace: PreparedNamespaceStore, plan: RebuildImportPlan, resident: Bool = true) async throws -> RemoteDriveItem {
        guard let policy = AvailabilityPolicy(rawValue: entry.policy) else { throw KernelError.invalidInput }
        let original = try await plan.availabilityRule(path: entry.path)
        let rule = original.map { PreparedAvailabilityRule(remoteID: item.id, expectedPath: item.relativePath, policy: policy, recursive: $0.recursive, updatedAt: $0.updatedAt) }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        return try await catalog.restoreRebuildCreatedPolicy(item, policy: policy, rule: rule,
            context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256), owner: owner, permit: permit, resident: resident)
    }

    /// The sealed initial namespace is an authenticated, SHA-bound directory
    /// snapshot, just like normal cached File Provider enumeration. Rebinding
    /// its cloud metadata does not create a content base or acknowledge bytes.
    /// Do not repeat a network listing for each of hundreds of thousands of
    /// cached placeholders; fetch/modify still require current object proof.
    func recognizePreparedReimportMetadata(_ item: RemoteDriveItem, parent: RemoteDriveItem) async throws {
        guard let namespace, let entry = try await namespace.entry(nativeID: item.id),
              let parentEntry = try await namespace.entry(nativeID: parent.id),
              entry.path == item.relativePath, entry.kind == (item.isFolder ? "directory" : "file"),
              item.parentID == parent.id, parent.isFolder, !parent.isDeleted,
              entry.parentPath == parent.relativePath, parentEntry.path == parent.relativePath,
              parentEntry.kind == "directory" else { throw KernelError.conflict }
        if let version = try await ledger.objectVersion(item.id) {
            let record = version.record
            try record.validateReference(scope: profile.scope, client: profile.clientID, objectID: record.id)
            guard record.native_id == item.id, !record.deleted, item.eTag == record.revision,
                  record.observation.path == item.relativePath, record.observation.kind == entry.kind,
                  let current = try await catalog.kernelObject(itemID: item.id), current.item == item else { throw KernelError.conflict }
        } else {
            guard item.eTag == entry.versionHint, item.cTag == entry.versionHint,
                  item.isFolder || item.size == entry.metadata.size else { throw KernelError.conflict }
        }
    }

    /// An on-demand fresh check, used when current remote metadata is needed.
    /// This creates no content base and does not read the represented body.
    func verifyReimportMetadata(_ item: RemoteDriveItem, parent: RemoteDriveItem, requireUniquePresentation: Bool = false) async throws {
        guard let namespace, let entry = try await namespace.entry(nativeID: item.id), entry.path == item.relativePath,
              item.parentID == parent.id, parent.isFolder, entry.parentPath == parent.relativePath else { throw KernelError.conflict }
        let manifest = try await NASDirectoryManifest.read(scope: profile.scope, client: profile.clientID, path: parent.relativePath, transport: client)
        if let parentVersion = try await ledger.objectVersion(parent.id) {
            let known = parentVersion.record.observation
            guard known.kind == "directory", known.path == parent.relativePath,
                  known.device == manifest.directory.device, known.inode == manifest.directory.inode else { throw KernelError.conflict }
        } else {
            guard let parentEntry = try await namespace.entry(nativeID: parent.id), parentEntry.matches(manifest.directory) else { throw KernelError.conflict }
        }
        let actual: NASInventoryEntry
        if requireUniquePresentation {
            guard let found = RebuildPresentationAlias.uniqueRemoteEntry(manifest.entries, remoteName: item.name) else { throw KernelError.conflict }
            actual = found
        } else {
            guard let found = manifest.entries.first(where: { $0.name == item.name }) else { throw KernelError.conflict }
            actual = found
        }
        if let version = try await ledger.objectVersion(item.id) {
            let known = version.record.observation
            guard !version.record.deleted, item.eTag == version.record.revision,
                  known.path == item.relativePath, known.kind == actual.kind,
                  known.device == actual.device, known.inode == actual.inode,
                  item.isFolder || (known.size == actual.size && known.mtime_ns == actual.mtime_ns && known.ctime_ns == actual.ctime_ns) else { throw KernelError.conflict }
        } else {
            guard item.eTag == entry.versionHint, entry.matchesInventory(actual) else { throw KernelError.conflict }
        }
    }

    func verifyReimportAbsence(parent: RemoteDriveItem, name: String) async throws -> NASDirectoryManifest {
        let manifest = try await NASDirectoryManifest.read(scope: profile.scope, client: profile.clientID, path: parent.relativePath, transport: client)
        if let version = try await ledger.objectVersion(parent.id) {
            guard version.record.observation.kind == "directory", version.record.observation.path == parent.relativePath,
                  version.record.observation.device == manifest.directory.device,
                  version.record.observation.inode == manifest.directory.inode else { throw KernelError.conflict }
        } else {
            guard let namespace, let entry = try await namespace.entry(nativeID: parent.id), entry.matches(manifest.directory) else { throw KernelError.conflict }
        }
        guard !manifest.entries.contains(where: { $0.name.precomposedStringWithCanonicalMapping.caseInsensitiveCompare(name.precomposedStringWithCanonicalMapping) == .orderedSame }) else { throw KernelError.conflict }
        return manifest
    }

    /// Background migration uses the same durable object operations as Finder,
    /// but never invents a native callback or system confirmation. The frozen
    /// plan merely selects candidates; each parent, local generation and NAS
    /// absence is observed again before admission.
    func requireNewRebuildSource(_ observed: NASNativeIdentityObservation, isFolder: Bool,
                                         rootIdentity: String, localIdentity: String, generation: String,
                                         namespace: PreparedNamespaceStore) async throws -> String {
        guard let sourceID = observed.nativeID else { throw KernelError.notReady }
        let inCatalog = try await catalog.item(id: sourceID) != nil
        let inLedger = try await ledger.objectVersion(sourceID) != nil
        let inNamespace = try await namespace.entry(nativeID: sourceID) != nil
        guard RebuildSourceIdentity.permitsNewObject(status: observed.status, nativeID: sourceID,
            localIdentity: observed.local.identity, generation: isFolder ? observed.local.identity : observed.local.generation,
            rootIdentity: observed.local.rootIdentity, expectedLocalIdentity: localIdentity, expectedGeneration: generation,
            expectedRootIdentity: rootIdentity, alreadyKnown: inCatalog || inLedger || inNamespace) else { throw KernelError.conflict }
        return sourceID
    }

    /// Recheck the exact public system identity just before the first send or
    /// a replay that may mutate NAS. A committed server receipt can still be
    /// recovered without re-sending when the local file has since changed.
    func verifyRebuildSourceBeforeSend(_ operation: KernelOperation) async throws {
        guard operation.id.hasPrefix("rebuild-local-"), let sourceID = operation.sourceNativeID,
              let root = observationRoot, let namespace, let plan = namespace.importPlan,
              let context = try await ledger.publicationContext(operationID: operation.id),
              let entry = try await plan.entry(path: context.relativePath), entry.mayCreateLocalOnly,
              let previous = entry.local, let identity = previous.identity else { throw KernelError.notReady }
        let folder = operation.action == .createDirectory
        guard folder || operation.action == .uploadNew,
              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID) == plan.rootIdentity else { throw KernelError.conflict }
        let path = RemoteDriveItem.presentationPath(relativePath: entry.path, isFolder: folder)
        let local = LocalInventory.inspect(root: root, relativePath: path)
        guard local.status == "present", local.presence == .materialized, local.rootIdentity == plan.rootIdentity,
              local.identity == identity, (folder ? local.identity : local.generation) == operation.generation,
              try await ledger.nativeIdentityOwner(rootIdentity: plan.rootIdentity, localIdentity: identity) == operation.objectID else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(local)
        let native = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: ledger.domainID)[0]
        if native.status == "identityUnassignedOrUnavailable" { throw RebuildSourceWait.systemIdentityUnavailable }
        let checked = try await requireNewRebuildSource(native, isFolder: folder, rootIdentity: plan.rootIdentity,
            localIdentity: identity, generation: operation.generation, namespace: namespace)
        guard checked == sourceID else { throw KernelError.conflict }
    }

    /// Recovery cannot inherit a callback's in-process source proof. A retry
    /// that could write to NAS must independently reobserve the exact system
    /// request identity and the unchanged source and remote original.
    func verifyRebuildConflictBeforeSend(_ operation: KernelOperation) async throws {
        guard operation.id.hasPrefix("rebuild-conflict-"), let root = observationRoot,
              let namespace, let plan = namespace.importPlan,
              let context = try await ledger.publicationContext(operationID: operation.id), let conflict = context.rebuildConflict,
              conflict.epoch == namespace.epoch, conflict.planSHA256 == plan.sourceSHA256,
              conflict.rootIdentity == plan.rootIdentity, let entry = try await plan.entry(path: conflict.sourcePath),
              entry.mayMatchExisting, let previous = entry.local, previous.identity == conflict.localIdentity,
              previous.rootIdentity == conflict.rootIdentity, previous.presence == .materialized,
              let original = try await ledger.objectVersion(conflict.originalObjectID), !original.record.deleted,
              original.record.revision == conflict.originalRevision, original.record.observation.path == conflict.sourcePath,
              let originalState = try await catalog.kernelObject(itemID: conflict.originalObjectID),
              originalState.item.eTag == original.record.revision, originalState.remoteID == original.record.id,
              try await ledger.nativeIdentityOwner(rootIdentity: conflict.rootIdentity, localIdentity: conflict.localIdentity) == operation.objectID,
              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID) == conflict.rootIdentity else { throw KernelError.notReady }
        let local = LocalInventory.inspect(root: root, relativePath: conflict.sourcePath)
        guard local.status == "present", local.kind == .file, local.presence == .materialized,
              local.rootIdentity == conflict.rootIdentity, local.identity == conflict.localIdentity,
              local.generation == conflict.localGeneration else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(local)
        let native: NASNativeIdentityObservation
        do { native = try await NASNativeIdentityInventory.inspect(root: root, paths: [conflict.sourcePath], domainID: ledger.domainID)[0] }
        catch { if (error as? URLError)?.code == .timedOut { throw RebuildSourceWait.systemIdentityUnavailable }; throw error }
        guard native.status == "nativeIdentityObserved" else { throw RebuildSourceWait.systemIdentityUnavailable }
        guard native.nativeID == conflict.requestID,
              native.local.identity == conflict.localIdentity, native.local.generation == conflict.localGeneration,
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: original.record.id) == original.record,
              try await client.observeObject(scope: profile.scope, client: profile.clientID, path: conflict.sourcePath) == original.record.observation else { throw KernelError.notReady }
    }

    /// A callback completion may be interrupted before visibility is released.
    /// Recover only after File Provider itself reports the published identity;
    /// preparing or delivering a response alone is not system acceptance.
    func recoverObservedRebuildClaim(_ operation: KernelOperation, entry: RebuildImportEntry,
                                             root: URL, rootIdentity: String, identity: String,
                                             namespace: PreparedNamespaceStore) async throws {
        guard operation.id.hasPrefix("rebuild-local-"), operation.sourceNativeID != nil,
              [.uploadNew, .createDirectory].contains(operation.action), let plan = namespace.importPlan,
              plan.rootIdentity == rootIdentity,
              try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: identity) == operation.objectID,
              try await ledger.hasObservedCreationCallback(operationID: operation.id),
              let head = try await ledger.objectState(operation.objectID), head.currentOperation == operation.id,
              head.remoteConfirmed, !head.pendingProjection,
              let version = try await ledger.objectVersion(operation.objectID), version.operationID == operation.id,
              version.localGeneration == operation.generation, !version.record.deleted,
              version.record.observation.path == entry.path,
              let request = try await ledger.boundObjectMutation(operationID: operation.id),
              let receipt = try await ledger.objectMutationReceipt(operationID: operation.id),
              receipt.object == version.record,
              let state = try await catalog.kernelObject(itemID: operation.objectID),
              state.operationID == operation.id, state.generation == operation.generation,
              state.item.eTag == version.record.revision, state.item.relativePath == entry.path,
              try await catalog.unclaimedRebuildItemIDs([operation.objectID]).contains(operation.objectID) else { throw KernelError.notReady }
        try receipt.validate(for: request)
        let folder = operation.action == .createDirectory
        let path = RemoteDriveItem.presentationPath(relativePath: entry.path, isFolder: folder)
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID) == rootIdentity else { throw KernelError.conflict }
        let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: ledger.domainID)[0]
        guard observed.local.presence == .materialized,
              RebuildSourceIdentity.permitsClaim(status: observed.status, nativeID: observed.nativeID,
                localIdentity: observed.local.identity, generation: folder ? observed.local.identity : observed.local.generation,
                rootIdentity: observed.local.rootIdentity, expectedNativeID: operation.objectID, expectedLocalIdentity: identity,
                expectedGeneration: operation.generation, expectedRootIdentity: rootIdentity) else { throw KernelError.notReady }
        let final = LocalInventory.inspect(root: root, relativePath: path)
        guard final.status == "present", final.rootIdentity == rootIdentity, final.identity == identity,
              (folder ? final.identity : final.generation) == operation.generation else { throw KernelError.conflict }
        if !folder { try await catalog.recordKernelObjectResponse(state, permit: permit) }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        try await catalog.claimRebuildItem(state.item, context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256),
                                           owner: owner, permit: permit, resident: folder ? nil : true)
    }

    func stageRebuildLocalCandidate(_ entry: RebuildImportEntry, root: URL, rootIdentity: String) async throws {
        guard entry.mayCreateLocalOnly, let previous = entry.local,
              previous.rootIdentity == rootIdentity, let oldIdentity = previous.identity else { throw KernelError.notReady }
        // System trash is a separate namespace. Do not upload its contents as
        // new files beneath an unrelated, same-named NAS directory.
        if RebuildSourceIdentity.isSystemTrashPath(entry.path) { return }
        let isFolder = entry.action == "createLocalDirectoryCandidate"
        let name = (entry.path as NSString).lastPathComponent
        if NASUploadPolicy.keepsLocalOnly(name: name, isFolder: isFolder) { return }
        let sourcePath = RemoteDriveItem.presentationPath(relativePath: entry.path, isFolder: isFolder)
        let local = LocalInventory.inspect(root: root, relativePath: sourcePath)
        guard local.status == "present", local.rootIdentity == rootIdentity, local.identity == oldIdentity,
              local.kind == (isFolder ? .directory : .file),
              local.presence == .materialized,
              let generation = isFolder ? local.identity : local.generation else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(local)
        // A local inode and an absent NAS path do not prove a new logical
        // object: the system may already associate it with a moved item at a
        // different path. Unassigned identities and any known provider ID
        // stay held until an actual callback or explicit reconciliation.
        guard let namespace else { throw KernelError.notReady }
        let scope = await ledger.scopeID, domain = await ledger.domainID
        let source = Data((scope + "\0" + domain + "\0" + rootIdentity + "\0" + oldIdentity).utf8)
        let hash = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
        let objectID = "nas-rebuild-" + hash, operationID = "rebuild-local-" + hash
        if let owner = try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: oldIdentity) {
            guard owner == objectID else { throw KernelError.inFlight }
            if let state = try await ledger.objectState(owner), let operation = try await ledger.operation(state.currentOperation) {
                try await recoverObservedRebuildClaim(operation, entry: entry, root: root, rootIdentity: rootIdentity,
                                                       identity: oldIdentity, namespace: namespace)
            }
            return
        }
        let parentPath = (entry.path as NSString).deletingLastPathComponent
        guard let parent = try await catalog.item(relativePath: parentPath), parent.isFolder, !parent.isDeleted,
              try await catalog.item(relativePath: entry.path) == nil else { throw KernelError.notReady }
        if !parent.isRoot {
            guard try await catalog.unclaimedRebuildItemIDs([parent.id]).isEmpty else { throw KernelError.notReady }
        }
        guard let native = try await NASNativeIdentityInventory.inspect(root: root, paths: [sourcePath], domainID: domain).first else { throw KernelError.notReady }
        let sourceNativeID = try await requireNewRebuildSource(native, isFolder: isFolder, rootIdentity: rootIdentity,
            localIdentity: oldIdentity, generation: generation, namespace: namespace)
        if !parent.isRoot {
            let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [parent.fileProviderRelativePath], domainID: await ledger.domainID)[0]
            try KernelNativeIdentityCheck.requireMatch(status: observed.status, actual: observed.nativeID,
                expected: parent.id, mismatch: KernelCatalogError.parentChanged)
            guard observed.local.kind == .directory, observed.local.rootIdentity == rootIdentity else { throw KernelCatalogError.parentChanged }
        }
        try await ensureDirectoryBaseline(nativeID: parent.id, root: root)
        _ = try await verifyReimportAbsence(parent: parent, name: name)
        try await ledger.requireLegacyBaselineAccess(nativeID: objectID, path: entry.path)
        try await NASKernelNativeAdapter.verifyCreationNamespace(nativeID: objectID, parentID: parent.id, name: name, ledger: ledger, catalog: catalog)
        let payload: KernelNativePayload?
        if isFolder { payload = nil }
        else {
            let storage = captures
            let snapshot = try await LocalFileWork.run {
                try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: sourcePath, storage: storage, expectedRootIdentity: rootIdentity)
            }
            guard snapshot.sourceGeneration == generation else { throw KernelError.conflict }
            payload = try await NASKernelNativeAdapter.retain(snapshot, requestID: operationID, origin: .localObservation,
                                                               storage: captures, ledger: ledger)
        }
        let after = LocalInventory.inspect(root: root, relativePath: sourcePath)
        let nativeAfter = try await NASNativeIdentityInventory.inspect(root: root, paths: [sourcePath], domainID: domain)[0]
        let afterNativeID = try await requireNewRebuildSource(nativeAfter, isFolder: isFolder, rootIdentity: rootIdentity,
            localIdentity: oldIdentity, generation: generation, namespace: namespace)
        guard after.status == "present", after.rootIdentity == rootIdentity, after.identity == oldIdentity,
              (isFolder ? after.identity : after.generation) == generation,
              afterNativeID == sourceNativeID,
              let currentParent = try await catalog.item(id: parent.id), currentParent == parent,
              try await catalog.item(relativePath: entry.path) == nil else { throw KernelError.conflict }
        let operation = KernelOperation(id: operationID, objectID: objectID, generation: generation,
            action: isFolder ? .createDirectory : .uploadNew, parentID: parent.id, name: name,
            contentSHA256: payload?.sha256, captureID: payload?.captureID, sourceNativeID: sourceNativeID)
        _ = try await ledger.admitObjectMutation(operation, clientID: profile.clientID, requestAlias: operationID,
            payloadID: payload?.id, context: .init(relativePath: entry.path, byteCount: payload?.byteCount ?? 0, md5: payload?.md5),
            expectedCurrentOperationID: nil, nativeIdentity: .init(rootIdentity: rootIdentity, localIdentity: oldIdentity, nativeID: objectID))
    }

    func drainRebuildLocal(root: URL) async throws {
        guard let namespace, let plan = namespace.importPlan else { return }
        struct AdmissionControl: Decodable { let mode: String; let path: String? }
        let controlURL = captures.deletingLastPathComponent().appendingPathComponent("rebuild-local-admission.json")
        let fd = Darwin.open(controlURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 { if errno == ENOENT { return }; throw KernelError.notReady }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= 4096 else { throw KernelError.unsafeDatabase }
        let control = try JSONDecoder().decode(AdmissionControl.self, from: handle.readToEnd() ?? Data())
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID)
        guard rootIdentity == plan.rootIdentity else { throw KernelError.wrongScope }
        let entries: [RebuildImportEntry]
        let context = RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256)
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        var cursor: String? = nil
        if control.mode == "selected", let path = control.path {
            guard let entry = try await plan.entry(path: path), entry.mayCreateLocalOnly else { throw KernelError.invalidInput }
            entries = [entry]
        } else if control.mode == "all", control.path == nil {
            let stored = try await catalog.rebuildLocalCandidateCursor(context: context, owner: owner, permit: permit)
            cursor = stored
            entries = try await plan.localCreationCandidates(afterPath: stored, limit: 4)
            if entries.isEmpty, !stored.isEmpty {
                _ = try await catalog.checkpointRebuildLocalCandidateCursor(context: context, owner: owner, permit: permit, expected: stored, next: "")
            }
        } else { throw KernelError.invalidInput }
        for entry in entries {
            try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
            do { try await stageRebuildLocalCandidate(entry, root: root, rootIdentity: rootIdentity) }
            catch is CancellationError { throw CancellationError() }
            catch {
                // Diagnostic only for an explicitly selected first candidate;
                // never include its path or produce per-file bulk log spam.
                if control.mode == "selected" {
                    let failure = error as NSError
                    let detail: String
                    if let value = error as? KernelError { detail = String(describing: value) }
                    else if let value = error as? KernelCatalogError { detail = String(describing: value) }
                    else if let value = error as? NASServiceError { detail = String(describing: value) }
                    else if let value = error as? LocalUploadCaptureError { detail = String(describing: value) }
                    else { detail = "other" }
                    NSLog("BinDrive rebuild selected admission held action=%@ error=%@ domain=%@ code=%ld", entry.action,
                          detail, failure.domain, failure.code)
                }
                // One held candidate never stops unrelated work.
            }
            if let expected = cursor {
                try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
                guard try await catalog.checkpointRebuildLocalCandidateCursor(context: context, owner: owner, permit: permit,
                    expected: expected, next: entry.path) else { return }
                cursor = entry.path
            }
        }
    }

    /// Visibility follows system acceptance, not invocation of the Finder
    /// completion. Each pass is bounded and one unresolved item never holds
    /// unrelated work. The committed intent survives app/extension restarts.
    func drainRebuildConflictHandoffs(root: URL, committed: @Sendable (RemoteDriveItem) -> Void) async throws {
        let batch = try await ledger.committedRebuildConflicts(afterSequence: rebuildConflictCursor, limit: 4)
        rebuildConflictCursor = batch.last?.sequence ?? 0
        let now = Date()
        rebuildConflictRetryAfter = rebuildConflictRetryAfter.filter { $0.value > now }
        for work in batch {
            try Task.checkCancellation(); guard mayRun() else { throw CancellationError() }
            if rebuildConflictRetryAfter[work.operation.id] != nil { continue }
            do { if let item = try await finishRebuildConflictHandoff(work, root: root) { committed(item) } }
            catch is CancellationError { throw CancellationError() }
            catch { rebuildConflictRetryAfter[work.operation.id] = now.addingTimeInterval(30) }
        }
    }

    func finishRebuildConflictHandoff(_ work: RebuildConflictWork, root: URL) async throws -> RemoteDriveItem? {
        guard let namespace, let plan = namespace.importPlan, let conflict = work.context.rebuildConflict,
              conflict.epoch == namespace.epoch, conflict.planSHA256 == plan.sourceSHA256,
              conflict.rootIdentity == plan.rootIdentity,
              let original = try await catalog.kernelObject(itemID: conflict.originalObjectID),
              let created = try await catalog.kernelObject(itemID: work.operation.objectID),
              original.item.parentID == work.operation.parentID, created.operationID == work.operation.id,
              created.item.relativePath == work.context.relativePath,
              let originalVersion = try await ledger.objectVersion(conflict.originalObjectID),
              let createdVersion = try await ledger.objectVersion(work.operation.objectID),
              originalVersion.record.revision == conflict.originalRevision, original.remoteID == originalVersion.record.id,
              createdVersion.operationID == work.operation.id, created.remoteID == createdVersion.record.id,
              let state = try await ledger.objectState(work.operation.objectID), state.currentOperation == work.operation.id,
              state.remoteConfirmed, !state.pendingProjection else { throw KernelError.notReady }
        try await requireCleanupClear(paths: [conflict.sourcePath, work.context.relativePath, original.item.relativePath, created.item.relativePath])
        let hidden = try await catalog.unclaimedRebuildItemIDs([original.item.id, created.item.id])
        if hidden.isEmpty { return nil }
        guard hidden == Set([original.item.id, created.item.id]),
              try await ledger.nativeIdentityOwner(rootIdentity: conflict.rootIdentity, localIdentity: conflict.localIdentity) == created.item.id,
              try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: ledger.domainID) == conflict.rootIdentity else { throw KernelError.conflict }
        let conflictPath = created.item.fileProviderRelativePath
        let native = try await NASNativeIdentityInventory.inspect(root: root, paths: [conflictPath], domainID: ledger.domainID)[0]
        let currentIdentity = native.local.identity
        guard native.status == "nativeIdentityObserved", native.nativeID == created.item.id,
              native.local.rootIdentity == conflict.rootIdentity, let currentIdentity,
              (currentIdentity == conflict.localIdentity || RebuildSourceIdentity.permitsZeroBirthParentRecheck(frozen: conflict.localIdentity, current: currentIdentity)),
              native.local.kind == .file, native.local.presence == .materialized, let generation = native.local.generation else { throw KernelError.notReady }
        try await verifyConflictOriginalLocal(original.item, root: root, rootIdentity: conflict.rootIdentity)
        guard
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: originalVersion.record.id) == originalVersion.record,
              try await client.observeObject(scope: profile.scope, client: profile.clientID, path: original.item.relativePath) == originalVersion.record.observation,
              try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: createdVersion.record.id) == createdVersion.record,
              try await client.observeObject(scope: profile.scope, client: profile.clientID, path: created.item.relativePath) == createdVersion.record.observation else { throw KernelError.notReady }
        let scope = profile.scope, storage = captures
        let snapshot = try await LocalFileWork.run {
            try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: conflictPath, storage: storage, expectedRootIdentity: conflict.rootIdentity)
        }
        let captured = try await NASKernelNativeAdapter.retain(snapshot, requestID: "conflict-handoff:" + conflict.requestID,
            origin: .localObservation, storage: storage, ledger: ledger)
        guard snapshot.sourceGeneration == generation, captured.sha256 == work.operation.contentSHA256,
              captured.md5 == work.context.md5, captured.byteCount == work.context.byteCount else { throw KernelError.conflict }
        let final = try await NASNativeIdentityInventory.inspect(root: root, paths: [conflictPath], domainID: ledger.domainID)[0]
        guard let committedSHA = work.operation.contentSHA256,
              RebuildSourceIdentity.permitsConflictHandoff(status: final.status, nativeID: final.nativeID, expectedNativeID: created.item.id,
                rootIdentity: final.local.rootIdentity, expectedRootIdentity: conflict.rootIdentity,
                frozenIdentity: conflict.localIdentity, currentIdentity: final.local.identity,
                observedSHA256: captured.sha256, committedSHA256: committedSHA),
              final.local.identity == currentIdentity, final.local.generation == generation,
              final.local.kind == .file, final.local.presence == .materialized else { throw KernelError.conflict }
        try await verifyConflictOriginalLocal(original.item, root: root, rootIdentity: conflict.rootIdentity)
        if currentIdentity != conflict.localIdentity {
            try await ledger.bindNativeIdentity(.init(rootIdentity: conflict.rootIdentity, localIdentity: currentIdentity, nativeID: created.item.id))
        }
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        try await catalog.completeRebuildConflictHandoff(original: original, conflict: created,
            context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256), owner: owner, permit: permit,
            requestID: conflict.requestID, rootIdentity: conflict.rootIdentity, localIdentity: conflict.localIdentity)
        return original.item
    }

    /// A placeholder already owned by the original ID is as safe as an
    /// absent leaf. Any materialized or unidentified occupant remains held.
    func verifyConflictOriginalLocal(_ original: RemoteDriveItem, root: URL, rootIdentity: String) async throws {
        let path = original.fileProviderRelativePath
        let local = LocalInventory.inspect(root: root, relativePath: path)
        guard local.rootIdentity == rootIdentity else { throw KernelError.conflict }
        if local.status == "absent" { return }
        guard local.status == "present", local.kind == .file, local.presence == .placeholder,
              let identity = local.identity, let generation = local.generation else { throw KernelError.notReady }
        let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [path], domainID: ledger.domainID)[0]
        guard observed.status == "nativeIdentityObserved", observed.nativeID == original.id,
              observed.local.rootIdentity == rootIdentity, observed.local.identity == identity,
              observed.local.generation == generation, observed.local.presence == .placeholder else { throw KernelError.conflict }
    }

    /// A real callback may arrive before or after an observed migration create.
    /// Join it only through the already-bound inode and exact protected bytes.
    func resumeObservedRebuildCreate(entry: RebuildImportEntry, local: LocalInventoryResult,
                                             proof: RebuildResolvedSource, contents: URL?, requestID: String, parentID: String,
                                             name: String, root: URL,
                                             correlationValid: @escaping @Sendable () -> Bool) async throws -> NASKernelReimportReady? {
        guard entry.mayCreateLocalOnly else { return nil }
        try requireNoHistoricalIdentityConflict(local)
        guard let rootIdentity = local.rootIdentity, let identity = local.identity,
              let owner = try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: identity),
              let state = try await ledger.objectState(owner), let operation = try await ledger.operation(state.currentOperation),
              operation.id.hasPrefix("rebuild-local-") else { return nil }
        // Once an observed create owns this local inode, failure to prove its
        // source identity must quarantine it; falling through could create a
        // second object for the same file.
        guard operation.objectID == owner, let sourceNativeID = operation.sourceNativeID, let namespace,
              operation.parentID == parentID, operation.name == name,
              let context = try await ledger.publicationContext(operationID: operation.id), context.relativePath == entry.path else { throw KernelError.conflict }
        let folder = operation.action == .createDirectory
        guard folder || operation.action == .uploadNew,
              local.kind == (folder ? .directory : .file), local.presence == .materialized,
              (folder ? local.identity : local.generation) == operation.generation else { throw KernelError.conflict }
        // The request ID and source URL were supplied by File Provider for
        // this callback. A forward URL-to-ID lookup here can wait for this
        // very callback to finish, so join only the exact ID captured before
        // background admission. An uncertain association stays unclaimed.
        guard requestID == sourceNativeID else { throw KernelError.conflict }
        let payload: KernelNativePayload?
        if folder {
            guard contents == nil else { throw KernelError.invalidInput }
            _ = try await ledger.attachObservedDirectoryCallback(rootIdentity: rootIdentity, localIdentity: identity, nativeID: owner,
                observedGeneration: operation.generation, parentID: parentID, name: name, relativePath: entry.path, requestID: requestID)
            payload = nil
        }
        else {
            guard let contents else { throw KernelError.notReady }
            let callback = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: requestID,
                root: root, storage: captures, ledger: ledger, permit: permit)
            let after = LocalInventory.inspect(root: root, relativePath: RemoteDriveItem.presentationPath(relativePath: entry.path, isFolder: false))
            guard after.status == "present", after.rootIdentity == rootIdentity, after.identity == identity,
                  after.generation == operation.generation else { throw KernelError.conflict }
            _ = try await ledger.attachObservedCreationCallback(rootIdentity: rootIdentity, localIdentity: identity, nativeID: owner,
                observedGeneration: operation.generation, parentID: parentID, name: name, relativePath: entry.path, callbackPayloadID: callback.id)
            payload = callback
        }
        // The system has already resolved this genuine callback's source.
        // Reuse that proof while the callback is alive: a new forward lookup
        // can itself wait for this callback, leaving both sides blocked.
        // The verifier never escapes into the background and is repeated by
        // the existing send and hidden-projection fences.
        let verifier: @Sendable () async throws -> Void = { [self] in
            try Task.checkCancellation()
            let current = LocalInventory.inspect(root: root, relativePath: entry.path)
            guard mayRun(), correlationValid(),
                  proof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: entry.path, current: current),
                  current.rootIdentity == rootIdentity, current.identity == identity,
                  (folder ? current.identity : current.generation) == operation.generation,
                  try await ledger.nativeIdentityOwner(rootIdentity: rootIdentity, localIdentity: identity) == owner,
                  let head = try await ledger.objectState(owner), head.currentOperation == operation.id,
                  correlationValid() else { throw KernelError.notReady }
            if proof.documentIDRequiresCorrelation {
                guard let refreshed = try await resolveApprovedOrphanDocument(requestID: requestID, parentID: parentID,
                    root: root, allowExisting: true, hasContents: contents != nil),
                      refreshed.documentIDRequiresCorrelation,
                      refreshed.matches(requestID: requestID, parentID: parentID, root: root, relativePath: entry.path, current: current),
                      correlationValid() else { throw KernelError.notReady }
            }
            try Task.checkCancellation()
        }
        try await verifier()
        if try await ledger.operationState(operation.id) != "committed" {
            try await writableHealth()
            if let awakened = try await ledger.claimForObservedSourceCallback(owner: processOwner, operationID: operation.id,
                requestID: requestID, rootIdentity: rootIdentity, localIdentity: identity) {
                try await execute(awakened.lease, recovery: awakened.recovery, committed: { _ in }, directSourceProof: verifier)
            } else if let recovery = try await ledger.claimUncertain(owner: processOwner, operationID: operation.id) {
                try await execute(recovery, recovery: true, committed: { _ in }, directSourceProof: verifier)
            } else if let ready = try await ledger.claim(owner: processOwner, operationID: operation.id) {
                try await execute(ready, recovery: false, committed: { _ in }, directSourceProof: verifier)
            }
        }
        if try await ledger.operationState(operation.id) == "committed" {
            _ = try await projectObjectOperation(operation.id, directSourceProof: verifier)
        }
        guard let head = try await ledger.objectState(owner), head.currentOperation == operation.id,
              head.remoteConfirmed, !head.pendingProjection,
              let version = try await ledger.objectVersion(owner), version.operationID == operation.id,
              version.localGeneration == operation.generation, !version.record.deleted,
              version.record.observation.path == entry.path,
              let itemState = try await catalog.kernelObject(itemID: owner),
              itemState.operationID == operation.id, itemState.generation == operation.generation,
              itemState.item.eTag == version.record.revision,
              itemState.item.relativePath == entry.path else { throw KernelError.notReady }
        let item = itemState.item
        let final = LocalInventory.inspect(root: root, relativePath: RemoteDriveItem.presentationPath(relativePath: entry.path, isFolder: folder))
        guard final.status == "present", final.rootIdentity == rootIdentity, final.identity == identity,
              (folder ? final.identity : final.generation) == operation.generation else { throw KernelError.conflict }
        guard let plan = namespace.importPlan else { throw KernelError.notReady }
        let claim = NASKernelObservedRebuildClaim(item: item, context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256),
            root: root, rootIdentity: rootIdentity, identity: identity, generation: operation.generation, isFolder: folder)
        if let payload {
            let response = try await ledger.prepareNativeResponse(payloadID: payload.id, objectID: owner, observedGeneration: operation.generation)
            return .init(item: item, hasLocalBody: true, existing: nil, creation: .init(item: item, response: response), observedClaim: claim)
        }
        return .init(item: item, hasLocalBody: false, existing: nil, creation: nil, observedClaim: claim)
    }

    /// Preserve a genuinely different callback body as a separate conditional
    /// create. The original stays hidden until the system accepts the new ID
    /// and the two-item catalog handoff has been independently verified.
    func admitRebuildConflict(entry: RebuildImportEntry, local: LocalInventoryResult, proof: RebuildResolvedSource,
        payload: KernelNativePayload, candidate: RemoteDriveItem, original: KernelObjectVersion, parent: RemoteDriveItem,
        requestID: String, root: URL, correlationValid: @escaping @Sendable () -> Bool) async throws -> NASKernelReimportReady {
        guard let namespace, let plan = namespace.importPlan, entry.action == "preserveBoth",
              let previous = entry.local, previous.identity == local.identity, previous.rootIdentity == local.rootIdentity,
              previous.presence == .materialized, local.presence == .materialized, local.kind == .file,
              let identity = local.identity, let rootIdentity = local.rootIdentity, let generation = local.generation,
              rootIdentity == plan.rootIdentity, payload.origin == .nativeCallback, payload.requestID == requestID,
              payload.sha256 != original.record.observation.sha256,
              candidate.id == original.record.native_id, candidate.relativePath == entry.path,
              try await catalog.unclaimedRebuildItemIDs([candidate.id]).contains(candidate.id), correlationValid() else { throw KernelError.conflict }
        try requireNoHistoricalIdentityConflict(local)
        try await ledger.requireLegacyBaselineAccess(nativeID: candidate.id, path: entry.path)
        let name = try RebuildConflictName.make(originalName: candidate.name, scope: profile.scope, requestID: requestID)
        let target = [parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        let domain = await ledger.domainID
        let bytes = try JSONEncoder().encode([profile.scope, domain, rootIdentity, identity, requestID])
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let objectID = "nas-conflict-" + digest, operationID = "rebuild-conflict-" + digest
        let context = RebuildConflictContext(epoch: namespace.epoch, planSHA256: plan.sourceSHA256, rootIdentity: rootIdentity,
            localIdentity: identity, localGeneration: generation, sourcePath: entry.path, requestID: requestID,
            originalObjectID: candidate.id, originalRevision: original.record.revision)
        let operation = KernelOperation(id: operationID, objectID: objectID, generation: generation, action: .uploadNew,
            parentID: parent.id, name: name, contentSHA256: payload.sha256, captureID: payload.captureID)
        let verifier: @Sendable () async throws -> Void = { [self] in
            try Task.checkCancellation()
            let current = LocalInventory.inspect(root: root, relativePath: entry.path)
            guard mayRun(), correlationValid(), current.rootIdentity == rootIdentity, current.identity == identity,
                  current.generation == generation, current.presence == .materialized,
                  proof.matches(requestID: requestID, parentID: parent.id, root: root, relativePath: entry.path, current: current),
                  let head = try await ledger.objectVersion(candidate.id), head == original,
                  let state = try await catalog.kernelObject(itemID: candidate.id), state.item == candidate,
                  state.remoteID == original.record.id, state.item.eTag == original.record.revision,
                  try await client.objectRecord(scope: profile.scope, client: profile.clientID, objectID: original.record.id) == original.record,
                  try await client.observeObject(scope: profile.scope, client: profile.clientID, path: entry.path) == original.record.observation,
                  correlationValid() else { throw KernelError.conflict }
            try await self.requireNoHistoricalIdentityConflict(current)
            if proof.documentIDRequiresCorrelation {
                guard let refreshed = try await self.resolveApprovedOrphanDocument(requestID: requestID, parentID: parent.id,
                    root: root, allowExisting: true, hasContents: true), refreshed.documentIDRequiresCorrelation,
                      refreshed.matches(requestID: requestID, parentID: parent.id, root: root, relativePath: entry.path, current: current),
                      correlationValid() else { throw KernelError.notReady }
            }
        }
        try await verifier()
        if try await ledger.operation(operationID) == nil {
            let localTarget = LocalInventory.inspect(root: root, relativePath: target)
            guard localTarget.status == "absent", localTarget.rootIdentity == rootIdentity else { throw KernelError.conflict }
            _ = try await verifyReimportAbsence(parent: parent, name: name)
        }
        _ = try await ledger.admitObjectMutation(operation, clientID: profile.clientID, requestAlias: "rebuild-conflict:" + digest,
            payloadID: payload.id, context: .init(relativePath: target, byteCount: payload.byteCount, md5: payload.md5, rebuildConflict: context),
            expectedCurrentOperationID: nil, nativeIdentity: .init(rootIdentity: rootIdentity, localIdentity: identity, nativeID: objectID))
        if try await ledger.operationState(operationID) != "committed" {
            try await writableHealth(); try await recoverOwners()
            if let awakened = try await ledger.claimForObservedSourceCallback(owner: processOwner, operationID: operationID,
                requestID: requestID, rootIdentity: rootIdentity, localIdentity: identity) {
                try await execute(awakened.lease, recovery: awakened.recovery, committed: { _ in }, directSourceProof: verifier)
            } else if let recovery = try await ledger.claimUncertain(owner: processOwner, operationID: operationID) {
                try await execute(recovery, recovery: true, committed: { _ in }, directSourceProof: verifier)
            } else if let ready = try await ledger.claim(owner: processOwner, operationID: operationID) {
                try await execute(ready, recovery: false, committed: { _ in }, directSourceProof: verifier)
            }
        }
        let item = try await projectObjectOperation(operationID, directSourceProof: verifier)
        try await verifier()
        let response = try await ledger.prepareNativeResponse(payloadID: payload.id, objectID: objectID, observedGeneration: generation)
        return .init(item: item, hasLocalBody: true, existing: nil, creation: .init(item: item, response: response))
    }

    /// Bind a genuine Finder create to frozen local identity and two matching
    /// protected bodies. The durable operation uses the existing rebuild
    /// replay guards: background recovery never inherits this callback's
    /// in-process correlation and must independently reobserve system identity.
    func admitCorroboratedRebuildFile(entry: RebuildImportEntry, local: LocalInventoryResult,
                                             proof: RebuildResolvedSource, contents: URL, requestID: String,
                                             parentID: String, name: String, root: URL,
                                             correlationValid: @escaping @Sendable () -> Bool) async throws -> NASKernelReimportReady {
        try requireNoHistoricalIdentityConflict(local)
        guard entry.action == "uploadLocalOnlyCandidate", proof.documentIDRequiresCorrelation,
              let namespace, let plan = namespace.importPlan, let identity = local.identity,
              let rootIdentity = local.rootIdentity, rootIdentity == plan.rootIdentity,
              let generation = local.generation, local.presence == .materialized,
              correlationValid() else { throw KernelError.notReady }
        let scope = await ledger.scopeID, domain = await ledger.domainID
        let evidence = Data((scope + "\0" + domain + "\0" + rootIdentity + "\0" + identity).utf8)
        let hash = SHA256.hash(data: evidence).map { String(format: "%02x", $0) }.joined()
        let objectID = "nas-rebuild-" + hash, operationID = "rebuild-local-" + hash
        let verifier: @Sendable () async throws -> Void = { [self] in
            try Task.checkCancellation()
            guard correlationValid(), let refreshed = try await resolveApprovedOrphanDocument(requestID: requestID,
                parentID: parentID, root: root, allowExisting: true, hasContents: true),
                  refreshed.documentIDRequiresCorrelation, refreshed.local.path == entry.path,
                  refreshed.local.rootIdentity == rootIdentity, refreshed.local.identity == identity,
                  refreshed.local.generation == generation, correlationValid() else { throw KernelError.notReady }
            try Task.checkCancellation()
        }
        try await verifier()
        let (staged, observed, after) = try await NASKernelNativeAdapter.protectMatchingReimportEvidence(contents: contents,
            requestID: requestID, root: root, relativePath: entry.path, local: local, storage: captures, ledger: ledger, permit: permit)
        guard after.identity == identity, after.generation == generation else { throw KernelError.conflict }
        try await verifier()
        if try await ledger.operation(operationID) == nil {
            guard try await catalog.item(id: requestID) == nil, try await ledger.objectVersion(requestID) == nil,
                  try await namespace.entry(nativeID: requestID) == nil,
                  let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted else { throw KernelError.conflict }
            try await ensureDirectoryBaseline(nativeID: parentID, root: root)
            _ = try await verifyReimportAbsence(parent: parent, name: name)
            try await ledger.requireLegacyBaselineAccess(nativeID: objectID, path: entry.path)
            try await NASKernelNativeAdapter.verifyCreationNamespace(nativeID: objectID, parentID: parentID, name: name, ledger: ledger, catalog: catalog)
        }
        try await verifier()
        let operation = KernelOperation(id: operationID, objectID: objectID, generation: generation, action: .uploadNew,
            parentID: parentID, name: name, contentSHA256: observed.sha256, captureID: observed.captureID, sourceNativeID: requestID)
        _ = try await ledger.admitObjectMutation(operation, clientID: profile.clientID, requestAlias: operationID,
            payloadID: observed.id, context: .init(relativePath: entry.path, byteCount: observed.byteCount, md5: observed.md5),
            expectedCurrentOperationID: nil, nativeIdentity: .init(rootIdentity: rootIdentity, localIdentity: identity, nativeID: objectID))
        _ = try await ledger.attachObservedCreationCallback(rootIdentity: rootIdentity, localIdentity: identity, nativeID: objectID,
            observedGeneration: generation, parentID: parentID, name: name, relativePath: entry.path, callbackPayloadID: staged.id)
        try await verifier()
        if try await ledger.operationState(operationID) != "committed" {
            try await writableHealth()
            if let awakened = try await ledger.claimForObservedSourceCallback(owner: processOwner, operationID: operationID,
                requestID: requestID, rootIdentity: rootIdentity, localIdentity: identity) {
                try await execute(awakened.lease, recovery: awakened.recovery, committed: { _ in }, directSourceProof: verifier)
            } else if let recovery = try await ledger.claimUncertain(owner: processOwner, operationID: operationID) {
                try await execute(recovery, recovery: true, committed: { _ in }, directSourceProof: verifier)
            } else if let ready = try await ledger.claim(owner: processOwner, operationID: operationID) {
                try await execute(ready, recovery: false, committed: { _ in }, directSourceProof: verifier)
            }
        }
        let item = try await projectObjectOperation(operationID, directSourceProof: verifier)
        let response = try await ledger.prepareNativeResponse(payloadID: staged.id, objectID: objectID, observedGeneration: generation)
        let claim = NASKernelObservedRebuildClaim(item: item, context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256),
            root: root, rootIdentity: rootIdentity, identity: identity, generation: generation, isFolder: false)
        return .init(item: item, hasLocalBody: true, existing: nil, creation: .init(item: item, response: response), observedClaim: claim)
    }

    /// Avoid a system round-trip for every unclaimed placeholder. Existing
    /// claims and changed inodes need the extra candidate URL proof; a race
    /// after this hint is still rejected by the actual callback checks.
    public func requiresReimportCandidateURL(parentID: String, name: String, root: URL) async throws -> Bool {
        guard let plan = namespace?.importPlan,
              let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted,
              let candidate = try await catalog.item(parentID: parentID, name: name) else { return false }
        if try await catalog.unclaimedRebuildItemIDs([candidate.id]).isEmpty { return true }
        let path = [parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        guard let previous = try await plan.entry(path: path)?.local else { return false }
        let current = LocalInventory.inspect(root: root, relativePath: path)
        return current.identity != previous.identity
    }

    func verifiedReimportParent(parentID: String, root: URL, namespace: PreparedNamespaceStore,
                                        plan: RebuildImportPlan) async throws -> (RemoteDriveItem, String, LocalFileMetadata)? {
        guard let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted else { Self.orphanLog.notice("miss parent"); return nil }
        let rootMetadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: "")
        let parentPath = parent.isRoot ? "" : parent.relativePath
        let parentMetadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: parentPath)
        guard rootMetadata.identity == plan.rootIdentity, parentMetadata.kind == .directory, !parentMetadata.isDataless else { Self.orphanLog.notice("miss rootOrParentState"); return nil }
        if parent.isRoot { guard parentMetadata.identity == plan.rootIdentity else { Self.orphanLog.notice("miss rootBinding"); return nil } }
        else {
            let owner = try await ledger.nativeIdentityOwner(rootIdentity: plan.rootIdentity, localIdentity: parentMetadata.identity)
            if owner != parentID {
                let pathHash = SHA256.hash(data: Data(parentPath.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
                guard owner == nil else { Self.orphanLog.notice("miss parentBinding owner=different pathHash=\(pathHash, privacy: .public)"); return nil }
                // A claimed parent can predate native identity binding. Never
                // infer it from the path alone: require the frozen inode and
                // an independent, current public File Provider identity.
                guard let parentEntry = try await plan.entry(path: parentPath),
                      let previous = parentEntry.local, previous.kind == .directory,
                      let previousIdentity = previous.identity,
                      (previousIdentity == parentMetadata.identity || RebuildSourceIdentity.permitsZeroBirthParentRecheck(frozen: previousIdentity, current: parentMetadata.identity)),
                      previous.rootIdentity == plan.rootIdentity,
                      try await catalog.isClaimedRebuildItem(id: parentID, epoch: namespace.epoch, path: parentPath) else {
                    Self.orphanLog.notice("miss parentBinding owner=missing pathHash=\(pathHash, privacy: .public)"); return nil
                }
                let domain = await ledger.domainID
                let parentKey = NativeIdentityQueryCoordinator.Key(rootPath: root.standardizedFileURL.path, parentPath: parentPath,
                    parentIdentity: parentMetadata.identity, domain: domain)
                let verified = try await Self.parentIdentityResolver.resolve(key: parentKey, url: root.appendingPathComponent(parentPath))
                guard verified.item == parentID, verified.domain == domain,
                      try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == plan.rootIdentity,
                      RebuildDirectoryIdentity.matches(parentMetadata, try LocalUploadSnapshotter.metadata(root: root, relativePath: parentPath)) else {
                    Self.orphanLog.notice("miss publicParentIdentity pathHash=\(pathHash, privacy: .public)"); return nil
                }
            }
        }
        return (parent, parentPath, parentMetadata)
    }

    /// Bounded compatibility lookup for frozen files. Existing files require
    /// a caller-verified system correlation and still pass content/NAS checks.
    public func resolveApprovedOrphanDocument(requestID: String, parentID: String, root: URL,
                                              allowExisting: Bool = false, hasContents: Bool = false) async throws -> RebuildResolvedSource? {
        guard mayRun() else { Self.orphanLog.notice("miss paused"); return nil }
        guard let documentID = RebuildSourceIdentity.temporaryDocumentID(requestID) else { Self.orphanLog.notice("miss requestFormat"); return nil }
        guard let namespace, let plan = namespace.importPlan,
              let (_, parentPath, parentMetadata) = try await verifiedReimportParent(parentID: parentID, root: root, namespace: namespace, plan: plan) else { return nil }
        try plan.requireCleanupSnapshot()
        let key = RebuildOrphanDocumentIndex.Key(rootPath: root.standardizedFileURL.path, rootIdentity: plan.rootIdentity,
            parentID: parentID, parentPath: parentPath, parentIdentity: parentMetadata.identity, epoch: namespace.epoch, planHash: plan.sourceSHA256,
            includeExisting: allowExisting)
        guard let path = try await Self.orphanDocumentIndex.lookup(documentID, key: key, root: root, parent: parentMetadata, plan: plan, mayRun: mayRun) else { Self.orphanLog.notice("miss noUniqueApprovedDocument"); return nil }
        try await requireCleanupClear(paths: [path])
        guard mayRun(), try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == plan.rootIdentity,
              RebuildDirectoryIdentity.matches(parentMetadata, try LocalUploadSnapshotter.metadata(root: root, relativePath: parentPath)),
              let directEntry = try await plan.entry(path: path) else { Self.orphanLog.notice("miss changedParentOrPlan"); return nil }
        let entry: RebuildImportEntry
        if directEntry.action == "holdNameOrPresentationCollision" {
            let prefix = parentPath.isEmpty ? "" : parentPath + "/"
            guard allowExisting, !hasContents, path.hasPrefix(prefix),
                  let alias = try await plan.placeholderPresentationAlias(parentPath: parentPath, sourceName: String(path.dropFirst(prefix.count))),
                  Data(alias.sourcePath.utf8) == Data(path.utf8) else { return nil }
            entry = alias.remoteEntry
        } else { entry = directEntry }
        guard let previous = entry.local else { return nil }
        let current = LocalInventory.inspect(root: root, relativePath: path)
        let allowedOrphan = entry.action == "recoverLocalPlaceholderWithoutNAS" && !hasContents && current.presence == .placeholder
        let allowedExisting = allowExisting && entry.action == "preserveBoth" &&
            ((hasContents && current.presence == .materialized) || (!hasContents && current.presence == .placeholder))
        let allowedLocalOnly = allowExisting && entry.action == "uploadLocalOnlyCandidate" && hasContents && current.presence == .materialized
        guard allowedOrphan || allowedExisting || allowedLocalOnly, current.status == "present", current.kind == .file, current.presence == previous.presence,
              current.rootIdentity == plan.rootIdentity, current.identity == previous.identity else { Self.orphanLog.notice("miss changedLocal"); return nil }
        let metadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: path)
        guard metadata.kind == .file, metadata.isDataless == (current.presence == .placeholder), metadata.identity == current.identity, metadata.generation == current.generation,
              try LocalUploadSnapshotter.documentIdentifier(root: root, relativePath: path, expected: metadata) == documentID else { Self.orphanLog.notice("miss changedDocumentID"); return nil }
        let proof = RebuildResolvedSource(requestID: requestID, parentID: parentID, root: root, parentRelativePath: parentPath,
            sourceURL: root.appendingPathComponent(path), verifiedDocumentID: documentID, documentIDRequiresCorrelation: allowedExisting || allowedLocalOnly)
        guard let proof, proof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: path, current: current) else { Self.orphanLog.notice("miss proof"); return nil }
        return proof
    }

    /// Resolve a reviewed dataless child when the system's temporary parent
    /// has not been adopted. Both temporary-ID formats must already have been
    /// independently corroborated against other system-provided URLs. This is
    /// only source evidence; the recovery transaction performs NAS checks.
    public func resolveApprovedOrphanInMissingParent(requestID: String, parentID: String, root: URL,
                                                    correlationValid: @escaping @Sendable () -> Bool) async throws -> RebuildResolvedSource? {
        guard mayRun(), correlationValid(), let documentID = RebuildSourceIdentity.temporaryDocumentID(requestID),
              let parentInode = RebuildSourceIdentity.temporaryDirectoryFileID(parentID),
              let namespace, let plan = namespace.importPlan,
              try await catalog.item(id: parentID) == nil, try await ledger.objectState(parentID) == nil,
              try await ledger.objectVersion(parentID) == nil, try await namespace.entry(nativeID: parentID) == nil,
              let parentURL = LocalInventory.directoryURL(root: root, expectedRootIdentity: plan.rootIdentity, inode: parentInode) else { return nil }
        try plan.requireCleanupSnapshot()
        let rootPath = root.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let folderPath = parentURL.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        guard folderPath.hasPrefix(rootPath + "/") else { return nil }
        let parentPath = String(folderPath.dropFirst(rootPath.count + 1))
        guard let parentEntry = try await plan.entry(path: parentPath), parentEntry.action == "createLocalDirectoryCandidate",
              let frozen = parentEntry.local, frozen.kind == .directory, frozen.presence == .materialized,
              frozen.rootIdentity == plan.rootIdentity, let frozenIdentity = frozen.identity else { return nil }
        let parent = try LocalUploadSnapshotter.metadata(root: root, relativePath: parentPath)
        guard parent.kind == .directory, !parent.isDataless,
              parent.identity == frozenIdentity || RebuildSourceIdentity.permitsZeroBirthParentRecheck(frozen: frozenIdentity, current: parent.identity),
              RebuildSourceIdentity.inode(fromLocalIdentity: parent.identity) == parentInode else { return nil }
        let key = RebuildOrphanDocumentIndex.Key(rootPath: root.standardizedFileURL.path, rootIdentity: plan.rootIdentity,
            parentID: parentID, parentPath: parentPath, parentIdentity: parent.identity, epoch: namespace.epoch,
            planHash: plan.sourceSHA256, includeExisting: false)
        guard let path = try await Self.orphanDocumentIndex.lookup(documentID, key: key, root: root, parent: parent, plan: plan, mayRun: mayRun),
              let entry = try await plan.entry(path: path), entry.action == "recoverLocalPlaceholderWithoutNAS",
              let previous = entry.local, previous.kind == .file, previous.presence == .placeholder,
              previous.rootIdentity == plan.rootIdentity, let identity = previous.identity else { return nil }
        try await requireCleanupClear(paths: [path])
        let current = LocalInventory.inspect(root: root, relativePath: path)
        guard current.status == "present", current.kind == .file, current.presence == .placeholder,
              current.rootIdentity == plan.rootIdentity, current.identity == identity,
              try LocalUploadSnapshotter.metadata(root: root, relativePath: "").identity == plan.rootIdentity,
              RebuildDirectoryIdentity.matches(parent, try LocalUploadSnapshotter.metadata(root: root, relativePath: parentPath)),
              correlationValid(), let proof = RebuildResolvedSource(requestID: requestID, parentID: parentID, root: root,
                parentRelativePath: parentPath, sourceURL: root.appendingPathComponent(path), verifiedDocumentID: documentID,
                documentIDRequiresCorrelation: true),
              proof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: path, current: current) else { return nil }
        return proof
    }

    /// Archive a genuine nil-content import only after proving the missing
    /// parent from its authenticated, physically bound NAS ancestor. The
    /// caller still owns the real File Provider completion; no ACK is forged.
    public func recoverApprovedOrphanInMissingParent(sourceProof: RebuildResolvedSource, requestID: String, parentID: String,
                                                      root: URL, backingStoreIdentity: Data?, tagData: Data?,
                                                      correlationValid: @escaping @Sendable () -> Bool) async throws {
        guard mayRun(), correlationValid(), sourceProof.verifiedDocumentID != nil, sourceProof.documentIDRequiresCorrelation,
              let namespace, let plan = namespace.importPlan,
              let entry = try await plan.entry(path: sourceProof.local.path), entry.action == "recoverLocalPlaceholderWithoutNAS",
              let previous = entry.local, previous.kind == .file, previous.presence == .placeholder,
              previous.rootIdentity == plan.rootIdentity, let identity = previous.identity,
              try await catalog.item(id: parentID) == nil, try await ledger.objectState(parentID) == nil,
              try await ledger.objectVersion(parentID) == nil, try await namespace.entry(nativeID: parentID) == nil else { throw KernelError.notReady }
        try plan.requireCleanupSnapshot()
        try await requireCleanupClear(paths: [entry.path])
        let scope = await ledger.scopeID, domain = await ledger.domainID
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: domain)
        let data = try Data(contentsOf: namespace.reimportMarker)
        guard data.count <= 16_384 else { throw KernelError.invalidInput }
        let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: data)
        try marker.validate(epoch: namespace.epoch, scope: scope, domain: domain, rootIdentity: rootIdentity,
            namespaceSHA256: namespace.sourceSHA256, reconciliationSHA256: plan.sourceSHA256, backingStoreIdentity: backingStoreIdentity)
        guard rootIdentity == plan.rootIdentity, let listSHA = marker.recoveryListSHA256,
              let archiveSHA = marker.recoveryArchiveSHA256 else { throw KernelError.notReady }
        let local = LocalInventory.inspect(root: root, relativePath: entry.path)
        guard local.status == "present", local.kind == .file, local.presence == .placeholder,
              local.rootIdentity == rootIdentity, local.identity == identity,
              sourceProof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: entry.path, current: local) else { throw KernelError.conflict }
        let missingParentPath = (entry.path as NSString).deletingLastPathComponent
        let ancestorPath = (missingParentPath as NSString).deletingLastPathComponent
        guard let ancestor = try await catalog.item(relativePath: ancestorPath), ancestor.isFolder, !ancestor.isDeleted,
              ancestor.relativePath.utf8.elementsEqual(ancestorPath.utf8) else { throw KernelError.notReady }
        if !ancestor.isRoot {
            guard try await catalog.isClaimedRebuildItem(id: ancestor.id, epoch: namespace.epoch, path: ancestorPath) else { throw KernelError.notReady }
        }
        let record: NASObjectRecord
        if let version = try await ledger.objectVersion(ancestor.id) {
            guard !version.record.deleted, version.record.native_id == ancestor.id,
                  ancestor.eTag == version.record.revision else { throw KernelError.conflict }
            record = version.record
        } else {
            guard let prepared = try await namespace.entry(nativeID: ancestor.id),
                  prepared.path.utf8.elementsEqual(ancestorPath.utf8), prepared.kind == "directory",
                  ancestor.eTag == prepared.versionHint, let reference = prepared.nasReference, !reference.deleted else { throw KernelError.notReady }
            record = reference
        }
        try record.validateReference(scope: profile.scope, client: profile.clientID, objectID: record.id)
        guard record.native_id == ancestor.id, record.observation.path.utf8.elementsEqual(ancestorPath.utf8),
              let proof = try await NASKernelRecoveryAncestor.read(targetPath: entry.path, ancestor: record.observation,
                  scope: profile.scope, clientID: profile.clientID, transport: client),
              proof.missingComponent.precomposedStringWithCanonicalMapping == (missingParentPath as NSString).lastPathComponent.precomposedStringWithCanonicalMapping else { throw KernelError.conflict }
        guard mayRun(), correlationValid(), try await catalog.item(id: ancestor.id) == ancestor,
              try await catalog.rebuildCatalogContext() == RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256),
              let refreshed = try await resolveApprovedOrphanInMissingParent(requestID: requestID, parentID: parentID, root: root,
                  correlationValid: correlationValid),
              refreshed.local.path == entry.path, refreshed.local.identity == local.identity, refreshed.local.generation == local.generation else { throw KernelError.conflict }
        let recovery = try RebuildRecoveryStore(url: namespace.reimportMarker.deletingLastPathComponent().appendingPathComponent("rebuild-recovery.sqlite"),
            scope: profile.scope, domain: domain, epoch: namespace.epoch, rootIdentity: rootIdentity,
            sourceSHA256: plan.sourceSHA256, reviewSHA256: listSHA, archiveSHA256: archiveSHA)
        try await recovery.record(.init(requestID: requestID, local: refreshed.local, nasDirectorySnapshot: proof.snapshot,
                                        tagData: tagData, ancestorProof: proof))
        guard mayRun(), correlationValid(),
              sourceProof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: entry.path,
                                  current: LocalInventory.inspect(root: root, relativePath: entry.path)) else { throw KernelError.conflict }
    }

    /// This only resolves a candidate for an actual mayAlreadyExist directory
    /// callback. It never creates a NAS object or independently claims a row.
    public func resolveApprovedExistingDirectory(requestID: String, parentID: String, expectedName: String,
                                                  root: URL) async throws -> RebuildResolvedSource? {
        guard mayRun(), let fileID = RebuildSourceIdentity.temporaryDirectoryFileID(requestID),
              let namespace, let plan = namespace.importPlan,
              let (_, parentPath, parentMetadata) = try await verifiedReimportParent(parentID: parentID, root: root, namespace: namespace, plan: plan),
              let url = LocalInventory.directoryURL(root: root, expectedRootIdentity: plan.rootIdentity, inode: fileID),
              let name = RebuildSourceIdentity.callbackSourceName(root: root, parentRelativePath: parentPath, source: url),
              name.precomposedStringWithCanonicalMapping == expectedName.precomposedStringWithCanonicalMapping else { return nil }
        let path = [parentPath, name].filter { !$0.isEmpty }.joined(separator: "/")
        guard let entry = try await plan.entry(path: path), entry.action == "preserveBoth",
              let previous = entry.local, previous.kind == .directory, previous.presence == .materialized,
              let candidate = try await catalog.item(parentID: parentID, name: name), candidate.isFolder, !candidate.isDeleted,
              candidate.relativePath == path, candidate.availabilityPolicy.rawValue == entry.policy,
              try await catalog.unclaimedRebuildItemIDs([candidate.id]).contains(candidate.id) else { return nil }
        let current = LocalInventory.inspect(root: root, relativePath: path)
        guard current.status == "present", current.kind == .directory, current.presence == .materialized,
              current.rootIdentity == plan.rootIdentity, current.identity == previous.identity,
              RebuildDirectoryIdentity.matches(parentMetadata, try LocalUploadSnapshotter.metadata(root: root, relativePath: parentPath)),
              let proof = RebuildResolvedSource(requestID: requestID, parentID: parentID, root: root,
                  parentRelativePath: parentPath, sourceURL: url, verifiedDirectoryFileID: fileID),
              proof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: path, current: current) else { return nil }
        return proof
    }

    /// A missing catalog row is not proof that a previously known remote
    /// parent was deleted. Keep such identities pending until projection.
    public func isKnownRebuildParent(_ parentID: String) async throws -> Bool {
        guard let namespace else { return true }
        if try await namespace.entry(nativeID: parentID) != nil { return true }
        if try await ledger.objectState(parentID) != nil { return true }
        return try await ledger.objectVersion(parentID) != nil
    }

    public func reimportCallback(contents: URL?, sourceURL: URL, sourceProof: RebuildResolvedSource, existingCandidateURL: URL?, requestID: String, parentID: String, name: String,
                                 isFolder: Bool, root: URL, backingStoreIdentity: Data?, allowMissingPlaceholderRemoval: Bool,
                                 tagData: Data? = nil, isDocumentCorrelationValid: @escaping @Sendable () -> Bool = { false },
                                 isDirectoryCorrelationValid: @escaping @Sendable () -> Bool = { false }) async throws -> NASKernelReimportReady {
        guard let namespace, let plan = namespace.importPlan,
              let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted,
              !name.isEmpty, !name.contains("/"), !name.contains("\0"), ![".", ".."].contains(name) else { throw KernelError.notReady }
        try plan.requireCleanupSnapshot()
        let rootIdentity = try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: await ledger.domainID)
        let data = try Data(contentsOf: namespace.reimportMarker)
        guard data.count <= 16_384 else { throw KernelError.invalidInput }
        let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: data)
        try await marker.validate(epoch: namespace.epoch, scope: ledger.scopeID, domain: ledger.domainID,
            rootIdentity: rootIdentity, namespaceSHA256: namespace.sourceSHA256,
            reconciliationSHA256: plan.sourceSHA256, backingStoreIdentity: backingStoreIdentity)
        guard rootIdentity == plan.rootIdentity else { throw KernelError.wrongScope }
        let sourcePath = [parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        guard try await !plan.isCleanupHeld(path: sourcePath) else { throw KernelError.notReady }
        let directPlan = try await plan.entry(path: sourcePath)
        var presentationAlias: RebuildPresentationAlias?
        var presentationCandidate: RemoteDriveItem?
        if directPlan?.action == "holdNameOrPresentationCollision", !isFolder, contents == nil, allowMissingPlaceholderRemoval,
           let alias = try await plan.placeholderPresentationAlias(parentPath: parent.relativePath, sourceName: name) {
            let parentReady = parent.isRoot ? true : try await catalog.isClaimedRebuildItem(id: parent.id, epoch: namespace.epoch, path: parent.relativePath)
            guard parentReady,
                  let candidate = try await catalog.item(parentID: parent.id, name: (alias.remoteEntry.path as NSString).lastPathComponent),
                  Data(candidate.relativePath.utf8) == Data(alias.remoteEntry.path.utf8), !candidate.isFolder,
                  try await catalog.unclaimedRebuildItemIDs([candidate.id]).contains(candidate.id) else { throw KernelError.conflict }
            presentationAlias = alias; presentationCandidate = candidate
        }
        let path = presentationAlias?.remoteEntry.path ?? sourcePath
        // A `.pkgf` NAS object is presented as `.pkgf.tar`; all native
        // identity and generation checks must use the actual local URL while
        // catalog and NAS operations retain the original remote path.
        let localPath = presentationAlias == nil ? path : sourcePath
        // Reimport under the local system trash must not claim, upload, or
        // reject-as-nil against a separate NAS .Trash directory. The pending
        // item is kept until dedicated trash identity/recovery is available.
        guard !RebuildSourceIdentity.isSystemTrashPath(localPath) else { throw KernelError.notReady }
        guard RebuildSourceIdentity.matchesCallbackPath(root: root, source: sourceURL, relativePath: localPath) else { throw KernelError.conflict }
        let planned = presentationAlias?.remoteEntry ?? directPlan
        let local = LocalInventory.inspect(root: root, relativePath: localPath)
        if planned?.mayCreateLocalOnly == true { try requireNoHistoricalIdentityConflict(local) }
        guard sourceProof.sourceURL == sourceURL.standardizedFileURL,
              sourceProof.matches(requestID: requestID, parentID: parentID, root: root, relativePath: localPath, current: local) else { throw KernelError.conflict }
        @Sendable func correlationValid() -> Bool {
            (!sourceProof.documentIDRequiresCorrelation || isDocumentCorrelationValid()) &&
                (sourceProof.verifiedDirectoryFileID == nil || isDirectoryCorrelationValid())
        }
        if let documentID = sourceProof.verifiedDocumentID {
            // Recheck the document ID and frozen physical identity. An orphan
            // still requires the approved archive and fresh NAS absence;
            // an existing file follows the protected-byte and NAS checks.
            guard !isFolder,
                  let entry = planned,
                  let previous = entry.local, previous.identity == local.identity,
                  previous.rootIdentity == local.rootIdentity, previous.presence == local.presence else { throw KernelError.conflict }
            guard RebuildSourceIdentity.permitsReviewedDocumentSource(action: entry.action, hasContents: contents != nil,
                presence: local.presence, allowMissingRemoval: allowMissingPlaceholderRemoval,
                requiresCorrelation: sourceProof.documentIDRequiresCorrelation) else { throw KernelError.conflict }
            guard !sourceProof.documentIDRequiresCorrelation || isDocumentCorrelationValid() else { throw KernelError.notReady }
            let metadata = try LocalUploadSnapshotter.metadata(root: root, relativePath: localPath)
            guard metadata.kind == .file, metadata.isDataless == (local.presence == .placeholder), metadata.identity == local.identity,
                  metadata.generation == local.generation,
                  try LocalUploadSnapshotter.documentIdentifier(root: root, relativePath: localPath, expected: metadata) == documentID else { throw KernelError.conflict }
        }
        if let fileID = sourceProof.verifiedDirectoryFileID {
            guard allowMissingPlaceholderRemoval, isFolder, contents == nil, isDirectoryCorrelationValid(),
                  let entry = planned, entry.action == "preserveBoth", let previous = entry.local,
                  previous.kind == .directory, previous.presence == .materialized,
                  previous.rootIdentity == local.rootIdentity, previous.identity == local.identity,
                  local.presence == .materialized,
                  LocalInventory.directoryURL(root: root, expectedRootIdentity: rootIdentity, inode: fileID) == sourceURL.standardizedFileURL else { throw KernelError.conflict }
        }
        if local.status == "absent", local.rootIdentity == rootIdentity {
            var identities = try await namespace.identifiers(paths: [path]).map(\.id)
            identities.append(try await NASKernelNativeAdapter.creationObjectID(scope: ledger.scopeID, domain: ledger.domainID, requestID: requestID))
            for identity in Set(identities) {
                if try await finishDeletedReimport(contents: contents, requestID: requestID, nativeID: identity, path: path, isFolder: isFolder, root: root) {
                    return .init(item: nil, hasLocalBody: false, existing: nil, creation: nil)
                }
            }
        }
        guard local.status == "present", local.rootIdentity == rootIdentity,
              local.kind == (isFolder ? .directory : .file) else { throw KernelError.conflict }
        if planned == nil {
            // A file can be created after the final directory observation and
            // before Apple's import traversal reaches it. Admit that new local
            // body only after current, complete remote absence; unreviewed
            // dataless items never enter the nil-disposition branch.
            guard isFolder || (contents != nil && local.presence == .materialized) else { throw KernelError.notReady }
            let replay = try await NASKernelNativeAdapter.hasCreationIntent(requestID: requestID, parentID: parentID,
                name: name, isFolder: isFolder, ledger: ledger, catalog: catalog)
            if !replay { _ = try await verifyReimportAbsence(parent: parent, name: name) }
            let after = LocalInventory.inspect(root: root, relativePath: localPath)
            guard after.status == "present", after.rootIdentity == rootIdentity, after.identity == local.identity,
                  after.presence == local.presence, isFolder || after.generation == local.generation else { throw KernelError.conflict }
            if isFolder {
                guard contents == nil else { throw KernelError.invalidInput }
                let row = try await createCallbackDirectory(requestID: requestID, parentID: parentID, name: name, root: root)
                return .init(item: row, hasLocalBody: false, existing: nil, creation: nil)
            }
            guard let contents else { throw KernelError.notReady }
            let ready = try await createReimportCallbackFile(contents: contents, requestID: requestID, parentID: parentID, name: name,
                root: root, relativePath: path, local: after)
            return .init(item: ready.item, hasLocalBody: true, existing: nil, creation: ready)
        }
        guard let entry = planned else { throw KernelError.notReady }
        if let priorLocal = entry.local {
            let unchangedIdentity = local.identity == priorLocal.identity && local.kind == priorLocal.kind
            let freshCreation = entry.permitsMaterializedFileCreation(local, hasContents: contents != nil)
            if !unchangedIdentity && !freshCreation {
                guard entry.mayMatchExisting, !isFolder, contents != nil,
                      let candidate = try await catalog.item(parentID: parentID, name: name),
                      candidate.relativePath == path, !candidate.isFolder,
                      let existingCandidateURL,
                      RebuildSourceIdentity.matchesCallbackPath(root: root, source: existingCandidateURL, relativePath: path),
                      entry.permitsOwnedMaterializedReconciliation(local, hasContents: true, systemURLsMatch: true) else { throw KernelError.conflict }
            }
        }
        if entry.action == "uploadLocalOnlyCandidate", sourceProof.documentIDRequiresCorrelation, let contents {
            return try await admitCorroboratedRebuildFile(entry: entry, local: local, proof: sourceProof, contents: contents,
                requestID: requestID, parentID: parentID, name: name, root: root, correlationValid: isDocumentCorrelationValid)
        }
        if let ready = try await resumeObservedRebuildCreate(entry: entry, local: local, proof: sourceProof, contents: contents,
            requestID: requestID, parentID: parentID, name: name, root: root, correlationValid: correlationValid) { return ready }
        let missingPlaceholder = entry.action == "recoverLocalPlaceholderWithoutNAS"
        if missingPlaceholder, !isFolder, contents == nil {
            guard allowMissingPlaceholderRemoval, local.presence == .placeholder, let listSHA = marker.recoveryListSHA256,
                  let archiveSHA = marker.recoveryArchiveSHA256 else { throw KernelError.notReady }
            let manifest = try await verifyReimportAbsence(parent: parent, name: name)
            let after = LocalInventory.inspect(root: root, relativePath: path)
            guard after.status == "present", after.presence == .placeholder,
                  after.rootIdentity == rootIdentity, after.identity == local.identity,
                  after.generation == local.generation else { throw KernelError.conflict }
            let recovery = try RebuildRecoveryStore(url: namespace.reimportMarker.deletingLastPathComponent().appendingPathComponent("rebuild-recovery.sqlite"),
                scope: profile.scope, domain: await ledger.domainID, epoch: namespace.epoch, rootIdentity: rootIdentity,
                sourceSHA256: plan.sourceSHA256, reviewSHA256: listSHA, archiveSHA256: archiveSHA)
            try await recovery.record(.init(requestID: requestID, local: after, nasDirectorySnapshot: manifest.snapshot, tagData: tagData))
            // Apple's nil-content/mayAlreadyExist contract permits nil when
            // no remote item matches. Only this approved metadata-only batch
            // can take that path, after the independent archive transaction.
            return .init(item: nil, hasLocalBody: false, existing: nil, creation: nil)
        }
        if entry.mayCreateLocalOnly || (missingPlaceholder && (isFolder || contents != nil)) {
            guard isFolder || local.presence == .materialized, let rootID = try await catalog.rootID() else { throw KernelError.notReady }
            let replay = try await NASKernelNativeAdapter.hasCreationIntent(requestID: requestID, parentID: parentID,
                name: name, isFolder: isFolder, ledger: ledger, catalog: catalog)
            if !replay { _ = try await verifyReimportAbsence(parent: parent, name: name) }
            _ = try await prepareNamespaceObject(nativeID: rootID, root: root)
            if isFolder {
                guard contents == nil else { throw KernelError.invalidInput }
                let row = try await createCallbackDirectory(requestID: requestID, parentID: parentID, name: name, root: root)
                let restored = try await restoreReimportPolicy(row, entry: entry, namespace: namespace, plan: plan)
                return .init(item: restored, hasLocalBody: false, existing: nil, creation: nil)
            }
            guard let contents else { throw KernelError.notReady }
            let ready = try await createReimportCallbackFile(contents: contents, requestID: requestID, parentID: parentID, name: name,
                root: root, relativePath: path, local: local)
            let restored = try await restoreReimportPolicy(ready.item, entry: entry, namespace: namespace, plan: plan)
            return .init(item: restored, hasLocalBody: true, existing: nil, creation: ready)
        }
        let matchingCandidate: RemoteDriveItem?
        if let presentationCandidate { matchingCandidate = presentationCandidate }
        else { matchingCandidate = try await catalog.item(parentID: parentID, name: name) }
        guard entry.mayMatchExisting, let candidate = matchingCandidate,
              candidate.relativePath == path, candidate.isFolder == isFolder,
              candidate.availabilityPolicy.rawValue == entry.policy else { throw KernelError.conflict }
        guard let localIdentity = local.identity else { throw KernelError.conflict }
        var verifiedLegacyAdoption = false
        if try await catalog.unclaimedRebuildItemIDs([candidate.id]).isEmpty {
            // A pre-upgrade claim has no request binding. It may only be
            // adopted if both native request and existing candidate resolve
            // to this exact local path. Inode/generation are checked again
            // immediately before claim, never inferred from a content hash.
            verifiedLegacyAdoption = existingCandidateURL.map {
                RebuildSourceIdentity.matchesCallbackPath(root: root, source: $0, relativePath: path)
            } ?? false
        }
        let catalogOwner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        guard correlationValid() else { throw KernelError.notReady }
        try await catalog.reserveRebuildNativeClaim(candidate,
            context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256), owner: catalogOwner, permit: permit,
            requestID: requestID, rootIdentity: rootIdentity, localIdentity: localIdentity, verifiedLegacyAdoption: verifiedLegacyAdoption)
        if contents == nil {
            guard isFolder || local.presence == .placeholder else { throw KernelError.conflict }
            if presentationAlias != nil { try await verifyReimportMetadata(candidate, parent: parent, requireUniquePresentation: true) }
            try await recognizePreparedReimportMetadata(candidate, parent: parent)
            let after = LocalInventory.inspect(root: root, relativePath: localPath)
            guard after.status == "present", after.rootIdentity == rootIdentity, after.identity == local.identity,
                  after.presence == local.presence, isFolder || after.generation == local.generation else { throw KernelError.conflict }
            guard correlationValid() else { throw KernelError.notReady }
            let prepared = try await prepareExistingReimport(candidate, namespace: namespace, plan: plan,
                requestID: requestID, root: root, localPath: localPath, local: after, resident: false, remoteRevision: nil, contentSHA256: nil)
            return .init(item: candidate, hasLocalBody: false, existing: nil, creation: nil,
                preparedExistingRoot: prepared ? root : nil, preparedExistingRequestID: prepared ? requestID : nil)
        }
        var payload: KernelNativePayload?
        if !isFolder, let contents {
            payload = try await NASKernelNativeAdapter.protectCallback(contents: contents, requestID: requestID,
                root: root, storage: captures, ledger: ledger, permit: permit)
            let scope = profile.scope, storage = captures
            let snapshot = try await LocalFileWork.run {
                try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: path, storage: storage, expectedRootIdentity: rootIdentity)
            }
            let observed = try await NASKernelNativeAdapter.retain(snapshot, requestID: "reimport-observation:" + requestID,
                origin: .localObservation, storage: captures, ledger: ledger)
            guard local.presence == .materialized, observed.sha256 == payload?.sha256,
                  observed.md5 == payload?.md5, observed.byteCount == payload?.byteCount,
                  snapshot.sourceGeneration == local.generation else { throw KernelError.conflict }
        } else {
            guard contents == nil, isFolder || local.presence == .placeholder else { throw KernelError.conflict }
        }
        let verified = try await prepareNamespaceObject(nativeID: candidate.id, root: root)
        guard let version = try await ledger.objectVersion(candidate.id), let state = try await catalog.kernelObject(itemID: candidate.id),
              state.item == verified, state.remoteID == version.record.id else { throw KernelError.notReady }
        if let payload {
            if payload.sha256 != version.record.observation.sha256 {
                return try await admitRebuildConflict(entry: entry, local: local, proof: sourceProof, payload: payload,
                    candidate: verified, original: version, parent: parent, requestID: requestID, root: root, correlationValid: correlationValid)
            }
            guard version.record.observation.matchesBody(sha256: payload.sha256, size: payload.byteCount, md5: payload.md5) else { throw KernelError.conflict }
        }
        let after = LocalInventory.inspect(root: root, relativePath: path)
        guard after.status == "present", after.rootIdentity == rootIdentity, after.identity == local.identity,
              after.presence == local.presence, isFolder || after.generation == local.generation else { throw KernelError.conflict }
        guard correlationValid() else { throw KernelError.notReady }
        let prepared = try await prepareExistingReimport(verified, namespace: namespace, plan: plan,
            requestID: requestID, root: root, localPath: localPath, local: after, resident: true,
            remoteRevision: version.record.revision, contentSHA256: payload?.sha256)
        return .init(item: verified, hasLocalBody: true, existing: state, creation: nil,
            preparedExistingRoot: prepared ? root : nil, preparedExistingRequestID: prepared ? requestID : nil)
    }

    public func deliveredReimport(_ ready: NASKernelReimportReady) async throws {
        if let creation = ready.creation, ready.observedClaim == nil { try await delivered(creation) }
        if let root = ready.preparedExistingRoot, let requestID = ready.preparedExistingRequestID,
           let item = ready.item, let namespace, let plan = namespace.importPlan {
            let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
            try await catalog.markRebuildNativeResponseDelivered(itemID: item.id, requestID: requestID,
                context: .init(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256), owner: owner, permit: permit)
            _ = try await confirmExistingReimport(itemID: item.id, root: root)
            return
        }
        if let existing = ready.existing, !existing.item.isFolder { try await catalog.recordKernelObjectResponse(existing, permit: permit) }
        if let claim = ready.observedClaim {
            guard let namespace, let plan = namespace.importPlan,
                  claim.context == RebuildCatalogContext(epoch: namespace.epoch, sourceSHA256: plan.sourceSHA256),
                  let entry = try await plan.entry(path: claim.item.relativePath),
                  let state = try await ledger.objectState(claim.item.id),
                  let operation = try await ledger.operation(state.currentOperation), operation.generation == claim.generation,
                  (operation.action == .createDirectory) == claim.isFolder else { throw KernelError.conflict }
            try await recoverObservedRebuildClaim(operation, entry: entry, root: claim.root,
                rootIdentity: claim.rootIdentity, identity: claim.identity, namespace: namespace)
        }
    }
}
