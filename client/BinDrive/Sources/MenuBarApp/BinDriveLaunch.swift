import Foundation
import CoreFoundation
import CoreGraphics

/// Decide before constructing SwiftUI's App/delegate or NSApplication. A
/// same-bundle utility process must not enter the GUI registration lifecycle.
enum BinDriveLaunchRoute: Equatable {
    enum Rejection: Equatable { case invalidArguments, storeArgumentsUnsupported }
    case application
    case menuMaintenance
    case commandLine
    case help
    case rejected(Rejection)
}

enum BinDriveLaunchPolicy {
    static let menuMaintenanceCommands: Set<String> = [
        "--validate-menu-move-transaction", "--menu-bar-smoke-test", "--arrange-menu-bar-once"
    ]

    static func route(arguments: [String], commandArgumentCounts: [String: Int],
                      isAppStore: Bool, isTestHost: Bool) -> BinDriveLaunchRoute {
        if isTestHost || arguments.isEmpty { return .application }
        if isAppStore { return .rejected(.storeArgumentsUnsupported) }
        guard let first = arguments.first,
              commandArgumentCounts[first] == arguments.count - 1 else { return .rejected(.invalidArguments) }
        if first == "--help" || first == "--validate-cli-contract" { return .help }
        if menuMaintenanceCommands.contains(first) { return .menuMaintenance }
        return .commandLine
    }

    /// Read-only menu diagnostics need display geometry, not NSScreen/AppKit.
    static func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
        return displays.prefix(Int(count)).map { CGDisplayBounds($0) }
    }
}

/// Foundation's main run loop services MainActor and File Provider callbacks
/// without starting NSApplication. Retain the CLI model until its own exit.
@MainActor
final class BinDriveCommandLineLifetime {
    private var owner: AnyObject?
    private var keepAlive: CFRunLoopSource?

    init(start: () -> AnyObject) {
        var context = CFRunLoopSourceContext()
        context.perform = { _ in }
        let source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)
        keepAlive = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        owner = start()
    }

    func run() -> Never {
        withExtendedLifetime(self) { CFRunLoopRun() }
        // Normal CLI completion exits explicitly with its operation's status.
        fputs("命令行回调循环意外停止\n", stderr)
        exit(1)
    }

    func invalidate() {
        if let keepAlive {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), keepAlive, .commonModes)
            CFRunLoopSourceInvalidate(keepAlive)
        }
        keepAlive = nil
        owner = nil
    }
}
