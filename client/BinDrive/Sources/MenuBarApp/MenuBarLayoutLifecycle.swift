import AppKit
import CoreGraphics

/// Weak box used as CGDisplayRegisterReconfigurationCallback userInfo so the
/// C callback can never dereference a deallocated lifecycle observer.
private final class DisplayReconfigurationBox: @unchecked Sendable {
    weak var owner: MenuBarLayoutLifecycle?
    let generation: Int
    init(owner: MenuBarLayoutLifecycle, generation: Int) {
        self.owner = owner
        self.generation = generation
    }
}

private func menuBarDisplayReconfigurationCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    _ = display
    guard let userInfo else { return }
    let box = Unmanaged<DisplayReconfigurationBox>.fromOpaque(userInfo).takeUnretainedValue()
    let isBegin = flags.contains(.beginConfigurationFlag)
    let generation = box.generation
    Task { @MainActor in
        box.owner?.handleDisplayReconfiguration(isBegin: isBegin, generation: generation)
    }
}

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
        case displayReconfigurationBegan = "display reconfiguration began"
        case displayReconfigurationEnded = "display reconfiguration ended"
    }
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    private var epoch = 0
    private var displayCallbackBox: Unmanaged<DisplayReconfigurationBox>?
    private var isDisplayReconfiguring = false
    private var displayReconfigTimeout: Task<Void, Never>?
    private let workspace: NotificationCenter
    private let application: NotificationCenter
    private let registerDisplayCallback: Bool
    private let receive: @MainActor (Event) -> Void

    init(workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
         application: NotificationCenter = .default,
         registerDisplayCallback: Bool = true,
         receive: @escaping @MainActor (Event) -> Void) {
        self.workspace = workspace
        self.application = application
        self.registerDisplayCallback = registerDisplayCallback
        self.receive = receive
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
        if registerDisplayCallback {
            let box = Unmanaged.passRetained(DisplayReconfigurationBox(owner: self, generation: generation))
            if CGDisplayRegisterReconfigurationCallback(menuBarDisplayReconfigurationCallback, box.toOpaque()) == .success {
                displayCallbackBox = box
            } else {
                box.release()
            }
        }
    }

    func stop() {
        epoch += 1
        tokens.forEach { $0.0.removeObserver($0.1) }
        tokens.removeAll()
        displayReconfigTimeout?.cancel()
        displayReconfigTimeout = nil
        isDisplayReconfiguring = false
        if let box = displayCallbackBox {
            CGDisplayRemoveReconfigurationCallback(menuBarDisplayReconfigurationCallback, box.toOpaque())
            box.release()
            displayCallbackBox = nil
        }
    }

    /// Exposed for deterministic unit testing and C callback forwarding.
    func handleDisplayReconfiguration(isBegin: Bool, generation: Int? = nil) {
        let targetGeneration = generation ?? epoch
        guard epoch == targetGeneration else { return }
        if isBegin {
            displayReconfigTimeout?.cancel()
            displayReconfigTimeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard let self, self.epoch == targetGeneration, self.isDisplayReconfiguring else { return }
                self.isDisplayReconfiguring = false
                self.displayReconfigTimeout = nil
                self.receive(.displayReconfigurationEnded)
            }
            if !isDisplayReconfiguring {
                isDisplayReconfiguring = true
                receive(.displayReconfigurationBegan)
            }
        } else if isDisplayReconfiguring {
            displayReconfigTimeout?.cancel()
            displayReconfigTimeout = nil
            isDisplayReconfiguring = false
            receive(.displayReconfigurationEnded)
        }
    }
}
