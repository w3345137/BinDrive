import FileProvider
import Foundation

struct Result: Encodable {
    let success: Bool
    let path: String
    let itemIdentifier: String?
    let domainIdentifier: String?
    let error: String?
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: FileProviderEvict <path>\n".utf8))
    exit(2)
}

let path = CommandLine.arguments[1]
let url = URL(fileURLWithPath: path).standardizedFileURL
let semaphore = DispatchSemaphore(value: 0)
var result = Result(
    success: false,
    path: url.path,
    itemIdentifier: nil,
    domainIdentifier: nil,
    error: "operation did not complete"
)

NSFileProviderManager.getIdentifierForUserVisibleFile(at: url) { itemIdentifier, domainIdentifier, error in
    if let error {
        result = Result(
            success: false,
            path: url.path,
            itemIdentifier: nil,
            domainIdentifier: nil,
            error: error.localizedDescription
        )
        semaphore.signal()
        return
    }

    guard let itemIdentifier, let domainIdentifier else {
        result = Result(
            success: false,
            path: url.path,
            itemIdentifier: itemIdentifier?.rawValue,
            domainIdentifier: domainIdentifier?.rawValue,
            error: "File Provider item or domain was not resolved"
        )
        semaphore.signal()
        return
    }

    NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
        guard error == nil,
              let domain = domains.first(where: { $0.identifier == domainIdentifier }),
              let manager = NSFileProviderManager(for: domain) else {
            result = Result(
                success: false,
                path: url.path,
                itemIdentifier: itemIdentifier.rawValue,
                domainIdentifier: domainIdentifier.rawValue,
                error: error?.localizedDescription ?? "File Provider domain was not found"
            )
            semaphore.signal()
            return
        }

        manager.evictItem(identifier: itemIdentifier) { error in
            result = Result(
                success: error == nil,
                path: url.path,
                itemIdentifier: itemIdentifier.rawValue,
                domainIdentifier: domainIdentifier.rawValue,
                error: error?.localizedDescription
            )
            semaphore.signal()
        }
    }
}

guard semaphore.wait(timeout: .now() + 60) == .success else {
    FileHandle.standardError.write(Data("File Provider eviction timed out\n".utf8))
    exit(3)
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
FileHandle.standardOutput.write(try encoder.encode(result))
FileHandle.standardOutput.write(Data("\n".utf8))
exit(result.success ? 0 : 1)
