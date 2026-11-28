import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 2,
      let ownerPID = Int(CommandLine.arguments[1]) else {
    fputs("usage: menu-popover-inspector <pid>\n", stderr)
    exit(2)
}

let windowInfo = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
let candidates = windowInfo.compactMap { window -> [String: Any]? in
    guard window[kCGWindowOwnerPID as String] as? Int == ownerPID,
          let boundsValue = window[kCGWindowBounds as String],
          let bounds = CGRect(dictionaryRepresentation: boundsValue as! CFDictionary),
          bounds.width >= 400,
          bounds.height >= 200 else {
        return nil
    }
    return [
        "windowNumber": window[kCGWindowNumber as String] as? Int ?? 0,
        "onscreen": window[kCGWindowIsOnscreen as String] as? Bool ?? false,
        "width": Int(bounds.width.rounded()),
        "height": Int(bounds.height.rounded())
    ]
}

let visibleCount = candidates.filter { $0["onscreen"] as? Bool == true }.count
let payload: [String: Any] = [
    "ownerPID": ownerPID,
    "visibleCount": visibleCount,
    "windows": candidates
]
let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
FileHandle.standardOutput.write(data)
FileHandle.standardOutput.write(Data("\n".utf8))
