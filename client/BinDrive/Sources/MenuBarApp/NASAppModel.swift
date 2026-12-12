import AppKit
import CFNetwork
@preconcurrency import FileProvider
import Foundation
import Observation
import OSLog
import BinDriveAuth
import BinDriveCore
import BinDriveSyncKernel

extension NSFileProviderDomain: @retroactive @unchecked Sendable {}

/// The server presented a leaf certificate whose SHA-256 differs from the
/// pinned one. Surfaced on the NAS tab so the user can confirm a routine
/// rotation (TOFU re-trust) instead of staring at "NAS 暂时不可用".
struct NASCertificateTrustChange: Equatable {
    let endpoint: URL
    let configuredFingerprint: String
    let presentedFingerprint: String

    static func needsInspection(after error: Error) -> Bool {
        let failure = error as NSError
        guard failure.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorCancelled, NSURLErrorSecureConnectionFailed,
                NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
                NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid]
            .contains(failure.code)
    }
}

@MainActor
@Observable
final class AppModel {
    // Keep the request and its subsequent URL resolution together until the
    // system actually replies; a timed-out waiter does not cancel either.
    static let pinnedRepairRequests = OutstandingSystemRequestCoordinator<URL>(maximumPending: 2)
    var phase: SyncPhase = .development
    var nasDomainEnabled = false
    var isNASConnectionReady: Bool { nasDomainEnabled && transportReady }
    var nasConnectionMessage = "正在连接 NAS"
    var nasRootItemCount = 0
    var currentTransfers: [TransferRecord] = []
    var nasDownloadTransfers: [TransferRecord] = []
    var nasUploadTransfers: [TransferRecord] = []
    var nasNamespaceActivities: [NamespaceActivityRecord] = []
    var nasDownloadBytesPerSecond: Int64 = 0
    var nasUploadBytesPerSecond: Int64 = 0
    var hasRecentTransferFailure = false
    @ObservationIgnored var lastResidencyRepairAt = Date.distantPast
    @ObservationIgnored var residencyRepairOffset = 0

    /// Background kernel lanes that stopped progressing. Listed separately
    /// from transfer failures because no local body is waiting on them.
    var kernelLaneIssue: String?
    var telemetryErrors: [String: String] = [:]
    @ObservationIgnored var telemetryErrorTimes: [String: Date] = [:]
    static let logger = Logger(subsystem: "com.workbuddy.bindrive", category: "Telemetry")

    func reportTelemetryFailure(_ error: Error, source: String) {
        telemetryErrors[source] = error.localizedDescription
        let now = Date()
        if now.timeIntervalSince(telemetryErrorTimes[source] ?? .distantPast) >= 60 {
            Self.logger.error("\(source, privacy: .public): \(error.localizedDescription, privacy: .public)")
            telemetryErrorTimes[source] = now
        }
    }

    func clearTelemetryFailure(source: String) {
        telemetryErrors.removeValue(forKey: source)
        telemetryErrorTimes.removeValue(forKey: source)
    }
    var syncFolderOpenError: String?
    var tunnelConnectionMessage = "正在启动应用内连接"
    var tunnelAuthorizationURL: URL?
    /// 外网访问（自建 tsnet 隧道）开关。老用户默认延续开启（本机已有组网状态），
    /// 新用户默认关闭——避免首次使用第一天就被要求额外配置外网访问。
    var isRemoteAccessEnabled = false
    /// NAS 的远程组网地址（host:port），供首次配置引导与外网访问状态卡展示与修改
    var tunnelTarget = ""

    nonisolated static let remoteAccessEnabledDefaultsKey = "BinDrive.NAS.remoteAccessEnabled"
    /// 上次成功接入的同步根（sharePath），用于检测同步范围变更并触发重建。
    nonisolated static let syncedSharePathDefaultsKey = "BinDrive.NAS.syncedSharePath"
    /// File Provider hands back the location of unsynced edits when a domain
    /// is removed. Keep it across restarts until the user has recovered them.
    nonisolated static let preservedDirtyDataPathDefaultsKey = "BinDrive.NAS.preservedDirtyDataPath"

    /// 纯判定核心：显式存过值用存储值；否则按本机是否已有组网状态迁移。
    nonisolated static func resolveRemoteAccessEnabled(stored: Bool?, priorStateExists: Bool) -> Bool {
        stored ?? priorStateExists
    }

    nonisolated static func priorTunnelStateExists(fileManager: FileManager = .default) -> Bool {
        let candidates = [
            try? BinDrivePaths.remoteTunnelRuntimeURL(fileManager: fileManager),
            try? BinDrivePaths.remoteTunnelTargetURL(fileManager: fileManager),
        ]
        return candidates.contains { url in
            url.map { fileManager.fileExists(atPath: $0.path) } ?? false
        }
    }

