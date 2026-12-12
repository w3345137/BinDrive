import Foundation
import Darwin
import Security
import LocalAuthentication
import BinDriveCore

struct CustomSearchCredential: Codable, Sendable {
    let name, service, account: String
}
struct CustomSearchProvider: Codable, Sendable {
    let version: Int
    let id, name, keyword: String
    let enabled: Bool
    let executable: String
    let arguments: [String]
    let minQueryLength: Int
    let secrets: [CustomSearchCredential]
}
struct CustomSearchItem: Codable, Equatable, Sendable {
    let id, title, subtitle: String
    let actionTitle: String?
    let payload: [String: String]?
}
struct CustomSearchResponse: Codable, Sendable {
    let version: Int
    let items: [CustomSearchItem]?
    let fileURL: String?
    let message: String?
}
struct CustomSearchRequest: Encodable, Sendable {
    let version = 1
    let operation: String
    let query: String?
    let item: CustomSearchItem?
    let secrets: [String: String]
}
struct CustomSearchFailure: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

enum CustomSearchStore {
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/BinDrive/CustomSearch", isDirectory: true)
    }
    struct Snapshot: Sendable {
        var providers: [CustomSearchProvider] = []
        var errors: [String] = []
        var keywordErrors: [String: String] = [:]
        func error(for query: String) -> String? {
            let keyword = query.split(whereSeparator: \.isWhitespace).first.map(String.init)?.lowercased() ?? ""
            return keyword == "in" ? nil : keywordErrors[keyword]
        }
    }
    /// One broken extension never disables native search or other extensions.
    static func scan(at directory: URL = directory) -> Snapshot {
        var result = Snapshot()
        guard FileManager.default.fileExists(atPath: directory.path) else { return result }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            var ids = Set<String>(), keywords = Set<String>()
            for url in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.path < $1.path }) {
                do {
                    guard let provider = try readProvider(at: url, directory: directory) else { continue }
                    let keyword = provider.keyword.lowercased()
                    guard !ids.contains(provider.id), !keywords.contains(keyword) else {
                        let message = "自定义搜索的标识或关键词重复：\(url.lastPathComponent)"
                        for previous in result.providers where previous.id == provider.id || previous.keyword.lowercased() == keyword {
                            result.keywordErrors[previous.keyword.lowercased()] = message
                        }
                        result.providers.removeAll { $0.id == provider.id || $0.keyword.lowercased() == keyword }
                        result.keywordErrors[keyword] = message
                        throw CustomSearchFailure(text: message)
                    }
                    ids.insert(provider.id); keywords.insert(keyword)
                    if result.keywordErrors[keyword] == nil { result.providers.append(provider) }
                } catch {
                    result.errors.append(error.localizedDescription)
                    // Only bounded, valid JSON can identify a failing keyword.
                    if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                       attributes[.type] as? FileAttributeType == .typeRegular,
                       let size = attributes[.size] as? NSNumber, size.intValue <= 65_536,
                       let data = try? Data(contentsOf: url),
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let keyword = json["keyword"] as? String, keyword.lowercased() != "in" {
                        result.keywordErrors[keyword.lowercased()] = error.localizedDescription
                        result.providers.removeAll { $0.keyword.lowercased() == keyword.lowercased() }
                    }
                }
            }
        } catch { result.errors.append(error.localizedDescription) }
        return result
    }
    /// Strict entry point for explicit configuration validation.
    static func load(at directory: URL = directory) throws -> [CustomSearchProvider] {
        let result = scan(at: directory)
        if let error = result.errors.first { throw CustomSearchFailure(text: error) }
        return result.providers
    }
    private static func readProvider(at url: URL, directory: URL) throws -> CustomSearchProvider? {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= 65_536,
                  attributes[.type] as? FileAttributeType == .typeRegular else {
                throw CustomSearchFailure(text: "自定义搜索配置过大或不是普通文件：\(url.lastPathComponent)")
            }
            let data = try Data(contentsOf: url)
            guard data.count <= 65_536, let provider = try? JSONDecoder().decode(CustomSearchProvider.self, from: data),
                  provider.version == 1, !provider.id.isEmpty, !provider.name.isEmpty,
                  provider.keyword.range(of: "^[a-zA-Z][a-zA-Z0-9_-]{0,31}$", options: .regularExpression) != nil,
                  provider.keyword.lowercased() != "in", (1...100).contains(provider.minQueryLength),
                  provider.arguments.count <= 20, provider.secrets.count <= 8,
                  Set(provider.secrets.map(\.name)).count == provider.secrets.count else {
                throw CustomSearchFailure(text: "自定义搜索配置无效：\(url.lastPathComponent)")
            }
            guard provider.enabled else { return nil }
            _ = try executableURL(for: provider, directory: directory)
            return provider
    }
    static func executableURL(for provider: CustomSearchProvider, directory: URL = directory) throws -> URL {
        guard !provider.executable.hasPrefix("/"), !provider.executable.isEmpty else {
            throw CustomSearchFailure(text: "适配程序必须位于自定义搜索文件夹内")
        }
        let root = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let url = directory.appendingPathComponent(provider.executable).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(root), FileManager.default.isExecutableFile(atPath: url.path) else {
            throw CustomSearchFailure(text: "找不到可执行的自定义搜索适配程序")
        }
        return url
    }
}

