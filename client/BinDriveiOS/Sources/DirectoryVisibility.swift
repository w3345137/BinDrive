import Foundation

enum DirectoryVisibility {
    static func isVisible(_ path: String) -> Bool {
        !path.split(separator: "/").contains { part in
            part.first == "." || part.caseInsensitiveCompare("@eaDir") == .orderedSame
                || part.caseInsensitiveCompare("#recycle") == .orderedSame
                || part.caseInsensitiveCompare("#snapshot") == .orderedSame
                || part.contains(".bindrive-partial-") || part.contains(".bindrive-resumable-")
        }
    }
}

struct DirectoryCursor: Equatable {
    var offset = 0
    var snapshot: String?
}

struct VisibleDirectoryPage {
    let files: [NASFile]
    let next: DirectoryCursor?

    // The NAS offset counts raw entries. Two columns browsing the same directory
    // each retain their own snapshot and cursor.
    static func load(from start: DirectoryCursor,
                     fetch: (DirectoryCursor) async throws -> Listing.Payload) async throws -> Self {
        var cursor = start
        var visible: [NASFile] = []
        repeat {
            try Task.checkCancellation()
            let page = try await fetch(cursor)
            visible.append(contentsOf: page.files.filter { DirectoryVisibility.isVisible($0.path) })
            cursor.offset += page.files.count
            cursor.snapshot = page.snapshot
            if cursor.offset >= page.total { return Self(files: visible, next: nil) }
            guard !page.files.isEmpty else { throw ConnectionFailure.configuration }
        } while visible.count < 200
        return Self(files: visible, next: cursor)
    }
}
