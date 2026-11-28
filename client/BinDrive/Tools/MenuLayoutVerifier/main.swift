import AppKit

let windows = MenuBarWindowBridge.windows()
let owned = windows.filter { NSRunningApplication(processIdentifier: $0.ownerPID)?.bundleIdentifier == "com.workbuddy.bindrive" }
let main = owned.first { $0.title == "BinDriveMain" }
let modes = UserDefaults.standard.persistentDomain(forName: "com.workbuddy.bindrive")?["menu-bar-icon-hiding.modes"] as? [String: String] ?? [:]
let hiding = modes.values.contains { $0 != "visible" }
let screens = NSScreen.screens.compactMap { screen -> CGRect? in
    guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
    return CGDisplayBounds(id.uint32Value)
}
var result: [String: Any] = ["hiddenModeConfigured": hiding, "passed": false]
if let path = CommandLine.arguments.dropFirst().first,
   let data = FileManager.default.contents(atPath: path) {
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    if let report = try? decoder.decode(MenuBarLayoutReport.self, from: data),
       let build = Bundle(path: "/Applications/BinDrive.app")?.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
       report.build == build {
        let health = report.liveHealth(windows: windows, screens: screens)
        result["mainVisible"] = health.mainVisible
        result["gateAdjacent"] = health.gateAdjacent
        result["exposedHiddenIDs"] = health.exposedHiddenIDs
        result["misplacedVisibleIDs"] = health.misplacedVisibleIDs
        result["fixedSystemIDs"] = health.fixedSystemIDs
        result["policySatisfied"] = health.policySatisfied
        result["dragAttemptCount"] = report.dragAttemptCount
        result["phase"] = report.phase
        result["passed"] = health.boundaryReady && report.enabled == hiding
    }
} else if !hiding {
    result["mainVisible"] = main?.onScreen == true
    result["gateAdjacent"] = true
    result["passed"] = main?.onScreen == true
}
print(String(data: try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), encoding: .utf8)!)
exit(result["passed"] as? Bool == true ? 0 : 1)
