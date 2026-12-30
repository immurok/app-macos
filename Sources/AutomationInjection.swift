import AppKit
import ApplicationServices
import AuthInjectionKit

/// Automation 条目的「注入 + 提交」步骤。真实指纹路径（AppDelegate.handleFingerprintMatch）和
/// Automation 页的测试按钮（AutomationTester）共用这一份，测试跑的就是真实路径的代码。
enum AutomationInjection {

    enum Result { case submitting(Task<Bool, Never>), noSecret, cancelled }

    /// A changed target consumes the gesture without scheduling a submission.
    @MainActor @discardableResult
    static func injectSecret(item: AutomationItem, field: AXUIElement, sheet: AXUIElement) -> Result {
        guard let pw = ImmurokSecurity.shared.loadSecret(service: item.secretService) else { return .noSecret }
        LogManager.shared.log("[inject] secure field (\(item.name)) strategy=\(item.submitStrategy)")
        var injector = AuthInjector()
        if item.requiresFrontmostTarget {
            guard let window = AXAppProbe.frontmostWindow(owning: field) else { return .cancelled }
            injector.mayPostInput = {
                guard let current = AXAppProbe.frontmostWindow(owning: field) else { return false }
                return CFEqual(window, current)
            }
        }
        func targetIsCurrent() -> Bool {
            AuthContextDetector().targetIsCurrent(item: item, field: field, container: sheet)
        }
        func selectedButton() -> AXUIElement? {
            guard let target = item.buttonTarget,
                  let scope = AXButtonTarget.scope(of: field),
                  let focused = AXAppProbe.frontmostWindow(owning: field),
                  let window = AXButtonTarget.attribute(field, kAXWindowAttribute),
                  CFEqual(window, focused),
                  item.targetKind != .browserExtension || CFEqual(scope, sheet),
                  let button = AXButtonTarget.resolve(target, in: scope, field: field,
                                                      fieldID: item.fieldAXIdentifier),
                  let buttonWindow = AXButtonTarget.attribute(button, kAXWindowAttribute),
                  CFEqual(window, buttonWindow) else { return nil }
            return button
        }
        if item.submitStrategy == .pressButton && selectedButton() == nil { return .cancelled }
        // 注入前记下置灰的按钮：注入后变可用的那个就是提交键（见 AuthInjector.submit）。
        let armed = item.submitStrategy == .generic ? injector.disabledButtons(in: sheet) : []
        guard targetIsCurrent() else { return .cancelled }
        injector.focus(field, allowMouseFallback: !item.requiresFrontmostTarget)
        guard injector.mayPostInput(), injector.inject(pw, into: field) == .success else { return .cancelled }
        // rightArrow(1Password) / belowButton(Bitwarden) 是 Chromium 网页表单：需专用提交
        //（鼠标点击解锁按钮，SEI 拦回车、AXPress 空操作）+ 稍长延时；Apple 原生框走通用 submit。
        let isWeb = (item.submitStrategy == .rightArrow || item.submitStrategy == .belowButton)
        return .submitting(Task { @MainActor in
            try? await Task.sleep(nanoseconds: isWeb ? 300_000_000 : 150_000_000)
            guard !Task.isCancelled, injector.mayPostInput(), targetIsCurrent() else { return false }
            switch item.submitStrategy {
            case .pressButton:
                guard let button = selectedButton(),
                      (AXButtonTarget.attribute(button, kAXEnabledAttribute) as? Bool) != false,
                      !Task.isCancelled, injector.mayPostInput(), targetIsCurrent() else { return false }
                return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
            case .rightArrow: return injector.submitOnePassword(field: field, container: sheet)
            case .belowButton: return injector.submitBitwarden(field: field, container: sheet)
            default: return injector.submit(container: sheet, field: field, armedCandidates: armed)
            }
        })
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

    /// How long to wait for the Mac password prompt after pressing Continue on the passkey sheet.
    static let passkeyPasswordWait: TimeInterval = 3.0

    /// Passkey sign-in sheet (see PasskeySignInSheet): press Continue, wait for the Mac password
    /// prompt that replaces the sheet's content, and fill it like any other field of the item.
    /// Polls every 100 ms; if no field of the item appears in time, gives up without typing anything.
    /// Returns true when the password was injected.
    @MainActor
    static func continuePasskeySignIn(item: AutomationItem, continueButton: AXUIElement) async -> Bool {
        let err = AXUIElementPerformAction(continueButton, kAXPressAction as CFString)
        LogManager.shared.log("[inject] passkey sign-in sheet → press 'Continue' (AXError=\(err.rawValue))")
        guard err == .success else { return false }
        let polls = Int(passkeyPasswordWait * 10)
        for attempt in 1...polls {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if case .secureField(let hit, let field, let sheet) = AuthContextDetector().detect(only: [item]) {
                LogManager.shared.log("[inject] passkey password prompt ready (+\(attempt * 100)ms)")
                return injectSecret(item: hit, field: field, sheet: sheet)
            }
        }
        LogManager.shared.log("[inject] passkey password prompt did not appear → give up")
        return false
    }
}
