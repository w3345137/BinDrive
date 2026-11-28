import CoreGraphics
import Foundation

let generatedMarker: Int64 = 0x4249_4E44_5249_5645
let trackpadMode = CommandLine.arguments.contains("--trackpad")
var physicalEvents = 0
var generatedEvents = 0
var generatedDelta = 0.0

let mask = CGEventMask(1) << CGEventType.scrollWheel.rawValue
guard let tap = CGEvent.tapCreate(
    tap: .cgSessionEventTap,
    place: .tailAppendEventTap,
    options: .listenOnly,
    eventsOfInterest: mask,
    callback: { _, type, event, _ in
        guard type == .scrollWheel else { return Unmanaged.passUnretained(event) }
        if event.getIntegerValueField(.eventSourceUserData) == generatedMarker {
            generatedEvents += 1
            generatedDelta += event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
        } else {
            physicalEvents += 1
        }
        return Unmanaged.passUnretained(event)
    },
    userInfo: nil
) else {
    fputs("Unable to create observation event tap\n", stderr)
    exit(2)
}

let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)

DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
    guard let event = CGEvent(
        scrollWheelEvent2Source: nil,
        units: .line,
        wheelCount: 1,
        wheel1: 1,
        wheel2: 0,
        wheel3: 0
    ) else { return }
    event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
    event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
    event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
    if trackpadMode {
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)
    }
    event.post(tap: .cghidEventTap)
}

DispatchQueue.main.asyncAfter(deadline: .now() + 1.25) {
    let payload: [String: Any] = [
        "physicalEventsObserved": physicalEvents,
        "generatedEventsObserved": generatedEvents,
        "generatedPointDelta": generatedDelta,
        "mode": trackpadMode ? "trackpad-pass-through" : "mouse-smoothing",
        "success": trackpadMode
            ? (physicalEvents > 0 && generatedEvents == 0)
            : (physicalEvents == 0 && generatedEvents > 1 && generatedDelta < 0),
    ]
    let data = try! JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
    CFRunLoopStop(CFRunLoopGetMain())
}

CFRunLoopRun()
