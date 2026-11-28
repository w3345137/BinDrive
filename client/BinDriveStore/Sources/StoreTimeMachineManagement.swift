import AppKit
import Observation

/// The sandboxed edition links to the system Time Machine UI without claiming
/// access to backup state or invoking the tmutil command-line controller.
@MainActor
@Observable
final class TimeMachineManagementModel {
    func openTimeMachine() {
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/Time Machine.app"),
            configuration: .init()
        )
    }

    func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Time-Machine-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
}
