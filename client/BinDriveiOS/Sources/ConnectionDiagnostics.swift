import Foundation

/// New logs contain only controlled event fields. Legacy app.log is deliberately
/// excluded from exports because it contained account, host and directory names.
final class ConnectionDiagnostics {
    private let queue = DispatchQueue(label: "bindrive.mobile.diagnostics")
    private let file: URL
    init(base: URL) { file = base.appendingPathComponent("connection-diagnostics.log") }
    func record(_ event: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(event)\n"
        queue.async { [file] in
            var data = (try? Data(contentsOf: file)) ?? Data()
            data.append(Data(line.utf8))
            if data.count > 256 * 1024 {
                data = data.suffix(192 * 1024)
                if let newline = data.firstIndex(of: 10) { data = data.suffix(from: data.index(after: newline)) }
            }
            try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }
    func export(bridge: String, version: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [file] in
                do {
                    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ConnectionDiagnostics")
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let url = directory.appendingPathComponent("BinDrive-connection.txt")
                    let log = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                    let text = "BinDrive \(version)\n\(log)\nBridge events (no credentials or file paths):\n\(bridge)\n"
                    try Data(text.utf8).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    continuation.resume(returning: url)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
