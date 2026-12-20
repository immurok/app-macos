/// LocalAuthentication 认证框（coreautha `authentication_ui` 容器）里一个节点的最小可判定信息。
/// 只记结构与按钮/图标标题，**从不**读取任何字段的 value（密码框内容不会进入这里）。
public struct LocalAuthNodeInfo: Equatable {
    public let role: String?
    public let subrole: String?
    public let identifier: String?
    public let title: String?
    public init(role: String?, subrole: String? = nil, identifier: String? = nil, title: String? = nil) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
    }
}

/// 识别 LocalAuthentication 认证框当前停在哪一页，纯逻辑、可单测。
///
/// 背景：Touch ID 页是 touchid 图标 + [使用密码…, 取消]。附近有已解锁的 Apple Watch 时，
/// 系统换成「连按 Apple Watch 侧边按钮」页——没有 touchid 图标，原先的识别规则因此认不出，
/// 指纹触摸被当成"无认证框"丢弃，只能手动点「输入密码」（issue: Watch prompt + immurok）。
///
/// 规则（依序）：
/// 1. 有安全密码框 → `.passwordPage`。
/// 2. 原有 Touch ID 规则（语言无关）：touchid 图标 + 恰好两个按钮 → 取第一个。行为不变。
/// 3. 其余生物识别/Watch 页：按钮里排除"取消"（AXCancelButton 或取消类标题），
///    **恰好剩一个**才认作「使用密码…」。剩 0 个 = 该请求不允许密码回退；剩多个 = 未知变体，
///    都不猜（误按取消只会关掉认证框，但仍不该发生）。
public enum LocalAuthPageClassifier {
    public enum Page: Equatable {
        case passwordPage
        /// 需要先按此下标（在传入的 nodes 中）的按钮切到密码页。
        case biometricPage(passwordButtonIndex: Int)
        case unknown
    }

    public static func classify(_ nodes: [LocalAuthNodeInfo]) -> Page {
        if nodes.contains(where: { $0.subrole == "AXSecureTextField" || $0.role == "AXSecureTextField" }) {
            return .passwordPage
        }
        let buttons = nodes.indices.filter { nodes[$0].role == "AXButton" }
        if buttons.count == 2,
           nodes.contains(where: { $0.role == "AXImage" && $0.identifier == "touchid" }) {
            return .biometricPage(passwordButtonIndex: buttons[0])
        }
        let nonCancel = buttons.filter { i in
            nodes[i].subrole != "AXCancelButton" && !MainButtonSelector.isCancelTitle(nodes[i].title)
        }
        // 必须确有被排除的取消按钮：否则（如标题读不到/未知语言）无法确认剩下的那个不是取消。
        if nonCancel.count == 1, buttons.count >= 2 {
            return .biometricPage(passwordButtonIndex: nonCancel[0])
        }
        return .unknown
    }
}
