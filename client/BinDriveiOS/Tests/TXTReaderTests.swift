import SwiftUI
import WebKit
import XCTest
@testable import BinDriveMobile

private final class FontChoice: ObservableObject {
    @Published var size = 20
}
private struct ReaderHost: View {
    let text: String
    @ObservedObject var choice: FontChoice
    var body: some View { TXTPageView(text: text, fontSize: choice.size) }
}

@MainActor final class TXTReaderTests: XCTestCase {
    func testPaginationAndFontChange() async throws {
        let text = String(repeating: "中文长段落 <script>不可执行</script> ABC123\n", count: 800)
        let choice = FontChoice()
        let host = UIHostingController(rootView: ReaderHost(text: text, choice: choice))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func find(_ view: UIView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            return view.subviews.lazy.compactMap(find).first
        }
        var web: WKWebView?
        for _ in 0..<120 {
            web = find(host.view)
            if let web, !web.isLoading, (try? await web.evaluateJavaScript("!!document.querySelector('article')")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let page = try XCTUnwrap(web)
        XCTAssertTrue(page.scrollView.isPagingEnabled)
        XCTAssertGreaterThan(page.scrollView.contentSize.width, window.bounds.width * 2)
        func evaluate(_ script: String) async throws -> Any? {
            try await withCheckedThrowingContinuation { continuation in
                page.evaluateJavaScript(script) { value, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: value) }
                }
            }
        }
        let content = try await evaluate("document.querySelector('article').textContent")
        XCTAssertEqual(content as? String, text)
        _ = try await evaluate("window.scrollTo(innerWidth, 0); window.scrollX")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(page.scrollView.contentOffset.x, 0)
        choice.size = 30
        for _ in 0..<30 {
            if try await evaluate("getComputedStyle(document.querySelector('article')).fontSize") as? String == "30px" { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let size = try await evaluate("getComputedStyle(document.querySelector('article')).fontSize")
        XCTAssertEqual(size as? String, "30px")
        XCTAssertGreaterThanOrEqual(page.scrollView.contentOffset.x, page.bounds.width - 1)
    }
}
