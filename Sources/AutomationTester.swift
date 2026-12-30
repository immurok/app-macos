import AppKit
import ApplicationServices
import AuthInjectionKit

/// Automation 页的「测试」按钮：模拟一次指纹触摸，只针对被点的那个条目跑一遍真实的
/// 检测 + 注入 + 提交（AuthContextDetector / AutomationInjection），不经过 BLE。
/// 不要求设备已连接、已配对或已录指纹，没装硬件也能验证条目配置对不对。
///
/// 点按钮时前台是 immurok 设置窗口，目标解锁框不在焦点上。所以先自动找：把候选 App
///（条目的目标 App，加上设置窗口下面最上层的两个 App）逐个切到前台检测，命中就触发。
/// 都没命中再切回设置窗口进入等待：用户手动切到解锁界面，检测到就触发，超时报「没检测到」。
/// immurok 自己在前台时不触发：1Password / Bitwarden 的提交是合成鼠标点击，
/// 目标窗口被设置窗口挡住时会点到别处。
@MainActor
final class AutomationTester: ObservableObject {
    static let shared = AutomationTester()

    enum Phase: Equatable {
        case searching                 // 正在逐个切到候选 App 找解锁框
        case waiting(remaining: Int)   // 自动没找到，等用户手动切过去，剩余秒数
        case verifying                 // 已注入，等着看解锁框是否消失
        case success                   // 已注入提交，解锁框消失
        case stillPresent              // 已注入提交，但解锁框还在（密码或提交方式不对）
        case notFound                  // 超时没检测到解锁框
        case noAccessibility           // 没有辅助功能权限
        case noPassword                // 条目没存密码
    }

    @Published private(set) var itemID: UUID?
    /// 本次设置窗口里刚输过密码的条目（按 Keychain service 记）。测试会把存着的密码
    /// 不经指纹注入出去，所以只对「刚亲手输过这份密码的人」开放：设完密码才出现测试按钮，
    /// 设置窗口一关就全部收回，想再测只能重设密码。只在内存里，不落盘。
    @Published private(set) var testableServices: Set<String> = []
    @Published private(set) var phase: Phase?

    static let waitSeconds = 15
    private static let pollInterval: TimeInterval = 0.5
    private var task: Task<Void, Never>?

    private init() {}

    func phase(for item: AutomationItem) -> Phase? { itemID == item.id ? phase : nil }

    func canTest(_ item: AutomationItem) -> Bool { testableServices.contains(item.secretService) }

    /// 密码刚被设置（用户当场输入）后调用，放开对应条目的测试按钮。
    func allowTesting(service: String) { testableServices.insert(service) }

    /// 设置窗口关闭时调用：收回所有测试许可，并中止进行中的测试。
    func revokeAll() {
        testableServices.removeAll()
        cancel()
    }

