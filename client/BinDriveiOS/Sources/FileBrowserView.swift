import SwiftUI
import Mobile

/// 递归目录浏览：点击进入子目录，点文件按类型播放或下载后预览。
struct FileBrowserView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let root: String
    @State private var navigation: [FileRoute] = []
    @State private var selectedPath: String?
    var body: some View {
        GeometryReader { geometry in
            if horizontalSizeClass == .regular {
                NavigationSplitView {
                    FileListView(path: root, navigation: $navigation,
                                 foldersOnly: true, onFolderSelected: selectFolder)
                    .navigationTitle("文件夹")
                } detail: {
                    browser(path: selectedPath ?? root)
                        .id(selectedPath)
                }
                .onAppear { if selectedPath == nil { selectedPath = root } }
            } else if geometry.size.width >= 700 {
                HStack(spacing: 0) {
                    NavigationStack {
                        FileListView(path: root, navigation: $navigation,
                                     foldersOnly: true, onFolderSelected: selectFolder)
                            .navigationTitle("文件夹")
                    }
                    .frame(width: min(320, max(240, geometry.size.width * 0.32)))
                    Divider()
                    browser(path: selectedPath ?? root)
                        .id(selectedPath)
                }
                .onAppear { if selectedPath == nil { selectedPath = root } }
            } else {
                browser(path: root)
            }
        }
    }

    private func selectFolder(_ path: String) {
        navigation.removeAll()
        selectedPath = path
    }

    private func browser(path: String) -> some View {
        NavigationStack(path: $navigation) {
            FileListView(path: path, navigation: $navigation)
                .navigationDestination(for: FileRoute.self) { route in
                    FileRouteView(route: route, navigation: $navigation)
                }
        }
    }
}

struct FileListView: View {
    @EnvironmentObject private var model: AppModel
    let path: String
    @Binding var navigation: [FileRoute]
    var foldersOnly = false
    var onFolderSelected: ((String) -> Void)? = nil
    @State private var files: [NASFile] = []
    @State private var cursor: DirectoryCursor?
    @State private var loading = false
    @State private var failed = false
    @State private var loadError: String?
    @State private var unsupportedMedia: NASFile?

    private var sorted: [NASFile] {
        files.sorted { a, b in
            if a.isdir != b.isdir { return a.isdir }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    var body: some View {
        List {
            if let onFolderSelected {
                Button {
                    onFolderSelected(model.settings.root)
                } label: {
                    Label("NAS 根目录", systemImage: "internaldrive")
                }
            }
            ForEach(foldersOnly ? sorted.filter(\.isdir) : sorted) { file in
                row(for: file)
            }
            if cursor != nil {
                HStack {
                    Spacer()
                    if loading { ProgressView() } else { Text("加载更多…").foregroundStyle(.secondary) }
                    Spacer()
                }
                .onAppear { Task { await loadMore() } }
            }
            if files.isEmpty && !loading {
                ContentUnavailableView {
                    Label(failed ? "加载失败" : "空文件夹",
                        systemImage: failed ? "exclamationmark.triangle" : "folder")
                } description: {
                    Text(loadError ?? path)
                } actions: {
                    if failed {
                        Button("重试") { Task { await reload() } }
                        Button("重新连接并重试") {
                            Task {
                                await model.reconnect()
                                if model.connected { await reload() }
                            }
                        }
                    }
                }
            } else if failed && !loading {
                Button("部分内容加载失败，重试") { Task { await loadMore() } }
                Button("重新连接并重试") {
                    Task {
                        await model.reconnect()
                        if model.connected { await reload() }
                    }
                }
            }
        }
        .listStyle(.plain)
        .refreshable { await reload() }
        .task { if files.isEmpty { await reload() } }
        .onChange(of: model.connected) { _, ready in
            if ready && failed && !loading { Task { await reload() } }
        }
        .navigationTitle(path == model.settings.root ? "NAS 文件" : (path as NSString).lastPathComponent)
        .confirmationDialog("暂不支持应用内播放", isPresented: Binding(
            get: { unsupportedMedia != nil },
            set: { if !$0 { unsupportedMedia = nil } }
        ), presenting: unsupportedMedia) { file in
            Button("下载并用其他 App 打开") {
                Task {
                    if let route = await model.download(file) { navigation.append(route) }
                }
                unsupportedMedia = nil
            }
            Button("取消", role: .cancel) { unsupportedMedia = nil }
        } message: { file in
            Text("\(file.name) 需要扩展解码器。下载后可通过分享按钮交给其他播放器。")
        }
    }

    @ViewBuilder private func row(for file: NASFile) -> some View {
        if file.isdir {
            if let onFolderSelected {
                Button {
                    onFolderSelected(file.path)
                } label: {
                    FileRow(file: file, downloaded: false)
                }
            } else {
                NavigationLink(value: FileRoute.folder(file.path)) {
                    FileRow(file: file, downloaded: false)
                }
            }
        } else {
            Button {
                if file.streamable && !file.nativeStreamable && !Self.extendedPlaybackAvailable {
                    unsupportedMedia = file
                } else {
                    Task {
                        if let route = await model.open(file) { navigation.append(route) }
                    }
                }
            } label: {
                HStack {
                    FileRow(file: file, downloaded: downloaded(file))
                    if model.preparingVideo == file.path {
                        ProgressView().accessibilityLabel("正在准备播放")
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(model.downloading != nil || model.reconnecting || model.preparingVideo != nil)
            .contextMenu {
                if file.streamable {
                    Button("下载到手机") {
                        Task {
                            if let route = await model.download(file) { navigation.append(route) }
                        }
                    }
                }
            }
        }
    }

    private func downloaded(_ file: NASFile) -> Bool {
        model.cachedFile(file)?.matches(file) == true
    }

    private static var extendedPlaybackAvailable: Bool {
        #if canImport(MobileVLCKit)
        true
        #else
        false
        #endif
    }

    private func reload() async {
        loading = true; failed = false; loadError = nil
        defer { loading = false }
        do {
            let payload = try await model.list(path, from: DirectoryCursor())
            files = payload.files; cursor = payload.next
        } catch { failed = true; loadError = error.localizedDescription }
    }

    private func loadMore() async {
        guard !loading, let next = cursor else { return }
        loading = true
        defer { loading = false }
        do {
            let payload = try await model.list(path, from: next)
            files.append(contentsOf: payload.files); cursor = payload.next
        } catch { failed = true; loadError = error.localizedDescription }
    }
}

struct FileRow: View {
    let file: NASFile
    let downloaded: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: file.symbol)
                .font(.title3).foregroundStyle(file.isdir ? Color.yellow : Color.accentColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).lineLimit(1).truncationMode(.middle)
                if !file.isdir {
                    Text(file.size >= 0 ? ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file) : "")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if downloaded {
                Image(systemName: "checkmark.icloud.fill").foregroundStyle(.green).font(.caption)
            } else if file.streamable {
                Image(systemName: "play.circle").foregroundStyle(.secondary)
            } else {
                Image(systemName: "arrow.down.circle").foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}
