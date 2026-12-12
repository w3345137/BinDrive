import AVFoundation
import Foundation
import Network
import XCTest
@testable import BinDriveMobile
#if canImport(MobileVLCKit)
import MobileVLCKit
import UIKit
#endif

/// 用真实 127.0.0.1 HTTP Range 流验证播放器，而非只测试扩展名分流。
private final class LocalRangeHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let payload: Data
    private let contentType: String
    private let statusCode: Int
    private let queue = DispatchQueue(label: "bindrive.tests.media-stream")
    private let lock = NSLock()
    private var readyPort: UInt16?

    init(payload: Data, contentType: String, statusCode: Int = 200) throws {
        self.payload = payload
        self.contentType = contentType
        self.statusCode = statusCode
        listener = try NWListener(using: .tcp, on: .any)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            self.lock.withLock { self.readyPort = self.listener.port?.rawValue }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.serve(connection, accumulated: Data())
        }
        listener.start(queue: queue)
    }

    func url(filename: String) async throws -> URL {
        for _ in 0..<50 {
            let port = lock.withLock { readyPort }
            if let port { return URL(string: "http://127.0.0.1:\(port)/\(filename)")! }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NSError(domain: "BinDriveTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "本地测试服务器未启动"])
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection, accumulated: Data) {
        connection.start(queue: queue)
        receive(connection, accumulated: accumulated)
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, error in
            guard let self else { connection.cancel(); return }
            var bytes = accumulated
            if let data { bytes.append(data) }
            if bytes.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.respond(connection, request: String(decoding: bytes, as: UTF8.self))
            } else if done || error != nil || bytes.count > 16 * 1024 {
                connection.cancel()
            } else {
                self.receive(connection, accumulated: bytes)
            }
        }
    }

    private func respond(_ connection: NWConnection, request: String) {
        if statusCode != 200 {
            let response = "HTTP/1.1 \(statusCode) Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let head = request.hasPrefix("HEAD ")
        let rangeLine = request.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("range: bytes=") }
        let rangeText = rangeLine?.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""
        let bounds = rangeText.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let start = Int(bounds.first ?? "") ?? 0
        let requestedEnd = bounds.count > 1 ? Int(bounds[1]) : nil
        let end = min(payload.count - 1, requestedEnd ?? payload.count - 1)
        guard start >= 0, start <= end else { connection.cancel(); return }
        let ranged = rangeLine != nil
        let body = head ? Data() : payload.subdata(in: start..<(end + 1))
        var headers = "HTTP/1.1 \(ranged ? "206 Partial Content" : "200 OK")\r\n"
        headers += "Content-Type: \(contentType)\r\n"
        headers += "Content-Length: \(end - start + 1)\r\n"
        headers += "Accept-Ranges: bytes\r\n"
        if ranged { headers += "Content-Range: bytes \(start)-\(end)/\(payload.count)\r\n" }
        headers += "Connection: close\r\n\r\n"
        connection.send(content: Data(headers.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }
}

@MainActor final class LocalStreamPlaybackTests: XCTestCase {
    func testStreamProbeChecksNASResponseBeforePlayback() async throws {
        let available = try LocalRangeHTTPServer(payload: Data("video".utf8), contentType: "video/mp4")
        defer { available.stop() }
        let availableURL = try await available.url(filename: "movie.mp4")
        try await AppModel.verifyStream(availableURL)

        let unavailable = try LocalRangeHTTPServer(payload: Data("video".utf8), contentType: "video/mp4", statusCode: 502)
        defer { unavailable.stop() }
        let unavailableURL = try await unavailable.url(filename: "movie.mp4")
        do {
            try await AppModel.verifyStream(unavailableURL)
            XCTFail("上游失联时不应进入播放器")
        } catch {
            XCTAssertEqual(error.localizedDescription, "NAS 视频流返回 HTTP 502")
        }
    }

    func testAVPlayerOpensLoopbackMP4() async throws {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "generated-h264", withExtension: "mp4"))
        let server = try LocalRangeHTTPServer(payload: Data(contentsOf: sample), contentType: "video/mp4")
        defer { server.stop() }
        let url = try await server.url(filename: "generated-h264.mp4")
        let controller = NativePlaybackController()
        controller.start(url: url)
        defer { controller.stop() }
        XCTAssertEqual(controller.player?.currentItem?.preferredForwardBufferDuration ?? 0, 2.5, accuracy: 0.01)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
        let audioTracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        XCTAssertFalse(audioTracks.isEmpty, "MP4 流应含有可识别的音轨")
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if (controller.player?.currentTime().seconds ?? 0) > 0.25 { return }
            if controller.player?.currentItem?.status == .failed {
                XCTFail("AVPlayer 本地流失败：\(controller.player?.currentItem?.error?.localizedDescription ?? "未知错误")")
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTFail("AVPlayer 未开始播放本地 Range 流")
    }

    #if canImport(MobileVLCKit)
    func testVLCOpensLoopbackRMVB() async throws {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "generated-rv20", withExtension: "rmvb"))
        let server = try LocalRangeHTTPServer(payload: Data(contentsOf: sample), contentType: "application/vnd.rn-realmedia-vbr")
        defer { server.stop() }
        let url = try await server.url(filename: "generated-rv20.rmvb")
        let player = VLCMediaPlayer()
        let drawable = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        player.drawable = drawable
        player.media = VLCMedia(url: url)
        player.play()
        defer { player.stop(); player.drawable = nil }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if player.isPlaying && (player.time.value?.intValue ?? 0) > 0 { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTFail("VLC 未开始播放本地 RMVB Range 流，状态：\(player.state.rawValue)")
    }

    func testVLCSeeksLoopbackRMVBByAbsoluteTime() async throws {
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "local-rv40", withExtension: "rmvb"))
        let server = try LocalRangeHTTPServer(payload: Data(contentsOf: sample), contentType: "application/vnd.rn-realmedia-vbr")
        defer { server.stop() }
        let player = VLCMediaPlayer()
        player.drawable = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        player.media = VLCMedia(url: try await server.url(filename: "local-rv40.rmvb"))
        player.play()
        defer { player.stop(); player.drawable = nil }
        let initialDeadline = Date().addingTimeInterval(10)
        while Date() < initialDeadline && (player.time.value?.doubleValue ?? 0) < 1000 {
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertTrue(player.isSeekable, "HTTP Range 流应允许拖动进度")
        player.time = VLCTime(number: NSNumber(value: 75_000))
        let seekDeadline = Date().addingTimeInterval(12)
        while Date() < seekDeadline {
            let seconds = (player.time.value?.doubleValue ?? 0) / 1000
            if player.isPlaying && seconds >= 65 && seconds <= 90 { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTFail("RMVB 绝对时间跳转后未恢复播放，位置：\(player.time.value?.doubleValue ?? -1)ms")
    }
    #endif
}
