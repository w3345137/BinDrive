import ApplicationServices
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 3,
      let x = Double(CommandLine.arguments[1]),
      let y = Double(CommandLine.arguments[2]) else {
    fputs("用法：screen-point-click <x> <y>\n", stderr)
    exit(2)
}

guard CGPreflightPostEventAccess() else {
    fputs("缺少辅助功能权限\n", stderr)
    exit(3)
}

let point = CGPoint(x: x, y: y)
CGEvent(
    mouseEventSource: nil,
    mouseType: .leftMouseDown,
    mouseCursorPosition: point,
    mouseButton: .left
)?.post(tap: .cghidEventTap)
usleep(80_000)
CGEvent(
    mouseEventSource: nil,
    mouseType: .leftMouseUp,
    mouseCursorPosition: point,
    mouseButton: .left
)?.post(tap: .cghidEventTap)
