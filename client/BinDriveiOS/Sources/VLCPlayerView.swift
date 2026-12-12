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

    private var indexedURL: URL?
    private var indexedSeek: Double?
    private var headerDuration: Double = 0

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
        configureMedia(url)
        player.play()
    }

    private func configureMedia(_ url: URL) {
        indexedURL = nil
        indexedSeek = nil
        headerDuration = 0
        if var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
           parts.host == "127.0.0.1", parts.queryItems?.contains(URLQueryItem(name: "linear", value: "1")) == true,
           let raw = parts.queryItems?.first(where: { $0.name == "seconds" })?.value,
           let seconds = Double(raw), seconds.isFinite, seconds > 0 {
            parts.query = nil
            indexedURL = parts.url
            headerDuration = seconds
            duration = seconds
        }
        player.media = VLCMedia(url: url)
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
        guard duration > 0, indexedURL != nil || player.isSeekable else { return }
        let target = max(0, min(duration, seconds))
        pendingSeek = target
        seekStartedAt = Date()
        if let url = indexedURL {
            indexedURL = nil
            indexedSeek = target
            seekable = false
            loading = true
            playbackStarted = false
            player.stop()
            let media = VLCMedia(url: url)
            media.addOption(":start-time=" + String(target))
            player.media = media
            player.play()
            return
        }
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
        configureMedia(url)
        player.play()
    }

    nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            playing = player.isPlaying
            if playing { playbackStarted = true }
            if player.state == .error, let fallback = indexedURL {
                indexedURL = nil
                player.media = VLCMedia(url: fallback)
                player.play()
                return
            }
            failed = player.state == .error
            if failed { pendingSeek = nil }
            loading = !playbackStarted && !failed &&
                (player.state == .opening || player.state == .buffering)
            seekable = indexedURL != nil || player.isSeekable
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            elapsed = (player.time.value?.doubleValue ?? 0) / 1000
            if let target = indexedSeek, player.isSeekable {
                indexedSeek = nil
                if abs(elapsed - target) > 2 { player.time = VLCTime(number: NSNumber(value: Int64(target * 1000))) }
                seekStartedAt = Date()
            }
            if let target = pendingSeek,
               abs(elapsed - target) < 3 || (seekStartedAt.map { Date().timeIntervalSince($0) > 20 } ?? false) {
                pendingSeek = nil
                seekStartedAt = nil
            }
            if elapsed > 0 { playbackStarted = true; loading = false }
            let reportedDuration = (player.media?.length.value?.doubleValue ?? 0) / 1000
            duration = reportedDuration > 0 ? reportedDuration : headerDuration
            seekable = indexedURL != nil || player.isSeekable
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
