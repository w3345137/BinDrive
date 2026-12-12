import AVFoundation
import SwiftUI
import UIKit

/// 系统格式优先走硬件解码；编码不兼容时可切换扩展播放器。
struct PlayerView: View {
    let item: PlaybackItem
    @State private var useCompatibilityPlayer = false

    var body: some View {
        Group {
            if item.useVLC || useCompatibilityPlayer {
                #if canImport(MobileVLCKit)
                VLCPlayerView(item: item)
                #else
                ContentUnavailableView("需要扩展播放器", systemImage: "play.slash")
                #endif
            } else {
                NativePlayerView(item: item) {
                    #if canImport(MobileVLCKit)
                    useCompatibilityPlayer = true
                    #endif
                }
            }
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.black, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }
}

@MainActor final class NativePlaybackController: NSObject, ObservableObject {
    @Published var player: AVPlayer?
    @Published var playing = false
    @Published var loading = true
    @Published var error: String?
    @Published var elapsed: Double = 0
    @Published var duration: Double = 0

    private var itemObservation: NSKeyValueObservation?
    private var controlObservation: NSKeyValueObservation?
    private var startupBufferObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    private var isRemoteStream = false
    private let startupBufferSeconds = 2.5

    func start(url: URL) {
        stop()
        loading = true
        error = nil
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            self.error = "无法启用音频输出：\(error.localizedDescription)"
            loading = false
            return
        }

        isRemoteStream = url.scheme == "http" || url.scheme == "https"
        let assetItem = AVPlayerItem(asset: AVURLAsset(url: url))
        if isRemoteStream {
            assetItem.preferredForwardBufferDuration = startupBufferSeconds
        }
        let instance = AVPlayer(playerItem: assetItem)
        player = instance
        if isRemoteStream {
            startupBufferObservation = assetItem.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
                DispatchQueue.main.async { [weak self] in self?.startIfBuffered(item) }
            }
        }
        itemObservation = assetItem.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.player?.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    self.loading = false
                    let seconds = item.duration.seconds
                    self.duration = seconds.isFinite && seconds > 0 ? seconds : 0
                    self.startIfBuffered(item)
                case .failed:
                    self.loading = false
                    self.error = item.error?.localizedDescription ?? "此文件的音视频编码可能不受系统播放器支持。"
                default: break
                }
            }
        }
        controlObservation = instance.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.player === player else { return }
                self.playing = player.timeControlStatus == .playing
                self.loading = player.timeControlStatus == .waitingToPlayAtSpecifiedRate && self.error == nil
                if self.playing { self.startupBufferObservation = nil }
                else if let item = player.currentItem { self.startIfBuffered(item) }
            }
        }
        timeObserver = instance.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            let seconds = time.seconds
            let duration = instance.currentItem?.duration.seconds
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.elapsed = seconds.isFinite ? max(0, seconds) : 0
                if let duration, duration.isFinite, duration > 0 {
                    self.duration = duration
                }
            }
        }
        instance.play()
    }

    private func startIfBuffered(_ item: AVPlayerItem) {
        guard startupBufferObservation != nil, let player, player.currentItem === item,
              item.status == .readyToPlay, player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
        let position = item.currentTime()
        let buffered = item.loadedTimeRanges.map(\.timeRangeValue).contains { range in
            CMTimeRangeContainsTime(range, time: position) && (range.end - position).seconds >= startupBufferSeconds
        }
        if buffered {
            startupBufferObservation = nil
            player.playImmediately(atRate: 1)
        }
    }

    func stop() {
        startupBufferObservation = nil
        itemObservation = nil
        controlObservation = nil
        if let player, let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player?.pause()
        player = nil
        playing = false
        elapsed = 0
        duration = 0
    }

    func togglePlayback() {
        guard let player else { return }
        if playing { player.pause() } else { player.play() }
    }

    func seek(to seconds: Double) {
        guard let player, duration > 0 else { return }
        let target = max(0, min(duration, seconds))
        player.currentItem?.cancelPendingSeeks()
        let tolerance = isRemoteStream ? CMTime(seconds: 0.5, preferredTimescale: 600) : .zero
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance)
        elapsed = target
    }

    func skip(_ seconds: Double) { seek(to: elapsed + seconds) }
}

