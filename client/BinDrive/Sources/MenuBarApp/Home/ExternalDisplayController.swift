import AppKit
import BinDriveCore
import CoreGraphics
import Foundation
import IOKit
import Darwin

/// 外接显示器亮度优先走 macOS 原生服务（LG UltraFine / Apple 显示器），
/// 其他显示器尝试 DDC/CI。DisplayServices 是私有接口，必须动态加载并允许失败降级。
private typealias NativeCanChange = @convention(c) (CGDirectDisplayID) -> Bool
private typealias NativeGetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
private typealias NativeSetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32
private typealias NativeBrightnessChanged = @convention(c) (CGDirectDisplayID, Double) -> Int32

private enum NativeDisplayBrightness {
    nonisolated(unsafe) private static let handle = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY
    )
    private static let canChange: NativeCanChange? = symbol("DisplayServicesCanChangeBrightness")
    private static let get: NativeGetBrightness? = symbol("DisplayServicesGetBrightness")
    private static let set: NativeSetBrightness? = symbol("DisplayServicesSetBrightness")
    private static let changed: NativeBrightnessChanged? = symbol("DisplayServicesBrightnessChanged")

    private static func symbol<T>(_ name: String) -> T? {
        guard let handle, let address = dlsym(handle, name) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }

    static func read(_ id: CGDirectDisplayID) -> Double? {
        guard canChange?(id) == true, let get else { return nil }
        var value: Float = 0
        guard get(id, &value) == 0, value.isFinite, (0...1).contains(value) else { return nil }
        return Double(value)
    }

    static func write(_ fraction: Double, to id: CGDirectDisplayID) -> Bool {
        guard canChange?(id) == true, let set else { return false }
        let value = Float(min(1, max(0, fraction)))
        guard set(id, value) == 0 else { return false }
        _ = changed?(id, Double(value))
        return true
    }
}

private enum BrightnessBackend: Equatable {
    case native
    case ddc
}

/// IOAVService 是 CF 对象，不能当作 IOKit 的 mach port 使用或用 IOObjectRelease 释放。
/// CoreDisplay 私有符号按需解析；任一符号缺失时安全地放弃 DDC。
private typealias AVServiceCreate = @convention(c) (CFAllocator?, io_service_t) -> UnsafeMutableRawPointer?
private typealias AVServiceRead = @convention(c) (
    UnsafeMutableRawPointer, UInt32, UInt32, UnsafeMutableRawPointer?, UInt32
) -> IOReturn
private typealias AVServiceWrite = @convention(c) (
    UnsafeMutableRawPointer, UInt32, UInt32, UnsafeRawPointer?, UInt32
) -> IOReturn

private enum IOAVDDC {
    nonisolated(unsafe) private static let handle = dlopen(
        "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY
    )
    private static let create: AVServiceCreate? = symbol("IOAVServiceCreateWithService")
    private static let read: AVServiceRead? = symbol("IOAVServiceReadI2C")
    private static let write: AVServiceWrite? = symbol("IOAVServiceWriteI2C")

    private static func symbol<T>(_ name: String) -> T? {
        guard let handle, let address = dlsym(handle, name) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }

    static func externalServices() -> [UnsafeMutableRawPointer] {
        guard let create, read != nil, write != nil else { return [] }
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator
        ) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var services: [UnsafeMutableRawPointer] = []
        while case let proxy = IOIteratorNext(iterator), proxy != 0 {
            defer { IOObjectRelease(proxy) }
            let location = IORegistryEntryCreateCFProperty(
                proxy, "Location" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? String
            guard location == "External", let service = create(kCFAllocatorDefault, proxy) else { continue }
            services.append(service)
        }
        return services
    }

    static func release(_ service: UnsafeMutableRawPointer) {
        Unmanaged<AnyObject>.fromOpaque(service).release()
    }

    static func writePacket(_ packet: [UInt8], to service: UnsafeMutableRawPointer) -> Bool {
        guard let write else { return false }
        var bytes = packet
        return bytes.withUnsafeMutableBytes { buffer in
            write(service, 0x37, 0x51, buffer.baseAddress, UInt32(buffer.count)) == KERN_SUCCESS
        }
    }

