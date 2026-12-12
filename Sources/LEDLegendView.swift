import SwiftUI

/// 设备指示灯说明，Device 页的测试按钮旁和指纹调试页共用。
struct LEDLegendView: View {
    /// 设备指示灯说明：绿(扫描) → 蓝(比对)，之后两路并列：○(抬指) → 蓝(成功)/红(失败)，或 2s → 白(锁屏)。
    /// 灯条画成长扁形，和设备上那条灯的形状一致。
    var body: some View {
        HStack(spacing: 5) {
            ledItem(.green, "led.legend.scan")
            ledArrow
            ledItem(.blue, "led.legend.matching")
            ledArrow
            // 比对之后分两路：抬指出结果，或继续按住 2 秒锁屏。
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    // 抬指不是灯色，用空心圆圈表示
                    ledFingerItem(filled: false, "led.legend.lift")
                    ledArrow
                    ledItem(.blue, "led.legend.success")
                    Text("/").foregroundColor(.secondary)
                    ledItem(.red, "led.legend.failed")
                }
                HStack(spacing: 5) {
                    // 实心圆 = 手指按住，与上一行的空心圆（抬起）对应
                    ledFingerItem(filled: true, "led.legend.hold")
                    ledArrow
                    ledItem(.white, "led.legend.lock")
                }
            }
        }
        .font(.caption2)
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    /// 抬起/按住两行的首列。两个文案都隐形垫在底下撑宽度，
    /// 这样不管哪种语言，两行后面的箭头都落在同一列。
    private func ledFingerItem(filled: Bool, _ key: String) -> some View {
        HStack(spacing: 3) {
            Group {
                if filled {
                    Circle().fill(Color.secondary)
                } else {
                    Circle().strokeBorder(Color.secondary, lineWidth: 1)
                }
            }
            .frame(width: 8, height: 8)
            ZStack(alignment: .leading) {
                Text("led.legend.lift".localized).hidden()
                Text("led.legend.hold".localized).hidden()
                Text(key.localized).foregroundColor(.secondary)
            }
        }
    }

    private var ledArrow: some View {
        Image(systemName: "arrow.right")
            .font(.system(size: 7, weight: .semibold))
            .foregroundColor(.secondary.opacity(0.6))
    }

    private func ledItem(_ color: Color, _ key: String) -> some View {
        HStack(spacing: 3) {
            Capsule()
                .fill(color)
                .frame(width: 16, height: 5)
                // 白灯在浅色背景上要靠描边才看得见
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.5))
                .shadow(color: color.opacity(0.6), radius: 1.5)
            Text(key.localized).foregroundColor(.secondary)
        }
    }
}
