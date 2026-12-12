import SwiftUI

/// 已下载到本机的文件：点击预览，左滑删除。
struct OfflineView: View {
    @EnvironmentObject private var model: AppModel
    @State private var navigation: [FileRoute] = []

    var body: some View {
        let visible = model.visibleOffline
        NavigationStack(path: $navigation) {
            List {
                if visible.isEmpty {
                    ContentUnavailableView("暂无下载", systemImage: "arrow.down.circle",
                        description: Text("在「浏览」中点击文件即可下载到本机"))
                }
                ForEach(visible) { file in
                    Button {
                        if let route = model.openLocal(file) { navigation.append(route) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "doc.fill").foregroundStyle(Color.accentColor).frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.name).lineLimit(1).truncationMode(.middle)
                                Text("\(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)) · \(file.savedAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .onDelete { indexSet in
                    for index in indexSet { model.remove(visible[index]) }
                }
            }
            .listStyle(.plain)
            .navigationTitle("已下载")
            .navigationDestination(for: FileRoute.self) { route in
                FileRouteView(route: route, navigation: $navigation)
            }
        }
    }
}
