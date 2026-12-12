import Foundation
import IOKit

/// 首页监控卡片的底层采样探针。
///
/// 设计约束：采样只在首页可见时进行（1 Hz），页签关闭即停。
/// 单次采样都是内核计数器读取，成本微秒级；功耗来自持续运行而非单次采样。
///
/// 纯计算（速率差分、环形历史、电源解析）与硬件读取分离，前者可单测。
public enum SystemMetricsProbe {

    // MARK: - 速率差分（字节计数器 → B/s）

    /// 两次计数差分；计数器回绕或归零（接口重启）时返回 0。
    public static func ratePerSecond(previous: UInt64, current: UInt64, elapsed: TimeInterval) -> Double {
        guard elapsed > 0, current >= previous else { return 0 }
        return Double(current - previous) / elapsed
    }

    // MARK: - 环形历史（火花线）

    /// 固定容量的最近值序列，供火花线取点。
    public struct MetricHistory: Equatable {
        public private(set) var values: [Double] = []
        public let capacity: Int

        public init(capacity: Int) {
            self.capacity = max(1, capacity)
        }

        public mutating func append(_ value: Double) {
            values.append(value)
            if values.count > capacity { values.removeFirst(values.count - capacity) }
        }
    }

    // MARK: - CPU

    /// 相邻两次采样的 CPU 占用（0...1）。首次调用返回 nil（需要差分基线）。
    public struct CPUSampler {
        private var previous: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)?

        public init() {}

