import XCTest
@testable import BinDriveCore

final class DDCTests: XCTestCase {
    func testReadCommandLayoutAndChecksum() {
        let command = DDC.readCommand(.brightness)
        // VESA DDC/CI 1.1 Get VCP request: 6E 51 82 01 10 AC.
        let expectedChecksum = UInt8(0x6E) ^ 0x51 ^ 0x82 ^ 0x01 ^ 0x10
        XCTAssertEqual(command, [0x82, 0x01, 0x10, expectedChecksum])
        XCTAssertEqual(expectedChecksum, 0xAC)
    }

    func testReadCommandIOAVCompatibilityChecksum() {
        // Apple Silicon IOAVService 上的另一种读取约定省略源地址 0x51。
        XCTAssertEqual(DDC.readCommand(.brightness, checksumIncludesSource: false),
                       [0x82, 0x01, 0x10, 0xFD])
    }

    func testSetCommandLayoutAndChecksum() {
        let command = DDC.setCommand(.brightness, value: 44)
        XCTAssertEqual(command.dropLast(), [0x84, 0x03, 0x10, 0x00, 0x2C])
        XCTAssertEqual(command.last, UInt8(0x6E) ^ 0x51 ^ 0x84 ^ 0x03 ^ 0x10 ^ 0x00 ^ 0x2C)
    }

    func testSetCommandHighByte() {
        let command = DDC.setCommand(.brightness, value: 300)
        XCTAssertEqual(command[3], 0x01)
        XCTAssertEqual(command[4], 0x2C)
    }

    func testBrightnessScaleUsesMonitorReportedMaximum() {
        XCTAssertEqual(DDC.scaledValue(0.5, maximum: 100), 50)
        XCTAssertEqual(DDC.scaledValue(0.5, maximum: 255), 128)
        XCTAssertEqual(DDC.scaledValue(1, maximum: 255), 255)
        XCTAssertEqual(DDC.scaledValue(-1, maximum: 255), 0)
        XCTAssertNil(DDC.scaledValue(.nan, maximum: 255))
        XCTAssertNil(DDC.scaledValue(0.5, maximum: 0))
    }

    func testParseReadReplyValid() {
        // 0x6E 0x88 0x02 0x00 0x10 0x00 max=100 cur=44 chk
        let reply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x2C, 0x00]
        let parsed = DDC.parseReadReply(reply, expected: .brightness)
        XCTAssertEqual(parsed?.maximum, 100)
        XCTAssertEqual(parsed?.current, 44)
    }

    func testParseReadReplyRejectsWrongVCP() {
        let reply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x12, 0x00, 0x00, 0x64, 0x00, 0x2C, 0x00]
        XCTAssertNil(DDC.parseReadReply(reply, expected: .brightness))
    }

    func testParseReadReplyRejectsShortAndMalformed() {
        XCTAssertNil(DDC.parseReadReply([0x6E, 0x88], expected: .brightness))
        XCTAssertNil(DDC.parseReadReply(
            [0x6E, 0x88, 0x02, 0x01, 0x10, 0x00, 0x00, 0x64, 0x00, 0x2C, 0x00],
            expected: .brightness
        ), "result code 非 0 应拒收")
    }
}
