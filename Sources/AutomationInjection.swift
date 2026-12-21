import AppKit
import ApplicationServices
import AuthInjectionKit

/// Automation 条目的「注入 + 提交」步骤。真实指纹路径（AppDelegate.handleFingerprintMatch）和
/// Automation 页的测试按钮（AutomationTester）共用这一份，测试跑的就是真实路径的代码。
enum AutomationInjection {

    /// 把条目的密码注入已识别的密码框并按条目策略提交。条目没存密码返回 false（未做任何输入）。
    @MainActor @discardableResult
    static func injectSecret(item: AutomationItem, field: AXUIElement, sheet: AXUIElement) -> Bool {
        guard let pw = ImmurokSecurity.shared.loadSecret(service: item.secretService) else { return false }
        LogManager.shared.log("[inject] secure field (\(item.name)) strategy=\(item.submitStrategy)")
        let isWeb = (item.submitStrategy == .rightArrow || item.submitStrategy == .belowButton)
        // 1Password 8.12.50 起一到前台就弹系统 Touch ID 框（coreautha，带「使用 Mac 密码…」），
        // 它抢走键盘焦点。框在场时交给系统框流程：填 Mac 登录密码，不往 App 里写。
        if isWeb, handOffToLocalAuth(reason: item.name) { return true }
        let injector = AuthInjector()
        injector.focus(field)
        // 注入前记下置灰的按钮：注入后变可用的那个就是提交键（见 AuthInjector.submit）。
        let armed = item.submitStrategy == .generic ? injector.disabledButtons(in: sheet) : []
        injector.inject(pw, into: field)
        // rightArrow(1Password) / belowButton(Bitwarden) 是 Chromium 网页表单：需专用提交
        //（鼠标点击解锁按钮，SEI 拦回车、AXPress 空操作）+ 稍长延时；Apple 原生框走通用 submit。
        DispatchQueue.main.asyncAfter(deadline: .now() + (isWeb ? 0.3 : 0.15)) {
            // 1Password 8.12.50 起忽略 kAXValue 写入（返回成功、框仍为空、解锁键仍是「Unlock using Touch ID」），
            // 但它一到前台就弹系统 Touch ID 框（coreautha）。所以：读回为空 → 把 App 调到前台，
            // 等最多 1.5s 让框出现，交给系统框流程填 Mac 登录密码。框没出现就放弃，不点任何按钮。
            if isWeb, injector.characterCount(of: field) == 0 {
                guard injector.bringToFront(owning: field) != nil else {
                    LogManager.shared.log("[inject] \(item.name): value write ignored, app could not be brought to front → skip")
                    return
                }
                @MainActor func awaitSystemPrompt(_ attempt: Int) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        if handOffToLocalAuth(reason: item.name) { return }
                        if attempt < 14 { awaitSystemPrompt(attempt + 1); return }
                        LogManager.shared.log("[inject] \(item.name): value write ignored and no system Touch ID prompt appeared → skip")
                    }
                }
                awaitSystemPrompt(0)
                return
            }
            switch item.submitStrategy {
            case .rightArrow:  injector.submitOnePassword(field: field, container: sheet)
            case .belowButton: injector.submitBitwarden(field: field, container: sheet)
            default:           injector.submit(container: sheet, field: field, armedCandidates: armed)
            }
        }
        return true
    }

    /// 系统 LocalAuthentication 框（coreautha）在场时代为处理：Touch ID 页按「使用密码…」后等密码页，
    /// 密码页直接填 Mac 登录密码并提交。需「Touch ID auto-fill」内置条目开启且存有登录密码。
    /// 框在场就返回 true（即使因条目关闭/无密码而跳过），调用方不再往 App 里输入。
    @MainActor @discardableResult
    static func handOffToLocalAuth(reason: String) -> Bool {
        let dialog = AuthContextDetector().localAuthDialog()
        switch dialog {
        case .notPresent: return false
        case .untrusted:
            LogManager.shared.log("[inject] \(reason): system auth prompt failed signing check → skip")
            return true
        default: break
        }
        guard AutomationStore.shared.enabledItems().contains(where: { $0.isTouchIDAutoFill }) else {
            LogManager.shared.log("[inject] \(reason): system Touch ID prompt, but Touch ID auto-fill is disabled → skip")
            return true
        }
        guard let pw = ImmurokSecurity.shared.loadPassword() else {
            LogManager.shared.log("[inject] \(reason): system Touch ID prompt, no stored login password → skip")
            return true
        }
        switch dialog {
        case .ready(let field, let window):
            LogManager.shared.log("[inject] \(reason): system password prompt → fill Mac login password")
            injectLocalAuthPassword(pw, field: field, window: window)
        case .touchID(let button):
            let err = AXUIElementPerformAction(button, kAXPressAction as CFString)
            LogManager.shared.log("[inject] \(reason): system Touch ID prompt → press 'Use Password…' (AXError=\(err.rawValue))")
            if err == .success { awaitLocalAuthPasswordField(pw) { _ in } }
        default: break
        }
        return true
    }

    /// 向 coreautha 密码页注入登录密码并点默认按钮。
    static func injectLocalAuthPassword(_ pw: String, field: AXUIElement, window: AXUIElement) {
        let injector = AuthInjector()
        injector.focus(field)
        injector.inject(pw, into: field)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            injector.submit(container: window, field: field)
        }
    }

    /// 按下「使用密码…」后轮询密码框出现（实测 <300ms 原地切换），出现即注入。
    /// 每 100ms 一次、最多 1.5s；超时或对话框消失/签名不过则放弃，不做任何输入。
    /// `completion(true)` 在注入那一刻回调，`false` 表示放弃。
    static func awaitLocalAuthPasswordField(_ pw: String, attempt: Int = 0, completion: @escaping (Bool) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            switch AuthContextDetector().localAuthDialog() {
            case .ready(let field, let window):
                let ms = (attempt + 1) * 100
                Task { @MainActor in
                    LogManager.shared.log("LocalAuthentication password page ready (+\(ms)ms) → inject login password")
                }
                completion(true)
                injectLocalAuthPassword(pw, field: field, window: window)
            case .touchID where attempt < 14:
                awaitLocalAuthPasswordField(pw, attempt: attempt + 1, completion: completion)
            default:
                Task { @MainActor in
                    LogManager.shared.log("LocalAuthentication password page did not appear → give up")
                }
                completion(false)
            }
        }
    }
}
