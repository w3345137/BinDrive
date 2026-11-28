@preconcurrency import FileProvider
import Foundation

/// An ordinary directory page is tied to its container and listing revision.
/// The keyset is interpreted with SQLite's name-NOCASE/id ordering by the store;
/// translating it into a Swift string comparison would change that ordering.
enum DirectoryEnumerationPage {
    struct Cursor: Codable, Equatable, Sendable {
        let version: Int
        let container: String
        let revision: Int
        let lastName: String
        let lastID: String

        init(container: String, revision: Int, lastName: String, lastID: String) {
            version = 1
            self.container = container
            self.revision = revision
            self.lastName = lastName
            self.lastID = lastID
        }
    }

    static func decode(_ page: NSFileProviderPage, container: NSFileProviderItemIdentifier) throws -> Cursor? {
        if page.rawValue == NSFileProviderPage.initialPageSortedByName as Data
            || page.rawValue == NSFileProviderPage.initialPageSortedByDate as Data { return nil }
        guard page.rawValue.count <= 16 * 1024,
              let cursor = try? JSONDecoder().decode(Cursor.self, from: page.rawValue),
              cursor.version == 1, cursor.container == container.rawValue,
              cursor.revision >= 0, !cursor.lastName.isEmpty, !cursor.lastID.isEmpty else {
            throw NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.pageExpired.rawValue)
        }
        return cursor
    }

    static func encode(_ cursor: Cursor) throws -> NSFileProviderPage {
        NSFileProviderPage(try JSONEncoder().encode(cursor))
    }
}
