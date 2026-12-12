import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            if model.showingPreview {
                ProductPreviewView()
            } else if model.hasConnected {
                TabView {
                    FileBrowserView(root: model.settings.root)
                        .tabItem { Label("浏览", systemImage: "folder.fill") }
                    OfflineView()
                        .tabItem { Label("已下载", systemImage: "arrow.down.circle.fill") }
                    NavigationStack {
                        SettingsView()
                    }
                    .tabItem { Label("设置", systemImage: "gearshape.fill") }
                }
            } else if model.managedMode {
                NavigationStack {
                    Form {
                        Section("NAS 同步服务") {
                            Text(model.connectionStatus)
                            Button("重新连接") { Task { await model.reconnect() } }.disabled(model.reconnecting)
                        }
                        if !model.visibleOffline.isEmpty { NavigationLink("已下载文件") { OfflineView() } }
                    }.navigationTitle("BinDrive")
                }
            } else {
                ConnectView()
            }
        }
        .overlay(alignment: .bottom) { DownloadBar() }
        .overlay {
            if model.reconnecting && model.hasConnected {
                ProgressView("正在重新连接 NAS…")
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .alert("提示", isPresented: errorBinding) {
            Button("好", role: .cancel) { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })
    }
}

/// 同一导航栈内，目录之后才进入播放或预览页面。
struct FileRouteView: View {
    @EnvironmentObject private var model: AppModel
    let route: FileRoute
    @Binding var navigation: [FileRoute]

    @ViewBuilder var body: some View {
        switch route {
        case .folder(let path):
            FileListView(path: path, navigation: $navigation)
        case .player(let item):
            PlayerView(item: item)
                .onDisappear {
                    if !navigation.contains(route) { model.closePlayback(item.url) }
                }
        case .preview(let item):
            PreviewView(url: item.url)
                .navigationTitle(item.url.lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        ShareLink(item: item.url) { Image(systemName: "square.and.arrow.up") }
                    }
                }
        }
    }
}

/// 全局下载进度条，悬浮在 TabView 底部。
private struct DownloadBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let file = model.downloading {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                VStack(alignment: .leading, spacing: 4) {
                    Text(file.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
                    ProgressView(value: model.downloadTotal > 0 ? Double(model.completed) / Double(model.downloadTotal) : 0)
                    Text("\(ByteCountFormatter.string(fromByteCount: model.completed, countStyle: .file)) / \(model.downloadTotal >= 0 ? ByteCountFormatter.string(fromByteCount: model.downloadTotal, countStyle: .file) : "未知")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Button("取消") { model.cancelDownload() }.font(.subheadline)
            }
            .padding(.horizontal).padding(.vertical, 10)
            .background(.bar, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal).padding(.bottom, 60)
        }
    }
}
