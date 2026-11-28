import ApplicationServices
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 3,
      let x = Double(CommandLine.arguments[1]),
      let y = Double(CommandLine.arguments[2]) else {
    fputs("用法：finder-ui-automation <x> <y> [菜单项标题]\n", stderr)
    exit(2)
}

guard CGPreflightPostEventAccess(), CGPreflightListenEventAccess() else {
    fputs("缺少辅助功能或输入监控权限\n", stderr)
    exit(3)
}

var point = CGPoint(x: x, y: y)
var resolvedTargetElement: AXUIElement?
let expectedItemTitle = CommandLine.arguments.count >= 5 ? CommandLine.arguments[4] : nil
let expectedContextTitle = CommandLine.arguments.count >= 6 ? CommandLine.arguments[5] : nil
let system = AXUIElementCreateSystemWide()

func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
        return nil
    }
    return value as? String
}

func containsTitle(_ element: AXUIElement, title: String, depth: Int = 0) -> Bool {
    guard depth <= 6 else { return false }
    if stringAttribute(element, kAXTitleAttribute) == title
        || stringAttribute(element, kAXValueAttribute) == title {
        return true
    }
    var childrenValue: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenValue) == .success,
          let children = childrenValue as? [AXUIElement] else { return false }
    return children.contains { containsTitle($0, title: title, depth: depth + 1) }
}

func role(_ element: AXUIElement) -> String? {
    stringAttribute(element, kAXRoleAttribute)
}

func children(of element: AXUIElement) -> [AXUIElement] {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
          let children = value as? [AXUIElement] else { return [] }
    return children
}

func firstElement(withTitle title: String, under element: AXUIElement, depth: Int = 0) -> AXUIElement? {
    guard depth <= 14 else { return nil }
    if stringAttribute(element, kAXTitleAttribute) == title
        || stringAttribute(element, kAXValueAttribute) == title {
        return element
    }
    for child in children(of: element) {
        if let match = firstElement(withTitle: title, under: child, depth: depth + 1) {
            return match
        }
    }
    return nil
}

func parent(of element: AXUIElement) -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &value) == .success,
          let value else { return nil }
    return (value as! AXUIElement)
}

func hasListAncestor(_ element: AXUIElement) -> Bool {
    var current = parent(of: element)
    for _ in 0..<10 {
        guard let candidate = current else { return false }
        let candidateRole = role(candidate)
        if candidateRole == kAXListRole as String
            || candidateRole == kAXOutlineRole as String
            || candidateRole == kAXTableRole as String {
            return true
        }
        current = parent(of: candidate)
    }
    return false
}

func firstListElement(withTitle title: String, under element: AXUIElement, depth: Int = 0) -> AXUIElement? {
    guard depth <= 14 else { return nil }
    if (stringAttribute(element, kAXTitleAttribute) == title
        || stringAttribute(element, kAXValueAttribute) == title),
       hasListAncestor(element) {
        return element
    }
    for child in children(of: element) {
        if let match = firstListElement(withTitle: title, under: child, depth: depth + 1) {
            return match
        }
    }
    return nil
}

func pointValue(_ element: AXUIElement, attribute: String) -> CGPoint? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
          let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    let axValue = unsafeBitCast(value, to: AXValue.self)
    guard
          AXValueGetType(axValue) == .cgPoint else { return nil }
    var result = CGPoint.zero
    return AXValueGetValue(axValue, .cgPoint, &result) ? result : nil
}

func sizeValue(_ element: AXUIElement) -> CGSize? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value) == .success,
          let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    let axValue = unsafeBitCast(value, to: AXValue.self)
    guard
          AXValueGetType(axValue) == .cgSize else { return nil }
    var result = CGSize.zero
    return AXValueGetValue(axValue, .cgSize, &result) ? result : nil
}