    static func resolveRemoteAccessEnabled(
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> Bool {
        resolveRemoteAccessEnabled(
            stored: defaults.object(forKey: remoteAccessEnabledDefaultsKey) as? Bool,
            priorStateExists: priorTunnelStateExists(fileManager: fileManager)
        )
    }

    /// 引导卡输入的 NAS 组网地址规整：去掉空白，要求 host:port 形态。
    nonisolated static func normalizedTunnelTarget(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.lastIndex(of: ":"),
              colon > trimmed.startIndex, colon < trimmed.index(before: trimmed.endIndex),
              !trimmed.contains(" "), !trimmed.contains("/")
        else { return nil }
        return trimmed
    }
    var preservedLegacyDataPath: String? = UserDefaults.standard.string(
        forKey: AppModel.preservedDirtyDataPathDefaultsKey
    )
    var cloudOnlyBaselineReady = false
    var placeholderIndexMessage = "正在准备本地目录索引"
    var overallDownloadProgress: PinnedDownloadProgress?
    var pendingTransferSummary: PendingTransferSummary?
    var cachedBacklog: LocalUploadBacklog.Summary?
    var lastBacklogRead = Date.distantPast
    var systemPendingCount: Int?
    var systemPendingCountIsLimited = false
    var systemTransferInProgress = false
    @ObservationIgnored var systemPendingIdentifiers: Set<String>?
    @ObservationIgnored var systemUploadPendingIdentifiers: Set<String>?
    var systemUploadStatusDetails: [String: String] = [:]
    var systemPendingObservedAt: Date?
    @ObservationIgnored var systemSyncTelemetryTask: Task<Void, Never>?
    @ObservationIgnored var systemDownloadProgress: Progress?
    @ObservationIgnored var systemUploadProgress: Progress?
    @ObservationIgnored var localUploadRuntime: NASLocalUploadRuntime?
    @ObservationIgnored let telemetryWake = AvailabilityWakeSignal()
    @ObservationIgnored var isMenuPopoverOpen = false

    func setMenuPopoverOpen(_ open: Bool) {
        isMenuPopoverOpen = open
        if open { telemetryWake.signal() }
    }

    var dashboardActivities: [NASDashboardActivity] {
        (nasDownloadTransfers + nasUploadTransfers).map(NASDashboardActivity.transfer)
            + nasNamespaceActivities.map(NASDashboardActivity.namespace)
    }

    var visibleDashboardActivities: [NASDashboardActivity] {
        Array(dashboardActivities.sorted {
            let lhsRank = $0.status == .active ? 0 : ($0.isIssue ? 1 : 2)
            let rhsRank = $1.status == .active ? 0 : ($1.isIssue ? 1 : 2)
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            return $0.updatedAt > $1.updatedAt
        }.prefix(30))
    }

    var hasActiveFileChanges: Bool {
        nasNamespaceActivities.contains { $0.status == .active && $0.kind != .releaseSpace }
    }

    var hasFileChangesNeedingAttention: Bool {
        nasNamespaceActivities.contains { $0.kind != .releaseSpace && $0.status == .failed && !$0.isWaitingForRetry && !$0.isHeldForReview
            && Date().timeIntervalSince($0.updatedAt) < 15 * 60 }
    }

    var hasActivitiesWaitingForRetry: Bool {
        let cutoff = Date().addingTimeInterval(-15 * 60)
        return currentTransfers.contains { $0.isWaitingForRetry && $0.updatedAt >= cutoff }
            || nasNamespaceActivities.contains { $0.isWaitingForRetry && $0.updatedAt >= cutoff }
    }

    var dashboardSystemUploadPendingCount: Int? {
        guard dashboardSystemPendingCount != nil else { return nil }
        return systemUploadPendingIdentifiers?.count
    }

    /// Must stay comfortably above the 60s event-driven idle fallback interval
    /// in `startSystemSyncTelemetry` so quiet background checks never flip the
    /// menu bar icon into `.checking`.
    static let systemPendingFreshnessInterval: TimeInterval = 180

    var dashboardSystemPendingCount: Int? {
        systemPendingObservedAt.map { Date().timeIntervalSince($0) < Self.systemPendingFreshnessInterval } == true ? systemPendingCount : nil
    }

    var finderUploadErrors: [String: String] {
        dashboardSystemPendingCount == nil ? [:] : systemUploadStatusDetails
    }

    var dashboardSyncStatus: DashboardSyncStatus {
        DashboardSyncStatus.resolve(
            connected: nasDomainEnabled && transportReady, paused: isPaused,
            failed: !finderUploadErrors.isEmpty || phase == .error || hasRecentTransferFailure || hasFileChangesNeedingAttention || kernelLaneIssue != nil
                || telemetryErrors["本地上传控制层"] != nil,
            transferring: currentTransfers.contains { $0.status == .active },
            maintaining: nasIndexBuildInProgress || nasManifestImportInProgress || keepDownloadedDiscoveryInProgress
                || nasNamespaceActivities.contains { $0.kind == .releaseSpace && $0.status == .active },
            pendingCount: dashboardSystemPendingCount,
            pendingCountIsLimited: systemPendingCountIsLimited,
            changingFiles: hasActiveFileChanges || (systemTransferInProgress && (dashboardSystemPendingCount ?? 0) > 0),
            waitingForRetry: hasActivitiesWaitingForRetry,
            failureReason: syncIssueText)
    }

    /// Rendered under the metric grid so "同步需处理" always carries its reason.
    var syncIssueText: String? {
        if let failure = currentTransfers.first(where: { $0.requiresAttention && $0.errorMessage != nil }) {
            return (failure.relativePath as NSString).lastPathComponent + " · " + (failure.errorMessage ?? "")
        }
        if let first = finderUploadErrors.values.min() {
            return "Finder 有 \(finderUploadErrors.count) 项待处理 · " + first
        }
        return kernelLaneIssue ?? telemetryErrors["本地上传控制层"]
    }

    var nasIndexedItemCount: Int?
    var nasIndexedTotalBytes: Int64?
    var nasVolumeSpace: SynologyVolumeSpace?
    var isRetryingSync = false

    var nasConnectionStatus: String {
        nasConnectionMessage.components(separatedBy: " · ").first ?? nasConnectionMessage
    }
    var nasConnectionLocation: String {
        let location = nasConnectionMessage.components(separatedBy: " · ").dropFirst().joined(separator: " · ")
        return location.isEmpty ? "NAS 文件" : location
    }

    /// 页头胶囊里的极简链路标签（点击展开外网访问与链路详情 Popover）。
    var linkCapsuleTitle: String {
        guard hasStoredNASConfiguration else { return "未配置" }
        if !isNASConnectionReady {
            return nasConnectionMessage.contains("正在连接") ? "连接中" : "未连接"
        }
        if isRemoteAccessEnabled {
            let head = tunnelConnectionMessage.components(separatedBy: " · ").first ?? ""
            if ["IPv6 直连", "IPv4 直连", "UDP 中继", "TCP 中继", "等待设备授权"].contains(head) {
                return head
            }
        }
        if nasConnectionMessage.contains("局域网") { return "局域网直连" }
        return "NAS 已连接"
    }

    var localDownloadedFileCount = 0
    var localDownloadedBytes: Int64 = 0
    var developerSigningReady = AppModel.hasRequiredSigningEntitlements()
    var stableDistributionSigningReady = AppModel.hasStableDistributionSigning()
    /// A complete stored NAS configuration (plist entry + keychain password)
    /// exists. Drives the first-run onboarding card on the NAS tab.
    var hasStoredNASConfiguration = AppModel.storedNASConfigurationIsComplete()
    /// Non-nil while the server presents a certificate that does not match the
    /// pinned fingerprint; the NAS tab shows a re-trust card until resolved.
    var nasCertificateChange: NASCertificateTrustChange?
    var nasNeedsOTP = false

    var isPaused = SyncPauseState.isPaused {
        didSet { phase = isPaused ? .paused : .development }
    }
    var isLicenseBlocked = SyncPauseState.isLicensePaused

    func togglePause() {
        guard !isLicenseBlocked else { return }
        setSyncPaused(!SyncPauseState.isUserPaused)
    }

    /// Applies a pause bit written by another process (the agent CLI used by the
    /// local update script). Mirrors `setSyncPaused` but reads the stored value
    /// instead of toggling, so the domain pause and runtime state stay in sync.
    func applyExternalSyncPause() {
        let paused = SyncPauseState.isUserPaused
        let wasEffectivelyPaused = isPaused
        isPaused = SyncPauseState.isPaused
        isLicenseBlocked = SyncPauseState.isLicensePaused
        guard wasEffectivelyPaused != isPaused else { return }
        updateDomainPause(isPaused, reason: paused ? "用户已暂停 BinDrive 同步" : nil)
    }

    /// 显式设置用户暂停态（页签功能开关也走这里）。授权暂停是独立原因，
    /// 用户无法用播放按钮绕过；授权恢复后仍尊重用户原来的暂停选择。
    func setSyncPaused(_ paused: Bool) {
        guard paused != SyncPauseState.isUserPaused else { return }
        let wasEffectivelyPaused = SyncPauseState.isPaused
        SyncPauseState.setPaused(paused)
        isPaused = SyncPauseState.isPaused
        guard wasEffectivelyPaused != isPaused else { return }
        updateDomainPause(isPaused, reason: paused ? "用户已暂停 BinDrive 同步" : nil)
    }

    func setLicenseAccessAllowed(_ allowed: Bool) {
        let wasEffectivelyPaused = SyncPauseState.isPaused
        // The UI receives the already-evaluated state from LicenseModel. Keep
        // the shared reason in sync without changing the user's own pause bit.
        SyncPauseState.applyLicenseAccess(allowed)
        isLicenseBlocked = !allowed
        isPaused = SyncPauseState.isPaused
        guard wasEffectivelyPaused != isPaused else { return }
        updateDomainPause(isPaused, reason: allowed ? nil : "BinDrive 试用或授权已到期")
    }

    func updateDomainPause(_ paused: Bool, reason: String?) {
        localUploadRuntime?.setPaused(paused)
        Task { [weak self] in
            guard let self, let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
            do {
                // Pausing transfer workers must not disconnect the Finder
                // domain. Finder can keep treating the root as an ordinary
                // folder after a temporary disconnect/reconnect, dropping all
                // status decorations until Finder itself is relaunched.
                // Native write/fetch callbacks already enforce SyncPauseState;
                // cached directory enumeration remains available while paused.
                if !paused {
                    try await Self.reconnectDomain(Self.nasDomain)
                    if SyncPauseState.legacyExclusionDeleteHold {
                        // Legacy access failures were incorrectly classified as
                        // excluded. Retry them only while the incident delete
                        // guard is active; current permission failures stay held.
                        try await BoundedCallback.wait {
                            manager.signalErrorResolved(NSError(domain: NSFileProviderErrorDomain,
                                code: NSFileProviderError.excludedFromSync.rawValue), completionHandler: $0)
                        }
                    }
                    try await manager.signalEnumerator(for: .workingSet)
                    try await manager.signalEnumerator(for: .rootContainer)
                }
                self.telemetryErrors.removeValue(forKey: "同步暂停")
            } catch {
                self.reportTelemetryFailure(error, source: "同步暂停")
            }
        }
    }

    var tunnelHelperProcess: Process?
    var tunnelLaunchTask: Task<Void, Never>?
    var tunnelMonitorTask: Task<Void, Never>?
    var tunnelRestartTask: Task<Void, Never>?
    var nasConfigurationTask: Task<Void, Never>?
    var telemetryTask: Task<Void, Never>?
    var localPresenceTask: Task<Void, Never>?
    var localPresenceOffset = 0
    var materializedTelemetryTask: Task<Void, Never>?
    var materializedPollTask: Task<Void, Never>?
    var materializedUpdates: AsyncStream<Void>.Continuation?
    var materializedNotificationObserver: NSObjectProtocol?
    var nasManifestRefreshTask: Task<Void, Never>?
    var clientIndexDiscoveryTask: Task<Void, Never>?
    var availabilityActionTask: Task<Void, Never>?
    var keepDownloadActionTask: Task<Void, Never>?
    var pinnedFileRepairTasks: [Task<Void, Never>] = []
    var materializedSnapshotReady = false
    var remoteRecoveryTask: Task<Void, Never>?
    var transportReady = false
    var nasHealthTask: Task<Void, Never>?
    var legacyNamespaceReplayTask: Task<Void, Never>?
    var recoveryCopyMessage = "尚无本版本记录的恢复副本"
    var availabilityActionMessage: String?
    /// Completion note kept visible briefly so a finished release action with
    /// permanent failures is not erased two seconds later by the empty-queue
    /// branch of the action loop.
    var releaseCompletionNote: (text: String, until: Date)?
    var keepDownloadedDiscoveryTask: Task<Void, Never>?
    var keepDownloadedDiscoveryInProgress = false
    var nasIndexBuildInProgress = false
    var nasManifestImportInProgress = false
    var isQuitting = false
    var tunnelRecovery = RemoteTunnelRecoveryPolicy()

    static let nasDomain = NSFileProviderDomain(
        identifier: NSFileProviderDomainIdentifier(BinDrivePaths.nasDomainIdentifier),
        displayName: "BinDrive"
    )
    static let legacyNASDomain = NSFileProviderDomain(
        identifier: NSFileProviderDomainIdentifier("bindrive-nas"),
        displayName: "BinDrive"
    )

    init() {
        // Unit-test hosts must remain side-effect free. Starting a second tsnet
        // instance here contends with the installed App for the fixed loopback
        // ports and can leave the test runner waiting for its host forever.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        let cliArguments = Array(CommandLine.arguments.dropFirst())
        #if APP_STORE
        // The Mac App Store target exposes no website updater or agent CLI.
        guard cliArguments.isEmpty else {
            fputs("此版本不支持命令行参数\n", stderr)
            exit(2)
        }
        #else
        guard AppCLI.isValid(cliArguments) else {
            fputs("未知参数或参数数量错误；使用 --help 查看可用命令\n", stderr)
            exit(2)
        }
        if cliArguments.first == "--diagnose-menu-bar-layout" {
            do {
                let path = try BinDrivePaths.startupReadinessURL().deletingLastPathComponent()
                    .appendingPathComponent("menu-bar-layout.json")
                let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
                let report = try decoder.decode(MenuBarLayoutReport.self, from: Data(contentsOf: path))
                let windows = MenuBarWindowBridge.windows()
                let health = report.liveHealth(windows: windows, screens: BinDriveLaunchPolicy.activeDisplayBounds())
                let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
                var output = try JSONSerialization.jsonObject(with: encoder.encode(report)) as! [String: Any]
                output["liveHealth"] = try JSONSerialization.jsonObject(with: encoder.encode(health))
                output["boundaryReady"] = health.boundaryReady
                output["policySatisfied"] = health.policySatisfied
                print(String(decoding: try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]), as: UTF8.self))
                exit(0)
            } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
        }
        if cliArguments.first == "--help" || cliArguments.first == "--validate-cli-contract" {
            print(AppCLI.argumentCounts.keys.sorted().joined(separator: "\n"))
            exit(0)
        }
        if cliArguments.first == "--get-nas-availability-for-validation" || cliArguments.first == "--validate-nas-download-progress" || cliArguments.first == "--set-nas-availability-for-validation" {
            Task {
                do { try await AppCLI.runValidation(cliArguments); exit(0) }
                catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--validate-cloud-only-remote-update" {
            Task {
                do { try await AppCLI.validateCloudOnlyRemoteUpdate(); exit(0) }
                catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--audit-nas-recycle" {
            Task {
                do { try await AppCLI.auditNASRecycle(); exit(0) }
                catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--audit-nas-directory" {
            Task {
                do { try await AppCLI.auditNASDirectory(cliArguments[1]); exit(0) }
                catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--diagnose-nas-collision" {
            Task {
                do { try await AppCLI.diagnoseNASCollision(cliArguments[1]); exit(0) }
                catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--queue-release-after-upload" {
            Task {
                do { try await AppCLI.queueReleaseAfterUpload(cliArguments[1]); exit(0) }
                catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--inspect-nas-native-identities" {
            Task { @MainActor in
                do { try await AppCLI.inspectNASNativeIdentities(); exit(0) }
                catch {
                    let failure = error as NSError
                    fputs("原生身份读取失败（\(failure.domain)/\(failure.code)），未改变队列。\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--republish-nas-cloud-baseline-badges" {
            Task { @MainActor in
                do { try await AppCLI.republishNASCloudBaselineBadges(); exit(0) }
                catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--receive-committed-nas-deletion" || cliArguments.first == "--keep-held-nas-directory" {
            let keep = cliArguments.first == "--keep-held-nas-directory"
            Task { @MainActor in
                do { try await AppCLI.receiveCommittedNASDeletion(keepDirectory: keep); exit(0) }
                catch { fputs("接收删除回执失败（\(error)）。\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--request-nas-directory-enumeration" {
            Task { @MainActor in
                do { try await AppCLI.requestNASDirectoryEnumeration(); exit(0) }
                catch {
                    let failure = error as NSError
                    fputs("目录枚举请求失败（\(failure.domain)/\(failure.code)）。\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--inspect-nas-history-review" {
            Task { @MainActor in
                do { try await AppCLI.inspectNASHistoryReview(); exit(0) }
                catch {
                    let failure = error as NSError
                    fputs("历史身份保护检查失败（\(failure.domain)/\(failure.code)）；保留暂停状态。\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--update-nas-server-pin" {
            Task { @MainActor in
                do {
                    guard cliArguments.count == 2 else { throw NASServiceError.invalidConfiguration }
                    try await AppCLI.updateNASServerPin(path: cliArguments[1]); exit(0)
                } catch {
                    let failure = error as NSError
                    fputs("更新服务端证书钉失败（\(failure.domain)/\(failure.code)）\(failure.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--retarget-nas-sync-endpoint" {
            Task { @MainActor in
                do {
                    guard cliArguments.count == 5, let port = Int(cliArguments[2]) else { throw NASServiceError.invalidConfiguration }
                    try await AppCLI.retargetNASSyncEndpoint(host: cliArguments[1], port: port,
                        serverName: cliArguments[3], transport: cliArguments[4])
                    exit(0)
                } catch {
                    let failure = error as NSError
                    fputs("重定向配对端点失败（\(failure.domain)/\(failure.code)）\(failure.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--receive-nas-object-shadow" {
            Task { @MainActor in
                do { try await AppCLI.receiveNASObjectShadow(); exit(0) }
                catch { fputs("影子索引接收未完成：\(error)\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--apply-nas-directory-refresh", cliArguments.count == 2 {
            Task { @MainActor in
                do { try await AppCLI.applyDirectoryRefresh(cliArguments[1]); exit(0) }
                catch { fputs("Directory refresh failed: \(error)\n", stderr); exit(1) }
            }
            return
        }
        if ["--prepare-nas-baselines", "--prepare-nas-baseline-batch", "--prepare-nas-online-baseline-batch", "--observe-nas-baseline-file", "--observe-nas-baseline-batch"].contains(cliArguments.first) {
            Task { @MainActor in
                do {
                    let observeBatch = cliArguments.first == "--observe-nas-baseline-batch"
                    let observeOnly = observeBatch || cliArguments.first == "--observe-nas-baseline-file"
                    let online = cliArguments.first == "--prepare-nas-online-baseline-batch"
                    try await AppCLI.prepareNASBaselines(batched: observeOnly || online || cliArguments.first == "--prepare-nas-baseline-batch",
                                                        observeOnly: observeOnly, observeBatch: observeBatch, online: online)
                    exit(0)
                }
                catch {
                    fputs("基线准备未完成：\(String(describing: error))\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--pin-nas-root-volume" {
            Task { @MainActor in
                do {
                    guard let volume = UUID(uuidString: cliArguments[1]) else { throw KernelError.invalidInput }
                    try await AppCLI.pinNASRootVolume(volume)
                    exit(0)
                } catch {
                    let failure = error as NSError
                    fputs("文件域根卷核验失败（\(failure.domain)/\(failure.code)）\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--diagnose-kernel-open" {
            Task { @MainActor in
                do { try await AppCLI.diagnoseKernelOpen(); exit(0) }
                catch {
                    let failure = error as NSError
                    fputs("内核诊断失败（\(failure.domain)/\(failure.code)）\(failure.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--reclaim-committed-captures" {
            let mode = cliArguments.dropFirst().first ?? "dry-run"
            Task { @MainActor in
                do { try await AppCLI.reclaimCommittedCaptures(mode: mode); exit(0) }
                catch {
                    let failure = error as NSError
                    fputs("清理已提交捕获失败（\(failure.domain)/\(failure.code)）\(failure.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--compact-databases" {
            let mode = cliArguments.dropFirst().first ?? "dry-run"
            Task { @MainActor in
                do { try await AppCLI.compactDatabases(mode: mode); exit(0) }
                catch {
                    let failure = error as NSError
                    fputs("数据库压缩整理失败（\(failure.domain)/\(failure.code)）\(failure.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--add-nas-domain" {
            Task { @MainActor in
                do { try await AppCLI.addNASDomain(); exit(0) }
                catch {
                    let failure = error as NSError
                    fputs("添加文件域失败（\(failure.domain)/\(failure.code)）\(failure.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--remove-nas-domain-preserving-data" {
            Task { @MainActor in
                do { try await AppCLI.removeNASDomainPreservingData(); exit(0) }
                catch {
                    let failure = error as NSError
                    fputs("移除文件域失败（\(failure.domain)/\(failure.code)）\(failure.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--pair-nas-sync-service" || cliArguments.first == "--replace-nas-sync-pairing" || cliArguments.first == "--diagnose-nas-sync-service" {
            let installing = cliArguments.first == "--pair-nas-sync-service" || cliArguments.first == "--replace-nas-sync-pairing"
            let replacing = cliArguments.first == "--replace-nas-sync-pairing"
            Task { @MainActor in
                do {
                    if installing { try await AppCLI.pairNASSyncService(replace: replacing) }
                    else { try await AppCLI.diagnoseNASSyncService() }
                    exit(0)
                } catch {
                    let failure = error as NSError
                    fputs("同步服务配对或检查失败（\(failure.domain)/\(failure.code)），原队列保持。\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--migrate-nas-native-identity-ledger" {
            Task { @MainActor in
                do { try await AppCLI.migrateNASNativeIdentityLedger(); exit(0) }
                catch { fputs("本地身份账本升级未完成，保持暂停并保留原队列。\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--migrate-nas-discovery-ledger" {
            Task { @MainActor in
                do { try await AppCLI.migrateNASDiscoveryLedger(); exit(0) }
                catch { fputs("目录发现账本升级未完成，保持暂停并保留原队列。\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--migrate-nas-provisional-ledger" {
            Task { @MainActor in
                do { try await AppCLI.migrateNASProvisionalLedger(); exit(0) }
                catch {
                    let failure = error as NSError
                    fputs("统一交接账本升级未完成（\(failure.domain)/\(failure.code)），保持暂停。\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--inspect-nas-rebuild-domain" || cliArguments.first == "--begin-nas-rebuild-reimport" {
            Task { @MainActor in
                do {
                    try await AppCLI.rebuildNASDomain(begin: cliArguments.first == "--begin-nas-rebuild-reimport")
                    exit(0)
                } catch {
                    let failure = error as NSError
                    fputs("重导入检查或请求未完成（\(failure.domain)/\(failure.code)）；保留切换记录，不自动重置域。\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if cliArguments.first == "--diagnose-file-provider-pending" {
            Task {
                do { try await AppCLI.diagnosePendingFileProviderItems(); exit(0) }
                catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--retry-file-provider-pending" {
            Task {
                do { try await AppCLI.retryPendingFileProviderItems(); exit(0) }
                catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--reconcile-nas-namespace" {
            Task {
                do { try await AppCLI.reconcileNASNamespace(); exit(0) }
                catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
            }
            return
        }
        if cliArguments.first == "--preserve-nas-conflict-copies" {
            Task {
                do { try await AppCLI.preserveNASConflictCopies(); exit(0) }
                catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
            }
            return
        }
        // 菜单栏验收进程不启动 NAS 网络服务，避免抢占正式实例的监听端口。
        if CommandLine.arguments.contains("--arrange-menu-bar-once")
            || CommandLine.arguments.contains("--menu-bar-smoke-test")
            || CommandLine.arguments.contains("--menu-bar-gesture-probe") {
            return
        }
        if CommandLine.arguments.contains("--configure-nas-from-stdin") {
            configureNASFromStandardInput()
            return
        }
        if CommandLine.arguments.contains("--validate-file-provider-roots") {
            Task { await validateFileProviderRootFromCLI() }
            return
        }
        if CommandLine.arguments.contains("--disconnect-for-update")
            || CommandLine.arguments.contains("--reconnect-after-update") {
            let disconnect = CommandLine.arguments.contains("--disconnect-for-update")
            Task {
                do {
                    guard let manager = NSFileProviderManager(for: Self.nasDomain) else {
                        throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.providerNotFound.rawValue)
                    }
                    if disconnect {
                        try await manager.disconnect(reason: "正在安装 BinDrive 更新", options: .temporary)
                    } else {
                        try await Self.reconnectDomain(Self.nasDomain)
                    }
                    print(disconnect ? "DISCONNECTED_FOR_UPDATE" : "RECONNECTED_AFTER_UPDATE")
                    exit(EXIT_SUCCESS)
                } catch {
                    fputs("更新连接状态失败：\(error.localizedDescription)\n", stderr)
                    exit(EXIT_FAILURE)
                }
            }
            return
        }
        if CommandLine.arguments.contains("--list-visible-file-provider-domains") {
            Task { await listVisibleFileProviderDomains() }
            return
        }
        if CommandLine.arguments.contains("--reset-nas-cloud-only-baseline") {
            Task { await resetNASCloudOnlyBaselineFromCLI() }
            return
        }
        if ["--agent-status", "--agent-nas-dashboard", "--agent-set-feature", "--agent-set-remote-access",
            "--agent-set-remote-target", "--agent-custom-search",
            "--agent-set-sync-paused"].contains(cliArguments.first) {
            Task {
                let code = await AgentInterface.run(cliArguments)
                exit(code)
            }
            return
        }
        #endif
        isRemoteAccessEnabled = Self.resolveRemoteAccessEnabled()
        tunnelTarget = (try? String(contentsOf: BinDrivePaths.remoteTunnelTargetURL(), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isRemoteAccessEnabled {
            startTunnelHelper()
        } else {
            tunnelConnectionMessage = "外网访问已关闭"
        }
        nasConfigurationTask = Task { [weak self] in
            await self?.configureNASWithRetry()
        }
        startTelemetry()
        startSystemSyncTelemetry()
        startMaterializedTelemetry()
    }

    var menuBarStatus: MenuBarSyncStatus {
        MenuBarSyncStatus.resolve(transfers: currentTransfers,
            connected: nasDomainEnabled && transportReady, paused: isPaused,
            maintaining: nasIndexBuildInProgress || nasManifestImportInProgress || keepDownloadedDiscoveryInProgress,
            failed: !finderUploadErrors.isEmpty || phase == .error || hasRecentTransferFailure || hasFileChangesNeedingAttention || kernelLaneIssue != nil,
            changingFiles: hasActiveFileChanges || (systemTransferInProgress && (dashboardSystemPendingCount ?? 0) > 0),
            waitingForRetry: hasActivitiesWaitingForRetry,
            pendingCount: dashboardSystemPendingCount, pendingCountIsLimited: systemPendingCountIsLimited)
    }
    var menuBarSymbol: String {
        // 从未配置过 NAS 时用中性「添加」图标，避免新用户第一眼看到报错样式的 ×。
        hasStoredNASConfiguration ? menuBarStatus.symbol : "externaldrive.badge.plus"
    }
    var menuBarAccessibilityStatus: String {
        hasStoredNASConfiguration ? menuBarStatus.label : "BinDrive 尚未连接 NAS，点按开始配置"
    }

    var localDownloadedMessage: String {
        guard materializedSnapshotReady || localDownloadedFileCount > 0 else { return "本地已下载：统计中…" }
        let bytes = ByteCountFormatter.string(
            fromByteCount: localDownloadedBytes,
            countStyle: .file
        )
        return "本地已下载：\(localDownloadedFileCount.formatted()) 个文件 · \(bytes)"
    }

    var hasActiveFileTransfer: Bool {
        if case .transferring = menuBarStatus { return true }
        return false
    }

    func openNASFolder() {
        syncFolderOpenError = nil
        guard let manager = NSFileProviderManager(for: Self.nasDomain) else {
            syncFolderOpenError = "NAS File Provider 尚未就绪"
            return
        }
        Task {
            do {
                let url = try await manager.boundedUserVisibleURL(for: .rootContainer)
                guard url.startAccessingSecurityScopedResource() else {
                    throw NASAppError.securityScopeDenied
                }
                NSWorkspace.shared.activateFileViewerSelecting([url])
                try? await Task.sleep(for: .seconds(2))
                url.stopAccessingSecurityScopedResource()
            } catch {
                syncFolderOpenError = "无法打开 NAS 文件夹：\(error.localizedDescription)"
            }
        }
    }

    /// 清除面板展示用的已结束传输与文件活动记录；进行中的传输不受影响。
    func clearFinishedActivityHistory() {
        Task {
            guard let store = try? await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(
                domainIdentifier: BinDrivePaths.nasDomainIdentifier
            )) else { return }
            try? await store.clearFinishedActivityHistory()
            nasDownloadTransfers.removeAll { $0.status != .active }
            nasUploadTransfers.removeAll { $0.status != .active }
            nasNamespaceActivities.removeAll { $0.status != .active }
        }
    }

    /// 主动向系统释放传输限流、清理陈旧传输报错，并重新拉起最近失败的按需下载。
    func retryAllSyncIssues() {
        guard !isPaused, !isRetryingSync,
              let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        isRetryingSync = true
        Task { [weak self] in
            defer { self?.isRetryingSync = false }
            let now = Date()
            var failedDownloadPaths: [String] = []
            if let store = try? await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(
                domainIdentifier: BinDrivePaths.nasDomainIdentifier
            )) {
                _ = try? await store.reconcileRecoveredTransportPresentation(before: now)
                failedDownloadPaths = (try? await store.retireFailedDownloadsForManualRetry(before: now, limit: 20)) ?? []
                if let current = try? await store.transfersForFileProviderBadges(includeCompleted: false) {
                    self?.currentTransfers = current
                    self?.hasRecentTransferFailure = current.contains { $0.requiresAttention }
                }
            }
            BinDriveDarwinSignal.post(.availabilityChanged)

            // 并发且短超时通知系统解除限流，避免 fileproviderd 繁忙时把按钮卡死 45–90 秒。
            let codes: [NSFileProviderError.Code] = [.serverUnreachable, .notAuthenticated, .cannotSynchronize]
            await withTaskGroup(of: Void.self) { group in
                for code in codes {
                    group.addTask {
                        guard !SyncPauseState.isPaused else { return }
                        let error = NSError(domain: NSFileProviderErrorDomain, code: code.rawValue)
                        try? await BoundedCallback.wait(seconds: 4) {
                            manager.signalErrorResolved(error, completionHandler: $0)
                        }
                    }
                }
            }
            guard !SyncPauseState.isPaused else { return }

            // 对失败的按需下载主动重新请求系统下载，而不是只发不会重下按需文件的 signalErrorResolved。
            if !failedDownloadPaths.isEmpty,
               let root = try? await BoundedValueCallback<URL>.wait(seconds: 4, start: { completion in
                   manager.getUserVisibleURL(for: .rootContainer, completionHandler: completion)
               }) {
                let paths = failedDownloadPaths
                try? await LocalFileWork.run {
                    let accessed = root.startAccessingSecurityScopedResource()
                    defer { if accessed { root.stopAccessingSecurityScopedResource() } }
                    for relativePath in paths {
                        let target = root.appending(path: relativePath, directoryHint: .notDirectory)
                        if FileManager.default.fileExists(atPath: target.path) {
                            try? FileManager.default.startDownloadingUbiquitousItem(at: target)
                        }
                    }
                }
            }
            manager.signalEnumerator(for: .workingSet, completionHandler: { _ in })
            manager.signalEnumerator(for: .rootContainer, completionHandler: { _ in })
        }
    }

    func revealTransferInFinder(_ item: TransferRecord) {
        guard let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        Task {
            guard let root = try? await manager.boundedUserVisibleURL(for: .rootContainer),
                  root.startAccessingSecurityScopedResource() else { return }
            let target = root.appending(path: item.relativePath, directoryHint: .notDirectory)
            NSWorkspace.shared.activateFileViewerSelecting([target])
            try? await Task.sleep(for: .seconds(2))
            root.stopAccessingSecurityScopedResource()
        }
    }

    func revealNamespaceActivityInFinder(_ item: NamespaceActivityRecord) {
        guard let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        Task {
            guard let root = try? await manager.boundedUserVisibleURL(for: .rootContainer),
                  root.startAccessingSecurityScopedResource() else { return }
            let relativePath: String
            if item.kind == .delete {
                relativePath = item.relativePath.split(separator: "/").dropLast().joined(separator: "/")
            } else {
                relativePath = item.relativePath
            }
            if relativePath.isEmpty {
                NSWorkspace.shared.open(root)
            } else {
                let target = root.appending(
                    path: relativePath,
                    directoryHint: item.kind == .delete ? .isDirectory : .notDirectory
                )
                NSWorkspace.shared.activateFileViewerSelecting([target])
            }
            try? await Task.sleep(for: .seconds(2))
            root.stopAccessingSecurityScopedResource()
        }
    }

    func openTunnelAuthorization() {
        if let tunnelAuthorizationURL { NSWorkspace.shared.open(tunnelAuthorizationURL) }
    }

    func openDiagnosticsFolder() {
        guard let directory = try? BinDrivePaths.diagnosticsDirectoryURL() else { return }
        NSWorkspace.shared.open(directory)
    }

    func quit() {
        NSApplication.shared.terminate(nil)
    }

    func prepareForTermination() async {
        guard !isQuitting else { return }
        isQuitting = true
        tunnelLaunchTask?.cancel()
        tunnelMonitorTask?.cancel()
        tunnelRestartTask?.cancel()
        nasConfigurationTask?.cancel()
        telemetryTask?.cancel()
        systemSyncTelemetryTask?.cancel()
        localPresenceTask?.cancel()
        materializedTelemetryTask?.cancel()
        materializedPollTask?.cancel()
        materializedUpdates?.finish()
        if let materializedNotificationObserver {
            NotificationCenter.default.removeObserver(materializedNotificationObserver)
        }
        nasManifestRefreshTask?.cancel()
        clientIndexDiscoveryTask?.cancel()
        keepDownloadedDiscoveryTask?.cancel()
        availabilityActionTask?.cancel()
        keepDownloadActionTask?.cancel()
        pinnedFileRepairTasks.forEach { $0.cancel() }
        remoteRecoveryTask?.cancel()
        nasHealthTask?.cancel()
        legacyNamespaceReplayTask?.cancel()
        if let runtime = localUploadRuntime { await runtime.stop() }
        localUploadRuntime = nil
        tunnelHelperProcess?.terminate()
    }

    func configureNASWithRetry() async {
        var delay: TimeInterval = 1
        while !Task.isCancelled {
            if await configureNAS() { return }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(delay * 2, 15)
        }
    }

    /// A fresh service owns its own namespace. DSM's historical share may
    /// still point at a failed disk, so it cannot be a startup dependency or
    /// a source of metadata for this connection.
    func configureFreshNASService(store: MetadataStore, service: SynologyNASService) async throws -> Bool {
        struct Source: Decodable {
            let freshRemoteNamespace: Bool?
            let scope, domain, rootID: String
        }
        let kernel = try BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("Kernel")
        let sourceURL = kernel.appendingPathComponent("rebuild-source.json")
        guard FileManager.default.fileExists(atPath: sourceURL.path) else { return false }
        let source = try JSONDecoder().decode(Source.self, from: Data(contentsOf: sourceURL))
        guard source.freshRemoteNamespace == true else { return false }
        guard source.scope == service.newFileScopeID, source.domain == BinDrivePaths.nasDomainIdentifier,
              let owner = try await store.kernelCatalogOwner(), owner.scopeID == source.scope,
              owner.domainID == source.domain, try await store.rootID() == source.rootID,
              let material = try NASServicePairingStore.load(scopeID: source.scope) else { throw KernelError.wrongScope }
        _ = try PreparedNamespaceStore(directory: kernel, scope: source.scope,
            domain: source.domain, client: material.profile.clientID)
        let runtime = material.profile.transport == "lan" ? nil : try BinDriveTunnelRuntimeStore.load()
        let client = try material.routedClient(runtime: runtime, expectedScope: source.scope)
        let health = try await client.health(scopeID: source.scope,
            clientID: material.profile.clientID, expectedServiceID: material.profile.serviceID)
        guard health.writeEnabled || SyncPauseState.isPaused else { throw NASServiceError.retry }
        try await ensureNASDomainRegistered()
        NASRequestGate.open()
        nasNeedsOTP = false
        nasCertificateChange = nil
        nasDomainEnabled = true
        cloudOnlyBaselineReady = true
        transportReady = true
        nasConnectionMessage = "新盘同步服务已连接"
        placeholderIndexMessage = "正在使用新盘的本地目录索引"
        SyncPauseState.setConfigurationChanging(false)
        isPaused = SyncPauseState.isPaused
        startLocalUploadRuntime(store: store, service: service)
        // Fresh namespaces still need the local availability workers. They
        // consume Finder pin/release intents; kernel ownership fences off
        // legacy FileStation recovery inside startAvailabilityActions.
        startAvailabilityActions(store: store, service: service)
        startTransferHistoryPrune(store: store)
        localUploadRuntime?.setPaused(isPaused)
        return true
    }

    func configureNAS() async -> Bool {
        do {
            let storedConfiguration = try SharedNASConfigurationStore.loadConfiguration()
            let service = try SynologyNASService.makeConfigured()
            hasStoredNASConfiguration = true
            let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(
                domainIdentifier: BinDrivePaths.nasDomainIdentifier
            ))
            if try await configureFreshNASService(store: store, service: service) { return true }
            if localUploadRuntime == nil, !SyncPauseState.isPaused, let storedConfiguration {
                let previousState = try? Data(contentsOf: BinDrivePaths.localUploadDirectoryURL().appendingPathComponent("runtime-state.json"))
                let rootID = try await store.rootID()
                let catalogShare = try await store.remoteRootPath()
                if LocalUploadBootstrapIdentity.permitsOfflineStart(state: previousState,
                    scopeID: service.newFileScopeID, catalogRootID: rootID,
                    catalogShare: catalogShare, configuredShare: storedConfiguration.sharePath) {
                    startLocalUploadRuntime(store: store, service: service)
                    startTransferHistoryPrune(store: store)
                }
            }
            let endpoint = try await service.verifyConnection()
            // A confirmed connection outranks any gate left over from a restart
            // that was interrupted by a crash or a power loss.
            NASRequestGate.open()
            nasNeedsOTP = false
            // The pinned certificate matched — any earlier rotation notice is stale.
            nasCertificateChange = nil
            let bootstrap = try await service.bootstrapItems()
            try await rebuildSyncRootIfNeeded(
                sharePath: storedConfiguration?.sharePath ?? "",
                store: store
            )
            if let configuredShare = storedConfiguration?.sharePath, !configuredShare.isEmpty {
                try await store.setRemoteRootPath(configuredShare)
            }
            // Builds before this one moved subtrees without refreshing the
            // path-derived versions of descendant folders, which left any later
            // rename/move/delete of those folders failing its preflight forever.
            let repairedFolderVersions = (try? await store.repairFolderVersionStamps()) ?? []
            if try await store.rootID() == nil {
                try await store.beginRefresh(copyCurrentSnapshot: false)
                try await store.ingestIntoStaging(bootstrap)
                _ = try await store.commitRefresh(
                    deltaLink: URL(string: "bindrive-nas://snapshot/\(Date().timeIntervalSince1970)")!,
                    rootID: SynologyNASService.rootID,
                    changedItems: bootstrap
                )
            }
            try await establishCloudOnlyBaselineIfNeeded(store: store)
            try await ensureNASDomainRegistered()
            if !repairedFolderVersions.isEmpty {
                _ = try? await store.recordRemoteChangeIDs(repairedFolderVersions)
                if let manager = NSFileProviderManager(for: Self.nasDomain) {
                    try? await manager.signalEnumerator(for: .workingSet)
                }
                NSLog("BinDrive NAS recovery: refreshed %ld stale folder versions", repairedFolderVersions.count)
            }
            nasRootItemCount = max(bootstrap.count - 1, 0)
            nasDomainEnabled = true
            cloudOnlyBaselineReady = true
            let sharePath = storedConfiguration?.sharePath ?? ""
            nasConnectionMessage = endpoint.host == storedConfiguration?.localBaseURL.host
                ? "局域网已连接 · \(sharePath)"
                : "公网已连接 · \(sharePath)"
            startNASHealthMonitoring(store: store, service: service)
            startLocalUploadRuntime(store: store, service: service)
            await importPublishedNASManifest(service: service, store: store)
            _ = try await store.reconcileRecursiveAvailabilityPolicies()
            let presentationChanged = try await store.ensureFileProviderPresentationRevision(11)
            if presentationChanged {
                await republishMaterializedFileProviderItems(store: store)
            }
            if try await store.ensureFileProviderPresentationRevision(12) {
                await republishMaterializedFileProviderItems(store: store, foldersOnly: true)
            }
            // The imported index and working-set changes already describe
            // current metadata. Signalling every materialized directory here
            // flooded fileproviderd with tens of thousands of updates on each
            // reconnect and blocked Finder's first-open directory view.
            await refreshIncompletePinnedContentPolicies(store: store)
            await refreshCloudOnlyDownloadPolicy(store: store)
            await refreshPinnedBadgeMigration(store: store)
            startKeepDownloadedDiscovery(service: service, store: store)
            startNASManifestRefresh(service: service, store: store)
            startClientIndexDiscovery(service: service, store: store)
            SyncPauseState.setConfigurationChanging(false)
            isPaused = SyncPauseState.isPaused
            localUploadRuntime?.setPaused(isPaused)
            return true
        } catch SynologyNASError.missingCredential {
            SyncPauseState.setConfigurationChanging(false)
            isPaused = SyncPauseState.isPaused
            hasStoredNASConfiguration = false
            nasConnectionMessage = "尚未配置 NAS 凭据"
            return true
        } catch {
            nasDomainEnabled = false
            placeholderIndexMessage = "已保留本地目录索引"
            if let change = await Self.detectCertificateChange() {
                nasCertificateChange = change
                nasConnectionMessage = "NAS 证书已变更，请核对指纹后重新信任"
                return true
            }
            if case SynologyNASError.otpRequired = error {
                nasNeedsOTP = true
                nasConnectionMessage = "NAS 需要两步验证，请点连接设置重新输入验证码"
                return true // Wait for user authorization instead of hammering DSM with password retries.
            } else if let urlError = error as? URLError, urlError.code == .timedOut {
                nasConnectionMessage = "NAS 响应超时，后台自动重试"
            } else {
                nasConnectionMessage = "NAS 暂时不可用，后台自动重试"
            }
            return false
        }
    }

    /// 同步根（sharePath）变化后，所有条目 ID 随路径派生而失效：移除 FP 域
    /// （保留未同步的本地改动）、清空按旧根派生的本地状态并重建。首次运行只
    /// 记录基线，不触发重建。
    func rebuildSyncRootIfNeeded(sharePath: String, store: MetadataStore) async throws {
        let baseline = UserDefaults.standard.string(forKey: Self.syncedSharePathDefaultsKey)
        guard baseline != sharePath else { return }
        if baseline != nil, try await store.rootID() != nil {
            NSLog("BinDrive sync root changed from %@ to %@, rebuilding local view", baseline ?? "(none)", sharePath)
            if await Self.domainIsRegistered(Self.nasDomain) {
                let preserved = try await Self.removeDomainPreservingDirtyData(Self.nasDomain)
                recordPreservedDirtyData(preserved)
            }
            try await store.resetForSyncRootChange()
            materializedSnapshotReady = false
            localDownloadedFileCount = 0
            localDownloadedBytes = 0
            overallDownloadProgress = nil
            pendingTransferSummary = nil
            try await Self.addDomain(Self.nasDomain)
        }
        UserDefaults.standard.set(sharePath, forKey: Self.syncedSharePathDefaultsKey)
    }

    func recordPreservedDirtyData(_ url: URL?) {
        guard let url else { return }
        preservedLegacyDataPath = url.path
        UserDefaults.standard.set(url.path, forKey: Self.preservedDirtyDataPathDefaultsKey)
    }

    func openPreservedDirtyData() {
        guard let preservedLegacyDataPath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: preservedLegacyDataPath))
    }

    /// Probes the configured endpoints for the presented certificate. Returns
    /// a trust-change description only when TLS works but the leaf fingerprint
    /// no longer matches the stored pin — the rotation signature.
    static func detectCertificateChange() async -> NASCertificateTrustChange? {
        guard let configuration = try? SharedNASConfigurationStore.loadConfiguration() else { return nil }
        let runtimeEndpoint = (try? BinDriveTunnelRuntimeStore.load())?.remoteBaseURL
        var endpoints: [URL] = []
        for endpoint in [runtimeEndpoint, configuration.remoteBaseURL, configuration.localBaseURL].compactMap({ $0 })
            where !endpoints.contains(endpoint) {
            endpoints.append(endpoint)
        }
        guard !endpoints.isEmpty,
              let probe = await SynologyNASService.probeServerCertificate(endpoints: endpoints),
              probe.leafSHA256 != configuration.pinnedCertificateSHA256 else { return nil }
        return NASCertificateTrustChange(
            endpoint: probe.endpoint,
            configuredFingerprint: configuration.pinnedCertificateSHA256,
            presentedFingerprint: probe.leafSHA256
        )
    }

    /// User confirmed the rotated certificate on the NAS tab: persist the new
    /// pin and reconnect.
    func trustChangedCertificate() {
        guard let change = nasCertificateChange else { return }
        do {
            guard let configuration = try SharedNASConfigurationStore.loadConfiguration(),
                  configuration.pinnedCertificateSHA256 == change.configuredFingerprint else {
                nasCertificateChange = nil
                nasConnectionMessage = "连接配置已变化，请重新核对证书"
                return
            }
            try SharedNASConfigurationStore.saveConfiguration(
                configuration.withPin(change.presentedFingerprint)
            )
            nasCertificateChange = nil
            reloadNASConfiguration()
        } catch {
            nasConnectionMessage = "证书信任保存失败：\(error.localizedDescription)"
        }
    }

    /// Re-reads configuration and restarts the connect loop. Called after
    /// onboarding saves a new configuration or the user re-trusts a pin.
    func reloadNASConfiguration() {
        hasStoredNASConfiguration = Self.storedNASConfigurationIsComplete()
        nasCertificateChange = nil
        nasConfigurationTask?.cancel()
        lastPublishedNASIndexDate = nil
        nasIndexBuildInProgress = false
        // These workers capture the previous NAS service and sync root. They
        // must not keep acting on it after an account/share change.
        nasManifestRefreshTask?.cancel(); nasManifestRefreshTask = nil
        clientIndexDiscoveryTask?.cancel(); clientIndexDiscoveryTask = nil
        keepDownloadedDiscoveryTask?.cancel(); keepDownloadedDiscoveryTask = nil
        availabilityActionTask?.cancel(); availabilityActionTask = nil
        keepDownloadActionTask?.cancel(); keepDownloadActionTask = nil
        remoteRecoveryTask?.cancel(); remoteRecoveryTask = nil
        nasHealthTask?.cancel(); nasHealthTask = nil
        legacyNamespaceReplayTask?.cancel(); legacyNamespaceReplayTask = nil
        pinnedFileRepairTasks.forEach { $0.cancel() }
        pinnedFileRepairTasks.removeAll()
        nasNeedsOTP = false
        nasConnectionMessage = "正在连接 NAS"
        nasConfigurationTask = Task { [weak self] in
            guard let self else { return }
            if let runtime = self.localUploadRuntime { await runtime.stop() }
            self.localUploadRuntime = nil
            await self.configureNASWithRetry()
        }
    }

    func prepareNASConfigurationChange() async throws {
        guard hasStoredNASConfiguration else { return }
        SyncPauseState.setConfigurationChanging(true)
        do {
            if let runtime = localUploadRuntime { await runtime.stop() }
            localUploadRuntime = nil
            let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(
                domainIdentifier: BinDrivePaths.nasDomainIdentifier
            ))
            guard !hasActiveFileTransfer,
                  try await store.activeTransfers(limit: 1).isEmpty else {
                throw NSError(domain: "BinDrive", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "有文件正在传输，请等待完成后再切换 NAS 连接或同步范围。"
                ])
            }
        } catch {
            SyncPauseState.setConfigurationChanging(false)
            reloadNASConfiguration()
            throw error
        }
    }

    static func storedNASConfigurationIsComplete() -> Bool {
        guard let configuration = try? SharedNASConfigurationStore.loadConfiguration() else { return false }
        return (try? SharedNASConfigurationStore.loadPassword(account: configuration.account)) != nil
    }

    func establishCloudOnlyBaselineIfNeeded(store: MetadataStore) async throws {
        let defaults = UserDefaults(suiteName: BinDrivePaths.applicationGroupIdentifier)
        let key = "nas-file-provider-cloud-only-baseline-v1"
        guard defaults?.bool(forKey: key) != true else { return }
        _ = try await store.resetAllAvailabilityToCloudOnly()
        if await Self.domainIsRegistered(Self.nasDomain) {
            // A temporarily unavailable extension is not a lost domain.
            // Preserve its persistent upload queue; registration recovery must
            // never remove/recreate this domain as an implicit repair.
            return
        }
        try await Self.addDomain(Self.nasDomain)
        defaults?.set(true, forKey: key)
    }

    func ensureNASDomainRegistered() async throws {
        // A manager exists only for a registered replicated domain. Prefer the
        // daemon's current registration over querying every provider domain;
        // another provider with a large reconciliation queue must not block
        // BinDrive startup or placeholder discovery.
        if NSFileProviderManager(for: Self.nasDomain) != nil {
            UserDefaults.standard.set(true, forKey: "nas-domain-registration-stable-v1")
            return
        }
        #if !APP_STORE
        if await Self.domainIsRegistered(Self.legacyNASDomain) {
            let preserved = try await Self.removeDomainPreservingDirtyData(Self.legacyNASDomain)
            recordPreservedDirtyData(preserved)
        }
        #endif
        if await Self.domainIsRegistered(Self.nasDomain) {
            let preserved = try await Self.removeDomainPreservingDirtyData(Self.nasDomain)
            recordPreservedDirtyData(preserved)
        }
        try await Self.addDomain(Self.nasDomain)
        UserDefaults.standard.set(true, forKey: "nas-domain-registration-stable-v1")
    }

    @ObservationIgnored var lastPublishedNASIndexDate: Date?
    @ObservationIgnored var transferPruneTask: Task<Void, Never>?


    func configureNASFromStandardInput() {
        do {
            fputs("公开版请在 BinDrive 的 NAS 设置向导中配置连接。\n", stderr)
            exit(EXIT_FAILURE)
        } catch {
            fputs("BinDrive NAS 配置失败：\(error.localizedDescription)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    func validateFileProviderRootFromCLI() async {
        let registered = await Self.domainIsRegistered(Self.nasDomain)
        let currentDomain = await Self.registeredDomain(Self.nasDomain)
        let disconnected = currentDomain?.isDisconnected ?? true
        let userEnabled = currentDomain?.userEnabled ?? false
        var payload: [String: Any] = [
            "name": "NAS",
            "domainIdentifier": BinDrivePaths.nasDomainIdentifier,
            "registered": registered,
            "disconnected": disconnected,
            "userEnabled": userEnabled,
            "rootReachable": false,
            "securityScopeGranted": false
        ]
        if let manager = NSFileProviderManager(for: Self.nasDomain),
           let url = try? await manager.boundedUserVisibleURL(for: .rootContainer) {
            let scoped = url.startAccessingSecurityScopedResource()
            payload["url"] = url.path
            payload["securityScopeGranted"] = scoped
            payload["rootReachable"] = scoped && FileManager.default.fileExists(atPath: url.path)
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        let success = payload["rootReachable"] as? Bool == true && !disconnected && userEnabled
        let data = try! JSONSerialization.data(withJSONObject: [payload], options: [.prettyPrinted, .sortedKeys])
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
        exit(success ? EXIT_SUCCESS : EXIT_FAILURE)
    }

    func listVisibleFileProviderDomains() async {
        let domains = await Self.domains()
        for domain in domains { print("DOMAIN\t\(domain.identifier.rawValue)\t\(domain.displayName)") }
        exit(EXIT_SUCCESS)
    }

    func resetNASCloudOnlyBaselineFromCLI() async {
        do {
            let store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(
                domainIdentifier: BinDrivePaths.nasDomainIdentifier
            ))
            let changed = try await store.resetAllAvailabilityToCloudOnly()
            var preserved: URL?
            if await Self.domainIsRegistered(Self.legacyNASDomain) {
                preserved = try await Self.removeDomainPreservingDirtyData(Self.legacyNASDomain)
            }
            if await Self.domainIsRegistered(Self.nasDomain) {
                let currentPreserved = try await Self.removeDomainPreservingDirtyData(Self.nasDomain)
                if preserved == nil { preserved = currentPreserved }
            }
            try await Self.addDomain(Self.nasDomain)
            print("CLOUD_ONLY\t\(changed)\t\(preserved?.path ?? "no dirty data")")
            exit(EXIT_SUCCESS)
        } catch {
            fputs("NAS 云端占位基线失败：\(error.localizedDescription)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    static func domains() async -> [NSFileProviderDomain] {
        await withCheckedContinuation { continuation in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
                continuation.resume(returning: domains)
            }
        }
    }

    static func domainIsRegistered(_ domain: NSFileProviderDomain) async -> Bool {
        await domains().contains { $0.identifier == domain.identifier }
    }

    static func registeredDomain(_ domain: NSFileProviderDomain) async -> NSFileProviderDomain? {
        await domains().first { $0.identifier == domain.identifier }
    }

    static func addDomain(_ domain: NSFileProviderDomain) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSFileProviderManager.add(domain) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        try await reconnectDomain(domain)
    }

    static func reconnectDomain(_ domain: NSFileProviderDomain) async throws {
        guard let manager = NSFileProviderManager(for: domain) else {
            throw NASAppError.fileProviderManagerUnavailable
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.reconnect { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        // A callback racing with pause may have returned cannotSynchronize.
        // Reconnecting the domain does not release that item's permanent
        // scheduler hold (observed as next:'never'). Resolve it after resume;
        // the retried callback still performs all version/conflict checks.
        if !SyncPauseState.isPaused {
            try await BoundedCallback.wait {
                manager.signalErrorResolved(NSError(domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.cannotSynchronize.rawValue), completionHandler: $0)
            }
        }
    }

    static func removeDomainPreservingDirtyData(
        _ domain: NSFileProviderDomain
    ) async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData) { url, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: url) }
            }
        }
    }

    static func hasRequiredSigningEntitlements() -> Bool {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: BinDrivePaths.applicationGroupIdentifier
        ) != nil
    }

    static func isDistributionProfile(_ profile: [String: Any], now: Date = Date()) -> Bool {
        guard let expiry = profile["ExpirationDate"] as? Date, expiry > now,
              profile["LocalProvision"] as? Bool != true,
              profile["ProvisionsAllDevices"] as? Bool == true else { return false }
        let entitlements = profile["Entitlements"] as? [String: Any] ?? [:]
        return entitlements["get-task-allow"] as? Bool != true
            && entitlements["com.apple.security.get-task-allow"] as? Bool != true
    }

    static func hasStableDistributionSigning() -> Bool {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "provisionprofile") else { return false }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        task.arguments = ["cms", "-D", "-i", url.path]
        let output = Pipe()
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0,
                  let profile = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
            return isDistributionProfile(profile)
        } catch { return false }
    }

}

struct NASIndexPublicationStatus: Decodable {
    let generatedAt: TimeInterval?
    let schemaVersion: Int
    let state: String
    let generation: String?
    let itemCount: Int?
    let manifestBytes: Int64?
    let deltas: [NASIndexDeltaPublication]?

    func deltaChain(from baseGeneration: String, to targetGeneration: String) -> [NASIndexDeltaPublication]? {
        guard baseGeneration != targetGeneration else { return [] }
        let published = deltas ?? []
        var result: [NASIndexDeltaPublication] = []
        var current = baseGeneration
        var visited = Set<String>()
        while current != targetGeneration {
            guard visited.insert(current).inserted,
                  let next = published.first(where: { $0.baseGeneration == current }) else {
                return nil
            }
            result.append(next)
            current = next.generation
        }
        return result
    }
}

struct NASIndexDeltaPublication: Decodable {
    let baseGeneration: String
    let generation: String
    let relativePath: String
    let bytes: Int64
}

enum NASAppError: LocalizedError {
    case securityScopeDenied
    case fileProviderManagerUnavailable
    case missingPlaceholderDirectory(String)
    case incompletePlaceholderEnumeration(path: String, expected: Int, visible: Int)
    case incompleteNASManifestDownload(expected: Int64, actual: Int64)
    case nasIndexBuildFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .securityScopeDenied:
            "Finder 拒绝了 File Provider 安全范围"
        case .fileProviderManagerUnavailable:
            "NAS File Provider 管理器不可用"
        case let .missingPlaceholderDirectory(path):
            "NAS 目录索引项已失效：\(path)"
        case let .incompletePlaceholderEnumeration(path, expected, visible):
            "目录占位尚未收敛：\(path)（应有 \(expected)，当前 \(visible)）"
        case let .incompleteNASManifestDownload(expected, actual):
            "NAS 索引下载不完整（应有 \(expected)，当前 \(actual)）"
        case let .nasIndexBuildFailed(status):
            "NAS 索引生成进程退出：\(status)"
        }
    }
}

// The system can retain a URL callback for minutes while propagating identity.
// Bound this worker's wait; do not cancel or fabricate the underlying identity.
/// Use monotonic time: wall-clock changes and notification storms must not
/// defeat the interval. A slow query also gets a quiet period after it ends.
struct NASPendingSetPollSchedule {
    var lastStart: TimeInterval?
    var lastFinish: TimeInterval?
    var retryNotBefore: TimeInterval = 0
    var retryDelay: TimeInterval = 0
    var minimumInterval: TimeInterval = 15

    func delay(at now: TimeInterval) -> TimeInterval {
        max(0, max(retryNotBefore, max(lastStart.map { $0 + minimumInterval } ?? now,
                   lastFinish.map { $0 + 5 } ?? now)) - now)
    }
    mutating func didStart(at now: TimeInterval) { lastStart = now }
    mutating func didFinish(at now: TimeInterval) { lastFinish = now }
    mutating func didFail(at now: TimeInterval) {
        retryDelay = min(300, max(30, retryDelay * 2))
        retryNotBefore = now + retryDelay
    }
    mutating func didSucceed(isCapped: Bool = false, isEmpty: Bool = false) {
        retryDelay = 0; retryNotBefore = 0
        minimumInterval = isCapped || isEmpty ? 60 : 15
    }
}

extension NSFileProviderManager {
    @MainActor func boundedUserVisibleURL(for identifier: NSFileProviderItemIdentifier,
                                         seconds: Double = 20) async throws -> URL {
        let started = ContinuousClock.now
        let correlation = UUID().uuidString
        NSLog("BinDrive sync-stage id=%@ stage=resolve-url event=start", correlation)
        do {
            let url: URL = try await BoundedValueCallback<URL>.wait(seconds: seconds) { completion in
                self.getUserVisibleURL(for: identifier, completionHandler: completion)
            }
            NSLog("BinDrive sync-stage id=%@ stage=resolve-url event=complete elapsed=%@", correlation,
                  String(describing: started.duration(to: .now)))
            return url
        } catch {
            let failure = error as NSError
            NSLog("BinDrive sync-stage id=%@ stage=resolve-url event=failed elapsed=%@ domain=%@ code=%ld",
                  correlation, String(describing: started.duration(to: .now)), failure.domain, failure.code)
            throw error
        }
    }
}
