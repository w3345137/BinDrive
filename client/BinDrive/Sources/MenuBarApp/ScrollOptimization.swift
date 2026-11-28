import AppKit
import CoreGraphics
import Foundation
import Observation

struct ScrollApplicationRule: Codable, Equatable, Identifiable, Sendable {
    var executablePath: String
    var displayName: String
    var reverse: Bool
    var smooth: Bool

    var id: String { executablePath }
}

struct ScrollRuntimeOptions: Equatable, Sendable {
    var reverse: Bool
    var smooth: Bool
    var speed: Double
    var step: Double
    var duration: Double
}

struct ScrollRuntimeConfiguration: Equatable, Sendable {
    var global: ScrollRuntimeOptions
    var applicationRules: [ScrollApplicationRule]

    func options(forExecutablePath path: String?) -> ScrollRuntimeOptions {
        guard let path else { return global }
        let normalizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let rule = applicationRules.first(where: {
            URL(fileURLWithPath: $0.executablePath).standardizedFileURL.path == normalizedPath
        }) else {
            return global
        }
        return ScrollRuntimeOptions(
            reverse: rule.reverse,
            smooth: rule.smooth,
            speed: global.speed,
            step: global.step,
            duration: global.duration
        )
    }
}

enum ScrollDeviceClassifier {
    static func isTrackpad(isContinuous: Int64, phase: Int64, momentumPhase: Int64) -> Bool {
        isContinuous != 0 || phase != 0 || momentumPhase != 0
    }
}

/// Time-based integration with error diffusion: fractional displacement is
/// carried to the next frame instead of discarded by integer pixel events.
struct SmoothWheelDynamics {
    private(set) var remainingX = 0.0
    private(set) var remainingY = 0.0
    private var carryX = 0.0
    private var carryY = 0.0
    private var age = 0.0
    private var duration = 0.17
    private(set) var isActive = false

    mutating func enqueue(x: Double, y: Double, duration: Double) {
        if x * remainingX < 0 { remainingX = 0; carryX = 0 }
        if y * remainingY < 0 { remainingY = 0; carryY = 0 }
        remainingX += x; remainingY += y
        self.duration = max(0.06, min(duration, 0.45))
        age = 0
        isActive = remainingX != 0 || remainingY != 0
    }
    mutating func advance(seconds: Double) -> (x: Int32, y: Int32) {
        guard isActive else { return (0, 0) }
        let dt = max(0, seconds)
        age += dt
        let finishing = age >= duration
        let fraction = finishing ? 1 : 1 - exp(-4 * dt / duration)
        let x = remainingX * fraction, y = remainingY * fraction
        remainingX -= x; remainingY -= y
        carryX += x; carryY += y
        let px = carryX.rounded(), py = carryY.rounded()
        carryX -= px; carryY -= py
        if finishing { reset() }
        return (Int32(clamping: Int64(px)), Int32(clamping: Int64(py)))
    }
    mutating func reset() { remainingX = 0; remainingY = 0; carryX = 0; carryY = 0; age = 0; isActive = false }
}

enum ScrollEventContext {
    static let modifierMask: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]
    static func canContinue(from anchor: CGPoint, to current: CGPoint, flags: CGEventFlags, currentFlags: CGEventFlags) -> Bool {
        hypot(current.x - anchor.x, current.y - anchor.y) <= 64 &&
        flags.intersection(modifierMask) == currentFlags.intersection(modifierMask)
    }
}

private final class SmoothWheelEmitter: @unchecked Sendable {
    private static let generatedEventMarker: Int64 = 0x4249_4E44_5249_5645
    private let queue = DispatchQueue(label: "com.workbuddy.bindrive.scroll-emitter", qos: .userInteractive)
    private var eventLocation = CGPoint.zero
    private var eventFlags = CGEventFlags()
    private var motion = SmoothWheelDynamics()
    private var isTicking = false
    private var hasPostedBegin = false
    private var lastTick = ProcessInfo.processInfo.systemUptime
    private var generation: UInt64 = 0

