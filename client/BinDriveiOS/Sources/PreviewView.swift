import SwiftUI
import QuickLook

/// 本地文件预览。文本直接显示、系统支持的格式交给 Quick Look；无法预览时保留分享入口。
struct PreviewView: View {
    let url: URL

    private var isText: Bool {
        ["txt", "md", "log", "json", "xml", "csv", "yaml", "yml", "swift", "py", "js", "html", "css"].contains(url.pathExtension.lowercased())
    }

    var body: some View {
        Group {
            if url.pathExtension.lowercased() == "txt" {
                TXTReader(url: url)
            } else if isText {
                TextFilePreview(url: url)
            } else if QLPreviewController.canPreview(url as NSURL) {
                QuickLookPreview(url: url)
            } else {
                ContentUnavailableView("系统无法预览此文件", systemImage: "doc.questionmark",
                    description: Text("文件已下载到手机。可用右上角分享按钮交给其他 App 打开。"))
            }
        }
    }
}

private struct TextFilePreview: View {
    let url: URL
    @State private var content: String?
    @State private var message: String?
    private let limit = 2 * 1024 * 1024

    var body: some View {
        Group {
            if let content {
                ScrollView {
                    Text(content)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .safeAreaInset(edge: .bottom) {
                    if let message {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                            .padding(8).frame(maxWidth: .infinity).background(.bar)
                    }
                }
            } else if let message {
                ContentUnavailableView("无法显示文本", systemImage: "doc.questionmark",
                    description: Text(message))
            } else {
                ProgressView("正在打开文件…")
            }
        }
        .task(id: url) {
            let result: (String?, String?) = await Task.detached(priority: .userInitiated) {
                do {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let data = try handle.read(upToCount: limit + 1) ?? Data()
                    let truncated = data.count > limit
                    let visible = Data(data.prefix(limit))
                    // The limit can cut through a multibyte UTF-8 character.
                    // Trim only that incomplete tail, keeping strict decoding for binary files.
                    let utf8 = (0...3).lazy.compactMap { count -> String? in
                        guard count == 0 || truncated else { return nil }
                        return String(data: Data(visible.dropLast(count)), encoding: .utf8)
                    }.first
                    let text = utf8 ?? String(data: visible, encoding: .utf16)
                    guard let text else { return (nil, "无法识别文本编码，可使用右上角分享按钮在其他 App 中打开。") }
                    return (text, truncated ? "只显示前 2 MB；完整文件可通过分享按钮打开。" : nil)
                } catch { return (nil, error.localizedDescription) }
            }.value
            content = result.0
            message = result.1
        }
    }
}

private struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