    static func readReply(from service: UnsafeMutableRawPointer) -> [UInt8]? {
        guard let read else { return nil }
        var bytes = [UInt8](repeating: 0, count: 11)
        let success = bytes.withUnsafeMutableBytes { buffer in
            read(service, 0x37, 0, buffer.baseAddress, UInt32(buffer.count)) == KERN_SUCCESS
        }
        return success ? bytes : nil
    }

    /// DDC 请求在后台队列执行；失败最多重试三次，避免菜单栏主线程等待 I2C。
    static func readBrightness(from service: UnsafeMutableRawPointer) -> (fraction: Double, maximum: UInt16)? {
        // IOAVService 的读请求在显示器间有两种已知校验约定。
        // 每种各试两次；坏包会被显示器丢弃，不会修改亮度。
        for checksumIncludesSource in [true, false, true, false] {
            if Task<Never, Never>.isCancelled { return nil }
            let packet = DDC.readCommand(.brightness, checksumIncludesSource: checksumIncludesSource)
            if writePacket(packet, to: service) {
                // DDC 应答不是即时的；有些显示器首轮会返回空包。
                Thread.sleep(forTimeInterval: 0.05)
                if let reply = readReply(from: service),
                   let parsed = DDC.parseReadReply(reply, expected: .brightness),
                   parsed.maximum > 0 {
                    return (min(1, Double(parsed.current) / Double(parsed.maximum)), parsed.maximum)
                }
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }

    /// 整次写入（包括 IOKit 枚举和重试）必须在后台任务执行。
    /// 写入前重查拓扑，避免拔插显示器后把旧滑块值送往另一台外屏。
    static func writeBrightness(_ fraction: Double, maximum: UInt16,
                                to displayID: CGDirectDisplayID) -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success,
              ids.prefix(Int(count)).filter({ CGDisplayIsBuiltin($0) == 0 }) == [displayID],
              let value = DDC.scaledValue(fraction, maximum: maximum) else { return false }
        let services = externalServices()
        defer { services.forEach(release) }
        guard services.count == 1, let service = services.first else { return false }
        let packet = DDC.setCommand(.brightness, value: value)
        // 部分显示器会丢弃首个 DDC 写入。整个重试留在后台，主线程不等 I2C。
        let firstWrite = writePacket(packet, to: service)
        Thread.sleep(forTimeInterval: 0.01)
        let secondWrite = writePacket(packet, to: service)
        return firstWrite || secondWrite
    }
}

struct ExternalDisplay: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    let isBuiltin: Bool
    /// 当前亮度 0...1；nil = 当前连接路径不支持硬件亮度控制
    var brightness: Double?
    var isCheckingBrightness = false
    var brightnessNotice: String?
    var supportsBrightness: Bool { brightness != nil }
}

@MainActor
@Observable
final class ExternalDisplayController {
    private(set) var displays: [ExternalDisplay] = []
    private var backendByDisplayID: [CGDirectDisplayID: BrightnessBackend] = [:]
    private var ddcMaximumByDisplayID: [CGDirectDisplayID: UInt16] = [:]
    private var refreshGeneration = 0
    private var ddcProbeTask: Task<Void, Never>?
    private var pendingWriteIDs: Set<CGDirectDisplayID> = []