private final class NativeVideoSurface: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct NativeVideoCanvas: UIViewRepresentable {
    let player: AVPlayer?

    func makeUIView(context: Context) -> NativeVideoSurface {
        let view = NativeVideoSurface()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: NativeVideoSurface, context: Context) {
        view.playerLayer.player = player
    }
}

private struct NativePlayerView: View {
    let item: PlaybackItem
    let onTryCompatibility: () -> Void
    @StateObject private var controller = NativePlaybackController()
    @State private var dragTime: Double?

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                NativeVideoCanvas(player: controller.player)
                if controller.loading && controller.error == nil {
                    ProgressView("正在缓冲…").tint(.white).foregroundStyle(.white)
                }
                if let error = controller.error {
                    VStack(spacing: 12) {
                        ContentUnavailableView("无法播放", systemImage: "play.slash", description: Text(error))
                            .foregroundStyle(.white)
                        Button("重试播放") { controller.start(url: item.url) }
                            .buttonStyle(.borderedProminent)
                        #if canImport(MobileVLCKit)
                        Button("尝试兼容播放器", action: onTryCompatibility)
                            .buttonStyle(.bordered)
                        #endif
                    }.padding()
                }
            }
            PlaybackControls(
                playing: controller.playing,
                elapsed: controller.elapsed,
                duration: controller.duration,
                seekable: controller.duration > 0,
                pendingSeek: nil,
                dragTime: $dragTime,
                toggle: controller.togglePlayback,
                skip: controller.skip,
                seek: controller.seek
            )
        }
        .background(.black)
        .onAppear { controller.start(url: item.url) }
        .onDisappear { controller.stop() }
    }
}

/// Both decoder paths use the same controls below the picture, never over its centre.
struct PlaybackControls: View {
    let playing: Bool
    let elapsed: Double
    let duration: Double
    let seekable: Bool
    let pendingSeek: Double?
    @Binding var dragTime: Double?
    let toggle: () -> Void
    let skip: (Double) -> Void
    let seek: (Double) -> Void

    var body: some View {
        VStack(spacing: 8) {
            Slider(value: Binding(
                get: { min(max(dragTime ?? pendingSeek ?? elapsed, 0), max(duration, 1)) },
                set: { dragTime = $0 }
            ), in: 0...max(duration, 1), onEditingChanged: { editing in
                if !editing, let dragTime { seek(dragTime); self.dragTime = nil }
            })
            .disabled(!seekable)
            .accessibilityLabel("播放进度")
            if let pendingSeek {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在定位到 \(formatTime(pendingSeek))")
                }
                .font(.caption)
                .foregroundStyle(.white.opacity(0.8))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Text(formatTime(elapsed)).monospacedDigit()
                Spacer()
                Button { skip(-15) } label: { Image(systemName: "gobackward.15") }
                    .disabled(!seekable)
                    .accessibilityLabel("后退 15 秒")
                Button(action: toggle) {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .frame(width: 56, height: 44)
                }
                .accessibilityLabel(playing ? "暂停" : "播放")
                Button { skip(15) } label: { Image(systemName: "goforward.15") }
                    .disabled(!seekable)
                    .accessibilityLabel("前进 15 秒")
                Spacer()
                Text(formatTime(duration)).monospacedDigit()
            }
            .font(.title3)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .background(Color(white: 0.1))
    }

    private func formatTime(_ seconds: Double) -> String {
        let value = max(0, Int(seconds.isFinite ? seconds : 0))
        let hours = value / 3600
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, (value / 60) % 60, value % 60)
            : String(format: "%02d:%02d", value / 60, value % 60)
    }
}
