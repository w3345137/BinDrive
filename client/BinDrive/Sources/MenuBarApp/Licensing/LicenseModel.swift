import AppKit
import BinDriveCore
import Foundation
import Observation

@MainActor
@Observable
final class LicenseModel {
    private(set) var status: LicenseAccessStatus
    var activationCode = ""
    private(set) var activationMessage: String?
    private(set) var isActivating = false
    var onAccessChange: ((Bool) -> Void)?

    private let gate: LicenseGate
    private var refreshTask: Task<Void, Never>?

    init(gate: LicenseGate = .shared) {
        self.gate = gate
        status = gate.currentStatus(refresh: true)
    }

    var hasAccess: Bool { status.hasAccess }

    var compactLabel: String {
        switch status.kind {
        case .free: "免费版"
        case .trial: "试用剩余 \(status.remainingDays) 天"
        case .licensed: "已授权"
        case .expired: "试用已结束"
        case .unavailable: "授权需处理"
        }
    }

    var statusTitle: String {
        switch status.kind {
        case .free: "BinDrive Mac 免费版"
        case .trial: "15 天全功能试用"
        case .licensed: "BinDrive 年度授权"
        case .expired: "试用期已结束"
        case .unavailable: "暂时无法读取授权"
        }
    }

    func start() {
        refresh(force: true)
        refreshTask?.cancel()
        guard status.kind != .free else { refreshTask = nil; return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let currentStatus = self?.status else { return }
                let interval = Self.nextRefreshInterval(for: currentStatus, now: Date())
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                self?.refresh(force: true)
            }
        }
    }

    /// 日常最多每小时读一次钥匙串；临近到期则在到期后立即复核。
    /// 到期/异常状态不要每秒重试，避免不必要的功耗。
    static func nextRefreshInterval(for status: LicenseAccessStatus, now: Date) -> TimeInterval {
        guard status.hasAccess, let expiresAt = status.expiresAt else { return 3_600 }
        return min(3_600, max(1, expiresAt.timeIntervalSince(now) + 0.5))
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    func refresh(force: Bool = false) {
        let previous = status.hasAccess
        status = gate.currentStatus(refresh: force)
        if previous != status.hasAccess || force { onAccessChange?(status.hasAccess) }
    }

    func activate() {
        let token = activationCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            activationMessage = "请输入授权码"
            return
        }
        activate(token: token)
    }

    @discardableResult
    func activate(token: String) -> Bool {
        isActivating = true
        defer { isActivating = false }
        do {
            let previous = status.hasAccess
            status = try gate.activate(token: token)
            activationCode = ""
            activationMessage = "授权成功，有效期至 \(Self.format(status.expiresAt))"
            if previous != status.hasAccess { onAccessChange?(status.hasAccess) }
            return true
        } catch {
            activationMessage = error.localizedDescription
            return false
        }
    }

    func openPurchasePage() {
        var components = URLComponents(url: BinDriveLicenseConstants.purchaseURL, resolvingAgainstBaseURL: false)
        if let licenseID = status.licenseID {
            components?.queryItems = [URLQueryItem(name: "license_id", value: licenseID)]
        }
        NSWorkspace.shared.open(components?.url ?? BinDriveLicenseConstants.purchaseURL)
    }

    @discardableResult
    func handleActivationURL(_ url: URL) -> Bool {
        guard !BinDriveLicenseConstants.isFreeDistribution else { return false }
        guard let token = Self.activationToken(from: url) else { return false }
        return activate(token: token)
    }

    static func activationToken(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "bindrive",
              url.host?.lowercased() == "activate",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let token = components.queryItems?.first(where: { $0.name == "token" })?.value,
              !token.isEmpty else { return nil }
        return token
    }

    static func format(_ date: Date?) -> String {
        guard let date else { return "—" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy 年 M 月 d 日"
        return formatter.string(from: date)
    }
}