        public mutating func sample() -> Double? {
            var info = host_cpu_load_info()
            var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
            let result = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                    host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
                }
            }
            guard result == KERN_SUCCESS else { return nil }
            let current = (
                user: UInt64(info.cpu_ticks.0),
                system: UInt64(info.cpu_ticks.1),
                idle: UInt64(info.cpu_ticks.2),
                nice: UInt64(info.cpu_ticks.3)
            )
            defer { previous = current }
            guard let previous else { return nil }
            return Self.utilization(from: previous, to: current)
        }

        public static func utilization(
            from previous: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64),
            to current: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)
        ) -> Double {
            let user = current.user - previous.user
            let system = current.system - previous.system
            let idle = current.idle - previous.idle
            let nice = current.nice - previous.nice
            let total = user + system + idle + nice
            guard total > 0 else { return 0 }
            return Double(user + system + nice) / Double(total)
        }
    }

    // MARK: - 内存

    /// 内存占用（0...1），口径对齐活动监视器：App 内存 + 联动 + 压缩。
    public static func memoryUtilization() -> Double? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return memoryUtilization(stats: stats, totalBytes: ProcessInfo.processInfo.physicalMemory)
    }

    public static func memoryUtilization(stats: vm_statistics64, totalBytes: UInt64) -> Double {
        var pageSize = vm_size_t()
        host_page_size(mach_host_self(), &pageSize)
        let app = UInt64(stats.internal_page_count) - UInt64(stats.purgeable_count)
        let used = (app + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * UInt64(pageSize)
        guard totalBytes > 0 else { return 0 }
        return min(1, Double(used) / Double(totalBytes))
    }

    // MARK: - GPU

    /// GPU 占用（0...1）。读 IOAccelerator 的 PerformanceStatistics，
    /// key 随芯片代际变化，宽容匹配任何含 Utilization 的百分比键。
    public static func gpuUtilization() -> Double? {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var dict: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &dict, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let properties = dict?.takeRetainedValue() as? [String: Any],
                  let perf = properties["PerformanceStatistics"] as? [String: Any],
                  let value = utilizationValue(in: perf) else { continue }
            return value
        }
        return nil
    }

    static func utilizationValue(in perf: [String: Any]) -> Double? {
        for (key, value) in perf where key.contains("Utilization") || key.contains("utilization") {
            if let number = value as? NSNumber {
                let percent = number.doubleValue
                if percent >= 0, percent <= 100 { return percent / 100 }
            }
        }
        return nil
    }

    // MARK: - 存储

    public struct StorageSnapshot: Equatable {
        public let totalBytes: Int64
        /// 重要用途可用空间（与 Finder 口径一致，含可清除缓存）
        public let availableBytes: Int64
        public var usedFraction: Double {
            guard totalBytes > 0 else { return 0 }
            return min(1, max(0, 1 - Double(availableBytes) / Double(totalBytes)))
        }
    }

    public static func storageSnapshot(for url: URL = URL(fileURLWithPath: "/")) -> StorageSnapshot? {
        guard let values = try? url.resourceValues(forKeys: [
            .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
        ]),
            let total = values.volumeTotalCapacity,
            let available = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return StorageSnapshot(totalBytes: Int64(total), availableBytes: available)
    }

    // MARK: - 网络

    public struct NetworkSnapshot: Equatable {
        public let inboundBytes: UInt64
        public let outboundBytes: UInt64
        public let primaryIPv4: String?
        public let primaryInterface: String?
    }

    /// 全量非回环活跃接口的字节计数合计 + 首选 IPv4（en0 优先，即 Mac 的 Wi-Fi 口）。
    public static func networkSnapshot() -> NetworkSnapshot {
        var inbound: UInt64 = 0
        var outbound: UInt64 = 0
        var ipv4: String?
        var primaryInterface: String?
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else {
            return NetworkSnapshot(inboundBytes: 0, outboundBytes: 0, primaryIPv4: nil, primaryInterface: nil)
        }
        defer { freeifaddrs(interfaces) }
        var ipv4ByInterface: [String: String] = [:]
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let iface = current {
            defer { current = iface.pointee.ifa_next }
            let name = String(cString: iface.pointee.ifa_name)
            let flags = iface.pointee.ifa_flags
            guard (flags & UInt32(IFF_UP)) != 0, (flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            guard let address = iface.pointee.ifa_addr else { continue }
            let family = address.pointee.sa_family
            if family == sa_family_t(AF_LINK), let data = iface.pointee.ifa_data {
                let networkData = data.assumingMemoryBound(to: if_data.self).pointee
                inbound += UInt64(networkData.ifi_ibytes)
                outbound += UInt64(networkData.ifi_obytes)
            } else if family == sa_family_t(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let length = socklen_t(address.pointee.sa_len)
                if getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    ipv4ByInterface[name] = String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                }
            }
        }
        if let en0 = ipv4ByInterface["en0"] {
            ipv4 = en0; primaryInterface = "en0"
        } else if let any = ipv4ByInterface.sorted(by: { $0.key < $1.key }).first {
            ipv4 = any.value; primaryInterface = any.key
        }
        return NetworkSnapshot(
            inboundBytes: inbound, outboundBytes: outbound,
            primaryIPv4: ipv4, primaryInterface: primaryInterface
        )
    }

    // MARK: - 电源

    public struct PowerSnapshot: Equatable {
        /// 剩余电量 0...1
        public let chargeFraction: Double?
        public let isCharging: Bool
        public let onExternalPower: Bool
        /// 实时功率（瓦）。仅在接外电/充电时有值——用户心智里瓦数=充电功率
        public let watts: Double?
        /// 电池温度（摄氏度）
        public let temperatureCelsius: Double?
        public let cycleCount: Int?
        /// 健康度 0...1（当前最大容量 / 设计容量）
        public let healthFraction: Double?
    }

    /// 读 AppleSmartBattery 的 IORegistry 属性。全部是公开 IOKit 注册表读取，
    /// 不需要私有框架：温度=Temperature/100，功率=Voltage×|Amperage|。
    public static func powerSnapshot() -> PowerSnapshot {
        powerSnapshot(properties: smartBatteryProperties())
    }

    static func smartBatteryProperties() -> [String: Any]? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var dict: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &dict, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let properties = dict?.takeRetainedValue() as? [String: Any] else { return nil }
        return properties
    }

    /// 与硬件无关的解析，直接喂字典即可单测。
    public static func powerSnapshot(properties: [String: Any]?) -> PowerSnapshot {
        guard let properties else {
            return PowerSnapshot(
                chargeFraction: nil, isCharging: false, onExternalPower: false,
                watts: nil, temperatureCelsius: nil, cycleCount: nil, healthFraction: nil
            )
        }
        func int(_ key: String) -> Int64? { (properties[key] as? NSNumber)?.int64Value }
        func boolValue(_ key: String) -> Bool { (properties[key] as? NSNumber)?.boolValue ?? false }

        // Apple Silicon 上 CurrentCapacity/MaxCapacity 已是百分比（满量程=100），
        // AppleRaw* 才是 mAh——电量必须用同量纲的一对相除，混除会小两个数量级。
        let currentPercent = int("CurrentCapacity")
        let maxPercent = int("MaxCapacity")
        let rawCurrent = int("AppleRawCurrentCapacity")
        let rawMax = int("AppleRawMaxCapacity")
        let design = int("DesignCapacity")
        let chargeFraction: Double? = {
            if let currentPercent, let maxPercent, maxPercent > 0, maxPercent <= 100 {
                return min(1, max(0, Double(currentPercent) / Double(maxPercent)))
            }
            if let rawCurrent, let rawMax, rawMax > 0 {
                return min(1, max(0, Double(rawCurrent) / Double(rawMax)))
            }
            return nil
        }()
        let healthFraction: Double? = {
            guard let rawMax, let design, design > 0 else { return nil }
            return min(1, max(0, Double(rawMax) / Double(design)))
        }()
        let temperatureCelsius = int("Temperature").map { Double($0) / 100 }
        let charging = boolValue("IsCharging")
        let onExternal = boolValue("AppleRawExternalConnected") || boolValue("ExternalConnected")
        // 瓦数只在接外电/充电时给出（用户心智：瓦数=充电功率；用电池时不展示）。
        // Amperage 按 Int64 读出：正值=充电，负值=放电。
        let watts: Double? = {
            guard onExternal || charging,
                  let millivolts = int("Voltage"),
                  let milliamps = int("InstantAmperage") ?? int("Amperage") else { return nil }
            return abs(Double(millivolts) * Double(milliamps)) / 1_000_000
        }()
        return PowerSnapshot(
            chargeFraction: chargeFraction,
            isCharging: charging,
            onExternalPower: onExternal,
            watts: watts,
            temperatureCelsius: temperatureCelsius,
            cycleCount: int("CycleCount").map(Int.init),
            healthFraction: healthFraction
        )
    }
}
