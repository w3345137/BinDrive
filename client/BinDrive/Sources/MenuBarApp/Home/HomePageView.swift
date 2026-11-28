import AppKit
import BinDriveCore
import SwiftUI

/// 首页 · 系统监控块状卡片墙：3×2 网格（CPU/GPU/内存/硬盘/网络/电源），
/// 纯数据展示（无曲线图），CPU/内存/网络块内列出占用最多的进程。
/// 采样随页签出现而开始、消失而停止（见 HomeMetricsModel）。
struct HomePageView: View {
    let tabVisibility: MenuTabVisibilityStore
    let searchFeature: SearchFeature
    let menuBarIconModel: MenuBarIconHidingModel
    @Binding var stripDragging: Bool
    @State private var model = HomeMetricsModel()
    @State private var checklist: SetupChecklistModel

    init(tabVisibility: MenuTabVisibilityStore, searchFeature: SearchFeature,
         menuBarIconModel: MenuBarIconHidingModel, stripDragging: Binding<Bool>) {
        self.tabVisibility = tabVisibility
        self.searchFeature = searchFeature
        self.menuBarIconModel = menuBarIconModel
        _stripDragging = stripDragging
        _checklist = State(initialValue: SetupChecklistModel(searchFeature: searchFeature))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            MenuBarStripView(model: menuBarIconModel, isDragging: $stripDragging)
            liveHeader
            LazyVGrid(columns: [GridItem](repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 7) {
                cpuTile
                gpuTile
                memoryTile
                storageTile
                networkTile
                powerTile
            }
            displaysCard
            if !checklist.allReady {
                setupChecklistCard
            }
            actionRow
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .onAppear {
            model.start()
            model.refreshDisplays()
            checklist.refresh(searchActive: tabVisibility.isVisible(.search))
        }
        .onDisappear { model.stop() }
        .onChange(of: tabVisibility.isVisible(.search)) { _, active in
            checklist.refresh(searchActive: active)
        }
    }

    // MARK: - LIVE 状态行

    private var liveHeader: some View {
        HStack(spacing: 6) {
            Circle().fill(BinDrivePalette.sage).frame(width: 6.5, height: 6.5)
            Text("本机 · LIVE")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if checklist.allReady {
                Button {
                    checklist.refresh(searchActive: tabVisibility.isVisible(.search))
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(BinDrivePalette.sage)
                        Text("权限已就绪")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .help("辅助功能、完全磁盘访问与快捷键均已就绪（点击重新检测）")
            }
            Spacer()
            if let sampledAt = model.sampledAt {
                Text(sampledAt, style: .time)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            featureSwitchMenu
        }
        .padding(.horizontal, 2)
    }

    /// 功能开关入口：LIVE 行右侧的文字按钮菜单。
    /// 菜单项勾选 = 功能开启；取消勾选 = 页签消失 + 对应功能停止。
    private var featureSwitchMenu: some View {
        Menu {
            ForEach(MenuSection.allCases.filter { $0 != .home }) { section in
                Toggle(section.displayTitle, isOn: tabBinding(for: section))
            }
            Divider()
            Text("关闭后对应功能同时停止")
        } label: {
            Text("功能开关")
                .font(.caption)
        }
        .menuStyle(.borderedButton)
        .menuIndicator(.hidden)
        .controlSize(.small)
        .fixedSize()
        .help("功能开关：关闭后对应功能同时停止")
    }

    private func tabBinding(for section: MenuSection) -> Binding<Bool> {
        Binding(
            get: { tabVisibility.isVisible(section) },
            set: { tabVisibility.setVisible($0, for: section) }
        )
    }

    // MARK: - 六宫格

    private var cpuTile: some View {
        tile(icon: "cpu", tint: BinDrivePalette.slateBlue, title: "CPU", value: percent(model.cpuFraction)) {
            ForEach(Array(padded(model.topCPUApps) { percent($0) }.enumerated()), id: \.offset) { _, row in
                topRow(row.0, row.1)
            }
        }
    }

    private var gpuTile: some View {
        tile(icon: "display", tint: BinDrivePalette.mutedIndigo, title: "GPU", value: percent(model.gpuFraction)) {
            topRow("芯片", model.gpuChipName ?? "—")
            topRow("状态", gpuLoadLabel)
            topRow(" ", " ")
        }
    }

    private var gpuLoadLabel: String {
        if model.gpuFraction >= 0.7 { return "高负载" }
        if model.gpuFraction >= 0.3 { return "中等负载" }
        return "低负载"
    }

    private var memoryTile: some View {
        tile(icon: "memorychip", tint: BinDrivePalette.dustyTeal, title: "内存", value: percent(model.memoryFraction)) {
            ForEach(Array(padded(model.topMemoryApps) { bytes($0) }.enumerated()), id: \.offset) { _, row in
                topRow(row.0, row.1)
            }
        }
    }

    private var storageTile: some View {
        tile(icon: "internaldrive", tint: BinDrivePalette.warmOchre, title: "硬盘", value: percent(model.storage?.usedFraction ?? 0)) {
            topRow("已用", model.storage.map { bytes(Double($0.totalBytes - $0.availableBytes)) } ?? "—")
            topRow("可用", model.storage.map { bytes(Double($0.availableBytes)) } ?? "—")
            topRow("总共", model.storage.map { bytes(Double($0.totalBytes)) } ?? "—")
        }
    }

    private var networkTile: some View {
        tile(icon: "wifi", tint: BinDrivePalette.sage, title: "网络", value: "↓ " + rate(model.downloadBytesPerSecond)) {
            topRow("↑ 上传", rate(model.uploadBytesPerSecond))
            topRow("IP", model.primaryIPv4 ?? "—")
            if let first = model.topNetworkApps.first {
                topRow(first.name, rate(first.value))
            } else {
                topRow(" ", " ")
            }
        }
    }

    private var powerTile: some View {
        tile(icon: powerIconName, tint: BinDrivePalette.sage, title: "电源", value: percent(model.power?.chargeFraction ?? 0)) {
            topRow("状态", powerStateText)
            topRow("健康度", model.power?.healthFraction.map(percent) ?? "—")
            topRow("循环 · 温度", powerCycleAndTempText)
        }
    }

    private var powerCycleAndTempText: String {
        let cycle = model.power?.cycleCount.map(String.init) ?? "—"
        let temp = model.power?.temperatureCelsius.map { String(format: "%.0f°C", $0) } ?? "—"
        return "\(cycle) · \(temp)"
    }

    private var powerIconName: String {
        guard let power = model.power else { return "battery.100" }
        if power.isCharging { return "battery.100.bolt" }
        let fraction = power.chargeFraction ?? 0
        if fraction > 0.75 { return "battery.100" }
        if fraction > 0.5 { return "battery.75" }
        if fraction > 0.25 { return "battery.50" }
        return "battery.25"
    }

    private var powerStateText: String {
        guard let power = model.power else { return "—" }
        var text: String
        if power.isCharging {
            text = "充电中"
        } else {
            text = power.onExternalPower ? "已接电源" : "用电池"
        }
        if let watts = power.watts {
            text += String(format: " · %.1fW", watts)
        }
        return text
    }

    // MARK: - 显示器卡

    private var displaysCard: some View {
        card {
            HStack(spacing: 8) {
                tintedIcon("display.2", tint: BinDrivePalette.mutedIndigo)
                Text("显示器").font(.caption.weight(.semibold))
                Text(displaySummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button { model.refreshDisplays() } label: {
                    Image(systemName: "arrow.clockwise").font(.caption2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .help("重新检测显示器")
            }
            if model.displays.isEmpty {
                Text("未检测到显示器").font(.caption2).foregroundStyle(.tertiary)
            } else {
                ForEach(Array(model.displays.enumerated()), id: \.element.id) { index, display in
                    if index > 0 { Divider().opacity(0.5) }
                    DisplayRow(display: display) { fraction in
                        await model.setBrightness(fraction, for: display.id)
                    }
                }
            }
        }
    }

    private var displaySummary: String {
        let total = model.displays.count
        let external = model.displays.filter { !$0.isBuiltin }.count
        guard total > 0 else { return "" }
        return external > 0 ? "\(total) 台 · 外接 \(external)" : "仅内建"
    }

    // MARK: - 设置检查卡（仅在有缺失权限时展开）

    private var setupChecklistCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                tintedIcon("checklist", tint: BinDrivePalette.warmOchre)
                Text("设置检查").font(.caption.weight(.semibold))
                Text("有待处理项")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(BinDrivePalette.warmOchre)
                Spacer()
                checklistRefreshButton
            }
            ForEach(Array(checklistRows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider().opacity(0.5) }
                checklistRow(row)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .lightModernCard(cornerRadius: 11, tint: BinDrivePalette.warmOchre)
    }

    private var checklistRefreshButton: some View {
        Button {
            checklist.refresh(searchActive: tabVisibility.isVisible(.search))
        } label: {
            Image(systemName: "arrow.clockwise").font(.caption2)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tertiary)
        .help("重新检测")
    }

    private struct ChecklistRow: Identifiable {
        let id: String
        let title: String
        let detail: String
        let isReady: Bool
        let actionTitle: String?
        let action: () -> Void
    }

    private var checklistRows: [ChecklistRow] {
        var rows = [
            ChecklistRow(
                id: "accessibility",
                title: "辅助功能",
                detail: checklist.accessibilityTrusted ? "已授权" : "收纳与滚动优化需要它",
                isReady: checklist.accessibilityTrusted,
                actionTitle: checklist.accessibilityTrusted ? nil : "去开启",
                action: checklist.requestAccessibility
            ),
            ChecklistRow(
                id: "full-disk",
                title: "完全磁盘访问",
                detail: checklist.fullDiskAccessTrusted ? "已授权" : "时间机器历史备份需要它",
                isReady: checklist.fullDiskAccessTrusted,
                actionTitle: checklist.fullDiskAccessTrusted ? nil : "去开启",
                action: checklist.openFullDiskAccessSettings
            ),
        ]
        if tabVisibility.isVisible(.search) {
            rows.append(ChecklistRow(
                id: "hotkey",
                title: "⌘Space 快捷键",
                detail: hotkeyRowDetail,
                isReady: checklist.shortcutReady,
                actionTitle: checklist.shortcutReady ? nil : "去修改",
                action: checklist.openKeyboardSettings
            ))
        }
        return rows
    }

    private var hotkeyRowDetail: String {
        if checklist.shortcutReady { return "已就绪" }
        if checklist.spotlightOccupiesCmdSpace {
            return "被「聚焦」占用：系统设置 → 键盘 → 键盘快捷键 → 聚焦，取消 ⌘Space 后点重新检测"
        }
        return "尚未注册成功，点重新检测重试"
    }

    private func checklistRow(_ row: ChecklistRow) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: row.isReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(row.isReady ? Color.green : Color.orange)
                .frame(width: 16)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title).font(.caption)
                Text(row.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            if let actionTitle = row.actionTitle {
                Button(actionTitle) { row.action() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
        }
    }

    // MARK: - 底部操作

    private var actionRow: some View {
        HStack(spacing: 8) {
            Button {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
            } label: {
                Label("活动监视器", systemImage: "waveform.path.ecg")
            }
            Button {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!)
            } label: {
                Label("显示器设置", systemImage: "gearshape")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .frame(maxWidth: .infinity)
    }

    // MARK: - 块状骨架

    private func tile<Content: View>(
        icon: String, tint: Color, title: String, value: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                tintedIcon(icon, tint: tint)
                Text(title).font(.caption.weight(.semibold))
                Spacer(minLength: 2)
                Text(value)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Divider().opacity(0.5)
            VStack(alignment: .leading, spacing: 2) { content() }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .lightModernCard(cornerRadius: 11)
    }

    private func topRow(_ name: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 4)
            Text(value).font(.caption2.monospacedDigit()).foregroundStyle(.tertiary).lineLimit(1)
        }
    }

    /// 进程列表统一补齐到 3 行，保证网格行高一致
    private func padded(
        _ usages: [TopProcessesProbe.ProcessUsage],
        format: (Double) -> String
    ) -> [(String, String)] {
        (0 ..< 3).map { index in
            guard index < usages.count else { return (" ", " ") }
            return (usages[index].name, format(usages[index].value))
        }
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) { content() }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .lightModernCard(cornerRadius: 11)
    }

    private func tintedIcon(_ name: String, tint: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 20, height: 20)
            .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 5.5, style: .continuous))
    }

