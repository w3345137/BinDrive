import AppKit
import SwiftUI
import BinDriveAuth
import BinDriveCore

// MARK: - 莫兰迪低饱和专业色卡（全 6 页共用，自动适配浅色/深色模式）

/// 莫兰迪（Morandi / Nordic Muted）低饱和色卡：
/// 饱和度统一控制在 24%–38% 区间，保持柔和耐看的色彩区分，避免高饱和系统原色造成的视觉刺激。
enum BinDrivePalette {
    /// 雾霾蓝 · 主品牌色（NAS 云盘 / CPU / 搜索 / 主操作）
    static let slateBlue = dynamic(light: (0.290, 0.420, 0.510), dark: (0.510, 0.650, 0.745))
    /// 鼠尾草绿 · 健康就绪（在线 / 网络 / 电源 / 时间机器）
    static let sage = dynamic(light: (0.337, 0.490, 0.408), dark: (0.525, 0.686, 0.600))
    /// 青黛灰青 · 冷静辅助（内存 / 滚动优化 / 正文检索）
    static let dustyTeal = dynamic(light: (0.298, 0.478, 0.490), dark: (0.494, 0.678, 0.690))
    /// 暮色烟紫蓝 · 精致中性色（输入法 / GPU / 显示器 / 自定义适配）
    static let mutedIndigo = dynamic(light: (0.376, 0.392, 0.537), dark: (0.576, 0.592, 0.745))
    /// 暖陶砂金 · 温和提示（硬盘 / 暂停 / 注意告警）
    static let warmOchre = dynamic(light: (0.659, 0.467, 0.278), dark: (0.816, 0.635, 0.447))
    /// 干枯玫瑰红 · 克制报错（传输失败 / 连接中断）
    static let mutedRose = dynamic(light: (0.686, 0.333, 0.333), dark: (0.835, 0.494, 0.494))

    private static func dynamic(
        light: (Double, Double, Double),
        dark: (Double, Double, Double)
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        })
    }
}

// MARK: - 轻现代视觉基础组件（全 6 页共用）

/// 轻现代极简卡片容器：克制半透明底面 + 0.5pt 极细描边，在浅色/深色模式下均保持清爽通透。
struct LightModernCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 11
    var tint: Color? = nil

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                if let tint {
                    shape.fill(tint.opacity(0.075))
                } else {
                    shape.fill(Color(nsColor: .controlBackgroundColor).opacity(0.56))
                }
            }
            .overlay {
                shape.strokeBorder(
                    tint.map { $0.opacity(0.22) } ?? Color.primary.opacity(0.075),
                    lineWidth: 0.5
                )
            }
    }
}

extension View {
    func lightModernCard(cornerRadius: CGFloat = 11, tint: Color? = nil) -> some View {
        modifier(LightModernCardModifier(cornerRadius: cornerRadius, tint: tint))
    }

    func lightModernPill(cornerRadius: CGFloat = 8) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.80), in: shape)
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.5)
            }
    }
}

/// 统一 40×40 连续圆角页头图标徽标（莫兰迪柔和低饱和色底 + 同色系描边与图标）。
struct LightModernHeaderIcon: View {
    let systemName: String
    var tint: Color = BinDrivePalette.slateBlue

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        ZStack {
            shape.fill(Color(nsColor: .controlBackgroundColor).opacity(0.72))
            shape.fill(tint.opacity(0.12))
            shape.strokeBorder(tint.opacity(0.24), lineWidth: 0.5)
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(tint)
        }
        .frame(width: 40, height: 40)
    }
}

/// 轻现代页头辅助图标按钮（26×26 柔和悬浮底）。
private struct HeaderIconButton: View {
    let systemName: String
    var tint: Color = .secondary
    let help: String
    let accessibilityLabel: String
    var disabled: Bool = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(disabled ? Color.secondary.opacity(0.45) : (hovering ? Color.primary : tint))
                .frame(width: 26, height: 26)
                .background(
                    (hovering && !disabled ? Color.primary.opacity(0.08) : Color(nsColor: .controlBackgroundColor).opacity(0.65)),
                    in: shape
                )
                .overlay {
                    shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// 菜单栏面板的功能页签。提升到文件作用域，供 MenuTabVisibilityStore 与首页开关卡共用。
/// 保留 rawValue 稳定以兼容已有 UserDefaults 持久化；界面展示统一使用 displayTitle。
enum MenuSection: String, CaseIterable, Identifiable {
    case home = "首页"
    case nas = "Nas云盘"
    case inputMethod = "输入法切换"
    case scrollOptimization = "滚动优化"
    case timeMachine = "时间机器"
    case search = "搜索"
    case clipboard = "剪贴板"

    var id: Self { self }

    /// 界面展示名称（修正 "Nas云盘" 大小写为 "NAS 云盘"）
    var displayTitle: String {
        switch self {
        case .nas: "NAS 云盘"
        default: rawValue
        }
    }

    /// 剪贴板历史挂在 ⌘Space 搜索面板里，没有自己的页签，只出现在功能开关中
    var hasTabPage: Bool { self != .clipboard }

    /// 智能体接口（--agent-*）用的稳定英文键
    var agentKey: String {
        switch self {
        case .home: "home"
        case .nas: "nas"
        case .inputMethod: "input-method"
        case .scrollOptimization: "scroll-optimization"
        case .timeMachine: "time-machine"
        case .search: "search"
        case .clipboard: "clipboard"
        }
    }

    /// 接受英文键、旧 rawValue 或展示中文页签名（智能体与用户脚本都可能传入）
    static func agentSection(for key: String) -> MenuSection? {
        let normalized = key.lowercased()
        return allCases.first {
            $0.agentKey == normalized
                || $0.rawValue == key
                || $0.displayTitle.lowercased() == normalized
        }
    }
}

private enum NASActivityFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case issues = "仅看异常"

    var id: Self { self }
}

private enum ScrollPreset: String, CaseIterable, Identifiable {
    case light = "轻快"
    case smooth = "顺滑"
    case precise = "精准"

    var id: Self { self }

    var values: (speed: Double, step: Double, duration: Double) {
        switch self {
        case .light: (2.0, 36, 0.8)
        case .smooth: (3.2, 44, 2.0)
        case .precise: (1.2, 22, 0.4)
        }
    }

    func matches(speed: Double, step: Double, duration: Double) -> Bool {
        let target = values
        return abs(speed - target.speed) < 0.15
            && abs(step - target.step) < 2.5
            && abs(duration - target.duration) < 0.15
    }
}

struct MenuContentView: View {
    private typealias Section = MenuSection
    private typealias RecentActivity = NASDashboardActivity

    @Bindable var model: AppModel
    @Bindable var inputMethodModel: InputMethodSwitchingModel
    @Bindable var menuBarIconModel: MenuBarIconHidingModel
    @Bindable var scrollOptimizationModel: ScrollOptimizationModel
    @Bindable var timeMachineModel: TimeMachineManagementModel
    @Bindable var searchFeature: SearchFeature
    @Bindable var licenseModel: LicenseModel
    let tabVisibility: MenuTabVisibilityStore
    @AppStorage("BinDrive.Menu.selectedSection") private var selectedSection: Section = .nas
    @State private var showingDeveloper = false
    @State private var stripDragging = false
    @State private var nasOnboarding = NASOnboardingModel()
    @State private var autoReleaseUploaded = LocalAvailabilityPreferences.autoReleaseUploadedInCloudOnlyFolders
    @State private var tempAutoReleaseDays = LocalAvailabilityPreferences.temporaryDownloadAutoReleaseDays
    @State private var editingNASConfiguration = false
    @State private var showMobilePairing = false
    @State private var showRemoteAccessPopover = false
    @State private var showLicense = false
    @State private var activityFilter: NASActivityFilter = .all
    @State private var timeMachineHistoryExpanded = false
    @State private var tailscaleTargetDraft = ""
    @State private var tailscaleTargetSaved = false
    @State private var tailscaleTargetRejected = false
    #if APP_STORE
    @State private var showingStoreDemo = false
    #endif

