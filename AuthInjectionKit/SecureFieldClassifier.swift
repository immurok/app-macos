import Foundation

/// 判断一个 AX 元素是不是密码输入框。纯函数，AX 读取由调用方完成。
///
/// 标准形态（AppKit / Catalyst / Chromium）：subrole 或 role 是 `AXSecureTextField`。
///
/// Qt 形态（Enpass 6.12 实测，2026-12-09）：role 是 `AXTextField`，**根本不提供 AXSubrole 属性**，
/// 只有 AXRoleDescription 是系统给安全文本框的那句话（Qt 在自己进程里调
/// `NSAccessibilityRoleDescription(textField, secureTextField)` 得到）。只认 subrole 的话，
/// 这类 App 的密码框永远识别不出来。
///
/// Qt 形态只在「没有 subrole」时才看角色描述：带了别的 subrole（如搜索框）说明该 App 会如实
/// 上报 subrole，不需要这条兜底。
public enum SecureFieldClassifier {
    public static let secureSubrole = "AXSecureTextField"

    /// 系统安全文本框角色描述的英文原文。没有任何 .lproj 的 App（Qt 应用通常如此）
    /// 不论系统语言都拿到这一句。
    public static let englishSecureRoleDescription = "secure text field"

    /// - Parameter secureRoleDescriptions: 认可的安全框角色描述（比较时忽略大小写和首尾空白）。
    ///   调用方传「英文原文 + 本进程语言下的系统描述」。
    public static func isSecureField(role: String?, subrole: String?, roleDescription: String?,
                                     secureRoleDescriptions: Set<String>) -> Bool {
        if subrole == secureSubrole || role == secureSubrole { return true }
        guard role == "AXTextField", (subrole ?? "").isEmpty,
              let desc = normalized(roleDescription), !desc.isEmpty else { return false }
        return secureRoleDescriptions.contains { normalized($0) == desc }
    }

    private static func normalized(_ s: String?) -> String? {
        s?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
