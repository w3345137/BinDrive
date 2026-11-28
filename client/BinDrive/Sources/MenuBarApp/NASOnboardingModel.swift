import BinDriveAuth
import BinDriveCore
import Foundation
import Observation

/// First-run NAS setup: address/account/password entry, certificate TOFU
/// confirmation, share picker, then persist + reconnect. Also used in
/// "edit configuration" mode from the NAS tab gear button.
@MainActor
@Observable
final class NASOnboardingModel {
    enum Phase: Equatable {
        case editing
        case testing
        /// First trust of this server, or a rotation re-trust.
        case trustRequired(fingerprint: String, endpoint: String, isRotation: Bool)
        case otpRequired(String)
        case choosingShare([String])
        case saving
        case failed(String)
    }

    var address = ""
    var account = ""
    var password = ""
    var otpCode = ""
    var selectedShare = ""
    /// 同步范围：空 = 整个共享文件夹；否则为 share 下的一个子文件夹名。
    var selectedSubfolder = ""
    private(set) var availableSubfolders: [String] = []
    private(set) var loadingSubfolders = false
    private(set) var subfolderLoadError: String?
    private var subfolderRequestID = UUID()
    /// 外网访问（Tailscale 组网）——可选项，在保存连接时一并应用。
    var remoteAccessEnabled = false
    var tailscaleTarget = ""
    private(set) var phase: Phase = .editing
    /// True when the card was opened from the gear button to change an
    /// existing configuration rather than for first-run setup.
    private(set) var isEditingExisting = false
    /// 编辑模式打开时保存的 sharePath，用于提示同步范围变更会触发重建。
    private(set) var originalSharePath = ""

    /// 编辑模式下当前选择是否改变了同步范围（保存后会重建本地视图）。
    var syncScopeWillRebuild: Bool {
        isEditingExisting && !originalSharePath.isEmpty && originalSharePath != composedSharePath
    }

    private var composedSharePath: String {
        "/\(selectedShare)" + (selectedSubfolder.isEmpty ? "" : "/\(selectedSubfolder)")
    }

    /// Set by the view; invoked after a configuration + password are saved.
    var onSaved: (() -> Void)?
    /// Suspend the old File Provider configuration before credentials change.
    var onPrepareSave: (() async throws -> Void)?
    /// Set by the view; applies the optional remote-access choices
    /// (enabled, tailnet address draft) when the configuration is saved.
    var onApplyRemoteAccess: ((Bool, String) -> Void)?

    private var verifiedBaseURL: URL?
    private var confirmedPin: String?
    private var trustedServerName: String?
    private var verifiedService: SynologyNASService?

    /// sharePath 拆成 share 名 + 子文件夹（"/a/b" → ("a", "b")）。
    nonisolated static func splitSharePath(_ sharePath: String) -> (share: String, subfolder: String) {
        let parts = sharePath.split(separator: "/").map(String.init)
        return (parts.first ?? "", parts.dropFirst().joined(separator: "/"))
    }

    // MARK: - Address normalization (pure, unit-tested)

    /// Accepts "192.168.1.5", "nas.local:5000", "https://nas:5001/path" and
    /// normalizes to an https base URL. Defaults to port 5001 (DSM HTTPS).
    nonisolated static func normalizeAddress(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard var components = URLComponents(string: text),
              let host = components.host, !host.isEmpty else { return nil }
        components.scheme = "https"
        if components.port == nil { components.port = 5001 }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url
    }

    nonisolated static func displayAddress(for url: URL) -> String {
        guard let port = url.port, port != 5001 else { return url.host ?? url.absoluteString }
        return "\(url.host ?? url.absoluteString):\(port)"
    }

    /// 64-hex fingerprint grouped for eyeball comparison: 8 chars per group,
    /// 4 groups per line.
    nonisolated static func formattedFingerprint(_ hex: String) -> String {
        let groups = stride(from: 0, to: hex.count, by: 8).map {
            String(hex.dropFirst($0).prefix(8)).uppercased()
        }
        return stride(from: 0, to: groups.count, by: 4)
            .map { groups[$0 ..< min($0 + 4, groups.count)].joined(separator: " ") }
            .joined(separator: "\n")
    }

    // MARK: - Flow

    /// Edit mode: prefill from the stored configuration + keychain password.
    func loadExistingConfiguration() {
        guard let configuration = try? SharedNASConfigurationStore.loadConfiguration() else { return }
        address = Self.displayAddress(for: configuration.localBaseURL)
        account = configuration.account
        password = (try? SharedNASConfigurationStore.loadPassword(account: configuration.account)) ?? ""
        (selectedShare, selectedSubfolder) = Self.splitSharePath(configuration.sharePath)
        originalSharePath = configuration.sharePath
        trustedServerName = configuration.trustedServerName
        isEditingExisting = true
    }