    init(
        model: AppModel,
        inputMethodModel: InputMethodSwitchingModel,
        menuBarIconModel: MenuBarIconHidingModel,
        scrollOptimizationModel: ScrollOptimizationModel,
        timeMachineModel: TimeMachineManagementModel,
        searchFeature: SearchFeature,
        tabVisibility: MenuTabVisibilityStore,
        licenseModel: LicenseModel
    ) {
        self.model = model
        self.inputMethodModel = inputMethodModel
        self.menuBarIconModel = menuBarIconModel
        self.scrollOptimizationModel = scrollOptimizationModel
        self.timeMachineModel = timeMachineModel
        self.searchFeature = searchFeature
        self.tabVisibility = tabVisibility
        self.licenseModel = licenseModel
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("功能", selection: $selectedSection) {
                ForEach(tabVisibility.visibleSections.filter(\.hasTabPage)) { section in
                    Text(section.displayTitle).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().opacity(0.6)

            if !licenseModel.hasAccess {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.lock.fill").foregroundStyle(.orange)
                    Text("功能访问暂时不可用")
                        .font(.caption)
                    Spacer()
                    Button("查看详情") { showLicense = true }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                Divider().opacity(0.6)
            }

            // 全 6 页统一固定高度容器（546×460），切换页签零高度跳动
            Group {
                switch selectedSection {
                case .home:
                    ScrollView(.vertical) {
                        HomePageView(
                            tabVisibility: tabVisibility,
                            searchFeature: searchFeature,
                            menuBarIconModel: menuBarIconModel,
                            stripDragging: $stripDragging
                        )
                    }
                    .scrollIndicators(.automatic)
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollDisabled(stripDragging)
                case .nas:
                    if showingDeveloper {
                        ScrollView(.vertical) { developerPage }
                            .scrollBounceBehavior(.basedOnSize)
                    } else {
                        mainPage
                    }
                case .inputMethod:
                    inputMethodPage
                case .scrollOptimization:
                    scrollOptimizationPage
                case .timeMachine:
                    timeMachinePage
                case .search:
                    SearchMenuPage(feature: searchFeature, tabVisibility: tabVisibility)
                case .clipboard:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: uniformBodyHeight, alignment: .top)

            Divider().opacity(0.6)
            footer.padding(.horizontal, 14).padding(.vertical, 7)
        }
        .frame(width: 546)
        .sheet(isPresented: $showLicense) {
            LicenseView(model: licenseModel)
        }
        #if APP_STORE
        .sheet(isPresented: $showingStoreDemo) {
            StoreDemoView()
        }
        #endif
        .onChange(of: selectedSection) { _, section in
            if section != .nas {
                showingDeveloper = false
                showRemoteAccessPopover = false
            }
        }
        .onChange(of: tabVisibility.hiddenTabs) { _, _ in
            selectedSection = tabVisibility.fallbackSelection(for: selectedSection)
        }
        .onAppear {
            selectedSection = tabVisibility.fallbackSelection(for: selectedSection)
        }
        .task(id: selectedSection) {
            #if !APP_STORE
            guard selectedSection == .timeMachine else { return }
            while !Task.isCancelled {
                await timeMachineModel.refresh()
                do { try await Task.sleep(for: .seconds(timeMachineModel.status.isRunning ? 3 : 15)) }
                catch { return }
            }
            #endif
        }
    }

    private var maximumContentHeight: CGFloat {
        let visibleHeight = NSScreen.main?.visibleFrame.height ?? 800
        return max(340, visibleHeight - 170)
    }

    private var uniformBodyHeight: CGFloat {
        min(520, maximumContentHeight)
    }

    // MARK: - NAS 云盘页签

    private var mainPage: some View {
        Group {
            if model.nasCertificateChange != nil || !model.hasStoredNASConfiguration || editingNASConfiguration {
                ScrollView(.vertical) {
                    VStack(spacing: 10) {
                        nasHeader
                        if let change = model.nasCertificateChange {
                            certificateChangeCard(change)
                        } else {
                            #if APP_STORE
                            HStack {
                                Button("查看离线演示", systemImage: "play.rectangle") {
                                    showingStoreDemo = true
                                }
                                .buttonStyle(.bordered)
                                Spacer()
                                Text("无需连接私人 NAS")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            #endif
                            NASOnboardingCard(
                                model: nasOnboarding,
                                showsCloseButton: model.hasStoredNASConfiguration
                            ) {
                                editingNASConfiguration = false
                            }
                            .onAppear {
                                nasOnboarding.remoteAccessEnabled = model.isRemoteAccessEnabled
                                nasOnboarding.tailscaleTarget = model.tailscaleTarget
                                nasOnboarding.onApplyRemoteAccess = { enabled, target in
                                    let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !trimmed.isEmpty { model.saveTailscaleTarget(trimmed) }
                                    model.setRemoteAccessEnabled(enabled)
                                }
                                nasOnboarding.onSaved = {
                                    editingNASConfiguration = false
                                    model.reloadNASConfiguration()
                                }
                                nasOnboarding.onPrepareSave = {
                                    try await model.prepareNASConfigurationChange()
                                }
                            }
                        }
                    }
                    .padding(14)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(spacing: 10) {
                    nasHeader
                    nasStorageStrip
                    nasStoragePolicyBar
                    if hasNASAlertBanner {
                        nasAlertBanner
                    }
                    if shouldShowTransferSpeedStrip {
                        nasSpeedStrip
                    }
                    if let error = model.syncFolderOpenError {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                            Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .lightModernCard(cornerRadius: 9, tint: .red)
                    }
                    transferCard
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
    }

    private var nasHeaderAccentColor: Color {
        if model.phase == .error || model.syncIssueText != nil { return BinDrivePalette.mutedRose }
        if !issueActivities.isEmpty || model.isPaused { return BinDrivePalette.warmOchre }
        if !activeActivities.isEmpty { return BinDrivePalette.dustyTeal }
        return BinDrivePalette.slateBlue
    }

    private var nasLinkDotColor: Color {
        if model.phase == .error || model.syncIssueText != nil { return BinDrivePalette.mutedRose }
        if !model.isNASConnectionReady || model.isPaused { return BinDrivePalette.warmOchre }
        if !activeActivities.isEmpty { return BinDrivePalette.slateBlue }
        return BinDrivePalette.sage
    }

    private var nasHeaderSubtitle: String {
        if let message = model.availabilityActionMessage, !message.isEmpty { return message }
        if model.isPaused { return "同步已暂停" }
        let syncTitle = model.dashboardSyncStatus.title
        if model.phase == .error || model.syncIssueText != nil {
            return syncTitle
        }
        if !issueActivities.isEmpty {
            return "\(syncTitle) · \(issueActivities.count) 项需关注"
        }
        if !activeActivities.isEmpty {
            return "正在同步 · \(activeActivities.count) 项进行中"
        }
        return "已就绪 · \(syncTitle)"
    }

    private var nasHeader: some View {
        HStack(spacing: 10) {
            LightModernHeaderIcon(
                systemName: model.menuBarSymbol,
                tint: nasHeaderAccentColor
            )
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("NAS 云盘")
                        .font(.system(size: 14, weight: .semibold))
                    if model.hasStoredNASConfiguration {
                        Button {
                            tailscaleTargetDraft = model.tailscaleTarget
                            tailscaleTargetSaved = false
                            tailscaleTargetRejected = false
                            showRemoteAccessPopover.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(nasLinkDotColor)
                                    .frame(width: 6, height: 6)
                                Text(model.linkCapsuleTitle)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.primary)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .lightModernPill(cornerRadius: 99)
                        }
                        .buttonStyle(.plain)
                        .help("点击查看链路详情与切换外网访问")
                        .popover(isPresented: $showRemoteAccessPopover, arrowEdge: .bottom) {
                            remoteAccessPopover
                        }
                    }
                }
                Text(nasHeaderSubtitle)
                    .font(.caption)
                    .foregroundStyle(model.isPaused || model.availabilityActionMessage != nil ? BinDrivePalette.warmOchre : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(model.dashboardSyncStatus.detail)
            }
            Spacer(minLength: 6)
            if model.hasStoredNASConfiguration {
                Button { model.openNASFolder() } label: {
                    Label("打开文件夹", systemImage: "folder")
                }
                .buttonStyle(.borderedProminent)
                .tint(BinDrivePalette.slateBlue)
                .controlSize(.small)

                HeaderIconButton(
                    systemName: "qrcode",
                    help: "手机配对：生成二维码，手机版扫码导入连接设置",
                    accessibilityLabel: "手机配对"
                ) {
                    showMobilePairing = true
                }
                .popover(isPresented: $showMobilePairing, arrowEdge: .bottom) {
                    MobilePairingQRView()
                }

                HeaderIconButton(
                    systemName: "gearshape",
                    help: "修改 NAS 连接",
                    accessibilityLabel: "修改 NAS 连接"
                ) {
                    nasOnboarding.loadExistingConfiguration()
                    editingNASConfiguration = true
                }
            }

            HeaderIconButton(
                systemName: model.isPaused ? "play.fill" : "pause.fill",
                tint: model.isPaused ? BinDrivePalette.warmOchre : .secondary,
                help: model.isLicenseBlocked ? "续费或激活后恢复同步" : (model.isPaused ? "继续全部同步" : "暂停上传、下载与目录维护"),
                accessibilityLabel: model.isLicenseBlocked ? "授权到期，同步已暂停" : (model.isPaused ? "继续全部同步" : "暂停全部同步"),
                disabled: model.isLicenseBlocked
            ) {
                model.togglePause()
            }
        }
    }

    /// 极简单行空间条（~36pt）：左侧 NAS 空间使用情况 + 细进度条，右侧本机已下载空间；明细通过悬停呈现。
    private var nasStorageStrip: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Text("NAS 空间")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                if let volume = model.nasVolumeSpace {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.09))
                            Capsule()
                                .fill(volume.usedFraction > 0.88 ? BinDrivePalette.warmOchre : BinDrivePalette.slateBlue)
                                .frame(width: max(4, proxy.size.width * volume.usedFraction))
                        }
                    }
                    .frame(height: 5)
                    .frame(minWidth: 56)

                    HStack(spacing: 2) {
                        Text(formatCapacity(volume.usedBytes))
                            .font(.caption.monospacedDigit().weight(.semibold))
                        Text("/ \(formatCapacity(volume.totalBytes))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                } else if let indexedBytes = model.nasIndexedTotalBytes {
                    Spacer(minLength: 4)
                    Text(formatCapacity(indexedBytes))
                        .font(.caption.monospacedDigit().weight(.semibold))
                    if let items = model.nasIndexedItemCount {
                        Text("· \(items.formatted()) 项")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Spacer(minLength: 4)
                    Text(model.nasIndexedItemCount.map { "\($0.formatted()) 项" } ?? "核对中…")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(nasSpaceTooltip)

            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(width: 1, height: 14)

            HStack(spacing: 6) {
                Text("已下载")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(localDownloadedCompactText)
                    .font(.caption.monospacedDigit().weight(.semibold))
            }
            .fixedSize()
            .help(localDownloadedTooltip)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .lightModernCard(cornerRadius: 10)
    }

    private var nasStoragePolicyBar: some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { autoReleaseUploaded },
                set: { newValue in
                    autoReleaseUploaded = newValue
                    LocalAvailabilityPreferences.autoReleaseUploadedInCloudOnlyFolders = newValue
                }
            )) {
                Text("非保留目录上传后自动释放")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .toggleStyle(.checkbox)
            .controlSize(.mini)
            .help("拖入未设置“始终保留”的文件夹时，上传确认完成后自动释放本地空间；已设为“始终保留”的文件夹内新文件会永久保留本地")

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                Text("临时副本")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Picker("", selection: Binding(
                    get: { tempAutoReleaseDays },
                    set: { newValue in
                        tempAutoReleaseDays = newValue
                        LocalAvailabilityPreferences.temporaryDownloadAutoReleaseDays = newValue
                    }
                )) {
                    Text("不自动释放").tag(0)
                    Text("7 天释放").tag(7)
                    Text("14 天释放").tag(14)
                    Text("30 天释放").tag(30)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.mini)
                .frame(width: 82)
            }
            .help("双击打开或右键“立即下载”的临时副本，超过设定天数未访问后自动回到云端；“始终保留在此设备上”的项目永不自动释放")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .lightModernCard(cornerRadius: 10)
    }

    private var nasSpaceTooltip: String {
        var lines: [String] = []
        if let volume = model.nasVolumeSpace {
            lines.append("NAS 所在卷（\(volume.shareName)）已用 \(formatCapacity(volume.usedBytes)) / 总容量 \(formatCapacity(volume.totalBytes))（剩余 \(formatCapacity(volume.freeBytes))）")
        }
        if let bytes = model.nasIndexedTotalBytes, let items = model.nasIndexedItemCount {
            lines.append("BinDrive 索引：约 \(formatCapacity(bytes)) · \(items.formatted()) 项")
        } else if let items = model.nasIndexedItemCount {
            lines.append("BinDrive 索引：\(items.formatted()) 项")
        } else {
            lines.append(model.placeholderIndexMessage)
        }
        return lines.joined(separator: "\n")
    }

    private var localDownloadedCompactText: String {
        if model.localDownloadedFileCount == 0 && model.localDownloadedBytes == 0 {
            return "0 KB"
        }
        return formatCapacity(model.localDownloadedBytes)
    }

    private var localDownloadedTooltip: String {
        var lines = ["本机硬盘当前已下载 \(model.localDownloadedFileCount.formatted()) 个文件，共 \(formatCapacity(model.localDownloadedBytes))"]
        if let progress = model.overallDownloadProgress, progress.totalFiles > 0 {
            lines.append("其中保留本地 \(formatCapacity(progress.localBytes)) / \(formatCapacity(progress.totalBytes))（\(progress.localFiles.formatted()) / \(progress.totalFiles.formatted()) 项已就绪）")
        }
        return lines.joined(separator: "\n")
    }

    private var hasNASAlertBanner: Bool {
        model.syncIssueText != nil
            || model.nasNeedsOTP
            || model.preservedLegacyDataPath != nil
            || !issueActivities.isEmpty
    }

    private var nasAlertBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(BinDrivePalette.warmOchre)
            Text(nasAlertMessage)
                .font(.caption2)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(nasAlertMessage)
            Spacer(minLength: 4)
            if model.nasNeedsOTP {
                Button("输入验证码") {
                    nasOnboarding.remoteAccessEnabled = model.isRemoteAccessEnabled
                    nasOnboarding.tailscaleTarget = model.tailscaleTarget
                    editingNASConfiguration = true
                    nasOnboarding.reauthorizeExisting()
                }
                .buttonStyle(.borderedProminent)
                .tint(BinDrivePalette.warmOchre)
                .controlSize(.mini)
            } else if model.preservedLegacyDataPath != nil && model.syncIssueText == nil && issueActivities.isEmpty {
                Button("查看") { model.openPreservedDirtyData() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            } else {
                Button(model.isRetryingSync ? "重试中…" : "重试全部") {
                    model.retryAllSyncIssues()
                }
                .buttonStyle(.borderedProminent)
                .tint(BinDrivePalette.warmOchre)
                .controlSize(.mini)
                .disabled(model.isPaused || model.isRetryingSync)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .lightModernCard(cornerRadius: 10, tint: BinDrivePalette.warmOchre)
    }

    private var nasAlertMessage: String {
        if model.nasNeedsOTP { return "NAS 需要两步验证，请重新输入验证码恢复同步" }
        if let issue = model.syncIssueText, !issue.isEmpty { return issue }
        if !issueActivities.isEmpty {
            return "有 \(issueActivities.count) 项文件活动需处理（本地内容已保留）"
        }
        return "旧同步范围的本地文件已保全，可随时查看"
    }

    private var shouldShowTransferSpeedStrip: Bool {
        !activeActivities.isEmpty
            || model.nasDownloadBytesPerSecond > 0
            || model.nasUploadBytesPerSecond > 0
            || (model.dashboardSystemPendingCount ?? 0) > 0
            || (model.pendingTransferSummary?.totalFiles ?? 0) > 0
            || model.hasActiveFileChanges
    }

    private var nasSpeedStrip: some View {
        let summary = model.pendingTransferSummary
        let pendingCount = max(model.dashboardSystemPendingCount ?? 0, summary?.totalFiles ?? 0)
        let queueText: String = {
            if pendingCount > 0 {
                let prefix = model.systemPendingCountIsLimited ? "≥" : ""
                let bytesPart = (summary?.totalBytes ?? 0) > 0 ? " · \(formatBytes(summary?.totalBytes ?? 0))" : ""
                return "待同步 \(prefix)\(pendingCount.formatted()) 项\(bytesPart)"
            }
            return "处理中 \(activeActivities.count) 项"
        }()

        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text("↓ \(formatBytes(model.nasDownloadBytesPerSecond))/s · ↑ \(formatBytes(model.nasUploadBytesPerSecond))/s")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary)
            }
            Spacer()
            Text(queueText)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .lightModernCard(cornerRadius: 10)
        .help(pendingTransfersHelp)
    }

