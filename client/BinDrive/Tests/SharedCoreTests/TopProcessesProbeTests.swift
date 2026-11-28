import XCTest
@testable import BinDriveCore

final class TopProcessesProbeTests: XCTestCase {
    typealias TaskSample = TopProcessesProbe.TaskInfoSample
    typealias NetSample = TopProcessesProbe.NetSample

    // Apple Silicon 的 timebase：125/3 ns/tick
    private let ticksToNs = 125.0 / 3.0

    func testTopCPUDiffsByPidAndSortsDescending() {
        let previous = [
            TaskSample(pid: 1, cpuTicks: 1_000, residentBytes: 0),
            TaskSample(pid: 2, cpuTicks: 5_000, residentBytes: 0),
            TaskSample(pid: 3, cpuTicks: 9_000, residentBytes: 0),
        ]
        let current = [
            // pid1：+240 万 ticks × 41.67ns = 0.1s / 1s = 10%
            TaskSample(pid: 1, cpuTicks: 1_000 + 2_400_000, residentBytes: 0),
            // pid2：+1200 万 ticks = 0.5s / 1s = 50%，应排第一
            TaskSample(pid: 2, cpuTicks: 5_000 + 12_000_000, residentBytes: 0),
            // pid3：几乎没动，应被 0.5% 阈值滤掉
            TaskSample(pid: 3, cpuTicks: 9_000 + 1_000, residentBytes: 0),
            // pid4：新进程没有上一轮，跳过
            TaskSample(pid: 4, cpuTicks: 999_999_999, residentBytes: 0),
        ]
        let top = TopProcessesProbe.topCPU(
            previous: previous, current: current,
            elapsedNanoseconds: 1_000_000_000,
            ticksToNanoseconds: ticksToNs,
            name: { "p\($0)" }
        )
        XCTAssertEqual(top.map(\.pid), [2, 1])
        XCTAssertEqual(top[0].value, 0.5, accuracy: 0.001)
        XCTAssertEqual(top[1].value, 0.1, accuracy: 0.001)
        XCTAssertEqual(top[0].name, "p2")
    }

    func testTopCPUZeroElapsedReturnsEmpty() {
        let top = TopProcessesProbe.topCPU(
            previous: [], current: [TaskSample(pid: 1, cpuTicks: 1, residentBytes: 0)],
            elapsedNanoseconds: 0, ticksToNanoseconds: ticksToNs
        )
        XCTAssertTrue(top.isEmpty)
    }

    func testTopMemorySortsByResidentAndRespectsLimit() {
        let samples = [
            TaskSample(pid: 1, cpuTicks: 0, residentBytes: 100_000_000),
            TaskSample(pid: 2, cpuTicks: 0, residentBytes: 900_000_000),
            TaskSample(pid: 3, cpuTicks: 0, residentBytes: 300_000_000),
            TaskSample(pid: 4, cpuTicks: 0, residentBytes: 500_000_000),
        ]
        let top = TopProcessesProbe.topMemory(samples: samples, limit: 2, name: { "m\($0)" })
        XCTAssertEqual(top.map(\.pid), [2, 4])
        XCTAssertEqual(top[0].value, 900_000_000)
    }

    func testParseNettopHandlesHeaderDotsAndSpaces() {
        let output = """
                                                     bytes_in       bytes_out
        launchd.1                                             0               0
        mDNSResponder.443                             621191167        51352145
        Google Chrome Helper.1234                          5000            8000
        com.apple.badline                                        notanumber
        """
        let samples = TopProcessesProbe.parseNettop(output)
        XCTAssertEqual(samples.count, 3)
        XCTAssertEqual(samples[0], NetSample(pid: 1, name: "launchd", bytesIn: 0, bytesOut: 0))
        XCTAssertEqual(samples[1].name, "mDNSResponder")
        XCTAssertEqual(samples[1].bytesIn, 621_191_167)
        XCTAssertEqual(samples[2].name, "Google Chrome Helper")
        XCTAssertEqual(samples[2].pid, 1234)
    }

    func testTopNetworkDiffsRatesAndSkipsCounterReset() {
        let previous = [
            NetSample(pid: 1, name: "Safari", bytesIn: 1_000_000, bytesOut: 500_000),
            NetSample(pid: 2, name: "WeChat", bytesIn: 8_000_000, bytesOut: 2_000_000),
        ]
        let current = [
            // Safari：2s 内 +2MB 入 +1MB 出 = 1.5MB/s
            NetSample(pid: 1, name: "Safari", bytesIn: 3_000_000, bytesOut: 1_500_000),
            // WeChat：计数回退（进程重启），跳过
            NetSample(pid: 2, name: "WeChat", bytesIn: 100, bytesOut: 50),
        ]
        let top = TopProcessesProbe.topNetwork(previous: previous, current: current, elapsedSeconds: 2)
        XCTAssertEqual(top.count, 1)
        XCTAssertEqual(top[0].name, "Safari")
        XCTAssertEqual(top[0].value, 1_500_000, accuracy: 1)
    }

    func testTicksToNanosecondsLiveIsPlausible() {
        // Apple Silicon ≈41.67，Intel=1；宽松校验即可
        XCTAssertGreaterThan(TopProcessesProbe.ticksToNanoseconds, 0)
        XCTAssertLessThan(TopProcessesProbe.ticksToNanoseconds, 1000)
    }

    func testTaskInfoSamplesLiveIncludesSelf() {
        let samples = TopProcessesProbe.taskInfoSamples()
        let selfPid = Int32(ProcessInfo.processInfo.processIdentifier)
        guard let mine = samples.first(where: { $0.pid == selfPid }) else {
            XCTFail("活采样应包含测试进程自身")
            return
        }
        XCTAssertGreaterThan(mine.residentBytes, 0)
    }

    func testNettopSamplesLiveParses() {
        let samples = TopProcessesProbe.nettopSamples()
        XCTAssertFalse(samples.isEmpty, "nettop 应至少返回 launchd 等系统进程")
        XCTAssertTrue(samples.contains { $0.pid == 1 }, "应包含 launchd.1")
    }
}
