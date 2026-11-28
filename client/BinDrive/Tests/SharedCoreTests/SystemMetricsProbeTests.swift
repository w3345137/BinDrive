import XCTest
@testable import BinDriveCore

final class SystemMetricsProbeTests: XCTestCase {

    // MARK: - 速率差分

    func testRatePerSecondNormal() {
        XCTAssertEqual(
            SystemMetricsProbe.ratePerSecond(previous: 1000, current: 2000, elapsed: 2),
            500, accuracy: 0.001
        )
    }

    func testRatePerSecondCounterResetReturnsZero() {
        XCTAssertEqual(SystemMetricsProbe.ratePerSecond(previous: 2000, current: 100, elapsed: 1), 0)
    }

    func testRatePerSecondZeroElapsedReturnsZero() {
        XCTAssertEqual(SystemMetricsProbe.ratePerSecond(previous: 0, current: 100, elapsed: 0), 0)
    }

    // MARK: - 环形历史

    func testMetricHistoryEvictsOldest() {
        var history = SystemMetricsProbe.MetricHistory(capacity: 3)
        for value in 1...5 { history.append(Double(value)) }
        XCTAssertEqual(history.values, [3, 4, 5])
    }

    // MARK: - CPU

    func testCPUUtilizationFromKnownTicks() {
        let previous = (user: UInt64(100), system: UInt64(100), idle: UInt64(800), nice: UInt64(0))
        let current = (user: UInt64(150), system: UInt64(150), idle: UInt64(900), nice: UInt64(0))
        // 增量：user+50 system+50 idle+100 → 忙 100/200 = 0.5
        XCTAssertEqual(SystemMetricsProbe.CPUSampler.utilization(from: previous, to: current), 0.5, accuracy: 0.001)
    }

    func testCPUUtilizationZeroDeltaReturnsZero() {
        let same = (user: UInt64(1), system: UInt64(1), idle: UInt64(1), nice: UInt64(1))
        XCTAssertEqual(SystemMetricsProbe.CPUSampler.utilization(from: same, to: same), 0)
    }

    func testCPUSamplerLiveSampleWithinBounds() {
        var sampler = SystemMetricsProbe.CPUSampler()
        _ = sampler.sample() // 首样无基线
        Thread.sleep(forTimeInterval: 0.05)
        let value = sampler.sample()
        XCTAssertNotNil(value)
        if let value { XCTAssertTrue(value >= 0 && value <= 1) }
    }

    // MARK: - 内存

    func testMemoryUtilizationLiveWithinBounds() {
        let value = SystemMetricsProbe.memoryUtilization()
        XCTAssertNotNil(value)
        if let value { XCTAssertTrue(value > 0 && value <= 1) }
    }

    // MARK: - GPU 字典解析

    func testGPUUtilizationValueParsesPercentKeys() {
        XCTAssertEqual(SystemMetricsProbe.utilizationValue(in: ["Device Utilization %": 42]) ?? -1, 0.42, accuracy: 0.001)
        XCTAssertEqual(SystemMetricsProbe.utilizationValue(in: ["GPU Core Utilization": NSNumber(0)]) ?? -1, 0, accuracy: 0.001)
        XCTAssertNil(SystemMetricsProbe.utilizationValue(in: [" unrelated ": 1]))
        XCTAssertNil(SystemMetricsProbe.utilizationValue(in: ["Device Utilization %": 250]), "越界值拒收")
    }

    // MARK: - 存储

    func testStorageUsedFraction() {
        let snapshot = SystemMetricsProbe.StorageSnapshot(totalBytes: 100, availableBytes: 25)
        XCTAssertEqual(snapshot.usedFraction, 0.75, accuracy: 0.001)
    }

    func testStorageSnapshotLiveIsSane() {
        let snapshot = SystemMetricsProbe.storageSnapshot()
        XCTAssertNotNil(snapshot)
        if let snapshot {
            XCTAssertGreaterThan(snapshot.totalBytes, 0)
            XCTAssertTrue(snapshot.usedFraction >= 0 && snapshot.usedFraction <= 1)
        }
    }

    // MARK: - 网络

    func testNetworkSnapshotLiveHasCounters() {
        let snapshot = SystemMetricsProbe.networkSnapshot()
        XCTAssertGreaterThan(snapshot.inboundBytes, 0)
        XCTAssertGreaterThan(snapshot.outboundBytes, 0)
    }