    private var pendingTransfersHelp: String {
        guard let item = model.pendingTransferSummary else { return "正在核对未完成的上传与下载" }
        let queued = item.queuedUploadFiles
        let failed = item.failedFiles
        let inFlight = max(0, item.totalFiles - queued - failed)
        return "进行中 \(inFlight.formatted()) 项 · 排队 \(queued.formatted()) 项 · 失败 \(failed.formatted()) 项\n"
            + "上传 \(item.uploadFiles.formatted()) 项 · \(formatBytes(item.uploadBytes))\n"
            + "下载 \(item.downloadFiles.formatted()) 项 · \(formatBytes(item.downloadBytes))"
    }

    /// 外网访问（Tailscale 组网）折叠 Popover：从页头链路胶囊点击展开，主面板不再常驻占位。
    private var remoteAccessPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("外网访问（Tailscale）")
                        .font(.subheadline.weight(.semibold))
                    Text(model.isRemoteAccessEnabled
                         ? (model.tailscaleTarget.isEmpty ? "已开启，请填写 NAS 组网地址" : model.tailscaleConnectionMessage)
                         : "已关闭，仅在局域网直连 NAS")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 10)
                Toggle("外网访问", isOn: Binding(
                    get: { model.isRemoteAccessEnabled },
                    set: { model.setRemoteAccessEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            Divider()

            HStack {
                Text("当前连接").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text(model.nasConnectionMessage)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if model.isRemoteAccessEnabled {
                if !model.tailscaleTarget.isEmpty {
                    HStack {
                        Text("组网目标").font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        Text(model.tailscaleTarget)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.primary)
                    }
                    if model.tailscaleAuthorizationURL != nil {
                        Button("前往授权本机加入组网") { model.openTailscaleAuthorization() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        guideStep(1, "在 NAS 安装 Tailscale 并登录账号") {
                            Button("教程") {
                                NSWorkspace.shared.open(URL(string: "https://tailscale.com/kb/1131/synology/")!)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        guideStep(2, "填入 NAS 的 Tailscale 地址") {
                            if tailscaleTargetSaved {
                                Text("已保存").font(.caption2).foregroundStyle(.green)
                            }
                        }
                        HStack(spacing: 6) {
                            TextField("100.x.x.x:5001 或 主机.ts.net:5001", text: $tailscaleTargetDraft)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                                .onSubmit(saveTailscaleTargetDraft)
                            Button("保存", action: saveTailscaleTargetDraft)
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                        .padding(.leading, 18)
                        if tailscaleTargetRejected {
                            Text("格式应为「主机:端口」，例如 100.64.0.1:5001")
                                .font(.caption2)
                                .foregroundStyle(.red)
                                .padding(.leading, 18)
                        }
                        if model.tailscaleAuthorizationURL != nil {
                            guideStep(3, "授权本机加入同一组网") {
                                Button("去授权") { model.openTailscaleAuthorization() }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 300)
    }

    /// A2: certificate rotation notice with one-tap re-trust (TOFU).
    private func certificateChangeCard(_ change: NASCertificateTrustChange) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("NAS 证书已变更", systemImage: "exclamationmark.shield.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text("服务器 \(change.endpoint.host ?? change.endpoint.absoluteString) 出示了不同的证书，同步已停止连接。正常续期也会更换证书，但请先通过 NAS 管理界面或其他可信渠道核对新指纹，确认后再信任。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("原指纹").font(.caption2).foregroundStyle(.secondary)
                Text(NASOnboardingModel.formattedFingerprint(change.configuredFingerprint))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Text("新指纹").font(.caption2).foregroundStyle(.secondary)
                Text(NASOnboardingModel.formattedFingerprint(change.presentedFingerprint))
                    .font(.caption2.monospaced())
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .lightModernPill(cornerRadius: 7)
            HStack {
                Spacer()
                Button("信任新证书") { model.trustChangedCertificate() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(11)
        .lightModernCard(cornerRadius: 11, tint: .orange)
    }

    private func guideStep<Action: View>(
        _ number: Int, _ text: String,
        @ViewBuilder action: () -> Action
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(number).")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 14, alignment: .trailing)
            Text(text).font(.caption)
            Spacer()
            action()
        }
    }

    private func saveTailscaleTargetDraft() {
        tailscaleTargetSaved = false
        tailscaleTargetRejected = false
        if model.saveTailscaleTarget(tailscaleTargetDraft) {
            tailscaleTargetSaved = true
        } else {
            tailscaleTargetRejected = true
        }
    }

    /// 高密度文件活动卡：撑满剩余高度，内部滚动；常规单行一屏约 9–10 行，仅异常行展开第二行原因与定位。
    private var transferCard: some View {
        let filtered = filteredVisibleActivities
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("文件活动")
                    .font(.caption.weight(.semibold))
                HStack(spacing: 2) {
                    filterPill(.all, label: "全部 (\(visibleActivities.count))")
                    filterPill(.issues, label: issueActivities.isEmpty ? "仅看异常" : "仅看异常 (\(issueActivities.count))")
                }
                .padding(2)
                .lightModernPill(cornerRadius: 7)

                Spacer()
                if hasClearableActivities {
                    Button("清除已完成") { model.clearFinishedActivityHistory() }
                        .buttonStyle(.plain)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("清除已结束的上传、下载、释放空间与文件操作记录，进行中的不受影响")
                        .accessibilityLabel("清除文件活动记录")
                } else {
                    Text(!activeActivities.isEmpty ? "处理中" : model.hasActivitiesWaitingForRetry ? "等待重试" : "当前空闲")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            if filtered.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: activityFilter == .issues ? "checkmark.circle" : "tray")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text(activityFilter == .issues ? "当前没有异常或待重试的文件任务" : "暂无文件活动")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(filtered.enumerated()), id: \.element.id) { index, activity in
                            if index > 0 {
                                Divider().opacity(0.45).padding(.leading, 22)
                            }
                            ActivityRowView(
                                activity: activity,
                                symbol: activitySymbol(activity),
                                color: activityColor(activity),
                                directory: compactActivityDirectory(activity),
                                statusText: compactActivityStatus(activity),
                                sourceBadge: meaningfulSourceBadge(activity),
                                helpText: activityHelp(activity)
                            ) {
                                revealInFinder(activity)
                            }
                        }
                    }
                }
                .scrollIndicators(.automatic)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(10)
        .lightModernCard(cornerRadius: 11)
    }

    private func filterPill(_ filter: NASActivityFilter, label: String) -> some View {
        let selected = activityFilter == filter
        return Button {
            activityFilter = filter
        } label: {
            Text(label)
                .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? BinDrivePalette.slateBlue : Color.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(
                    selected ? BinDrivePalette.slateBlue.opacity(0.13) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(BinDrivePalette.slateBlue.opacity(0.28), lineWidth: 0.5)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    // MARK: - 输入法切换页签

    private var inputMethodPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                LightModernHeaderIcon(systemName: "character.cursor.ibeam", tint: BinDrivePalette.mutedIndigo)
                VStack(alignment: .leading, spacing: 2) {
                    Text("输入法切换").font(.system(size: 14, weight: .semibold))
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color(nsColor: inputMethodModel.statusColor))
                            .frame(width: 6.5, height: 6.5)
                        Text("\(inputMethodModel.statusTitle) · 已切换 \(inputMethodModel.switchCount.formatted()) 次")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    inputMethodModel.applyRuleNow()
                } label: {
                    Label("立即校正", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.borderedProminent)
                .tint(BinDrivePalette.mutedIndigo)
                .controlSize(.small)
                Toggle("启用输入法切换", isOn: $inputMethodModel.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            // 紧凑三栏状态条
            HStack(spacing: 8) {
                compactMetricTile("当前应用", inputMethodModel.currentApplicationName)
                compactMetricTile("当前输入法", inputMethodModel.currentInputSourceName)
                compactMetricTile("规则目标", inputMethodModel.targetInputSourceName)
            }

            if let error = inputMethodModel.lastError, !error.isEmpty {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
            }

            if inputMethodModel.perDocumentInputSourceEnabled {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("系统正在按文稿记忆输入法")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text("关闭该设置后 Finder 重命名等场景更稳定。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("键盘设置") { inputMethodModel.openKeyboardSettings() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .lightModernCard(cornerRadius: 10, tint: .orange)
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("默认输入法").font(.caption.weight(.semibold))
                    Text("未列入英文例外的应用均自动切换至此")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    ForEach(inputMethodModel.selectableInputSources()) { source in
                        Button {
                            inputMethodModel.setDefaultSource(source.id)
                        } label: {
                            if source.id == inputMethodModel.defaultSourceID {
                                Label(source.name, systemImage: "checkmark")
                            } else {
                                Text(source.name)
                            }
                        }
                    }
                } label: {
                    Text(inputMethodModel.defaultSourceName)
                        .font(.caption.weight(.medium))
                }
                .menuStyle(.borderedButton)
                .menuIndicator(.visible)
                .controlSize(.small)
                .fixedSize()
                .help("选择默认输入法")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .lightModernCard(cornerRadius: 11)

            // 英文例外卡：撑满剩余高度，内部可滚
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("英文例外（\(inputMethodModel.englishBundleIDs.count)）")
                            .font(.caption.weight(.semibold))
                        Text("切换至以下应用自动切到英文；其他使用 \(inputMethodModel.defaultSourceName)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        inputMethodModel.addEnglishApplications()
                    } label: {
                        Label("添加应用", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("添加英文应用")
                }

                if inputMethodModel.englishBundleIDs.isEmpty {
                    Text("暂无例外，所有应用都使用 \(inputMethodModel.defaultSourceName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.vertical) {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 7) {
                            ForEach(inputMethodModel.englishBundleIDs, id: \.self) { identifier in
                                HStack(spacing: 6) {
                                    Text("ABC")
                                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                    Text(inputMethodModel.applicationDisplayName(for: identifier))
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 4)
                                    Button {
                                        inputMethodModel.removeEnglishApplication(identifier)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("移除英文例外")
                                    .accessibilityLabel("移除 " + inputMethodModel.applicationDisplayName(for: identifier))
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .lightModernPill(cornerRadius: 8)
                            }
                        }
                    }
                    .scrollIndicators(.automatic)
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .lightModernCard(cornerRadius: 11)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - 滚动优化页签

    private var scrollOptimizationPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                LightModernHeaderIcon(systemName: "computermouse.fill", tint: BinDrivePalette.dustyTeal)
                VStack(alignment: .leading, spacing: 2) {
                    Text("滚动优化").font(.system(size: 14, weight: .semibold))
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color(nsColor: scrollOptimizationModel.statusColor))
                            .frame(width: 6.5, height: 6.5)
                        Text(scrollOptimizationModel.statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Toggle("启用滚动优化", isOn: $scrollOptimizationModel.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            if scrollOptimizationModel.isMosRunning {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Mos 正在运行，同时启用会叠加滚轮方向和速度。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    #if !APP_STORE
                    Button("退出 Mos 并启用") { scrollOptimizationModel.stopMosAndEnable() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    #endif
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .lightModernCard(cornerRadius: 10, tint: .orange)
            }

            if !scrollOptimizationModel.isAccessibilityTrusted {
                HStack(spacing: 8) {
                    Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                    Text("需要辅助功能权限来重写鼠标滚轮事件。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("请求权限") { scrollOptimizationModel.requestAccessibility() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    Button("系统设置") { scrollOptimizationModel.openAccessibilitySettings() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .lightModernCard(cornerRadius: 10, tint: .orange)
            }

            if let error = scrollOptimizationModel.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            // 开关 + 3 档预设 + 滑块微调卡
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 12) {
                    Toggle("反向滚轮", isOn: $scrollOptimizationModel.reverseEnabled)
                        .toggleStyle(.checkbox)
                    Toggle("平滑滚动", isOn: $scrollOptimizationModel.smoothEnabled)
                        .toggleStyle(.checkbox)
                    Spacer()
                    HStack(spacing: 2) {
                        ForEach(ScrollPreset.allCases) { preset in
                            let active = preset.matches(
                                speed: scrollOptimizationModel.speed,
                                step: scrollOptimizationModel.step,
                                duration: scrollOptimizationModel.duration
                            )
                            Button {
                                let values = preset.values
                                scrollOptimizationModel.speed = values.speed
                                scrollOptimizationModel.step = values.step
                                scrollOptimizationModel.duration = values.duration
                            } label: {
                                Text(preset.rawValue)
                                    .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                                    .foregroundStyle(active ? BinDrivePalette.dustyTeal : Color.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        active ? BinDrivePalette.dustyTeal.opacity(0.13) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                                    .overlay {
                                        if active {
                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                .strokeBorder(BinDrivePalette.dustyTeal.opacity(0.28), lineWidth: 0.5)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2)
                    .lightModernPill(cornerRadius: 7)
                }

                Divider().opacity(0.6)

                scrollParameter(
                    title: "滚动速度",
                    value: $scrollOptimizationModel.speed,
                    range: 0.5...6,
                    format: String(format: "%.2f", scrollOptimizationModel.speed)
                )
                scrollParameter(
                    title: "单次步长",
                    value: $scrollOptimizationModel.step,
                    range: 8...100,
                    format: "\(Int(scrollOptimizationModel.step.rounded())) px"
                )
                scrollParameter(
                    title: "平滑时长",
                    value: $scrollOptimizationModel.duration,
                    range: 0.2...5,
                    format: String(format: "%.1f", scrollOptimizationModel.duration)
                )
            }
            .font(.caption)
            .padding(11)
            .lightModernCard(cornerRadius: 11)

            // 按应用例外卡：撑满剩余高度，列对齐
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("按应用例外").font(.caption.weight(.semibold))
                        #if APP_STORE
                        Text("触控板始终使用系统行为")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        #else
                        Text("已兼容 Mos 例外，触控板始终保持系统原生行为")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        #endif
                    }
                    Spacer()
                    Button { scrollOptimizationModel.addApplications() } label: {
                        Label("添加应用", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if scrollOptimizationModel.applicationRules.isEmpty {
                    Text("暂无单独设置的应用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.vertical) {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(scrollOptimizationModel.applicationRules.enumerated()), id: \.element.id) { index, rule in
                                if index > 0 { Divider().opacity(0.45) }
                                HStack(spacing: 12) {
                                    Text(rule.displayName)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .help(rule.executablePath)
                                    Toggle("反向", isOn: Binding(
                                        get: { rule.reverse },
                                        set: { scrollOptimizationModel.setReverse($0, for: rule) }
                                    ))
                                    .frame(width: 56, alignment: .leading)
                                    .accessibilityLabel(rule.displayName + "反向滚动")
                                    Toggle("平滑", isOn: Binding(
                                        get: { rule.smooth },
                                        set: { scrollOptimizationModel.setSmooth($0, for: rule) }
                                    ))
                                    .frame(width: 56, alignment: .leading)
                                    .accessibilityLabel(rule.displayName + "平滑滚动")
                                    Button { scrollOptimizationModel.removeRule(rule) } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("移除 " + rule.displayName)
                                    .accessibilityLabel("移除 " + rule.displayName)
                                }
                                .toggleStyle(.checkbox)
                                .font(.caption2)
                                .padding(.vertical, 5)
                            }
                        }
                    }
                    .scrollIndicators(.automatic)
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .lightModernCard(cornerRadius: 11)

            Text("只处理物理鼠标滚轮；关闭开关后立即恢复系统原始滚动行为。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - 时间机器页签

    private var timeMachinePage: some View {
        #if APP_STORE
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                LightModernHeaderIcon(systemName: "externaldrive.badge.timemachine", tint: .purple)
                VStack(alignment: .leading, spacing: 2) {
                    Text("时间机器").font(.system(size: 14, weight: .semibold))
                    Text("商店版需在系统中查看与控制备份")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            Text("此版本无法在商店沙盒中读取备份状态或控制备份。请在系统的时间机器中查看历史、选择备份磁盘并开始备份。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lightModernCard(cornerRadius: 11)
            HStack {
                Button("打开时间机器") { timeMachineModel.openTimeMachine() }
                    .buttonStyle(.borderedProminent)
                Button("系统设置") { timeMachineModel.openSettings() }
                    .buttonStyle(.bordered)
            }
            .controlSize(.small)
            Spacer()
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        #else
        VStack(alignment: .leading, spacing: 10) {
            // 统一 40×40 页头 + 主操作上提至右上角
            HStack(spacing: 10) {
                LightModernHeaderIcon(systemName: "externaldrive.badge.timemachine", tint: BinDrivePalette.sage)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("时间机器").font(.system(size: 14, weight: .semibold))
                        Circle()
                            .fill(timeMachineStatusColor)
                            .frame(width: 6.5, height: 6.5)
                    }
                    Text(timeMachineHeaderSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                if timeMachineModel.status.isRunning {
                    Button {
                        Task { await timeMachineModel.stopBackup() }
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(timeMachineModel.isPerformingAction)
                } else {
                    Button {
                        Task { await timeMachineModel.startBackup() }
                    } label: {
                        Label("立即备份", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BinDrivePalette.sage)
                    .controlSize(.small)
                    .disabled(!timeMachineModel.canStartBackup)
                }
                HeaderIconButton(
                    systemName: "arrow.clockwise",
                    help: "刷新时间机器状态",
                    accessibilityLabel: "刷新时间机器状态",
                    disabled: timeMachineModel.isRefreshing
                ) {
                    Task { await timeMachineModel.refresh(forceHistory: true) }
                }
            }

            if timeMachineModel.status.isRunning {
                timeMachineRunningProgress
            }

            // 3 列紧凑磁盘与配置摘要
            HStack(spacing: 8) {
                timeMachineDestinationTile
                compactMetricTile(
                    "可用容量",
                    timeMachineModel.preferences.bytesAvailable.map(formatBytes) ?? "—"
                )
                compactMetricTile(
                    "类型与加密",
                    timeMachineDestinationKind + (timeMachineModel.preferences.encrypted ? " · 已加密" : "")
                )
            }

            if let destination = timeMachineModel.destination,
               destination.kind == "Local", !timeMachineModel.destinationConnected {
                Label("请连接备份磁盘“\(destination.name)”后再开始备份。", systemImage: "externaldrive.badge.exclamationmark")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lightModernCard(cornerRadius: 10, tint: .orange)
            }

            if let error = timeMachineModel.lastError, !error.isEmpty {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            // 历史备份卡：自动撑满剩余高度，内部可滚
            timeMachineHistory
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            // 轻量底部辅助行
            HStack(spacing: 8) {
                Text("计划、排除项与加密由 macOS 管理")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer()
                Button("进入时间机器") { timeMachineModel.openTimeMachine() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("系统设置") { timeMachineModel.openSettings() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        #endif
    }

    private func compactMetricTile(_ title: String, _ value: String, accent: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(accent ?? .primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .lightModernCard(cornerRadius: 10)
        .help(title + "：" + value)
    }

    #if !APP_STORE
    private var timeMachineHeaderSubtitle: String {
        if timeMachineModel.status.isRunning { return timeMachinePhaseTitle }
        guard timeMachineModel.destination != nil else { return "尚未设置备份磁盘" }
        let conn = timeMachineModel.destinationConnected ? "备份磁盘已连接" : "备份磁盘未连接"
        let auto = timeMachineModel.preferences.automaticBackups ? "自动备份已开启" : "自动备份已关闭"
        return "\(conn) · \(auto)"
    }

    private var timeMachineDestinationTile: some View {
        Button {
            timeMachineModel.openSettings()
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text("备份磁盘")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    Text(timeMachineModel.destination?.name ?? "选择备份磁盘")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .lightModernCard(cornerRadius: 10)
        }
        .buttonStyle(.plain)
        .help("在系统设置中选择或更换时间机器备份磁盘")
    }

    private var timeMachineRunningProgress: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Label(timeMachinePhaseTitle, systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text(timeMachineProgressMessage)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
            }
            if let progress = timeMachineModel.status.progress {
                ProgressView(value: progress)
            } else {
                ProgressView().controlSize(.small)
            }
            HStack(spacing: 12) {
                Text("已复制 \(timeMachineCopiedBytes) · \(timeMachineCopiedFiles) 项")
                    .lineLimit(1)
                Spacer()
                Text("\(timeMachineTransferRate) · \(timeMachineRemainingTime)")
                    .lineLimit(1)
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            if let scope = timeMachineSourceScope {
                Text(scope)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .help("这是 Time Machine 扫描的源数据范围，不是本次待复制量。")
            }
        }
        .padding(10)
        .lightModernCard(cornerRadius: 10)
    }

    private var timeMachineStatusColor: Color {
        if timeMachineModel.status.isRunning { return BinDrivePalette.slateBlue }
        if timeMachineModel.destinationConnected { return BinDrivePalette.sage }
        return BinDrivePalette.warmOchre
    }

    private var timeMachineDestinationKind: String {
        switch timeMachineModel.destination?.kind {
        case "Local": "本地磁盘"
        case "Network": "网络磁盘"
        case let value?: value
        case nil: "—"
        }
    }

    private var timeMachineHistory: some View {
        let shownBackups = timeMachineHistoryExpanded
            ? timeMachineModel.backups
            : Array(timeMachineModel.backups.prefix(6))
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("历史备份").font(.caption.weight(.semibold))
                if !timeMachineModel.backups.isEmpty {
                    Text("共 \(timeMachineModel.backups.count) 份")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if timeMachineModel.backups.count > 6 {
                    Button(timeMachineHistoryExpanded ? "收起" : "展开全部") {
                        timeMachineHistoryExpanded.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                }
            }
            if timeMachineModel.historyRequiresFullDiskAccess {
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("需要完全磁盘访问权限")
                            .font(.caption.weight(.medium))
                        Text("用于读取 macOS 保存的完整备份历史。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("授予访问权限") {
                        timeMachineModel.openFullDiskAccessSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .frame(maxHeight: .infinity)
            } else if timeMachineModel.backups.isEmpty {
                Label(timeMachineModel.historyError ?? "暂无历史备份", systemImage: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                        alignment: .leading,
                        spacing: 7
                    ) {
                        ForEach(Array(shownBackups.enumerated()), id: \.element.id) { index, backup in
                            HStack(spacing: 6) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(TimeMachineDisplay.backupDate(backup.date))
                                    .font(.caption2.monospacedDigit())
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                Spacer(minLength: 2)
                                if index == 0 {
                                    Text("最新")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .lightModernPill(cornerRadius: 8)
                            .help(backup.path)
                        }
                    }
                }
                .scrollIndicators(.automatic)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(11)
        .lightModernCard(cornerRadius: 11)
    }

    private var timeMachineProgressMessage: String {
        if let progress = timeMachineModel.status.progress {
            return progress.formatted(.percent.precision(.fractionLength(1)))
        }
        return "正在计算"
    }

    private var timeMachinePhaseTitle: String {
        switch timeMachineModel.status.phase {
        case "Starting": "正在启动备份"
        case "MountingBackupVol": "正在连接备份磁盘"
        case "PreparingSourceVolumes", "Preparing": "正在准备数据"
        case "FindingChanges": "正在扫描变更"
        case "Copying": "正在复制文件"
        case "CreatingSnapshot": "正在创建快照"
        case "Finishing": "正在完成备份"
        case "ThinningPreBackup", "ThinningPostBackup": "正在整理旧备份"
        case let phase?: phase
        case nil: "正在备份"
        }
    }

    private var timeMachineCopiedBytes: String {
        guard let copied = timeMachineModel.status.bytesCopied else { return "统计中" }
        return formatBytes(copied)
    }

    private var timeMachineCopiedFiles: String {
        guard let copied = timeMachineModel.status.filesCopied else { return "—" }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: copied)) ?? "\(copied)"
    }

    private var timeMachineSourceScope: String? {
        let bytes = timeMachineModel.status.totalBytes.flatMap { $0 > 0 ? formatBytes($0) : nil }
        let files = timeMachineModel.status.totalFiles.flatMap { value -> String? in
            guard value > 0 else { return nil }
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            return (formatter.string(from: NSNumber(value: value)) ?? "\(value)") + " 项"
        }
        guard bytes != nil || files != nil else { return nil }
        return "源扫描范围：" + [bytes, files].compactMap { $0 }.joined(separator: " · ")
    }

    private var timeMachineTransferRate: String {
        guard let rate = timeMachineModel.progressEstimate.bytesPerSecond else { return "计算中" }
        return ByteCountFormatter.string(fromByteCount: Int64(rate), countStyle: .file) + "/s"
    }

    private var timeMachineRemainingTime: String {
        guard let seconds = timeMachineModel.status.systemRemainingSeconds
            ?? timeMachineModel.progressEstimate.remainingSeconds else { return "计算中" }
        return formatTimeMachineDuration(seconds)
    }

    private func formatTimeMachineDuration(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded()))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours > 0 { return "约 \(hours) 小时 \(minutes) 分钟" }
        if minutes > 0 { return "约 \(minutes) 分钟" }
        return "少于 1 分钟"
    }
    #endif

    // MARK: - 公共底栏

    private var appVersionBadge: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? "v\(version)" : "v\(version) (\(build))"
    }

    private var footer: some View {
        HStack(spacing: 10) {
            #if APP_STORE
            Label("App Store", systemImage: "bag")
                .font(.caption2)
                .foregroundStyle(.secondary)
            #else
            Button { UpdateCheckingModel.shared.checkForUpdatesNow() } label: {
                Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("检查是否有新版本（官网分发，Sparkle 每日自动检查）")
            #endif

            Button { NSWorkspace.shared.open(URL(string: "https://github.com/w3345137/BinDrive/#help")!) } label: {
                Label("帮助", systemImage: "questionmark.circle")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            #if APP_STORE
            .help("使用帮助（官网）")
            #else
            .help("使用帮助与智能体调试接口说明（官网）")
            #endif

            Button { showLicense = true } label: {
                if licenseModel.hasAccess {
                    Text(appVersionBadge)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                } else {
                    Label(licenseModel.compactLabel, systemImage: "key")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            .buttonStyle(.plain)
            #if APP_STORE
            .help("查看 App Store 购买与版本信息")
            #else
            .help("查看授权状态与版本信息")
            #endif

            Spacer()

            Button { model.quit() } label: {
                Label("退出 BinDrive", systemImage: "power")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .keyboardShortcut("q")
            .help("退出 BinDrive")
        }
    }

    // MARK: - 开发者诊断页

    private var developerPage: some View {
        VStack(spacing: 0) {
            HStack {
                Button { showingDeveloper = false } label: {
                    Label("返回", systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                Spacer()
                Text("开发者").font(.headline)
                Spacer()
                Color.clear.frame(width: 44)
            }
            .padding(14)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                status("File Provider 签名", model.developerSigningReady)
                status("长期分发签名", model.stableDistributionSigningReady)
                status("NAS 同步域", model.nasDomainEnabled)
                status("全量云端占位基线", model.cloudOnlyBaselineReady)
                metric("NAS 根目录", "\(model.nasRootItemCount.formatted()) 项")
                metric("公网链路", model.tailscaleConnectionMessage)
                metric("覆盖恢复副本", model.recoveryCopyMessage)
                if let path = model.preservedLegacyDataPath {
                    metric("已保全的旧域本地差异", path)
                }
                ForEach(model.telemetryErrors.keys.sorted(), id: \.self) { source in
                    Label("\(source)：\(model.telemetryErrors[source] ?? "")", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                Button("打开诊断目录") { model.openDiagnosticsFolder() }
            }
            .padding(14)
        }
    }

    // MARK: - 通用辅助函数

    private func scrollParameter(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        format: String
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .leading)
            Slider(value: value, in: range).accessibilityLabel(title)
            Text(format)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)
        }
    }

    private func status(_ title: String, _ ready: Bool) -> some View {
        Label(title, systemImage: ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .foregroundStyle(ready ? .green : .orange)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.caption)
    }

    private var activeActivities: [RecentActivity] {
        model.dashboardActivities.filter { $0.status == .active }
    }

    private var issueActivities: [RecentActivity] {
        model.visibleDashboardActivities.filter(\.isIssue)
    }

    private var hasClearableActivities: Bool {
        model.dashboardActivities.contains { $0.status != .active }
    }

    private var visibleActivities: [RecentActivity] {
        model.visibleDashboardActivities
    }

    private var filteredVisibleActivities: [RecentActivity] {
        switch activityFilter {
        case .all:
            visibleActivities
        case .issues:
            visibleActivities.filter { $0.isIssue || $0.status == .active }
        }
    }

    private func compactActivityDirectory(_ activity: RecentActivity) -> String {
        let parts = activity.relativePath.split(separator: "/").dropLast()
        guard !parts.isEmpty else { return "根目录" }
        return parts.suffix(2).joined(separator: " / ")
    }

    private func meaningfulSourceBadge(_ activity: RecentActivity) -> String? {
        guard case let .transfer(item) = activity, item.direction == .download else { return nil }
        let label = item.requestSource.label
        if label.isEmpty || label == "来源未记录" { return nil }
        return label
    }

    private func activitySymbol(_ activity: RecentActivity) -> String {
        if activity.isHeldForReview { return "pause.circle.fill" }
        if activity.isWaitingForRetry { return "clock.arrow.circlepath" }
        if activity.status == .failed { return "exclamationmark.circle.fill" }
        if activity.status == .completed { return "checkmark.circle.fill" }
        switch activity {
        case let .transfer(item):
            if item.totalBytes > 0, item.transferredBytes >= item.totalBytes { return "checkmark.shield" }
            return item.direction == .download ? "arrow.down.circle.fill" : "arrow.up.circle.fill"
        case let .namespace(item):
            switch item.kind {
            case .rename: return "pencil.circle.fill"
            case .move: return "folder.circle.fill"
            case .delete: return "trash.circle.fill"
            case .releaseSpace: return "internaldrive"
            }
        }
    }

    private func activityColor(_ activity: RecentActivity) -> Color {
        if activity.isHeldForReview { return BinDrivePalette.warmOchre }
        if activity.isWaitingForRetry { return BinDrivePalette.warmOchre }
        if activity.status == .failed { return BinDrivePalette.mutedRose }
        if activity.status == .completed { return BinDrivePalette.sage.opacity(0.85) }
        switch activity {
        case .transfer: return BinDrivePalette.slateBlue
        case .namespace: return BinDrivePalette.dustyTeal
        }
    }

    private func compactActivityStatus(_ activity: RecentActivity) -> String {
        if activity.isHeldForReview { return "待核对" }
        if activity.isWaitingForRetry { return "等待重试" }
        switch activity {
        case let .transfer(item):
            let dir = item.direction == .download ? "下载" : "上传"
            switch item.status {
            case .active:
                guard item.totalBytes > 0 else { return "\(dir)中" }
                if item.transferredBytes >= item.totalBytes {
                    return item.direction == .download ? "校验中" : "确认中"
                }
                return "\(max(0, min(99, Int(Double(item.transferredBytes) / Double(item.totalBytes) * 100))))%"
            case .cancelled:
                return "\(dir)已取消"
            case .completed:
                return "\(dir) \(shortTime(item.updatedAt))"
            case .failed:
                return item.direction == .download && item.requestSource == .system
                    ? "后台读取失败" : "\(dir)失败"
            }
        case let .namespace(item):
            let action: String = switch item.kind {
            case .rename: "重命名"
            case .move: "移动"
            case .delete: "删除"
            case .releaseSpace: "释放"
            }
            switch item.status {
            case .active:
                if item.kind == .releaseSpace {
                    return item.releaseProgress?.statusText ?? "准备释放"
                }
                return "\(action)中"
            case .cancelled:
                if item.errorMessage == "同名冲突已处理，已保留副本" { return "已保留副本" }
                return "\(action)已取消"
            case .completed:
                return "\(action) \(shortTime(item.updatedAt))"
            case .failed:
                if item.kind == .releaseSpace {
                    if item.errorMessage == "已改为下载到本地" { return "已取消释放" }
                    return item.releaseProgress?.statusText ?? "释放失败"
                }
                return "\(action)失败"
            }
        }
    }

    private func shortTime(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if Calendar.current.isDateInYesterday(date) {
            return "昨天"
        }
        return date.formatted(.dateTime.month(.defaultDigits).day(.defaultDigits))
    }

    private func revealInFinder(_ activity: RecentActivity) {
        switch activity {
        case let .transfer(item): model.revealTransferInFinder(item)
        case let .namespace(item): model.revealNamespaceActivityInFinder(item)
        }
    }

    private func activityHelp(_ activity: RecentActivity) -> String {
        switch activity {
        case let .transfer(item):
            let source = (item.direction == .download && item.requestSource.label != "来源未记录")
                ? "\n来源：\(item.requestSource.label)" : ""
            return item.relativePath + source + (item.errorMessage.map { "\n" + $0 } ?? "")
        case let .namespace(item):
            if (item.kind == .rename || item.kind == .move), let previousPath = item.previousPath {
                return previousPath + " → " + item.relativePath + (item.errorMessage.map { "\n" + $0 } ?? "")
            }
            let details = item.releaseIssues.map(\.helpText)
            return ([item.relativePath] + (item.errorMessage.map { [$0] } ?? []) + details).joined(separator: "\n")
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        bytes > 0
            ? ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            : "0 KB"
    }

    private func formatCapacity(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 KB" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - 高密度单行活动条目（仅异常项展开第二行原因与定位）

private struct ActivityRowView: View {
    let activity: NASDashboardActivity
    let symbol: String
    let color: Color
    let directory: String
    let statusText: String
    let sourceBadge: String?
    let helpText: String
    let onTap: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Image(systemName: symbol)
                        .font(.system(size: 12))
                        .foregroundStyle(color)
                        .frame(width: 14)
                    Text(URL(fileURLWithPath: activity.relativePath).lastPathComponent)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let sourceBadge {
                        Text(sourceBadge)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .fixedSize()
                    }
                    Text(directory)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .frame(width: 96, alignment: .trailing)
                    Text(statusText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(activity.isIssue ? color : (activity.status == .active ? BinDrivePalette.slateBlue : Color.secondary))
                        .fontWeight(activity.isIssue || activity.status == .active ? .medium : .regular)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(width: 78, alignment: .trailing)
                }

                if activity.isIssue, let reason = activity.conciseErrorMessage {
                    HStack(spacing: 6) {
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(activity.status == .failed && !activity.isWaitingForRetry && !activity.isHeldForReview ? BinDrivePalette.mutedRose : BinDrivePalette.warmOchre)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text("定位 ↗")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(BinDrivePalette.slateBlue)
                    }
                    .padding(.leading, 21)
                }
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 5)
            .background(
                hovering ? Color.primary.opacity(0.05) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(helpText)
        .accessibilityLabel(activity.relativePath)
        .accessibilityValue(statusText)
    }
}