    // MARK: - 格式化

    private func percent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded()))%"
    }

    private func bytes(_ value: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .memory)
    }

    private func rate(_ bytesPerSecond: Double) -> String {
        bytes(bytesPerSecond) + "/s"
    }
}

// MARK: - 显示器行

private struct DisplayRow: View {
    let display: ExternalDisplay
    let onSetBrightness: (Double) async -> Bool
    @State private var sliderValue: Double = 0
    @State private var loaded = false
    @State private var writeFailed = false
    @State private var isWriting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: display.isBuiltin ? "laptopcomputer" : "display")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(display.name).font(.caption).lineLimit(1)
                Spacer()
                Text(display.isBuiltin ? "内建" : "外接")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                if display.supportsBrightness {
                    Text("\(Int(((loaded ? sliderValue : display.brightness ?? 0)) * 100))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .frame(width: 34, alignment: .trailing)
                }
            }
            if display.supportsBrightness {
                HStack(spacing: 8) {
                    Image(systemName: "sun.min").font(.caption2).foregroundStyle(.tertiary)
                    Slider(value: $sliderValue, in: 0 ... 1) { editing in
                        if !editing && !isWriting {
                            let target = sliderValue
                            isWriting = true
                            Task { @MainActor in
                                let succeeded = await onSetBrightness(target)
                                if succeeded {
                                    writeFailed = false
                                } else {
                                    sliderValue = display.brightness ?? 0
                                    writeFailed = true
                                }
                                isWriting = false
                            }
                        }
                    }
                    .disabled(isWriting)
                    Image(systemName: "sun.max").font(.caption2).foregroundStyle(.tertiary)
                    if isWriting {
                        ProgressView().controlSize(.mini)
                    }
                }
                .padding(.leading, 22)
                if writeFailed {
                    Text("亮度设置失败，请重新检测显示器或检查 DDC/CI 设置")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .padding(.leading, 22)
                }
            } else if display.isCheckingBrightness {
                Text("正在检测硬件亮度…")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 22)
            } else if !display.isBuiltin {
                Text(display.brightnessNotice ?? "此连接暂不支持硬件亮度调节")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 22)
            }
        }
        .onAppear {
            if let brightness = display.brightness, !loaded {
                sliderValue = brightness
                loaded = true
            }
        }
        .onChange(of: display.brightness) { _, newValue in
            if let newValue { sliderValue = newValue; loaded = true; writeFailed = false }
        }
    }
}
