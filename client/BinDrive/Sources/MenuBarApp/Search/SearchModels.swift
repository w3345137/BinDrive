import Foundation

enum LauncherQuery: Equatable {
    case name(String)
    case contents(String)
    case custom(providerID: String, term: String)

    init(rawValue: String, providers: [CustomSearchProvider] = (try? CustomSearchStore.load()) ?? []) {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("in ") {
            self = .contents(String(value.dropFirst(3)).trimmingCharacters(in: .whitespaces)); return
        }
        let pieces = value.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        if let keyword = pieces.first, let provider = providers.first(where: { $0.keyword.caseInsensitiveCompare(String(keyword)) == .orderedSame }) {
            self = .custom(providerID: provider.id, term: pieces.count == 2 ? String(pieces[1]).trimmingCharacters(in: .whitespaces) : ""); return
        }
        self = .name(value)
    }
    var term: String {
        switch self {
        case let .name(value), let .contents(value), let .custom(_, value): value
        }
    }
}
enum LauncherResultKind: String, Sendable {
    case localFile, nasFile, application, custom
}
struct LauncherResult: Identifiable, Equatable, Sendable {
    let id, title, subtitle: String
    let kind: LauncherResultKind
    let url: URL?
    let remotePath: String?
    var customProviderID: String? = nil
    var customItem: CustomSearchItem? = nil
}
