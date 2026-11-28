import AppKit
import Foundation
import BinDriveCore

enum MenuBarSyncStatus: Equatable {
    case ready, transferring(downloads: Int, uploads: Int), changingFiles, checking, waitingForSystem(count: Int, limited: Bool), waitingForRetry, maintaining, paused, disconnected, attention

    static func resolve(transfers: [TransferRecord], connected: Bool, paused: Bool, maintaining: Bool, failed: Bool,
                        changingFiles: Bool = false, waitingForRetry: Bool = false,
                        pendingCount: Int? = 0, pendingCountIsLimited: Bool = false) -> Self {
        let latest = Dictionary(grouping: transfers, by: { "\($0.direction.rawValue)|\($0.relativePath)" }).compactMap { $0.value.max { $0.startedAt < $1.startedAt } }
        let active = latest.filter { $0.status == .active }
        if !active.isEmpty {
            return .transferring(downloads: active.filter { $0.direction == .download }.count,
                                 uploads: active.filter { $0.direction == .upload }.count)
        }
        if failed || latest.contains(where: { $0.requiresAttention }) { return .attention }
        if !connected { return .disconnected }
        if paused { return .paused }
        if changingFiles { return .changingFiles }
        if maintaining { return .maintaining }
        if waitingForRetry { return .waitingForRetry }
        guard let pendingCount else { return .checking }
        if pendingCount > 0 || pendingCountIsLimited {
            return .waitingForSystem(count: pendingCount, limited: pendingCountIsLimited)
        }
        return .ready
    }
    var symbol: String {
        switch self {
        case .ready: "checkmark.circle"
        case .transferring(let downloads, let uploads): uploads == 0 ? "arrow.down.circle" : downloads == 0 ? "arrow.up.circle" : "arrow.up.arrow.down.circle"
        case .changingFiles: "arrow.triangle.2.circlepath.circle"
        case .checking: "magnifyingglass.circle"
        case .waitingForSystem: "hourglass"
        case .waitingForRetry: "hourglass.circle"
        case .maintaining: "gearshape.circle"
        case .paused: "pause.circle"
        case .disconnected: "xmark.circle"
        case .attention: "exclamationmark.circle"
        }
    }
    var label: String {
        switch self {
        case .ready: "BinDrive 已就绪"
        case .transferring(let downloads, let uploads): "BinDrive 下载 \(downloads) 项 · 上传 \(uploads) 项"
        case .maintaining: "BinDrive 正在维护目录，当前没有文件传输"
        case .paused: "BinDrive 同步已暂停"
        case .disconnected: "BinDrive 连接尚未就绪"
        case .attention: "BinDrive 有需要处理的同步问题"
        case .changingFiles: "BinDrive 正在同步文件或目录变更"
        case .checking: "BinDrive 正在核对 Finder 同步状态"
        case .waitingForSystem(let count, let limited):
            count == 0 ? "BinDrive 正在等待 Finder 报告待同步项" :
                "BinDrive 等待 Finder 同步 · \(limited ? "至少 " : "")\(count.formatted()) 项"
        case .waitingForRetry: "BinDrive 有同步任务在等待自动重试"
        }
    }
}

/// Rasterize at an explicit status-item size. Do not rely on a symbol image's
/// intrinsic canvas, which can be clipped after status-item recreation.
enum MenuBarStatusImage {
    static func make(symbol: String) -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let source = (NSImage(systemSymbolName: symbol, accessibilityDescription: "BinDrive")
            ?? NSImage(systemSymbolName: "circle", accessibilityDescription: "BinDrive"))?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
        let image = NSImage(size: size)
        image.lockFocus()
        if let source {
            let scale = min(size.width / max(source.size.width, 1), size.height / max(source.size.height, 1))
            let fitted = NSSize(width: source.size.width * scale, height: source.size.height * scale)
            source.draw(in: NSRect(x: (size.width-fitted.width)/2,
                                  y: (size.height-fitted.height)/2,
                                  width: fitted.width, height: fitted.height))
        } else {
            NSColor.black.setStroke()
            let outline = NSBezierPath(ovalIn: NSRect(x: 3, y: 1, width: 16, height: 16))
            outline.lineWidth = 1.5; outline.stroke()
        }
        image.unlockFocus()
        image.isTemplate = true
        image.accessibilityDescription = "BinDrive"
        return image
    }
}

