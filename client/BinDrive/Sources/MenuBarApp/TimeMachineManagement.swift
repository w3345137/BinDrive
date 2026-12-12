import AppKit
import BinDriveCore
import Foundation
import Observation

struct TimeMachineDestination: Equatable, Sendable {
    let id: String
    let name: String
    let kind: String
    let url: String?
}

struct TimeMachineBackupRecord: Identifiable, Equatable, Sendable {
    let path: String
    let date: Date

    var id: String { path }
}

struct TimeMachineBackupStatus: Equatable, Sendable {
    let isRunning: Bool
    let progress: Double?
    let phase: String?
    let bytesCopied: Int64?
    let totalBytes: Int64?
    let filesCopied: Int64?
    let totalFiles: Int64?
    let systemRemainingSeconds: TimeInterval?
    let stateChangedAt: Date?
    let destinationMountPoint: String?

    init(
        isRunning: Bool,
        progress: Double?,
        phase: String?,
        bytesCopied: Int64? = nil,
        totalBytes: Int64? = nil,
        filesCopied: Int64? = nil,
        totalFiles: Int64? = nil,
        systemRemainingSeconds: TimeInterval? = nil,
        stateChangedAt: Date? = nil,
        destinationMountPoint: String? = nil
    ) {
        self.isRunning = isRunning
        self.progress = progress
        self.phase = phase
        self.bytesCopied = bytesCopied
        self.totalBytes = totalBytes
        self.filesCopied = filesCopied
        self.totalFiles = totalFiles
        self.systemRemainingSeconds = systemRemainingSeconds
        self.stateChangedAt = stateChangedAt
        self.destinationMountPoint = destinationMountPoint
    }
}

struct TimeMachineProgressEstimate: Equatable, Sendable {
    let bytesPerSecond: Double?
    let remainingSeconds: TimeInterval?
}

struct TimeMachineProgressEstimator: Sendable {
    private var previousStatus: TimeMachineBackupStatus?
    private var previousDate: Date?
    private var smoothedBytesPerSecond: Double?
    private var smoothedProgressPerSecond: Double?

    mutating func observe(
        _ status: TimeMachineBackupStatus,
        at date: Date = Date()
    ) -> TimeMachineProgressEstimate {
        guard status.isRunning else {
            reset()
            return TimeMachineProgressEstimate(bytesPerSecond: nil, remainingSeconds: nil)
        }
        defer {
            previousStatus = status
            previousDate = date
        }
        guard let previousStatus, let previousDate,
              previousStatus.isRunning,
              previousStatus.phase == status.phase else {
            smoothedBytesPerSecond = nil
            smoothedProgressPerSecond = nil
            return TimeMachineProgressEstimate(bytesPerSecond: nil, remainingSeconds: nil)
        }
        let interval = date.timeIntervalSince(previousDate)
        guard interval > 0 else {
            return currentEstimate(progress: status.progress)
        }
        if let old = previousStatus.bytesCopied, let new = status.bytesCopied, new >= old {
            smoothedBytesPerSecond = smooth(smoothedBytesPerSecond, with: Double(new - old) / interval)
        }
        if let old = previousStatus.progress, let new = status.progress, new >= old {
            let rate = (new - old) / interval
            if rate > 0 { smoothedProgressPerSecond = smooth(smoothedProgressPerSecond, with: rate) }
        }
        return currentEstimate(progress: status.progress)
    }

    private func currentEstimate(progress: Double?) -> TimeMachineProgressEstimate {
        let remaining: TimeInterval?
        if let progress, let rate = smoothedProgressPerSecond, rate > 0, progress < 1 {
            let estimate = (1 - progress) / rate
            remaining = estimate.isFinite && estimate > 0 && estimate < 30 * 86_400 ? estimate : nil
        } else {
            remaining = nil
        }
        return TimeMachineProgressEstimate(
            bytesPerSecond: smoothedBytesPerSecond,
            remainingSeconds: remaining
        )
    }

    private func smooth(_ current: Double?, with sample: Double) -> Double {
        guard let current else { return sample }
        return current * 0.65 + sample * 0.35
    }

    private mutating func reset() {
        previousStatus = nil
        previousDate = nil
        smoothedBytesPerSecond = nil
        smoothedProgressPerSecond = nil
    }
}

struct TimeMachinePreferences: Equatable, Sendable {
    let automaticBackups: Bool
    let latestBackup: Date?
    let bytesUsed: Int64?
    let bytesAvailable: Int64?
    let encrypted: Bool
}

