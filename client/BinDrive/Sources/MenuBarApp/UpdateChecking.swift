import AppKit

/// Source builds never fetch or install binaries from a maintainer's feed.
@MainActor
final class UpdateCheckingModel {
    static let shared = UpdateCheckingModel()

    func checkForUpdatesNow() {
        NSWorkspace.shared.open(URL(string: "https://github.com/w3345137/BinDrive/commits/main/")!)
    }
}
