import Foundation

/// Only transport/session failures are retried. Credentials, certificates and
/// NAS permissions require a deliberate user action, never a login storm.
enum ConnectionFailure: String, Error, LocalizedError {
    case network, session, authentication, certificate, configuration, cancelled, other

    static func classify(_ error: Error) -> Self {
        if let failure = error as? Self { return failure }
        if let playback = error as? PlaybackConnectionError { return playback.connectionFailure }
        if error is CancellationError { return .cancelled }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCancelled: return .cancelled
            case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
                 NSURLErrorSecureConnectionFailed: return .certificate
            case NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
                 NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
                 NSURLErrorDNSLookupFailed: return .network
            default: break
            }
        }
        let text = error.localizedDescription.lowercased()
        for kind in [Self.authentication, .certificate, .configuration, .session, .cancelled, .network] {
            if text.contains("[bindrive:\(kind.rawValue)]") { return kind }
        }
        if text.contains("nas 会话已失效") || text.contains("请先登录 nas") { return .session }
        if text.contains("context canceled") { return .cancelled }
        if text.contains("deadline exceeded") || text.contains("timeout") || text.contains("connection reset")
            || text.contains("network is unreachable") || text.contains("backend in state")
            || text.contains("同步服务返回 http 5") || text.contains("同步服务返回 http 408")
            || text.contains("同步服务返回 http 429") { return .network }
        return .other
    }

    var errorDescription: String? { message }
    var retryable: Bool { self == .network || self == .session }
    var message: String {
        switch self {
        case .network: return "暂时无法连接 NAS，请检查手机与 NAS 的网络后重试。配对设置已保留。"
        case .session: return "NAS 会话已失效，请重新连接。"
        case .authentication: return "需要重新认证。请检查 NAS 密码或输入一次性验证码；如组网授权已过期，请先完成 Tailscale 授权。"
        case .certificate: return "NAS 安全证书验证失败，请检查证书域名、有效期和手机时间。"
        case .configuration: return "请检查 NAS 地址、共享目录和访问权限。"
        case .cancelled: return "连接操作已暂停，网络恢复或回到前台后会继续。"
        case .other: return "NAS 返回了无法完成的请求，请重试或导出连接诊断。"
        }
    }
}

/// Only route identity and reachability invalidate work; changing path metadata
/// (cost, DNS flags, auxiliary routes) must not restart an active connection.
struct ConnectionRoute: Equatable {
    let available: Bool
    let interfaces: [String]
}

/// One recovery worker for foreground, route and request failures. Deferred
/// work survives downloads/backgrounding; obsolete route results cannot win.
@MainActor final class ConnectionRecovery {
    private(set) var healthy = false
    private(set) var pending = false
    private(set) var running = false
    private(set) var revision: UInt64 = 0
    private(set) var failure: ConnectionFailure?
    private(set) var attemptNumber = 0
    private var enabled = false
    private var active = true
    private var available = true
    private var suspended = false
    private var resetTransport = true
    private var blocked = false
    private var task: Task<Bool, Never>?
    private let attempt: (Bool) async throws -> Void
    private let cancelOperation: () -> Void
    private let sleep: (TimeInterval) async throws -> Void
    private let delays: [TimeInterval]
    private let budget: TimeInterval
    var onChange: (() -> Void)?
    var onEvent: ((String) -> Void)?

    init(delays: [TimeInterval] = [1, 3], budget: TimeInterval = 65,
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         cancel: @escaping () -> Void, attempt: @escaping (Bool) async throws -> Void) {
        self.budget = budget; self.delays = delays; self.sleep = sleep; self.cancelOperation = cancel; self.attempt = attempt
    }

    func setEnabled(_ value: Bool) { enabled = value; if !value { reset() } else { kick() } }
    func setActive(_ value: Bool) {
        active = value
        if !value { interrupt() } else { kick() }
        onChange?()
    }
    func setAvailable(_ value: Bool) {
        guard available != value else { return }
        available = value
        invalidate(reason: value ? "network-restored" : "network-lost", resetTransport: true)
        if !value { interrupt() }
    }
    func setSuspended(_ value: Bool) {
        suspended = value
        if !value { kick() }
        onChange?()
    }
    func invalidate(reason: String, resetTransport: Bool, explicit: Bool = false) {
        if explicit { blocked = false; failure = nil }
        guard enabled else { return }
        revision &+= 1
        healthy = false
        self.resetTransport = self.resetTransport || resetTransport
        pending = !blocked
        onEvent?("recovery trigger=\(reason) revision=\(revision)")
        cancelOperation()
        onChange?()
        kick()
    }
    func recover(reason: String, explicit: Bool = false) async -> Bool {
        if explicit && task == nil { invalidate(reason: reason, resetTransport: true, explicit: true) }
        else if !healthy && !pending && !blocked {
            pending = true; onEvent?("recovery trigger=\(reason)"); kick()
        }
        while let current = task { _ = await current.value }
        return healthy
    }
    func acceptAuthenticated() {
        revision &+= 1; healthy = true; pending = false; blocked = false
        resetTransport = false; failure = nil; onChange?()
    }
    func markFailed(_ kind: ConnectionFailure) {
        healthy = false; failure = kind; resetTransport = true
        blocked = !kind.retryable && kind != .cancelled
        onChange?()
    }
    func reset() {
        revision &+= 1; pending = false; healthy = false; resetTransport = true
        blocked = false; failure = nil; interrupt(); onChange?()
    }
    func waitForIdle() async { if let task { _ = await task.value } }
    private func interrupt() { task?.cancel(); cancelOperation() }
    private var canRun: Bool { enabled && active && available && !suspended && !blocked }
    private func kick() {
        guard pending, canRun, task == nil else { return }
        running = true; attemptNumber = 0; onChange?()
        task = Task { [weak self] in
            guard let self else { return false }
            let result = await self.perform()
            self.task = nil; self.running = false; self.onChange?()
            self.kick()
            return result
        }
    }
    private func perform() async -> Bool {
        let watchdog = Task { [weak self, budget] in
            do { try await Task.sleep(for: .seconds(budget)) } catch { return }
            guard let self else { return }
            self.pending = false; self.failure = .network
            self.onEvent?("recovery result=budget-exhausted")
            self.cancelOperation(); self.task?.cancel()
        }
        defer { watchdog.cancel() }
        var failures = 0
        while canRun && pending && !Task.isCancelled && attemptNumber < delays.count + 1 {
            let version = revision
            attemptNumber += 1; onChange?()
            onEvent?("recovery attempt=\(attemptNumber) resetTransport=\(resetTransport)")
            do {
                try Task.checkCancellation()
                try await attempt(resetTransport)
                try Task.checkCancellation()
                guard version == revision else { continue }
                healthy = true; pending = false; resetTransport = false; failure = nil
                onEvent?("recovery result=ready")
                return true
            } catch {
                if Task.isCancelled || !canRun { return false }
                guard version == revision else { continue }
                let kind = ConnectionFailure.classify(error)
                healthy = false; failure = kind; resetTransport = true
                onEvent?("recovery result=\(kind.rawValue)")
                guard kind.retryable else { blocked = kind != .cancelled; pending = false; return false }
                guard failures < delays.count else { break }
                let delay = delays[failures]; failures += 1
                do { try await sleep(delay) } catch { return false }
            }
        }
        if Task.isCancelled || !canRun { return false } // keep deferred work
        pending = false
        if failure == nil { failure = .network }
        return false
    }
}
