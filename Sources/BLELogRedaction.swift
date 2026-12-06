import Foundation

/// 收发日志的脱敏。immurok.log 是本用户任何进程都能读的普通文件，诊断页也会原样显示，
/// 所以含机密的字节不能落进去：
/// - KEY_WRITE 的条目数据（OTP 种子、API 密钥、SSH 条目）；
/// - KEY_READ 的返回（API 条目后半段是密钥明文）；
/// - OTP 验证码、指纹门放行后带回的数据；
/// - 0x21 指纹匹配帧的 HMAC（对同一枚指纹是固定值）。
/// 脱敏后仍保留命令号、状态字节和长度，够排查协议问题。
enum BLELogRedaction {
    private static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    private static func clipped(_ data: Data, keep: Int) -> String {
        guard data.count > keep else { return hex(data) }
        return hex(data.prefix(keep)) + " <\(data.count - keep)B redacted>"
    }

    /// 发出的包：`[cmd][len][payload...]`。
    static func tx(command: UInt8, packet: Data) -> String {
        // KEY_WRITE: [0x62][len][cat][idx][offset][data...]，只留头部。
        if command == ImmurokCommand.keyWrite.rawValue { return clipped(packet, keep: 5) }
        return hex(packet)
    }

    /// 收到的包。`inFlight` 是正在等应答的命令，`gateDataPending` 表示在等指纹门
    /// 放行后带数据的结果（OTP 验证码 / API 密钥）。
    static func rx(_ data: Data, inFlight: UInt8?, gateDataPending: Bool) -> String {
        guard let first = data.first else { return "" }
        // 指纹匹配通知 [0x21][page_id:2][hmac:8]。
        if first == 0x21 && data.count == 11 { return clipped(data, keep: 3) }
        switch inFlight {
        case ImmurokCommand.keyRead.rawValue, ImmurokCommand.keyOTPGet.rawValue:
            return clipped(data, keep: 1)
        case ImmurokCommand.getStatus.rawValue:
            // GET_STATUS 应答可能在第 10 字节起捎带一帧待处理的 0x21。
            if data.count >= 21, data[data.startIndex + 10] == 0x21 { return clipped(data, keep: 13) }
        default:
            break
        }
        // 没有命令在等、却在等门控数据：这一帧就是门控结果，状态字节之后是机密。
        if inFlight == nil && gateDataPending { return clipped(data, keep: 1) }
        return hex(data)
    }
}