enum TimeMachineParser {
    static func requiresFullDiskAccess(_ text: String) -> Bool {
        let normalized = text.lowercased()
        return normalized.contains("full disk access")
            || normalized.contains("privacy_allfiles")
            || normalized.contains("kttccservice-systempolicyallfiles")
    }

    static func backups(from text: String) -> [TimeMachineBackupRecord] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline)
            .compactMap { rawLine -> TimeMachineBackupRecord? in
                let path = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !path.isEmpty, seen.insert(path).inserted,
                      let name = path.split(separator: "/").last(where: { $0.hasSuffix(".backup") })
                else { return nil }
                let stamp = String(name.dropLast(".backup".count))
                guard let date = parseBackupPathDate(stamp) else { return nil }
                return TimeMachineBackupRecord(path: path, date: date)
            }
            .sorted { $0.date > $1.date }
    }

    static func destinations(from data: Data) -> [TimeMachineDestination] {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let root = plist as? [String: Any],
              let values = root["Destinations"] as? [[String: Any]] else { return [] }
        return values.compactMap { value in
            guard let id = value["ID"] as? String,
                  let name = value["Name"] as? String,
                  let kind = value["Kind"] as? String else { return nil }
            return TimeMachineDestination(id: id, name: name, kind: kind, url: value["URL"] as? String)
        }
    }

    static func status(from text: String) -> TimeMachineBackupStatus {
        let running = value(named: "Running", in: text).flatMap(Int.init) == 1
        let rawProgress = value(named: "Percent", in: text).flatMap(Double.init)
        let progress = rawProgress.flatMap { $0 >= 0 ? min(max($0, 0), 1) : nil }
        return TimeMachineBackupStatus(
            isRunning: running,
            progress: progress,
            phase: value(named: "BackupPhase", in: text),
            bytesCopied: value(named: "bytes", in: text).flatMap(Int64.init),
            totalBytes: value(named: "totalBytes", in: text).flatMap(Int64.init),
            filesCopied: value(named: "files", in: text).flatMap(Int64.init),
            totalFiles: value(named: "totalFiles", in: text).flatMap(Int64.init),
            systemRemainingSeconds: value(named: "TimeRemaining", in: text)
                .flatMap(Double.init)
                .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
            stateChangedAt: value(named: "DateOfStateChange", in: text).flatMap(parseStatusDate),
            destinationMountPoint: value(named: "DestinationMountPoint", in: text)
        )
    }

    static func preferences(from data: Data) -> TimeMachinePreferences {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let root = plist as? [String: Any] else {
            return TimeMachinePreferences(
                automaticBackups: false,
                latestBackup: nil,
                bytesUsed: nil,
                bytesAvailable: nil,
                encrypted: false
            )
        }
        let destinations = root["Destinations"] as? [[String: Any]] ?? []
        let destination = destinations.first
        let dates = destination?["SnapshotDates"] as? [Date] ?? []
        return TimeMachinePreferences(
            automaticBackups: (root["AutoBackup"] as? NSNumber)?.boolValue == true,
            latestBackup: dates.max(),
            bytesUsed: (destination?["BytesUsed"] as? NSNumber)?.int64Value,
            bytesAvailable: (destination?["BytesAvailable"] as? NSNumber)?.int64Value,
            encrypted: destination?["LastKnownEncryptionState"] as? String == "Encrypted"
        )
    }

    private static func value(named name: String, in text: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        guard let expression = try? NSRegularExpression(
            pattern: "\\b\(escaped)\\s*=\\s*(?:\\\"([^\\\"]*)\\\"|([^;\\s]+))"
        ) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = expression.firstMatch(in: text, range: range) else { return nil }
        for index in 1..<match.numberOfRanges where match.range(at: index).location != NSNotFound {
            guard let valueRange = Range(match.range(at: index), in: text) else { continue }
            return String(text[valueRange])
        }
        return nil
    }

    private static func parseStatusDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return formatter.date(from: value)
    }

    private static func parseBackupPathDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.date(from: value)
    }
}

enum TimeMachineDisplay {
    static func backupDate(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy年M月d日 HH:mm"
        return formatter.string(from: date)
    }
}

struct TimeMachineCommandResult: Sendable {
    let status: Int32
    let output: String
}

enum TimeMachineCommand {
    static func run(_ arguments: [String], executable: String = "/usr/bin/tmutil",
                    timeout: Double = 30) async -> TimeMachineCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try Task.checkCancellation()
            try process.run()
            return try await BoundedValueCallback<TimeMachineCommandResult>.wait(seconds: timeout) { done in
                DispatchQueue.global(qos: .utility).async {
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    done(.init(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self)), nil)
                }
            }
        } catch {
            if process.isRunning { process.terminate() }
            let message = (error as? URLError)?.code == .timedOut ? "时间机器命令超时" : error.localizedDescription
            return .init(status: -1, output: message)
        }
    }
}

