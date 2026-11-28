import Foundation

// App Store builds never load or execute user-supplied search adapters.
struct CustomSearchProvider: Sendable {
    let id: String
    let name: String
    let keyword: String
    let minQueryLength: Int
}

struct CustomSearchItem: Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let actionTitle: String?
}

struct CustomSearchResponse: Sendable {
    let items: [CustomSearchItem]?
    let fileURL: String?
    let message: String?
}

struct CustomSearchFailure: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

enum CustomSearchStore {
    static var directory: URL { FileManager.default.homeDirectoryForCurrentUser }

    struct Snapshot: Sendable {
        let providers: [CustomSearchProvider] = []
        let errors: [String] = []
        func error(for query: String) -> String? { nil }
    }

    static func scan() -> Snapshot { Snapshot() }
    static func load() throws -> [CustomSearchProvider] { [] }
}

actor CustomSearchService {
    func request(providerID: String, operation: String, query: String? = nil, item: CustomSearchItem? = nil) async throws -> CustomSearchResponse {
        throw CustomSearchFailure(text: "App Store 版不支持可执行的自定义搜索适配程序")
    }
}
