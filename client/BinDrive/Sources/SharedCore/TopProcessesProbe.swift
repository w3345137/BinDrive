import Darwin
import Foundation

/// 按进程的资源占用探针：CPU（libproc 差分）、内存（常驻字节）、网络（nettop 差分）。
/// 采样是一次性系统调用遍历（约 700 个 pid，毫秒级），只在首页可见时运行。
public enum TopProcessesProbe {
    /// 单个进程的占用展示项。value 的单位随指标不同：CPU=单核占比、内存=字节、网络=字节/秒。
    public struct ProcessUsage: Equatable, Sendable {
        public let pid: Int32
        public let name: String
        public let value: Double

        public init(pid: Int32, name: String, value: Double) {
            self.pid = pid
            self.name = name
            self.value = value
        }
    }

    public struct TaskInfoSample: Equatable, Sendable {
        public let pid: Int32
        /// user+system 的 mach_absolute_time 滴答数（×timebase = 纳秒）
        public let cpuTicks: UInt64
        public let residentBytes: UInt64

        public init(pid: Int32, cpuTicks: UInt64, residentBytes: UInt64) {
            self.pid = pid
            self.cpuTicks = cpuTicks
            self.residentBytes = residentBytes
        }
    }

    public struct NetSample: Equatable, Sendable {
        public let pid: Int32
        public let name: String
        public let bytesIn: UInt64
        public let bytesOut: UInt64

        public init(pid: Int32, name: String, bytesIn: UInt64, bytesOut: UInt64) {
            self.pid = pid
            self.name = name
            self.bytesIn = bytesIn
            self.bytesOut = bytesOut
        }
    }

    // MARK: - 活硬件采样

    /// 全部进程的 taskinfo（CPU 滴答 + 常驻内存）。毫秒级，可 1 Hz 调用。
    public static func taskInfoSamples() -> [TaskInfoSample] {
        var pids = [pid_t](repeating: 0, count: 4096)
        let byteCount = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(MemoryLayout<pid_t>.stride * pids.count))
        guard byteCount > 0 else { return [] }
        let count = Int(byteCount) / MemoryLayout<pid_t>.stride
        var samples: [TaskInfoSample] = []
        samples.reserveCapacity(count)
        for pid in pids.prefix(count) where pid > 0 {
            var info = proc_taskinfo()
            let size = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, Int32(MemoryLayout<proc_taskinfo>.stride))
            guard size > 0 else { continue }
            samples.append(TaskInfoSample(
                pid: pid,
                cpuTicks: info.pti_total_user + info.pti_total_system,
                residentBytes: info.pti_resident_size
            ))
        }
        return samples
    }

    /// nettop 一次性快照（累计字节）。每次调用 fork+exec 约 20ms。
    public static func nettopSamples() -> [NetSample] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.arguments = ["-P", "-x", "-l", "1", "-J", "bytes_in,bytes_out"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard let _ = try? process.run() else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8) else { return [] }
        return parseNettop(output)
    }

    /// 进程显示名：完整路径取末段（Helper 进程也能得到全名），失败退化 proc_name。
    public static func displayName(for pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 1024)
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            let last = URL(fileURLWithPath: String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)).lastPathComponent
            if !last.isEmpty { return last }
        }
        var nameBuffer = [CChar](repeating: 0, count: 64)
        if proc_name(pid, &nameBuffer, UInt32(nameBuffer.count)) > 0 {
            return String(decoding: nameBuffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }
        return "pid \(pid)"
    }

    // MARK: - 纯函数（可单测）

    /// CPU topN：两轮采样按 pid 差分。fraction = Δticks×ticksToNanoseconds / elapsedNanoseconds，
    /// 口径与活动监视器一致（100% = 跑满一个核，多线程可超过 100%）。
    public static func topCPU(
        previous: [TaskInfoSample], current: [TaskInfoSample],
        elapsedNanoseconds: UInt64, ticksToNanoseconds: Double,
        limit: Int = 3, minimumFraction: Double = 0.005,
        name: (Int32) -> String = displayName(for:)
    ) -> [ProcessUsage] {
        guard elapsedNanoseconds > 0 else { return [] }
        let previousByPid = Dictionary(previous.map { ($0.pid, $0.cpuTicks) }, uniquingKeysWith: { a, _ in a })
        var usages: [ProcessUsage] = []
        for sample in current {
            guard let old = previousByPid[sample.pid], sample.cpuTicks >= old else { continue }
            let deltaNanoseconds = Double(sample.cpuTicks - old) * ticksToNanoseconds
            let fraction = deltaNanoseconds / Double(elapsedNanoseconds)
            guard fraction >= minimumFraction else { continue }
            usages.append(ProcessUsage(pid: sample.pid, name: name(sample.pid), value: fraction))
        }
        return Array(usages.sorted { $0.value > $1.value }.prefix(limit))
    }

    /// 内存 topN：常驻字节降序。
    public static func topMemory(
        samples: [TaskInfoSample], limit: Int = 3, minimumBytes: UInt64 = 1,
        name: (Int32) -> String = displayName(for:)
    ) -> [ProcessUsage] {
        samples
            .filter { $0.residentBytes >= minimumBytes }
            .sorted { $0.residentBytes > $1.residentBytes }
            .prefix(limit)
            .map { ProcessUsage(pid: $0.pid, name: name($0.pid), value: Double($0.residentBytes)) }
    }

    /// 解析 `nettop -P -x -l 1 -J bytes_in,bytes_out` 的输出。
    /// 行格式：`名字.pid    bytes_in    bytes_out`（名字可含空格与点）。
    public static func parseNettop(_ output: String) -> [NetSample] {
        var samples: [NetSample] = []
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("bytes_in") else { continue }
            let parts = line.split(separator: " ")
            guard parts.count >= 3,
                  let bytesOut = UInt64(parts[parts.count - 1]),
                  let bytesIn = UInt64(parts[parts.count - 2]) else { continue }
            let nameAndPid = parts.dropLast(2).joined(separator: " ")
            guard let dot = nameAndPid.lastIndex(of: "."),
                  let pid = Int32(nameAndPid[nameAndPid.index(after: dot)...]) else { continue }
            samples.append(NetSample(
                pid: pid, name: String(nameAndPid[..<dot]),
                bytesIn: bytesIn, bytesOut: bytesOut
            ))
        }
        return samples
    }

    /// 网络 topN：两轮 nettop 累计计数差分，value = 上下行合计速率（字节/秒）。
    public static func topNetwork(
        previous: [NetSample], current: [NetSample],
        elapsedSeconds: Double, limit: Int = 3, minimumBytesPerSecond: Double = 512
    ) -> [ProcessUsage] {
        guard elapsedSeconds > 0 else { return [] }
        let previousByPid = Dictionary(previous.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var usages: [ProcessUsage] = []
        for sample in current {
            guard let old = previousByPid[sample.pid],
                  sample.bytesIn >= old.bytesIn, sample.bytesOut >= old.bytesOut else { continue }
            let rate = Double(sample.bytesIn - old.bytesIn + sample.bytesOut - old.bytesOut) / elapsedSeconds
            guard rate >= minimumBytesPerSecond else { continue }
            usages.append(ProcessUsage(pid: sample.pid, name: sample.name, value: rate))
        }
        return Array(usages.sorted { $0.value > $1.value }.prefix(limit))
    }

    /// mach_absolute_time 滴答 → 纳秒的换算系数（Apple Silicon 上 ≈41.67）
    public static let ticksToNanoseconds: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom > 0 else { return 1 }
        return Double(info.numer) / Double(info.denom)
    }()
}
