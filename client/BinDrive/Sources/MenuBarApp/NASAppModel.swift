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
    private static let pinnedRepairRequests = OutstandingSystemRequestCoordinator<URL>(maximumPending: 2)
    private(set) var phase: SyncPhase = .development
    private(set) var nasDomainEnabled = false
    var isNASConnectionReady: Bool { nasDomainEnabled && transportReady }
    private(set) var nasConnectionMessage = "正在连接 NAS"
    private(set) var nasRootItemCount = 0
    private var currentTransfers: [TransferRecord] = []
    private(set) var nasDownloadTransfers: [TransferRecord] = []
    private(set) var nasUploadTransfers: [TransferRecord] = []
    private(set) var nasNamespaceActivities: [NamespaceActivityRecord] = []
    private(set) var nasDownloadBytesPerSecond: Int64 = 0
    private(set) var nasUploadBytesPerSecond: Int64 = 0
    private(set) var hasRecentTransferFailure = false
    @ObservationIgnored private var lastResidencyRepairAt = Date.distantPast
    @ObservationIgnored private var residencyRepairOffset = 0

    /// Background kernel lanes that stopped progressing. Listed separately
    /// from transfer failures because no local body is waiting on them.
    private(set) var kernelLaneIssue: String?
    private(set) var telemetryErrors: [String: String] = [:]
    @ObservationIgnored private var telemetryErrorTimes: [String: Date] = [:]
    private static let logger = Logger(subsystem: "com.workbuddy.bindrive", category: "Telemetry")

    private func reportTelemetryFailure(_ error: Error, source: String) {
        telemetryErrors[source] = error.localizedDescription
        let now = Date()
        if now.timeIntervalSince(telemetryErrorTimes[source] ?? .distantPast) >= 60 {
            Self.logger.error("\(source, privacy: .public): \(error.localizedDescription, privacy: .public)")
            telemetryErrorTimes[source] = now
        }
    }

    private func clearTelemetryFailure(source: String) {
        telemetryErrors.removeValue(forKey: source)
        telemetryErrorTimes.removeValue(forKey: source)
    }
    private(set) var syncFolderOpenError: String?
    private(set) var tailscaleConnectionMessage = "正在启动应用内连接"
    private(set) var tailscaleAuthorizationURL: URL?
    /// 外网访问（Tailscale 组网）开关。老用户默认延续开启（本机已有组网状态），
    /// 新用户默认关闭——避免首次使用第一天就被要求注册第三方账号。
    private(set) var isRemoteAccessEnabled = false
    /// NAS 的 tailnet 地址（host:port），供首次配置引导与外网访问状态卡展示与修改
    private(set) var tailscaleTarget = ""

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

    nonisolated static func priorTailscaleStateExists(fileManager: FileManager = .default) -> Bool {
        let candidates = [
            try? BinDrivePaths.tailscaleRuntimeURL(fileManager: fileManager),
            try? BinDrivePaths.tailscaleTargetURL(fileManager: fileManager),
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
            priorStateExists: priorTailscaleStateExists(fileManager: fileManager)
        )
    }

    /// 引导卡输入的 NAS tailnet 地址规整：去掉空白，要求 host:port 形态。
    nonisolated static func normalizedTailscaleTarget(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.lastIndex(of: ":"),
              colon > trimmed.startIndex, colon < trimmed.index(before: trimmed.endIndex),
              !trimmed.contains(" "), !trimmed.contains("/")
        else { return nil }
        return trimmed
    }
    private(set) var preservedLegacyDataPath: String? = UserDefaults.standard.string(
        forKey: AppModel.preservedDirtyDataPathDefaultsKey
    )
    private(set) var cloudOnlyBaselineReady = false
    private(set) var placeholderIndexMessage = "正在准备本地目录索引"
    private(set) var overallDownloadProgress: PinnedDownloadProgress?
    private(set) var pendingTransferSummary: PendingTransferSummary?
    private var cachedBacklog: LocalUploadBacklog.Summary?
    private var lastBacklogRead = Date.distantPast
    private(set) var systemPendingCount: Int?
    private(set) var systemPendingCountIsLimited = false
    private(set) var systemTransferInProgress = false
    @ObservationIgnored private var systemPendingIdentifiers: Set<String>?
    @ObservationIgnored private var systemUploadPendingIdentifiers: Set<String>?
    @ObservationIgnored private var systemUploadStatusDetails: [String: String] = [:]
    private var systemPendingObservedAt: Date?
    @ObservationIgnored private var systemSyncTelemetryTask: Task<Void, Never>?
    @ObservationIgnored private var systemDownloadProgress: Progress?
    @ObservationIgnored private var systemUploadProgress: Progress?
    @ObservationIgnored private var localUploadRuntime: NASLocalUploadRuntime?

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

    var dashboardSystemPendingCount: Int? {
        systemPendingObservedAt.map { Date().timeIntervalSince($0) < 45 } == true ? systemPendingCount : nil
    }

    var dashboardSyncStatus: DashboardSyncStatus {
        DashboardSyncStatus.resolve(
            connected: nasDomainEnabled && transportReady, paused: isPaused,
            failed: phase == .error || hasRecentTransferFailure || hasFileChangesNeedingAttention || kernelLaneIssue != nil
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
        return kernelLaneIssue ?? telemetryErrors["本地上传控制层"]
    }

    private(set) var nasIndexedItemCount: Int?
    private(set) var nasIndexedTotalBytes: Int64?
    private(set) var nasVolumeSpace: SynologyVolumeSpace?
    private(set) var isRetryingSync = false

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
            let head = tailscaleConnectionMessage.components(separatedBy: " · ").first ?? ""
            if ["IPv6 直连", "IPv4 直连", "UDP 中继", "TCP 中继", "等待设备授权"].contains(head) {
                return head
            }
        }
        if nasConnectionMessage.contains("局域网") { return "局域网直连" }
        return "NAS 已连接"
    }

    private(set) var localDownloadedFileCount = 0
    private(set) var localDownloadedBytes: Int64 = 0
    private(set) var developerSigningReady = AppModel.hasRequiredSigningEntitlements()
    private(set) var stableDistributionSigningReady = AppModel.hasStableDistributionSigning()
    /// A complete stored NAS configuration (plist entry + keychain password)
    /// exists. Drives the first-run onboarding card on the NAS tab.
    private(set) var hasStoredNASConfiguration = AppModel.storedNASConfigurationIsComplete()
    /// Non-nil while the server presents a certificate that does not match the
    /// pinned fingerprint; the NAS tab shows a re-trust card until resolved.
    private(set) var nasCertificateChange: NASCertificateTrustChange?
    private(set) var nasNeedsOTP = false

    private(set) var isPaused = SyncPauseState.isPaused {
        didSet { phase = isPaused ? .paused : .development }
    }
    private(set) var isLicenseBlocked = SyncPauseState.isLicensePaused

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

    private func updateDomainPause(_ paused: Bool, reason: String?) {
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

    private var tailscaleHelperProcess: Process?
    private var tailscaleMonitorTask: Task<Void, Never>?
    private var tailscaleRestartTask: Task<Void, Never>?
    private var nasConfigurationTask: Task<Void, Never>?
    private var telemetryTask: Task<Void, Never>?
    private var localPresenceTask: Task<Void, Never>?
    private var localPresenceOffset = 0
    private var materializedTelemetryTask: Task<Void, Never>?
    private var materializedPollTask: Task<Void, Never>?
    private var materializedUpdates: AsyncStream<Void>.Continuation?
    private var materializedNotificationObserver: NSObjectProtocol?
    private var nasManifestRefreshTask: Task<Void, Never>?
    private var clientIndexDiscoveryTask: Task<Void, Never>?
    private var availabilityActionTask: Task<Void, Never>?
    private var keepDownloadActionTask: Task<Void, Never>?
    private var pinnedFileRepairTasks: [Task<Void, Never>] = []
    private var materializedSnapshotReady = false
    private var remoteRecoveryTask: Task<Void, Never>?
    private var transportReady = false
    private var nasHealthTask: Task<Void, Never>?
    private var legacyNamespaceReplayTask: Task<Void, Never>?
    private(set) var recoveryCopyMessage = "尚无本版本记录的恢复副本"
    private(set) var availabilityActionMessage: String?
    /// Completion note kept visible briefly so a finished release action with
    /// permanent failures is not erased two seconds later by the empty-queue
    /// branch of the action loop.
    private var releaseCompletionNote: (text: String, until: Date)?
    private var keepDownloadedDiscoveryTask: Task<Void, Never>?
    private var keepDownloadedDiscoveryInProgress = false
    private var nasIndexBuildInProgress = false
    private var nasManifestImportInProgress = false
    private var isQuitting = false
    private var tailscaleRecovery = TailscaleRecoveryPolicy()

    static let nasDomain = NSFileProviderDomain(
        identifier: NSFileProviderDomainIdentifier(BinDrivePaths.nasDomainIdentifier),
        displayName: "BinDrive"
    )
    private static let legacyNASDomain = NSFileProviderDomain(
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
        tailscaleTarget = (try? String(contentsOf: BinDrivePaths.tailscaleTargetURL(), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isRemoteAccessEnabled {
            startTailscaleHelper()
        } else {
            tailscaleConnectionMessage = "外网访问已关闭"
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
            failed: phase == .error || hasRecentTransferFailure || hasFileChangesNeedingAttention || kernelLaneIssue != nil,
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

    private var hasActiveFileTransfer: Bool {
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

    /// 主动向系统释放传输限流并触发 File Provider 重新检查待同步任务。
    func retryAllSyncIssues() {
        guard !isPaused, !isRetryingSync,
              let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        isRetryingSync = true
        Task { [weak self] in
            defer { self?.isRetryingSync = false }
            for code: NSFileProviderError.Code in [.serverUnreachable, .notAuthenticated, .cannotSynchronize] {
                guard !SyncPauseState.isPaused else { break }
                let error = NSError(domain: NSFileProviderErrorDomain, code: code.rawValue)
                try? await BoundedCallback.wait { manager.signalErrorResolved(error, completionHandler: $0) }
            }
            guard !SyncPauseState.isPaused else { return }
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

    func openTailscaleAuthorization() {
        if let tailscaleAuthorizationURL { NSWorkspace.shared.open(tailscaleAuthorizationURL) }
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
        tailscaleMonitorTask?.cancel()
        tailscaleRestartTask?.cancel()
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
        tailscaleHelperProcess?.terminate()
    }

    private func configureNASWithRetry() async {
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
    private func configureFreshNASService(store: MetadataStore, service: SynologyNASService) async throws -> Bool {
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
        let runtime = material.profile.transport == "lan" ? nil : try BinDriveTailscaleRuntimeStore.load()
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

    private func configureNAS() async -> Bool {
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
    private func rebuildSyncRootIfNeeded(sharePath: String, store: MetadataStore) async throws {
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

    private func recordPreservedDirtyData(_ url: URL?) {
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
    private static func detectCertificateChange() async -> NASCertificateTrustChange? {
        guard let configuration = try? SharedNASConfigurationStore.loadConfiguration() else { return nil }
        let runtimeEndpoint = (try? BinDriveTailscaleRuntimeStore.load())?.remoteBaseURL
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

    private func establishCloudOnlyBaselineIfNeeded(store: MetadataStore) async throws {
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

    private func ensureNASDomainRegistered() async throws {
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

    @ObservationIgnored private var lastPublishedNASIndexDate: Date?
    @ObservationIgnored private var transferPruneTask: Task<Void, Never>?

    private func startNASManifestRefresh(service: SynologyNASService, store: MetadataStore) {
        guard nasManifestRefreshTask == nil else { return }
        nasManifestRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer { self.nasManifestRefreshTask = nil }
            while !Task.isCancelled {
                let interval = NASIndexMaintenancePolicy.pollInterval(
                    building: self.nasIndexBuildInProgress, hasIndex: self.lastPublishedNASIndexDate != nil)
                do { try await Task.sleep(for: .seconds(interval)) } catch { break }
                guard !self.isPaused else { continue }
                if self.hasActiveFileTransfer {
                    self.placeholderIndexMessage = "文件传输中，目录索引将在空闲后更新"
                    continue
                }
                await self.importPublishedNASManifest(service: service, store: store)
                let key = "NASIndexMaintenance.lastRebuildAttempt"
                if NASIndexMaintenancePolicy.shouldRequestRebuild(
                    publishedAt: self.lastPublishedNASIndexDate,
                    lastAttempt: UserDefaults.standard.object(forKey: key) as? Date) {
                    UserDefaults.standard.set(Date(), forKey: key)
                    do {
                        try await service.requestScheduledIndexBuild()
                        self.placeholderIndexMessage = "已请求 NAS 校准目录索引"
                        self.telemetryErrors.removeValue(forKey: "NAS 索引维护")
                    } catch SynologyNASError.indexTaskUnavailable {
                        // Other people's NAS installations do not have our
                        // optional DSM task. The client-side crawler handles
                        // their index without repeated error notifications.
                        self.clearTelemetryFailure(source: "NAS 索引维护")
                    } catch {
                        self.reportTelemetryFailure(error, source: "NAS 索引维护")
                    }
                }
                self.startKeepDownloadedDiscovery(service: service, store: store)
            }
        }
    }

    private func hasFreshNASIndex(store: MetadataStore) async throws -> Bool {
        let state = try await store.nasManifestState()
        return NASIndexMaintenancePolicy.hasFreshIndex(publishedAt: state?.generatedAt)
    }

    /// Fallback for a normal DSM account with no NAS-side indexer. One folder
    /// at a time and only while transfers are idle; progress survives restarts
    /// in SQLite and Finder keeps its own on-demand refresh path.
    private func startClientIndexDiscovery(service: SynologyNASService, store: MetadataStore) {
        guard clientIndexDiscoveryTask == nil else { return }
        clientIndexDiscoveryTask = Task { [weak self] in
            guard let self else { return }
            defer { self.clientIndexDiscoveryTask = nil }
            do {
                try await store.seedClientIndexQueue()
            }
            catch {
                self.reportTelemetryFailure(error, source: "客户端目录索引")
                return
            }
            var scannedSinceSignal = 0
            var usedPublishedIndex = false
            var nextProgressUpdate = Date.distantPast
            while !Task.isCancelled {
                do {
                    let manifestAvailable = try await self.hasFreshNASIndex(store: store)
                    if manifestAvailable { usedPublishedIndex = true }
                    if self.isPaused || self.hasActiveFileTransfer || manifestAvailable || self.nasManifestImportInProgress {
                        try await Task.sleep(for: .seconds(manifestAvailable ? 60 : 5))
                        continue
                    }
                    if usedPublishedIndex {
                        try await store.seedClientIndexQueue()
                        usedPublishedIndex = false
                    }
                    guard let candidate = try await store.reserveClientIndexCandidate() else {
                        try await store.pruneClientIndexQueue()
                        let progress = try await store.clientIndexProgress()
                        self.placeholderIndexMessage = progress.completed == progress.total
                            ? "客户端目录索引已扫描 · \(progress.total.formatted()) 个目录"
                            : "客户端目录索引 · \(progress.completed.formatted())/\(progress.total.formatted()) 个目录，失败项待重试"
                        try await Task.sleep(for: .seconds(30))
                        continue
                    }
                    do {
                        guard let folder = try await store.item(id: candidate.remoteID), folder.isFolder else {
                            throw NASAppError.missingPlaceholderDirectory(candidate.relativePath)
                        }
                        let reserved = try await store.reserveDirectoryRefresh(
                            parentID: folder.id, minInterval: 24 * 60 * 60
                        )
                        if reserved {
                            do {
                                let mutationToken = try await store.directoryMutationToken()
                                let remoteChildren = try await service.listChildren(of: folder.isRoot ? nil : folder)
                                let protected = Set(try await store.activeTransfers(limit: 512)
                                    .filter { $0.direction == .upload }.map(\.relativePath))
                                let changed = try await store.reconcileRemoteChildrenSnapshot(
                                    remoteChildren, parentID: folder.id,
                                    protectedPaths: protected, listingMutationToken: mutationToken
                                )
                                try await store.finishDirectoryRefresh(parentID: folder.id)
                                let children = try await store.children(parentID: folder.id, offset: 0, limit: Int.max)
                                try await store.enqueueClientIndexFolders(children)
                                if changed > 0 {
                                    scannedSinceSignal += 1
                                    if folder.isRoot || scannedSinceSignal >= 20 {
                                        if let manager = NSFileProviderManager(for: Self.nasDomain) {
                                            try? await manager.signalEnumerator(for: folder.isRoot ? .rootContainer : .workingSet)
                                        }
                                        scannedSinceSignal = 0
                                    }
                                }
                            } catch {
                                try? await store.finishDirectoryRefresh(parentID: folder.id, error: error.localizedDescription)
                                throw error
                            }
                        } else {
                            // Finder may own an active refresh lease. Queue any
                            // children already present, but do not count this
                            // folder as scanned until its listing commits.
                            let children = try await store.children(parentID: folder.id, offset: 0, limit: Int.max)
                            try await store.enqueueClientIndexFolders(children)
                            if !(try await store.directoryWasRecentlyRefreshed(parentID: folder.id, within: 24 * 60 * 60)) {
                                try await store.deferClientIndexCandidate(remoteID: candidate.remoteID)
                                try await Task.sleep(for: .seconds(5))
                                continue
                            }
                        }
                        try await store.finishClientIndexCandidate(remoteID: candidate.remoteID)
                        if Date() >= nextProgressUpdate {
                            let progress = try await store.clientIndexProgress()
                            self.placeholderIndexMessage = "客户端目录索引 · \(progress.completed.formatted())/\(progress.total.formatted()) 个目录"
                            nextProgressUpdate = Date().addingTimeInterval(30)
                        }
                        self.clearTelemetryFailure(source: "客户端目录索引")
                        try await Task.sleep(for: .milliseconds(250))
                    } catch is CancellationError { return }
                    catch {
                        try? await store.finishClientIndexCandidate(
                            remoteID: candidate.remoteID, error: error.localizedDescription
                        )
                        self.reportTelemetryFailure(error, source: "客户端目录索引")
                        try await Task.sleep(for: .seconds(3))
                    }
                } catch is CancellationError { return }
                catch {
                    self.reportTelemetryFailure(error, source: "客户端目录索引")
                    try? await Task.sleep(for: .seconds(15))
                }
            }
        }
    }

    private func importPublishedNASManifest(
        service: SynologyNASService,
        store: MetadataStore
    ) async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bindrive-nas-index-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let statusURL = directory.appendingPathComponent("status.json")
            _ = try await service.downloadExactFile(
                relativePath: ".bindrive-system/index/status.json",
                to: statusURL
            )
            let status = try JSONDecoder().decode(
                NASIndexPublicationStatus.self,
                from: Data(contentsOf: statusURL)
            )
            if status.state == "building" {
                nasIndexBuildInProgress = true
                placeholderIndexMessage = "NAS 正在低优先级更新目录索引"
                clearTelemetryFailure(source: "NAS 索引导入")
                return
            }
            nasIndexBuildInProgress = false
            let itemCount = status.itemCount ?? 0
            guard [1, 2].contains(status.schemaVersion),
                  status.state == "ready",
                  let generation = status.generation,
                  itemCount > 0 else {
                clearTelemetryFailure(source: "NAS 索引导入")
                return
            }
            // Track the server publication even if a newer local mutation
            // defers its import. A stale local generation must not force scans.
            if let generatedAt = status.generatedAt {
                lastPublishedNASIndexDate = Date(timeIntervalSince1970: generatedAt)
            }
            let localState = try await store.nasManifestState()
            if localState?.generation == generation {
                placeholderIndexMessage = NASIndexMaintenancePolicy.hasFreshIndex(publishedAt: lastPublishedNASIndexDate)
                    ? "NAS 目录索引已同步 · \(itemCount.formatted()) 项"
                    : "NAS 索引已过期，客户端正在接管扫描"
                clearTelemetryFailure(source: "NAS 索引导入")
                return
            }
            // The status timestamp is an early rejection hint, not authority
            // to import. The manifest/delta importer repeats the same gate
            // against its own payload and the then-current local mutations.
            if let generatedAt = status.generatedAt {
                do { try await store.validateNASPublicationBeforeDownload(generatedAt: generatedAt) }
                catch {
                    placeholderIndexMessage = "NAS 索引暂不适用，保留本地目录并逐目录核对"
                    clearTelemetryFailure(source: "NAS 索引导入")
                    NSLog("BinDrive NAS stale/inapplicable publication skipped before payload download")
                    return
                }
            }
            nasManifestImportInProgress = true
            defer { nasManifestImportInProgress = false }

            if status.schemaVersion >= 2,
               let localGeneration = localState?.generation,
               let deltaChain = status.deltaChain(from: localGeneration, to: generation),
               !deltaChain.isEmpty {
                do {
                    var changedParents = Set<String>()
                    var changedItems = 0
                    for (offset, delta) in deltaChain.enumerated() {
                        placeholderIndexMessage = "正在接收 NAS 增量索引 · \(offset + 1)/\(deltaChain.count)"
                        let deltaURL = directory.appendingPathComponent("delta-\(offset).sqlite")
                        let remote = try await service.downloadExactFile(
                            relativePath: ".bindrive-system/index/\(delta.relativePath)",
                            to: deltaURL
                        )
                        guard remote.size == delta.bytes else {
                            throw NASAppError.incompleteNASManifestDownload(
                                expected: delta.bytes,
                                actual: remote.size
                            )
                        }
                        let result = try await store.importNASDelta(at: deltaURL)
                        changedParents.formUnion(result.changedParentIDs)
                        changedItems += result.changedItemCount
                    }
                    await signalChangedNASParents(changedParents)
                    placeholderIndexMessage = "NAS 增量索引已同步 · \(changedItems.formatted()) 项变化"
                    clearTelemetryFailure(source: "NAS 索引导入")
                    return
                } catch {
                    NSLog("BinDrive NAS delta import fell back to full manifest: %@", error.localizedDescription)
                }
            }

            placeholderIndexMessage = "正在接收 NAS 目录索引 · \(itemCount.formatted()) 项"
            let manifestURL = directory.appendingPathComponent("current.sqlite")
            let remote = try await service.downloadExactFile(
                relativePath: ".bindrive-system/index/current.sqlite",
                to: manifestURL
            )
            let manifestBytes = status.manifestBytes ?? 0
            guard remote.size == manifestBytes else {
                throw NASAppError.incompleteNASManifestDownload(
                    expected: manifestBytes,
                    actual: remote.size
                )
            }
            let previousRevision = try await store.changeRevision()
            let result = try await store.importNASManifest(at: manifestURL, expectedGeneration: generation)
            try await NSFileProviderManager(for: Self.nasDomain)?.signalEnumerator(for: .rootContainer)
            if result.changedParents > 0 {
                await refreshChangedMaterializedDirectories(store: store, after: previousRevision)
            }
            placeholderIndexMessage = "NAS 目录索引已同步 · \(result.state.itemCount.formatted()) 项"
            clearTelemetryFailure(source: "NAS 索引导入")
        } catch SynologyNASError.remoteItemMissing {
            placeholderIndexMessage = "正在逐目录建立 NAS 索引"
            clearTelemetryFailure(source: "NAS 索引导入")
        } catch SynologyNASError.api(408) {
            // A normal DSM share has no optional .bindrive-system manifest.
            // The client crawler is the intended path, not an error state.
            placeholderIndexMessage = "正在逐目录建立 NAS 索引"
            clearTelemetryFailure(source: "NAS 索引导入")
        } catch {
            if (try? await store.nasManifestState()) == nil {
                placeholderIndexMessage = "NAS 索引暂不可用，使用逐目录索引"
            } else {
                placeholderIndexMessage = "NAS 链路短暂中断，已保留本地目录索引并自动重试"
            }
            reportTelemetryFailure(error, source: "NAS 索引导入")
        }
    }

    private func signalChangedNASParents(_ parentIDs: Set<String>) async {
        guard let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        for parentID in parentIDs {
            let identifier: NSFileProviderItemIdentifier = parentID == SynologyNASService.rootID
                ? .rootContainer
                : NSFileProviderItemIdentifier(parentID)
            try? await manager.signalEnumerator(for: identifier)
        }
        try? await manager.signalEnumerator(for: .workingSet)
    }

    /// Re-publishes only items that macOS has already materialized. This makes
    /// a decoration schema upgrade visible immediately without emitting all
    /// 463k NAS catalog entries as changes.
    private func republishMaterializedFileProviderItems(store: MetadataStore, foldersOnly: Bool = false) async {
        guard let manager = NSFileProviderManager(for: Self.nasDomain),
              let snapshot = try? await MaterializedSetReader(manager: manager).read() else {
            return
        }
        let identifiers = Array(Set(
            (foldersOnly ? [] : snapshot.fileIdentifiers) + snapshot.directoryIdentifiers
        )).filter {
            $0 != NSFileProviderItemIdentifier.rootContainer.rawValue
        }
        for start in stride(from: 0, to: identifiers.count, by: 2_000) {
            let end = min(start + 2_000, identifiers.count)
            _ = try? await store.recordRemoteChangeIDs(Array(identifiers[start..<end]))
        }
        try? await manager.signalEnumerator(for: .workingSet)
    }

    /// One bounded pass per service lifetime. Keep the finished handle until
    /// account/share reset so health flaps cannot enqueue duplicate passes.
    private func startLegacyNamespaceReplay(store: MetadataStore, manager: NSFileProviderManager) {
        guard legacyNamespaceReplayTask == nil else { return }
        legacyNamespaceReplayTask = Task {
            do {
                // -2009 is not accepted by signalErrorResolved. Apple's
                // modification API replays only the selected namespace fields.
                let legacy = PendingSetReader(manager: manager)
                _ = try await legacy.read()
                var replayed = 0
                for id in legacy.legacyVersionErrorIdentifiers
                    .intersection(legacy.knownUploadingIdentifiers).sorted().prefix(32) {
                    try Task.checkCancellation()
                    guard let record = try await store.item(id: id), record.isFolder else { continue }
                    do {
                        try await BoundedCallback.wait {
                            manager.requestModification(of: [.filename, .parentItemIdentifier],
                                forItemWithIdentifier: .init(id), options: [], completionHandler: $0)
                        }
                        replayed += 1
                    } catch is CancellationError { return }
                    catch {
                        let failure = error as NSError
                        NSLog("BinDrive namespace replay request failed domain=%@ code=%ld", failure.domain, failure.code)
                    }
                }
                if replayed > 0 { NSLog("BinDrive namespace metadata replay requested for %ld legacy item(s)", replayed) }
            } catch is CancellationError { return }
            catch {
                let failure = error as NSError
                NSLog("BinDrive historical namespace replay unavailable domain=%@ code=%ld", failure.domain, failure.code)
            }
        }
    }

    /// Connectivity recovery is independent of optional catalog downloads,
    /// badge refresh acknowledgements and historical namespace replays.
    /// transfer_current 的历史行会拖慢待传输汇总；启动后每小时清一次。
    private func startTransferHistoryPrune(store: MetadataStore) {
        guard transferPruneTask == nil else { return }
        transferPruneTask = Task { [weak self] in
            defer { self?.transferPruneTask = nil }
            while !Task.isCancelled {
                try? await store.pruneTransferCurrent()
                do { try await Task.sleep(for: .seconds(3600)) } catch { return }
            }
        }
    }

    private func startLocalUploadRuntime(store: MetadataStore, service: SynologyNASService) {
        guard localUploadRuntime == nil, let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        let runtime = NASLocalUploadRuntime(manager: manager, service: service, store: store) { [weak self] error in
            guard let self else { return }
            // A held reconciliation lane has no pending local body, so it is
            // surfaced as its own dashboard reason instead of a transfer
            // failure. Nothing is moving and nothing was lost.
            if let issue = error as? KernelLaneIssue {
                kernelLaneIssue = issue.errorDescription
                return
            }
            if let error { reportTelemetryFailure(error, source: "本地上传控制层") }
            else {
                clearTelemetryFailure(source: "本地上传控制层")
                kernelLaneIssue = nil
            }
        }
        localUploadRuntime = runtime
        // Do not start a coordinator during boot while sync is paused. The
        // normal resume transition starts this retained runtime when allowed.
        if !SyncPauseState.isPaused { runtime.start() }
    }

    private func startNASHealthMonitoring(store: MetadataStore, service: SynologyNASService) {
        guard nasHealthTask == nil, let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        nasHealthTask = Task { [weak self] in
            // Also release throttling left by a previous host run after the
            // first authenticated success, not just an in-process transition.
            var recoverySignalled = false
            var nextTransportRecoverySignal = ContinuousClock.now
            var nextCertificateInspection = Date.distantPast
            var lastVolumeSpaceRefresh = Date.distantPast
            while !Task.isCancelled {
                do {
                    let recoveryStartedAt = Date()
                    let kernelOwned = try SyncWriterFence.production().state().mode == .kernel
                    let reachable: Bool
                    if kernelOwned {
                        // Recovery must test the same authenticated channel as
                        // the active writer, independently of FileStation.
                        guard let material = try NASServicePairingStore.load(scopeID: service.newFileScopeID) else {
                            throw NASServiceError.invalidConfiguration
                        }
                        let runtime = material.profile.transport == "lan" ? nil : try BinDriveTailscaleRuntimeStore.load()
                        let client = try material.routedClient(runtime: runtime, expectedScope: service.newFileScopeID)
                        let health = try await client.health(scopeID: service.newFileScopeID,
                            clientID: material.profile.clientID, expectedServiceID: material.profile.serviceID)
                        guard health.writeEnabled else { throw NASServiceError.retry }
                        reachable = true
                    } else {
                        reachable = try await service.itemAtExactPath(relativePath: "") != nil
                    }
                    self?.transportReady = reachable
                    if reachable {
                        await self?.localUploadRuntime?.authenticatedTransportRecovered()
                        self?.nasCertificateChange = nil
                        self?.clearTelemetryFailure(source: "NAS 连接")
                        if kernelOwned {
                            self?.nasConnectionMessage = "NAS 同步服务已连接 · 正在同步"
                        } else {
                            let local = (await service.connectedEndpoint)?.host == (await service.configuredLocalBaseURL).host
                            self?.nasConnectionMessage = "\(local ? "局域网" : "公网")已连接 · \(await service.configuredSharePath)"
                        }
                        if Date().timeIntervalSince(lastVolumeSpaceRefresh) >= 300 {
                            if let space = try? await service.fetchConfiguredShareVolumeSpace() {
                                self?.nasVolumeSpace = space
                                lastVolumeSpaceRefresh = Date()
                            }
                        }
                    }
                    var recovered = 0
                    if reachable && !SyncPauseState.isPaused {
                        do {
                            recovered = try await store.reconcileRecoveredTransportPresentation(before: recoveryStartedAt)
                            self?.clearTelemetryFailure(source: "传输状态维护")
                        } catch {
                            // Local presentation maintenance cannot invalidate an
                            // authenticated channel or suppress download workers.
                            self?.reportTelemetryFailure(error, source: "传输状态维护")
                        }
                    }
                    if recovered > 0 {
                        recoverySignalled = false
                        NSLog("BinDrive retired %ld authenticated transport failure presentations; history retained", recovered)
                        manager.signalEnumerator(for: .workingSet, completionHandler: { _ in })
                    }
                    if SyncPauseState.isPaused {
                        // A healthy connection is not permission to wake the
                        // system's upload queue while the user/installer has
                        // paused sync. Preserve pending operations and let the
                        // next authenticated check publish recovery on resume.
                        recoverySignalled = false
                    } else if reachable && !recoverySignalled {
                        // cannotSynchronize includes legacy transport errors from
                        // builds before 382. Retry once per confirmed recovery;
                        // real item conflicts still fail and remain visible.
                        do {
                            for code: NSFileProviderError.Code in [.serverUnreachable, .notAuthenticated, .cannotSynchronize] {
                                guard !SyncPauseState.isPaused else { break }
                                let error = NSError(domain: NSFileProviderErrorDomain, code: code.rawValue)
                                try await BoundedCallback.wait { manager.signalErrorResolved(error, completionHandler: $0) }
                            }
                            guard !SyncPauseState.isPaused else { continue }
                            // The system may keep this cosmetic acknowledgement
                            // pending while reconciling a large directory. It
                            // must not hold the transport recovery loop.
                            manager.signalEnumerator(for: .rootContainer, completionHandler: { _ in })
                            manager.signalEnumerator(for: .workingSet, completionHandler: { error in
                                if let error {
                                    let failure = error as NSError
                                    NSLog("BinDrive recovery refresh unavailable domain=%@ code=%ld", failure.domain, failure.code)
                                }
                            })
                            // Historical metadata replay has its own task. Up to
                            // 32 system callbacks can each wait ten seconds;
                            // they must never occupy this health/retry loop.
                            if !kernelOwned { self?.startLegacyNamespaceReplay(store: store, manager: manager) }
                            recoverySignalled = true
                            nextTransportRecoverySignal = ContinuousClock.now.advanced(by: .seconds(60))
                            self?.clearTelemetryFailure(source: "系统同步恢复")
                            NSLog("BinDrive NAS recovery: authenticated health restored; File Provider retries released")
                        } catch {
                            // A scheduler callback failure does not make a
                            // successfully authenticated NAS unreachable.
                            self?.reportTelemetryFailure(error, source: "系统同步恢复")
                        }
                    } else if reachable, ContinuousClock.now >= nextTransportRecoverySignal {
                        // A body stream can fail while authenticated metadata
                        // remains healthy. The provider's serverUnreachable
                        // throttle still needs a recovery signal in that case;
                        // waiting for health to become false deadlocks recovery.
                        // Resolve ONLY transport throttling, never item conflicts.
                        nextTransportRecoverySignal = ContinuousClock.now.advanced(by: .seconds(60))
                        do {
                            guard !SyncPauseState.isPaused else { continue }
                            try await BoundedCallback.wait {
                                manager.signalErrorResolved(NSError(domain: NSFileProviderErrorDomain,
                                    code: NSFileProviderError.serverUnreachable.rawValue), completionHandler: $0)
                            }
                            NSLog("BinDrive NAS recovery: authenticated transport retry window refreshed")
                        } catch { self?.reportTelemetryFailure(error, source: "系统同步恢复") }
                    } else if !reachable { recoverySignalled = false }
                } catch is CancellationError { return }
                catch SynologyNASError.otpRequired {
                    self?.transportReady = false
                    self?.nasNeedsOTP = true
                    self?.nasConnectionMessage = "NAS 需要两步验证，请点连接设置重新输入验证码"
                    return // Resume with a new service after the user's authorization.
                }
                catch {
                    self?.transportReady = false
                    recoverySignalled = false
                    self?.nasConnectionMessage = "NAS 连接暂不可用"
                    self?.reportTelemetryFailure(error, source: "NAS 连接")
                    if NASCertificateTrustChange.needsInspection(after: error), Date() >= nextCertificateInspection {
                        nextCertificateInspection = Date().addingTimeInterval(60)
                        if let change = await Self.detectCertificateChange() {
                            self?.nasCertificateChange = change
                        }
                    }
                    if self?.nasCertificateChange != nil {
                        self?.nasConnectionMessage = "NAS 证书已变更，请核对指纹后重新信任"
                    }
                }
                // 健康时 60 秒一查；不可达时 5 秒快查，让菜单栏图标和 File Provider
                // 恢复信号紧跟实际链路，而不是等下一个整分钟。
                let delay = self?.transportReady == true || self?.nasCertificateChange != nil ? 60.0 : 5.0
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    /// Materializes only directories required by an explicit "keep downloaded"
    /// policy. Ordinary Finder navigation enumerates the imported NAS manifest
    /// directly from local SQLite and never enters this worker.
    private func startAvailabilityActions(store: MetadataStore, service: SynologyNASService) {
        guard availabilityActionTask == nil, let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        startNASHealthMonitoring(store: store, service: service)
        remoteRecoveryTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    // The sealed migration retains these journals for the
                    // kernel. Do not repeatedly traverse/replay them through
                    // the retired FileStation writer after ownership changes.
                    if try SyncWriterFence.production().state().mode == .kernel { return }
                    if SyncPauseState.isPaused {
                        try await Task.sleep(for: .seconds(10))
                        continue
                    }
                    do { try await service.recoverContentReplacements(store: store,
                        shouldStartOperation: { !SyncPauseState.isPaused }) }
                    catch is CancellationError { return }
                    catch { self?.reportTelemetryFailure(error, source: "contentRecovery") }
                    for operation in try await store.pendingNamespaceOperations() {
                        guard !SyncPauseState.isPaused else { break }
                        do {
                            let recovered = try await service.executeNamespaceOperation(operation, recoveryStore: store,
                                rootID: SynologyNASService.rootID, shouldStartOperation: { !SyncPauseState.isPaused })
                            await self?.localUploadRuntime?.confirmedFileMove(from: operation.original, to: recovered)
                            try? await manager.signalEnumerator(for: .workingSet)
                        } catch NASRecoveryControlError.paused { break }
                        catch MetadataStoreError.operationBusy { continue }
                        catch SynologyNASError.api(414) {
                            try? await manager.signalEnumerator(for: .workingSet)
                        }
                        catch is CancellationError { return }
                        catch { self?.reportTelemetryFailure(error, source: "namespaceRecovery") }
                    }
                    if !SyncPauseState.isPaused {
                        try await service.confirmRecoveredNamespaceActivities(store: store)
                    }
                } catch { self?.reportTelemetryFailure(error, source: "remoteRecovery") }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
        startPinnedFileRepair(manager: manager)
        keepDownloadActionTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let pins = try await store.pendingKeepDownloadedActionIDs()
                    for id in pins {
                        try Task.checkCancellation()
                        guard let token = try await store.availabilityActionToken(itemID: id, kind: "keep") else { continue }
                        do {
                            guard let item = try await store.item(id: id), item.availabilityPolicy == .keepDownloaded else {
                                try await store.completeKeepDownloadedAction(itemID: id, token: token); continue
                            }
                            try await BoundedCallback.wait { manager.signalEnumerator(for: .workingSet, completionHandler: $0) }
                            if item.isFolder {
                                guard try await store.availabilityWorkIsCurrent(item, actionID: id, kind: "keep", token: token) else { continue }
                                try await BoundedCallback.wait { manager.requestDownloadForItem(withIdentifier: .init(id), completionHandler: $0) }
                                if try await !store.completeVerifiedFolderDownload(itemID: id, token: token) {
                                    try await store.deferKeepDownloadVerification(itemID: id, token: token)
                                }
                            } else {
                                // Explicit user intent must not wait for the global
                                // materialized-set snapshot or discretionary background
                                // repair. A coordinated read also verifies the real file,
                                // rather than trusting a snapshot taken before eviction.
                                guard try await store.availabilityActionToken(itemID: id, kind: "keep") == token,
                                      try await store.item(id: id)?.availabilityPolicy == .keepDownloaded else { continue }
                                let url = try await manager.boundedUserVisibleURL(for: .init(id))
                                try await PinnedFileMaterializer(url: url, expectedSize: item.size).materialize()
                                try Task.checkCancellation()
                                guard try await store.recordVerifiedLocalFileIfCurrent(item, keepActionToken: token) else { continue }
                                try await Self.signalLocalPresenceChanges([id], store: store, manager: manager)
                            }
                        } catch is CancellationError { return }
                        catch {
                            try await store.deferAvailabilityAction(itemID: id, kind: "keep", token: token, failed: true)
                            self?.availabilityActionMessage = "本地下载请求待重试：" + error.localizedDescription
                        }
                    }
                    try await Task.sleep(for: .seconds(pins.isEmpty ? 2 : 1))
                } catch is CancellationError { return }
                catch {
                    self?.reportTelemetryFailure(error, source: "downloadActions")
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                }
            }
        }
        availabilityActionTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    await self?.importPendingReleaseIntents(store: store)
                    let releases = try await store.pendingReleaseSpaceActionIDs()
                    for id in releases {
                        guard let batch = try await store.releaseSpaceBatch(itemID: id, limit: 32) else { continue }
                        let releaseScope = try await store.item(id: id)
                        self?.availabilityActionMessage = "正在释放空间，进度已保存"
                        let rootURL = try await manager.boundedUserVisibleURL(for: .rootContainer)
                        let observationRevision = try await store.localObservationRevision()
                        let batchStarted = ContinuousClock.now
                        var released: [String] = []
                        var observedEvicted: [String] = []
                        var verifiedPaths: [String: String] = [:]
                        var verifiedItems: [String: RemoteDriveItem] = [:]
                        for (batchIndex, fileID) in batch.ids.enumerated() {
                            // Commit observations before another slow system operation.
                            // Remaining rows stay pending and are picked up next pass.
                            if batchIndex > 0 && batchStarted.duration(to: .now) >= .seconds(1) { break }
                            try Task.checkCancellation()
                            guard try await store.availabilityActionToken(itemID: id, kind: "release") == batch.token else { break }
                            guard let file = try await store.item(id: fileID), file.availabilityPolicy == .cloudOnly else {
                                released.append(fileID); continue
                            }
                            do {
                                // Releasing storage preserves the directory namespace. Apple's
                                // directory eviction discards its listing and forces a new
                                // enumeration on next access; OneDrive's eligible-item path
                                // likewise limits content eviction to ordinary files.
                                if releaseScope?.containsReleaseTarget(file) != true {
                                    released.append(fileID); continue
                                }
                                if let protection = try ReleaseTargetValidator.protection(root: rootURL, relativePath: file.relativePath) {
                                    throw protection
                                }
                                let alreadyEvicted = try await Task.detached(priority: .utility) {
                                    try EvictionCompletionVerifier.isAlreadyEvicted(root: rootURL, relativePath: file.relativePath)
                                }.value
                                if alreadyEvicted != true {
                                    guard let self else { throw CancellationError() }
                                    if self.systemPendingObservedAt.map({ Date().timeIntervalSince($0) < 45 }) == true,
                                       self.systemUploadPendingIdentifiers?.contains(fileID) == true {
                                        try await store.waitForSystemReleaseConfirmation(ReleaseIssue(actionID: id, itemID: fileID,
                                            token: batch.token, relativePath: file.relativePath, reason: .uploadConfirmation)
                                            .withSystemStatus(self.systemUploadStatusDetails[fileID] ?? "仍有待确认的元数据或正文"))
                                        continue
                                    }
                                    try await self.evictAfterPolicyRefresh(file, actionID: id, token: batch.token, store: store, manager: manager, rootURL: rootURL)
                                    let visibleURL = try await manager.boundedUserVisibleURL(for: .init(file.id))
                                    if let protection = try ReleaseTargetValidator.protection(root: rootURL, relativePath: file.relativePath, visibleURL: visibleURL) { throw protection }
                                    try await EvictionCompletionVerifier.waitUntilEvicted {
                                        try await Task.detached(priority: .utility) {
                                            try EvictionCompletionVerifier.isDataless(at: visibleURL)
                                        }.value
                                    }
                                }
                                guard try await store.availabilityActionToken(itemID: id, kind: "release") == batch.token,
                                      try await store.item(id: fileID)?.availabilityPolicy == .cloudOnly else { continue }
                                observedEvicted.append(fileID)
                                verifiedPaths[fileID] = file.relativePath
                                verifiedItems[fileID] = file
                                released.append(fileID)
                            } catch AvailabilityWorkError.stale { continue }
                            catch is CancellationError { throw CancellationError() }
                            catch let protection as ReleaseTargetProtection {
                                let issue = ReleaseIssue(actionID: id, itemID: fileID, token: batch.token,
                                    relativePath: file.relativePath, reason: protection.reason, detail: protection.detail)
                                    .withSystemStatus(self?.systemUploadPendingIdentifiers?.contains(fileID) == true
                                        ? (self?.systemUploadStatusDetails[fileID] ?? "仍有待确认的元数据或正文") : nil)
                                try await store.holdReleaseForProtection(issue)
                            }
                            catch {
                                let path = rootURL.appendingPathComponent(file.relativePath)
                                let links = ReleaseFailureClassifier.linkCount(at: path)
                                let (reason, failure) = ReleaseFailureClassifier.classify(error, linkCount: links)
                                let issue = ReleaseIssue(actionID: id, itemID: fileID, token: batch.token,
                                    relativePath: file.relativePath, reason: reason, errorDomain: failure.domain,
                                    errorCode: failure.code, detail: failure.localizedDescription
                                        + (links > 1 ? "；检测到 \(links) 个硬链接，未断开链接" : ""))
                                if reason == .uploadConfirmation {
                                    try await store.waitForSystemReleaseConfirmation(issue)
                                } else {
                                    try await store.recordReleaseFailure(actionID: id, itemID: fileID, token: batch.token, error: String(reflecting: error))
                                    try await store.recordReleaseIssue(issue)
                                }
                            }
                        }
                        // One local observation transaction and one reliable
                        // change signal per batch, not a working-set burst for
                        // every already-cloud-only entry in the NAS manifest.
                        if try await store.availabilityActionToken(itemID: id, kind: "release") == batch.token {
                            let verifiedSet = Set(observedEvicted)
                            let changed = try await store.recordReleaseBatch(actionID: id, token: batch.token,
                                verifiedIDs: observedEvicted, skippedIDs: released.filter { !verifiedSet.contains($0) },
                                observationRevision: observationRevision, verifiedPaths: verifiedPaths, verifiedItems: verifiedItems)
                            if !changed.isEmpty {
                                try await Self.signalLocalPresenceChanges(changed, store: store, manager: manager)
                            }
                        }
                        if try await store.releaseSpaceIsComplete(itemID: id, token: batch.token) {
                            let failures = try await store.releaseSpaceTerminalFailureCount(actionID: id, token: batch.token)
                            try await store.finishReleaseSpaceAction(itemID: id, token: batch.token, failureCount: failures)
                            if failures > 0 {
                                let text = "其余空间已释放，\(failures) 项未释放"
                                self?.releaseCompletionNote = (text, Date().addingTimeInterval(60))
                            }
                        } else {
                            let progress = try await store.releaseProgress(actionID: id)
                            self?.availabilityActionMessage = progress?.statusText
                            if batch.ids.isEmpty {
                                try await store.deferAvailabilityAction(itemID: id, kind: "release", token: batch.token, failed: false)
                            }
                        }
                    }
                    if releases.isEmpty {
                        if let note = self?.releaseCompletionNote, Date() < note.until {
                            self?.availabilityActionMessage = note.text
                        } else { self?.availabilityActionMessage = nil }
                    }
                    // Small scheduling yield while making progress. Deferred
                    // retries are independently indexed and exponentially backed off.
                    try await Task.sleep(for: .milliseconds(releases.isEmpty ? 2_000 : 250))
                } catch is CancellationError { return }
                catch {
                    self?.availabilityActionMessage = "空间操作等待恢复：" + error.localizedDescription
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                }
            }
        }
    }

    /// A working-set notification alone may leave an already open Finder
    /// directory displaying its cached item. Publish verified presence to the
    /// visible directory chain as well, after its durable journal commit.
    /// Finder Quick Actions cannot take the database writer lock while the
    /// menu app or File Provider is busy. They leave small intent files; this
    /// loop imports them on its next pass and retries if the writer is busy.
    private func importPendingReleaseIntents(store: MetadataStore) async {
        do {
            let (intents, malformed) = try ReleaseIntentQueue.pending()
            for url in malformed { ReleaseIntentQueue.remove(url) }
            for entry in intents {
                do {
                    _ = try await store.queueReleaseAfterUpload(
                        itemID: entry.intent.itemID,
                        relativePath: entry.intent.relativePath,
                        now: entry.intent.createdAt
                    )
                    ReleaseIntentQueue.remove(entry.url)
                } catch {
                    NSLog("BinDrive release intent import deferred: %@", error.localizedDescription)
                }
            }
        } catch {
            NSLog("BinDrive release intent scan failed: %@", error.localizedDescription)
        }
    }

    private static func signalLocalPresenceChanges(
        _ identifiers: [String], store: MetadataStore, manager: NSFileProviderManager
    ) async throws {
        let rootID = try await store.rootID()
        var parents = Set<String>()
        for id in identifiers {
            var parent = try await store.item(id: id)?.parentID
            while let current = parent, parents.insert(current).inserted {
                if current == rootID { break }
                parent = try await store.item(id: current)?.parentID
            }
        }
        var failure: Error?
        for parent in parents.sorted() {
            let target: NSFileProviderItemIdentifier = parent == rootID ? .rootContainer : .init(parent)
            do { try await BoundedCallback.wait { manager.signalEnumerator(for: target, completionHandler: $0) } }
            catch { if failure == nil { failure = error } }
        }
        do { try await BoundedCallback.wait { manager.signalEnumerator(for: .workingSet, completionHandler: $0) } }
        catch { if failure == nil { failure = error } }
        if let failure { throw failure }
    }

    private enum AvailabilityWorkError: Error { case stale }

    private func evictAfterPolicyRefresh(
        _ file: RemoteDriveItem,
        actionID: String,
        token: Double,
        store: MetadataStore,
        manager: NSFileProviderManager,
        rootURL: URL
    ) async throws {
        let identifier = NSFileProviderItemIdentifier(file.id)
        let rootID = try await store.rootID()
        let parent: NSFileProviderItemIdentifier = file.parentID == rootID
            ? .rootContainer : .init(file.parentID ?? rootID ?? "")
        try await PolicyRefreshEviction.perform(refresh: {
            try await BoundedCallback.wait { manager.signalEnumerator(for: parent, completionHandler: $0) }
            try await BoundedCallback.wait { manager.signalEnumerator(for: .workingSet, completionHandler: $0) }
        }, evict: {
            try Task.checkCancellation()
            guard try await store.availabilityWorkIsCurrent(file, actionID: actionID, kind: "release", token: token) else {
                throw AvailabilityWorkError.stale
            }
            let visibleURL = try await manager.boundedUserVisibleURL(for: identifier)
            if let protection = try ReleaseTargetValidator.protection(root: rootURL, relativePath: file.relativePath, visibleURL: visibleURL) { throw protection }
            try await BoundedCallback.wait { manager.evictItem(identifier: identifier, completionHandler: $0) }
        })
    }

    private func startPinnedFileRepair(manager: NSFileProviderManager) {
        guard pinnedFileRepairTasks.isEmpty else { return }
        let pinStoreProvider = PinnedRepairStoreProvider()
        // Coordinated reads occupy File Provider jobs before our extension's
        // admission controller can see a foreground open. Do not equate the
        // transport connection budget with the number of eager pin readers.
        // Keep one bounded background reader. Native automatic requests have
        // their own callback, so two app readers could occupy the remaining
        // system jobs before an explicit open can even enter our extension.
        pinnedFileRepairTasks = (0..<1).map { _ in
            Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        guard self?.isPaused == false, self?.transportReady == true,
                              self?.materializedSnapshotReady == true else {
                            try await Task.sleep(for: .seconds(5)); continue
                        }
                        let pinStore = try await pinStoreProvider.store()
                        let candidates = try await pinStore.reserveMissingPinnedFiles(limit: 1)
                        for candidate in candidates {
                            do {
                                try Task.checkCancellation()
                                guard let expected = try await pinStore.item(id: candidate.remoteID),
                                      expected.availabilityPolicy == .keepDownloaded,
                                      expected.relativePath == candidate.relativePath,
                                      expected.size == candidate.expectedSize,
                                      candidate.attempt?.expectedETag == expected.eTag,
                                      candidate.attempt?.expectedCTag == expected.cTag else { continue }
                                let id = NSFileProviderItemIdentifier(candidate.remoteID)
                                // Acknowledgement only schedules the actual file. It
                                // does not prove completion or recursive materialization.
                                let url = try await Self.pinnedRepairRequests.request(key: candidate.remoteID, maximumForCaller: 1) { completion in
                                    PinnedSystemDownload.start(download: { @Sendable callback in
                                        manager.requestDownloadForItem(withIdentifier: id, completionHandler: callback)
                                    }, resolve: { @Sendable callback in
                                        manager.getUserVisibleURL(for: id, completionHandler: callback)
                                    }, completion: completion)
                                }
                                try await PinnedFileMaterializer(url: url, expectedSize: candidate.expectedSize).materialize()
                                try Task.checkCancellation()
                                if let attempt = candidate.attempt,
                                   try await pinStore.recordVerifiedHydration(attempt: attempt, bytes: candidate.expectedSize) {
                                    try await Self.signalLocalPresenceChanges([candidate.remoteID], store: pinStore, manager: manager)
                                }
                            } catch is CancellationError { return }
                            catch is OutstandingSystemRequestCoordinator<URL>.AdmissionError {
                                if let attempt = candidate.attempt { _ = try? await pinStore.deferHydrationAttempt(attempt) }
                                // System backpressure is not a file failure; avoid cycling
                                // every queued item while an OS callback is outstanding.
                                try? await Task.sleep(for: .seconds(15))
                            }
                            catch {
                                if let attempt = candidate.attempt {
                                    _ = try? await pinStore.markHydrationFailed(attempt: attempt, error: error.localizedDescription)
                                }
                            }
                        }
                        try await Task.sleep(for: .seconds(candidates.isEmpty ? 15 : 1))
                    } catch is CancellationError { return }
                    catch {
                        self?.reportTelemetryFailure(error, source: "本地保留补下载")
                        do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    }
                }
            }
        }
    }

    private func startKeepDownloadedDiscovery(service: SynologyNASService, store: MetadataStore) {
        startAvailabilityActions(store: store, service: service)
        guard keepDownloadedDiscoveryTask == nil,
              nasIndexBuildInProgress == false,
              let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        keepDownloadedDiscoveryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.keepDownloadedDiscoveryTask = nil
                self.keepDownloadedDiscoveryInProgress = false
            }
            do {
                try await manager.signalEnumerator(for: .rootContainer)
                while !Task.isCancelled {
                    if self.isPaused {
                        try await Task.sleep(for: .seconds(1))
                        continue
                    }
                    _ = try await store.prepareDirectoryDiscoveryQueueIfNeeded()
                    let candidates = try await store.reserveDirectoryDiscoveryCandidates(limit: 6)
                    if candidates.isEmpty {
                        self.keepDownloadedDiscoveryInProgress = false
                        // Keep listening for a new pin without tying it to the
                        // hourly NAS manifest poll or rebuilding the queue.
                        try await Task.sleep(for: .seconds(5))
                        continue
                    }
                    self.keepDownloadedDiscoveryInProgress = true
                    await self.materializeKeepDownloadedDirectories(
                        candidates,
                        manager: manager,
                        service: service,
                        store: store
                    )
                    self.keepDownloadedDiscoveryInProgress = false
                }
            } catch {
                // The local index remains usable. Hydration failures surface in
                // transfer state and must not replace the directory-index status.
            }
        }
    }

    private func startMaterializedTelemetry() {
        // Per-item verification runs independently of potentially slow full scans.
        localPresenceTask = Task { [weak self] in
            var store: MetadataStore?
            var lastActivityMaintenance = Date.distantPast
            while !Task.isCancelled {
                do {
                    if store == nil { store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(domainIdentifier: BinDrivePaths.nasDomainIdentifier)) }
                    if let store, let manager = NSFileProviderManager(for: Self.nasDomain) {
                        // Activity maintenance takes a database write lock and
                        // handles stale records measured in hours or days. It
                        // need not compete with uploads every verification tick.
                        if Date().timeIntervalSince(lastActivityMaintenance) >= 60 {
                            try await store.reconcileActivityState()
                            lastActivityMaintenance = Date()
                        }
                        try await self?.verifyRecentLocalPresence(store: store, manager: manager)
                    }
                } catch {
                    if Task.isCancelled { break }
                    store = nil
                }
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
            }
        }

        // A single buffered consumer prevents overlapping snapshots from
        // restoring stale local state after an eviction or download.
        let (updates, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        materializedUpdates = continuation
        materializedNotificationObserver = NotificationCenter.default.addObserver(
            forName: .fileProviderMaterializedSetDidChange, object: nil, queue: nil
        ) { _ in continuation.yield(()) }
        materializedPollTask = Task {
            // Register for system materialization notifications even while NAS
            // configuration is retrying. Periodic reconciliation is a fallback.
            _ = await Self.domains()
            continuation.yield(())
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { break }
                continuation.yield(())
            }
        }
        materializedTelemetryTask = Task { [weak self] in
            var store: MetadataStore?
            var tracker: MaterializedSetTracker?
            var enumerationRetryDelay: Double = 0
            // Domain registration/root resolution and the upload controller
            // must get a startup window before optional whole-set telemetry.
            var nextRead = ContinuousClock.now.advanced(by: .seconds(30))
            for await _ in updates {
                if Task.isCancelled { break }
                do {
                    try await Task.sleep(until: nextRead, clock: .continuous)
                    nextRead = ContinuousClock.now.advanced(by: .seconds(self?.hasActiveFileTransfer == true ? 15 : 30))
                    guard let manager = NSFileProviderManager(for: Self.nasDomain) else { continue }
                    if store == nil {
                        store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(
                            domainIdentifier: BinDrivePaths.nasDomainIdentifier
                        ))
                    }
                    guard let store else { continue }
                    if tracker == nil { tracker = MaterializedSetTracker { manager.enumeratorForMaterializedItems() } }
                    guard let tracker else { continue }
                    // A very large File Provider domain can delay the system's
                    // whole-set callback. Verify completed downloads through
                    // macOS's public per-URL status so their Finder badges do
                    // not wait for that scan to recover.
                    let observationRevision = try await store.localObservationRevision()
                    let snapshot = try await tracker.read()
                    enumerationRetryDelay = 0
                    // Migrate cached directory permissions through the provider
                    // change stream. Do this locally even when NAS is offline.
                    // Retry after failure; only acknowledge after signalling.
                    let permissionMigrationKey = "BinDrive.NAS.directoryTraverse.v1"
                    if !UserDefaults.standard.bool(forKey: permissionMigrationKey),
                       !snapshot.directoryIdentifiers.isEmpty {
                        let directoryIDs = Array(Set(snapshot.directoryIdentifiers)).filter {
                            $0 != NSFileProviderItemIdentifier.rootContainer.rawValue
                        }
                        for start in stride(from: 0, to: directoryIDs.count, by: 2_000) {
                            let end = min(start + 2_000, directoryIDs.count)
                            _ = try await store.recordRemoteChangeIDs(Array(directoryIDs[start..<end]))
                        }
                        try await manager.signalEnumerator(for: .workingSet)
                        UserDefaults.standard.set(true, forKey: permissionMigrationKey)
                    }
                    guard let retained = await self?.residentFilesMissingFromSnapshot(
                        snapshot, store: store, manager: manager) else { continue }
                    var changedIDs = try await store.replaceLocalMaterializedSet(
                        fileIDs: Array(Set(snapshot.fileIdentifiers).union(retained)),
                        directoryIDs: snapshot.directoryIdentifiers,
                        observationRevision: observationRevision,
                        recentGraceInterval: 60
                    )
                    self?.materializedSnapshotReady = true
                    let badgeMigrationKey = "BinDrive.NAS.badgeArtwork.v1"
                    let migrateBadges = !UserDefaults.standard.bool(forKey: badgeMigrationKey)
                    if migrateBadges {
                        changedIDs = Array(Set(changedIDs + snapshot.fileIdentifiers + snapshot.directoryIdentifiers))
                    }
                    // Ordinary materialization changes are journaled atomically
                    // by the store; only the one-off artwork migration needs replay.
                    if migrateBadges {
                        for start in stride(from: 0, to: changedIDs.count, by: 2_000) {
                            let end = min(start + 2_000, changedIDs.count)
                            _ = try await store.recordRemoteChangeIDs(Array(changedIDs[start..<end]))
                        }
                    }
                    if !changedIDs.isEmpty {
                        try await manager.signalEnumerator(for: .workingSet)
                        // Refresh containing directories for actually changed metadata.
                        // The first artwork migration uses workingSet to avoid a global folder storm.
                        if !migrateBadges {
                            var parents = Set<String>()
                            for id in changedIDs {
                                if let parent = try await store.item(id: id)?.parentID { parents.insert(parent) }
                            }
                            let rootID = try await store.rootID()
                            for parent in parents {
                                try await manager.signalEnumerator(for: parent == rootID ? .rootContainer : .init(parent))
                            }
                        }
                    }
                    if migrateBadges { UserDefaults.standard.set(true, forKey: badgeMigrationKey) }
                    let summary = try await store.currentLocalMaterializedSummary()
                    self?.nasIndexedItemCount = try await store.currentSnapshot().items
                    self?.localDownloadedFileCount = summary.fileCount
                    self?.localDownloadedBytes = summary.totalBytes
                    self?.overallDownloadProgress = try await store.pinnedDownloadProgress()
                    self?.telemetryErrors.removeValue(forKey: "本地副本统计")
                } catch {
                    if Task.isCancelled { break }
                    enumerationRetryDelay = min(300, max(30, enumerationRetryDelay * 2))
                    nextRead = ContinuousClock.now.advanced(by: .seconds(enumerationRetryDelay))
                    store = nil
                    self?.reportTelemetryFailure(error, source: "本地副本统计")
                }
            }
        }
    }

    /// macOS can answer the materialized-items enumeration with a near-empty set
    /// after fileproviderd loses its replica. The files are still on the volume,
    /// so residency has to be re-proven from the filesystem rather than deleted
    /// along with the snapshot. Without this the dashboard reported 0 of 450
    /// downloaded files and hydration re-queued content that was already here.
    private func residentFilesMissingFromSnapshot(
        _ snapshot: MaterializedSetSnapshot,
        store: MetadataStore,
        manager: NSFileProviderManager
    ) async -> [String]? {
        // An unreadable stored set is not evidence that nothing was downloaded.
        // Returning nil makes the caller skip the replacement for this cycle.
        guard let stored = try? await store.localMaterializedFileRows() else { return nil }
        // Rows can already be gone when the replica reset happened earlier in
        // this session. Nothing is left to retain, so rebuild residency from the
        // volume instead of accepting the empty snapshot as the truth.
        if stored.isEmpty {
            await restoreResidencyFromDisk(store: store, manager: manager)
            return nil
        }
        let incoming = Set(snapshot.fileIdentifiers)
        let dropped = stored.filter { !incoming.contains($0.id) && !$0.relativePath.isEmpty }
        guard !dropped.isEmpty else { return [] }
        let verifyLimit = 2_000
        guard let root = try? await BoundedValueCallback<URL>.wait(seconds: 5, start: { completion in
            manager.getUserVisibleURL(for: .rootContainer, completionHandler: completion)
        }) else {
            // No root to check against: keep the rows rather than assert eviction.
            return dropped.map(\.id)
        }
        var retained: [String] = []
        for (offset, row) in dropped.enumerated() {
            if Task.isCancelled { break }
            // Beyond the ceiling keep the row unverified. Retaining a stale row
            // is recoverable; deleting a row for a real local file is not.
            if offset >= verifyLimit { retained.append(row.id); continue }
            let observed = LocalInventory.inspect(root: root, relativePath: row.relativePath)
            if observed.status == "present", observed.presence == LocalPresence.materialized {
                retained.append(row.id)
            }
        }
        if !retained.isEmpty {
            _ = try? await store.markResidentItemsHydrated(retained)
            NSLog("BinDrive materialized set shrank to %ld files; kept %ld verified on disk",
                  incoming.count, retained.count)
        }
        return retained
    }

    /// Rebuild the physically-present set from the volume after the system lost
    /// its own bookkeeping. Only items the app already treats as keep-downloaded
    /// (or whose hydration completed) are considered, and each one is checked
    /// without requesting content, so this never triggers a download.
    private func restoreResidencyFromDisk(store: MetadataStore, manager: NSFileProviderManager) async {
        guard Date().timeIntervalSince(lastResidencyRepairAt) >= 300 else { return }
        lastResidencyRepairAt = Date()
        guard let identifiers = try? await store.localStatusVerificationCandidates(
            limit: 2_000, offset: residencyRepairOffset, recentOnly: false), !identifiers.isEmpty else {
            residencyRepairOffset = 0
            return
        }
        residencyRepairOffset = identifiers.count < 2_000 ? 0 : residencyRepairOffset + identifiers.count
        guard let root = try? await BoundedValueCallback<URL>.wait(seconds: 5, start: { completion in
            manager.getUserVisibleURL(for: .rootContainer, completionHandler: completion)
        }) else { return }
        var confirmed: [RemoteDriveItem] = []
        for identifier in identifiers {
            if Task.isCancelled { break }
            guard let item = try? await store.item(id: identifier), !item.isFolder else { continue }
            let observed = LocalInventory.inspect(root: root, relativePath: item.fileProviderRelativePath)
            if observed.status == "present", observed.presence == LocalPresence.materialized {
                confirmed.append(item)
            }
        }
        guard !confirmed.isEmpty, let revision = try? await store.localObservationRevision() else { return }
        let recorded = (try? await store.recordVerifiedLocalFilesIfCurrent(confirmed, observationRevision: revision)) ?? []
        if !recorded.isEmpty {
            _ = try? await store.markResidentItemsHydrated(recorded)
            NSLog("BinDrive residency restored from disk: %ld of %ld checked", recorded.count, identifiers.count)
            try? await manager.signalEnumerator(for: .workingSet)
        }
    }

    private func verifyRecentLocalPresence(
        store: MetadataStore,
        manager: NSFileProviderManager
    ) async throws {
        let candidates = try await store.localStatusVerificationCandidates(limit: 32, offset: localPresenceOffset, recentOnly: true)
        guard !candidates.isEmpty else { localPresenceOffset = 0; return }
        let observationRevision = try await store.localObservationRevision()
        var confirmed: [RemoteDriveItem] = []
        for identifier in candidates {
            try Task.checkCancellation()
            guard let expected = try await store.item(id: identifier), !expected.isFolder,
                let url = try? await manager.boundedUserVisibleURL(
                for: NSFileProviderItemIdentifier(identifier)
            ) else { continue }
            // URL resource values can synchronously call fileproviderd. This
            // observation must not block the menu/UI actor or its lifecycle.
            let currentLocalBody = try? await LocalFileWork.run {
                let values = try url.resourceValues(forKeys: [
                    .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
                ])
                guard values.isUbiquitousItem == true,
                      values.ubiquitousItemDownloadingStatus == .current else { return false }
                return try EvictionCompletionVerifier.hasLocalBody(at: url)
            }
            guard currentLocalBody == true else { continue }
            confirmed.append(expected)
        }
        let changed = try await store.recordVerifiedLocalFilesIfCurrent(
            confirmed, observationRevision: observationRevision
        )
        // Successful items leave the candidate list; advance only past the
        // ones still in it so large batches cannot skip their next page.
        let accepted = Set(changed).intersection(candidates).count
        localPresenceOffset = candidates.count < 32 ? 0 : localPresenceOffset + candidates.count - accepted
        guard !changed.isEmpty else { return }
        let summary = try await store.currentLocalMaterializedSummary()
        localDownloadedFileCount = summary.fileCount
        localDownloadedBytes = summary.totalBytes
        overallDownloadProgress = try await store.pinnedDownloadProgress()
        try await manager.signalEnumerator(for: .workingSet)
        let rootID = try await store.rootID()
        var parents = Set<String>()
        for identifier in changed {
            if let parent = try await store.item(id: identifier)?.parentID { parents.insert(parent) }
        }
        for parent in parents {
            try? await manager.signalEnumerator(
                for: parent == rootID ? .rootContainer : .init(parent)
            )
        }
    }

    /// A new manifest may change a small set of already-open Finder folders.
    /// Refresh those parents; a full 40k-directory signal storm would delay
    /// normal navigation more than the index import itself.
    private func refreshChangedMaterializedDirectories(
        store: MetadataStore, after revision: Int
    ) async {
        guard let manager = NSFileProviderManager(for: Self.nasDomain),
              let identifiers = try? await store.changedMaterializedDirectoryIDs(
                after: revision, limit: 512
              ) else { return }
        for identifier in identifiers {
            try? await manager.signalEnumerator(for: .init(identifier))
        }
        try? await manager.signalEnumerator(for: .workingSet)
    }

    /// Re-publish incomplete pinned files and migrate only materialized pinned
    /// folders to the lazy folder policy. A working-set delta updates their
    /// metadata without opening every parent directory in Finder.
    private func refreshCloudOnlyDownloadPolicy(store: MetadataStore) async {
        let key = "BinDrive.NAS.cloudOnlyEvictOnRemoteUpdate.v1"
        guard !UserDefaults.standard.bool(forKey: key),
              let manager = NSFileProviderManager(for: Self.nasDomain) else { return }
        do {
            let ids = try await store.cloudOnlyDownloadPolicyMigrationCandidates()
            for start in stride(from: 0, to: ids.count, by: 200) {
                _ = try await store.recordRemoteChangeIDs(Array(ids[start..<min(start + 200, ids.count)]))
            }
            try await manager.signalEnumerator(for: .workingSet)
            UserDefaults.standard.set(true, forKey: key)
            NSLog("BinDrive cloud-only content policy migrated %ld downloaded items", ids.count)
        } catch {
            NSLog("BinDrive cloud-only content policy migration deferred: %@", error.localizedDescription)
        }
    }

    private func refreshIncompletePinnedContentPolicies(store: MetadataStore) async {
        guard let manager = NSFileProviderManager(for: Self.nasDomain),
              var identifiers = try? await store.localStatusVerificationCandidates() else { return }
        let migrationKey = "BinDrive.NAS.folderLazyPolicy.v1"
        let migrateFolders = !UserDefaults.standard.bool(forKey: migrationKey)
        if migrateFolders,
           let folders = try? await store.materializedPinnedFolderIDs() {
            identifiers.append(contentsOf: folders)
        }
        identifiers = Array(Set(identifiers))
        guard !identifiers.isEmpty else { return }
        do {
            for start in stride(from: 0, to: identifiers.count, by: 2_000) {
                _ = try await store.recordRemoteChangeIDs(
                    Array(identifiers[start..<min(start + 2_000, identifiers.count)])
                )
            }
            try await manager.signalEnumerator(for: .workingSet)
            if migrateFolders { UserDefaults.standard.set(true, forKey: migrationKey) }
        } catch {
            // Keep the migration pending so a later reconnect can retry.
        }
    }

    private func materializeKeepDownloadedDirectories(
        _ candidates: [DirectoryDiscoveryCandidate],
        manager: NSFileProviderManager,
        service: SynologyNASService,
        store: MetadataStore
    ) async {
        let manifestIsAvailable: Bool
        if (try? SyncWriterFence.production().state().mode) == .kernel {
            // Kernel owns the authenticated NAS namespace. The availability
            // worker only exposes its claimed catalog through system APIs.
            manifestIsAvailable = true
        } else {
            manifestIsAvailable = (try? await hasFreshNASIndex(store: store)) == true
        }
        await withTaskGroup(of: Void.self) { group in
            for candidate in candidates {
                group.addTask {
                    do {
                        guard let folder = try await store.item(id: candidate.remoteID),
                              folder.isFolder else {
                            throw NASAppError.missingPlaceholderDirectory(candidate.relativePath)
                        }
                        if !manifestIsAvailable {
                            let remoteChildren = try await service.listChildren(of: folder).filter {
                                !$0.name.contains(".bindrive-partial-") &&
                                !$0.name.contains(".bindrive-resumable-")
                            }
                            _ = try await store.mergeRemoteChildrenForDiscovery(
                                remoteChildren,
                                parentID: candidate.remoteID
                            )
                        }
                        let identifier = NSFileProviderItemIdentifier(candidate.remoteID)
                        let url = try await manager.boundedUserVisibleURL(for: identifier)
                        let expectedNames = Set(try await store.children(
                            parentID: candidate.remoteID, offset: 0, limit: Int.max
                        ).map(\.name))
                        let expectedChildren = expectedNames.count
                        var visibleChildren = -1
                        for attempt in 0..<5 {
                            try await manager.signalEnumerator(for: identifier)
                            try await Task.sleep(for: .milliseconds(100 * (attempt + 1)))
                            visibleChildren = try await Task.detached(priority: .utility) {
                                let accessed = url.startAccessingSecurityScopedResource()
                                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                                return try Self.visibleExpectedChildCount(at: url, expectedNames: expectedNames)
                            }.value
                            if visibleChildren == expectedChildren { break }
                        }
                        guard visibleChildren == expectedChildren else {
                            throw NASAppError.incompletePlaceholderEnumeration(
                                path: candidate.relativePath,
                                expected: expectedChildren,
                                visible: visibleChildren
                            )
                        }
                        try await store.markDirectoryDiscoveryCompleted(remoteID: candidate.remoteID)
                    } catch SynologyNASError.api(let code) where code == 408 {
                        // One failed listing is not a deletion receipt. A move,
                        // transient NAS failure, or stale parent can all make
                        // this path temporarily unavailable. Preserve the
                        // namespace and retry through the discovery queue.
                        try? await store.markDirectoryDiscoveryFailed(
                            remoteID: candidate.remoteID,
                            error: "NAS 目录暂不可用，已保留目录并等待核对"
                        )
                    } catch {
                        try? await store.markDirectoryDiscoveryFailed(
                            remoteID: candidate.remoteID,
                            error: error.localizedDescription
                        )
                    }
                }
            }
        }
    }

    nonisolated static func visibleExpectedChildCount(at url: URL, expectedNames: Set<String>) throws -> Int {
        let visibleNames = Set(try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil, options: []
        ).map(\.lastPathComponent))
        // Finder creates .DS_Store and local uploads may precede the NAS index.
        // Extra entries must not block descendants, or hide a missing expected item.
        return expectedNames.intersection(visibleNames).count
    }

    private func startSystemSyncTelemetry() {
        systemSyncTelemetryTask = Task { [weak self] in
            // Coalesce notifications with a bounded fallback. No per-file timer
            // or subtree walk; only structured waiting rows are reconsidered.
            let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let observer = NotificationCenter.default.addObserver(forName: .fileProviderPendingSetDidChange,
                object: nil, queue: nil) { _ in continuation.yield(()) }
            let timer = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    continuation.yield(())
                }
            }
            defer {
                timer.cancel(); continuation.finish()
                NotificationCenter.default.removeObserver(observer)
            }
            // Apple's pending-set notification starts after domain discovery.
            _ = await Self.domains()
            continuation.yield(())
            var store: MetadataStore?
            var pollSchedule = NASPendingSetPollSchedule()
            var pendingTracker: PendingSetTracker?
            for await _ in events {
                if Task.isCancelled { break }
                do {
                    // Enumeration itself can emit another pending-set event.
                    // A buffered stream alone does not prevent a feedback loop:
                    // the next event can otherwise start a full query 80 ms later.
                    let delay = pollSchedule.delay(at: ProcessInfo.processInfo.systemUptime)
                    if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                    try Task.checkCancellation()
                    pollSchedule.didStart(at: ProcessInfo.processInfo.systemUptime)
                    defer { pollSchedule.didFinish(at: ProcessInfo.processInfo.systemUptime) }
                    guard self?.nasDomainEnabled == true,
                          let manager = NSFileProviderManager(for: Self.nasDomain) else {
                        pendingTracker = nil
                        self?.systemPendingCount = nil
                        self?.systemPendingIdentifiers = nil
                        self?.systemUploadPendingIdentifiers = nil
                        self?.systemUploadStatusDetails = [:]
                        self?.systemPendingObservedAt = nil
                        self?.systemDownloadProgress = nil
                        self?.systemUploadProgress = nil
                        continue
                    }
                    if self?.systemDownloadProgress == nil {
                        self?.systemDownloadProgress = manager.globalProgress(for: .downloading)
                        self?.systemUploadProgress = manager.globalProgress(for: .uploading)
                    }
                    if pendingTracker == nil { pendingTracker = PendingSetTracker { manager.enumeratorForPendingItems() } }
                    guard let pendingTracker else { continue }
                    let reader = try await pendingTracker.read(timeoutSeconds: 20)
                    pollSchedule.didSucceed(isCapped: reader.isMaximumSizeReached)
                    let identifiers = Set(reader.snapshot.identifiers)
                    try Task.checkCancellation()
                    self?.systemPendingCount = identifiers.count
                    self?.systemPendingIdentifiers = identifiers
                    self?.systemUploadPendingIdentifiers = reader.knownUploadingIdentifiers
                    self?.systemUploadStatusDetails = reader.uploadStatusDetails
                    self?.systemPendingCountIsLimited = reader.isMaximumSizeReached
                    self?.systemPendingObservedAt = Date()
                    if store == nil { store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL()) }
                    if let store {
                        // Retire old child/parent intents even while the same
                        // native item remains pending; no local-absence publish.
                        _ = try await store.retireSupersededReleaseIssues()
                        for old in try await store.legacyReleaseIssues() {
                            _ = try await store.recordReleaseIssue(old)
                        }
                        let rootURL = try await manager.boundedUserVisibleURL(for: .rootContainer)
                        for issue in try await store.releaseIssues(limit: Int(Int32.max)) {
                            var protection = try ReleaseTargetValidator.protection(root: rootURL, relativePath: issue.relativePath)
                            if protection == nil {
                                let visibleURL = try await manager.boundedUserVisibleURL(for: .init(issue.itemID))
                                protection = try ReleaseTargetValidator.protection(root: rootURL, relativePath: issue.relativePath, visibleURL: visibleURL)
                            }
                            let status = reader.knownUploadingIdentifiers.contains(issue.itemID)
                                ? (reader.uploadStatusDetails[issue.itemID] ?? "仍有待确认的元数据或正文") : nil
                            if let protection {
                                try await store.holdReleaseForProtection(ReleaseIssue(actionID: issue.actionID,
                                    itemID: issue.itemID, token: issue.token, relativePath: issue.relativePath,
                                    reason: protection.reason, detail: protection.detail).withSystemStatus(status))
                            } else if reader.knownUploadingIdentifiers.contains(issue.itemID) {
                                try await store.waitForSystemReleaseConfirmation(ReleaseIssue(actionID: issue.actionID,
                                    itemID: issue.itemID, token: issue.token, relativePath: issue.relativePath,
                                    reason: .uploadConfirmation, errorDomain: issue.errorDomain,
                                    errorCode: issue.errorCode, detail: issue.detail).withSystemStatus(status))
                            } else if !reader.isMaximumSizeReached,
                                      issue.reason == .hardLinksObserved || issue.reason == .pathIdentityMismatch {
                                try await store.resumeProtectedRelease(issue)
                            }
                        }
                        let resumed = try await store.resumeSystemConfirmedReleases(pendingIDs: reader.uploadConfirmationPendingIdentifiers,
                            snapshotIsComplete: !reader.isMaximumSizeReached)
                        if resumed > 0 { NSLog("BinDrive release resumed after native sync confirmation: %ld item(s)", resumed) }
                    }
                    self?.clearTelemetryFailure(source: "系统同步状态")
                } catch {
                    if Task.isCancelled { break }
                    pollSchedule.didFail(at: ProcessInfo.processInfo.systemUptime)
                    store = nil
                    self?.systemPendingCount = nil
                    self?.systemPendingIdentifiers = nil
                        self?.systemUploadPendingIdentifiers = nil
                        self?.systemUploadStatusDetails = [:]
                    self?.systemPendingObservedAt = nil
                    self?.reportTelemetryFailure(error, source: "系统同步状态")
                }
            }
        }
    }

    private func startTelemetry() {
        telemetryTask = Task { [weak self] in
            var previous: [String: (Int64, Date)] = [:]
            var lastProgressRefresh = Date.distantPast
            // Opening the SQLite store used to happen once per second here.
            // Reuse one handle and rebuild it only after a failure.
            var store: MetadataStore?
            while !Task.isCancelled {
                do {
                    if store == nil {
                        store = try await MetadataStore.open(databaseURL: BinDrivePaths.metadataDatabaseURL(
                            domainIdentifier: BinDrivePaths.nasDomainIdentifier
                        ), readOnly: true)
                    }
                    guard let store else { continue }
                    let downloads = try await store.recentTransfers(direction: .download, limit: 30)
                    let uploads = try await store.recentTransfers(direction: .upload, limit: 30)
                    let current = try await store.transfersForFileProviderBadges(includeCompleted: false)
                    self?.currentTransfers = current
                    var summary = try await store.pendingTransferSummary()
                    // The backlog scan touches the journal database; recompute
                    // it once a minute instead of on every dashboard tick.
                    if Date().timeIntervalSince(self?.lastBacklogRead ?? .distantPast) >= 60,
                       let storage = try? BinDrivePaths.localUploadDirectoryURL(),
                       let backlog = LocalUploadBacklog.summary(storageDirectory: storage) {
                        self?.lastBacklogRead = Date()
                        self?.cachedBacklog = backlog
                    }
                    if let backlog = self?.cachedBacklog {
                        // The journal holds files macOS already handed us but
                        // no lane has started; without them the dashboard hides
                        // most of the real backlog.
                        summary = summary.addingQueuedUploads(files: backlog.files, bytes: backlog.bytes)
                    }
                    self?.pendingTransferSummary = summary
                    var namespaceActivities = try await store.recentNamespaceActivities(limit: 30)
                    let prefix = "kernel:"
                    let ids = namespaceActivities.filter { $0.kind == .delete && $0.status == .failed && $0.id.hasPrefix(prefix) }
                        .map { String($0.id.dropFirst(prefix.count)) }
                    if !ids.isEmpty, let held = try? await self?.localUploadRuntime?.heldDeletionIDs(ids) {
                        for index in namespaceActivities.indices where namespaceActivities[index].kind == .delete {
                            let id = namespaceActivities[index].id
                            namespaceActivities[index].isHeldForReview = id.hasPrefix(prefix) && held.contains(String(id.dropFirst(prefix.count)))
                        }
                    }
                    let now = Date()
                    self?.systemTransferInProgress = [self?.systemDownloadProgress, self?.systemUploadProgress]
                        .compactMap { $0 }.contains { !$0.isFinished && !$0.isCancelled }
                    // 看板数字直接读数据库，不再等“物化集合枚举”。那个枚举在
                    // 几十万项时会超时，导致「保留本地 / 目录索引 / 本地已下载」
                    // 永远停在核对中。
                    if now.timeIntervalSince(lastProgressRefresh) >= 10 {
                        self?.overallDownloadProgress = try await store.pinnedDownloadProgress()
                        self?.nasIndexedItemCount = try await store.currentSnapshot().items
                        self?.nasIndexedTotalBytes = try? await store.totalIndexedFileBytes()
                        let materialized = try await store.currentLocalMaterializedSummary()
                        self?.localDownloadedFileCount = materialized.fileCount
                        self?.localDownloadedBytes = materialized.totalBytes
                        lastProgressRefresh = now
                    }
                    func activeSpeed(_ records: [TransferRecord]) -> Int64 {
                        records.filter { $0.status == .active }.reduce(0) { total, record in
                            guard let old = previous[record.id] else { return total }
                            let seconds = max(now.timeIntervalSince(old.1), 0.1)
                            return total + max(Int64(Double(record.transferredBytes - old.0) / seconds), 0)
                        }
                    }
                    // 小文件在两次采样之间就传完了，只看“进行中”的增量会长期显示 0 KB/s；
                    // 用最近窗口内已完成字节数兜底，两者取较大值。
                    let windowStart = now.addingTimeInterval(-20)
                    let finished = (try? await store.completedTransferBytes(since: windowStart)) ?? (upload: 0, download: 0)
                    let windowSeconds = 20.0
                    let finishedUploadRate = Int64(Double(finished.upload) / windowSeconds)
                    let finishedDownloadRate = Int64(Double(finished.download) / windowSeconds)
                    self?.nasDownloadBytesPerSecond = max(activeSpeed(current.filter { $0.direction == .download }), finishedDownloadRate)
                    self?.nasUploadBytesPerSecond = max(activeSpeed(current.filter { $0.direction == .upload }), finishedUploadRate)
                    self?.nasDownloadTransfers = downloads
                    self?.nasUploadTransfers = uploads
                    self?.nasNamespaceActivities = namespaceActivities
                    self?.hasRecentTransferFailure = current.contains { $0.requiresAttention }
                    if let summary = try? await store.retainedRecoveryCopySummary() {
                        self?.recoveryCopyMessage = "已记录 \(summary.count) 份 · \(ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file))（不含旧版本副本）"
                    }
                    for record in current { previous[record.id] = (record.transferredBytes, now) }
                    let currentIDs = Set(current.map(\.id))
                    previous = previous.filter { currentIDs.contains($0.key) }
                    self?.telemetryErrors.removeValue(forKey: "传输状态")
                } catch {
                    if Task.isCancelled { break }
                    store = nil
                    self?.reportTelemetryFailure(error, source: "传输状态")
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// 外网访问开关：开 = 启动应用内 Tailscale 节点；关 = 停节点、清授权状态、
    /// 删除 runtime.json（还在用 loopback 代理的服务立刻失效，不等 20 秒自然过期）。
    func setRemoteAccessEnabled(_ enabled: Bool) {
        guard enabled != isRemoteAccessEnabled else { return }
        isRemoteAccessEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.remoteAccessEnabledDefaultsKey)
        if enabled {
            tailscaleConnectionMessage = "正在启动应用内连接"
            startTailscaleHelper()
        } else {
            tailscaleMonitorTask?.cancel()
            tailscaleMonitorTask = nil
            tailscaleRestartTask?.cancel()
            tailscaleRestartTask = nil
            tailscaleHelperProcess?.terminate()
            tailscaleHelperProcess = nil
            tailscaleAuthorizationURL = nil
            tailscaleConnectionMessage = "外网访问已关闭"
            Task.detached {
                try? await Task.sleep(for: .seconds(1))
                if let url = try? BinDrivePaths.tailscaleRuntimeURL() {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    /// 智能体 CLI（--agent-set-feature / --agent-set-remote-access）改写
    /// defaults 后发来通知，这里重读并执行与面板开关一致的启停路径。
    /// 同时回读 tailnet 地址：--agent-set-remote-target 直写 target 文件，
    /// 卡片里的输入框借此保持同步。
    func reloadRemoteAccessFromDefaults() {
        let stored = UserDefaults.standard.object(forKey: Self.remoteAccessEnabledDefaultsKey) as? Bool
        if let stored { setRemoteAccessEnabled(stored) }
        let target = (try? String(contentsOf: BinDrivePaths.tailscaleTargetURL(), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if target != tailscaleTarget { tailscaleTarget = target }
    }

    /// 保存 NAS 的 tailnet 地址。helper 每次连接都重读 target 文件，无需重启。
    @discardableResult
    func saveTailscaleTarget(_ raw: String) -> Bool {
        guard let normalized = Self.normalizedTailscaleTarget(raw) else { return false }
        do {
            try BinDriveTailscaleRuntimeStore.saveTarget(normalized)
            tailscaleTarget = normalized
            return true
        } catch {
            reportTelemetryFailure(error, source: "外网访问")
            return false
        }
    }

    private func startTailscaleHelper() {
        guard !isQuitting, tailscaleHelperProcess?.isRunning != true else { return }
        do {
            let helper = Bundle.main.bundleURL
                .appendingPathComponent("Contents/Helpers/bindrive-tsnet")
            guard FileManager.default.isExecutableFile(atPath: helper.path) else {
                tailscaleConnectionMessage = "应用内连接组件尚未安装"
                return
            }
            let process = Process()
            process.executableURL = helper
            process.arguments = [
                "--state-dir", try BinDrivePaths.tailscaleStateDirectoryURL().path,
                "--runtime", try BinDrivePaths.tailscaleRuntimeURL().path,
                "--target-file", try BinDrivePaths.tailscaleTargetURL().path,
                "--listen", Self.helperListenAddress,
                "--smb-port", "445",
                "--smb-listen", Self.helperSMBListenAddress,
                "--ssh-port", "22",
                "--ssh-listen", Self.helperSSHListenAddress,
                "--sync-port", "9443",
                "--sync-listen", Self.helperSyncListenAddress,
                "--parent-pid", String(ProcessInfo.processInfo.processIdentifier)
            ]
            if let proxy = Self.tailscaleHelperProxyArgument() {
                process.arguments! += ["--proxy", proxy]
            }
            process.environment = Self.tailscaleHelperEnvironment()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            tailscaleHelperProcess = process
            tailscaleRecovery.helperStarted()
            monitorTailscaleRuntime()
        } catch {
            tailscaleConnectionMessage = "应用内连接启动失败：\(error.localizedDescription)"
        }
    }

    #if APP_STORE
    private static let helperListenAddress = "127.0.0.1:56446"
    private static let helperSMBListenAddress = "127.0.0.1:56445"
    private static let helperSSHListenAddress = "127.0.0.1:56422"
    private static let helperSyncListenAddress = "127.0.0.1:56447"
    #else
    private static let helperListenAddress = "127.0.0.1:55446"
    private static let helperSMBListenAddress = "127.0.0.1:55445"
    private static let helperSSHListenAddress = "127.0.0.1:55422"
    private static let helperSyncListenAddress = "127.0.0.1:55447"
    #endif

    private func monitorTailscaleRuntime() {
        tailscaleMonitorTask?.cancel()
        tailscaleMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.isQuitting else { return }
                if self.tailscaleHelperProcess?.isRunning != true {
                    self.scheduleTailscaleRestart()
                } else {
                    let runtime = try? BinDriveTailscaleRuntimeStore.load()
                    if let runtime {
                        self.tailscaleAuthorizationURL = runtime.authURL.flatMap(URL.init(string:))
                        self.tailscaleConnectionMessage = runtime.connectionSummary
                        if runtime.isReadyForTraffic { NASRequestGate.open() }
                    }
                    if let reason = self.tailscaleRecovery.observe(runtime, now: ProcessInfo.processInfo.systemUptime) {
                        self.scheduleTailscaleRestart(reason: reason)
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func scheduleTailscaleRestart(reason: String = "连接组件已退出") {
        guard !isQuitting, tailscaleRestartTask == nil else { return }
        guard let delay = tailscaleRecovery.reserveRestart(now: ProcessInfo.processInfo.systemUptime) else {
            tailscaleConnectionMessage = "NAS 暂不可达 · 自动恢复已限频，稍后重试"
            return
        }
        tailscaleConnectionMessage = "\(reason) · \(Int(delay)) 秒后恢复"
        NSLog("BinDrive Tailscale recovery: %@; delay %.0fs", reason, delay)
        // Close the shared request gate before the listener disappears, so
        // requests landing in the rebuild window fail as a retryable condition
        // rather than as a reset socket in the middle of a transfer.
        NASRequestGate.close(for: delay + NASRequestGate.restartBudget)
        tailscaleHelperProcess?.terminate()
        tailscaleRestartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, !self.isQuitting else { return }
            self.tailscaleRestartTask = nil
            // Never launch a second node while the old process still owns its state.
            guard self.tailscaleHelperProcess?.isRunning != true else { return }
            self.startTailscaleHelper()
        }
    }

    static func tailscaleHelperEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        systemProxySettings: [String: Any] = (CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]) ?? [:]
    ) -> [String: String] {
        var environment = base
        for key in [
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
            "http_proxy", "https_proxy", "all_proxy"
        ] {
            environment.removeValue(forKey: key)
        }
        environment["NO_PROXY"] = "*"
        environment["no_proxy"] = "*"
        // Control and relay must not silently depend on a user's proxy.
        // The helper also binds its network sockets using Tailscale netns.
        return environment
    }

    /// 用户在 macOS 中显式开启 HTTP/HTTPS 代理时，把代理作为显式参数传给连接组件；
    /// 控制面与 DERP 中继经代理连通（代理地址是 loopback，不受物理接口绑定影响），
    /// WireGuard 数据面仍绑定物理接口直连。返回 nil 表示直连。
    static func tailscaleHelperProxyArgument(
        systemProxySettings: [String: Any] = (CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]) ?? [:]
    ) -> String? {
        func proxyURL(enableKey: String, hostKey: String, portKey: String) -> String? {
            guard (systemProxySettings[enableKey] as? NSNumber)?.boolValue == true,
                  let host = systemProxySettings[hostKey] as? String, !host.isEmpty,
                  let port = systemProxySettings[portKey] as? NSNumber, port.intValue > 0
            else { return nil }
            return "http://\(host):\(port.intValue)"
        }
        return proxyURL(enableKey: "HTTPSEnable", hostKey: "HTTPSProxy", portKey: "HTTPSPort")
            ?? proxyURL(enableKey: "HTTPEnable", hostKey: "HTTPProxy", portKey: "HTTPPort")
    }

    private func configureNASFromStandardInput() {
        do {
            fputs("公开版请在 BinDrive 的 NAS 设置向导中配置连接。\n", stderr)
            exit(EXIT_FAILURE)
        } catch {
            fputs("BinDrive NAS 配置失败：\(error.localizedDescription)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }

    private func validateFileProviderRootFromCLI() async {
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

    private func listVisibleFileProviderDomains() async {
        let domains = await Self.domains()
        for domain in domains { print("DOMAIN\t\(domain.identifier.rawValue)\t\(domain.displayName)") }
        exit(EXIT_SUCCESS)
    }

    private func resetNASCloudOnlyBaselineFromCLI() async {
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

    private static func domains() async -> [NSFileProviderDomain] {
        await withCheckedContinuation { continuation in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
                continuation.resume(returning: domains)
            }
        }
    }

    private static func domainIsRegistered(_ domain: NSFileProviderDomain) async -> Bool {
        await domains().contains { $0.identifier == domain.identifier }
    }

    private static func registeredDomain(_ domain: NSFileProviderDomain) async -> NSFileProviderDomain? {
        await domains().first { $0.identifier == domain.identifier }
    }

    private static func addDomain(_ domain: NSFileProviderDomain) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSFileProviderManager.add(domain) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        try await reconnectDomain(domain)
    }

    private static func reconnectDomain(_ domain: NSFileProviderDomain) async throws {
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

    private static func removeDomainPreservingDirtyData(
        _ domain: NSFileProviderDomain
    ) async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData) { url, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: url) }
            }
        }
    }

    private static func hasRequiredSigningEntitlements() -> Bool {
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

    private static func hasStableDistributionSigning() -> Bool {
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

private struct NASIndexPublicationStatus: Decodable {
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

private struct NASIndexDeltaPublication: Decodable {
    let baseGeneration: String
    let generation: String
    let relativePath: String
    let bytes: Int64
}

private enum NASAppError: LocalizedError {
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
    private var lastStart: TimeInterval?
    private var lastFinish: TimeInterval?
    private var retryNotBefore: TimeInterval = 0
    private var retryDelay: TimeInterval = 0
    private var minimumInterval: TimeInterval = 15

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
    mutating func didSucceed(isCapped: Bool = false) {
        retryDelay = 0; retryNotBefore = 0
        minimumInterval = isCapped ? 60 : 15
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
