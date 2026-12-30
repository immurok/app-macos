import AppKit
import ApplicationServices
import AuthInjectionKit
import Foundation

/// 目标进程 AX 响应性探测。
///
/// 被模态对话框同步阻塞的进程对任何 AX 查询都不回话，每次调用要等到系统超时才失败
///（实测 1.5 s/次）。典型例子：Chrome 弹出「填充密码」授权框时 UI 线程卡在
/// AuthorizationCopyRights 里，直到用户关掉对话框。在这种进程的 AX 树上遍历，
/// 每个条目至少撞两次超时，主动指纹路径会被拖住数秒、回车迟迟发不出去。
///
/// 因此所有「创建目标进程 AX 元素然后遍历」的入口都先经这里：用短超时查一次 AXRole，
/// 不响应就返回 nil，调用方跳过该进程（本次触摸退回常规流程，不做注入）。
enum AXAppProbe {
    /// 正常进程回 AXRole 只要 0-5 ms（刚唤醒时几十 ms），0.2 s 余量充足。
    static let probeTimeout: Float = 0.2

    /// 返回可正常响应的应用 AX 元素；不响应返回 nil 并记日志。
    static func responsiveApplication(pid: pid_t, tag: String) -> AXUIElement? {
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, probeTimeout)
        var v: CFTypeRef?
        let t0 = CFAbsoluteTimeGetCurrent()
        let err = AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &v)
        // 探测只对这一个元素用短超时；后续遍历恢复全局默认，避免慢但正常的进程误判。
        AXUIElementSetMessagingTimeout(el, 0)
        guard err == .success else {
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            let msg = "[ax] \(tag) pid=\(pid) unresponsive err=\(err.rawValue) \(ms)ms → skip"
            Task { @MainActor in LogManager.shared.log(msg) }
            return nil
        }
        return el
    }

    static func frontmostWindow(owning field: AXUIElement) -> AXUIElement? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(field, &pid) == .success,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return focusedWindow(of: AXUIElementCreateApplication(pid))
    }

    static func focusedWindow(of application: AXUIElement) -> AXUIElement? {
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return (window as! AXUIElement)
    }

    /// 单次检测里对一个目标进程做下行遍历的总时长上限（秒）。
    /// AX 查询由**目标 App 的主线程**同步应答：遍历期间用户正在打字的那个 App 会停止处理按键，
    /// 结束后积压的按键一次性吐出（用户感知为「卡顿后突然蹦出一串字」，对韩文等组字输入法
    /// 还会造成漏字/重复）。超时即放弃并按「未命中」处理（fail-closed，不注入）。
    static let scanTimeBudget: CFAbsoluteTime = 1.0
}

/// 一次 IPC 读回 role / subrole / roleDescription / children。逐个读取是多次 IPC，每次都要占用
/// 目标 App 主线程；合并后遍历同样规模的 AX 树，对目标 App 的打扰降到约 1/3。
enum AXNode {
    struct Snapshot {
        let role: String?
        let subrole: String?
        let roleDescription: String?
        let children: [AXUIElement]

        /// 是不是密码输入框（含 Qt 那种不带 subrole 的，见 SecureFieldClassifier）。
        var isSecureField: Bool {
            SecureFieldClassifier.isSecureField(role: role, subrole: subrole, roleDescription: roleDescription,
                                                secureRoleDescriptions: AXSecureField.roleDescriptions)
        }
    }

    private static let attributes = [kAXRoleAttribute, kAXSubroleAttribute,
                                     kAXRoleDescriptionAttribute, kAXChildrenAttribute] as CFArray

    static func snapshot(_ el: AXUIElement) -> Snapshot {
        var values: CFArray?
        // options 为空（非 stopOnError）：缺失的属性在结果数组里以 AXValue(error) 占位，
        // 下面的 as? 转换自然得到 nil / 空数组。
        guard AXUIElementCopyMultipleAttributeValues(el, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let arr = values as? [AnyObject], arr.count == 4 else {
            return Snapshot(role: nil, subrole: nil, roleDescription: nil, children: [])
        }
        return Snapshot(role: arr[0] as? String,
                        subrole: arr[1] as? String,
                        roleDescription: arr[2] as? String,
                        children: (arr[3] as? [AXUIElement]) ?? [])
    }
}

/// 单个元素的密码框判定。检测、拾取共用这一处，保证「拾取时能选的，运行时也认得出」。
enum AXSecureField {
    /// 认可的安全框角色描述：英文原文 + 本进程语言下系统给的那一句。
    /// Qt 应用（Enpass）不上报 subrole，只能靠这句话认；它在自己进程里取系统文案，没有 .lproj 的
    /// App 恒为英文，带 .lproj 的跟随系统语言（与本进程同语言时由第二项覆盖）。
    static let roleDescriptions: Set<String> = {
        var set: Set<String> = [SecureFieldClassifier.englishSecureRoleDescription]
        if let local = NSAccessibility.Role.textField.description(with: .secureTextField) { set.insert(local) }
        return set
    }()

    static func matches(_ el: AXUIElement) -> Bool {
        AXNode.snapshot(el).isSecureField
    }
}