    func isRunning(_ item: AutomationItem) -> Bool {
        switch phase(for: item) {
        case .searching, .waiting, .verifying: return true
        default: return false
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        itemID = nil
        phase = nil
    }

    func start(_ item: AutomationItem) {
        cancel()
        guard canTest(item) else {
            LogManager.shared.log("[automation-test] refused item=\(item.name): password not set in this window session")
            return
        }
        itemID = item.id
        LogManager.shared.log("[automation-test] start item=\(item.name)")

        guard AXIsProcessTrusted() else { finish(.noAccessibility, item); return }
        guard ImmurokSecurity.shared.hasSecret(service: item.secretService) else { finish(.noPassword, item); return }

        phase = .searching
        task = Task { [weak self] in
            guard let self else { return }
            // 第一步：自动找。逐个把候选 App 切到前台，等焦点落定后检测。
            for app in Self.switchCandidates(item) {
                guard !Task.isCancelled else { return }
                guard !app.isTerminated else { continue }
                LogManager.shared.log("[automation-test] try \(app.bundleIdentifier ?? "pid=\(app.processIdentifier)")")
                if #available(macOS 14.0, *) {
                    NSApp.yieldActivation(to: app)
                    app.activate()
                } else {
                    app.activate(options: [.activateIgnoringOtherApps])
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                if !Self.isScreenLocked(), let triggered = self.trigger(item) {
                    await self.settle(triggered, item, returnFocus: true)
                    return
                }
            }
            guard !Task.isCancelled else { return }
            // 都没命中：切回设置窗口，退到手动等待。
            NSApp.activate(ignoringOtherApps: true)

            let ticks = Int(Double(Self.waitSeconds) / Self.pollInterval)
            for tick in 0..<ticks {
                guard !Task.isCancelled else { return }
                self.phase = .waiting(remaining: Self.waitSeconds - Int(Double(tick) * Self.pollInterval))
                if !NSApp.isActive, !Self.isScreenLocked(), let triggered = self.trigger(item) {
                    await self.settle(triggered, item, returnFocus: false)
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            self.finish(.notFound, item)
        }
    }

    /// 已触发：等提交完成，再看解锁框还在不在，给出结果。
    /// `returnFocus`：焦点是我们自动切走的，出结果后切回设置窗口让用户看到。
    private func settle(_ triggered: Task<Bool, Never>, _ item: AutomationItem, returnFocus: Bool) async {
        phase = .verifying
        let submitted = await triggered.value
        guard !Task.isCancelled else { return }
        // 等目标处理完提交再看解锁框还在不在。
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        guard !Task.isCancelled else { return }
        let result: Phase = submitted && !Self.contextPresent(item) ? .success : .stillPresent
        if returnFocus { NSApp.activate(ignoringOtherApps: true) }
        finish(result, item)
    }

    /// 自动查找时要逐个切到前台的 App，按优先级：
    /// 1. 条目目标 bundle 里正在运行的普通 App（1Password、Passwords、浏览器…）；
    /// 2. 屏幕上叠放顺序最靠前的两个其他 App（设置窗口下面那一层、再下一层）。
    ///    系统密码框常由 UI 服务进程托管、挂在别的 App 窗口上，靠这条覆盖。
    private static func switchCandidates(_ item: AutomationItem) -> [NSRunningApplication] {
        let me = ProcessInfo.processInfo.processIdentifier
        var seen: Set<pid_t> = [me]
        var result: [NSRunningApplication] = []
        func add(_ app: NSRunningApplication) {
            guard app.activationPolicy == .regular, seen.insert(app.processIdentifier).inserted else { return }
            result.append(app)
        }
        for bundleID in item.bundleIDs {
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).forEach(add)
        }
        // 前到后的在屏窗口（只取 pid/层级/尺寸，不需要屏幕录制权限）。
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        var stacked = 0
        for w in windows where stacked < 2 {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (b["Width"] ?? 0) > 100, (b["Height"] ?? 0) > 100,
                  let app = NSRunningApplication(processIdentifier: pid),
                  app.activationPolicy == .regular else { continue }
            if seen.contains(pid) { continue }   // 已在候选里（目标 App 或同一 App 的另一个窗口）
            add(app); stacked += 1
        }
        return result
    }

    private func finish(_ result: Phase, _ item: AutomationItem) {
        phase = result
        LogManager.shared.log("[automation-test] item=\(item.name) result=\(result)")
        // 结果留 12 秒后自动清掉。
        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, !Task.isCancelled, self.itemID == item.id else { return }
            self.itemID = nil
            self.phase = nil
        }
    }

    /// 检测该条目的解锁框，在场就注入并提交。返回 nil = 解锁框不在场（继续等）；
    /// 否则返回一个 Task，其结果是「是否完成了注入 + 提交」。
    private func trigger(_ item: AutomationItem) -> Task<Bool, Never>? {
        if item.isTouchIDAutoFill {
            guard let pw = ImmurokSecurity.shared.loadSecret(service: item.secretService) else { return nil }
            switch AuthContextDetector().localAuthDialog() {
            case .ready(let field, let window):
                LogManager.shared.log("[automation-test] LocalAuthentication dialog → inject login password")
                AutomationInjection.injectLocalAuthPassword(pw, field: field, window: window)
                return Task { true }
            case .touchID(let usePasswordButton):
                let err = AXUIElementPerformAction(usePasswordButton, kAXPressAction as CFString)
                LogManager.shared.log("[automation-test] Touch ID dialog → press 'Use Password…' (AXError=\(err.rawValue))")
                guard err == .success else { return nil }
                return Task {
                    await withCheckedContinuation { cont in
                        AutomationInjection.awaitLocalAuthPasswordField(pw) { cont.resume(returning: $0) }
                    }
                }
            case .notPresent, .untrusted:
                return nil
            }
        }

        switch AuthContextDetector().detect(only: [item]) {
        case .secureField(let hit, let field, let sheet):
            switch AutomationInjection.injectSecret(item: hit, field: field, sheet: sheet) {
            case .submitting(let submission): return submission
            case .cancelled: return Task { false }
            case .noSecret: return nil
            }
        case .appStoreConfirmSheet(let hit, let sheet):
            guard let pw = ImmurokSecurity.shared.loadSecret(service: hit.secretService) else { return nil }
            LogManager.shared.log("[automation-test] driving App Store wizard")
            return Task {
                await withCheckedContinuation { cont in
                    AuthInjector().driveAppStore(confirmSheet: sheet, secret: pw) { cont.resume(returning: $0) }
                }
            }
        case .passkeySignIn(let hit, let continueButton):
            guard ImmurokSecurity.shared.hasSecret(service: hit.secretService) else { return nil }
            LogManager.shared.log("[automation-test] passkey sign-in sheet")
            return Task { await AutomationInjection.continuePasskeySignIn(item: hit, continueButton: continueButton) }
        case .none:
            return nil
        }
    }

    /// 该条目的解锁框现在是否还在场（提交后用来判断是否真的解开了）。
    private static func contextPresent(_ item: AutomationItem) -> Bool {
        if item.isTouchIDAutoFill {
            if case .notPresent = AuthContextDetector().localAuthDialog() { return false }
            return true
        }
        if case .none = AuthContextDetector().detect(only: [item]) { return false }
        return true
    }

    private static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
}