    static func isGenerated(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == generatedEventMarker
    }
    func enqueue(deltaX: Double, deltaY: Double, duration: Double, location: CGPoint, flags: CGEventFlags) {
        queue.async { [weak self] in
            guard let self else { return }
            if !ScrollEventContext.canContinue(from: self.eventLocation, to: location, flags: self.eventFlags, currentFlags: flags) {
                self.finishGesture()
                self.motion.reset()
            }
            self.eventLocation = location
            self.eventFlags = flags
            self.motion.enqueue(x: deltaX, y: deltaY, duration: duration)
            guard !self.isTicking, self.motion.isActive else { return }
            self.isTicking = true
            self.lastTick = ProcessInfo.processInfo.systemUptime - 1.0 / 120.0
            self.tick(generation: self.generation)
        }
    }
    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            self.motion.reset()
            self.finishGesture()
            self.isTicking = false
        }
    }
    private func tick(generation expectedGeneration: UInt64) {
        guard expectedGeneration == generation else { return }
        if let current = CGEvent(source: nil),
           !ScrollEventContext.canContinue(from: eventLocation, to: current.location, flags: eventFlags, currentFlags: current.flags) {
            motion.reset(); finishGesture(); isTicking = false; return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let output = motion.advance(seconds: now - lastTick)
        lastTick = now
        if output.x != 0 || output.y != 0 {
            post(deltaX: output.x, deltaY: output.y, phase: hasPostedBegin ? 2 : 1)
            hasPostedBegin = true
        }
        guard motion.isActive else { finishGesture(); isTicking = false; return }
        queue.asyncAfter(deadline: .now() + 1.0 / 120.0) { [weak self] in self?.tick(generation: expectedGeneration) }
    }
    private func finishGesture() {
        if hasPostedBegin { post(deltaX: 0, deltaY: 0, phase: 4) }
        hasPostedBegin = false
    }
    private func post(deltaX: Int32, deltaY: Int32, phase: Int64) {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
            wheelCount: 2, wheel1: deltaY, wheel2: deltaX, wheel3: 0) else { return }
        // Sample the live pointer for every frame, including the ended event.
        // Replaying the wheel anchor through HID can pull the cursor backwards.
        guard let pointer = CGEvent(source: nil) else { return }
        event.location = pointer.location
        event.flags = eventFlags
        event.setIntegerValueField(.eventSourceUserData, value: Self.generatedEventMarker)
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        // The pixel constructor populates point/line/fixed-point fields in
        // their native units. Do not overwrite all three with one value.
        // Inject after HID processing so scrolling does not replay pointer input.
        event.post(tap: .cgSessionEventTap)
    }
}

private final class ScrollEventEngine: @unchecked Sendable {
    enum State: Equatable, Sendable {
        case stopped
        case running
        case failed(String)
    }

    var stateDidChange: (@Sendable (State) -> Void)?

    private let lock = NSLock()
    private let emitter = SmoothWheelEmitter()
    private var configuration = ScrollRuntimeConfiguration(
        global: ScrollRuntimeOptions(reverse: true, smooth: true, speed: 3.25, step: 32.8, duration: 2),
        applicationRules: []
    )
    private var frontmostExecutablePath: String?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?
    private var shouldRun = false
    private var tapGeneration = 0

    func update(configuration: ScrollRuntimeConfiguration, frontmostExecutablePath: String?) {
        lock.lock()
        if self.frontmostExecutablePath != frontmostExecutablePath || self.configuration != configuration { emitter.stop() }
        self.configuration = configuration
        self.frontmostExecutablePath = frontmostExecutablePath
        lock.unlock()
    }

    func start() {
        lock.lock()
        guard !shouldRun else {
            lock.unlock()
            return
        }
        shouldRun = true
        tapGeneration += 1
        let generation = tapGeneration
        lock.unlock()

        let thread = Thread { [weak self] in self?.runEventTap(generation: generation) }
        thread.name = "BinDrive Scroll Event Tap"
        thread.qualityOfService = .userInteractive
        tapThread = thread
        thread.start()
    }