/// Retained-local completion and system synchronization have different scopes.
/// Never derive this state from the pinned-download percentage.
struct DashboardSyncStatus: Equatable {
    let title: String
    let detail: String

    static func resolve(connected: Bool, paused: Bool, failed: Bool, transferring: Bool,
                        maintaining: Bool, pendingCount: Int?, pendingCountIsLimited: Bool,
                        changingFiles: Bool = false, waitingForRetry: Bool = false,
                        failureReason: String? = nil) -> Self {
        let pending = pendingCount.map {
            "系统待同步：\(pendingCountIsLimited ? "至少 " : "")\($0.formatted()) 项"
        } ?? "系统待同步项正在核对"
        if failed {
            // Name the failing subsystem. The generic pointer to "最近活动中的
            // 错误" was shown even when that list contained only completions,
            // which left "同步需处理" with nothing the user could act on.
            let reason = failureReason.map { String($0.prefix(120)) } ?? "请查看最近活动中的错误"
            return .init(title: "同步需处理", detail: pending + " · " + reason)
        }
        if !connected { return .init(title: "连接未就绪", detail: pending) }
        if paused { return .init(title: "同步已暂停", detail: pending) }
        if transferring { return .init(title: "正在同步", detail: pending + " · 正在上传或下载") }
        if changingFiles { return .init(title: "正在同步文件变更", detail: pending) }
        if maintaining { return .init(title: "正在处理目录", detail: pending) }
        if waitingForRetry { return .init(title: "等待自动重试", detail: pending + " · 可在文件活动中查看任务") }
        if let pendingCount, pendingCount > 0 || pendingCountIsLimited {
            return .init(title: "等待系统同步", detail: pending)
        }
        guard pendingCount != nil else { return .init(title: "正在核对 Finder 状态", detail: "正在等待 macOS 回报同步状态") }
        return .init(title: "当前无待同步项", detail: "以系统最近一次报告为准")
    }
}

enum NASDashboardActivity: Identifiable {
    case transfer(TransferRecord)
    case namespace(NamespaceActivityRecord)

    var id: String {
        switch self {
        case let .transfer(item): "transfer-" + item.id
        case let .namespace(item): "namespace-" + item.id
        }
    }

    var relativePath: String {
        switch self {
        case let .transfer(item): item.relativePath
        case let .namespace(item): item.relativePath
        }
    }

    var updatedAt: Date {
        switch self {
        case let .transfer(item): item.updatedAt
        case let .namespace(item): item.updatedAt
        }
    }

    var status: TransferStatus {
        switch self {
        case let .transfer(item): item.status
        case let .namespace(item): item.status
        }
    }

    var isHeldForReview: Bool {
        if case let .namespace(item) = self { return item.isHeldForReview }
        return false
    }

    var isWaitingForRetry: Bool {
        switch self {
        case let .transfer(item): item.isWaitingForRetry
        case let .namespace(item): item.isWaitingForRetry
        }
    }

    var isIssue: Bool {
        status == .failed || isHeldForReview || isWaitingForRetry
    }

    var conciseErrorMessage: String? {
        if isHeldForReview {
            return "删除已隔离，本地与远端内容已保护等待核对"
        }
        switch self {
        case let .transfer(item):
            if let message = item.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
                return message
            }
            return isWaitingForRetry ? "网络短暂波动，系统将自动重试" : nil
        case let .namespace(item):
            if let message = item.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
                return message
            }
            if let first = item.releaseIssues.first?.detail, !first.isEmpty {
                return first
            }
            return isWaitingForRetry ? "操作等待自动重试" : nil
        }
    }
}
