import SwiftUI

/// 可操作的离线演示。内容都随 App 提供，不接触用户的私人 NAS。
struct ProductPreviewView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var savedNames: Set<String> = []
    @State private var errorMessage: String?
    @State private var selectedDemoSection: DemoSection? = .folder

    private enum DemoSection: Hashable {
        case root, folder
    }

    var body: some View {
        TabView {
            GeometryReader { geometry in
                Group {
                    if horizontalSizeClass == .regular {
                        wideBrowser
                    } else if geometry.size.width >= 700 {
                        HStack(spacing: 0) {
                            NavigationStack { wideSidebar }
                                .frame(width: min(320, max(240, geometry.size.width * 0.32)))
                            Divider()
                            wideDetail
                        }
                    } else {
                        compactBrowser
                    }
                }
            }
            .tabItem { Label("浏览", systemImage: "folder.fill") }

            NavigationStack {
                List {
                    let files = DemoLibrary.allFiles.filter { savedNames.contains($0.name) }
                    if files.isEmpty {
                        ContentUnavailableView("暂无示例副本", systemImage: "arrow.down.circle",
                            description: Text("在“浏览”中打开一个示例文件，再点“保存示例副本”。"))
                    }
                    ForEach(files) { file in
                        NavigationLink {
                            detail(for: file)
                        } label: {
                            DemoFileRow(file: file, saved: true)
                        }
                    }
                }
                .navigationTitle("已下载")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("结束演示") { model.showingPreview = false }
                    }
                }
            }
            .tabItem { Label("已下载", systemImage: "arrow.down.circle.fill") }
        }
        .onAppear(perform: refreshSaved)
        .alert("无法保存示例", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var wideBrowser: some View {
        NavigationSplitView {
            wideSidebar
        } detail: {
            wideDetail
        }
    }

    private var wideSidebar: some View {
        List(selection: $selectedDemoSection) {
            Label("NAS 根目录", systemImage: "internaldrive")
                .tag(DemoSection.root)
            Label("工作资料", systemImage: "folder.fill")
                .tag(DemoSection.folder)
        }
        .navigationTitle("离线示例")
    }

    private var wideDetail: some View {
        NavigationStack {
            List {
                Section("离线示例 · 不连接 NAS") {
                    ForEach(selectedDemoSection == .root ? DemoLibrary.rootFiles : DemoLibrary.folderFiles) { file in
                        NavigationLink {
                            detail(for: file)
                        } label: {
                            DemoFileRow(file: file, saved: savedNames.contains(file.name))
                        }
                    }
                }
                Section {
                    Label("Mac 端打开配对码，手机扫码后即可独立连接 NAS。", systemImage: "qrcode.viewfinder")
                        .font(.footnote)
                }
            }
            .navigationTitle(selectedDemoSection == .root ? "NAS 根目录" : "工作资料")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("结束演示") { model.showingPreview = false }
                }
            }
        }
    }

    private var compactBrowser: some View {
            NavigationStack {
                List {
                    Section {
                        NavigationLink {
                            List {
                                ForEach(DemoLibrary.folderFiles) { file in
                                    NavigationLink {
                                        detail(for: file)
                                    } label: {
                                        DemoFileRow(file: file, saved: savedNames.contains(file.name))
                                    }
                                }
                            }
                            .navigationTitle("工作资料")
                        } label: {
                            Label("工作资料", systemImage: "folder.fill")
                                .foregroundStyle(.primary)
                        }
                        ForEach(DemoLibrary.rootFiles) { file in
                            NavigationLink {
                                detail(for: file)
                            } label: {
                                DemoFileRow(file: file, saved: savedNames.contains(file.name))
                            }
                        }
                    } header: {
                        Text("离线示例 · 不连接 NAS")
                    } footer: {
                        Text("点击文件可实际预览或播放。保存示例副本后，可在“已下载”中重新打开。真实文件需要先扫码连接自己的 NAS。")
                    }
                    Section {
                        Label("在 Mac 版 BinDrive 的 NAS 页面打开配对码，手机扫码后即可独立连接。", systemImage: "qrcode.viewfinder")
                            .font(.footnote)
                    }
                }
                .navigationTitle("NAS 文件")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("结束演示") { model.showingPreview = false }
                    }
                }
            }
    }

    @ViewBuilder
    private func detail(for file: DemoFile) -> some View {
        if let url = localURL(for: file) ?? file.bundleURL {
            Group {
                if file.isVideo {
                    PlayerView(item: PlaybackItem(url: url, title: file.name, useVLC: file.needsVLC))
                } else {
                    PreviewView(url: url)
                        .navigationTitle(file.name)
                        .navigationBarTitleDisplayMode(.inline)
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 10) {
                    Label("内置示例", systemImage: "checkmark.shield")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if savedNames.contains(file.name) {
                        Label("已保存", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Button("保存示例副本") { save(file) }
                            .font(.caption)
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(.bar)
            }
        } else {
            ContentUnavailableView("示例文件缺失", systemImage: "doc.questionmark",
                description: Text("请更新 BinDrive 后重试。"))
        }
    }

    private var demoDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("BinDriveDemoDownloads", isDirectory: true)
    }

    private func localURL(for file: DemoFile) -> URL? {
        guard savedNames.contains(file.name) else { return nil }
        let url = demoDirectory.appendingPathComponent(file.name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func refreshSaved() {
        savedNames = Set(DemoLibrary.allFiles.compactMap { file in
            FileManager.default.fileExists(atPath: demoDirectory.appendingPathComponent(file.name).path)
                ? file.name : nil
        })
    }

    private func save(_ file: DemoFile) {
        guard let source = file.bundleURL else {
            errorMessage = "安装包中没有找到这个示例文件。"
            return
        }
        do {
            try FileManager.default.createDirectory(at: demoDirectory, withIntermediateDirectories: true)
            let destination = demoDirectory.appendingPathComponent(file.name)
            if !FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.copyItem(at: source, to: destination)
            }
            savedNames.insert(file.name)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct DemoFile: Identifiable {
    let name: String
    let symbol: String
    let detail: String
    let isVideo: Bool
    let needsVLC: Bool

    var id: String { name }
    var bundleURL: URL? {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count > 1, let ext = parts.last else { return nil }
        return Bundle.main.url(forResource: parts.dropLast().joined(separator: "."),
                               withExtension: String(ext), subdirectory: "DemoFiles")
    }
}

private enum DemoLibrary {
    static let folderFiles = [
        DemoFile(name: "overview.pdf", symbol: "doc.richtext", detail: "PDF · 可预览", isVideo: false, needsVLC: false),
        DemoFile(name: "readme.txt", symbol: "doc.text", detail: "文本 · 可预览", isVideo: false, needsVLC: false),
        DemoFile(name: "sample.mp4", symbol: "play.rectangle.fill", detail: "MP4 · 本地播放", isVideo: true, needsVLC: false),
        DemoFile(name: "sample.rmvb", symbol: "film.fill", detail: "RMVB · 兼容播放", isVideo: true, needsVLC: true)
    ]
    static let rootFiles = [
        DemoFile(name: "sample.jpg", symbol: "photo.fill", detail: "照片 · 可预览", isVideo: false, needsVLC: false)
    ]
    static let allFiles = folderFiles + rootFiles
}

private struct DemoFileRow: View {
    let file: DemoFile
    let saved: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: file.symbol)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).lineLimit(1).truncationMode(.middle)
                Text(file.detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if saved {
                Image(systemName: "checkmark.icloud.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel("已保存到本地")
            }
        }
        .padding(.vertical, 3)
    }
}