    func stop() {
        lock.lock()
        shouldRun = false
        let runLoop = tapRunLoop
        let tap = eventTap
        lock.unlock()

        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoop { CFRunLoopStop(runLoop) }
        emitter.stop()
        publish(.stopped)
    }

    private func runEventTap(generation: Int) {
        let mask = CGEventMask(1) << CGEventType.scrollWheel.rawValue
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let engine = Unmanaged<ScrollEventEngine>.fromOpaque(userInfo).takeUnretainedValue()
                return engine.handle(type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            lock.lock()
            if tapGeneration == generation { shouldRun = false }
            lock.unlock()
            publish(.failed("无法创建滚轮监听，请检查辅助功能权限"))
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let runLoop = CFRunLoopGetCurrent()
        lock.lock()
        guard shouldRun, tapGeneration == generation else { lock.unlock(); CFMachPortInvalidate(tap); return }
        eventTap = tap
        runLoopSource = source
        tapRunLoop = runLoop
        let stillRunning = shouldRun
        lock.unlock()

        guard stillRunning else {
            CGEvent.tapEnable(tap: tap, enable: false)
            return
        }
        CFRunLoopAddSource(runLoop, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        publish(.running)
        CFRunLoopRun()

        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(runLoop, source, .commonModes)
        lock.lock()
        if tapGeneration == generation {
            eventTap = nil
            runLoopSource = nil
            tapRunLoop = nil
            tapThread = nil
        }
        lock.unlock()
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            let enabled = shouldRun
            lock.unlock()
            if enabled, let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }
        guard type == .scrollWheel, !SmoothWheelEmitter.isGenerated(event) else {
            return Unmanaged.passUnretained(event)
        }

        let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous)
        let phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
        let momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        guard !ScrollDeviceClassifier.isTrackpad(
            isContinuous: continuous,
            phase: phase,
            momentumPhase: momentum
        ) else {
            return Unmanaged.passUnretained(event)
        }

        lock.lock()
        let options = configuration.options(forExecutablePath: frontmostExecutablePath)
        lock.unlock()

        if options.smooth {
            var deltaX = Self.physicalDelta(event, axis: 2, step: options.step)
            var deltaY = Self.physicalDelta(event, axis: 1, step: options.step)
            let gain = max(0.25, min(options.speed / 3.0, 2.5))
            deltaX *= gain
            deltaY *= gain
            if options.reverse {
                deltaX *= -1
                deltaY *= -1
            }
            let seconds = 0.07 + max(0, min(options.duration, 5)) * 0.05
            emitter.enqueue(deltaX: deltaX, deltaY: deltaY, duration: seconds, location: event.location, flags: event.flags)
            return nil
        }

        guard options.reverse else { return Unmanaged.passUnretained(event) }
        Self.reverseAllDeltaFields(in: event)
        return Unmanaged.passUnretained(event)
    }

    private static func physicalDelta(_ event: CGEvent, axis: Int, step: Double) -> Double {
        let pointField: CGEventField = axis == 1
            ? .scrollWheelEventPointDeltaAxis1
            : .scrollWheelEventPointDeltaAxis2
        let fixedField: CGEventField = axis == 1
            ? .scrollWheelEventFixedPtDeltaAxis1
            : .scrollWheelEventFixedPtDeltaAxis2
        let integerField: CGEventField = axis == 1
            ? .scrollWheelEventDeltaAxis1
            : .scrollWheelEventDeltaAxis2
        let point = Double(event.getIntegerValueField(pointField))
        if point != 0 { return (point > 0 ? 1 : -1) * max(abs(point), max(1, step)) }
        let fixed = event.getDoubleValueField(fixedField)
        let integer = event.getIntegerValueField(integerField)
        let lines = fixed != 0 ? fixed : Double(integer)
        guard lines != 0 else { return 0 }
        return (lines > 0 ? 1 : -1) * max(abs(lines) * 10, max(1, step))
    }

