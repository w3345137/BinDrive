import Foundation
import FileProvider
import BinDriveCore
import BinDriveAuth
import BinDriveSyncKernel
import CryptoKit
import SQLite3
import Darwin

enum AppCLI {
    private static let provisionalDomainQuery = OutstandingSystemRequestCoordinator<Data>(maximumPending: 1)
    struct NamespaceReconciliation: Codable {
        let id: String
        let sourcePath: String
        let destinationPath: String
    }
    static func isValidNamespaceReconciliation(_ requests: [NamespaceReconciliation]) -> Bool {
        func relative(_ path: String) -> Bool {
            !path.isEmpty && !path.contains("\0") && path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0 != ".Trash" }
        }
        return !requests.isEmpty && requests.count <= 8 && Set(requests.map(\.id)).count == requests.count
            && requests.allSatisfy { $0.id.hasPrefix("nas-") && $0.id != SynologyNASService.rootID
                && relative($0.sourcePath) && relative($0.destinationPath)
                && $0.sourcePath != $0.destinationPath
                && !$0.destinationPath.hasPrefix($0.sourcePath + "/") }
    }
    static func isValidRetryBatch(_ ids: [String]) -> Bool {
        !ids.isEmpty && ids.count <= 64 && Set(ids).count == ids.count
            && ids.allSatisfy { $0.hasPrefix("nas-") && $0 != SynologyNASService.rootID }
    }
    static func isValidDirectoryEnumerationPath(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\0") &&
            path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0 != ".Trash" }
    }
    static let argumentCounts = [
        "--help": 0, "--validate-cli-contract": 0,
        "--configure-nas-from-stdin": 0, "--validate-file-provider-roots": 0,
        "--disconnect-for-update": 0, "--reconnect-after-update": 0,
        "--list-visible-file-provider-domains": 0, "--reset-nas-cloud-only-baseline": 0,
        "--diagnose-file-provider-pending": 0, "--diagnose-nas-collision": 1, "--audit-nas-directory": 1, "--audit-nas-recycle": 0,
        "--pair-nas-sync-service": 0, "--replace-nas-sync-pairing": 0, "--diagnose-nas-sync-service": 0, "--remove-nas-domain-preserving-data": 0, "--add-nas-domain": 0, "--diagnose-kernel-open": 0, "--prepare-nas-baselines": 0, "--retarget-nas-sync-endpoint": 4, "--update-nas-server-pin": 1,
        "--inspect-nas-native-identities": 0, "--apply-nas-directory-refresh": 1, "--receive-nas-object-shadow": 0,
        "--pin-nas-root-volume": 1,
        "--prepare-nas-baseline-batch": 0, "--prepare-nas-online-baseline-batch": 0,
        "--observe-nas-baseline-file": 0,
        "--observe-nas-baseline-batch": 0,
        "--republish-nas-cloud-baseline-badges": 0,
        "--request-nas-directory-enumeration": 0, "--receive-committed-nas-deletion": 0, "--keep-held-nas-directory": 0,
        "--inspect-nas-history-review": 0,
        "--inspect-nas-rebuild-domain": 0, "--begin-nas-rebuild-reimport": 0,
        "--migrate-nas-native-identity-ledger": 0,
        "--migrate-nas-discovery-ledger": 0,
        "--migrate-nas-provisional-ledger": 0,
        "--retry-file-provider-pending": 0,
        "--reconcile-nas-namespace": 0,
        "--preserve-nas-conflict-copies": 0,
        "--validate-cloud-only-remote-update": 0,
        "--queue-release-after-upload": 1,
        "--diagnose-menu-bar-layout": 0, "--validate-menu-move-transaction": 0,
        "--menu-bar-smoke-test": 1, "--arrange-menu-bar-once": 0,
        "--get-nas-availability-for-validation": 1,
        "--validate-nas-download-progress": 1, "--set-nas-availability-for-validation": 2,
        "--agent-status": 0, "--agent-nas-dashboard": 0, "--agent-set-feature": 2, "--agent-set-remote-access": 1,
        "--agent-set-remote-target": 1, "--agent-custom-search": 1,
        "--agent-set-sync-paused": 1,
        "--reclaim-committed-captures": 1,
        "--compact-databases": 1
    ]

    static func isValid(_ arguments: [String]) -> Bool {
        guard let first = arguments.first else { return true }
        return argumentCounts[first] == arguments.count - 1
    }

    @MainActor static func pairNASSyncService(replace: Bool = false) async throws {
        guard SyncPauseState.isPaused,
              let configuration = try SharedNASConfigurationStore.loadConfiguration() else {
            throw NASServiceError.invalidConfiguration
        }
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard input.count <= 128 * 1024 else { throw NASServiceError.invalidConfiguration }
        let material = try JSONDecoder().decode(NASServicePairingMaterial.self, from: input)
        // Replacement must bind to the authoritative kernel scope, not the
        // current FileStation config hash, which can change with its LAN URL.
        let scope: String
        if replace {
            struct Source: Decodable { let scope: String }
            let kernel = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel", isDirectory: true)
            let source = try JSONDecoder().decode(Source.self, from: Data(contentsOf: kernel.appendingPathComponent("rebuild-source.json")))
            guard !source.scope.isEmpty else { throw NASServiceError.invalidConfiguration }
            scope = source.scope
            if let existing = try NASServicePairingStore.load(scopeID: scope) {
                let backup = kernel.appendingPathComponent("nas-pairing-backup-\(Int(Date().timeIntervalSince1970)).json")
                try JSONEncoder().encode(existing).write(to: backup, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
            }
        } else {
            scope = configuration.localUploadScopeID
        }
        try material.profile.validate(expectedScope: scope)
        if replace {
            try NASServicePairingStore.remove(scopeID: scope)
        }
        try NASServicePairingStore.install(material, expectedScope: scope)
        try await diagnoseNASSyncService(scope: scope)
    }

    /// Paused-only server pin rotation. The caller supplies the new PEM/DER
    /// certificate; the client identity and scope stay unchanged.
    @MainActor static func updateNASServerPin(path: String) async throws {
        guard SyncPauseState.isPaused,
              let configuration = try SharedNASConfigurationStore.loadConfiguration() else {
            throw NASServiceError.invalidConfiguration
        }
        let scope = kernelPairingScope() ?? configuration.localUploadScopeID
        guard let material = try NASServicePairingStore.load(scopeID: scope) else { throw NASServiceError.invalidConfiguration }
        let raw = try Data(contentsOf: URL(fileURLWithPath: path))
        let der: Data
        if let text = String(data: raw, encoding: .utf8), text.contains("BEGIN CERTIFICATE") {
            let body = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
            guard let decoded = Data(base64Encoded: body, options: .ignoreUnknownCharacters) else { throw NASServiceError.invalidConfiguration }
            der = decoded
        } else { der = raw }
        guard SecCertificateCreateWithData(nil, der as CFData) != nil else { throw NASServiceError.invalidConfiguration }
        let encoded = try JSONEncoder().encode(material)
        guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any],
              var profile = object["profile"] as? [String: Any] else { throw NASServiceError.invalidConfiguration }
        profile["serverCertificate"] = der.base64EncodedString()
        object["profile"] = profile
        let updated = try JSONDecoder().decode(NASServicePairingMaterial.self,
            from: try JSONSerialization.data(withJSONObject: object))
        try updated.profile.validate(expectedScope: scope)
        let kernel = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel", isDirectory: true)
        let backup = kernel.appendingPathComponent("nas-pairing-backup-\(Int(Date().timeIntervalSince1970)).json")
        try encoded.write(to: backup, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        try NASServicePairingStore.remove(scopeID: scope)
        try NASServicePairingStore.install(updated, expectedScope: scope)
        print("{\"pinned\":true,\"bytes\":\(der.count)}")
    }

    /// Paused-only endpoint retarget. It keeps the paired server pin and the
    /// client identity; only host/port/serverName/transport change. Used to move
    /// an existing pairing between the LAN address and the self-hosted tunnel address.
    @MainActor static func retargetNASSyncEndpoint(host: String, port: Int, serverName: String, transport: String) async throws {
        guard SyncPauseState.isPaused,
              let configuration = try SharedNASConfigurationStore.loadConfiguration() else {
            throw NASServiceError.invalidConfiguration
        }
        let scope = kernelPairingScope() ?? configuration.localUploadScopeID
        guard let material = try NASServicePairingStore.load(scopeID: scope) else { throw NASServiceError.invalidConfiguration }
        let encoded = try JSONEncoder().encode(material)
        guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any],
              var profile = object["profile"] as? [String: Any] else { throw NASServiceError.invalidConfiguration }
        profile["host"] = host; profile["port"] = port
        profile["serverName"] = serverName; profile["transport"] = transport
        object["profile"] = profile
        let updated = try JSONDecoder().decode(NASServicePairingMaterial.self,
            from: try JSONSerialization.data(withJSONObject: object))
        try updated.profile.validate(expectedScope: scope)
        let kernel = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel", isDirectory: true)
        let backup = kernel.appendingPathComponent("nas-pairing-backup-\(Int(Date().timeIntervalSince1970)).json")
        try encoded.write(to: backup, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        try NASServicePairingStore.remove(scopeID: scope)
        try NASServicePairingStore.install(updated, expectedScope: scope)
        try await diagnoseNASSyncService(scope: scope)
    }

    @MainActor static func diagnoseKernelOpen() async throws {
        guard let configuration = try SharedNASConfigurationStore.loadConfiguration() else { throw NASServiceError.invalidConfiguration }
        let scope = kernelPairingScope() ?? configuration.localUploadScopeID
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL())
        do {
            _ = try await NASKernelSession.open(catalog: store, scopeID: scope, role: .nativeCallback)
            print("{\"opened\":true,\"scope\":\"\(scope)\"}")
        } catch {
            let failure = error as NSError
            print("{\"opened\":false,\"scope\":\"\(scope)\",\"error\":\"\(String(describing: error))\",\"domain\":\"\(failure.domain)\",\"code\":\(failure.code)}")
        }
    }

    @MainActor static func reclaimCommittedCaptures(mode: String) async throws {
        let dryRun: Bool
        switch mode {
        case "dry-run": dryRun = true
        case "apply": dryRun = false
        default: throw KernelError.invalidInput
        }
        guard let configuration = try SharedNASConfigurationStore.loadConfiguration() else { throw NASServiceError.invalidConfiguration }
        let scope = kernelPairingScope() ?? configuration.localUploadScopeID
        let permit = try SyncWriterFence.production().acquire(.kernel)
        defer { withExtendedLifetime(permit) {} }
        let catalog = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(), readOnly: true)
        guard let owner = try await catalog.kernelCatalogOwner(), owner.scopeID == scope,
              owner.domainID == BinDrivePaths.nasDomainIdentifier else { throw KernelCatalogError.wrongOwner }
        let directory = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel", isDirectory: true)
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: scope, domainID: owner.domainID)
        guard await ledger.ledgerID == owner.ledgerID else { throw KernelCatalogError.wrongOwner }
        let captures = directory.appendingPathComponent("Captures", isDirectory: true)
        var totalExamined = 0, totalReclaimed = 0, totalTooYoung = 0, totalUnsafe = 0
        var totalBytes: Int64 = 0
        var skipped = Set<String>()
        if dryRun {
            let result = try await NASKernelNativeAdapter.reclaimCommittedCaptures(
                storage: captures, ledger: ledger, permit: permit,
                minimumAge: 7 * 86_400, limit: 100_000, scanLimit: 100_000, dryRun: true
            )
            totalExamined = result.report.examined
            totalReclaimed = result.report.reclaimed
            totalBytes = result.report.reclaimedBytes
            totalTooYoung = result.report.skippedTooYoung
            totalUnsafe = result.report.skippedUnsafe
        } else {
            // Reclaim in bounded passes so locks stay brief and progress is durable.
            for _ in 0..<200 {
                let result = try await NASKernelNativeAdapter.reclaimCommittedCaptures(
                    storage: captures, ledger: ledger, permit: permit,
                    minimumAge: 7 * 86_400, limit: 512, scanLimit: 8_192, dryRun: false, skipNames: skipped
                )
                totalExamined += result.report.examined
                totalReclaimed += result.report.reclaimed
                totalBytes += result.report.reclaimedBytes
                totalTooYoung += result.report.skippedTooYoung
                totalUnsafe += result.report.skippedUnsafe
                skipped.formUnion(result.unsafeNames)
                if result.report.reclaimed == 0 { break }
            }
        }
        let summary = NASKernelNativeAdapter.CaptureReclaimReport(
            examined: totalExamined, reclaimed: totalReclaimed, reclaimedBytes: totalBytes,
            skippedTooYoung: totalTooYoung, skippedUnsafe: totalUnsafe, dryRun: dryRun
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(summary), as: UTF8.self))
    }

    struct DatabaseCompactionReport: Codable {
        let dryRun: Bool
        let kernelBytesBefore: Int64
        let kernelBytesAfter: Int64
        let metadataBytesBefore: Int64
        let metadataBytesAfter: Int64
        let importedBaselinesPruned: Int
        let baselineIntentsPruned: Int
        let discoveryEventsPruned: Int
        let stagingRowsCleared: Int
        let rootBaselinePresent: Bool
        let kernelIntegrity: String
        let metadataIntegrity: String
        let countsBefore: SyncKernelStore.BaselineCompactionCounts
        let countsAfter: SyncKernelStore.BaselineCompactionCounts
    }

    @MainActor static func compactDatabases(mode: String) async throws {
        let dryRun: Bool
        switch mode {
        case "dry-run": dryRun = true
        case "apply": dryRun = false
        default: throw KernelError.invalidInput
        }
        if !dryRun {
            guard SyncPauseState.isPaused else { throw KernelError.notReady }
        }
        guard let configuration = try SharedNASConfigurationStore.loadConfiguration() else { throw NASServiceError.invalidConfiguration }
        let scope = kernelPairingScope() ?? configuration.localUploadScopeID
        let permit = try SyncWriterFence.production().acquire(.kernel)
        defer { withExtendedLifetime(permit) {} }

        let metadataURL = try BinDrivePaths.metadataDatabaseURL()
        let kernelDir = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel", isDirectory: true)
        let kernelURL = kernelDir.appendingPathComponent("kernel.sqlite")

        func sqliteTotalBytes(_ url: URL) -> Int64 {
            let fm = FileManager.default
            let paths = [url.path, url.path + "-wal", url.path + "-shm"]
            return paths.reduce(Int64(0)) { acc, p in
                let size = (try? fm.attributesOfItem(atPath: p)[.size] as? NSNumber)?.int64Value ?? 0
                return acc + size
            }
        }

        let catalog = try await MetadataStore.open(databaseURL: metadataURL, readOnly: dryRun)
        guard let owner = try await catalog.kernelCatalogOwner(), owner.scopeID == scope,
              owner.domainID == BinDrivePaths.nasDomainIdentifier else { throw KernelCatalogError.wrongOwner }
        let ledger = try SyncKernelStore(url: kernelURL, scopeID: scope, domainID: owner.domainID)
        guard await ledger.ledgerID == owner.ledgerID else { throw KernelCatalogError.wrongOwner }

        let kernelBefore = sqliteTotalBytes(kernelURL)
        let metadataBefore = sqliteTotalBytes(metadataURL)
        let countsBefore = try await ledger.baselineCompactionCounts()
        let stagingBefore = try await catalog.stagingItemCount()

        var importedPruned = 0
        var intentsPruned = 0
        var discoveryPruned = 0
        var stagingCleared = 0
        var kernelIntegrity = "skipped"
        var metadataIntegrity = "skipped"

        if !dryRun {
            for _ in 0..<200 {
                let batch = try await ledger.pruneSettledBaselines(batchLimit: 20_000)
                importedPruned += batch.importedPruned
                intentsPruned += batch.intentsPruned
                if batch.importedPruned == 0 && batch.intentsPruned == 0 { break }
            }
            if let pairing = try NASServicePairingStore.load(scopeID: scope) {
                for _ in 0..<200 {
                    let pruned = try await ledger.pruneSettledDiscoveryHistory(
                        clientID: pairing.profile.clientID, keepRecent: 2_000, batchLimit: 5_000
                    )
                    discoveryPruned += pruned
                    if pruned == 0 { break }
                }
            }
            kernelIntegrity = try await ledger.vacuumAndVerify()
            stagingCleared = try await catalog.clearIdleStaging()
            metadataIntegrity = try await catalog.vacuumAndVerify()
        }

        let countsAfter = try await ledger.baselineCompactionCounts()
        let kernelAfter = sqliteTotalBytes(kernelURL)
        let metadataAfter = sqliteTotalBytes(metadataURL)

        let report = DatabaseCompactionReport(
            dryRun: dryRun,
            kernelBytesBefore: kernelBefore,
            kernelBytesAfter: kernelAfter,
            metadataBytesBefore: metadataBefore,
            metadataBytesAfter: metadataAfter,
            importedBaselinesPruned: dryRun ? countsBefore.importedBaselinesPrunable : importedPruned,
            baselineIntentsPruned: dryRun ? countsBefore.baselineIntentsPrunable : intentsPruned,
            discoveryEventsPruned: discoveryPruned,
            stagingRowsCleared: dryRun ? stagingBefore : stagingCleared,
            rootBaselinePresent: countsAfter.rootBaselinePresent,
            kernelIntegrity: kernelIntegrity,
            metadataIntegrity: metadataIntegrity,
            countsBefore: countsBefore,
            countsAfter: countsAfter
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
    }

    @MainActor static func pinNASRootVolume(_ volume: UUID) async throws {
        guard let scope = kernelPairingScope(),
              let domain = try await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == BinDrivePaths.nasDomainIdentifier }),
              let manager = NSFileProviderManager(for: domain) else { throw KernelError.notReady }
        let root = try await manager.boundedUserVisibleURL(for: .rootContainer)
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL())
        try await NASKernelSession.requireCurrentRebuild(catalog: store, scopeID: scope, backingStoreIdentity: domain.backingStoreIdentity)
        let kernel = try await NASKernelSession.open(catalog: store, scopeID: scope, role: .nativeCallback)
        try await kernel.permitBaselineRootDeviceChange(root: root, volumeUUID: volume, rememberVolume: true)
        print("{\"verified\":true}")
    }

    /// Explicit, bounded recovery of remote baselines. Keeps synchronization
    /// paused; never acknowledges native writes or replaces file contents.
    /// Current native identity is checked before the existing verified import.
    struct BaselineSelection: Decodable, Equatable {
        let id: String
        let revision: String?
        var observation: NASBaselineObservationResult? = nil
        var checkpoint: NASKernelSession.NamespaceBaselineCheckpoint? = nil
        var takeoverObject: NASObjectRecord? = nil
    }

    static func decodeBaselineSelection(_ data: Data, allowMixedBatch: Bool = false) throws -> [BaselineSelection] {
        let decoder = JSONDecoder()
        let selection: [BaselineSelection]
        if let legacy = try? decoder.decode([String].self, from: data) {
            selection = legacy.map { BaselineSelection(id: $0, revision: nil) }
        } else {
            selection = try decoder.decode([BaselineSelection].self, from: data)
            guard allowMixedBatch || selection.allSatisfy({ $0.revision != nil }) else { throw KernelError.invalidInput }
        }
        let ids = selection.map(\.id)
        guard !ids.isEmpty, ids.count <= (allowMixedBatch ? 64 : 128), Set(ids).count == ids.count,
              allowMixedBatch || selection.allSatisfy({ $0.observation == nil }),
              selection.allSatisfy({ entry in
                  entry.revision.map { value in
                      value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                  } ?? true
              }) else { throw KernelError.invalidInput }
        return selection
    }

    @MainActor static func applyDirectoryRefresh(_ arg: String) async throws {
        guard let seq = Int64(arg), seq > 0, !SyncPauseState.isPaused, let scope = kernelPairingScope(),
              let domain = try await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == BinDrivePaths.nasDomainIdentifier }),
              let manager = NSFileProviderManager(for: domain) else { throw KernelError.notReady }
        let root = try await manager.boundedUserVisibleURL(for: .rootContainer)
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL())
        try await NASKernelSession.requireCurrentRebuild(catalog: store, scopeID: scope, backingStoreIdentity: domain.backingStoreIdentity)
        let kernel = try await NASKernelSession.open(catalog: store, scopeID: scope, role: .nativeCallback, root: root)
        if let value = ProcessInfo.processInfo.environment["BINDRIVE_BASELINE_ROOT_VOLUME_UUID"], let uuid = UUID(uuidString: value) {
            try await kernel.permitBaselineRootDeviceChange(root: root, volumeUUID: uuid)
        }
        let item = try await kernel.applyDirectoryRefresh(sequence: seq, root: root)
        try await manager.signalEnumerator(for: .workingSet)
        print("Applied directory refresh \(seq) at revision \(item.eTag ?? "")")
    }

    @MainActor static func prepareNASBaselines(batched: Bool, observeOnly: Bool, observeBatch: Bool, online: Bool = false) async throws {
        guard ((observeOnly || online) ? !SyncPauseState.isPaused : SyncPauseState.isUserPaused),
              let scope = kernelPairingScope() else { throw KernelError.notReady }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard data.count <= 65_536 else { throw KernelError.invalidInput }
        let selection = try decodeBaselineSelection(data, allowMixedBatch: batched)
        let domains = try await NSFileProviderManager.domains()
        guard let domain = domains.first(where: { $0.identifier.rawValue == BinDrivePaths.nasDomainIdentifier }),
              let manager = NSFileProviderManager(for: domain) else { throw KernelError.notReady }
        let root = try await manager.boundedUserVisibleURL(for: .rootContainer)
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL())
        try await NASKernelSession.requireCurrentRebuild(catalog: store, scopeID: scope, backingStoreIdentity: domain.backingStoreIdentity)
        let kernel = try await NASKernelSession.open(catalog: store, scopeID: scope, role: .nativeCallback)
        if observeOnly {
            guard selection.allSatisfy({ $0.observation == nil }) else { throw KernelError.invalidInput }
            if observeBatch {
                let replies = try await kernel.observeNamespaceBaselineFiles(selection.map {
                    .init(id: $0.id, revision: $0.revision)
                }, root: root)
                print(String(decoding: try JSONEncoder().encode(replies), as: UTF8.self))
                return
            }
            guard selection.count == 1, let entry = selection.first, entry.observation == nil else { throw KernelError.invalidInput }
            let reply = try await kernel.observeNamespaceBaselineFile(.init(id: entry.id, revision: entry.revision), root: root)
            print(String(decoding: try JSONEncoder().encode(reply), as: UTF8.self))
            return
        }
        if batched {
            if let pinnedVolume = ProcessInfo.processInfo.environment["BINDRIVE_BASELINE_ROOT_VOLUME_UUID"] {
                guard let volumeUUID = UUID(uuidString: pinnedVolume) else { throw KernelError.invalidInput }
                try await kernel.permitBaselineRootDeviceChange(root: root, volumeUUID: volumeUUID)
            }
            let rows = try await kernel.prepareNamespaceBaselineBatch(selection.map {
                .init(id: $0.id, revision: $0.revision, observation: $0.observation, checkpoint: $0.checkpoint, takeoverObject: $0.takeoverObject)
            }, root: root, online: online)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            for row in rows { print(String(decoding: try encoder.encode(row), as: UTF8.self)) }
            return
        }
        for entry in selection {
            let id = entry.id
            var stage = "catalog"
            do {
                guard SyncPauseState.isUserPaused, let item = try await store.item(id: id), !item.isDeleted else { throw KernelError.notReady }
                if !item.isRoot {
                    stage = "nativeIdentity"
                    let observed = try await NASNativeIdentityInventory.inspect(root: root, paths: [item.fileProviderRelativePath], domainID: domain.identifier.rawValue)
                    guard let identity = observed.first else { throw KernelError.notReady }
                    guard identity.status == "nativeIdentityObserved" else {
                        stage += ":" + identity.status
                        if let domain = identity.errorDomain, let code = identity.errorCode { stage += ":\(domain)/\(code)" }
                        throw KernelError.notReady
                    }
                    guard identity.nativeID == id else { throw KernelError.conflict }
                }
                stage = entry.revision == nil ? "baseline" : "existingRevision"
                _ = try await kernel.prepareNamespaceObject(nativeID: id, root: root, expectedNASRevision: entry.revision)
                let result: [String: Any] = ["nativeID": id, "status": "baselinePrepared", "nativeAcknowledgement": false]
                print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: .sortedKeys), as: UTF8.self))
            } catch {
                let result = ["nativeID": id, "status": "held", "reason": String(describing: error), "stage": stage]
                print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: .sortedKeys), as: UTF8.self))
            }
        }
    }

    @MainActor static func receiveCommittedNASDeletion(keepDirectory: Bool = false) async throws {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard input.count <= 16_384, let scope = kernelPairingScope() else { throw KernelError.invalidInput }
        guard let domain = try await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == BinDrivePaths.nasDomainIdentifier }),
              let manager = NSFileProviderManager(for: domain) else { throw KernelError.notReady }
        let root = try await manager.boundedUserVisibleURL(for: .rootContainer)
        let catalog = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL())
        try await NASKernelSession.requireCurrentRebuild(catalog: catalog, scopeID: scope, backingStoreIdentity: domain.backingStoreIdentity)
        let session = try await NASKernelSession.open(catalog: catalog, scopeID: scope, role: .nativeCallback, root: root)
        let parent: String
        if keepDirectory {
            let operation = try JSONDecoder().decode(String.self, from: input)
            parent = try await session.keepHeldDirectory(operationID: operation, root: root, publishToFinder: true)
        } else {
            let request = try JSONDecoder().decode(NASObjectMutation.self, from: input)
            parent = try await session.receiveDirectoryDeletion(request, root: root)
        }
        let parentIdentifier: NSFileProviderItemIdentifier = try await catalog.rootID() == parent ? .rootContainer : .init(parent)
        for identifier in [parentIdentifier, .workingSet] {
            try await BoundedCallback.wait(seconds: 10) { manager.signalEnumerator(for: identifier, completionHandler: $0) }
        }
        print(keepDirectory ? "{\"restoreRequested\":true}" : "{\"projected\":true}")
    }

    @MainActor static func republishNASCloudBaselineBadges() async throws {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard input.count <= 16 * 1024, let scope = kernelPairingScope(),
              let ids = try? JSONDecoder().decode([String].self, from: input),
              isValidRetryBatch(ids),
              let manager = NSFileProviderManager(for: AppModel.nasDomain) else { throw KernelError.invalidInput }
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL())
        let parents = try await store.republishCloudBaselinePresentation(scopeID: scope, itemIDs: ids)
        if !parents.isEmpty {
            let root = try await store.rootID()
            try await BoundedCallback.wait(seconds: 10) {
                manager.signalEnumerator(for: .workingSet, completionHandler: $0)
            }
            for parent in parents.sorted() {
                try await BoundedCallback.wait(seconds: 10) {
                    manager.signalEnumerator(for: parent == root ? .rootContainer : .init(parent), completionHandler: $0)
                }
            }
        }
        print("{\"parentSignals\":\(parents.count)}")
    }

    /// Explicit recovery only: re-adds the NAS domain after an operator removed
    /// it. Sync must stay paused until the local tree is verified.
    @MainActor static func addNASDomain() async throws {
        let existing = try await NSFileProviderManager.domains()
        if existing.contains(where: { $0.identifier.rawValue == BinDrivePaths.nasDomainIdentifier }) {
            print("{\"added\":false,\"exists\":true}")
            return
        }
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(BinDrivePaths.nasDomainIdentifier), displayName: "BinDrive")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSFileProviderManager.add(domain) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: ()) }
            }
        }
        print("{\"added\":true}")
    }

    /// Explicit recovery only: removes the registered domain while keeping all
    /// downloaded user data. Callers must already have paused sync and archived
    /// the production databases.
    @MainActor static func removeNASDomainPreservingData() async throws {
        let domains = try await NSFileProviderManager.domains()
        guard let domain = domains.first(where: { $0.identifier.rawValue == BinDrivePaths.nasDomainIdentifier }) else {
            throw NASServiceError.invalidConfiguration
        }
        let preserved: URL? = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL?, Error>) in
            NSFileProviderManager.remove(domain, mode: .preserveDownloadedUserData) { url, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: url) }
            }
        }
        let result: [String: Any] = ["removed": true, "preserved": preserved?.path ?? ""]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
    }

    @MainActor static func inspectNASNativeIdentities() async throws {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard data.count <= 1024 * 1024 else { throw NASServiceError.invalidConfiguration }
        let paths = try JSONDecoder().decode([String].self, from: data)
        let observations = try await NASNativeIdentityInventory.inspect(paths: paths, domainID: BinDrivePaths.nasDomainIdentifier)
        print(String(decoding: try JSONEncoder().encode(observations), as: UTF8.self))
    }

    /// Ask File Provider to enumerate one already-associated directory. This
    /// schedules one level only; it does not change pin policy or download
    /// descendant bodies. An acknowledgement is not an enumeration result.
    @MainActor static func requestNASDirectoryEnumeration() async throws {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard input.count <= 16 * 1024,
              let path = try? JSONDecoder().decode(String.self, from: input),
              isValidDirectoryEnumerationPath(path),
              let manager = NSFileProviderManager(for: AppModel.nasDomain) else { throw KernelError.invalidInput }
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL())
        guard let item = try await store.item(relativePath: path), item.relativePath.utf8.elementsEqual(path.utf8),
              item.isFolder, !item.isRoot, !item.isDeleted else { throw KernelError.conflict }
        let observations = try await NASNativeIdentityInventory.inspect(paths: [path], domainID: BinDrivePaths.nasDomainIdentifier)
        guard let observed = observations.first, observed.status == "nativeIdentityObserved", observed.nativeID == item.id,
              observed.local.kind == .directory, observed.local.presence == .materialized else { throw KernelError.conflict }
        let root: URL = try await BoundedValueCallback.wait(seconds: 10) {
            manager.getUserVisibleURL(for: .rootContainer, completionHandler: $0)
        }
        let current = LocalInventory.inspect(root: root, relativePath: path)
        guard current.status == "present", current.rootIdentity == observed.local.rootIdentity,
              current.identity == observed.local.identity, current.kind == .directory,
              current.presence == .materialized,
              let latest = try await store.item(id: item.id), latest == item else { throw KernelError.conflict }
        try await BoundedCallback.wait(seconds: 10) {
            manager.requestDownloadForItem(withIdentifier: .init(item.id), completionHandler: $0)
        }
        print("{\"requestAcknowledged\":true,\"directoryCompleted\":false}")
    }

    /// Read-only installation check for the epoch-bound negative identity
    /// guard. It prints counts only and never opens a sync writer.
    @MainActor static func inspectNASHistoryReview() async throws {
        struct Probe: Decodable { let kind, rootIdentity, localIdentity, relativePath: String }
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard input.count <= 128 * 1024 else { throw KernelError.invalidInput }
        let probes = input.isEmpty ? [] : try JSONDecoder().decode([Probe].self, from: input)
        guard probes.count <= 16 else { throw KernelError.invalidInput }
        let directory = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel", isDirectory: true)
        let catalog = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(), readOnly: true)
        guard let owner = try await catalog.kernelCatalogOwner(), owner.domainID == BinDrivePaths.nasDomainIdentifier,
              let pairing = try NASServicePairingStore.load(scopeID: owner.scopeID) else { throw KernelError.notReady }
        let namespace = try PreparedNamespaceStore(directory: directory, scope: owner.scopeID, domain: owner.domainID, client: pairing.profile.clientID)
        guard let review = namespace.historicalIdentityReview else { throw KernelError.notReady }
        var held = 0, allowed = 0
        for probe in probes {
            guard let kind = ObjectKind(rawValue: probe.kind) else { throw KernelError.invalidInput }
            do {
                try review.requireUnambiguous(kind: kind, rootIdentity: probe.rootIdentity,
                    localIdentity: probe.localIdentity, relativePath: probe.relativePath)
                allowed += 1
            } catch KernelError.conflict { held += 1 }
        }
        print("{\"loaded\":true,\"entries\":\(review.count),\"held\":\(held),\"allowed\":\(allowed),\"businessMutations\":0}")
    }

    @MainActor static func kernelPairingScope() -> String? {
        struct Source: Decodable { let scope: String }
        guard let kernel = try? BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel", isDirectory: true),
              let data = try? Data(contentsOf: kernel.appendingPathComponent("rebuild-source.json")),
              let source = try? JSONDecoder().decode(Source.self, from: data), !source.scope.isEmpty else { return nil }
        return source.scope
    }

    @MainActor static func receiveNASObjectShadow() async throws {
        guard let configuration = try SharedNASConfigurationStore.loadConfiguration() else { throw NASServiceError.invalidConfiguration }
        let scope = kernelPairingScope() ?? configuration.localUploadScopeID
        guard let material = try NASServicePairingStore.load(scopeID: scope) else { throw NASServiceError.invalidConfiguration }
        let runtime = material.profile.transport == "lan" ? nil : try BinDriveTunnelRuntimeStore.load()
        let client = try material.routedClient(runtime: runtime, expectedScope: scope)
        let health = try await client.health(scopeID: scope, clientID: material.profile.clientID, expectedServiceID: material.profile.serviceID)
        guard health.capabilities.contains("object-feed-v1") else { throw KernelError.notReady }
        let url = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("object-feed-shadow.sqlite")
        let shadow = try ObjectFeedShadow(url: url, scope: scope, client: material.profile.clientID)
        let through = try await shadow.receive(client)
        print("{\"shadowWatermark\":\(through)}")
    }

    @MainActor static func diagnoseNASSyncService(scope explicitScope: String? = nil) async throws {
        guard let configuration = try SharedNASConfigurationStore.loadConfiguration() else {
            throw NASServiceError.invalidConfiguration
        }
        let scope = explicitScope ?? kernelPairingScope() ?? configuration.localUploadScopeID
        guard let material = try NASServicePairingStore.load(scopeID: scope) else {
            throw NASServiceError.invalidConfiguration
        }
        let runtime = material.profile.transport == "lan" ? nil : try BinDriveTunnelRuntimeStore.load()
        let client = try material.routedClient(runtime: runtime, expectedScope: scope)
        let health = try await client.health(scopeID: scope,
            clientID: material.profile.clientID, expectedServiceID: material.profile.serviceID)
        let result: [String: Any] = ["authenticated": true, "protocol": health.protocolVersion,
            "writeEnabled": health.writeEnabled, "capabilities": health.capabilities,
            "certificateExpiresAt": material.profile.expiresAt, "userPaused": SyncPauseState.isPaused,
            "clientID": material.profile.clientID, "transport": material.profile.transport ?? "tsnet",
            "host": material.profile.host, "port": material.profile.port, "serviceID": material.profile.serviceID]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
    }

    /// Explicit conflict decision, separate from replaying an old system
    /// version. The caller supplies exact source/destination paths; this never
    /// fabricates File Provider versions or edits its private database.
    @MainActor static func reconcileNASNamespace() async throws {
        let requests = try JSONDecoder().decode([NamespaceReconciliation].self,
            from: FileHandle.standardInput.readDataToEndOfFile())
        guard isValidNamespaceReconciliation(requests), !SyncPauseState.isPaused,
              let manager = NSFileProviderManager(for: AppModel.nasDomain) else { throw CocoaError(.validationMissingMandatoryProperty) }
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL())
        guard let rootID = try await store.rootID() else { throw CocoaError(.fileNoSuchFile) }
        let service = try SynologyNASService.makeConfigured()
        var results: [[String: Any]] = []
        func publish(_ parentIDs: Set<String>) async -> Bool {
            var complete = true
            for id in parentIDs.union([NSFileProviderItemIdentifier.workingSet.rawValue]) {
                do {
                    try await BoundedCallback.wait(seconds: 10) {
                        manager.signalEnumerator(for: id == rootID ? .rootContainer : .init(id), completionHandler: $0)
                    }
                } catch { complete = false }
            }
            return complete
        }
        for selected in requests {
            do {
                guard let item = try await store.item(id: selected.id), item.isFolder,
                      item.relativePath == selected.sourcePath || item.relativePath == selected.destinationPath,
                      let remote = try await service.itemAtExactPath(relativePath: item.relativePath),
                      remote.isFolder, remote.hasSameRemoteVersion(as: item) else { throw CocoaError(.fileReadUnknown) }
                if item.relativePath == selected.destinationPath {
                    let published = await publish([item.parentID ?? rootID])
                    results.append(["id": item.id, "state": published ? "alreadyReconciled" : "reconciledAwaitingFinder"]); continue
                }
                let parts = selected.destinationPath.split(separator: "/").map(String.init)
                let name = parts.last!
                guard name == SynologyNASService.fileStationSafeName(name),
                      try await service.itemAtExactPath(relativePath: selected.destinationPath) == nil,
                      try await store.item(relativePath: selected.destinationPath) == nil else {
                    throw CocoaError(.fileWriteFileExists)
                }
                let parentPath = parts.dropLast().joined(separator: "/")
                let parent = parentPath.isEmpty ? nil : try await store.item(relativePath: parentPath)
                guard parentPath.isEmpty || parent?.isFolder == true else { throw CocoaError(.fileNoSuchFile) }
                let parentID = parent?.id ?? rootID
                let operation: NASNamespaceOperation
                if let pending = try await store.namespaceOperation(itemID: item.id) {
                    guard pending.original.relativePath == selected.sourcePath,
                          pending.desiredName == name, pending.desiredParentID == parentID else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    operation = pending
                } else {
                    operation = NASNamespaceOperation(original: item, desiredName: name, desiredParentID: parentID,
                        baseVersion: Data("explicit-current-namespace:\(item.id):\(item.eTag ?? "")".utf8))
                }
                let resolved = try await service.executeNamespaceOperation(operation, recoveryStore: store, rootID: rootID)
                guard resolved.relativePath == selected.destinationPath,
                      let verified = try await service.itemAtExactPath(relativePath: selected.destinationPath),
                      verified.isFolder, verified.hasSameRemoteVersion(as: resolved) else { throw CocoaError(.fileWriteUnknown) }
                _ = try await store.recordRemoteChangeIDs([resolved.id])
                let published = await publish([item.parentID ?? rootID, parentID])
                results.append(["id": item.id, "state": published ? "reconciled" : "reconciledAwaitingFinder"])
            } catch {
                let failure = error as NSError
                results.append(["id": selected.id, "state": "preservedForReview",
                    "errorDomain": failure.domain, "errorCode": failure.code, "reason": failure.localizedDescription])
            }
        }
        print(String(decoding: try JSONSerialization.data(withJSONObject: ["items": results], options: [.sortedKeys]), as: UTF8.self))
    }

    @MainActor static func diagnosePendingFileProviderItems() async throws {
        guard let manager = NSFileProviderManager(for: AppModel.nasDomain) else {
            throw NSError(domain: "BinDriveCLI", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "NAS 文件域不可用"])
        }
        let reader = PendingSetReader(manager: manager, captureDiagnostics: true)
        let identifiers = try await reader.read(timeoutSeconds: 20)
        let report: [String: Any] = [
            "count": identifiers.count,
            "identifiers": identifiers.sorted(),
            "maximumSizeReached": reader.isMaximumSizeReached,
            "uploadingIdentifiers": reader.knownUploadingIdentifiers.sorted(),
            "unconfirmedUploadIdentifiers": reader.uploadConfirmationPendingIdentifiers.sorted(),
            "uploadingErrors": reader.uploadStatusDetails,
            "items": reader.itemDiagnostics
        ]
        print(String(decoding: try JSONSerialization.data(
            withJSONObject: report, options: [.sortedKeys]
        ), as: UTF8.self))
    }

    /// Ask the system to replay namespace metadata for an explicitly selected
    /// pending item. Never supply contents, alter versions or remove a domain.
    @MainActor static func retryPendingFileProviderItems() async throws {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let ids = try JSONDecoder().decode([String].self, from: input)
        guard isValidRetryBatch(ids),
              !SyncPauseState.isPaused,
              let manager = NSFileProviderManager(for: AppModel.nasDomain) else {
            throw NSError(domain: "BinDriveCLI", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "仅可重新请求1–64个已知待同步项目，不能包含根目录"])
        }
        let reader = PendingSetReader(manager: manager)
        let pending = Set(try await reader.read())
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(), readOnly: true)
        var results: [[String: Any]] = []
        for id in ids {
            guard pending.contains(id), try await store.item(id: id) != nil else {
                results.append(["id": id, "state": "notPendingOrNoIndex"])
                continue
            }
            do {
                try await BoundedCallback.wait {
                    manager.requestModification(of: [.filename, .parentItemIdentifier],
                        forItemWithIdentifier: .init(id), options: [], completionHandler: $0)
                }
                results.append(["id": id, "state": "requested"])
            } catch {
                let failure = error as NSError
                results.append(["id": id, "state": "requestFailed",
                                "errorDomain": failure.domain, "errorCode": failure.code])
            }
        }
        try await manager.signalEnumerator(for: .workingSet)
        print(String(decoding: try JSONSerialization.data(withJSONObject: ["items": results], options: [.sortedKeys]), as: UTF8.self))
    }

    /// Quick Action entry point: queue a release intent for a file in the
    /// BinDrive domain, including a file whose upload has not completed yet.
    /// The deterministic NAS ID lets this work before the item reaches
    /// `remote_items`; the normal release worker waits for upload confirmation.
    @MainActor static func queueReleaseAfterUpload(_ path: String) async throws {
        guard let manager = NSFileProviderManager(for: AppModel.nasDomain) else {
            throw NSError(domain: "BinDriveCLI", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "NAS 文件域不可用"])
        }
        let root = try await manager.boundedUserVisibleURL(for: .rootContainer)
            .resolvingSymlinksInPath().standardizedFileURL
        let selected = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard selected.path.hasPrefix(rootPrefix) else {
            throw NSError(domain: "BinDriveCLI", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "所选项目不在 BinDrive 文件域内"])
        }
        let relativePath = String(selected.path.dropFirst(rootPrefix.count))
        guard !relativePath.isEmpty else {
            throw NSError(domain: "BinDriveCLI", code: 4,
                userInfo: [NSLocalizedDescriptionKey: "不能对 BinDrive 根目录设置上传后释放"])
        }
        guard let configuration = try SharedNASConfigurationStore.loadConfiguration() else {
            throw NSError(domain: "BinDriveCLI", code: 5,
                userInfo: [NSLocalizedDescriptionKey: "NAS 配置不可用"])
        }
        let share = configuration.sharePath.hasPrefix("/")
            ? configuration.sharePath
            : "/" + configuration.sharePath
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL())
        let itemID = try await store.item(relativePath: relativePath)?.id
            ?? SynologyNASService.identifier(forRemotePath: share + "/" + relativePath)
        let intent = PendingReleaseIntent(itemID: itemID, relativePath: relativePath)
        let queuedURL = try ReleaseIntentQueue.enqueue(intent)
        let report: [String: Any] = [
            "itemID": itemID,
            "relativePath": relativePath,
            "status": "queued",
            "intentFile": queuedURL.lastPathComponent
        ]
        print(String(decoding: try JSONSerialization.data(
            withJSONObject: report, options: [.sortedKeys]
        ), as: UTF8.self))
    }

    /// Inspect only the configured share; no settings or files are modified.
    @MainActor static func auditNASRecycle() async throws {
        let service = try SynologyNASService.makeConfigured()
        let root = try await service.listChildren(of: nil)
        let candidates = root.filter { $0.name == "#recycle" && $0.isFolder }
        let report: [String: Any] = ["visibleRecycleFolder": !candidates.isEmpty,
                                     "count": candidates.count]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report), as: UTF8.self))
    }

    /// Read-only exact lookup followed by server listing; no hydration or mutation.
    @MainActor static func auditNASDirectory(_ id: String) async throws {
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(), readOnly: true)
        guard let indexed = try await store.item(id: id), indexed.isFolder else { throw CocoaError(.fileNoSuchFile) }
        let service = try SynologyNASService.makeConfigured()
        guard let remote = try await service.itemAtExactPath(relativePath: indexed.relativePath), remote.isFolder else { throw CocoaError(.fileNoSuchFile) }
        let children = try await service.listChildren(of: remote)
        print(String(decoding: try JSONEncoder().encode(children), as: UTF8.self))
    }

    @MainActor static func diagnoseNASCollision(_ id: String) async throws {
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(), readOnly: true)
        guard let indexed = try await store.item(id: id) else { throw CocoaError(.fileNoSuchFile) }
        let service = try SynologyNASService.makeConfigured()
        let start = Date()
        var result: [String: Any] = ["itemID": id]
        do {
            let current = try await service.itemAtExactPath(relativePath: indexed.relativePath)
            result["remoteExists"] = current != nil
            result["sizeMatchesIndex"] = current?.size == indexed.size
            result["versionMatchesIndex"] = current?.eTag == indexed.eTag && current?.cTag == indexed.cTag
            result["exactSeconds"] = Date().timeIntervalSince(start)
            if let current, !current.isFolder { result["remoteMD5"] = try await service.serverMD5(item: current) }
        } catch {
            let failure = error as NSError
            result["errorDomain"] = failure.domain; result["errorCode"] = failure.code
        }
        result["elapsedSeconds"] = Date().timeIntervalSince(start)
        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
    }

    /// Uses only a fresh caller-owned fixture. Never read or mutate user files
    /// to demonstrate background download or remote-update behavior.
    @MainActor static func validateCloudOnlyRemoteUpdate() async throws {
        guard let manager = NSFileProviderManager(for: AppModel.nasDomain) else { throw CocoaError(.featureUnsupported) }
        let service = try SynologyNASService.makeConfigured()
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL())
        let fixtureName = "BinDrive-Policy-Validation-" + UUID().uuidString
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(fixtureName)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: local) }
        let payload = local.appendingPathComponent("payload.txt")
        var folder: RemoteDriveItem?
        var report: [String: Any] = ["fixture": fixtureName]
        let started = ContinuousClock.now
        var stages: [[String: String]] = []
        func stage(_ name: String) {
            let elapsed = String(describing: started.duration(to: .now))
            stages.append(["phase": name, "elapsed": elapsed])
            report["phase"] = name
            NSLog("BinDrive cloud-only validation phase=%@ elapsed=%@", name, elapsed)
        }
        func cleanup() async throws {
            guard let created = folder, created.relativePath == fixtureName + ".txt" else { return }
            try await service.delete(item: created)
            guard try await service.itemAtExactPath(relativePath: created.relativePath) == nil else { throw CocoaError(.fileWriteUnknown) }
            try await store.applyRemoteDeletion(of: created)
            try await manager.signalEnumerator(for: .workingSet)
            try await manager.signalEnumerator(for: .rootContainer)
            folder = nil
        }
        func readFixture(_ url: URL, expected: Data) async throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/cat")
            process.arguments = [url.path]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while process.isRunning && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(250))
            }
            guard !process.isRunning else {
                process.terminate()
                throw URLError(.timedOut)
            }
            guard process.terminationStatus == 0,
                  output.fileHandleForReading.readDataToEndOfFile() == expected else { throw CocoaError(.fileReadCorruptFile) }
        }
        do {
            stage("create-fixture")
            let v1 = Data("BinDrive policy validation v1\n".utf8)
            try v1.write(to: payload)
            let first = try await service.upload(in: nil, name: fixtureName + ".txt", contents: payload, overwrite: false)
            folder = first
            try await store.applyRemoteCreation(first)
            try await store.setUserAvailabilityPolicy(itemIDs: [first.id], policy: .cloudOnly)
            _ = try await store.recordRemoteChangeIDs([first.id])
            try await manager.signalEnumerator(for: .rootContainer)
            try await manager.signalEnumerator(for: .workingSet)
            stage("resolve-fixture-url")
            let url = try await manager.boundedUserVisibleURL(for: .init(first.id))
            stage("initial-release")
            var initialReleaseFinished = false
            for _ in 0..<120 {
                if let progress = try await store.releaseProgress(actionID: first.id),
                   progress.total == 1, progress.completed == 1,
                   progress.failed == 0, progress.waiting == 0 {
                    initialReleaseFinished = true
                    break
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            guard initialReleaseFinished, try EvictionCompletionVerifier.isDataless(at: url) else { throw URLError(.timedOut) }
            report["initialReleaseFinished"] = true
            stage("initial-read")
            try await readFixture(url, expected: v1)
            report["initialReadMatched"] = true
            report["localBeforeRemoteUpdate"] = try EvictionCompletionVerifier.hasLocalBody(at: url)
            try await Task.sleep(for: .seconds(2))
            let v2 = Data("BinDrive policy validation v2 - remote update\n".utf8)
            try v2.write(to: payload)
            stage("remote-update")
            let second = try await service.upload(in: nil, name: fixtureName + ".txt", contents: payload, overwrite: true)
            folder = second
            try await store.applyRemoteCreation(second)
            guard try await store.item(id: second.id)?.availabilityPolicy == .cloudOnly else { throw CocoaError(.validationMissingMandatoryProperty) }
            try await manager.signalEnumerator(for: .workingSet)
            var evicted = false
            for _ in 0..<360 {
                evicted = (try? EvictionCompletionVerifier.isDataless(at: url)) == true
                if evicted { break }
                try await Task.sleep(for: .milliseconds(500))
            }
            report["evictedAfterRemoteUpdate"] = evicted
            guard evicted else { throw CocoaError(.fileReadUnknown) }
            // Observe without opening the body: eager refresh must not return.
            try await Task.sleep(for: .seconds(5))
            let beforeRead = try await store.recentTransfers(direction: .download, limit: 200)
                .filter { $0.relativePath == first.relativePath }
            report["downloadsBeforeExplicitSecondRead"] = beforeRead.count
            guard beforeRead.count == 1, try EvictionCompletionVerifier.isDataless(at: url) else { throw CocoaError(.fileReadUnknown) }
            stage("explicit-second-read")
            try await readFixture(url, expected: v2)
            report["explicitReadMatchedRemoteUpdate"] = true
            stage("cleanup")
            try await cleanup()
            report["fixtureRemoved"] = true
            report["success"] = true
        } catch {
            report["success"] = false
            report["error"] = error.localizedDescription
            do { try await cleanup(); report["fixtureRemoved"] = true }
            catch { report["cleanupError"] = error.localizedDescription }
        }
        report["stages"] = stages
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
    }

    @MainActor static func runValidation(_ arguments: [String]) async throws {
        let startedAt = Date()
        let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL())
        guard let item = try await store.item(relativePath: arguments[1]), !item.isFolder,
              let manager = NSFileProviderManager(for: AppModel.nasDomain) else {
            throw NSError(domain: "BinDriveCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "请选择单个验收文件；目录策略可能包含子项例外"])
        }
        let identifier = NSFileProviderItemIdentifier(item.id)
        let url = try await manager.boundedUserVisibleURL(for: identifier)
        var report: [String: Any] = ["relativePath": item.relativePath, "userVisibleURL": url.path,
            "previousPolicy": item.availabilityPolicy.rawValue, "fileCount": 1]
        if arguments[0] == "--get-nas-availability-for-validation" {
            print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
            return
        }
        let policy: AvailabilityPolicy?
        if arguments[0] == "--set-nas-availability-for-validation" {
            guard let parsed = AvailabilityPolicy(rawValue: arguments[2]) else {
                throw NSError(domain: "BinDriveCLI", code: 2)
            }
            policy = parsed
            try await store.setUserAvailabilityPolicy(itemIDs: [item.id], policy: parsed)
            _ = try await store.recordRemoteChangeIDs([item.id])
            try await manager.signalEnumerator(for: .workingSet)
            report["requestedPolicy"] = parsed.rawValue
        } else { policy = nil }
        if policy == nil { try await BoundedCallback.wait { manager.requestDownloadForItem(withIdentifier: identifier, completionHandler: $0) } }
        var local = false
        var converged = false
        for _ in 0..<120 {
            // Exercise the persistent action worker used by Finder. The
            // validation helper must not race it with its own eviction.
            local = try EvictionCompletionVerifier.hasLocalBody(at: url)
            converged = policy == .cloudOnly ? try EvictionCompletionVerifier.isDataless(at: url) : local
            if converged { break }
            try await Task.sleep(for: .seconds(1))
        }
        report["stateConverged"] = converged
        report["materializedFileCount"] = local ? 1 : 0
        report["datalessFileCount"] = local ? 0 : 1
        report["unavailableFileCount"] = 0
        report["success"] = converged
        report["elapsedSeconds"] = Date().timeIntervalSince(startedAt)
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
    }
}