actor CustomSearchService {
    private let directory: URL
    init(directory: URL = CustomSearchStore.directory) { self.directory = directory }
    func request(providerID: String, operation: String, query: String? = nil, item: CustomSearchItem? = nil) async throws -> CustomSearchResponse {
        guard operation == "search" || operation == "action" else {
            throw CustomSearchFailure(text: "不支持的自定义搜索操作")
        }
        guard let provider = CustomSearchStore.scan(at: directory).providers.first(where: { $0.id == providerID }) else {
            throw CustomSearchFailure(text: "自定义搜索已关闭或配置已变更")
        }
        var secrets: [String: String] = [:]
        let authentication = LAContext()
        authentication.interactionNotAllowed = true
        for reference in provider.secrets {
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: reference.service, kSecAttrAccount as String: reference.account,
                kSecAttrAccessGroup as String: BinDrivePaths.keychainAccessGroupIdentifier,
                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
                kSecUseAuthenticationContext as String: authentication]
            var value: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
                  let data = value as? Data, let text = String(data: data, encoding: .utf8) else {
                throw CustomSearchFailure(text: "自定义搜索凭据不可用，请更新本机登录会话")
            }
            secrets[reference.name] = text
        }
        let input = try JSONEncoder().encode(CustomSearchRequest(operation: operation, query: query, item: item, secrets: secrets))
        let executable = try CustomSearchStore.executableURL(for: provider, directory: directory)
        let cancellation = MetadataQueryCancellation()
        return try await withTaskCancellationHandler {
            try await Task.detached {
                let output = try Self.run(executable: executable, arguments: provider.arguments, input: input, cancellation: cancellation, timeout: operation == "search" ? 20 : 90)
                let response = try JSONDecoder().decode(CustomSearchResponse.self, from: output)
                guard response.version == 1, (response.items?.count ?? 0) <= 100 else {
                    throw CustomSearchFailure(text: "适配程序返回的数据不符合搜索协议")
                }
                try Task.checkCancellation()
                return response
            }.value
        } onCancel: { cancellation.cancel() }
    }

    /// No shell, no credential argv/environment, bounded output and timeout.
    nonisolated static func run(executable: URL, arguments: [String], input: Data,
        cancellation: MetadataQueryCancellation, timeout: TimeInterval) throws -> Data {
        guard input.count <= 262_144 else { throw CustomSearchFailure(text: "搜索请求过大") }
        if cancellation.isCancelled { throw CancellationError() }
        // A private process group owns the complete adapter job, even when its
        // leader exits before a descendant closes stdout. Keep the leader
        // unreaped until cleanup so its PID/group cannot be recycled.
        let stdout = Pipe(), stdin = Pipe()
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_adddup2(&actions, stdin.fileHandleForReading.fileDescriptor, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stdout.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)
        let argv: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { $0.withCString { strdup($0) } } + [nil]
        let environmentStrings: [String] = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8"]
        let env: [UnsafeMutablePointer<CChar>?] = environmentStrings.map { $0.withCString { strdup($0) } } + [nil]
        defer { argv.forEach { free($0) }; env.forEach { free($0) } }
        var pid: pid_t = 0
        let result = argv.withUnsafeBufferPointer { args in
            env.withUnsafeBufferPointer { environment in
                posix_spawn(&pid, executable.path, &actions, &attributes,
                    UnsafeMutablePointer(mutating: args.baseAddress!), UnsafeMutablePointer(mutating: environment.baseAddress!))
            }
        }
        guard result == 0 else { throw CustomSearchFailure(text: "无法启动自定义搜索适配程序（\(result)）") }
        defer {
            kill(-pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            try? stdout.fileHandleForReading.close()
            try? stdin.fileHandleForWriting.close()
        }
        try? stdout.fileHandleForWriting.close()
        try? stdin.fileHandleForReading.close()
        let descriptor = stdout.fileHandleForReading.fileDescriptor
        let writer = stdin.fileHandleForWriting.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        _ = fcntl(writer, F_SETFL, O_NONBLOCK)
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
        let start = ProcessInfo.processInfo.systemUptime
        var sent = 0, inputClosed = false, outputClosed = false
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            if cancellation.isCancelled { throw CancellationError() }
            if ProcessInfo.processInfo.systemUptime - start > timeout {
                throw CustomSearchFailure(text: "自定义搜索超时")
            }
            if !inputClosed {
                if sent < input.count {
                    let count = input.withUnsafeBytes { bytes in
                        Darwin.write(writer, bytes.baseAddress!.advanced(by: sent), input.count - sent)
                    }
                    if count > 0 { sent += count }
                    else if count < 0 && errno != EAGAIN && errno != EINTR {
                        try? stdin.fileHandleForWriting.close(); inputClosed = true
                    }
                }
                if sent == input.count {
                    try? stdin.fileHandleForWriting.close(); inputClosed = true
                }
            }
            if !outputClosed {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                if count > 0 {
                    output.append(contentsOf: buffer.prefix(count))
                    if output.count > 1_048_576 { throw CustomSearchFailure(text: "适配程序返回内容过大") }
                } else if count == 0 { outputClosed = true }
                else if errno != EAGAIN && errno != EINTR { throw CustomSearchFailure(text: "无法读取适配程序结果") }
            }
            if outputClosed {
                var info = siginfo_t()
                if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid {
                    guard info.si_code == CLD_EXITED && info.si_status == 0 else {
                        throw CustomSearchFailure(text: "自定义搜索执行失败，请检查适配程序和登录会话")
                    }
                    return output
                }
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }
}
