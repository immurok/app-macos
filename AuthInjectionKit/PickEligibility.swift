import Foundation

/// 准星所指元素的属主进程类别。
public enum PickHost: Equatable {
    /// 普通 App（含 Electron 类密码管理器桌面端）。
    case app
    /// 支持扩展条目的 Chromium 系浏览器（扩展 ID 固定，可稳定识别）。
    case extensionBrowser
    /// 其他浏览器（Safari / Firefox / 未收录的浏览器）：扩展地址不稳定或无签名钉，整体不支持。
    case otherBrowser
}

/// 元素上行链上最近的 AXWebArea 是什么内容。
public enum PickWebContext: Equatable {
    /// 上行链没有 AXWebArea（原生控件）。
    case none
    /// 浏览器扩展页面（chrome-extension:// 等）。
    case extensionPage
    /// 普通网页（http / https）。
    case webPage
    /// 其他 web 内容（file://、chrome://、读不到 URL 等）。
    case otherWebContent

    public static let extensionSchemes = ["chrome-extension://", "safari-web-extension://", "moz-extension://"]

    /// 按 AXWebArea 的 URL 归类。只在确实找到 AXWebArea 时调用；URL 读不到传 nil。
    public static func classify(webAreaURL: String?) -> PickWebContext {
        guard let url = webAreaURL?.lowercased(), !url.isEmpty else { return .otherWebContent }
        if extensionSchemes.contains(where: { url.hasPrefix($0) }) { return .extensionPage }
        if url.hasPrefix("http://") || url.hasPrefix("https://") { return .webPage }
        return .otherWebContent
    }
}

/// 拾取目标时的预检：准星所指元素能不能设为注入目标。
/// 判据与 `AuthContextDetector` 运行时的检测条件对齐：运行时永远命中不了的目标，在拾取时就拦下，
/// 免得用户存下一个不会生效的条目。
public enum PickEligibility: Equatable {
    case eligible
    /// 不是密码输入框（运行时只认 AXSecureTextField）。
    case notPasswordField
    /// 浏览器里的网页登录框：运行时一律拒绝注入（防止把密码写进任意网站）。
    case webPageField
    /// 属主是不支持的浏览器。
    case unsupportedBrowser
    /// 浏览器原生界面里的密码框，但不在 sheet 里：运行时的浏览器硬化判据会拒绝。
    case unsupportedPlacement

    /// - Parameters:
    ///   - containerRole: 上行最近的 AXSheet / AXWindow 的 role；链断了传 nil。
    public static func evaluate(host: PickHost, isSecureField: Bool,
                                web: PickWebContext, containerRole: String?) -> PickEligibility {
        // 不支持的浏览器先于「是不是密码框」判断：Safari 扩展弹窗的内容命中测试根本拿不到，
        // 报「不是密码框」会误导用户反复去点。
        if host == .otherBrowser { return .unsupportedBrowser }
        guard isSecureField else { return .notPasswordField }
        switch host {
        case .otherBrowser:
            return .unsupportedBrowser
        case .extensionBrowser:
            switch web {
            case .extensionPage: return .eligible
            case .webPage, .otherWebContent: return .webPageField
            case .none: return containerRole == "AXSheet" ? .eligible : .unsupportedPlacement
            }
        case .app:
            // 扩展页面却不在收录的浏览器里（未收录的 Chromium 分支）：没有签名钉，不支持。
            return web == .extensionPage ? .unsupportedBrowser : .eligible
        }
    }
}
