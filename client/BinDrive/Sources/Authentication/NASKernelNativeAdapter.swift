import Foundation
import CryptoKit
import Darwin
import BinDriveCore
import BinDriveSyncKernel

public struct RebuildRetirementObservation: Sendable {
    public let contentVersion, metadataVersion: Data
    public let domainID: String
    public let system: RebuildProvisionalObservation
    public let local: LocalInventoryResult
    public let remote: NASObjectRecord
    public let physical: NASObjectObservation
    public init(contentVersion: Data, metadataVersion: Data, domainID: String, system: RebuildProvisionalObservation,
                local: LocalInventoryResult, remote: NASObjectRecord, physical: NASObjectObservation) {
        self.contentVersion = contentVersion; self.metadataVersion = metadataVersion; self.domainID = domainID
        self.system = system; self.local = local; self.remote = remote; self.physical = physical
    }
}

/// Adapter for native capture/admission and catalog projection. Writer ownership
/// is activated separately; this never infers an imported baseline from paths.
public enum NASKernelNativeAdapter {
    private struct CaptureSidecar: Codable {
        let body: LocalUploadIntent
        let requestID: String
        let origin: KernelPayloadOrigin
    }

    private struct CaptureFiles: Sendable {
        let directory: RebuildCaptureFileIdentity
        let body, sidecar: RebuildCaptureFileIdentity?
    }

    private static func fileIdentity(_ value: stat) -> RebuildCaptureFileIdentity {
        .init(device: UInt64(bitPattern: Int64(value.st_dev)), inode: value.st_ino, links: UInt64(value.st_nlink),
              uid: value.st_uid, mode: UInt32(value.st_mode), size: Int64(value.st_size),
              mtimeSeconds: Int64(value.st_mtimespec.tv_sec), mtimeNanoseconds: Int64(value.st_mtimespec.tv_nsec),
              ctimeSeconds: Int64(value.st_ctimespec.tv_sec), ctimeNanoseconds: Int64(value.st_ctimespec.tv_nsec),
              birthSeconds: Int64(value.st_birthtimespec.tv_sec), birthNanoseconds: Int64(value.st_birthtimespec.tv_nsec))
    }

