import AppKit

/// Observer epochs prevent a queued event from a previous feature lifetime
/// from repairing (or resurrecting) a disabled menu-bar boundary.
@MainActor
final class MenuBarLayoutLifecycle {
    enum Event: String, Sendable {
        case sleep = "system sleeping"
        case wake = "system wake"
        case screenWake = "display wake"
        case space = "active space changed"
        case screen = "screen parameters"
        case application = "active application changed"
    }
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    private var epoch = 0
    private let workspace: NotificationCenter
    private let application: NotificationCenter
    private let receive: @MainActor (Event) -> Void

    init(workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
         application: NotificationCenter = .default,
         receive: @escaping @MainActor (Event) -> Void) {
        self.workspace = workspace; self.application = application; self.receive = receive
    }
    func start() {
        stop()
        let generation = epoch
        let registrations: [(NotificationCenter, Notification.Name, Event)] = [
            (workspace, NSWorkspace.willSleepNotification, .sleep),
            (workspace, NSWorkspace.didWakeNotification, .wake),
            (workspace, NSWorkspace.screensDidWakeNotification, .screenWake),
            (workspace, NSWorkspace.activeSpaceDidChangeNotification, .space),
            (workspace, NSWorkspace.didActivateApplicationNotification, .application),
            (application, NSApplication.didChangeScreenParametersNotification, .screen)
        ]
        for (center, name, event) in registrations {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.epoch == generation else { return }
                    self.receive(event)
                }
            }
            tokens.append((center, token))
        }
    }
    func stop() {
        epoch += 1
        tokens.forEach { $0.0.removeObserver($0.1) }
        tokens.removeAll()
    }
}