    // MARK: - 电源解析

    func testPowerSnapshotFromSyntheticProperties() {
        // 按 Apple Silicon 真实量纲：CurrentCapacity/MaxCapacity 是百分比（/100），
        // AppleRaw* 是 mAh。电量必须走百分比一对（69/100），不能混除成 69/4259。
        let snapshot = SystemMetricsProbe.powerSnapshot(properties: [
            "CurrentCapacity": NSNumber(69),
            "MaxCapacity": NSNumber(100),
            "AppleRawCurrentCapacity": NSNumber(2801),
            "AppleRawMaxCapacity": NSNumber(4259),
            "DesignCapacity": NSNumber(4629),
            "IsCharging": NSNumber(true),
            "AppleRawExternalConnected": NSNumber(true),
            "Temperature": NSNumber(3050),      // 30.5°C
            "Voltage": NSNumber(12000),         // 12 V
            "InstantAmperage": NSNumber(2000),  // 充电 2 A
            "CycleCount": NSNumber(184),
        ])
        XCTAssertEqual(snapshot.chargeFraction ?? 0, 0.69, accuracy: 0.001, "电量=CurrentCapacity/MaxCapacity 百分比口径")
        XCTAssertTrue(snapshot.isCharging)
        XCTAssertTrue(snapshot.onExternalPower)
        XCTAssertEqual(snapshot.healthFraction ?? 0, 4259.0 / 4629.0, accuracy: 0.001)
        XCTAssertEqual(snapshot.temperatureCelsius ?? 0, 30.5, accuracy: 0.01)
        XCTAssertEqual(snapshot.watts ?? 0, 24, accuracy: 0.01, "充电功率=|V×I|=24W")
        XCTAssertEqual(snapshot.cycleCount, 184)
    }

    func testPowerSnapshotOnBatteryHidesWatts() {
        // 用电池（未接外电、未充电）时瓦数必须为空，即使 V/I 都在
        let snapshot = SystemMetricsProbe.powerSnapshot(properties: [
            "CurrentCapacity": NSNumber(69),
            "MaxCapacity": NSNumber(100),
            "AppleRawCurrentCapacity": NSNumber(2801),
            "AppleRawMaxCapacity": NSNumber(4259),
            "DesignCapacity": NSNumber(4629),
            "IsCharging": NSNumber(false),
            "AppleRawExternalConnected": NSNumber(false),
            "Voltage": NSNumber(11985),
            "InstantAmperage": NSNumber(value: UInt64(18446744073709550962)), // -654 mA 的 UInt64 回绕
        ])
        XCTAssertEqual(snapshot.chargeFraction ?? 0, 0.69, accuracy: 0.001)
        XCTAssertFalse(snapshot.isCharging)
        XCTAssertFalse(snapshot.onExternalPower)
        XCTAssertNil(snapshot.watts, "用电池时不应显示瓦数")
    }

    func testPowerSnapshotFallsBackToRawMilliampHours() {
        // Intel 口径（无百分比一对）退化到 raw mAh 相除
        let snapshot = SystemMetricsProbe.powerSnapshot(properties: [
            "AppleRawCurrentCapacity": NSNumber(2100),
            "AppleRawMaxCapacity": NSNumber(4200),
            "DesignCapacity": NSNumber(5000),
        ])
        XCTAssertEqual(snapshot.chargeFraction ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(snapshot.healthFraction ?? 0, 0.84, accuracy: 0.001)
    }

    func testPowerSnapshotNilPropertiesIsAllNil() {
        let snapshot = SystemMetricsProbe.powerSnapshot(properties: nil)
        XCTAssertNil(snapshot.chargeFraction)
        XCTAssertNil(snapshot.watts)
        XCTAssertNil(snapshot.cycleCount)
    }

    func testPowerSnapshotLiveMatchesLaptopReality() {
        let snapshot = SystemMetricsProbe.powerSnapshot()
        XCTAssertNotNil(snapshot.chargeFraction, "笔记本应能读到电量")
        if let fraction = snapshot.chargeFraction {
            XCTAssertTrue(fraction >= 0 && fraction <= 1)
        }
        XCTAssertNotNil(snapshot.cycleCount)
        XCTAssertNotNil(snapshot.temperatureCelsius)
    }
}
