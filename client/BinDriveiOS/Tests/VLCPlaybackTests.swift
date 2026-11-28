#if canImport(MobileVLCKit)
import MobileVLCKit
import UIKit
import XCTest

@MainActor final class VLCPlaybackTests: XCTestCase {
    func testGeneratedRMVBStartsWithoutTranscoding() async throws {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "generated-rv20", withExtension: "rmvb"))
        try await assertPlaybackStarts(sample)
    }

    func testLocalRV30SampleStarts() async throws {
        guard let sample = Bundle(for: Self.self).url(forResource: "local-rv30", withExtension: "rmvb") else {
            throw XCTSkip("本地 RV30 样本未安装")
        }
        try await assertPlaybackStarts(sample)
    }

    func testLocalRV40SampleStarts() async throws {
        guard let sample = Bundle(for: Self.self).url(forResource: "local-rv40", withExtension: "rmvb") else {
            throw XCTSkip("本地 RV40 样本未安装")
        }
        try await assertPlaybackStarts(sample)
    }

    private func assertPlaybackStarts(_ sample: URL) async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        let player = VLCMediaPlayer()
        player.drawable = host.view
        player.media = VLCMedia(url: sample)
        player.play()
        defer {
            player.stop()
            player.drawable = nil
            window.isHidden = true
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if player.isPlaying && (player.time.value?.intValue ?? 0) > 0 { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTFail("VLC 未开始解码 \(sample.lastPathComponent)，最终状态：\(player.state.rawValue)")
    }
}
#endif
