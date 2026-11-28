import AVKit
import PDFKit
import SwiftUI

/// A real, offline sample browser. Its files ship with the app and never touch a NAS.
struct StoreDemoView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var selection: SampleFile? = .photo

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("示例文件") {
                    ForEach(SampleFile.allCases) { file in
                        Label(file.title, systemImage: file.symbol).tag(file)
                    }
                }
            }
            .navigationTitle("BinDrive 演示")
            .navigationSplitViewColumnWidth(min: 210, ideal: 230)
        } detail: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("离线演示 · 不连接 NAS", systemImage: "checkmark.shield")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("完成") { dismiss() }
                }
                Text("文件随 App 提供，均为公开示例。连接自己的 NAS 后，Finder 中会显示真实文件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Divider()
                if let selection, let url = selection.url {
                    SamplePreview(file: selection, url: url)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("选择示例文件", systemImage: "folder")
                }
            }
            .padding(18)
        }
        .frame(width: 850, height: 540)
    }
}

private enum SampleFile: String, CaseIterable, Identifiable {
    case photo = "sample.jpg"
    case document = "overview.pdf"
    case readme = "readme.txt"
    case video = "sample.mp4"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .photo: "示例照片.jpg"
        case .document: "示例文档.pdf"
        case .readme: "使用说明.txt"
        case .video: "示例视频.mp4"
        }
    }
    var symbol: String {
        switch self {
        case .photo: "photo"
        case .document: "doc.richtext"
        case .readme: "doc.text"
        case .video: "play.rectangle"
        }
    }
    var url: URL? {
        let parts = rawValue.split(separator: ".")
        guard parts.count == 2 else { return nil }
        return Bundle.main.url(forResource: String(parts[0]), withExtension: String(parts[1]), subdirectory: "DemoFiles")
    }
}

private struct SamplePreview: View {
    let file: SampleFile
    let url: URL

    var body: some View {
        switch file {
        case .photo:
            if let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().scaledToFit()
            }
        case .document:
            PDFSampleView(url: url)
        case .readme:
            ScrollView {
                Text((try? String(contentsOf: url, encoding: .utf8)) ?? "示例文件不可用")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        case .video:
            VideoSampleView(url: url)
        }
    }
}

private struct PDFSampleView: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = PDFDocument(url: url)
        return view
    }
    func updateNSView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url { view.document = PDFDocument(url: url) }
    }
}

private struct VideoSampleView: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = AVPlayer(url: url)
        view.controlsStyle = .inline
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        if (view.player?.currentItem?.asset as? AVURLAsset)?.url != url {
            view.player = AVPlayer(url: url)
        }
    }
}
