import BinDriveCore
import CoreGraphics
import Foundation
import Metal

/// 首页监控卡片的数据模型：1 Hz 采样，**只在首页可见时运行**。
/// 单次采样是内核计数器读取（微秒级），持续采样才是功耗来源——
/// 所以页签 onAppear 启动、onDisappear 立即停止，稳态功耗约等于零。
@MainActor
@Observable
final class HomeMetricsModel {
    private(set) var cpuFraction: Double = 0
    private(set) var gpuFraction: Double = 0
    private(set) var gpuChipName: String?
    private(set) var memoryFraction: Double = 0
    private(set) var storage: SystemMetricsProbe.StorageSnapshot?
    private(set) var uploadBytesPerSecond: Double = 0
    private(set) var downloadBytesPerSecond: Double = 0
    private(set) var primaryIPv4: String?
    private(set) var power: SystemMetricsProbe.PowerSnapshot?
    private(set) var sampledAt: Date?

    /// 各指标占用最多的进程（CPU 单核占比 / 内存字节 / 网络字节每秒）
    private(set) var topCPUApps: [TopProcessesProbe.ProcessUsage] = []
    private(set) var topMemoryApps: [TopProcessesProbe.ProcessUsage] = []
    private(set) var topNetworkApps: [TopProcessesProbe.ProcessUsage] = []

    private let displayController = ExternalDisplayController()
    /// 显示器列表（转发自 displayController；两层都是 @Observable，视图追踪照常生效）
    var displays: [ExternalDisplay] { displayController.displays }

    private var timer: Timer?
    private var cpuSampler = SystemMetricsProbe.CPUSampler()
    private var lastNetwork: (inbound: UInt64, outbound: UInt64, at: Date)?
    /// 存储与电池静态信息不必 1 Hz 刷，降频到每 30 次采样一次
    private var slowTick = 0
    /// 按进程采样走后台任务，避免 nettop 的 ~20ms 阻塞主线程
    private var processSamplingInFlight = false
    private var lastTaskInfo: (samples: [TopProcessesProbe.TaskInfoSample], at: Date)?
    private var lastNettop: (samples: [TopProcessesProbe.NetSample], at: Date)?

    func start() {
        guard timer == nil else { return }
        if gpuChipName == nil {
            gpuChipName = MTLCreateSystemDefaultDevice()?.name
        }
        sample()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.sample() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func sample() {
        if let cpu = cpuSampler.sample() {
            cpuFraction = cpu
        }
        if let gpu = SystemMetricsProbe.gpuUtilization() {
            gpuFraction = gpu
        }
        if let memory = SystemMetricsProbe.memoryUtilization() {
            memoryFraction = memory
        }

        let network = SystemMetricsProbe.networkSnapshot()
        let now = Date()
        if let last = lastNetwork {
            let elapsed = now.timeIntervalSince(last.at)
            downloadBytesPerSecond = SystemMetricsProbe.ratePerSecond(
                previous: last.inbound, current: network.inboundBytes, elapsed: elapsed
            )
            uploadBytesPerSecond = SystemMetricsProbe.ratePerSecond(
                previous: last.outbound, current: network.outboundBytes, elapsed: elapsed
            )
        }
        lastNetwork = (network.inboundBytes, network.outboundBytes, now)
        primaryIPv4 = network.primaryIPv4

        slowTick += 1
        if slowTick % 30 == 1 || storage == nil {
            storage = SystemMetricsProbe.storageSnapshot()
            power = SystemMetricsProbe.powerSnapshot()
        }
        sampledAt = now
        scheduleProcessSampling()
    }

    /// 按进程采样（taskinfo 遍历 + nettop），后台执行、回到主线程赋值。
    /// 用上一轮留存计算 CPU/网络速率差分；第一轮只出内存列表。
    private func scheduleProcessSampling() {
        guard !processSamplingInFlight else { return }
        processSamplingInFlight = true
        let previousTask = lastTaskInfo
        let previousNet = lastNettop
        Task.detached(priority: .utility) { [weak self] in
            let taskSamples = TopProcessesProbe.taskInfoSamples()
            let netSamples = TopProcessesProbe.nettopSamples()
            let now = Date()

            var cpu: [TopProcessesProbe.ProcessUsage] = []
            if let previousTask {
                let elapsed = now.timeIntervalSince(previousTask.at)
                cpu = TopProcessesProbe.topCPU(
                    previous: previousTask.samples, current: taskSamples,
                    elapsedNanoseconds: UInt64(max(0, elapsed) * 1_000_000_000),
                    ticksToNanoseconds: TopProcessesProbe.ticksToNanoseconds
                )
            }
            let memory = TopProcessesProbe.topMemory(samples: taskSamples)
            var network: [TopProcessesProbe.ProcessUsage] = []
            if let previousNet {
                network = TopProcessesProbe.topNetwork(
                    previous: previousNet.samples, current: netSamples,
                    elapsedSeconds: now.timeIntervalSince(previousNet.at)
                )
            }
            await self?.applyProcessSamples(
                cpu: cpu, memory: memory, network: network,
                taskSamples: taskSamples, netSamples: netSamples, at: now
            )
        }
    }

    private func applyProcessSamples(
        cpu: [TopProcessesProbe.ProcessUsage],
        memory: [TopProcessesProbe.ProcessUsage],
        network: [TopProcessesProbe.ProcessUsage],
        taskSamples: [TopProcessesProbe.TaskInfoSample],
        netSamples: [TopProcessesProbe.NetSample],
        at: Date
    ) {
        topCPUApps = cpu
        topMemoryApps = memory
        topNetworkApps = network
        lastTaskInfo = (taskSamples, at)
        lastNettop = (netSamples, at)
        processSamplingInFlight = false
    }

    /// 显示卡刷新（接上/拔下外接屏后重查）
    func refreshDisplays() {
        displayController.refresh()
    }

    /// 设置外接屏硬件亮度（macOS 原生服务或 DDC）；后台完成后返回结果。
    @discardableResult
    func setBrightness(_ fraction: Double, for displayID: CGDirectDisplayID) async -> Bool {
        await displayController.setBrightness(fraction, for: displayID)
    }
}