func finderTarget(for title: String, contextTitle: String?) -> (CGPoint, AXUIElement)? {
    guard let finder = NSRunningApplication.runningApplications(
        withBundleIdentifier: "com.apple.finder"
    ).first else { return nil }
    let application = AXUIElementCreateApplication(finder.processIdentifier)
    var windowsValue: CFTypeRef?
    guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsValue) == .success,
          let windows = windowsValue as? [AXUIElement] else { return nil }
    for window in windows {
        if let contextTitle,
           firstElement(withTitle: contextTitle, under: window) == nil {
            continue
        }
        guard let titledElement = firstListElement(withTitle: title, under: window) else { continue }
        guard let titleOrigin = pointValue(titledElement, attribute: kAXPositionAttribute as String),
              let titleSize = sizeValue(titledElement), titleSize.width > 0, titleSize.height > 0 else {
            continue
        }
        AXUIElementSetAttributeValue(
            application,
            kAXFrontmostAttribute as CFString,
            kCFBooleanTrue
        )
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        usleep(180_000)
        var rowElement = titledElement
        var ancestor = parent(of: titledElement)
        while let candidate = ancestor {
            if role(candidate) == kAXGroupRole as String,
               let rowOrigin = pointValue(candidate, attribute: kAXPositionAttribute as String),
               let rowSize = sizeValue(candidate), rowSize.width > titleSize.width + 8 {
                rowElement = candidate
                return (
                    CGPoint(
                        x: max(rowOrigin.x + 12, titleOrigin.x - 16),
                        y: titleOrigin.y + titleSize.height / 2
                    ),
                    rowElement
                )
            }
            ancestor = parent(of: candidate)
        }
        return (
            CGPoint(x: titleOrigin.x - 12, y: titleOrigin.y + titleSize.height / 2),
            rowElement
        )
    }
    return nil
}

func pointContainsExpectedTitle(_ point: CGPoint, title: String) -> Bool {
    var candidate: AXUIElement?
    guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &candidate) == .success,
          let candidate else { return false }
    var current: AXUIElement? = candidate
    for _ in 0..<7 {
        guard let element = current else { break }
        if containsTitle(element, title: title) { return true }
        current = parent(of: element)
    }
    return false
}

if let expectedItemTitle {
    guard let resolved = finderTarget(
        for: expectedItemTitle,
        contextTitle: expectedContextTitle
    ) else {
        fputs("右键坐标未命中期望 Finder 项目：\(expectedItemTitle)\n", stderr)
        exit(6)
    }
    point = resolved.0
    resolvedTargetElement = resolved.1
}

// AXShowMenu on Finder's title field opens the text-editing menu. Select the
// containing row, then issue a hardware-level contextual click in its icon area.
if let resolvedTargetElement {
    _ = AXUIElementPerformAction(resolvedTargetElement, kAXPressAction as CFString)
}
CGEvent(
    mouseEventSource: nil,
    mouseType: .leftMouseDown,
    mouseCursorPosition: point,
    mouseButton: .left
)?.post(tap: .cghidEventTap)
usleep(60_000)
CGEvent(
    mouseEventSource: nil,
    mouseType: .leftMouseUp,
    mouseCursorPosition: point,
    mouseButton: .left
)?.post(tap: .cghidEventTap)
usleep(180_000)
CGEvent(
    mouseEventSource: nil,
    mouseType: .rightMouseDown,
    mouseCursorPosition: point,
    mouseButton: .right
)?.post(tap: .cghidEventTap)
usleep(80_000)
CGEvent(
    mouseEventSource: nil,
    mouseType: .rightMouseUp,
    mouseCursorPosition: point,
    mouseButton: .right
)?.post(tap: .cghidEventTap)
usleep(500_000)

let targetTitle = CommandLine.arguments.count >= 4 ? CommandLine.arguments[3] : nil
var discovered: [String: AXUIElement] = [:]

func menuItem(from candidate: AXUIElement) -> AXUIElement? {
    var current: AXUIElement? = candidate
    for _ in 0..<6 {
        guard let element = current else { return nil }
        if stringAttribute(element, kAXRoleAttribute) == kAXMenuItemRole as String {
            return element
        }
        var parent: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
              let next = parent else { return nil }
        current = (next as! AXUIElement)
    }
    return nil
}

// Use the AX-resolved point, not the stale coordinate supplied by AppleScript.
// Finder can open a contextual menu above or below the clicked row and on
// either side of it, especially in column view near a screen edge.
let menuMinY = max(0, point.y - 900)
let menuMaxY = point.y + 900
let menuMinX = max(0, point.x - 700)
let menuMaxX = point.x + 700
for sampleY in stride(from: menuMinY, through: menuMaxY, by: 6) {
    for sampleX in stride(from: menuMinX, through: menuMaxX, by: 18) {
        var candidate: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(sampleX), Float(sampleY), &candidate) == .success,
              let candidate,
              let item = menuItem(from: candidate),
              let title = stringAttribute(item, kAXTitleAttribute),
              !title.isEmpty else { continue }
        discovered[title] = item
    }
}

for title in discovered.keys.sorted() {
    print(title)
}

if let targetTitle {
    guard let item = discovered[targetTitle] else {
        fputs("未找到右键菜单项：\(targetTitle)\n", stderr)
        exit(4)
    }
    guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else {
        fputs("无法点击右键菜单项：\(targetTitle)\n", stderr)
        exit(5)
    }
}