    private static func activeDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// 枚举在线显示器并检测硬件亮度能力。只在首页可见时被调用。
    func refresh() {
        ddcProbeTask?.cancel()
        ddcProbeTask = nil
        refreshGeneration += 1
        let generation = refreshGeneration
        let ids = Self.activeDisplayIDs()
        guard !ids.isEmpty else {
            displays = []; backendByDisplayID = [:]; ddcMaximumByDisplayID = [:]
            return
        }

        var result: [ExternalDisplay] = []
        var backends: [CGDirectDisplayID: BrightnessBackend] = [:]
        let externalIDs = ids.filter { CGDisplayIsBuiltin($0) == 0 }
        // IOAVService 枚举顺序并不保证与 CGDisplayID 相同；多外屏时禁用含糊的 DDC 映射。
        var ddcCandidate: CGDirectDisplayID?
        for id in ids {
            let builtin = CGDisplayIsBuiltin(id) != 0
            let name = Self.displayName(for: id) ?? (builtin ? "内建显示器" : "外接显示器")
            var brightness: Double?
            var checking = false
            var notice: String?
            if !builtin {
                if let native = NativeDisplayBrightness.read(id) {
                    brightness = native
                    backends[id] = .native
                } else if externalIDs.count == 1 {
                    ddcCandidate = id
                    checking = true
                } else {
                    notice = "多台外屏的 DDC 通道暂无法安全匹配，未启用亮度控制"
                }
            }
            result.append(ExternalDisplay(id: id, name: name, isBuiltin: builtin,
                                          brightness: brightness, isCheckingBrightness: checking,
                                          brightnessNotice: notice))
        }
        backendByDisplayID = backends
        ddcMaximumByDisplayID = [:]
        displays = result
        guard let ddcCandidate else { return }
        ddcProbeTask = Task.detached(priority: .utility) { [weak self] in
            let services = IOAVDDC.externalServices()
            defer { services.forEach(IOAVDDC.release) }
            let detected = services.count == 1 ? IOAVDDC.readBrightness(from: services[0]) : nil
            await MainActor.run { [weak self] in
                guard let self, self.refreshGeneration == generation,
                      let index = self.displays.firstIndex(where: { $0.id == ddcCandidate }) else { return }
                self.ddcProbeTask = nil
                self.displays[index].isCheckingBrightness = false
                self.displays[index].brightnessNotice = "未检测到可用的硬件亮度通道；可检查显示器 DDC/CI 设置和连接方式"
                let liveExternal = Self.activeDisplayIDs().filter { CGDisplayIsBuiltin($0) == 0 }
                if liveExternal == [ddcCandidate], let detected {
                    self.displays[index].brightness = detected.fraction
                    self.displays[index].brightnessNotice = nil
                    self.backendByDisplayID[ddcCandidate] = .ddc
                    self.ddcMaximumByDisplayID[ddcCandidate] = detected.maximum
                }
            }
        }
    }

    /// 设置亮度（0...1）。硬件调用全部在后台执行；失败保持原值。
    @discardableResult
    func setBrightness(_ fraction: Double, for displayID: CGDirectDisplayID) async -> Bool {
        guard let index = displays.firstIndex(where: { $0.id == displayID }),
              !displays[index].isBuiltin else { return false }
        guard let backend = backendByDisplayID[displayID] else { return false }
        guard fraction.isFinite, !pendingWriteIDs.contains(displayID) else { return false }
        let liveExternal = Self.activeDisplayIDs().filter { CGDisplayIsBuiltin($0) == 0 }
        guard liveExternal.contains(displayID) else { return false }
        let clamped = min(1, max(0, fraction))
        let generation = refreshGeneration
        pendingWriteIDs.insert(displayID)
        defer { pendingWriteIDs.remove(displayID) }

        let succeeded: Bool
        switch backend {
        case .native:
            succeeded = await Task.detached(priority: .userInitiated) {
                NativeDisplayBrightness.write(clamped, to: displayID)
            }.value
        case .ddc:
            guard liveExternal == [displayID],
                  let maximum = ddcMaximumByDisplayID[displayID] else { return false }
            succeeded = await Task.detached(priority: .userInitiated) {
                IOAVDDC.writeBrightness(clamped, maximum: maximum, to: displayID)
            }.value
        }
        guard succeeded, generation == refreshGeneration,
              let currentIndex = displays.firstIndex(where: { $0.id == displayID }),
              Self.activeDisplayIDs().contains(displayID) else { return false }
        displays[currentIndex].brightness = clamped
        return true
    }

    /// 显示器产品名：NSScreen.localizedName（公开 API）。
    /// CGDisplayIOServicePort 在新 SDK 已不可用，NSScreen 的 deviceDescription
    /// 里带 NSScreenNumber 即 CGDirectDisplayID，可一一对应。
    static func displayName(for displayID: CGDirectDisplayID) -> String? {
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  number.uint32Value == displayID else { continue }
            return screen.localizedName
        }
        return nil
    }
}
