import AppKit
import SwiftUI

private struct StripIconFramesKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

private struct StripRowFramesKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: [MenuBarIconMode: CGRect] = [:]

    static func reduce(value: inout [MenuBarIconMode: CGRect], nextValue: () -> [MenuBarIconMode: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// 右键命中用引用类型保存实时框架与图标查询，避免本地事件监听闭包捕获过期状态。
private final class StripHitTargets {
    var frames: [String: CGRect] = [:]
    var iconForID: (String) -> ManagedMenuBarIcon? = { _ in nil }
}

/// 首页顶部两条：始终显示 / 隐藏显示。
/// 图标可拖动排序、拖到另一条改分类；隐藏图标左键展开镜像菜单，右键展开右键菜单镜像。
/// 拖动时原位让出、浮起图标跟随指针，松手弹回归位。
struct MenuBarStripView: View {
    let model: MenuBarIconHidingModel
    @Binding var isDragging: Bool

    @State private var iconFrames: [String: CGRect] = [:]
    @State private var rowFrames: [MenuBarIconMode: CGRect] = [:]
    @State private var stripOrigin: CGPoint = .zero
    @State private var draggingID: String?
    @State private var draggingOrigin: MenuBarIconMode = .visible
    @State private var draggingOriginIndex: Int = 0
    @State private var dragPoint: CGPoint = .zero
    @State private var dropTarget: (zone: MenuBarIconMode, index: Int)?
    @State private var dragBeganAt: Date = .distantPast
    @State private var hitTargets = StripHitTargets()
    @State private var rightClickMonitor: Any?

    private let dragSpring = Animation.spring(response: 0.26, dampingFraction: 0.8)

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "menubar.rectangle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(BinDrivePalette.slateBlue)
                    .frame(width: 20, height: 20)
                    .background(BinDrivePalette.slateBlue.opacity(0.11), in: RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                Text("菜单栏")
                    .font(.caption.weight(.semibold))
                Text("拖动排序 · 拖到另一条改分类 · 左键/右键展开菜单")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    model.refresh()
                    Task { await model.reconcileLayout() }
                } label: {
                    Image(systemName: "arrow.clockwise").font(.caption2)
                }
                .buttonStyle(.plain)
                .help("重新读取菜单栏图标")
            }
            .padding(.horizontal, 2)

            if let error = model.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .padding(.horizontal, 2)
            }

            if let health = model.layoutHealth,
               !health.policySatisfied || model.hasVisibleOrderMismatch {
                let failedNames = model.autoRecoveryFailedIconNames
                if model.updatingIconID != nil {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text("正在自动对齐菜单栏位置…")
                    }
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 2)
                } else if !failedNames.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        let names = failedNames.prefix(2).joined(separator: "、")
                        Text("\(names) 自动归位未成功")
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Button("重试") {
                            model.arrangeMisplacedIcons()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 2)
                }
            }

            if !model.isAccessibilityTrusted {
                HStack(spacing: 8) {
                    Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                    Text("收纳需要辅助功能权限")
                        .font(.caption)
                    Spacer()
                    Button("请求权限") { model.requestAccessibility() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                .padding(8)
                .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
            } else {
                row(.visible)
                row(.drawer)
                menuPanel
            }
        }
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { stripOrigin = geometry.frame(in: .global).origin }
                    .onChange(of: geometry.frame(in: .global)) { _, frame in
                        stripOrigin = frame.origin
                    }
            }
        }
        .overlay(alignment: .topLeading) { dragGhost }
        .simultaneousGesture(stripDragGesture)
        .onPreferenceChange(StripIconFramesKey.self) { frames in
            if frames != iconFrames { iconFrames = frames }
            hitTargets.frames = frames
        }
        .onPreferenceChange(StripRowFramesKey.self) { frames in
            if frames != rowFrames { rowFrames = frames }
        }
        .onAppear {
            hitTargets.iconForID = { [model] id in
                model.icons.first { $0.id == id }
            }
            installRightClickMonitor()
        }
        .onDisappear {
            removeRightClickMonitor()
            isDragging = false
        }
    }

    // MARK: - 浮动图标

    @ViewBuilder
    private var dragGhost: some View {
        if let iconID = draggingID,
           let icon = model.icons.first(where: { $0.id == iconID }) {
            Image(nsImage: model.applicationIcon(for: icon))
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
                .padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(.white.opacity(0.35), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.3), radius: 9, y: 5)
                .scaleEffect(1.12)
                .position(x: dragPoint.x - stripOrigin.x, y: dragPoint.y - stripOrigin.y)
                .allowsHitTesting(false)
                .transition(.scale(scale: 0.55).combined(with: .opacity))
                .zIndex(10)
        }
    }

    // MARK: - 右键

    private func installRightClickMonitor() {
        guard rightClickMonitor == nil else { return }
        rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown]) { event in
            guard let window = event.window, let content = window.contentView else { return event }
            let point = content.convert(event.locationInWindow, from: nil)
            guard let hitID = hitTargets.frames.first(where: { $0.value.contains(point) })?.key,
                  let icon = hitTargets.iconForID(hitID) else { return event }
            model.toggleMirroredMenu(for: icon, button: .secondary)
            return nil
        }
    }

    private func removeRightClickMonitor() {
        if let rightClickMonitor {
            NSEvent.removeMonitor(rightClickMonitor)
        }
        rightClickMonitor = nil
    }

    // MARK: - 单条

    private func row(_ mode: MenuBarIconMode) -> some View {
        let all = model.icons(in: mode)
        let manageable = all.filter { !MenuBarLayoutHealth.isFixedSystemItem(id: $0.id) }
        let list = manageable.filter { $0.id != draggingID }
        let total = manageable.count
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(mode.title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("\(total)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 2)
                if mode == .drawer, model.updatingIconID != nil {
                    ProgressView().controlSize(.mini)
                }
            }

            if list.isEmpty && total == 0 {
                Text(mode == .visible ? "把图标拖到这里常驻菜单栏" : "把图标拖到这里收纳")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 30, maximum: 30), spacing: 4)],
                          alignment: .leading, spacing: 4) {
                    ForEach(list) { icon in
                        cell(icon, mode: mode, index: all.firstIndex { $0.id == icon.id } ?? 0)
                    }
                    trailingGap(for: mode, after: list.last.flatMap { last in all.firstIndex { $0.id == last.id } } ?? -1)
                }
                .animation(dragSpring, value: draggingID)
                .animation(.easeOut(duration: 0.12), value: dropTarget?.index)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .lightModernCard(cornerRadius: 10)
        .overlay {
            if dropTarget?.zone == mode, draggingID != nil {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.accentColor.opacity(0.55), lineWidth: 1.5)
            }
        }
        .background {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: StripRowFramesKey.self,
                    value: [mode: geometry.frame(in: .global)]
                )
            }
        }
        .animation(.easeOut(duration: 0.15), value: dropTarget?.zone)
    }

    @ViewBuilder
    private func trailingGap(for mode: MenuBarIconMode, after lastRenderedIndex: Int) -> some View {
        // 最后一个画出来的图标之后的所有落点共用行尾提示：其后可能还有不渲染的系统固定项
        // 或被拖项自己，按“等于总数”判断会让这些落点没有任何提示。
        if dropTarget?.zone == mode, let index = dropTarget?.index, index > lastRenderedIndex, draggingID != nil {
            Capsule()
                .fill(Color.accentColor)
                .frame(width: 2.5, height: 22)
                .frame(width: 8, height: 30)
                .transition(.opacity)
        }
    }

    private func cell(_ icon: ManagedMenuBarIcon, mode: MenuBarIconMode, index: Int) -> some View {
        let showsGap = dropTarget?.zone == mode && dropTarget?.index == index && draggingID != nil
        return Image(nsImage: model.applicationIcon(for: icon))
            .resizable()
            .scaledToFit()
            .frame(width: 18, height: 18)
            .frame(width: 28, height: 28)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(alignment: .leading) {
                if showsGap {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 2.5, height: 22)
                        .offset(x: -3)
                }
            }
            .overlay(alignment: .topTrailing) {
                if needsRecovery(icon) {
                    Circle()
                        .fill(.orange)
                        .frame(width: 5, height: 5)
                        .offset(x: -1, y: 1)
                        .help("位置待恢复")
                }
            }
            .contentShape(Rectangle())
            .help(icon.itemName + (mode == .visible ? "（已显示在菜单栏）" : "（左键展开菜单，右键展开右键菜单）"))
            .onTapGesture {
                guard draggingID == nil, Date().timeIntervalSince(dragBeganAt) > 0.25 else { return }
                guard mode == .drawer else { return }
                model.toggleMirroredMenu(for: icon)
            }
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: StripIconFramesKey.self,
                        value: [icon.id: geometry.frame(in: .global)]
                    )
                }
            }
    }

    private func needsRecovery(_ icon: ManagedMenuBarIcon) -> Bool {
        guard let health = model.layoutHealth else { return model.moveFailedIconIDs.contains(icon.id) }
        return model.moveFailedIconIDs.contains(icon.id)
            || health.misplacedVisibleIDs.contains(icon.id)
            || health.exposedHiddenIDs.contains(icon.id)
    }

    // MARK: - 拖动

    private var stripDragGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { value in
                if draggingID == nil {
                    // 两行上下排列，跨行改分类基本是竖向拖动；不能要求先横向移动才算拖动，
                    // 否则直着往下拖的手势永远不会开始。
                    guard let hitID = iconFrames.first(where: { $0.value.contains(value.startLocation) })?.key,
                          let icon = model.icons.first(where: { $0.id == hitID }) else { return }
                    let originIndex = model.icons(in: icon.mode).firstIndex { $0.id == icon.id } ?? 0
                    withAnimation(dragSpring) {
                        draggingID = icon.id
                        draggingOrigin = icon.mode
                        draggingOriginIndex = originIndex
                    }
                    isDragging = true
                    dragBeganAt = Date()
                    dragPoint = value.location
                    dropTarget = (icon.mode, originIndex + 1)
                    return
                }
                dragPoint = value.location
                updateDropTarget(at: value.location)
            }
            .onEnded { _ in
                commitDrag()
            }
    }

    private func updateDropTarget(at point: CGPoint) {
        if let mode = rowFrames.first(where: { $0.value.contains(point) })?.key {
            dropTarget = (mode, fullGapIndex(gapIndex(in: mode, at: point), zone: mode))
            return
        }
        let fallback: MenuBarIconMode
        if let visible = rowFrames[.visible], point.y < visible.minY {
            fallback = .visible
        } else {
            fallback = .drawer
        }
        dropTarget = (fallback, fullGapIndex(gapIndex(in: fallback, at: point), zone: fallback))
    }

    /// 渲染列表里“已移除拖动项”的缺口，换算成完整分区的缺口下标。
    /// 缺口正好在原位时取被拖项的后一格：两者落点等价，但被拖项本身不渲染，
    /// 用它自己的下标会让原位没有任何落点提示。
    private func fullGapIndex(_ reduced: Int, zone: MenuBarIconMode) -> Int {
        guard zone == draggingOrigin, reduced >= draggingOriginIndex else { return reduced }
        return reduced + 1
    }

    /// 目标分区里“已移除拖动项”的插入缺口。
    private func gapIndex(in mode: MenuBarIconMode, at point: CGPoint) -> Int {
        let list = model.icons(in: mode).filter { $0.id != draggingID }
        for (index, icon) in list.enumerated() {
            guard let frame = iconFrames[icon.id] else { continue }
            if abs(point.y - frame.midY) > frame.height / 2 {
                if point.y < frame.midY { return index }
            } else if point.x < frame.midX {
                return index
            }
        }
        return list.count
    }

    private func commitDrag() {
        guard let iconID = draggingID else { return }
        guard let target = dropTarget else {
            withAnimation(dragSpring) { draggingID = nil }
            isDragging = false
            dragBeganAt = Date()
            return
        }
        withAnimation(dragSpring) {
            draggingID = nil
            dropTarget = nil
            dragBeganAt = Date()
            model.userReordered(iconID: iconID, toZone: target.zone, rawIndex: target.index)
        }
        isDragging = false
    }

    // MARK: - 页内菜单

    @ViewBuilder
    private var menuPanel: some View {
        if let iconID = model.expandedMenuIconID,
           let icon = model.icons.first(where: { $0.id == iconID }) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(nsImage: model.applicationIcon(for: icon))
                        .resizable().scaledToFit().frame(width: 15, height: 15)
                    Text(icon.itemName).font(.caption.weight(.semibold)).lineLimit(1)
                    Text(model.mirroredMenuButton == .primary ? "左键菜单" : "右键菜单")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if model.updatingIconID == icon.id {
                        ProgressView().controlSize(.mini)
                    }
                    Button { model.collapseMirroredMenu() } label: {
                        Image(systemName: "xmark").font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .help("收起菜单")
                }
                .padding(.horizontal, 2)

                if model.isLoadingMirroredMenu {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("读取菜单…").font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else if model.mirroredMenuItems.isEmpty {
                    HStack(spacing: 6) {
                        Text("没有读到菜单项").font(.caption2).foregroundStyle(.secondary)
                        Button("打开真实菜单") {
                            model.activate(icon, button: model.mirroredMenuButton)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.vertical, 4)
                } else {
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(model.mirroredMenuItems) { item in
                                StripMenuRow(item: item, depth: 0) { selected in
                                    model.performMirroredMenuItem(selected)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 240)
                }
            }
            .padding(8)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

private struct StripMenuRow: View {
    let item: MenuBarIconHidingModel.MirroredMenuItem
    let depth: Int
    let onSelect: (MenuBarIconHidingModel.MirroredMenuItem) -> Void

    var body: some View {
        if item.isSeparator {
            Divider().padding(.vertical, 2)
        } else {
            Button { onSelect(item) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.blue)
                        .opacity(item.isChecked ? 1 : 0)
                        .frame(width: 10)
                    Text(item.title)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if !item.children.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 3)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(item.isEnabled ? .primary : .secondary)
            .disabled(!item.isEnabled)
            .padding(.leading, CGFloat(depth) * 14)
            ForEach(item.children) { child in
                StripMenuRow(item: child, depth: depth + 1, onSelect: onSelect)
            }
        }
    }
}
