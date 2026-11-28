import AppKit
import SwiftUI

struct SearchWindowView: View {
    @Bindable var feature: SearchFeature
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 0) {
            searchColumn.frame(width: 720)
            if feature.clipboardEnabled {
                Divider()
                ClipboardColumnView(model: feature.clipboard).frame(width: 279)
            }
        }
        .frame(width: feature.clipboardEnabled ? 1000 : 720, height: 500)
        .ignoresSafeArea(.container, edges: .top)
        .onAppear { focused = true }
        .onExitCommand { feature.closePanel() }
    }

    private var searchColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(.secondary)
                TextField("搜索文件，或输入 in", text: Binding(
                    get: { feature.query }, set: { feature.setQuery($0) }
                ))
                .textFieldStyle(.plain).font(.title2).focused($focused)
                if feature.isSearching { ProgressView().controlSize(.small) }
                Text("⌘ Space").font(.caption.monospaced()).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 20).frame(height: 68)
            Divider()
            if feature.results.isEmpty {
                VStack(spacing: 7) {
                    Text(feature.message).foregroundStyle(.secondary)
                    searchHint.font(.caption).foregroundStyle(.tertiary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(feature.results) { result in
                    HStack(spacing: 12) {
                        resultIcon(result).frame(width: 28, height: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(result.title).lineLimit(1)
                            Text(result.subtitle).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        if let title = result.customItem?.actionTitle {
                            Button(title) { feature.performCustomAction(result) }
                                .buttonStyle(.borderedProminent).controlSize(.small).disabled(feature.customActionRunning)
                        } else if result.kind != .custom {
                            Button("打开") { feature.open(result) }.buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        if result.kind != .custom { feature.open(result) }
                    }
                }.listStyle(.inset)
            }
            Divider()
            HStack {
                Text(feature.message).lineLimit(1)
                Spacer()
                Text("NAS 未落盘文件目前仅搜索名称和路径")
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).frame(height: 34)
        }
    }

    private var searchHint: Text {
        #if APP_STORE
        Text("文件名：直接输入  ·  正文：in 关键词")
        #else
        Text("文件名：直接输入  ·  正文：in 关键词  ·  自定义：关键词加查询")
        #endif
    }

    @ViewBuilder private func resultIcon(_ result: LauncherResult) -> some View {
        if let url = result.url {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().scaledToFit()
        } else {
            Image(systemName: result.kind == .custom ? "text.magnifyingglass" : "externaldrive.connected.to.line.below")
                .font(.title3).foregroundStyle(.blue)
        }
    }
}

/// ⌘Space 小窗右栏：纯内存剪贴板历史，点击行复制回剪贴板，不关窗。
struct ClipboardColumnView: View {
    let model: ClipboardHistoryModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "doc.on.clipboard").foregroundStyle(.secondary)
                Text("剪贴板").font(.headline)
                Spacer()
                Text("\(model.items.count) / \(ClipboardHistoryModel.capacity)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                Button("清空") { model.clearHistory() }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .disabled(model.items.isEmpty)
            }
            .padding(.horizontal, 16).frame(height: 68)
            Divider()
            if model.items.isEmpty {
                VStack(spacing: 7) {
                    Text("暂无复制记录").foregroundStyle(.secondary)
                    Text("保留最近 20 条文本和图片\n重启后自动恢复")
                        .font(.caption).foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.items) { item in
                            ClipboardRow(
                                item: item,
                                justCopied: model.lastCopiedID == item.id
                            ) { model.copyBack(item) }
                            if item.id != model.items.last?.id {
                                Divider().padding(.leading, 38)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct ClipboardRow: View {
    let item: ClipboardHistoryModel.Item
    let justCopied: Bool
    let action: () -> Void
    @State private var hovering = false

    /// bundleID → 图标缓存：20 行反复渲染，不必每次问 NSWorkspace 要。
    private static let iconCache = NSCache<NSString, NSImage>()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                appIcon
                    .frame(width: 18, height: 18)
                contentLabel
                    .frame(maxWidth: .infinity, alignment: .leading)
                if justCopied {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else if hovering {
                    Image(systemName: "doc.on.doc").foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(hovering ? Color.primary.opacity(0.06) : .clear)
        .onHover { hovering = $0 }
        .help("点击复制回剪贴板")
    }

    /// 来源 App 图标；取不到（旧条目/已卸载）退回内容类型图标。
    @ViewBuilder private var appIcon: some View {
        if let bundleID = item.sourceAppBundleID, let icon = Self.icon(for: bundleID) {
            Image(nsImage: icon).resizable().scaledToFit()
        } else {
            switch item.content {
            case .text:
                Image(systemName: "text.alignleft").foregroundStyle(.secondary)
            case .image:
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
    }

    private static func icon(for bundleID: String) -> NSImage? {
        if let cached = iconCache.object(forKey: bundleID as NSString) { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        iconCache.setObject(icon, forKey: bundleID as NSString)
        return icon
    }

    @ViewBuilder private var contentLabel: some View {
        switch item.content {
        case .text(let string):
            Text(Self.oneLine(string))
                .font(.callout).lineLimit(1).truncationMode(.tail)
        case .image(let data, _):
            HStack(spacing: 6) {
                if let nsImage = ClipboardHistoryModel.thumbnail(for: item) {
                    Image(nsImage: nsImage)
                        .resizable().scaledToFill()
                        .frame(width: 30, height: 20)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                Text("图片 · \(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .memory))")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    /// 多行文本折成单行预览。
    static func oneLine(_ string: String) -> String {
        string.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ⏎ ")
    }
}

struct SearchMenuPage: View {
    @Bindable var feature: SearchFeature
    let tabVisibility: MenuTabVisibilityStore

    private var clipboardEnabledBinding: Binding<Bool> {
        Binding(
            get: { tabVisibility.isVisible(.clipboard) },
            set: { tabVisibility.setVisible($0, for: .clipboard) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 统一 40×40 页头
            HStack(spacing: 10) {
                LightModernHeaderIcon(systemName: "magnifyingglass", tint: BinDrivePalette.slateBlue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("搜索与剪贴板")
                        .font(.system(size: 14, weight: .semibold))
                    Text(feature.shortcutReady ? "⌘Space 随时呼出 · 独立窗口不阻塞同步" : "⌘Space 快捷键尚未就绪")
                        .font(.caption)
                        .foregroundStyle(feature.shortcutReady ? Color.secondary : BinDrivePalette.warmOchre)
                }
                Spacer()
                Button("打开搜索") { feature.togglePanel() }
                    .buttonStyle(.borderedProminent)
                    .tint(BinDrivePalette.slateBlue)
                    .controlSize(.small)
            }

            // 剪贴板历史控制卡
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text("剪贴板历史")
                            .font(.caption.weight(.semibold))
                        Text("· 随 ⌘Space 右栏展示")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(clipboardSubtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                if tabVisibility.isVisible(.clipboard) {
                    Button("清空") { feature.clipboard.clearHistory() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(feature.clipboard.items.isEmpty)
                }
                Toggle("剪贴板历史", isOn: clipboardEnabledBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .lightModernCard(cornerRadius: 11)

            // 紧凑两列搜索能力速览
            HStack(spacing: 8) {
                searchCapabilityCard(
                    "直接输入 · 文件名",
                    "本机应用、文件与 NAS 全量目录秒查",
                    symbol: "doc.text.magnifyingglass",
                    tint: BinDrivePalette.slateBlue
                )
                searchCapabilityCard(
                    "in 关键词 · 正文",
                    "本机已落盘且 Spotlight 可提取正文的文件",
                    symbol: "text.magnifyingglass",
                    tint: BinDrivePalette.dustyTeal
                )
            }

            // 自定义搜索适配卡（撑满剩余高度）
            #if !APP_STORE
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.badge.gearshape")
                            .font(.caption)
                            .foregroundStyle(BinDrivePalette.mutedIndigo)
                        Text("自定义搜索适配")
                            .font(.caption.weight(.semibold))
                    }
                    Spacer()
                    Button("打开配置目录") { feature.openCustomSearchFolder() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }

                if feature.customSearchProviders.isEmpty {
                    Text("在本机配置目录编辑 JSON 规则与适配程序，使用说明也在其中。只启用可信程序；应用更新会保留你的个人配置。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(feature.customSearchProviders, id: \.id) { provider in
                                HStack(spacing: 8) {
                                    Text(provider.keyword)
                                        .font(.caption2.monospaced().weight(.semibold))
                                        .foregroundStyle(BinDrivePalette.mutedIndigo)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(BinDrivePalette.mutedIndigo.opacity(0.11), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    Text(provider.name)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(provider.keyword) 关键词")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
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

                if let firstError = feature.customSearchErrors.first {
                    Label("\(feature.customSearchErrors.count) 项配置需修正：\(firstError)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(BinDrivePalette.warmOchre)
                        .lineLimit(2)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .lightModernCard(cornerRadius: 11)
            #else
            Spacer(minLength: 0)
            #endif

            Text("搜索拥有独立窗口与任务；关闭窗口不会暂停 NAS 同步，也不会触发文件下载。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { feature.refreshCustomSearch() }
    }

    private var clipboardSubtitle: String {
        if tabVisibility.isVisible(.clipboard) {
            return "已记录 \(feature.clipboard.items.count) / \(ClipboardHistoryModel.capacity) 条文本与图片"
        }
        return "已关闭，⌘Space 搜索面板将隐藏剪贴板栏"
    }

    private func searchCapabilityCard(_ title: String, _ detail: String, symbol: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.caption)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .lightModernCard(cornerRadius: 10)
    }
}