    private static func reverseAllDeltaFields(in event: CGEvent) {
        let integerFields: [CGEventField] = [
            .scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2, .scrollWheelEventDeltaAxis3,
        ]
        let doubleFields: [CGEventField] = [
            .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2,
            .scrollWheelEventPointDeltaAxis3, .scrollWheelEventFixedPtDeltaAxis1,
            .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis3,
        ]
        for field in integerFields {
            event.setIntegerValueField(field, value: -event.getIntegerValueField(field))
        }
        for field in doubleFields {
            event.setDoubleValueField(field, value: -event.getDoubleValueField(field))
        }
    }

    private func publish(_ state: State) {
        stateDidChange?(state)
    }
}

@MainActor
@Observable
final class ScrollOptimizationModel: NSObject {
    private enum DefaultsKey {
        static let enabled = "scroll-optimization.enabled"
        static let reverse = "scroll-optimization.reverse"
        static let smooth = "scroll-optimization.smooth"
        static let speed = "scroll-optimization.speed"
        static let step = "scroll-optimization.step"
        static let duration = "scroll-optimization.duration"
        static let rules = "scroll-optimization.application-rules"
        static let importedMos = "scroll-optimization.imported-mos"
    }

    private(set) var isRunning = false
    private(set) var isMosRunning = false
    private(set) var isAccessibilityTrusted = AXIsProcessTrusted()
    private(set) var currentApplicationName = "等待前台应用"
    private(set) var statusMessage = "滚动优化已关闭"
    private(set) var lastError: String?
    private(set) var applicationRules: [ScrollApplicationRule] = []