    private static func sameDirectory(_ lhs: RebuildCaptureFileIdentity, _ rhs: RebuildCaptureFileIdentity) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.uid == rhs.uid && lhs.mode == rhs.mode
    }

    private static func directoryIdentity(_ value: stat) -> RebuildCaptureFileIdentity {
        // Other captures legitimately change the directory's size and times.
        // Its ownership and inode must stay stable, not its child activity.
        .init(device: UInt64(bitPattern: Int64(value.st_dev)), inode: value.st_ino, links: 0,
              uid: value.st_uid, mode: UInt32(value.st_mode), size: 0,
              mtimeSeconds: 0, mtimeNanoseconds: 0, ctimeSeconds: 0, ctimeNanoseconds: 0)
    }

    private static func captureFiles(storage: URL, name: String) throws -> CaptureFiles {
        let directory = Darwin.open(storage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { Darwin.close(directory) }
        var directoryStat = stat(), pathStat = stat()
        guard fstat(directory, &directoryStat) == 0, lstat(storage.path, &pathStat) == 0,
              directoryStat.st_mode & S_IFMT == S_IFDIR, directoryStat.st_uid == geteuid(), directoryStat.st_mode & 0o077 == 0,
              directoryStat.st_dev == pathStat.st_dev, directoryStat.st_ino == pathStat.st_ino else { throw LocalUploadCaptureError.unsafePath }
        func entry(_ name: String) throws -> RebuildCaptureFileIdentity? {
            var value = stat()
            if fstatat(directory, name, &value, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw LocalUploadCaptureError.system(errno) }
                return nil
            }
            guard value.st_mode & S_IFMT == S_IFREG, value.st_uid == geteuid(), value.st_nlink == 1,
                  value.st_mode & 0o077 == 0 else { throw LocalUploadCaptureError.unsafePath }
            return fileIdentity(value)
        }
        return try CaptureFiles(directory: directoryIdentity(directoryStat), body: entry(name), sidecar: entry(name + ".json"))
    }

    private static func unlinkCaptureEntry(storage: URL, name: String, expected: RebuildCaptureFileIdentity,
                                           expectedDirectory: RebuildCaptureFileIdentity) throws {
        let directory = Darwin.open(storage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw LocalUploadCaptureError.system(errno) }
        defer { Darwin.close(directory) }
        var parent = stat(), parentPath = stat(), entry = stat()
        guard fstat(directory, &parent) == 0, lstat(storage.path, &parentPath) == 0,
              parent.st_dev == parentPath.st_dev, parent.st_ino == parentPath.st_ino,
              sameDirectory(directoryIdentity(parent), expectedDirectory) else { throw LocalUploadCaptureError.unsafePath }
        if fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw LocalUploadCaptureError.system(errno) }
            return
        }
        guard fileIdentity(entry) == expected, entry.st_mode & S_IFMT == S_IFREG,
              entry.st_uid == geteuid(), entry.st_nlink == 1 else { throw LocalUploadCaptureError.sourceChanged }
        guard unlinkat(directory, name, 0) == 0, fsync(directory) == 0 else { throw LocalUploadCaptureError.system(errno) }
        var after = stat()
        guard fstatat(directory, name, &after, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw LocalUploadCaptureError.sourceChanged }
    }
    static func verifyCreationNamespace(nativeID: String, parentID: String, name: String,
                                        ledger: SyncKernelStore, catalog: MetadataStore) async throws {
        if let occupied = try await catalog.item(parentID: parentID, name: name), occupied.id != nativeID {
            throw KernelCatalogError.conflictingProjection
        }
        if try await catalog.item(id: nativeID) != nil {
            let projection = try await catalog.kernelCatalogProjection(itemID: nativeID)
            let object = try await catalog.kernelObject(itemID: nativeID)
            let ledgerID = await ledger.ledgerID
            let head = try await ledger.objectState(nativeID)?.currentOperation
            guard (projection?.owner.ledgerID == ledgerID && head != nil && head == projection?.operationID) ||
                    (object?.owner.ledgerID == ledgerID && head != nil && head == object?.operationID) else {
                // A legacy catalog item requires a verified import, even if
                // its published ID or pathname happens to match this callback.
                throw KernelCatalogError.conflictingProjection
            }
        }
    }

    public static func protectCallback(contents: URL, requestID: String, root: URL, storage: URL,
                                       ledger: SyncKernelStore, permit: SyncWriterPermit,
                                       reuseUnbound: Bool = false) async throws -> KernelNativePayload {
        guard permit.state.mode == .kernel else { throw KernelCatalogError.wrongOwner }
        let scope = await ledger.scopeID
        if reuseUnbound {
            let candidates = try await ledger.unboundNativeCallbackPayloads(requestID: requestID)
            if !candidates.isEmpty,
               let staged = try? await LocalFileWork.run({ try LocalUploadSnapshotter.systemStagingDigests(contents: contents) }) {
                for candidate in candidates where candidate.byteCount == staged.byteCount
                    && candidate.sha256 == staged.sha256 && candidate.md5 == staged.md5 {
                    let verified = (try? await LocalFileWork.run { () -> Bool in
                        let files = try captureFiles(storage: storage, name: candidate.captureID)
                        guard files.body != nil, files.sidecar != nil else { return false }
                        let intent = LocalUploadIntent(scopeID: scope, relativePath: "", sourceGeneration: "",
                            byteCount: candidate.byteCount, snapshotName: candidate.captureID, expectedMD5: candidate.md5)
                        let sha = try LocalUploadSnapshotter.serviceSHA256(captures: storage, intent: intent)
                        return sha == candidate.sha256
                    }) ?? false
                    if verified { return candidate }
                }
            }
        }
        let body = try await LocalFileWork.run {
            try LocalUploadSnapshotter.captureSystemStaging(scopeID: scope, contents: contents, userRoot: root, storage: storage)
        }
        return try await retain(body, requestID: requestID, origin: .nativeCallback, storage: storage, ledger: ledger)
    }

    /// Reserve space before capturing and recover the same capture after a
    /// crash. This path does not release slots or acknowledge Finder; callers
    /// must keep it disabled until verified retirement and projection exist.
    public static func protectBudgetedProvisional(contents: URL, requestID: String, root: URL, storage: URL,
                                                   ledger: SyncKernelStore, journal: RebuildProvisionalStore,
                                                   permit: SyncWriterPermit, lock: RebuildProvisionalRequestLock,
                                                   windowBytes: Int64, freeSpaceFloor: Int64) async throws -> KernelNativePayload {
        try lock.verify(requestID: requestID)
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        guard permit.state.mode == .kernel,
              storage.standardizedFileURL.path == ledger.databaseURL.deletingLastPathComponent().appendingPathComponent("Captures", isDirectory: true).standardizedFileURL.path,
              await journal.belongsToLedger(scope: scope, domain: domain, ledgerID: ledgerID) else { throw KernelError.wrongScope }
        let budget = try await LocalFileWork.run { try LocalUploadSnapshotter.systemStagingBudget(contents: contents, userRoot: root, storage: storage) }
        let slot = try await journal.reserveCapture(requestID: requestID, byteCount: budget.byteCount,
            availableBytes: budget.availableBytes, freeSpaceFloor: freeSpaceFloor, windowBytes: windowBytes, lock: lock)
        do {
            let latest = try await LocalFileWork.run { try LocalUploadSnapshotter.systemStagingBudget(contents: contents, userRoot: root, storage: storage) }
            let (required, overflow) = latest.byteCount.addingReportingOverflow(freeSpaceFloor)
            guard !overflow, latest.byteCount == slot.byteCount,
                  slot.protectedPayloadID != nil || latest.availableBytes >= required else { throw KernelError.notReady }
            let body = try await LocalFileWork.run {
                try LocalUploadSnapshotter.captureSystemStaging(scopeID: scope, contents: contents, userRoot: root, storage: storage,
                                                                reservedName: slot.captureName, expectedByteCount: slot.byteCount,
                                                                requireExisting: slot.protectedPayloadID != nil)
            }
            let payload = try await retainBudgeted(body, requestID: requestID, storage: storage, ledger: ledger)
            _ = try await journal.attachCapture(requestID: requestID, payload: payload, lock: lock)
            try lock.verify(requestID: requestID)
            return payload
        } catch {
            // Only a slot with neither bytes, sidecar, native payload nor a
            // prepared response can be abandoned; uncertainty stays retained.
            _ = try? await journal.abandonEmptyCapture(requestID: requestID, lock: lock)
            throw error
        }
    }

    /// Require an attached budget slot before making a protected-file
    /// provisional response. Directory and dataless requests need no body.
    public static func reserveBudgetedProvisional(requestID: String, parentID: String, name: String,
                                                   body: RebuildProvisionalReservation.Body, payload: KernelNativePayload?,
                                                   template: Data, storage: URL, ledger: SyncKernelStore,
                                                   journal: RebuildProvisionalStore, permit: SyncWriterPermit,
                                                   lock: RebuildProvisionalRequestLock) async throws -> RebuildProvisionalReservation {
        try lock.verify(requestID: requestID)
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        guard permit.state.mode == .kernel,
              storage.standardizedFileURL.path == ledger.databaseURL.deletingLastPathComponent().appendingPathComponent("Captures", isDirectory: true).standardizedFileURL.path,
              await journal.belongsToLedger(scope: scope, domain: domain, ledgerID: ledgerID) else { throw KernelError.wrongScope }
        if body == .protectedFile {
            guard let payload else { throw KernelError.invalidInput }
            _ = try await journal.attachCapture(requestID: requestID, payload: payload, lock: lock)
        } else if payload != nil { throw KernelError.invalidInput }
        return try await reserveProvisional(requestID: requestID, parentID: parentID, name: name, body: body, payload: payload,
                                            template: template, storage: storage, ledger: ledger, journal: journal, permit: permit, lock: lock)
    }

    /// Compare the resident source with the already budgeted Finder staging
    /// body without retaining a second snapshot. The caller must also freshly
    /// reobserve the system ID/parent and NAS before admitting work.
    public static func verifyProvisionalResidentBody(requestID: String, root: URL, local: LocalInventoryResult,
                                                      storage: URL, ledger: SyncKernelStore, journal: RebuildProvisionalStore,
                                                      permit: SyncWriterPermit, lock: RebuildProvisionalRequestLock,
                                                      freeSpaceFloor: Int64, mayCompare: @escaping @Sendable () -> Bool = { true }) async throws -> LocalInventoryResult {
        try lock.verify(requestID: requestID)
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        guard mayCompare() else { throw KernelError.notReady }
        guard permit.state.mode == .kernel,
              storage.standardizedFileURL.path == ledger.databaseURL.deletingLastPathComponent().appendingPathComponent("Captures", isDirectory: true).standardizedFileURL.path,
              await journal.belongsToLedger(scope: scope, domain: domain, ledgerID: ledgerID),
              let reservation = try await journal.reservation(requestID: requestID), reservation.body == .protectedFile,
              let payload = reservation.protectedPayload, payload.origin == .nativeCallback, payload.requestID == requestID,
              let observation = try await journal.observation(requestID: requestID), observation.nativeID == reservation.provisionalID,
              local.status == "present", local.kind == .file, local.presence == .materialized,
              local.path == observation.path, local.rootIdentity == observation.rootIdentity,
              local.identity == observation.localIdentity, local.generation == observation.generation,
              local.size == payload.byteCount,
              let slot = try await journal.captureSlot(requestID: requestID), slot.captureName == payload.captureID,
              slot.protectedPayloadID == payload.id, slot.byteCount == payload.byteCount,
              try await ledger.nativePayload(payload.id) == payload else { throw KernelError.conflict }
        let before = try await LocalFileWork.run { try captureFiles(storage: storage, name: payload.captureID) }
        guard before.body != nil, before.sidecar != nil else { throw KernelError.conflict }
        let verifyIntent = LocalUploadIntent(scopeID: scope, relativePath: local.path, sourceGeneration: observation.generation,
            byteCount: payload.byteCount, snapshotName: payload.captureID, expectedMD5: payload.md5)
        let retained = try await retainBudgeted(verifyIntent, requestID: requestID, storage: storage, ledger: ledger)
        guard retained == payload else { throw KernelError.conflict }
        try await LocalFileWork.run {
            guard mayCompare() else { throw KernelError.notReady }
            let expected = try LocalUploadSnapshotter.metadata(root: root, relativePath: local.path)
            guard expected.identity == observation.localIdentity, expected.generation == observation.generation,
                  expected.byteCount == payload.byteCount, expected.kind == .file, !expected.isDataless else { throw KernelError.conflict }
            try LocalUploadSnapshotter.compareResidentSource(root: root, relativePath: local.path, expectedRootIdentity: observation.rootIdentity,
                expected: expected, captures: storage, intent: verifyIntent, expectedSHA256: payload.sha256, freeSpaceFloor: freeSpaceFloor) {
                    guard mayCompare() else { throw KernelError.notReady }
                    try lock.verify(requestID: requestID)
                }
        }
        let afterCapture = try await LocalFileWork.run { try captureFiles(storage: storage, name: payload.captureID) }
        let after = LocalInventory.inspect(root: root, relativePath: local.path)
        guard mayCompare() else { throw KernelError.notReady }
        guard sameDirectory(before.directory, afterCapture.directory), before.body == afterCapture.body,
              before.sidecar == afterCapture.sidecar, after.status == "present", after.kind == .file,
              after.presence == .materialized, after.rootIdentity == observation.rootIdentity,
              after.identity == observation.localIdentity, after.generation == observation.generation,
              after.size == payload.byteCount else { throw KernelError.conflict }
        try lock.verify(requestID: requestID)
        return after
    }

    /// Retire a private staging capture only for an independently observed,
    /// unchanged local/NAS baseline. The durable fence precedes unlink; a
    /// restart can finish sidecar cleanup after the body has already gone.
    @discardableResult
    public static func retireBudgetedProvisional(payload: KernelNativePayload, storage: URL, ledger: SyncKernelStore,
                                                 journal: RebuildProvisionalStore, permit: SyncWriterPermit,
                                                 lock: RebuildProvisionalRequestLock,
                                                 mayRetire: @escaping @Sendable () -> Bool = { true },
                                                 observe: @escaping @Sendable () async throws -> RebuildRetirementObservation) async throws -> Bool {
        let requestID = payload.requestID
        try lock.verify(requestID: requestID)
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        guard permit.state.mode == .kernel, payload.origin == .nativeCallback,
              storage.standardizedFileURL.path == ledger.databaseURL.deletingLastPathComponent().appendingPathComponent("Captures", isDirectory: true).standardizedFileURL.path,
              await journal.belongsToLedger(scope: scope, domain: domain, ledgerID: ledgerID),
              try await ledger.nativePayload(payload.id) == payload else { throw KernelError.wrongScope }
        let existing = try await journal.captureRetirement(captureName: payload.captureID)
        if existing?.completed == true { return false }
        guard let slot = try await journal.captureSlot(requestID: requestID), slot.captureName == payload.captureID,
              slot.protectedPayloadID == payload.id, slot.byteCount == payload.byteCount else { throw KernelError.conflict }
        try await LocalFileWork.run {
            try LocalUploadSnapshotter.discardComparisonClone(captures: storage, snapshotName: payload.captureID) {
                guard mayRetire() else { throw KernelError.notReady }
                try lock.verify(requestID: requestID)
            }
        }
        let before = try await LocalFileWork.run { try captureFiles(storage: storage, name: payload.captureID) }
        let proof: RebuildCaptureRetirement
        if let body = before.body {
            guard mayRetire() else { throw KernelError.notReady }
            guard let sidecar = before.sidecar else { throw KernelError.conflict }
            let intent = LocalUploadIntent(scopeID: scope, relativePath: "provisional", sourceGeneration: "retirement",
                byteCount: payload.byteCount, snapshotName: payload.captureID, expectedMD5: payload.md5)
            let verified = try await retainBudgeted(intent, requestID: requestID, storage: storage, ledger: ledger)
            guard verified == payload else { throw KernelError.conflict }
            let after = try await LocalFileWork.run { try captureFiles(storage: storage, name: payload.captureID) }
            guard sameDirectory(before.directory, after.directory), after.body == body, after.sidecar == sidecar else { throw KernelError.conflict }
            let observed = try await observe()
            proof = try await journal.prepareCaptureRetirement(requestID: requestID, payload: payload,
                directory: after.directory, body: body, sidecar: sidecar,
                contentVersion: observed.contentVersion, metadataVersion: observed.metadataVersion, observedDomainID: observed.domainID,
                currentSystem: observed.system, currentLocal: observed.local, currentRemote: observed.remote,
                currentPhysical: observed.physical, lock: lock)
            if let existing { guard existing.proof == proof else { throw KernelError.conflict } }
            try lock.verify(requestID: requestID)
            try await journal.withCaptureRetirementFence(captureName: proof.captureName, lock: lock) { fenced in
                guard fenced == proof, mayRetire() else { throw KernelError.notReady }
                try unlinkCaptureEntry(storage: storage, name: fenced.captureName, expected: fenced.body, expectedDirectory: fenced.directory)
                try unlinkCaptureEntry(storage: storage, name: fenced.captureName + ".json", expected: fenced.sidecar, expectedDirectory: fenced.directory)
            }
        } else {
            guard let existing, !existing.completed, existing.proof.payloadID == payload.id,
                  existing.proof.requestID == requestID, sameDirectory(before.directory, existing.proof.directory) else { throw KernelError.conflict }
            proof = existing.proof
        }
        try lock.verify(requestID: requestID)
        try await LocalFileWork.run {
            try unlinkCaptureEntry(storage: storage, name: proof.captureName + ".json", expected: proof.sidecar, expectedDirectory: proof.directory)
        }
        return try await journal.completeCaptureRetirement(captureName: proof.captureName, lock: lock)
    }

    /// Prepare a provisional native response only after both the native
    /// payload ledger and the protected on-disk bytes have been verified. The
    /// journal cannot publish to Finder or commit to NAS by itself.
    public static func reserveProvisional(requestID: String, parentID: String, name: String,
                                          body: RebuildProvisionalReservation.Body, payload: KernelNativePayload?,
                                          template: Data, storage: URL, ledger: SyncKernelStore,
                                          journal: RebuildProvisionalStore, permit: SyncWriterPermit,
                                          lock: RebuildProvisionalRequestLock) async throws -> RebuildProvisionalReservation {
        try lock.verify(requestID: requestID)
        let scope = await ledger.scopeID, domain = await ledger.domainID, ledgerID = await ledger.ledgerID
        guard permit.state.mode == .kernel,
              await journal.belongsToLedger(scope: scope, domain: domain, ledgerID: ledgerID) else { throw KernelError.wrongScope }
        @Sendable func verify(_ payload: KernelNativePayload) async throws {
            guard payload.origin == .nativeCallback, payload.requestID == requestID,
                  try await ledger.nativePayload(payload.id) == payload else { throw KernelError.conflict }
            let intent = LocalUploadIntent(scopeID: scope, relativePath: "provisional", sourceGeneration: payload.sha256,
                byteCount: payload.byteCount, snapshotName: payload.captureID, expectedMD5: payload.md5)
            let hash = try await LocalFileWork.run { try LocalUploadSnapshotter.serviceSHA256(captures: storage, intent: intent) }
            guard hash == payload.sha256 else { throw KernelError.conflict }
        }
        if let payload { try await verify(payload) }
        let reservation = try await journal.reserve(requestID: requestID, parentID: parentID, name: name,
            body: body, protectedPayload: payload, template: template, lock: lock)
        if let retained = reservation.protectedPayload, retained.id != payload?.id {
            if try await journal.hasCompletedRetirement(payloadID: retained.id, requestID: requestID) {
                // The original body was retired only after a confirmed
                // baseline; this genuine replay must still supply and verify
                // identical newly protected bytes before the old ID is reused.
                guard let payload, payload.sha256 == retained.sha256, payload.md5 == retained.md5,
                      payload.byteCount == retained.byteCount else { throw KernelError.conflict }
            } else { try await verify(retained) }
        }
        try lock.verify(requestID: requestID)
        return reservation
    }

    /// Capture both the system-provided body and the resolved local source.
    /// Equality of their protected bytes and an unchanged local generation
    /// are required before a reimport can create a remote object.
    static func protectMatchingReimportCreation(contents: URL, requestID: String, root: URL, relativePath: String,
                                                local: LocalInventoryResult, storage: URL, ledger: SyncKernelStore,
                                                permit: SyncWriterPermit) async throws -> (KernelNativePayload, LocalInventoryResult) {
        let (staged, _, after) = try await protectMatchingReimportEvidence(contents: contents, requestID: requestID,
            root: root, relativePath: relativePath, local: local, storage: storage, ledger: ledger, permit: permit)
        return (staged, after)
    }

    static func protectMatchingReimportEvidence(contents: URL, requestID: String, root: URL, relativePath: String,
                                                 local: LocalInventoryResult, storage: URL, ledger: SyncKernelStore,
                                                 permit: SyncWriterPermit) async throws -> (KernelNativePayload, KernelNativePayload, LocalInventoryResult) {
        guard local.status == "present", local.kind == .file, local.presence == .materialized,
              let rootIdentity = local.rootIdentity, local.identity != nil, let generation = local.generation else { throw KernelError.conflict }
        let staged = try await protectCallback(contents: contents, requestID: requestID,
            root: root, storage: storage, ledger: ledger, permit: permit)
        let scope = await ledger.scopeID
        let snapshot = try await LocalFileWork.run {
            try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: relativePath, storage: storage, expectedRootIdentity: rootIdentity)
        }
        let observed = try await retain(snapshot, requestID: "reimport-create-observation:" + requestID,
            origin: .localObservation, storage: storage, ledger: ledger)
        guard snapshot.sourceGeneration == generation, staged.sha256 == observed.sha256,
              staged.md5 == observed.md5, staged.byteCount == observed.byteCount else { throw KernelError.conflict }
        let after = LocalInventory.inspect(root: root, relativePath: relativePath)
        guard after.status == "present", after.rootIdentity == local.rootIdentity, after.identity == local.identity,
              after.generation == local.generation, after.presence == .materialized else { throw KernelError.conflict }
        return (staged, observed, after)
    }

    /// Protect the callback before calling this. A current observation must
    /// prove the same domain/ID, parent path, generation and complete bytes.
    public static func admitCreate(payload: KernelNativePayload, nativeID: String, parentID: String,
                                   root: URL, relativePath: String, storage: URL,
                                   ledger: SyncKernelStore, catalog: MetadataStore, permit: SyncWriterPermit,
                                   clientID: String? = nil) async throws -> String {
        guard permit.state.mode == .kernel, payload.origin == .nativeCallback,
              try await ledger.nativePayload(payload.id) == payload else { throw KernelError.invalidInput }
        let scope = await ledger.scopeID, domain = await ledger.domainID
        let owner = await KernelCatalogOwner(scopeID: scope, domainID: domain, ledgerID: ledger.ledgerID)
        guard try await catalog.kernelCatalogOwner() == owner,
              let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted,
              [parent.isRoot ? "" : parent.relativePath, (relativePath as NSString).lastPathComponent].filter({ !$0.isEmpty }).joined(separator: "/") == relativePath else {
            throw KernelCatalogError.parentChanged
        }
        try await verifyCreationNamespace(nativeID: nativeID, parentID: parentID, name: (relativePath as NSString).lastPathComponent,
            ledger: ledger, catalog: catalog)
        if !parent.isRoot {
            let nativeParent = try await NASNativeIdentityInventory.inspect(root: root, paths: [parent.relativePath], domainID: domain)[0]
            guard nativeParent.status == "nativeIdentityObserved", nativeParent.nativeID == parentID,
                  nativeParent.local.kind == .directory else { throw KernelCatalogError.parentChanged }
        }
        let before = try await NASNativeIdentityInventory.inspect(root: root, paths: [relativePath], domainID: domain)[0]
        guard before.status == "nativeIdentityObserved", before.nativeID == nativeID, before.local.kind == .file,
              let rootIdentity = before.local.rootIdentity, let generation = before.local.generation else { throw KernelError.notReady }
        // Read the current head BEFORE capturing. A concurrent newer admission
        // cannot be overwritten using a newly read head and an old observation.
        let expectedHead = try await ledger.objectState(nativeID)?.currentOperation
        if let expectedHead {
            guard let previous = try await ledger.operation(expectedHead), previous.action == .uploadNew,
                  previous.generation == generation, previous.contentSHA256 == payload.sha256,
                  previous.parentID == parentID, previous.name == (relativePath as NSString).lastPathComponent else {
                // A later edit must use a conditional-update operation; never
                // disguise it as another create just because its path is equal.
                throw KernelError.conflict
            }
        }
        let current = try await LocalFileWork.run {
            try LocalUploadSnapshotter.capture(scopeID: scope, root: root, relativePath: relativePath,
                storage: storage, expectedRootIdentity: rootIdentity)
        }
        let observed = try await retain(current, requestID: "observation:" + payload.id, origin: .localObservation,
                                         storage: storage, ledger: ledger)
        let after = try await NASNativeIdentityInventory.inspect(root: root, paths: [relativePath], domainID: domain)[0]
        guard after.status == "nativeIdentityObserved", after.nativeID == nativeID,
              after.local.rootIdentity == rootIdentity, after.local.generation == generation,
              current.sourceGeneration == generation, observed.sha256 == payload.sha256,
              observed.byteCount == payload.byteCount, observed.md5 == payload.md5 else { throw KernelError.conflict }
        guard let currentParent = try await catalog.item(id: parentID), currentParent.isFolder, !currentParent.isDeleted,
              currentParent.relativePath == parent.relativePath, currentParent.parentID == parent.parentID,
              currentParent.name == parent.name, currentParent.isRoot == parent.isRoot else { throw KernelCatalogError.parentChanged }
        if !parent.isRoot {
            let nativeParent = try await NASNativeIdentityInventory.inspect(root: root, paths: [parent.relativePath], domainID: domain)[0]
            guard nativeParent.status == "nativeIdentityObserved", nativeParent.nativeID == parentID,
                  nativeParent.local.kind == .directory, nativeParent.local.rootIdentity == rootIdentity else {
                throw KernelCatalogError.parentChanged
            }
        }
        let name = (relativePath as NSString).lastPathComponent
        let op = KernelOperation(id: UUID().uuidString, objectID: nativeID, generation: generation, action: .uploadNew,
            parentID: parentID, name: name, contentSHA256: payload.sha256, captureID: payload.captureID)
        let context = KernelPublicationContext(relativePath: relativePath, byteCount: payload.byteCount, md5: payload.md5)
        guard let physicalIdentity = after.local.identity else { throw KernelError.notReady }
        let binding = KernelNativeIdentityBinding(rootIdentity: rootIdentity, localIdentity: physicalIdentity, nativeID: nativeID)
        let id: String
        if let clientID {
            id = try await ledger.admitObjectMutation(op, clientID: clientID, requestAlias: "native:" + payload.id,
                payloadID: payload.id, context: context, expectedCurrentOperationID: expectedHead, nativeIdentity: binding)
        } else {
            try await ledger.bindNativeIdentity(binding)
            id = try await ledger.admitNativeFile(op, payloadID: payload.id, context: context, expectedCurrentOperationID: expectedHead)
        }
        let observationOp = KernelOperation(id: UUID().uuidString, objectID: nativeID, generation: generation, action: .uploadNew,
            parentID: parentID, name: name, contentSHA256: observed.sha256, captureID: observed.captureID)
        if let clientID {
            _ = try await ledger.admitObjectMutation(observationOp, clientID: clientID, requestAlias: "native:" + observed.id,
                payloadID: observed.id, context: context, expectedCurrentOperationID: expectedHead, nativeIdentity: binding)
        } else {
            _ = try await ledger.admitNativeFile(observationOp, payloadID: observed.id, context: context, expectedCurrentOperationID: expectedHead)
        }
        return id
    }

    /// Apple supplies a stable creation request ID, not an already published
    /// provider ID. Looking up the new item's provider ID here can wait for
    /// this very completion. Bind the request to our own scoped ID instead.
    static func creationObjectID(scope: String, domain: String, requestID: String) throws -> String {
        guard !requestID.isEmpty, !requestID.contains("\0") else { throw KernelError.invalidInput }
        let bytes = try JSONEncoder().encode([scope, domain, requestID])
        return "nas-kernel-" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    /// Absence is a first-admission condition, not a replay condition. The
    /// original admitted create may already have committed on the NAS while
    /// Finder is retrying its completion. Never adopt another request by path.
    static func hasCreationIntent(requestID: String, parentID: String, name: String, isFolder: Bool,
                                  ledger: SyncKernelStore, catalog: MetadataStore) async throws -> Bool {
        try await preflightCreationRequest(requestID: requestID, parentID: parentID, name: name, ledger: ledger, catalog: catalog)
        let objectID = try await creationObjectID(scope: ledger.scopeID, domain: ledger.domainID, requestID: requestID)
        guard let state = try await ledger.objectState(objectID) else { return false }
        guard let operation = try await ledger.operation(state.currentOperation), operation.objectID == objectID,
              operation.generation == "creation-request:" + objectID,
              operation.action == (isFolder ? .createDirectory : .uploadNew),
              operation.parentID == parentID, operation.name == name else { throw KernelError.conflict }
        return true
    }
    /// Reject known quarantined/reimported work before copying system staging
    /// bytes or walking the parent chain. Returning an error leaves the system
    /// copy pending; it is neither an acknowledgement nor an exclusion.
    static func preflightCreationRequest(requestID: String, parentID: String, name: String,
                                          ledger: SyncKernelStore, catalog: MetadataStore) async throws {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\0"), ![".", ".."].contains(name),
              try await catalog.item(id: requestID) == nil else { throw KernelError.conflict }
        guard let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted else { throw KernelCatalogError.parentChanged }
        let path = [parent.isRoot ? "" : parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        try await ledger.requireLegacyBaselineAccess(nativeID: requestID, path: path)
        let objectID = try await creationObjectID(scope: ledger.scopeID, domain: ledger.domainID, requestID: requestID)
        try await verifyCreationNamespace(nativeID: objectID, parentID: parentID, name: name, ledger: ledger, catalog: catalog)
    }
    static func admitCreationRequest(requestID: String, parentID: String, name: String, isFolder: Bool,
                                     payload: KernelNativePayload?, clientID: String,
                                     ledger: SyncKernelStore, catalog: MetadataStore,
                                     nativeIdentity: KernelNativeIdentityBinding? = nil, successorAlias: String? = nil, creationKey: String? = nil) async throws -> (id: String, objectID: String, generation: String) {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\0"), ![".", ".."].contains(name),
              isFolder == (payload == nil) else { throw KernelError.invalidInput }
        if let payload {
            guard payload.origin == .nativeCallback, payload.requestID == requestID,
                  try await ledger.nativePayload(payload.id) == payload else { throw KernelError.invalidInput }
        }
        // A reimport of a published old identity is a reconciliation, never a
        // fresh object merely because it arrived through createItem.
        guard try await catalog.item(id: requestID) == nil else { throw KernelError.conflict }
        let objectID = try await creationObjectID(scope: ledger.scopeID, domain: ledger.domainID, requestID: creationKey ?? requestID)
        let owner = await KernelCatalogOwner(scopeID: ledger.scopeID, domainID: ledger.domainID, ledgerID: ledger.ledgerID)
        guard try await catalog.kernelCatalogOwner() == owner,
              let parent = try await catalog.item(id: parentID), parent.isFolder, !parent.isDeleted,
              let version = try await ledger.objectVersion(parentID), !version.record.deleted,
              version.record.revision == parent.eTag else { throw KernelCatalogError.parentChanged }
        try await verifyCreationNamespace(nativeID: objectID, parentID: parentID, name: name, ledger: ledger, catalog: catalog)
        let path = [parent.isRoot ? "" : parent.relativePath, name].filter { !$0.isEmpty }.joined(separator: "/")
        // Namespace guards still block a reimport aimed at a held old path.
        try await ledger.requireLegacyBaselineAccess(nativeID: requestID, path: path)
        let generation = "creation-request:" + objectID
        let op = KernelOperation(id: UUID().uuidString, objectID: objectID, generation: generation,
            action: isFolder ? .createDirectory : .uploadNew, parentID: parentID, name: name,
            contentSHA256: payload?.sha256, captureID: payload?.captureID)
        let context = KernelPublicationContext(relativePath: path, byteCount: payload?.byteCount ?? 0, md5: payload?.md5,
            finderCreationRequestID: requestID)
        let head = try await ledger.objectState(objectID)?.currentOperation
        let id = try await ledger.admitObjectMutation(op, clientID: clientID, requestAlias: successorAlias ?? ("creation-request:" + requestID + ":" + (payload?.id ?? "directory")),
            payloadID: payload?.id, context: context, expectedCurrentOperationID: head, nativeIdentity: nativeIdentity)
        return (id, objectID, generation)
    }

    private static func retainBudgeted(_ body: LocalUploadIntent, requestID: String, storage: URL,
                                       ledger: SyncKernelStore) async throws -> KernelNativePayload {
        let record = CaptureSidecar(body: body, requestID: requestID, origin: .nativeCallback)
        let encoded = try JSONEncoder().encode(record)
        let name = body.snapshotName + ".json"
        try await LocalFileWork.run {
            let directory = Darwin.open(storage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw LocalUploadCaptureError.system(errno) }
            defer { Darwin.close(directory) }
            var parent = stat(), parentPath = stat()
            guard fstat(directory, &parent) == 0, lstat(storage.path, &parentPath) == 0,
                  parent.st_mode & S_IFMT == S_IFDIR, parent.st_uid == geteuid(), parent.st_mode & 0o077 == 0,
                  parent.st_dev == parentPath.st_dev, parent.st_ino == parentPath.st_ino else { throw LocalUploadCaptureError.unsafePath }
            let created = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if created >= 0 {
                var complete = false
                defer { Darwin.close(created); if !complete { _ = unlinkat(directory, name, 0) } }
                let output = FileHandle(fileDescriptor: created, closeOnDealloc: false)
                try output.write(contentsOf: encoded)
                guard fsync(created) == 0, fsync(directory) == 0 else { throw LocalUploadCaptureError.system(errno) }
                complete = true
            } else {
                guard errno == EEXIST else { throw LocalUploadCaptureError.system(errno) }
                let existing = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard existing >= 0 else { throw LocalUploadCaptureError.system(errno) }
                defer { Darwin.close(existing) }
                var before = stat(), after = stat(), entry = stat()
                guard fstat(existing, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
                      before.st_uid == geteuid(), before.st_nlink == 1, before.st_mode & 0o077 == 0,
                      before.st_size >= 0, before.st_size <= 65_536 else { throw LocalUploadCaptureError.unsafePath }
                let input = FileHandle(fileDescriptor: existing, closeOnDealloc: false)
                let data = try input.readToEnd() ?? Data()
                guard fstat(existing, &after) == 0, fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                      before.st_dev == after.st_dev, before.st_ino == after.st_ino,
                      after.st_dev == entry.st_dev, after.st_ino == entry.st_ino,
                      before.st_size == after.st_size, after.st_size == entry.st_size,
                      before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                      before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                      before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
                      before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
                      after.st_mtimespec.tv_sec == entry.st_mtimespec.tv_sec,
                      after.st_mtimespec.tv_nsec == entry.st_mtimespec.tv_nsec,
                      after.st_ctimespec.tv_sec == entry.st_ctimespec.tv_sec,
                      after.st_ctimespec.tv_nsec == entry.st_ctimespec.tv_nsec,
                      entry.st_mode & S_IFMT == S_IFREG, entry.st_uid == geteuid(),
                      entry.st_mode & 0o077 == 0, entry.st_nlink == 1 else { throw LocalUploadCaptureError.sourceChanged }
                let previous = try JSONDecoder().decode(CaptureSidecar.self, from: data)
                guard previous.requestID == requestID, previous.origin == .nativeCallback,
                      previous.body.scopeID == body.scopeID, previous.body.snapshotName == body.snapshotName,
                      previous.body.byteCount == body.byteCount, previous.body.expectedMD5 == body.expectedMD5 else { throw KernelError.conflict }
            }
            var finalPath = stat()
            guard lstat(storage.path, &finalPath) == 0, finalPath.st_dev == parent.st_dev,
                  finalPath.st_ino == parent.st_ino, finalPath.st_mode & S_IFMT == S_IFDIR,
                  finalPath.st_uid == geteuid(), finalPath.st_mode & 0o077 == 0 else { throw LocalUploadCaptureError.unsafePath }
        }
        let sha = try await LocalFileWork.run { try LocalUploadSnapshotter.serviceSHA256(captures: storage, intent: body) }
        let payload = KernelNativePayload(id: body.snapshotName, requestID: requestID, captureID: body.snapshotName,
            sha256: sha, md5: body.expectedMD5, byteCount: body.byteCount, origin: .nativeCallback)
        try await ledger.retainNativePayload(payload)
        return payload
    }

    static func retain(_ body: LocalUploadIntent, requestID: String, origin: KernelPayloadOrigin, payloadID: String? = nil,
                               storage: URL, ledger: SyncKernelStore) async throws -> KernelNativePayload {
        // A synced sidecar permits recovery if hashing/SQLite admission fails
        // after the durable body capture. Nothing deletes unbound captures.
        let sidecar = storage.appendingPathComponent(body.snapshotName + ".json")
        let data = try JSONEncoder().encode(CaptureSidecar(body: body, requestID: requestID, origin: origin))
        try await LocalFileWork.run {
            let fd = Darwin.open(sidecar.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw LocalUploadCaptureError.system(errno) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            try file.write(contentsOf: data); try file.synchronize()
            let directory = Darwin.open(storage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw LocalUploadCaptureError.system(errno) }
            defer { Darwin.close(directory) }
            guard fsync(directory) == 0 else { throw LocalUploadCaptureError.system(errno) }
        }
        let sha = try await LocalFileWork.run { try LocalUploadSnapshotter.serviceSHA256(captures: storage, intent: body) }
        let payload = KernelNativePayload(id: payloadID ?? body.snapshotName, requestID: requestID, captureID: body.snapshotName,
            sha256: sha, md5: body.expectedMD5, byteCount: body.byteCount, origin: origin)
        try await ledger.retainNativePayload(payload)
        return payload
    }

    public struct CaptureReclaimReport: Codable, Equatable, Sendable {
        public let examined: Int
        public let reclaimed: Int
        public let reclaimedBytes: Int64
        public let skippedTooYoung: Int
        public let skippedUnsafe: Int
        public let dryRun: Bool
        public init(examined: Int, reclaimed: Int, reclaimedBytes: Int64, skippedTooYoung: Int, skippedUnsafe: Int, dryRun: Bool) {
            self.examined = examined; self.reclaimed = reclaimed; self.reclaimedBytes = reclaimedBytes
            self.skippedTooYoung = skippedTooYoung; self.skippedUnsafe = skippedUnsafe; self.dryRun = dryRun
        }
    }

    /// Safely reclaims on-disk body + sidecar files in `Captures/` whose
    /// owning operations are durably committed (with NAS receipt and delivered
    /// outbox) and older than `minimumAge`. Unbound payloads, incomplete native
    /// changes, provisional slots, symlinks, and hard-linked files are never
    /// touched. Audit rows in `kernel.sqlite` are preserved.
    public static func reclaimCommittedCaptures(
        storage: URL,
        ledger: SyncKernelStore,
        permit: SyncWriterPermit,
        minimumAge: TimeInterval = 7 * 86_400,
        limit: Int = 256,
        scanLimit: Int = 8_192,
        dryRun: Bool = false,
        now: Date = Date(),
        skipNames: Set<String> = []
    ) async throws -> (report: CaptureReclaimReport, unsafeNames: Set<String>) {
        guard permit.state.mode == .kernel else { throw KernelCatalogError.wrongOwner }
        guard minimumAge >= 0, limit > 0, scanLimit > 0 else { throw KernelError.invalidInput }
        guard storage.standardizedFileURL.path == ledger.databaseURL.deletingLastPathComponent().appendingPathComponent("Captures", isDirectory: true).standardizedFileURL.path else {
            throw KernelError.wrongScope
        }
        let cutoffSeconds = now.timeIntervalSince1970 - minimumAge
        struct DiskCandidate: Sendable {
            let name: String
            let byteCount: Int64
            let body: RebuildCaptureFileIdentity
            let sidecar: RebuildCaptureFileIdentity?
            let sidecarBytes: Int64
        }
        let scan: (directory: RebuildCaptureFileIdentity, candidates: [DiskCandidate], examined: Int, tooYoung: Int)? = try await LocalFileWork.run { () throws -> (directory: RebuildCaptureFileIdentity, candidates: [DiskCandidate], examined: Int, tooYoung: Int)? in
            let dirFD = Darwin.open(storage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if dirFD < 0 {
                if errno == ENOENT { return nil }
                throw LocalUploadCaptureError.system(errno)
            }
            var dirStat = stat(), pathStat = stat()
            guard fstat(dirFD, &dirStat) == 0, lstat(storage.path, &pathStat) == 0,
                  dirStat.st_mode & S_IFMT == S_IFDIR, dirStat.st_uid == geteuid(), dirStat.st_mode & 0o077 == 0,
                  dirStat.st_dev == pathStat.st_dev, dirStat.st_ino == pathStat.st_ino else {
                Darwin.close(dirFD)
                throw LocalUploadCaptureError.unsafePath
            }
            let dirID = directoryIdentity(dirStat)
            guard let dirStream = fdopendir(dirFD) else {
                let code = errno; Darwin.close(dirFD); throw LocalUploadCaptureError.system(code)
            }
            defer { closedir(dirStream) }
            let streamFD = dirfd(dirStream)
            var candidates: [DiskCandidate] = []
            var visitedEntries = 0
            var tooYoung = 0
            let maxVisitedEntries = max(scanLimit * 4, scanLimit)
            while candidates.count < scanLimit, visitedEntries < maxVisitedEntries, let entry = readdir(dirStream) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." || name.hasSuffix(".json") || name.hasPrefix(".") || skipNames.contains(name) { continue }
                guard !name.isEmpty, !name.contains("/"), !name.contains("\u{0}") else { continue }
                visitedEntries += 1
                var st = stat()
                guard fstatat(streamFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                guard st.st_mode & S_IFMT == S_IFREG, st.st_uid == geteuid(), st.st_nlink == 1, st.st_mode & 0o077 == 0 else { continue }
                let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
                if mtime > cutoffSeconds {
                    tooYoung += 1
                    continue
                }
                var sidecarID: RebuildCaptureFileIdentity?
                var sidecarBytes: Int64 = 0
                var sideStat = stat()
                if fstatat(streamFD, name + ".json", &sideStat, AT_SYMLINK_NOFOLLOW) == 0,
                   sideStat.st_mode & S_IFMT == S_IFREG, sideStat.st_uid == geteuid(),
                   sideStat.st_nlink == 1, sideStat.st_mode & 0o077 == 0 {
                    sidecarID = fileIdentity(sideStat)
                    sidecarBytes = Int64(sideStat.st_size)
                }
                candidates.append(DiskCandidate(name: name, byteCount: Int64(st.st_size), body: fileIdentity(st), sidecar: sidecarID, sidecarBytes: sidecarBytes))
            }
            return (dirID, candidates, visitedEntries, tooYoung)
        }
        guard let scan else {
            return (CaptureReclaimReport(examined: 0, reclaimed: 0, reclaimedBytes: 0, skippedTooYoung: 0, skippedUnsafe: 0, dryRun: dryRun), [])
        }
        let safeSet = try await ledger.filterReclaimableCommittedCaptureIDs(scan.candidates.map(\.name))
        var unsafeNames = Set<String>()
        var eligible: [DiskCandidate] = []
        for candidate in scan.candidates {
            if safeSet.contains(candidate.name) {
                if eligible.count < limit { eligible.append(candidate) }
            } else {
                unsafeNames.insert(candidate.name)
            }
        }
        if dryRun || eligible.isEmpty {
            let bytes = eligible.reduce(Int64(0)) { $0 + $1.byteCount + $1.sidecarBytes }
            return (CaptureReclaimReport(examined: scan.examined, reclaimed: eligible.count, reclaimedBytes: bytes,
                                         skippedTooYoung: scan.tooYoung, skippedUnsafe: unsafeNames.count, dryRun: dryRun), unsafeNames)
        }
        // Re-verify ledger safety immediately before unlinking each file so a
        // racing attachment cannot be removed.
        let rechecked = try await ledger.filterReclaimableCommittedCaptureIDs(eligible.map(\.name))
        let toDelete = eligible.filter { rechecked.contains($0.name) }
        let expectedDirectory = scan.directory
        let deleted: (count: Int, bytes: Int64) = try await LocalFileWork.run {
            let dirFD = Darwin.open(storage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard dirFD >= 0 else { throw LocalUploadCaptureError.system(errno) }
            defer { Darwin.close(dirFD) }
            var parent = stat(), parentPath = stat()
            guard fstat(dirFD, &parent) == 0, lstat(storage.path, &parentPath) == 0,
                  parent.st_dev == parentPath.st_dev, parent.st_ino == parentPath.st_ino,
                  sameDirectory(directoryIdentity(parent), expectedDirectory) else { throw LocalUploadCaptureError.unsafePath }
            var count = 0
            var bytes: Int64 = 0
            for item in toDelete {
                var current = stat()
                guard fstatat(dirFD, item.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                      fileIdentity(current) == item.body,
                      current.st_mode & S_IFMT == S_IFREG, current.st_uid == geteuid(), current.st_nlink == 1 else { continue }
                guard unlinkat(dirFD, item.name, 0) == 0 else { continue }
                count += 1
                bytes += item.byteCount
                if let expectedSidecar = item.sidecar {
                    var currentSidecar = stat()
                    if fstatat(dirFD, item.name + ".json", &currentSidecar, AT_SYMLINK_NOFOLLOW) == 0,
                       fileIdentity(currentSidecar) == expectedSidecar,
                       currentSidecar.st_mode & S_IFMT == S_IFREG, currentSidecar.st_uid == geteuid(), currentSidecar.st_nlink == 1,
                       unlinkat(dirFD, item.name + ".json", 0) == 0 {
                        bytes += item.sidecarBytes
                    }
                }
            }
            if count > 0 { _ = fsync(dirFD) }
            return (count, bytes)
        }
        return (CaptureReclaimReport(examined: scan.examined, reclaimed: deleted.count, reclaimedBytes: deleted.bytes,
                                     skippedTooYoung: scan.tooYoung, skippedUnsafe: unsafeNames.count, dryRun: false), unsafeNames)
    }

    /// Both databases are durable but not one transaction: catalog stores its
    /// delivery identity atomically with the row; replay after a crash is safe.
    public static func project(operationID: String, ledger: SyncKernelStore, catalog: MetadataStore,
                               permit: SyncWriterPermit) async throws -> RemoteDriveItem {
        if try await ledger.objectMutationReceipt(operationID: operationID) != nil {
            return try await NASKernelObjectAdapter.project(operationID: operationID, ledger: ledger, catalog: catalog, permit: permit)
        }
        guard permit.state.mode == .kernel, let publication = try await ledger.publication(operationID: operationID) else {
            throw KernelError.notReady
        }
        let op = publication.projection.operation, proof = publication.projection.evidence, context = publication.context
        let folder = op.action == .createDirectory
        guard folder || op.action == .uploadNew else { throw KernelError.invalidInput }
        let item = RemoteDriveItem(id: op.objectID, parentID: op.parentID, name: op.name, relativePath: context.relativePath,
            isFolder: folder, isRoot: false, isDeleted: false, size: context.byteCount, modifiedAt: nil,
            eTag: proof.revision, cTag: proof.revision, quickXorHash: nil, availabilityPolicy: .cloudOnly, contentFingerprint: context.md5)
        let projection = KernelCatalogProjection(owner: .init(scopeID: publication.scopeID, domainID: publication.domainID, ledgerID: publication.ledgerID),
            sequence: publication.projection.sequence, operationID: op.id, generation: op.generation,
            publishedID: op.objectID, parentID: op.parentID, remoteID: proof.remoteID, revision: proof.revision,
            relativePath: context.relativePath, sha256: proof.contentSHA256, md5: context.md5, byteCount: context.byteCount, isFolder: folder)
        let result = try await catalog.applyKernelCreation(item, projection: projection, permit: permit)
        try await ledger.acknowledgeProjection(sequence: publication.projection.sequence, operationID: op.id)
        return result
    }
}
