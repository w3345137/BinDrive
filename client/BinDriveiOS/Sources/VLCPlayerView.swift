#if canImport(MobileVLCKit)
import AVFoundation
import MobileVLCKit
import SwiftUI

@MainActor private final class VLCPlaybackController: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    @Published var playing = false
    @Published var loading = true
    @Published var failed = false
    @Published var elapsed: Double = 0
    @Published var duration: Double = 0
    @Published var seekable = false
    @Published var pendingSeek: Double?
    private var playbackStarted = false
    private var seekStartedAt: Date?

    let player = VLCMediaPlayer()

    func start(in view: UIView, url: URL) {
        playbackStarted = false
        loading = true
        failed = false
        pendingSeek = nil
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            failed = true
            loading = false
            return
        }
        player.delegate = self
        player.drawable = view
        player.media = VLCMedia(url: url)
        player.play()
    }

    func stop() {
        player.stop()
        player.drawable = nil
        player.delegate = nil
    }

    func togglePlayback() {
        if player.isPlaying { player.pause() } else { player.play() }
    }

    func seek(to seconds: Double) {
        guard player.isSeekable, duration > 0 else { return }
        let target = max(0, min(duration, seconds))
        pendingSeek = target
        seekStartedAt = Date()
        // An absolute timestamp avoids percentage rounding in old RMVB indexes.
        player.time = VLCTime(number: NSNumber(value: Int64(target * 1000)))
    }

    func skip(_ seconds: Double) {
        seek(to: elapsed + seconds)
    }

    func retry(url: URL) {
        playbackStarted = false
        failed = false
        loading = true
        pendingSeek = nil
        seekStartedAt = nil
        player.stop()
        player.media = VLCMedia(url: url)
        player.play()
    }

    nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            playing = player.isPlaying
            if playing { playbackStarted = true }
            failed = player.state == .error
            if failed { pendingSeek = nil }
            loading = !playbackStarted && !failed &&
                (player.state == .opening || player.state == .buffering)
            seekable = player.isSeekable
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            elapsed = (player.time.value?.doubleValue ?? 0) / 1000
            if let target = pendingSeek,
               abs(elapsed - target) < 3 || (seekStartedAt.map { Date().timeIntervalSince($0) > 20 } ?? false) {
                pendingSeek = nil
                seekStartedAt = nil
            }
            if elapsed > 0 { playbackStarted = true; loading = false }
            duration = (player.media?.length.value?.doubleValue ?? 0) / 1000
            seekable = player.isSeekable
        }
    }
}

private struct VLCVideoCanvas: UIViewRepresentable {
    let controller: VLCPlaybackController
    let url: URL

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        controller.start(in: view, url: url)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {
        uiView.backgroundColor = .black
    }
}

struct VLCPlayerView: View {
    let item: PlaybackItem
    @StateObject private var controller = VLCPlaybackController()
    @State private var dragTime: Double?

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                VLCVideoCanvas(controller: controller, url: item.url)
                if controller.loading {
                    ProgressView("正在缓冲…").tint(.white).foregroundStyle(.white)
                }
                if controller.failed {
                    VStack(spacing: 12) {
                        ContentUnavailableView("播放失败", systemImage: "play.slash",
                            description: Text("文件可能使用了当前解码器不支持的编码，或网络连接已中断。"))
                            .foregroundStyle(.white)
                        Button("重试播放") { controller.retry(url: item.url) }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            PlaybackControls(
                playing: controller.playing,
                elapsed: controller.elapsed,
                duration: controller.duration,
                seekable: controller.seekable,
                pendingSeek: controller.pendingSeek,
                dragTime: $dragTime,
                toggle: controller.togglePlayback,
                skip: controller.skip,
                seek: controller.seek
            )
        }
        .background(.black)
        .onDisappear { controller.stop() }
    }
}
#endif
