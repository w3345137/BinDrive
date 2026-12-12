import SwiftUI
import WebKit

struct TXTReader: View {
    let url: URL
    @AppStorage("txtReaderFontSize") private var fontSize = 20
    @State private var text: String?
    @State private var error: String?

    var body: some View {
        Group {
            if let text, !text.isEmpty {
                TXTPageView(text: text, fontSize: fontSize)
            } else if let error {
                ContentUnavailableView("无法读取文本", systemImage: "doc.text", description: Text(error))
            } else if text != nil {
                ContentUnavailableView("空文本", systemImage: "doc.text")
            } else {
                ProgressView("正在打开文本…")
            }
        }
        .toolbar {
            Menu {
                Picker("字号", selection: $fontSize) {
                    ForEach([15, 17, 20, 23, 26, 30, 36], id: \.self) { size in
                        Text("\(size) 点").tag(size)
                    }
                }
            } label: { Label("字号", systemImage: "textformat.size") }
        }
        .task(id: url) {
            text = nil
            error = nil
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]),
                       let value = String(data: data, encoding: .utf16) { return value }
                    let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
                    if let value = String(data: data, encoding: .utf8) ?? String(data: data, encoding: String.Encoding(rawValue: gb)) {
                        return value.hasPrefix("\u{feff}") ? String(value.dropFirst()) : value
                    }
                    throw CocoaError(.fileReadInapplicableStringEncoding)
                }.value
                if !Task.isCancelled { text = result }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

struct TXTPageView: UIViewRepresentable {
    let text: String
    let fontSize: Int

    final class Coordinator: NSObject, WKNavigationDelegate {
        var fontSize = 20
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            applyFont(webView)
        }
        func applyFont(_ view: WKWebView) {
            view.callAsyncJavaScript("""
                const article = document.querySelector('article');
                if (!article) return;
                const before = Math.max(offset, scrollX);
                const fraction = before / Math.max(1, document.documentElement.scrollWidth);
                const anchor = document.caretRangeFromPoint(24, 32);
                article.style.fontSize = size + 'px';
                let target = fraction * document.documentElement.scrollWidth;
                if (anchor && article.contains(anchor.startContainer)) {
                    const x = anchor.getBoundingClientRect().left + scrollX;
                    if (before < innerWidth / 2 || x >= innerWidth / 2) target = x;
                }
                scrollTo(Math.floor(Math.max(0, target) / innerWidth) * innerWidth, 0);
                """, arguments: ["size": fontSize, "offset": view.scrollView.contentOffset.x], in: nil, in: .defaultClient, completionHandler: nil)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.navigationDelegate = context.coordinator
        view.scrollView.isPagingEnabled = true
        view.scrollView.alwaysBounceVertical = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.scrollView.showsHorizontalScrollIndicator = false
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        context.coordinator.fontSize = fontSize
        view.loadHTMLString("""
            <meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none';style-src 'unsafe-inline'">
            <style>
            :root{color-scheme:light dark}*{box-sizing:border-box}
            html,body{margin:0;height:100%}html{overflow-y:hidden}
            body{padding:16px 20px}
            article{height:100%;column-width:calc(100vw - 40px);column-gap:40px;column-fill:auto;
            font:\(fontSize)px/1.65 -apple-system,sans-serif;white-space:pre-wrap;overflow-wrap:anywhere}
            </style><article>\(escaped)</article>
            """, baseURL: nil)
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.fontSize != fontSize else { return }
        context.coordinator.fontSize = fontSize
        context.coordinator.applyFont(view)
    }
}
