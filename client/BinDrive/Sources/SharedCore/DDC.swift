import Foundation

/// DDC/CI 协议包的纯构造与解析。硬件 I2C 读写由调用方完成；
/// 这里只处理字节布局与校验，全部可单测。
///
/// 协议要点：主机经 I2C 地址 0x6E（7 位 0x37）发命令、从 0x6F 读应答；
/// 亮度/音量等特性用 VCP 码寻址（亮度 0x10）。
public enum DDC {
    /// VCP 特性码
    public enum VCP: UInt8, Sendable {
        case brightness = 0x10
        case contrast = 0x12
        case volume = 0x62
    }

    /// IOAVService 的 I2C offset 已经传入 0x51，数据体不能再包含该字节。
    /// 读 VCP：0x82 0x01 <vcp> <chk>。标准包校验含 I2C 写地址 0x6E
    /// 与单独传给 IOAVService 的源地址 0x51。部分 Apple Silicon
    /// IOAVService/显示器组合只接受不含 0x51 的读取校验；探测时尝试两者。
    public static func readCommand(_ vcp: VCP, checksumIncludesSource: Bool = true) -> [UInt8] {
        let body: [UInt8] = [0x82, 0x01, vcp.rawValue]
        let address: UInt8 = checksumIncludesSource ? (0x6E ^ 0x51) : 0x6E
        return body + [checksum(address: address, body: body)]
    }

    /// 写 VCP：0x84 0x03 <vcp> <hi> <lo> <chk>；校验含 offset 0x51。
    public static func setCommand(_ vcp: VCP, value: UInt16) -> [UInt8] {
        let body: [UInt8] = [0x84, 0x03, vcp.rawValue, UInt8(value >> 8), UInt8(value & 0xFF)]
        return body + [checksum(address: 0x6E ^ 0x51, body: body)]
    }

    /// 将 0...1 的滑块位置映射到显示器报告的 VCP 上限。
    /// 部分显示器的上限不是 100，写入固定百分数会造成亮度错位。
    public static func scaledValue(_ fraction: Double, maximum: UInt16) -> UInt16? {
        guard fraction.isFinite, maximum > 0 else { return nil }
        let clamped = min(1, max(0, fraction))
        return UInt16((clamped * Double(maximum)).rounded())
    }

    public static func checksum(address: UInt8, body: [UInt8]) -> UInt8 {
        body.reduce(address, ^)
    }

    /// 读应答（11~12 字节）：0x6E 0x88 0x02 <result> <vcp> <type> <maxHi> <maxLo> <curHi> <curLo> <chk>
    public struct ReadReply: Equatable, Sendable {
        public let vcp: UInt8
        public let maximum: UInt16
        public let current: UInt16
    }

    /// 解析读应答。校验失败宽容放行（部分显示器校验实现不规范），
    /// 但结构字节（0x6E / 0x02 类型）不对就拒收。
    public static func parseReadReply(_ bytes: [UInt8], expected vcp: VCP) -> ReadReply? {
        guard bytes.count >= 11,
              bytes[0] == 0x6E,
              bytes[2] == 0x02,
              bytes[3] == 0x00, // result code 0 = 成功
              bytes[4] == vcp.rawValue else { return nil }
        return ReadReply(
            vcp: bytes[4],
            maximum: UInt16(bytes[6]) << 8 | UInt16(bytes[7]),
            current: UInt16(bytes[8]) << 8 | UInt16(bytes[9])
        )
    }
}
