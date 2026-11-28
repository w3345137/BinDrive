import AppKit
import CoreGraphics
import Foundation

typealias CGSConnectionID = Int32

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> CGSConnectionID

@_silgen_name("CGSGetWindowCount")
func CGSGetWindowCount(
    _ connection: CGSConnectionID,
    _ targetConnection: CGSConnectionID,
    _ count: inout Int32
) -> CGError

@_silgen_name("CGSGetProcessMenuBarWindowList")
func CGSGetProcessMenuBarWindowList(
    _ connection: CGSConnectionID,
    _ targetConnection: CGSConnectionID,
    _ capacity: Int32,
    _ list: UnsafeMutablePointer<CGWindowID>,
    _ count: inout Int32
) -> CGError

var capacity: Int32 = 0
guard CGSGetWindowCount(CGSMainConnectionID(), 0, &capacity) == .success, capacity > 0 else {
    fputs("Unable to read WindowServer window count\n", stderr)
    exit(1)
}

var identifiers = [CGWindowID](repeating: 0, count: Int(capacity))
var actualCount: Int32 = 0
guard CGSGetProcessMenuBarWindowList(
    CGSMainConnectionID(),
    0,
    capacity,
    &identifiers,
    &actualCount
) == .success else {
    fputs("CGSGetProcessMenuBarWindowList failed\n", stderr)
    exit(2)
}

let rows: [[String: Any]] = identifiers.prefix(Int(actualCount)).compactMap { identifier in
    var pointer = UnsafeRawPointer(bitPattern: Int(identifier))
    guard let array = CFArrayCreate(kCFAllocatorDefault, &pointer, 1, nil),
          let descriptions = CGWindowListCreateDescriptionFromArray(array) as? [[CFString: Any]],
          let info = descriptions.first,
          let bounds = info[kCGWindowBounds] as? NSDictionary,
          let frame = CGRect(dictionaryRepresentation: bounds),
          let pid = info[kCGWindowOwnerPID] as? pid_t else { return nil }
    return [
        "windowID": identifier,
        "pid": pid,
        "owner": info[kCGWindowOwnerName] as? String ?? "",
        "title": info[kCGWindowName] as? String ?? "",
        "x": frame.minX,
        "y": frame.minY,
        "width": frame.width,
        "height": frame.height,
        "onScreen": info[kCGWindowIsOnscreen] as? Bool ?? false,
    ]
}

let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
FileHandle.standardOutput.write(data)
FileHandle.standardOutput.write(Data("\n".utf8))