    /// Reauthorize the stored identity through either its LAN or active tailnet route.
    func reauthorizeExisting() {
        loadExistingConfiguration()
        guard let configuration = try? SharedNASConfigurationStore.loadConfiguration() else { return }
        verifiedBaseURL = configuration.localBaseURL
        confirmedPin = configuration.pinnedCertificateSHA256
        phase = .testing
        Task { await verifyAndListShares(baseURL: configuration.localBaseURL, pin: configuration.pinnedCertificateSHA256) }
    }

    var canTest: Bool {
        !address.trimmingCharacters(in: .whitespaces).isEmpty
            && !account.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.isEmpty
            && phase != .testing && phase != .saving
    }

    /// 开启外网访问且已填地址时，地址须为 host:port 形态；留空表示稍后再填。
    var remoteAccessSectionIsValid: Bool {
        guard remoteAccessEnabled else { return true }
        let trimmed = tailscaleTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || AppModel.normalizedTailscaleTarget(trimmed) != nil
    }

    func testConnection() {
        guard canTest else { return }
        otpCode = ""
        phase = .testing
        let trimmedAccount = account.trimmingCharacters(in: .whitespaces)
        account = trimmedAccount
        Task { await probeAndContinue(account: trimmedAccount) }
    }

    private func probeAndContinue(account: String) async {
        guard let baseURL = Self.normalizeAddress(address) else {
            phase = .failed("服务器地址无效，示例：192.168.1.5 或 nas.example.com:5001")
            return
        }
        verifiedBaseURL = baseURL
        guard let probe = await SynologyNASService.probeServerCertificate(endpoints: [baseURL]) else {
            phase = .failed("连不上服务器。请确认 NAS 已开机、地址和端口（默认 5001）正确，并且已启用 DSM HTTPS。")
            return
        }
        let stored = try? SharedNASConfigurationStore.loadConfiguration()
        let storedPinForHost = stored?.localBaseURL.host == baseURL.host
            ? stored?.pinnedCertificateSHA256 : nil
        if let storedPinForHost, storedPinForHost == probe.leafSHA256 {
            // Already trusted this exact certificate — no prompt needed.
            confirmedPin = probe.leafSHA256
            await verifyAndListShares(baseURL: baseURL, pin: probe.leafSHA256)
        } else {
            phase = .trustRequired(
                fingerprint: probe.leafSHA256,
                endpoint: baseURL.host ?? baseURL.absoluteString,
                isRotation: storedPinForHost != nil
            )
        }
    }

    /// User tapped "信任并继续" on the certificate card.
    func confirmTrust() {
        guard case let .trustRequired(fingerprint, _, _) = phase,
              let baseURL = verifiedBaseURL else { return }
        confirmedPin = fingerprint
        phase = .testing
        Task { await verifyAndListShares(baseURL: baseURL, pin: fingerprint) }
    }

    func cancelTrust() {
        phase = .editing
    }

