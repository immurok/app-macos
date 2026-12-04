// FirmwareUpdateKit/SleepAssertionPolicy.swift
import Foundation

/// 熄屏后 App 要不要阻止系统空闲睡眠。
///
/// 固件 1.9.2 之前，设备每 30 分钟测一次电量并可能发 BAS 通知。主机睡眠时
/// BLE 链路并不断开，HID 设备的通知会把整机唤醒并点亮屏幕。旧固件只能靠
/// 让 Mac 不睡来回避；1.9.2 起周期测量不再通知主机，Mac 可以正常睡眠。
public enum SleepAssertionPolicy {
    /// 周期电量测量不再通知主机的首个固件版本。
    public static let quietBatteryFirmware = FirmwareVersion("1.9.2")!

    /// - Parameter firmware: 最近一次从设备读到的版本串，可带 build 段
    ///   （"1.9.3.3482"）。nil 表示这台 Mac 从没连上过设备。
    /// - Returns: true 表示熄屏期间要持有防睡眠断言。
    public static func shouldHold(firmware: String?) -> Bool {
        // 从没连过设备：没有东西会来唤醒，不需要挡睡眠。
        guard let raw = firmware else { return false }
        let core = raw.split(separator: ".").prefix(3).joined(separator: ".")
        // 读到了但解析不了：按旧固件处理。
        guard let version = FirmwareVersion(core) else { return true }
        return version < quietBatteryFirmware
    }
}