extension AppCLI {
    struct DiscoveryMigrationSelection: Decodable {
        let sourceManifestPath, sourceManifestSHA256, discoverySnapshotPath, indexSHA256: String
    }
    struct DiscoveryMigrationManifest: Decodable {
        struct File: Decodable { let sha256: String }
        let scope: String
        let initialDirectoryDiscoveryCursor: Int64
        let files: [String: File]
    }
    struct DiscoveryMigrationCursors: Decodable {
        let sourceNASObjectsSHA256: String
        let initialDirectoryDiscoveryCursor: Int64
    }

    static func discoveryFileHash(_ url: URL) throws -> String {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw KernelError.unsafeDatabase }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var before = stat(), after = stat(), named = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
              before.st_uid == geteuid(), before.st_mode & 0o077 == 0 else { throw KernelError.unsafeDatabase }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1_048_576), !data.isEmpty { hash.update(data: data) }
        guard fstat(fd, &after) == 0, lstat(url.path, &named) == 0, before.st_dev == after.st_dev,
              before.st_ino == after.st_ino, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              named.st_dev == before.st_dev, named.st_ino == before.st_ino else { throw KernelError.conflict }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func discoverySnapshotCheckpoint(_ url: URL, scope: String) throws -> Int64 {
        let wal = url.path + "-wal"
        if let attrs = try? FileManager.default.attributesOfItem(atPath: wal),
           (attrs[.size] as? NSNumber)?.int64Value != 0 { throw KernelError.conflict }
        var pointer: OpaquePointer?
        guard sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db = pointer else { if let pointer { sqlite3_close(pointer) }; throw KernelError.unsafeDatabase }
        defer { sqlite3_close(db) }
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT scope,(SELECT COALESCE(MAX(sequence),0) FROM events) FROM identity WHERE slot=1", -1, &query, nil) == SQLITE_OK,
              let statement = query else { throw KernelError.schemaMismatch }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0),
              String(cString: value) == scope else { throw KernelError.wrongScope }
        let cursor = sqlite3_column_int64(statement, 1)
        guard cursor >= 0, sqlite3_step(statement) == SQLITE_DONE else { throw KernelError.schemaMismatch }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: wal),
           (attrs[.size] as? NSNumber)?.int64Value != 0 { throw KernelError.conflict }
        return cursor
    }

    /// The installer must stop/join old writers and preserve verified backups
    /// before invoking this paused, explicitly selected migration.
    @MainActor static func migrateNASDiscoveryLedger() async throws {
        guard SyncPauseState.isPaused else { throw KernelError.inFlight }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard data.count <= 8192 else { throw KernelError.invalidInput }
        let selected = try JSONDecoder().decode(DiscoveryMigrationSelection.self, from: data)
        let manifestURL = URL(fileURLWithPath: selected.sourceManifestPath).standardizedFileURL
        let snapshotURL = URL(fileURLWithPath: selected.discoverySnapshotPath).standardizedFileURL
        guard try discoveryFileHash(manifestURL) == selected.sourceManifestSHA256 else { throw KernelError.conflict }
        let manifestData = try Data(contentsOf: manifestURL)
        guard SHA256.hash(data: manifestData).map({ String(format: "%02x", $0) }).joined() == selected.sourceManifestSHA256 else { throw KernelError.conflict }
        let manifest = try JSONDecoder().decode(DiscoveryMigrationManifest.self, from: manifestData)
        guard let discoverySHA = manifest.files["discovery.sqlite"]?.sha256,
              let objectsSHA = manifest.files["objects.sqlite"]?.sha256,
              try discoveryFileHash(snapshotURL) == discoverySHA,
              try discoverySnapshotCheckpoint(snapshotURL, scope: manifest.scope) == manifest.initialDirectoryDiscoveryCursor,
              try discoveryFileHash(snapshotURL) == discoverySHA else { throw KernelError.conflict }
        let permit = try SyncWriterFence.production().acquire(.kernel)
        defer { withExtendedLifetime(permit) {} }
        let catalog = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(), readOnly: true)
        guard let owner = try await catalog.kernelCatalogOwner(), owner.scopeID == manifest.scope,
              let pairing = try NASServicePairingStore.load(scopeID: owner.scopeID) else { throw KernelError.wrongScope }
        let directory = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel")
        let namespace = try PreparedNamespaceStore(directory: directory, scope: owner.scopeID, domain: owner.domainID, client: pairing.profile.clientID)
        let cursors = try JSONDecoder().decode(DiscoveryMigrationCursors.self, from: Data(contentsOf: directory.appendingPathComponent("rebuild-cursors.json")))
        guard cursors.sourceNASObjectsSHA256 == objectsSHA, cursors.initialDirectoryDiscoveryCursor == manifest.initialDirectoryDiscoveryCursor else { throw KernelError.conflict }
        let indexURL = directory.appendingPathComponent("namespace-identity-index.sqlite")
        guard try discoveryFileHash(indexURL) == selected.indexSHA256 else { throw KernelError.conflict }
        _ = try PreparedNamespaceIdentityIndex(url: indexURL, sourceSHA256: namespace.sourceSHA256, scope: owner.scopeID, epoch: namespace.epoch)
        let domains = try await NSFileProviderManager.domains()
        guard let domain = domains.first(where: { $0.identifier.rawValue == owner.domainID }),
              let backing = domain.backingStoreIdentity, !backing.isEmpty else { throw KernelError.notReady }
        try await NASKernelSession.requireCurrentRebuild(catalog: catalog, scopeID: owner.scopeID, backingStoreIdentity: backing)
        guard SyncPauseState.isPaused else { throw KernelError.inFlight }
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: owner.scopeID, domainID: owner.domainID, migrateV10: true)
        guard await ledger.ledgerID == owner.ledgerID else { throw KernelError.wrongScope }
        try await ledger.initializeDiscoveryCursor(clientID: pairing.profile.clientID, sequence: manifest.initialDirectoryDiscoveryCursor, sourceDigest: discoverySHA)
        print("{\"schemaVersion\":\(SyncKernelStore.currentSchemaVersion),\"sameLedger\":true,\"discoveryCursor\":\(manifest.initialDirectoryDiscoveryCursor),\"queueReset\":false,\"rootReimportRepeated\":false}")
    }

    /// Inspect ownership and unresolved mutations while the caller holds the
    /// exclusive quiescence fence. A successful read never changes the ledger.
    static func provisionalMigrationPreflight(url: URL, owner: KernelCatalogOwner) throws -> Int {
        var before = stat(), after = stat()
        guard lstat(url.path, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == geteuid(), before.st_nlink == 1, before.st_mode & 0o077 == 0 else { throw KernelError.unsafeDatabase }
        var pointer: OpaquePointer?
        guard sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db = pointer else { if let pointer { sqlite3_close(pointer) }; throw KernelError.unsafeDatabase }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        var versionQuery: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &versionQuery, nil) == SQLITE_OK,
              let versionQuery else { throw KernelError.schemaMismatch }
        defer { sqlite3_finalize(versionQuery) }
        guard sqlite3_step(versionQuery) == SQLITE_ROW else { throw KernelError.schemaMismatch }
        let version = Int(sqlite3_column_int(versionQuery, 0))
        guard (11...SyncKernelStore.currentSchemaVersion).contains(version) else { throw KernelError.schemaMismatch }
        var query: OpaquePointer?
        let sql = "SELECT (SELECT ledger_id FROM adapter_identity WHERE slot=1),(SELECT scope FROM kernel_identity WHERE slot=1),(SELECT domain FROM kernel_identity WHERE slot=1),(SELECT COUNT(*) FROM operations WHERE state IN ('leased','sent','uncertain','checking'))"
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else { throw KernelError.schemaMismatch }
        defer { sqlite3_finalize(query) }
        guard sqlite3_step(query) == SQLITE_ROW,
              let ledger = sqlite3_column_text(query, 0), let scope = sqlite3_column_text(query, 1),
              let domain = sqlite3_column_text(query, 2),
              String(cString: ledger) == owner.ledgerID, String(cString: scope) == owner.scopeID,
              String(cString: domain) == owner.domainID else { throw KernelError.wrongScope }
        guard sqlite3_column_int64(query, 3) == 0 else { throw KernelError.inFlight }
        guard sqlite3_step(query) == SQLITE_DONE,
              lstat(url.path, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_birthtimespec.tv_sec == after.st_birthtimespec.tv_sec,
              before.st_birthtimespec.tv_nsec == after.st_birthtimespec.tv_nsec,
              after.st_mode & S_IFMT == S_IFREG, after.st_uid == geteuid(), after.st_mode & 0o077 == 0,
              after.st_nlink == 1 else { throw KernelError.conflict }
        return version
    }

    /// The installer must first stop/join the old binary and enter quiescing.
    /// The held exclusive fence covers preflight, migration and verification.
    @MainActor static func migrateNASProvisionalLedger() async throws {
        guard SyncPauseState.isPaused else { throw KernelError.inFlight }
        let permit = try SyncWriterFence.production().acquireQuiescent()
        defer { withExtendedLifetime(permit) {} }
        guard SyncPauseState.isPaused else { throw KernelError.inFlight }
        let catalog = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(), readOnly: true)
        guard let owner = try await catalog.kernelCatalogOwner(), owner.domainID == BinDrivePaths.nasDomainIdentifier else { throw KernelError.wrongScope }
        let domainID = owner.domainID
        let backing = try await provisionalDomainQuery.request(key: domainID, maximumForCaller: 1, seconds: 5) { completion in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if let error { completion(nil, error); return }
                guard let identity = domains.first(where: { $0.identifier.rawValue == domainID })?.backingStoreIdentity,
                      !identity.isEmpty else { completion(nil, KernelError.notReady); return }
                completion(identity, nil)
            }
        }
        try await NASKernelSession.requireCurrentRebuild(catalog: catalog, scopeID: owner.scopeID, backingStoreIdentity: backing)
        let url = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel/kernel.sqlite")
        let prior = try provisionalMigrationPreflight(url: url, owner: owner)
        guard SyncPauseState.isPaused else { throw KernelError.inFlight }
        let ledger = try SyncKernelStore(url: url, scopeID: owner.scopeID, domainID: owner.domainID, migrateV11: true)
        guard await ledger.ledgerID == owner.ledgerID,
              try provisionalMigrationPreflight(url: url, owner: owner) == SyncKernelStore.currentSchemaVersion else { throw KernelError.wrongScope }
        print("{\"previousSchemaVersion\":\(prior),\"schemaVersion\":\(SyncKernelStore.currentSchemaVersion),\"sameLedger\":true,\"queueReset\":false,\"rootReimportRepeated\":false}")
    }

    /// This entry point does not initialize a catalog, clear a queue, or remove
    /// a domain. The coordinator must first publish a complete frozen archive
    /// and atomically activate the prepared catalog and its epoch marker.
    @MainActor static func migrateNASNativeIdentityLedger() async throws {
        guard SyncPauseState.isPaused else { throw KernelError.inFlight }
        let permit = try SyncWriterFence.production().acquire(.kernel)
        defer { withExtendedLifetime(permit) {} }
        let catalog = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(), readOnly: true)
        guard let owner = try await catalog.kernelCatalogOwner() else { throw KernelError.wrongScope }
        let directory = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel")
        let ledger = try SyncKernelStore(url: directory.appendingPathComponent("kernel.sqlite"), scopeID: owner.scopeID, domainID: owner.domainID, migrateV9: true)
        guard await ledger.ledgerID == owner.ledgerID else { throw KernelError.wrongScope }
        // Reuse the durable recognition proof only while the original local
        // inode and current path still match it. This does not reimport Finder.
        let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: Data(contentsOf: directory.appendingPathComponent("reimport-epoch.json")))
        let plan = try RebuildImportPlan(url: directory.appendingPathComponent("reconciliation.sqlite"), scope: owner.scopeID,
            rootIdentity: marker.rootIdentity, sourceSHA256: marker.reconciliationSHA256)
        let domains = try await NSFileProviderManager.domains()
        guard let domain = domains.first(where: { $0.identifier.rawValue == owner.domainID }),
              let manager = NSFileProviderManager(for: domain) else { throw KernelError.notReady }
        let root = try await manager.boundedUserVisibleURL(for: .rootContainer)
        guard try await NASNativeIdentityInventory.verifiedRootIdentity(root: root, domainID: owner.domainID) == marker.rootIdentity else { throw KernelError.wrongScope }
        var cursor = "", bound = 0, skipped = 0
        while true {
            let rows = try await catalog.claimedRebuildItems(afterID: cursor)
            if rows.isEmpty { break }
            for item in rows {
                guard let prior = try await plan.entry(path: item.relativePath)?.local else { skipped += 1; continue }
                let now = LocalInventory.inspect(root: root, relativePath: item.fileProviderRelativePath)
                guard now.status == "present", now.rootIdentity == marker.rootIdentity, now.identity == prior.identity,
                      now.kind == prior.kind, let identity = now.identity else { skipped += 1; continue }
                try await ledger.bindNativeIdentity(.init(rootIdentity: marker.rootIdentity, localIdentity: identity, nativeID: item.id)); bound += 1
            }
            cursor = rows.last!.id
        }
        print("{\"schemaVersion\":\(SyncKernelStore.currentSchemaVersion),\"sameLedger\":true,\"boundRecognizedItems\":\(bound),\"skippedChangedItems\":\(skipped),\"queueReset\":false,\"rootReimportRepeated\":false}")
    }

    @MainActor static func rebuildNASDomain(begin: Bool) async throws {
        let domains = try await NSFileProviderManager.domains()
        guard let domain = domains.first(where: { $0.identifier.rawValue == BinDrivePaths.nasDomainIdentifier }),
              let identity = domain.backingStoreIdentity, !identity.isEmpty,
              let manager = NSFileProviderManager(for: domain) else { throw KernelError.notReady }
        if !begin {
            let result: [String:Any] = ["domain": domain.identifier.rawValue,
                "backingStoreIdentity": identity.base64EncodedString(), "paused": SyncPauseState.isPaused,
                "businessMutations": 0]
            print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
            return
        }
        struct Selection: Decodable { let epoch: String }
        struct Source: Decodable {
            let scope, domain, epoch, rootIdentity, sourceNamespaceSHA256, sourceReconciliationSHA256: String
            let preserveResidencyRequired: Bool
        }
        struct Cutover: Decodable {
            let epoch, scope, domain, rootIdentity, archiveManifestSHA256: String
            let oldWritersJoined, oldQueuesArchived, newCatalogActivated, recoveryArchivePrepared: Bool
        }
        struct Request: Codable { let epoch, previousBackingStoreIdentity, phase: String }
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard input.count <= 4096, SyncPauseState.isPaused else { throw KernelError.notReady }
        let selected = try JSONDecoder().decode(Selection.self, from: input)
        let kernel = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel")
        let source = try JSONDecoder().decode(Source.self, from: Data(contentsOf: kernel.appendingPathComponent("rebuild-source.json")))
        let marker = try JSONDecoder().decode(RebuildImportEpoch.self, from: Data(contentsOf: kernel.appendingPathComponent("reimport-epoch.json")))
        let cutover = try JSONDecoder().decode(Cutover.self, from: Data(contentsOf: kernel.appendingPathComponent("cutover.json")))
        let catalog = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(), readOnly: true)
        let context = try await catalog.rebuildCatalogContext()
        let owner = try await catalog.kernelCatalogOwner()
        let fence = try SyncWriterFence.production().state()
        guard source.preserveResidencyRequired, selected.epoch == source.epoch, marker.epoch == source.epoch,
              marker.scope == source.scope, marker.domain == source.domain, source.domain == domain.identifier.rawValue,
              marker.rootIdentity == source.rootIdentity, marker.namespaceSHA256 == source.sourceNamespaceSHA256,
              marker.reconciliationSHA256 == source.sourceReconciliationSHA256,
              context?.epoch == source.epoch, context?.sourceSHA256 == source.sourceReconciliationSHA256,
              owner?.scopeID == source.scope, owner?.domainID == source.domain,
              cutover.epoch == source.epoch, cutover.scope == source.scope, cutover.domain == source.domain,
              cutover.rootIdentity == source.rootIdentity, cutover.oldWritersJoined, cutover.oldQueuesArchived,
              cutover.newCatalogActivated, cutover.recoveryArchivePrepared,
              marker.recoveryArchiveSHA256 == cutover.archiveManifestSHA256,
              marker.recoveryListSHA256 != nil, fence.mode == .quiescing else { throw KernelError.notReady }
        func hash(_ name: String) throws -> String {
            let file = try FileHandle(forReadingFrom: kernel.appendingPathComponent(name))
            defer { try? file.close() }
            var sha = SHA256()
            while let data = try file.read(upToCount: 1_048_576), !data.isEmpty { sha.update(data: data) }
            return sha.finalize().map { String(format: "%02x", $0) }.joined()
        }
        guard try hash("namespace.sqlite") == source.sourceNamespaceSHA256,
              try hash("reconciliation.sqlite") == source.sourceReconciliationSHA256,
              try hash("retired-state-manifest.json") == cutover.archiveManifestSHA256 else { throw KernelError.conflict }
        guard try hash("RecoveryReview/items.jsonl") == marker.recoveryListSHA256,
              FileManager.default.fileExists(atPath: kernel.appendingPathComponent("rebuild-recovery.sqlite").path) else { throw KernelError.notReady }
        let userRoot = try await manager.getUserVisibleURL(for: .rootContainer)
        let access = userRoot.startAccessingSecurityScopedResource()
        defer { if access { userRoot.stopAccessingSecurityScopedResource() } }
        let actualRoot = try LocalUploadSnapshotter.metadata(root: userRoot, relativePath: "")
        guard actualRoot.kind == .directory, !actualRoot.isDataless,
              actualRoot.identity == source.rootIdentity else { throw KernelError.conflict }
        let requestURL = kernel.appendingPathComponent("reimport-request.json")
        if identity.base64EncodedString() != marker.previousBackingStoreIdentity {
            try marker.validate(epoch: source.epoch, scope: source.scope, domain: source.domain,
                rootIdentity: source.rootIdentity, namespaceSHA256: source.sourceNamespaceSHA256,
                reconciliationSHA256: source.sourceReconciliationSHA256, backingStoreIdentity: identity)
            guard let request = try? JSONDecoder().decode(Request.self, from: Data(contentsOf: requestURL)),
                  request.epoch == source.epoch, request.previousBackingStoreIdentity == marker.previousBackingStoreIdentity else { throw KernelError.conflict }
            print("{\"reimportInitiated\":true,\"backingStoreChanged\":true,\"requestReplayed\":false,\"allItemsSynced\":false}")
            return
        }
        guard marker.phase == "reimportRequested", marker.currentBackingStoreIdentity == nil,
              !FileManager.default.fileExists(atPath: requestURL.path) else { throw KernelError.inFlight }
        // Durable one-shot intent before invoking Apple. An ambiguous crash
        // never causes a second root reset; the coordinator inspects identity.
        let request = Request(epoch: source.epoch, previousBackingStoreIdentity: marker.previousBackingStoreIdentity, phase: "requesting")
        try JSONEncoder().encode(request).write(to: requestURL, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: requestURL)
        try handle.synchronize(); try handle.close()
        try SyncFileDurability.synchronizeDirectory(kernel)
        try await manager.reimportItems(below: .rootContainer)
        let accepted = Request(epoch: request.epoch, previousBackingStoreIdentity: request.previousBackingStoreIdentity, phase: "accepted")
        try JSONEncoder().encode(accepted).write(to: requestURL, options: .atomic)
        let acceptedHandle = try FileHandle(forWritingTo: requestURL)
        try acceptedHandle.synchronize(); try acceptedHandle.close()
        try SyncFileDurability.synchronizeDirectory(kernel)
        print("{\"reimportInitiated\":true,\"allItemsSynced\":false}")
    }
}