    func submitOTP() {
        guard case .otpRequired = phase, let baseURL = verifiedBaseURL, let pin = confirmedPin else { return }
        let code = otpCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (6...8).contains(code.count), code.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            phase = .otpRequired("请输入验证器里的 6–8 位数字验证码")
            return
        }
        otpCode = ""
        phase = .testing
        Task { await verifyAndListShares(baseURL: baseURL, pin: pin, otp: code) }
    }

    private func verifyAndListShares(baseURL: URL, pin: String, otp: String? = nil) async {
        let configuration = SynologyNASConfiguration(
            localBaseURL: baseURL,
            remoteBaseURL: isEditingExisting ? (try? BinDriveTailscaleRuntimeStore.load())?.remoteBaseURL : nil,
            sharePath: "/",
            account: account,
            pinnedCertificateSHA256: pin,
            trustedServerName: trustedServerName
        )
        let service = SynologyNASService(configuration: configuration, password: password,
            oneTimeCode: otp,
            deviceAuthorization: otp == nil ? (try? SharedNASConfigurationStore.loadDeviceAuthorization(for: configuration)) : nil,
            rememberDevice: otp != nil)
        do {
            _ = try await service.verifyConnection()
            let shares = try await service.listShares()
            guard !shares.isEmpty else {
                phase = .failed("登录成功，但这个账号看不到任何共享文件夹。请在 DSM 控制面板检查权限。")
                return
            }
            if !shares.contains(selectedShare) { selectedShare = shares[0] }
            verifiedService = service
            phase = .choosingShare(shares)
            await loadSubfolders()
        } catch let error as SynologyNASError {
            if case .otpRequired(let invalid) = error {
                otpCode = ""
                phase = .otpRequired(invalid ? "验证码错误或已过期，请输入最新验证码" : "账号已开启两步验证，请输入验证器里的验证码")
            } else {
                phase = .failed(Self.friendlyMessage(for: error))
            }
        } catch {
            phase = .failed("连接失败：\(error.localizedDescription)")
        }
    }

    /// 用户在「同步范围」里切换了共享文件夹：子文件夹选择重置并重新拉取。
    func shareSelectionChanged() {
        selectedSubfolder = ""
        availableSubfolders = []
        subfolderLoadError = nil
        subfolderRequestID = UUID()
        Task { await loadSubfolders() }
    }

    func retrySubfolderLoad() {
        guard case .choosingShare = phase else { return }
        Task { await loadSubfolders() }
    }

    private func loadSubfolders() async {
        guard let service = verifiedService, !selectedShare.isEmpty else { return }
        let requestID = UUID()
        subfolderRequestID = requestID
        loadingSubfolders = true
        subfolderLoadError = nil
        let share = selectedShare
        var folders: [String]
        var failure: String? = nil
        do {
            folders = try await service.listFolders(inShare: share)
        } catch {
            folders = []
            failure = "子文件夹读取失败：\(error.localizedDescription)。可以重试，或选择整个共享文件夹。"
        }
        guard subfolderRequestID == requestID, selectedShare == share else { return }
        // 编辑模式下保留已保存的子文件夹选项，即使它当前拉取失败或已被删除。
        if !selectedSubfolder.isEmpty, !folders.contains(selectedSubfolder) {
            folders.append(selectedSubfolder)
            folders.sort()
        }
        availableSubfolders = folders
        subfolderLoadError = failure
        loadingSubfolders = false
    }

    func saveSelection() {
        guard case .choosingShare = phase,
              !loadingSubfolders,
              !selectedShare.isEmpty,
              let baseURL = verifiedBaseURL,
              let pin = confirmedPin else { return }
        phase = .saving
        let configuration = SynologyNASConfiguration(
            localBaseURL: baseURL,
            remoteBaseURL: nil,
            sharePath: composedSharePath,
            account: account,
            pinnedCertificateSHA256: pin,
            trustedServerName: trustedServerName
        )
        let account = account
        let password = password
        let remoteAccessEnabled = remoteAccessEnabled
        let tailscaleTarget = tailscaleTarget
        Task { @MainActor in
            do {
                let priorConfiguration = try SharedNASConfigurationStore.loadConfiguration()
                let priorPassword = try priorConfiguration?.account == account
                    ? SharedNASConfigurationStore.loadPassword(account: account) : nil
                try await onPrepareSave?()
                do {
                    try SharedNASConfigurationStore.savePassword(password, account: account)
                    if let token = await verifiedService?.trustedDeviceAuthorization {
                        try SharedNASConfigurationStore.saveDeviceAuthorization(token, for: configuration)
                    }
                    try SharedNASConfigurationStore.saveConfiguration(configuration)
                } catch {
                    if let priorPassword {
                        try? SharedNASConfigurationStore.savePassword(priorPassword, account: account)
                    }
                    SyncPauseState.setConfigurationChanging(false)
                    throw error
                }
                onApplyRemoteAccess?(remoteAccessEnabled, tailscaleTarget)
                onSaved?()
            } catch {
                phase = .failed("保存失败：\(error.localizedDescription)")
            }
        }
    }

    /// Back to the form from a failure, keeping what the user typed.
    func retry() {
        phase = .editing
    }

    private nonisolated static func friendlyMessage(for error: SynologyNASError) -> String {
        switch error {
        case let .api(code):
            switch code {
            case 400: return "账号或密码错误。"
            case 401: return "账号已被停用，请在 DSM 中启用。"
            case 402: return "这个账号没有 DSM 登录权限。"
            case 403, 404, 406: return "NAS 需要两步验证码，请重新测试连接并输入验证码。"
            default: return "NAS 拒绝了请求（错误码 \(code)）。"
            }
        case .noReachableEndpoint:
            return "服务器无响应，请检查地址和网络。"
        default:
            return "连接失败：\(error.localizedDescription)"
        }
    }
}
