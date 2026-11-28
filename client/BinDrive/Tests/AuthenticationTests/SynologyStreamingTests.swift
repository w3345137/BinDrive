import Foundation
import Testing
@testable import BinDriveAuth

@Test("streaming multipart body preserves prefix, file, and suffix")
func streamingMultipartBody() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let source = directory.appendingPathComponent("payload.bin")
    let fileBytes = Data((0..<16_777).map { UInt8($0 % 251) })
    try fileBytes.write(to: source, options: .atomic)

    let prefix = Data("multipart-prefix\r\n".utf8)
    let suffix = Data("\r\nmultipart-suffix".utf8)
    let stream = MultipartBodyInputStream.make(prefix: prefix, contents: source, suffix: suffix)
    let delegate = StreamDelegateProbe()
    stream.delegate = delegate
    stream.open()
    defer { stream.close() }

    var actual = Data()
    var buffer = [UInt8](repeating: 0, count: 997)
    let expected = prefix + fileBytes + suffix
    let deadline = Date().addingTimeInterval(5)
    while actual.count < expected.count, Date() < deadline {
        let count = stream.read(&buffer, maxLength: buffer.count)
        #expect(count >= 0)
        if count == 0 {
            Thread.sleep(forTimeInterval: 0.002)
            continue
        }
        actual.append(buffer, count: count)
    }

    #expect(actual == expected)
}

@Test("File Station form bodies encode plus signs instead of treating them as spaces")
func fileStationFormBodyEncodesPlusSigns() {
    let body = String(
        data: SynologyFormEncoding.body([
            "file_path": "/share/OneDrive-Backup/current/osgb/Tile_+002_+001.jpg.bindrive-resumable-aabb.partial",
            "api": "SYNO.FileStation.MD5"
        ]),
        encoding: .utf8
    )
    #expect(body?.contains("Tile_%2B002_%2B001.jpg") == true)
    #expect(body?.contains("Tile_+002_") == false)
    #expect(body?.contains("file_path=/share/OneDrive-Backup/current/osgb/") == true)
    #expect(body?.contains("api=SYNO.FileStation.MD5") == true)
}

@Test("File Station unsafe filename characters are converted deterministically")
func fileStationSafeFilename() {
    #expect(
        SynologyNASService.fileStationSafeName(
            "8月13日G7313次南京南07:24开行程-电子发票.ofd"
        ) == "8月13日G7313次南京南07：24开行程-电子发票.ofd"
    )
    #expect(
        SynologyNASService.fileStationSafeName("a<b>c:d?e*f|g\\h\".ofd")
            == "a＜b＞c：d？e＊f｜g＼h＂.ofd"
    )
    #expect(SynologyNASService.fileStationSafeName("trailing. ") == "trailing.　")
}


private final class StreamDelegateProbe: NSObject, StreamDelegate {
    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {}
}

@Test("cancelled upload stops a full-pipe producer without a consumer")
func cancelStreamingProducer() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data(repeating: 0x5A, count: 4 * 1_024 * 1_024).write(to: path)
    defer { try? FileManager.default.removeItem(at: path) }
    let producer = MultipartBodyProducer(prefix: Data("prefix".utf8), contents: path, suffix: Data("suffix".utf8))
    producer.input.open()
    producer.start()
    try await Task.sleep(for: .milliseconds(30))
    producer.cancel()
    for _ in 0..<100 where !producer.isFinished { try await Task.sleep(for: .milliseconds(10)) }
    #expect(producer.isFinished)
}

@Test("scheduled task matching ignores localized action labels and enforces owner and permissions")
func scheduledTaskMatchingIsLocaleIndependent() throws {
    for action in ["Run: command", "运行: command"] {
        for (owner, enabled, canRun, expected) in [
            ("share", true, true, true), ("other", true, true, false),
            ("share", false, true, false), ("share", true, false, false)
        ] {
            let data = try JSONSerialization.data(withJSONObject: [
                "id": 16, "name": "BinDrive NAS Metadata Index v1", "owner": owner,
                "type": "script", "enable": enabled, "can_run": canRun, "action": action
            ])
            let task = try JSONDecoder().decode(SynologyScheduledTask.self, from: data)
            #expect(task.isEligible(account: "share") == expected)
        }
    }
}