@MainActor
@Observable
final class TimeMachineManagementModel {
    private(set) var destination: TimeMachineDestination?
    private(set) var backups: [TimeMachineBackupRecord] = []
    private(set) var status = TimeMachineBackupStatus(isRunning: false, progress: nil, phase: nil)
    private(set) var preferences = TimeMachinePreferences(
        automaticBackups: false,
        latestBackup: nil,
        bytesUsed: nil,
        bytesAvailable: nil,
        encrypted: false
    )
    private(set) var destinationConnected = false
    private(set) var isRefreshing = false
    private(set) var isPerformingAction = false
    private(set) var lastError: String?
    private(set) var historyError: String?
    private(set) var historyRequiresFullDiskAccess = false
    private(set) var progressEstimate = TimeMachineProgressEstimate(
        bytesPerSecond: nil,
        remainingSeconds: nil
    )
    private(set) var lastUpdatedAt: Date?
    private var progressEstimator = TimeMachineProgressEstimator()
    private var lastHistoryRefreshAt: Date?

    var latestBackup: Date? {
        backups.first?.date ?? preferences.latestBackup
    }

    var canStartBackup: Bool {
        guard let destination, !status.isRunning, !isPerformingAction else { return false }
        return destination.kind != "Local" || destinationConnected
    }

    func refresh(forceHistory: Bool = false) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let wasRunning = status.isRunning
        async let destinationResult = TimeMachineCommand.run(["destinationinfo", "-X"])
        async let statusResult = TimeMachineCommand.run(["status"])
        let (destinationOutput, statusOutput) = await (destinationResult, statusResult)
        destination = TimeMachineParser.destinations(from: Data(destinationOutput.output.utf8)).first
        status = TimeMachineParser.status(from: statusOutput.output)
        let now = Date()
        progressEstimate = progressEstimator.observe(status, at: now)
        lastUpdatedAt = now
        let historyIsStale = lastHistoryRefreshAt.map { now.timeIntervalSince($0) >= 300 } ?? true
        if forceHistory || backups.isEmpty || (wasRunning && !status.isRunning) || historyIsStale {
            let historyResult = await TimeMachineCommand.run(["listbackups"])
            if historyResult.status == 0 {
                backups = TimeMachineParser.backups(from: historyResult.output)
                historyError = nil
                historyRequiresFullDiskAccess = false
            } else {
                let detail = historyResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
                historyRequiresFullDiskAccess = TimeMachineParser.requiresFullDiskAccess(detail)
                historyError = historyRequiresFullDiskAccess ? nil : "无法读取历史备份，请稍后重试。"
            }
            lastHistoryRefreshAt = now
        }
        if let data = try? Data(contentsOf: URL(fileURLWithPath: "/Library/Preferences/com.apple.TimeMachine.plist")) {
            preferences = TimeMachineParser.preferences(from: data)
        }
        let mountedNames = Set((FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeNameKey],
            options: [.skipHiddenVolumes]
        ) ?? []).compactMap { try? $0.resourceValues(forKeys: [.volumeNameKey]).volumeName })
        destinationConnected = destination.map { mountedNames.contains($0.name) || $0.kind != "Local" } ?? false
        if destinationOutput.status != 0 {
            lastError = destinationOutput.output.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if statusOutput.status != 0 {
            lastError = statusOutput.output.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            lastError = nil
        }
    }

    func startBackup() async {
        guard canStartBackup else { return }
        await perform(["startbackup", "--auto"], failurePrefix: "无法开始备份")
    }

    func stopBackup() async {
        guard status.isRunning, !isPerformingAction else { return }
        await perform(["stopbackup"], failurePrefix: "无法停止备份")
    }

    func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Time-Machine-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    func openFullDiskAccessSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(url)
    }

    func openTimeMachine() {
        let application = URL(fileURLWithPath: "/System/Applications/Time Machine.app")
        NSWorkspace.shared.openApplication(at: application, configuration: .init())
    }

    private func perform(_ arguments: [String], failurePrefix: String) async {
        isPerformingAction = true
        let result = await TimeMachineCommand.run(arguments)
        isPerformingAction = false
        if result.status != 0 {
            let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            lastError = detail.isEmpty ? failurePrefix : "\(failurePrefix)：\(detail)"
        }
        await refresh()
    }
}