    var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: DefaultsKey.enabled)
            reconcileEngine(requestedByUser: true)
        }
    }
    var reverseEnabled: Bool { didSet { persistAndUpdate() } }
    var smoothEnabled: Bool { didSet { persistAndUpdate() } }
    var speed: Double { didSet { persistAndUpdate() } }
    var step: Double { didSet { persistAndUpdate() } }
    var duration: Double { didSet { persistAndUpdate() } }

    private let defaults: UserDefaults
    private let engine = ScrollEventEngine()
    private var frontmostExecutablePath: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let imported = Self.importMosSettingsIfNeeded(defaults: defaults)
        reverseEnabled = defaults.object(forKey: DefaultsKey.reverse) == nil
            ? imported.reverse : defaults.bool(forKey: DefaultsKey.reverse)
        smoothEnabled = defaults.object(forKey: DefaultsKey.smooth) == nil
            ? imported.smooth : defaults.bool(forKey: DefaultsKey.smooth)
        speed = defaults.object(forKey: DefaultsKey.speed) == nil
            ? imported.speed : defaults.double(forKey: DefaultsKey.speed)
        step = defaults.object(forKey: DefaultsKey.step) == nil
            ? imported.step : defaults.double(forKey: DefaultsKey.step)
        duration = defaults.object(forKey: DefaultsKey.duration) == nil
            ? imported.duration : defaults.double(forKey: DefaultsKey.duration)
        isEnabled = defaults.bool(forKey: DefaultsKey.enabled)
        if let data = defaults.data(forKey: DefaultsKey.rules),
           let decoded = try? JSONDecoder().decode([ScrollApplicationRule].self, from: data) {
            applicationRules = decoded
        } else {
            applicationRules = imported.rules
        }
        super.init()

        engine.stateDidChange = { [weak self] state in
            Task { @MainActor in self?.receiveEngineState(state) }
        }
    }

    func start() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceStateChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceStateChanged(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(workspaceStateChanged(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(systemDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        refreshRuntimeContext()
        reconcileEngine(requestedByUser: false)
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        engine.stop()
        isRunning = false
    }

    func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        isAccessibilityTrusted = AXIsProcessTrustedWithOptions(options)
        reconcileEngine(requestedByUser: false)
    }

    func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    func stopMosAndEnable() {
        #if APP_STORE
        lastError = "请先从 Mos 菜单中退出，再启用滚动优化"
        #else
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: "com.caldis.Mos")
        instances.forEach { $0.terminate() }
        statusMessage = "正在退出 Mos"
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self else { return }
            self.refreshRuntimeContext()
            if self.isMosRunning {
                self.lastError = "Mos 仍在运行，请先从 Mos 菜单中退出"
                return
            }
            self.isEnabled = true
        }
        #endif
    }

    func addApplications() {
        let panel = NSOpenPanel()
        panel.title = "选择需要单独设置滚动的应用或可执行文件"
        panel.prompt = "添加"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.resolvesAliases = true
        guard panel.runModal() == .OK else { return }

        var updated = applicationRules
        for selectedURL in panel.urls {
            let executableURL = Bundle(url: selectedURL)?.executableURL ?? selectedURL
            let path = executableURL.standardizedFileURL.path
            guard !path.isEmpty, !updated.contains(where: { $0.executablePath == path }) else { continue }
            updated.append(ScrollApplicationRule(
                executablePath: path,
                displayName: Self.displayName(forExecutablePath: path),
                reverse: reverseEnabled,
                smooth: false
            ))
        }
        applicationRules = updated.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        persistRulesAndUpdate()
    }

    func removeRule(_ rule: ScrollApplicationRule) {
        applicationRules.removeAll { $0.id == rule.id }
        persistRulesAndUpdate()
    }

    func setSmooth(_ enabled: Bool, for rule: ScrollApplicationRule) {
        updateRule(rule) { $0.smooth = enabled }
    }

    func setReverse(_ enabled: Bool, for rule: ScrollApplicationRule) {
        updateRule(rule) { $0.reverse = enabled }
    }

    var statusColor: NSColor {
        if lastError != nil { return .systemRed }
        if isRunning { return .systemGreen }
        return .systemOrange
    }

    @objc private func workspaceStateChanged(_ notification: Notification) {
        refreshRuntimeContext()
        reconcileEngine(requestedByUser: false)
    }

    @objc private func systemDidWake(_ notification: Notification) {
        engine.stop()
        refreshRuntimeContext()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            self?.reconcileEngine(requestedByUser: false)
        }
    }

    private func refreshRuntimeContext() {
        isMosRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.caldis.Mos").isEmpty
        isAccessibilityTrusted = AXIsProcessTrusted()
        let application = NSWorkspace.shared.frontmostApplication
        currentApplicationName = application?.localizedName ?? "未知应用"
        frontmostExecutablePath = application?.executableURL?.standardizedFileURL.path
        updateEngineConfiguration()
    }

    private func reconcileEngine(requestedByUser: Bool) {
        refreshRuntimeContext()
        guard isEnabled else {
            engine.stop()
            isRunning = false
            lastError = nil
            statusMessage = "滚动优化已关闭"
            return
        }
        guard !isMosRunning else {
            engine.stop()
            isRunning = false
            if requestedByUser {
                isEnabled = false
            }
            lastError = "Mos 正在运行，两个滚轮处理器不能同时启用"
            statusMessage = "等待退出 Mos"
            return
        }
        guard isAccessibilityTrusted else {
            engine.stop()
            isRunning = false
            lastError = "需要开启辅助功能权限"
            statusMessage = "权限尚未就绪"
            return
        }
        lastError = nil
        statusMessage = "正在启动滚轮监听"
        updateEngineConfiguration()
        engine.start()
    }

    private func updateEngineConfiguration() {
        engine.update(
            configuration: ScrollRuntimeConfiguration(
                global: ScrollRuntimeOptions(
                    reverse: reverseEnabled,
                    smooth: smoothEnabled,
                    speed: speed,
                    step: step,
                    duration: duration
                ),
                applicationRules: applicationRules
            ),
            frontmostExecutablePath: frontmostExecutablePath
        )
    }

    private func receiveEngineState(_ state: ScrollEventEngine.State) {
        switch state {
        case .stopped:
            isRunning = false
            if !isEnabled { statusMessage = "滚动优化已关闭" }
        case .running:
            isRunning = true
            lastError = nil
            statusMessage = "正在优化鼠标滚轮"
        case let .failed(message):
            isRunning = false
            lastError = message
            statusMessage = "滚轮监听启动失败"
        }
    }

    private func persistAndUpdate() {
        defaults.set(reverseEnabled, forKey: DefaultsKey.reverse)
        defaults.set(smoothEnabled, forKey: DefaultsKey.smooth)
        defaults.set(speed, forKey: DefaultsKey.speed)
        defaults.set(step, forKey: DefaultsKey.step)
        defaults.set(duration, forKey: DefaultsKey.duration)
        updateEngineConfiguration()
    }

    private func persistRulesAndUpdate() {
        if let data = try? JSONEncoder().encode(applicationRules) {
            defaults.set(data, forKey: DefaultsKey.rules)
        }
        updateEngineConfiguration()
    }

    private func updateRule(_ rule: ScrollApplicationRule, mutate: (inout ScrollApplicationRule) -> Void) {
        guard let index = applicationRules.firstIndex(where: { $0.id == rule.id }) else { return }
        mutate(&applicationRules[index])
        persistRulesAndUpdate()
    }

    private static func importMosSettingsIfNeeded(defaults: UserDefaults) -> (
        reverse: Bool, smooth: Bool, speed: Double, step: Double, duration: Double, rules: [ScrollApplicationRule]
    ) {
        let fallback = (true, true, 3.25, 32.8, 2.0, [ScrollApplicationRule]())
        #if APP_STORE
        return fallback
        #else
        guard !defaults.bool(forKey: DefaultsKey.importedMos) else { return fallback }
        defer { defaults.set(true, forKey: DefaultsKey.importedMos) }
        guard let domain = UserDefaults.standard.persistentDomain(forName: "com.caldis.Mos") else { return fallback }

        let reverse = (domain["reverse"] as? NSNumber)?.boolValue ?? fallback.0
        let smooth = (domain["smooth"] as? NSNumber)?.boolValue ?? fallback.1
        let speed = (domain["speed"] as? NSNumber)?.doubleValue ?? fallback.2
        let step = (domain["step"] as? NSNumber)?.doubleValue ?? fallback.3
        let duration = (domain["duration"] as? NSNumber)?.doubleValue ?? fallback.4
        var rules: [ScrollApplicationRule] = []
        if let data = domain["applications"] as? Data,
           let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for entry in entries {
                guard let path = entry["path"] as? String, !path.isEmpty else { continue }
                let basic = entry["scrollBasic"] as? [String: Any]
                rules.append(ScrollApplicationRule(
                    executablePath: path,
                    displayName: displayName(forExecutablePath: path),
                    reverse: (basic?["reverse"] as? NSNumber)?.boolValue ?? reverse,
                    smooth: (basic?["smooth"] as? NSNumber)?.boolValue ?? smooth
                ))
            }
        }

        defaults.set(reverse, forKey: DefaultsKey.reverse)
        defaults.set(smooth, forKey: DefaultsKey.smooth)
        defaults.set(speed, forKey: DefaultsKey.speed)
        defaults.set(step, forKey: DefaultsKey.step)
        defaults.set(duration, forKey: DefaultsKey.duration)
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: DefaultsKey.rules)
        }
        return (reverse, smooth, speed, step, duration, rules)
        #endif
    }

    private static func displayName(forExecutablePath path: String) -> String {
        let components = URL(fileURLWithPath: path).pathComponents
        if let applicationComponent = components.last(where: { $0.hasSuffix(".app") }) {
            return String(applicationComponent.dropLast(4))
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }
}
