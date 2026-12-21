import Carbon
import AppKit
import CoreBluetooth
import ApplicationServices
import CoreGraphics
import IOKit.pwr_mgt
import IOKit.ps
import ServiceManagement
import SwiftUI
import AuthInjectionKit

class AppDelegate: NSObject, NSApplicationDelegate {
    // Core services
    private var pamSocketServer: PAMSocketServer?
    private var sshAgentServer: SSHAgentServer?
    private var cliSocketServer: CLISocketServer?

    // Quick Fill
    private var globalHotKey: GlobalHotKey?
    private var quickFillPanel: QuickFillPanel?

    // Suppress 0x23 long-press lock if it arrives in the tail of an actual
    // auth flow. Firmware schedules the LOCK_HOLD timer on TOUCH rising edge
    // and does NOT clear it on FP match (R599S DETECT misbehaves), so a
    // finger held ~1.6s after a successful auth would otherwise lock the
    // screen the user just unlocked into. Only set when we actually enter an
    // auth branch — a bare match with no auth context (e.g. long-press to
    // lock with no dialog visible) leaves this nil so the lock can fire.
    private var lastAuthFlowAt: Date?
    private static let lockSuppressWindow: TimeInterval = 3.0

    // (Password now stored in Keychain, not received via BLE)

    // AppDelegate 在 immurokApp 中先于 AppViewModel 声明，随属性初始化最早创建，
    // 在这里注册可保证所有后续 UserDefaults 读取（含 @StateObject 的 init）看到默认值。
    override init() {
        AppDefaults.register()
        // 必须早于 MenuBarExtra 建 NSStatusItem，否则图标按「已被用户拖出」恢复为隐藏。
        AppDefaults.resetStatusItemVisibility()
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 记录最近一次解锁时刻，供解锁校验区分「没解开」与「解开后又被锁上」。
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.lastScreenUnlockedAt = CFAbsoluteTimeGetCurrent()
            #if UNLOCK_DIAGNOSTICS
            Task { @MainActor in UnlockDiagnostics.shared.unlocked() }
            #endif
        }
        // Ignore SIGPIPE process-wide. Without this, send() on a Unix socket
        // whose peer has just closed (e.g. ota-update.py interrupted with
        // Ctrl+C mid-session) delivers SIGPIPE and terminates the app — and
        // mid-OTA termination also strands the device in OTA mode (LED stuck
        // blinking fast blue). We check for errors at each send() site
        // instead.
        signal(SIGPIPE, SIG_IGN)

        NSLog("immurok App launched (v1.6 - Menu Bar)")
        Task { @MainActor in LogManager.shared.log("App started") }

        // 接管系统通知（UNUserNotificationCenter delegate + 授权申请）。
        SystemNotifier.shared.activate()

        // Initialize BLE Manager and start connecting
        let bleManager = BLEManager.shared
        bleManager.connect()

        // Set up BLE callbacks
        setupBLECallbacks(bleManager)


        // Start PAM socket server
        startPAMServer(bleManager)

        // Start SSH Agent server (if enabled)
        if UserDefaults.standard.bool(forKey: "immurok.sshAgentEnabled") {
            startSSHAgentServer()
        }

        // CLI socket server 无条件启动：PAM 强认证的启用入口（PAM_KEY / PAM_KEY_ID）
        // 走的是同一个 socket，不能挂在「imk CLI」这个无关开关上——开关关掉会让
        // `sudo imk pam-key install` 连不上，用户还以为是 App 坏了。开关只管
        // LIST/GET，见 CLISocketServer.handleClient 里的 CLI_DISABLED 分支。
        startCLIServer(bleManager)

        // Quick Fill (Ctrl+\)
        if UserDefaults.standard.bool(forKey: "immurok.quickFillEnabled") {
            setupQuickFill()
        }

        // Listen for Quick Fill toggle changes
        NotificationCenter.default.addObserver(
            forName: .quickFillToggleChanged, object: nil, queue: .main
        ) { [weak self] notification in
            guard let enable = notification.object as? Bool else { return }
            if enable {
                self?.setupQuickFill()
            } else {
                self?.teardownQuickFill()
            }
        }

        // Listen for Quick Fill hotkey changes — re-register with new key
        NotificationCenter.default.addObserver(
            forName: .quickFillHotkeyChanged, object: nil, queue: .main
        ) { [weak self] _ in
            guard self?.globalHotKey != nil else { return }
            self?.teardownQuickFill()
            self?.setupQuickFill()
        }

        // 辅助功能授权后重注册热键：首次安装时 setupQuickFill 在授权前跑，
        // NSEvent 全局监听无权限会静默失效，之前必须手动重设快捷键才生效。
        NotificationCenter.default.addObserver(
            forName: .accessibilityGranted, object: nil, queue: .main
        ) { [weak self] _ in
            guard UserDefaults.standard.bool(forKey: "immurok.quickFillEnabled") else { return }
            self?.teardownQuickFill()
            self?.setupQuickFill()
            NSLog("Accessibility granted — Quick Fill hotkey re-registered")
        }

        // 固件有新版本：弹系统通知作明确升级提示（每版本一次，由 service 去重）
        NotificationCenter.default.addObserver(
            forName: .firmwareUpdateAvailable, object: nil, queue: .main
        ) { [weak self] note in
            let version = note.object as? String ?? ""
            self?.sendFirmwareUpdateNotification(version: version)
        }

        // 固件升级完成：弹完成提示
        NotificationCenter.default.addObserver(
            forName: .firmwareUpdateFinished, object: nil, queue: .main
        ) { [weak self] note in
            let version = note.object as? String ?? ""
            self?.sendFirmwareDoneNotification(version: version)
        }

        // App 有新正式版：弹系统通知（每版本一次，由 service 去重）
        NotificationCenter.default.addObserver(
            forName: .appUpdateAvailable, object: nil, queue: .main
        ) { [weak self] note in
            let version = note.object as? String ?? ""
            self?.sendAppUpdateNotification(version: version)
        }

        // Register for Login Items (auto-start)
        registerLoginItem()

        // Check if setup wizard is needed
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self.checkAndShowSetupWizard()
        }

        // 启动即检查 authorization 行是否被系统升级抹掉
        Task { @MainActor in
            SetupManager.shared.refreshStatus()
            self.maybeNotifyAuthorizationRepair()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSLog("immurok App terminating")

        // Stop services
        teardownQuickFill()
        cliSocketServer?.stop()
        pamSocketServer?.stop()
        SSHAgentServer.shared.stop()
        BLEManager.shared.stop()
    }

    /// App 已在运行时用户再次打开它（Finder / Launchpad / Spotlight / `open`）。
    /// immurok 是 LSUIElement App，没有 Dock 图标，菜单栏图标又可能被刘海或
    /// 其他图标挤掉——不少用户找不到入口，于是反复双击 App 却毫无反应。
    /// 这里把「再次打开」当成「我要找设置」：直接弹出设置窗口。
    /// 不带 tab：窗口已开着时保留用户当前所在的页。
    /// 返回 false：已自行处理，不走 AppKit/SwiftUI 的默认 reopen 行为。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSLog("Reopen requested while running, showing settings window")
        NotificationCenter.default.post(name: .openSettingsWindow, object: nil)
        return false
    }

    // App should not terminate when window is closed (menu bar app)
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    // MARK: - BLE Callbacks

    private func setupBLECallbacks(_ bleManager: BLEManager) {
        // Note: onDeviceConnected/onDeviceDisconnected are set by AppViewModel
        // (single-callback property — setting here would override AppViewModel's handler)

        bleManager.onFingerprintMatch = { [weak self] pageId in
            NSLog("Fingerprint matched! page_id=%d", pageId)
            Task { @MainActor in LogManager.shared.log("FP matched id=\(pageId)") }
            self?.handleFingerprintMatch(pageId: pageId)
        }

        bleManager.onLockRequest = { [weak self] in
            self?.handleLockRequest()
        }

        bleManager.onEnrollStatus = { [weak self] event, current, total in
            NSLog("Enrollment status: event=%d, progress=%d/%d", event.rawValue, current, total)
            self?.pamSocketServer?.updateEnrollStatus(event: event, current: current, total: total)

            if event == .complete || event == .failed {
                self?.pamSocketServer?.endEnrollment()
            }
        }

        bleManager.onUnlockResult = { success in
            NSLog("Unlock result: %@", success ? "approved" : "denied")
        }
    }

    // MARK: - PAM Server

    private func startPAMServer(_ bleManager: BLEManager) {
        pamSocketServer = PAMSocketServer(bleManager: bleManager)
        // Refresh lock-suppression window on any AUTH OK so that a held finger
        // during BLE-backed sudo (which never sees a 0x21 proactive match)
        // still suppresses the trailing 0x23 long-press lock.
        pamSocketServer?.onAuthSuccess = { [weak self] in
            self?.lastAuthFlowAt = Date()
        }

        pamSocketServer?.onAuthorizationPreAuthExpiredUnconsumed = { [weak self] in
            DispatchQueue.main.async {
                SetupManager.shared.refreshStatus()
                self?.maybeNotifyAuthorizationRepair()
            }
        }

        do {
            try pamSocketServer?.start()
            NSLog("PAM socket server started")
        } catch {
            NSLog("Failed to start PAM server: %@", error.localizedDescription)
        }
    }

    // MARK: - SSH Agent Server

    private func startSSHAgentServer() {
        do {
            try SSHAgentServer.shared.start()
            SSHAgentServer.shared.installAuthSockEnv()  // 让 ssh/git 默认能找到 agent（默认设置）
            NSLog("SSH Agent server started at %@", SSHAgentServer.shared.socketPath)
        } catch {
            NSLog("Failed to start SSH Agent server: %@", error.localizedDescription)
        }
    }

    // MARK: - CLI Server

    private func startCLIServer(_ bleManager: BLEManager) {
        cliSocketServer = CLISocketServer(bleManager: bleManager)
        do {
            try cliSocketServer?.start()
            NSLog("CLI socket server started")
        } catch {
            NSLog("Failed to start CLI server: %@", error.localizedDescription)
        }
    }

    // MARK: - Fingerprint Match Handler

    private func handleFingerprintMatch(pageId: UInt16) {
        // Reject if device not verified (challenge-response failed)
        guard BLEManager.shared.isDeviceVerified else {
            NSLog("Fingerprint match ignored: device not verified")
            Task { @MainActor in LogManager.shared.log("FP match ignored: device not verified") }
            return
        }

        // Check if there's a pending PAM request
        if pamSocketServer?.hasPendingRequest() == true {
            NSLog("Approving pending PAM request")
            Task { @MainActor in LogManager.shared.log("PAM auth passed") }
            lastAuthFlowAt = Date()
            pamSocketServer?.approvePendingRequest()
            return
        }

        #if UNLOCK_DIAGNOSTICS
        // BLEManager delivers both verified match callbacks on DispatchQueue.main.
        let handled = MainActor.assumeIsolated {
            guard UnlockDiagnostics.shared.active else { return false }
            lastAuthFlowAt = Date()
            UnlockDiagnostics.shared.match(self)
            return true
        }
        if handled { return }
        #endif

        // Check if screen is locked
        if isScreenLocked() {
            NSLog("Screen is locked, unlocking...")
            Task { @MainActor in LogManager.shared.log("Unlocking screen") }
            lastAuthFlowAt = Date()
            unlockScreen()
            return
        }

        // Screen not locked - check if authorization feature is enabled
        Task { @MainActor in
            // ===== 密码注入检测（阶段 2：Passwords 登录密码真注入，其余仍只 log）=====
            // pending-PAM 已在上方早返回（PAM 优先仲裁天然满足），此处只可能是主动路径。
            let detectT0 = CFAbsoluteTimeGetCurrent()
            let injectionContext = AuthContextDetector().detect()
            let detectMs = Int((CFAbsoluteTimeGetCurrent() - detectT0) * 1000)
            switch injectionContext {
            case .secureField(let item, let field, let sheet):
                // 密码来源与提交策略都来自条目自身（enabled 已在 detect() 过滤）。
                if self.injectAutomationSecret(item: item, field: field, sheet: sheet) {
                    return   // 已处理，不再走原 authorization 逻辑
                }
                LogManager.shared.log("[inject/detect] secureField item=\(item.name) no stored password, fall through")
            case .appStoreConfirmSheet(let item, let sheet):
                if let pw = ImmurokSecurity.shared.loadSecret(service: item.secretService) {
                    LogManager.shared.log("[inject] driving App Store wizard")
                    lastAuthFlowAt = Date()
                    AuthInjector().driveAppStore(confirmSheet: sheet, secret: pw) { ok in
                        LogManager.shared.log("[inject] App Store flow result ok=\(ok)")
                    }
                    return
                }
                LogManager.shared.log("[inject/detect] App Store confirm page, no stored password")
            case .none:
                // 诊断：注入未触发时记录前台 App + 焦点元素子角色，便于 on-device 定位
                //（未命中白名单/签名、焦点非 AXSecureTextField、或找不到容器都会落到这里）。
                let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown"
                var focusedRef: CFTypeRef?
                AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(),
                                              kAXFocusedUIElementAttribute as CFString, &focusedRef)
                var focusedSubrole = "nil"
                // 焦点元素的属主进程常常不是前台 App（系统密码框多由独立的 UI 服务进程托管，
                // 挂在别的 App 窗口上），白名单按属主匹配，所以诊断必须记属主而不只是前台。
                var focusedOwner = "nil"
                if let f = focusedRef, CFGetTypeID(f) == AXUIElementGetTypeID() {
                    var sr: CFTypeRef?
                    AXUIElementCopyAttributeValue(f as! AXUIElement, kAXSubroleAttribute as CFString, &sr)
                    focusedSubrole = (sr as? String) ?? "nil"
                    var ownerPID: pid_t = 0
                    if AXUIElementGetPid(f as! AXUIElement, &ownerPID) == .success {
                        focusedOwner = NSRunningApplication(processIdentifier: ownerPID)?.bundleIdentifier ?? "pid=\(ownerPID)"
                    }
                }
                LogManager.shared.log("[inject/detect] no match front=\(frontBundle) owner=\(focusedOwner) focusedSubrole=\(focusedSubrole) +\(detectMs)ms")
            }

            // 「通过 Apple 登录」sheet 的 Apple Watch / 密码页（没有 Touch ID 时出现）：按「使用密码…」，
            // 等密码框出现后经 Passwords 条目填入 Mac 登录密码（见 AuthContextDetector.signInWithApplePage）。
            if case .none = injectionContext {
                if self.signInWithAppleInFlight {
                    LogManager.shared.log("[inject] Sign in with Apple: already in progress, ignore touch")
                    return
                }
                switch AuthContextDetector().signInWithApplePage() {
                case .password(let item, let field, let container)?:
                    if self.injectAutomationSecret(item: item, field: field, sheet: container) {
                        LogManager.shared.log("[inject] Sign in with Apple password page → filled (\(item.name))")
                        return
                    }
                    LogManager.shared.log("[inject] Sign in with Apple password page, item \(item.name) has no stored password")
                    return
                case .signIn(let item, let button)?:
                    guard ImmurokSecurity.shared.loadSecret(service: item.secretService) != nil else {
                        LogManager.shared.log("[inject] Sign in with Apple, item \(item.name) has no stored password → skip")
                        return
                    }
                    self.lastAuthFlowAt = Date()
                    let err = AXUIElementPerformAction(button, kAXPressAction as CFString)
                    LogManager.shared.log("[inject] Sign in with Apple → press 'Sign In' (AXError=\(err.rawValue))")
                    if err == .success {
                        self.signInWithAppleInFlight = true
                        self.awaitSignInWithApplePasswordField(attempt: 0, usePasswordPressed: false)
                    }
                    return
                case .usePassword(let item, let button)?:
                    guard ImmurokSecurity.shared.loadSecret(service: item.secretService) != nil else {
                        LogManager.shared.log("[inject] Sign in with Apple, item \(item.name) has no stored password → skip")
                        return
                    }
                    self.lastAuthFlowAt = Date()
                    let err = AXUIElementPerformAction(button, kAXPressAction as CFString)
                    LogManager.shared.log("[inject] Sign in with Apple → press 'Use Password…' (AXError=\(err.rawValue))")
                    if err == .success {
                        self.signInWithAppleInFlight = true
                        self.awaitSignInWithApplePasswordField(attempt: 0, usePasswordPressed: true)
                    }
                    return
                case nil:
                    break
                }
            }

            // Touch ID auto-fill（Automation 内置条目）：LocalAuthentication 认证框（coreautha，如 Chrome
            // 填充密码、「隐私与安全性」放行 App）直接向钥匙包校验密码，不经过 PAM：发空回车只会被判
            // "密码错误"并累计失败次数，预授权也永远等不到请求。所以按「使用密码…」后注入登录密码并提交。
            // 不以"焦点是密码框"为前提：Touch ID 页没有密码框，按完后焦点也常是 nil，由 detector 直接扫窗口。
            // 只要认证框在场就在这里终结（条目关闭/无密码/签名不过都直接返回），绝不落到下面的回车兜底。
            let localAuth = AuthContextDetector().localAuthDialog()
            if case .notPresent = localAuth {} else {
                let itemEnabled = AutomationStore.shared.enabledItems().contains { $0.isTouchIDAutoFill }
                guard itemEnabled else {
                    LogManager.shared.log("LocalAuthentication dialog → Touch ID auto-fill disabled, skip")
                    return
                }
                guard let pw = ImmurokSecurity.shared.loadPassword() else {
                    LogManager.shared.log("LocalAuthentication dialog → no stored login password, skip")
                    return
                }
                switch localAuth {
                case .ready(let field, let window):
                    LogManager.shared.log("LocalAuthentication dialog → inject login password")
                    self.lastAuthFlowAt = Date()
                    self.injectLocalAuthPassword(pw, field: field, window: window)
                case .touchID(let usePasswordButton):
                    self.lastAuthFlowAt = Date()
                    let err = AXUIElementPerformAction(usePasswordButton, kAXPressAction as CFString)
                    LogManager.shared.log("LocalAuthentication Touch ID dialog → press 'Use Password…' (AXError=\(err.rawValue))")
                    if err == .success { self.awaitLocalAuthPasswordField(pw, attempt: 0) }
                default:
                    LogManager.shared.log("LocalAuthentication dialog → signature/window check failed, skip")
                }
                return
            }

            let isAuthorizationEnabled = SetupManager.shared.isAuthorizationEnabled
            guard isAuthorizationEnabled else {
                NSLog("Authorization feature disabled, ignoring fingerprint")
                return
            }

            let hasPasswordField = self.isSecureInputFocused()

            if hasPasswordField {
                // Any focused password field at this point is GUI auth, not
                // terminal sudo: terminal sudo runs through pam_immurok which
                // arms BLE-backed AUTH on the device, so the user's touch is
                // consumed as AUTH_OK by the BLE layer and never reaches
                // handleFingerprintMatch. The remaining cases (System
                // Settings sheet, SecurityAgent standalone window for
                // Chrome/etc.) all map to the `authorization` PAM service.
                NSLog("Password field focused, sending Enter + pre-auth (3s, authorization)")
                LogManager.shared.log("Password field focused → send Enter + pre-auth authorization 3s")
                self.lastAuthFlowAt = Date()
                self.sendEnterKey()
                self.pamSocketServer?.setPreAuthorization(duration: 3.0, services: ["authorization"])
            } else if let result = self.findUsePasswordButton() {
                let desc = result.sheetTexts.joined(separator: " | ")
                NSLog("TouchID dialog in [%@]: %@", result.appName, desc)
                LogManager.shared.log("Auth window [\(result.appName)] \(desc)")
                self.lastAuthFlowAt = Date()
                AXUIElementPerformAction(result.button, kAXPressAction as CFString)
                LogManager.shared.log("→ Click 'Use Password...'")
                // 按完后密码页有两种，必须先分清再动手：
                // a) 密码框属于某个已启用的 Automation 条目（如 Safari 里 Passwords 自动填充的 sheet）
                //    → 它要的是真实密码，注入条目密码；发空回车只会抖一下并记一次失败。
                // b) 其余（系统设置解锁等）走 PAM `authorization` → 提交空密码 + 预授权。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self else { return }
                    if case .secureField(let item, let field, let sheet) = AuthContextDetector().detect(),
                       self.injectAutomationSecret(item: item, field: field, sheet: sheet) {
                        return
                    }
                    LogManager.shared.log("→ submit empty password + pre-auth authorization 3s")
                    self.pamSocketServer?.setPreAuthorization(duration: 3.0, services: ["authorization"])
                    self.sendEnterKey()  // 提交空密码 → 触发 PAM
                }
            } else if let page = self.findSecurityAgentTouchIDPage() {
                // SecurityAgent 独立窗口的 Touch ID 页（Installer「正在尝试安装新软件」等授权请求）。
                // 走 PAM `authorization`，与上面的 sheet 路径相同：按「使用密码…」→ 等密码页 → 预授权 → 提交空密码。
                LogManager.shared.log("Auth window [SecurityAgent] \(page.texts.joined(separator: " | "))")
                self.lastAuthFlowAt = Date()
                let err = AXUIElementPerformAction(page.usePasswordButton, kAXPressAction as CFString)
                LogManager.shared.log("→ Click 'Use Password...' (AXError=\(err.rawValue))")
                if err == .success { self.awaitSecurityAgentPasswordPage(page.window, attempt: 0) }
            } else {
                // No identified auth context — do NOT pre-authorize.
                // Previously set a 10s any-service window here, which was the
                // most exploitable path: a finger touch with no UI intent
                // would silently authorize the next sudo from any same-UID
                // process. Refuse to grant authority without explicit context.
                NSLog("No auth dialog detected, ignoring fingerprint (no pre-auth)")
                LogManager.shared.log("No auth window → skip pre-auth (avoid consumption by unrelated processes)")
            }
        }
    }

    // MARK: - Screen Lock Detection

    private func isScreenLocked() -> Bool {
        // Check if screen is locked using CGSession
        guard let sessionDict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }

        // Check kCGSessionOnConsoleKey - if false, screen is locked
        if let onConsole = sessionDict["CGSSessionScreenIsLocked"] as? Bool {
            return onConsole
        }

        // Alternative: check "ScreenIsLocked" key
        if let screenIsLocked = sessionDict["ScreenIsLocked"] as? Bool {
            return screenIsLocked
        }

        return false
    }

    // MARK: - Screen Unlock

    private func unlockScreen() {
        let t0 = CFAbsoluteTimeGetCurrent()
        // 用户关闭"屏幕解锁"后不再解锁——密码可能因 Passwords 填充仍留在
        // Keychain，不能只靠密码存在与否判断。
        guard UserDefaults.standard.bool(forKey: "immurok.screenUnlockEnabled") else {
            NSLog("Screen unlock disabled, ignoring fingerprint")
            Task { @MainActor in LogManager.shared.log("Unlock skipped: feature disabled") }
            return
        }
        // 连续两轮密码都没解开且本地验密失败 → 存储的密码过期了。继续盲打
        // 只会喂给 loginwindow 更多错误尝试（递增延迟惩罚），停手等用户换密码。
        // 自愈：挂起期间限频重验存储密码（覆盖 OD 瞬时故障误挂起、用户把系统
        // 密码改回旧值两种情况），验证通过即解除挂起继续本次解锁。
        if UserDefaults.standard.bool(forKey: "immurok.autoUnlockSuspended") {
            let now = CFAbsoluteTimeGetCurrent()
            guard now - lastSuspendedReverifyTime >= 600 else {
                Task { @MainActor in LogManager.shared.log("Unlock suspended (stored password invalid), ignoring fingerprint") }
                return
            }
            lastSuspendedReverifyTime = now
            guard let stored = ImmurokSecurity.shared.loadPassword(),
                  ImmurokSecurity.shared.verifyLoginPassword(stored) else {
                Task { @MainActor in LogManager.shared.log("Unlock suspended: stored password re-verify failed, staying suspended") }
                return
            }
            UserDefaults.standard.removeObject(forKey: "immurok.autoUnlockSuspended")
            Task { @MainActor in LogManager.shared.log("Stored password re-verified OK → auto unlock resumed") }
        }
        guard AXIsProcessTrusted() else {
            NSLog("No accessibility permission, cannot unlock")
            sendPermissionNotification()
            return
        }

        guard let password = ImmurokSecurity.shared.loadPassword() else {
            NSLog("No password in Keychain")
            return
        }

        // 设备的 HID CTRL 唤醒键通常已点亮屏幕，但不保证（合盖外接屏 + 供电
        // 在 AC/电池间翻转时，电池相位里任何 HID 事件都唤不醒）。屏幕黑着时
        // loginwindow 不收密码，盲打只会响「成功音」并记一轮失败——先确认
        // 屏幕已亮，没亮就主动声明用户活动并等待，超时放弃且不计失败。
        ensureDisplayAwake(timeout: 8.0, t0: t0) { [weak self] awake in
            guard awake, let self = self else { return }
            self.typeUnlockPassword(password, t0: t0)
        }
    }

    /// 显示器是否处于睡眠（全部在线显示器都睡着才算）。
    private func isDisplayAsleep() -> Bool {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success, count > 0 else {
            return CGDisplayIsAsleep(CGMainDisplayID()) != 0
        }
        return ids.prefix(Int(count)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
    }

    /// 当前供电来源（仅用于诊断日志）。
    private func powerSourceLabel() -> String {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else {
            return "?"
        }
        return type == kIOPMACPowerKey ? "AC" : "Batt"
    }

    /// 确认屏幕已亮；没亮则每 300ms 声明一次用户活动（等同 `caffeinate -u`）
    /// 直到亮起或超时。一次声明不够：断言挂着时供电翻回 AC 屏幕也不会自己亮，
    /// 必须在可唤醒的时刻重新声明。
    private func ensureDisplayAwake(timeout: TimeInterval, t0: CFAbsoluteTime,
                                    completion: @escaping (Bool) -> Void) {
        guard isDisplayAsleep() else {
            completion(true)
            return
        }
        let src = powerSourceLabel()
        Task { @MainActor in LogManager.shared.log("Display asleep at unlock (power=\(src)) — declaring user activity") }
        var attempts = 0

        func poll() {
            if !isDisplayAsleep() {
                let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                let n = attempts, src = powerSourceLabel()
                Task { @MainActor in LogManager.shared.log("Display woke +\(ms)ms after \(n) declare(s) (power=\(src))") }
                completion(true)
                return
            }
            if CFAbsoluteTimeGetCurrent() - t0 >= timeout {
                let n = attempts, src = powerSourceLabel()
                Task { @MainActor in LogManager.shared.log("Unlock aborted: display still asleep after \(n) declare(s) (power=\(src))") }
                completion(false)
                return
            }
            var assertionID: IOPMAssertionID = 0
            let ret = IOPMAssertionDeclareUserActivity("immurok fingerprint unlock" as CFString,
                                                       kIOPMUserActiveLocal, &assertionID)
            attempts += 1
            if ret != kIOReturnSuccess {
                Task { @MainActor in LogManager.shared.log("DeclareUserActivity failed: \(ret)") }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { poll() }
        }

        poll()
    }

    /// 屏幕已亮后的解锁主流程：提示音 → 等锁屏窗口 → 输入密码。
    private func typeUnlockPassword(_ password: String, t0: CFAbsoluteTime) {
        // Audible cue: typing the password + window animation can take ~2s
        // and the screen often goes black mid-flow. Configurable via
        // Features tab; empty string = silent. 放在所有 guard 与亮屏确认之后——
        // 功能关闭/没密码/已暂停/屏幕没亮时响「成功音」只会误导用户。
        let soundName = UserDefaults.standard.string(forKey: "immurok.unlockSound") ?? "Glass"
        if !soundName.isEmpty {
            NSSound(named: soundName)?.play()
        }

        let startMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        Task { @MainActor in LogManager.shared.log("Unlock start +\(startMs)ms") }

        // Just wait for the lock screen to appear, then type password.
        // Do NOT send Enter keys before password - they submit empty passwords
        // on an already-awake lock screen, causing failed login attempts.
        waitForScreensaverWindow(timeout: 10.0) { [weak self] found in
            let ms1 = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            Task { @MainActor in LogManager.shared.log("Lock screen window detect: \(found ? "found" : "timeout") +\(ms1)ms") }
            guard found, let self = self else {
                if !found {
                    Task { @MainActor in LogManager.shared.log("Lock screen window not detected (timeout)") }
                }
                return
            }
            // Re-confirm loginwindow owns the focus before posting key events.
            // CGEvent keystrokes go to whatever currently has key focus; if a
            // race or attacker process held focus past our window-visible
            // detection, the password would land in the wrong window.
            // 别的 App 在锁屏期间占着前台时，先尝试把锁屏进程置前；置前后仍要
            // 通过 isLoginWindowFrontmost 校验才输密码，校验不过照旧放弃。
            self.ensureLoginWindowFrontmost(timeout: 1.0, t0: t0) { [weak self] front in
                guard front, let self = self else {
                    Task { @MainActor in LogManager.shared.log("Aborting unlock: loginwindow not frontmost") }
                    return
                }
                // loginwindow's password field is ready as soon as the window is on screen.
                // AX API cannot detect it (not exposed as AXSecureTextField), so type immediately —
                // UNLESS Apple Watch unlock is mid-authentication, in which case typing the password
                // collides with the watch flow and errors. Gate on that (bug: watch prompt + immurok).
                self.typePasswordAvoidingWatch(password, t0: t0,
                                               deadline: CFAbsoluteTimeGetCurrent() + 8.0)
            }
        }
    }

    /// 当前前台 App 的描述（仅用于诊断日志）。
    private func frontAppLabel() -> String {
        guard let app = NSWorkspace.shared.frontmostApplication else { return "none" }
        return "\(app.bundleIdentifier ?? "?") (\(app.localizedName ?? "?"), pid \(app.processIdentifier))"
    }

    /// 屏幕上锁屏窗口（loginwindow / ScreenSaverEngine）的属主进程。
    private func lockScreenOwnerApps() -> [NSRunningApplication] {
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var pids: [pid_t] = []
        for window in windowList {
            guard let owner = window[kCGWindowOwnerName as String] as? String,
                  owner == "loginwindow" || owner == "ScreenSaverEngine",
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  !pids.contains(pid) else { continue }
            pids.append(pid)
        }
        return pids.compactMap { NSRunningApplication(processIdentifier: $0) }
    }

    /// 确认锁屏进程在前台；不在则主动把它置前（NSRunningApplication.activate
    /// + AX frontmost 双路），轮询到生效或超时。只负责置前，不放宽校验。
    private func ensureLoginWindowFrontmost(timeout: TimeInterval, t0: CFAbsoluteTime,
                                            completion: @escaping (Bool) -> Void) {
        if isLoginWindowFrontmost() {
            completion(true)
            return
        }
        let front = frontAppLabel()
        let targets = lockScreenOwnerApps()
        Task { @MainActor in
            LogManager.shared.log("loginwindow not frontmost (front=\(front)) — activating lock screen (\(targets.count) target(s))")
        }
        guard !targets.isEmpty else {
            completion(false)
            return
        }
        let deadline = CFAbsoluteTimeGetCurrent() + timeout

        func attempt() {
            for app in targets {
                app.activate(options: [])
                let element = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            }
        }

        func poll() {
            if isLoginWindowFrontmost() {
                let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                Task { @MainActor in LogManager.shared.log("loginwindow brought to front +\(ms)ms") }
                completion(true)
                return
            }
            if CFAbsoluteTimeGetCurrent() >= deadline {
                let still = frontAppLabel()
                Task { @MainActor in LogManager.shared.log("Activate lock screen failed, front still \(still)") }
                completion(false)
                return
            }
            attempt()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll() }
        }

        poll()
    }

    /// 在避开 Apple Watch 认证的前提下输入密码解锁。
    /// - 手表认证进行中：轮询等待其结束（bounded by deadline），期间不抢输密码；
    /// - 期间屏幕已解锁（手表成功）：放弃，不输；
    /// - 手表认证散去且仍锁着：输入密码，沿用原 +2s 校验/重试。
    private func typePasswordAvoidingWatch(_ password: String, t0: CFAbsoluteTime, deadline: CFAbsoluteTime) {
        // 已解锁（手表或其它途径）→ 无需输入
        guard isScreensaverWindowVisible() else {
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            Task { @MainActor in LogManager.shared.log("Unlock done (watch/other) +\(ms)ms") }
            return
        }
        guard isLoginWindowFrontmost() else {
            Task { @MainActor in LogManager.shared.log("Aborting unlock: loginwindow not frontmost") }
            return
        }
        // 手表认证弹窗活跃 → 让它先走完，稍后重查（不抢输密码）
        if isAppleWatchAuthInProgress(), CFAbsoluteTimeGetCurrent() < deadline {
            Task { @MainActor in LogManager.shared.log("Apple Watch auth in progress — holding password entry") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.typePasswordAvoidingWatch(password, t0: t0, deadline: deadline)
            }
            return
        }
        // 物理按住的修饰键（如截图的 ⌘⇧）会合并进合成键击把密码打错——
        // 等释放再输；超过 deadline 仍按着就放弃本轮（不输、不计失败）。
        if hasPhysicalModifiersDown() {
            guard CFAbsoluteTimeGetCurrent() < deadline else {
                Task { @MainActor in LogManager.shared.log("Aborting unlock: modifier keys held past deadline") }
                return
            }
            Task { @MainActor in LogManager.shared.log("Modifier keys held (screenshot?) — holding password entry") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.typePasswordAvoidingWatch(password, t0: t0, deadline: deadline)
            }
            return
        }
        #if UNLOCK_DIAGNOSTICS
        guard !MainActor.assumeIsolated({ UnlockDiagnostics.shared.active }) else { return }
        #endif
        let typedAt = CFAbsoluteTimeGetCurrent()
        fakeKeyStrokes(password)
        let ms2 = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        Task { @MainActor in LogManager.shared.log("Password keystrokes attempted +\(ms2)ms") }

        // Verify unlock after 2s: check lock screen window (not session state,
        // which updates slower). If loginwindow is gone, unlock succeeded.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self else { return }
            if self.isScreensaverWindowVisible() {
                // 锁屏窗口还在，但输入后已收到过解锁通知 = 解开后用户又锁上了。
                // 这时重试会把用户刚锁的屏幕解开，还会误记一轮失败。
                if self.lastScreenUnlockedAt >= typedAt {
                    self.consecutiveUnlockFailures = 0
                    Task { @MainActor in LogManager.shared.log("Unlock done (re-locked since) — no retry") }
                    return
                }
                guard self.isLoginWindowFrontmost() else {
                    Task { @MainActor in LogManager.shared.log("Aborting retry: loginwindow not frontmost") }
                    return
                }
                if self.isAppleWatchAuthInProgress() {
                    Task { @MainActor in LogManager.shared.log("Retry skipped: Apple Watch auth active") }
                    return
                }
                if self.hasPhysicalModifiersDown() {
                    Task { @MainActor in LogManager.shared.log("Retry skipped: modifier keys held") }
                    return
                }
                Task { @MainActor in LogManager.shared.log("Still locked, retrying") }
                #if UNLOCK_DIAGNOSTICS
                guard !UnlockDiagnostics.shared.active else { return }
                #endif
                self.fakeKeyStrokes(password)
                // 重试后再验一次。两次都没开 = 这一轮解锁失败——只写日志
                // 用户永远不会知道是「存储的密码不对」，必须计数并出声。
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self = self else { return }
                    if self.isScreensaverWindowVisible() {
                        if self.lastScreenUnlockedAt >= typedAt {
                            self.consecutiveUnlockFailures = 0
                            Task { @MainActor in LogManager.shared.log("Unlock done (retry, re-locked since)") }
                            return
                        }
                        self.recordUnlockFailure()
                    } else {
                        self.consecutiveUnlockFailures = 0
                        let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                        Task { @MainActor in LogManager.shared.log("Unlock done (retry) +\(ms)ms") }
                    }
                }
            } else {
                self.consecutiveUnlockFailures = 0
                let ms3 = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                Task { @MainActor in LogManager.shared.log("Unlock done +\(ms3)ms") }
            }
            // Password stays in Keychain (no BLE-based pendingPassword to clear)
        }
    }

    /// 一轮解锁（两次输入）都失败。连续两轮先本地验密实证：密码仍正确
    /// 说明是瞬态干扰（修饰键、焦点竞态），重置计数不挂起；密码确实错了
    /// 才暂停自动解锁并通知——通知在锁屏时看不到，但会留在通知中心。
    private var consecutiveUnlockFailures = 0
    /// 最近一次收到 com.apple.screenIsUnlocked 的时刻。
    private var lastScreenUnlockedAt: CFAbsoluteTime = 0
    /// 挂起态下重验存储密码的限频时间戳（见 unlockScreen 自愈分支）。
    private var lastSuspendedReverifyTime: CFAbsoluteTime = 0
    private func recordUnlockFailure() {
        consecutiveUnlockFailures += 1
        let count = consecutiveUnlockFailures
        Task { @MainActor in LogManager.shared.log("Unlock round failed (consecutive=\(count))") }
        guard count >= 2 else { return }
        consecutiveUnlockFailures = 0
        if let stored = ImmurokSecurity.shared.loadPassword(),
           ImmurokSecurity.shared.verifyLoginPassword(stored) {
            Task { @MainActor in LogManager.shared.log("Stored password verified OK — transient failure, not suspending") }
            return
        }
        UserDefaults.standard.set(true, forKey: "immurok.autoUnlockSuspended")
        Task { @MainActor in LogManager.shared.log("Auto unlock suspended (stored password failed verification)") }
        SystemNotifier.post(subtitle: "notify.unlock.suspended.subtitle".localized,
                            body: "notify.unlock.suspended.body".localized,
                            identifier: "immurok.unlock.suspended",
                            action: .openStatusTab)
    }

    /// 是否有物理按住的修饰键（⌘⇧⌥）。合成键击会合并这些修饰导致密码
    /// 打错。有意不含 ⌃——设备的 HID 唤醒键就是 CTRL，卡键场景由
    /// fakeKeyStrokes 开头的空 flagsChanged 清理，纳入会误伤解锁。
    private func hasPhysicalModifiersDown() -> Bool {
        let flags = CGEventSource.flagsState(.hidSystemState)
        return !flags.intersection([.maskCommand, .maskShift, .maskAlternate]).isEmpty
    }

    /// Confirm the lock-screen process owns the keyboard focus right now.
    /// Used as a guard before fakeKeyStrokes types the password — keystrokes
    /// are routed by frontmost focus, not by which window we just detected.
    private func isLoginWindowFrontmost() -> Bool {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            return false
        }
        switch frontApp.bundleIdentifier {
        case "com.apple.loginwindow", "com.apple.ScreenSaver.Engine":
            return true
        default:
            // Fall back to executable name. Both processes are Apple-signed
            // so spoofing the bundle id would require a separate exploit.
            return frontApp.localizedName == "loginwindow"
                || frontApp.localizedName == "ScreenSaverEngine"
        }
    }

    // MARK: - Lock Request (long-press on touch sensor)

    /// Routes a 0x23 long-press lock request from the device.
    /// Per protocol spec: if screen is already locked we ignore (the preceding
    /// 0x21 unlock notify is in flight). If unlocked we cancel any pre-auth
    /// the 0x21 may have armed and then lock the screen.
    /// Gated by `immurok.screenLockEnabled` (default off) — opt-in feature.
    private func handleLockRequest() {
        let enabled = UserDefaults.standard.bool(forKey: "immurok.screenLockEnabled")
        guard enabled else {
            NSLog("Lock request ignored: feature disabled (immurok.screenLockEnabled=false)")
            Task { @MainActor in LogManager.shared.log("Lock request ignored (feature disabled)") }
            return
        }
        if isScreenLocked() {
            NSLog("Lock request ignored: screen already locked")
            Task { @MainActor in LogManager.shared.log("Lock request ignored (already locked)") }
            return
        }
        // Suppress lock if an auth flow just started. Firmware fires the
        // LOCK_HOLD timer 1.6s after touch rising edge regardless of match
        // outcome, so a successful auth where the user's finger lingers on the
        // pad would otherwise lock the screen the user just unlocked into.
        // Only suppresses when a real auth branch ran — bare matches with no
        // auth context (long-press to lock with no dialog) leave this nil.
        if let lastFlow = lastAuthFlowAt,
           Date().timeIntervalSince(lastFlow) < Self.lockSuppressWindow {
            NSLog("Lock request ignored: recent auth flow (tail)")
            Task { @MainActor in LogManager.shared.log("Lock request ignored (recent auth flow)") }
            return
        }
        // immurok's own auth surfaces (agent-approval overlay from
        // `imk run --agent`, and the QuickFill panel from Ctrl+\) are custom
        // NSPanels, not OS AXSecureTextField/SecurityAgent — the AX probes
        // below would miss them. Firmware's pending_auth check also doesn't
        // help: AUTH_REQUEST's pending_auth clears at match (~600ms), so by
        // the time LOCK_HOLD fires at 1s the firmware sees an idle state
        // and emits the lock. Catch them here instead.
        //
        // BLEManager dispatches onLockRequest via DispatchQueue.main.async
        // so we're already on the main thread; assertion lets us reach the
        // @MainActor-isolated state without an awaited hop that would let
        // the lock decision race the overlay state.
        let immurokAuthVisible = MainActor.assumeIsolated {
            AuthRequestOverlay.shared.isShowing
                || (self.quickFillPanel?.isVerifying ?? false)
        }
        if immurokAuthVisible {
            NSLog("Lock request ignored: immurok auth surface active")
            Task { @MainActor in LogManager.shared.log("Lock request ignored (immurok auth surface active)") }
            return
        }
        // Live re-check: the host might be currently requesting authentication
        // (focused password field or visible TouchID/SecurityAgent sheet) but
        // the lastAuthFlowAt timestamp didn't get set in time. The 0x21 match
        // arrives ~600ms after touch and the AX queries that detect auth
        // context can take 100-500ms; the 0x23 long-press arrives at 1s.
        // When AX is still in flight at 1s, lastAuthFlowAt is nil and the
        // long-press would lock the screen the user is trying to unlock into.
        // Re-querying AX here (we're on main, callback dispatched via
        // BLEManager's DispatchQueue.main.async) catches that race.
        if isSecureInputFocused() {
            NSLog("Lock request ignored: password field focused")
            Task { @MainActor in LogManager.shared.log("Lock request ignored (password field active)") }
            return
        }
        var localAuthVisible = false
        if case .notPresent = AuthContextDetector().localAuthDialog() {} else { localAuthVisible = true }
        if localAuthVisible || findUsePasswordButton() != nil {
            NSLog("Lock request ignored: TouchID/auth dialog active")
            Task { @MainActor in LogManager.shared.log("Lock request ignored (auth dialog visible)") }
            return
        }
        NSLog("Lock request: locking screen")
        Task { @MainActor in LogManager.shared.log("Locking screen (long press)") }
        // 锁定确认音：长按锁屏没有其它即时反馈，声音确认指令已生效。
        // 放在所有抑制检查之后，只有真正执行锁定才响。空串 = 静音。
        let lockSound = UserDefaults.standard.string(forKey: "immurok.lockSound") ?? "Bottle"
        if !lockSound.isEmpty {
            NSSound(named: lockSound)?.play()
        }
        // Drop any pre-authorization a preceding 0x21 may have set; locking
        // makes that auth context invalid anyway.
        pamSocketServer?.clearPreAuthorization()
        lockScreen()
    }

    /// Lock the macOS user session.
    /// 首选 login.framework 的私有函数 SACLockScreenImmediate：直接锁屏，不经过
    /// 键盘事件，所以不受键盘布局、用户改键、辅助功能权限影响。
    /// （旧实现调的 CGSession 在 macOS 11 起已不存在，实际一直落到按键兜底；
    /// 而兜底发的是固定虚拟键码 0x0C，在 Dvorak 下是 '，系统收到 Ctrl-Cmd-' 不锁屏。）
    private func lockScreen() {
        typealias LockFn = @convention(c) () -> Int32
        if let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW),
           let sym = dlsym(handle, "SACLockScreenImmediate") {
            let rc = unsafeBitCast(sym, to: LockFn.self)()
            if rc == 0 { return }
            NSLog("lockScreen: SACLockScreenImmediate returned %d, falling back to keystroke", rc)
        } else {
            NSLog("lockScreen: SACLockScreenImmediate unavailable, falling back to keystroke")
        }
        Task { @MainActor in LogManager.shared.log("Lock: private API failed, using Ctrl-Cmd-Q fallback") }
        // 兜底：合成 Ctrl-Cmd-Q。系统按字符匹配快捷键，所以要按当前布局找出
        // 打出 "q" 的那个键码，不能写死 QWERTY 的 0x0C。用户改过快捷键或没给
        // 辅助功能权限时仍会失败。
        let key = Self.virtualKey(producing: "q") ?? 0x0C
        let src = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)
        down?.flags = [.maskCommand, .maskControl]
        up?.flags = [.maskCommand, .maskControl]
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    /// 在当前键盘布局下找出不带修饰键时打出指定字符的虚拟键码。
    static func virtualKey(producing character: String) -> CGKeyCode? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buf -> CGKeyCode? in
            guard let layout = buf.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            for code in 0..<UInt16(128) {
                var deadKeys: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let err = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                         OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys,
                                         chars.count, &length, &chars)
                if err == noErr, length > 0,
                   String(utf16CodeUnits: chars, count: length) == character {
                    return CGKeyCode(code)
                }
            }
            return nil
        }
    }

    /// Check if a password field (AXSecureTextField) is currently focused
    private func isSecureInputFocused() -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedElement: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedElement) == .success else {
            return false
        }
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(focusedElement as! AXUIElement, kAXSubroleAttribute as CFString, &subrole)
        return (subrole as? String) == "AXSecureTextField"
    }

    /// 把 Automation 条目的密码注入已识别的密码框并按条目策略提交。条目没存密码返回 false（未做任何输入）。
    /// 注入步骤本身在 AutomationInjection（与 Automation 页的测试按钮共用）。
    @MainActor @discardableResult
    private func injectAutomationSecret(item: AutomationItem, field: AXUIElement, sheet: AXUIElement) -> Bool {
        guard AutomationInjection.injectSecret(item: item, field: field, sheet: sheet) else { return false }
        lastAuthFlowAt = Date()
        return true
    }

    /// 向 coreautha 密码页注入登录密码并点默认按钮。
    private func injectLocalAuthPassword(_ pw: String, field: AXUIElement, window: AXUIElement) {
        AutomationInjection.injectLocalAuthPassword(pw, field: field, window: window)
    }

    /// 按下「使用密码…」后轮询密码框出现，出现即注入（见 AutomationInjection）。
    private func awaitLocalAuthPasswordField(_ pw: String, attempt: Int) {
        AutomationInjection.awaitLocalAuthPasswordField(pw, attempt: attempt) { [weak self] injected in
            if injected { self?.lastAuthFlowAt = Date() }
        }
    }

    /// Find the "Use Password..." button in a TouchID auth sheet (AXSheet → AXButton)
    /// Returns (button, appName, sheetDescription) for logging
    private func findUsePasswordButton() -> (button: AXUIElement, appName: String, sheetTexts: [String])? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return nil }
        let appName = frontApp.localizedName ?? "pid=\(frontApp.processIdentifier)"
        guard let appElement = AXAppProbe.responsiveApplication(pid: frontApp.processIdentifier, tag: "front-sheet-scan") else { return nil }

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return nil }

        for window in windows {
            var childrenRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                  let children = childrenRef as? [AXUIElement] else { continue }

            for child in children {
                var roleRef: CFTypeRef?
                AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef)
                guard (roleRef as? String) == "AXSheet" else { continue }

                // Found a sheet — collect text labels and look for password button.
                // 新系统（实测 macOS 27 系统设置解锁）里 sheet 内容包在一层 AXGroup(AXHostingView) 里，
                // 所以有界下钻收集，而不是只看 sheet 的直接子节点。
                var texts: [String] = []
                var buttons: [AXUIElement] = []
                var hasTouchIDImage = false
                func collect(_ el: AXUIElement, depth: Int) {
                    if depth > 3 { return }
                    var kidsRef: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kidsRef) == .success,
                          let kids = kidsRef as? [AXUIElement] else { return }
                    for kid in kids {
                        var elRoleRef: CFTypeRef?
                        AXUIElementCopyAttributeValue(kid, kAXRoleAttribute as CFString, &elRoleRef)
                        switch elRoleRef as? String ?? "" {
                        case "AXStaticText":
                            var valRef: CFTypeRef?
                            AXUIElementCopyAttributeValue(kid, kAXValueAttribute as CFString, &valRef)
                            if let text = valRef as? String, !text.isEmpty { texts.append(text) }
                        case "AXButton":
                            buttons.append(kid)
                        case "AXImage":
                            var idRef: CFTypeRef?
                            AXUIElementCopyAttributeValue(kid, kAXIdentifierAttribute as CFString, &idRef)
                            if (idRef as? String) == "touchid" { hasTouchIDImage = true }
                        case "AXGroup":
                            collect(kid, depth: depth + 1)
                        default:
                            break
                        }
                    }
                }
                collect(child, depth: 0)

                // 新版 LocalAuthentication 界面：touchid 图标（语言无关）+ 恰好两个按钮
                // [使用密码…, 取消]（实测顺序，与 coreautha 独立窗口一致）→ 取第一个。
                if hasTouchIDImage, buttons.count == 2 {
                    return (buttons[0], appName, texts)
                }
                // 旧版界面：按文案识别，最后一个按钮是「使用密码…」。有 touchid 图标却不是两个按钮的
                // 属于未知变体，不猜（避免误点取消）。
                let isTouchIDSheet = !hasTouchIDImage && texts.contains { $0.contains("Touch ID") || $0.contains("触控") }
                if isTouchIDSheet, let lastBtn = buttons.last {
                    return (lastBtn, appName, texts)
                }
            }
        }
        return nil
    }

    // MARK: - Sign in with Apple password page

    /// 「使用密码…」已按下、正在等密码框时为 true：期间的触摸不再按键或填写。只在主线程读写。
    private var signInWithAppleInFlight = false

    /// 每 100ms 查一次 sheet 的下一页，最多 4 秒：「Sign In」之后出现 Apple Watch 页就按「使用密码…」（只按一次），
    /// 出现密码页就填入并提交；超时或页面消失则放弃，不输入任何东西。
    @MainActor
    private func awaitSignInWithApplePasswordField(attempt: Int, usePasswordPressed: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            var pressed = usePasswordPressed
            switch AuthContextDetector().signInWithApplePage() {
            case .password(let item, let field, let container)?:
                self.signInWithAppleInFlight = false
                LogManager.shared.log("[inject] Sign in with Apple password page ready (+\((attempt + 1) * 100)ms)")
                self.injectAutomationSecret(item: item, field: field, sheet: container)
                return
            case .usePassword(_, let button)? where !pressed:
                let err = AXUIElementPerformAction(button, kAXPressAction as CFString)
                LogManager.shared.log("[inject] Sign in with Apple → press 'Use Password…' (+\((attempt + 1) * 100)ms, AXError=\(err.rawValue))")
                pressed = true
            default:
                break
            }
            if attempt < 39 {
                self.awaitSignInWithApplePasswordField(attempt: attempt + 1, usePasswordPressed: pressed)
            } else {
                self.signInWithAppleInFlight = false
                LogManager.shared.log("[inject] Sign in with Apple password page did not appear, skip")
            }
        }
    }

    // MARK: - SecurityAgent standalone Touch ID window

    /// SecurityAgent 页面的扁平内容（窗口 > AXGroup(AXHostingView) > 文字/图标/输入框/按钮）。
    private struct SecurityAgentPage {
        var texts: [String] = []
        var buttons: [AXUIElement] = []
        var textFields = 0
        var secureFields = 0
        var images = 0
    }

    private func securityAgentPage(_ window: AXUIElement) -> SecurityAgentPage {
        var page = SecurityAgentPage()
        let windowControls: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXFullScreenButton", "AXZoomButton"]
        func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
            var ref: CFTypeRef?
            AXUIElementCopyAttributeValue(el, name as CFString, &ref)
            return ref
        }
        func collect(_ el: AXUIElement, depth: Int) {
            guard depth <= 3, let kids = attr(el, kAXChildrenAttribute) as? [AXUIElement] else { return }
            for kid in kids {
                let subrole = attr(kid, kAXSubroleAttribute) as? String ?? ""
                switch attr(kid, kAXRoleAttribute) as? String ?? "" {
                case "AXStaticText":
                    if let text = attr(kid, kAXValueAttribute) as? String, !text.isEmpty { page.texts.append(text) }
                case "AXButton":
                    if !windowControls.contains(subrole) { page.buttons.append(kid) }
                case "AXTextField":
                    if subrole == "AXSecureTextField" { page.secureFields += 1 } else { page.textFields += 1 }
                case "AXImage":
                    page.images += 1
                case "AXGroup":
                    collect(kid, depth: depth + 1)
                default:
                    break
                }
            }
        }
        collect(window, depth: 0)
        return page
    }

    private func buttonLabel(_ button: AXUIElement) -> String {
        for name in [kAXTitleAttribute, kAXDescriptionAttribute] {
            var ref: CFTypeRef?
            AXUIElementCopyAttributeValue(button, name as CFString, &ref)
            if let s = ref as? String, !s.isEmpty { return s }
        }
        return ""
    }

    /// 窗口的取消键（AXCancelButton），用于确认按钮顺序。
    private func cancelButton(of window: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXCancelButtonAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    /// SecurityAgent 以独立窗口（不是 sheet，也不一定挂在前台 App 上）弹出的 Touch ID 授权页，
    /// 例如 Installer「正在尝试安装新软件」（system.install.software）。实测结构（macOS 27）：
    ///   AXWindow > AXGroup(AXHostingView) > AXImage×2、说明文字×2、AXButton「使用密码…」、AXButton「取消」
    /// 没有 touchid 标识，所以判据是：Apple 平台签名的 SecurityAgent + 无任何输入框 + 有图标 +
    /// 恰好两个按钮，且第一个以省略号结尾（「使用密码…」，各语言通用）、不是窗口的取消键。
    /// 这样不会误点「允许/拒绝」这类确认框。
    @MainActor
    private func findSecurityAgentTouchIDPage() -> (usePasswordButton: AXUIElement, window: AXUIElement, texts: [String])? {
        let bundleID = "com.apple.SecurityAgent"
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
            let pid = app.processIdentifier
            guard let appEl = AXAppProbe.responsiveApplication(pid: pid, tag: "securityagent-scan") else { continue }
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else { continue }
            for window in windows {
                let page = securityAgentPage(window)
                guard page.textFields == 0, page.secureFields == 0, page.images > 0, page.buttons.count == 2 else { continue }
                let first = page.buttons[0]
                let label = buttonLabel(first)
                guard label.hasSuffix("…") || label.hasSuffix("...") else { continue }
                if let cancel = cancelButton(of: window), CFEqual(cancel, first) { continue }
                guard InjectionWhitelist.processSatisfies(pid: pid, bundleID: bundleID, signing: .applePlatform) else {
                    LogManager.shared.log("SecurityAgent window → signature check failed, skip")
                    return nil
                }
                return (first, window, page.texts)
            }
        }
        return nil
    }

    /// 按下「使用密码…」后等同一窗口换成密码页（用户名 + 密码框 + [确认, 取消]），
    /// 然后预授权 `authorization` 并用 AX 按确认键提交空密码（实测焦点停在窗口上、
    /// 窗口也没有 AXDefaultButton，所以不发回车）。最多等约 2 秒。
    @MainActor
    private func awaitSecurityAgentPasswordPage(_ window: AXUIElement, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            let page = self.securityAgentPage(window)
            guard page.secureFields == 1, page.buttons.count == 2 else {
                if attempt < 20 { self.awaitSecurityAgentPasswordPage(window, attempt: attempt + 1) }
                else { LogManager.shared.log("SecurityAgent password page did not appear, skip") }
                return
            }
            let cancel = self.cancelButton(of: window)
            let confirm = page.buttons.first { b in cancel.map { !CFEqual($0, b) } ?? true } ?? page.buttons[0]
            LogManager.shared.log("→ SecurityAgent: pre-auth authorization 3s + press '\(self.buttonLabel(confirm))'")
            self.pamSocketServer?.setPreAuthorization(duration: 3.0, services: ["authorization"])
            AXUIElementPerformAction(confirm, kAXPressAction as CFString)
        }
    }

    /// Apple Watch 解锁认证是否正在进行：扫描锁屏(loginwindow)AX 树里是否出现
    /// "Apple Watch" 相关文案。锁屏时 loginwindow 是 frontmost，可读其 AX 文本
    /// （同 findUsePasswordButton 的前提）。"Apple Watch" 是品牌名，各语言一致。
    private func isAppleWatchAuthInProgress() -> Bool {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.bundleIdentifier == "com.apple.loginwindow"
                || frontApp.localizedName == "loginwindow" else { return false }
        let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)
        var texts: [String] = []
        collectStaticTexts(appElement, into: &texts, depth: 0, maxDepth: 6)
        return texts.contains { $0.range(of: "Apple Watch", options: .caseInsensitive) != nil }
    }

    /// 递归收集 AX 树里的 AXStaticText 文本（有界深度/数量，避免卡顿）。
    private func collectStaticTexts(_ element: AXUIElement, into texts: inout [String],
                                    depth: Int, maxDepth: Int) {
        if depth > maxDepth || texts.count > 200 { return }
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        if (roleRef as? String) == "AXStaticText" {
            var valRef: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valRef)
            if let t = valRef as? String, !t.isEmpty { texts.append(t) }
        }
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for c in children {
                collectStaticTexts(c, into: &texts, depth: depth + 1, maxDepth: maxDepth)
            }
        }
    }

    /// Check if screensaver/loginwindow is showing
    private func isScreensaverWindowVisible() -> Bool {
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }

        for window in windowList {
            guard let ownerName = window[kCGWindowOwnerName as String] as? String else {
                continue
            }

            // Check for loginwindow (lock screen) or ScreenSaverEngine
            if ownerName == "loginwindow" || ownerName == "ScreenSaverEngine" {
                // Also check if window is on screen and has reasonable size
                if let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                   let width = bounds["Width"], let height = bounds["Height"],
                   width > 100 && height > 100 {
                    return true
                }
            }
        }
        return false
    }

    /// Wait for password field (AXSecureTextField) to appear, polling every 10ms.
    private func waitForPasswordField(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        let startTime = CFAbsoluteTimeGetCurrent()

        func check() {
            if isSecureInputFocused() {
                completion(true)
                return
            }

            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            if elapsed >= timeout {
                completion(false)
                return
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
                check()
            }
        }

        check()
    }

    /// Wait for screensaver window to appear with timeout
    private func waitForScreensaverWindow(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        let startTime = CFAbsoluteTimeGetCurrent()
        let checkInterval: TimeInterval = 0.1

        func checkWindow() {
            if isScreensaverWindowVisible() {
                completion(true)
                return
            }

            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            if elapsed >= timeout {
                completion(false)
                return
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + checkInterval) {
                checkWindow()
            }
        }

        checkWindow()
    }

    // MARK: - Keyboard Simulation

    #if UNLOCK_DIAGNOSTICS
    // Marker trials never load the password. Verification is a single, PID-bound
    // submission with fresh focus checks, independent of the normal retry loop.
    @MainActor
    func postDiagnosticEvent(_ strategy: UnlockTrial, pid: pid_t, verify: Bool) -> String? {
        let started = ProcessInfo.processInfo.systemUptime
        @MainActor func rejection() -> String? {
            guard UnlockDiagnostics.shared.active, UnlockDiagnostics.shared.phase == .locked,
                  BLEManager.shared.isDeviceVerified, LockProbe.locked == true else { return "session changed" }
            if hasPhysicalModifiersDown() { return "modifier held" }
            if isDisplayAsleep() { return "display asleep" }
            if isAppleWatchAuthInProgress() { return "watch prompt active" }
            if pamSocketServer?.hasPendingRequest() == true { return "pending PAM request" }
            let probe = LockProbe()
            if let reason = probe.rejection(password: verify, activate: strategy.activate) { return reason }
            guard probe.front?.processIdentifier == pid else { return "target changed" }
            return ProcessInfo.processInfo.systemUptime - started < 1.5 ? nil : "event deadline passed"
        }
        if let reason = rejection() { return reason }
        guard let source = CGEventSource(stateID: .hidSystemState) else { return "event source unavailable" }
        let key = CGKeyCode(strategy == .D ? kVK_ANSI_A : kVK_Space)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return "event creation failed" }
        down.flags = []
        up.flags = []
        if !verify {
            if strategy != .D {
                var letter: UniChar = 97
                down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &letter)
            }
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return nil
        }
        guard strategy != .D, UserDefaults.standard.bool(forKey: "immurok.screenUnlockEnabled"),
              !UserDefaults.standard.bool(forKey: "immurok.autoUnlockSuspended"),
              let password = ImmurokSecurity.shared.loadPassword(), !password.isEmpty,
              let enter = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: true),
              let release = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: false)
        else { return "unlock disabled, suspended, or password/Return unavailable" }
        // Keep the same Unicode chunk size as the regular unlock path.
        let units = Array(password.utf16)
        for i in stride(from: 0, to: units.count, by: 20) {
            if let reason = rejection() { return reason }
            units.withUnsafeBufferPointer { buffer in
                down.keyboardSetUnicodeString(stringLength: min(20, units.count - i),
                                              unicodeString: buffer.baseAddress!.advanced(by: i))
            }
            down.postToPid(pid)
            up.postToPid(pid)
        }
        if let reason = rejection() { return reason }
        enter.flags = []
        release.flags = []
        enter.postToPid(pid)
        release.postToPid(pid)
        return nil
    }
    #endif

    private func fakeKeyStrokes(_ string: String) {
        let src = CGEventSource(stateID: .hidSystemState)

        // Clear any stuck modifier keys (e.g. CTRL from BLE HID wake key)
        // by posting flagsChanged with empty flags before typing
        if let flagsEvent = CGEvent(source: src) {
            flagsEvent.type = .flagsChanged
            flagsEvent.flags = []
            flagsEvent.post(tap: .cghidEventTap)
        }

        let PER = 20
        let uniCharCount = string.utf16.count
        var strIndex = string.utf16.startIndex

        for offset in stride(from: 0, to: uniCharCount, by: PER) {
            let pressEvent = CGEvent(keyboardEventSource: src, virtualKey: 49, keyDown: true)
            let len = offset + PER < uniCharCount ? PER : uniCharCount - offset
            let buffer = UnsafeMutablePointer<UniChar>.allocate(capacity: len)
            defer { buffer.deallocate() }

            for i in 0..<len {
                buffer[i] = string.utf16[strIndex]
                strIndex = string.utf16.index(after: strIndex)
            }

            pressEvent?.keyboardSetUnicodeString(stringLength: len, unicodeString: buffer)
            pressEvent?.post(tap: .cghidEventTap)
            CGEvent(keyboardEventSource: src, virtualKey: 49, keyDown: false)?.post(tap: .cghidEventTap)
        }

        // Return key
        CGEvent(keyboardEventSource: src, virtualKey: 0x34, keyDown: true)?.post(tap: .cghidEventTap)
        CGEvent(keyboardEventSource: src, virtualKey: 0x34, keyDown: false)?.post(tap: .cghidEventTap)
    }

    private func sendEnterKey() {
        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(keyboardEventSource: src, virtualKey: 0x34, keyDown: true)?.post(tap: .cghidEventTap)
        CGEvent(keyboardEventSource: src, virtualKey: 0x34, keyDown: false)?.post(tap: .cghidEventTap)
    }

    // MARK: - Setup Wizard

    @MainActor
    private func checkAndShowSetupWizard() {
        let setupManager = SetupManager.shared
        let wizardDone = UserDefaults.standard.bool(forKey: SetupWizardView.completedKey)

        // 关键项缺失（PAM/辅助功能）始终唤起引导；
        // 用户从未走完/跳过引导（未写 completed 标记）也唤起——覆盖配对、
        // 密码、指纹等仅引导流程覆盖的首次设置项。
        if setupManager.needsSetup || !wizardDone {
            NSLog("Setup incomplete (needsSetup=%@, wizardDone=%@), showing wizard",
                  setupManager.needsSetup ? "yes" : "no", wizardDone ? "yes" : "no")
            NotificationCenter.default.post(name: .openSetupWizard, object: nil)
        } else {
            NSLog("Setup complete: PAM=%@, Accessibility=%@",
                  setupManager.isPAMModuleInstalled ? "yes" : "no",
                  setupManager.hasAccessibilityPermission ? "yes" : "no")
        }
    }

    // MARK: - Authorization Repair Notification

    /// pam.d 行丢失时发一次系统通知(同一未修复状态不重复打扰)。
    /// 覆盖 authorization(全版本)和 /etc/pam.d/sudo(仅 macOS 13.x)。
    private var didNotifyAuthorizationRepair = false
    @MainActor
    private func maybeNotifyAuthorizationRepair() {
        guard SetupManager.shared.needsPAMRepair else {
            didNotifyAuthorizationRepair = false  // 已修复 → 重置,下次再丢可再次通知
            return
        }
        guard !didNotifyAuthorizationRepair else { return }
        didNotifyAuthorizationRepair = true

        SystemNotifier.post(subtitle: "notify.authrepair.title".localized,
                            body: "notify.authrepair.body".localized,
                            identifier: "immurok.authrepair",
                            action: .openStatusTab)
    }

    // MARK: - Accessibility Permission

    private func sendPermissionNotification() {
        SystemNotifier.post(subtitle: "notify.accessibility.subtitle".localized,
                            body: "notify.accessibility.body".localized,
                            identifier: "immurok.accessibility",
                            action: .openPermissionsTab)
    }

    /// 固件新版本系统通知（明确升级提示）。点通知不能直接回调 App，
    /// 引导用户从菜单栏「固件升级」打开窗口。
    private func sendFirmwareUpdateNotification(version: String) {
        SystemNotifier.post(subtitle: "firmware.notify.subtitle".localized,
                            body: String(format: "firmware.notify.body".localized, version),
                            identifier: "immurok.fw.update",
                            action: .openUpdateWindow)
    }

    /// App 新版本系统通知。点通知不能直接回调 App，引导用户从设置「关于」页安装。
    private func sendAppUpdateNotification(version: String) {
        SystemNotifier.post(subtitle: "appupdate.notify.subtitle".localized,
                            body: String(format: "appupdate.notify.body".localized, version),
                            identifier: "immurok.app.update",
                            action: .openUpdateWindow)
    }

    /// 固件升级完成系统通知。
    private func sendFirmwareDoneNotification(version: String) {
        SystemNotifier.post(subtitle: "firmware.done.subtitle".localized,
                            body: String(format: "firmware.done.body".localized, version),
                            identifier: "immurok.fw.done")
    }

    // MARK: - Login Item Registration

    private func registerLoginItem() {
        let service = SMAppService.mainApp

        switch service.status {
        case .notRegistered:
            NSLog("Registering as login item...")
            do {
                try service.register()
                NSLog("Registered as login item")
            } catch {
                NSLog("Failed to register as login item: %@", error.localizedDescription)
            }
        case .enabled:
            NSLog("Already registered as login item")
        case .requiresApproval:
            NSLog("Login item requires approval in System Settings")
        case .notFound:
            NSLog("Login item service not found")
        @unknown default:
            NSLog("Unknown login item status")
        }
    }

    // MARK: - Quick Fill

    private func setupQuickFill() {
        guard globalHotKey == nil else { return }
        globalHotKey = GlobalHotKey()
        globalHotKey?.onTrigger = { [weak self] in
            self?.toggleQuickFill()
        }
        globalHotKey?.register()
        NSLog("Quick Fill hotkey registered")
    }

    private func teardownQuickFill() {
        quickFillPanel?.close()
        quickFillPanel = nil
        globalHotKey?.unregister()
        globalHotKey = nil
    }

    private func toggleQuickFill() {
        if quickFillPanel?.isVisible == true {
            quickFillPanel?.close()
        } else {
            let p = QuickFillPanel()
            // Mirror the PAM `onAuthSuccess` hookup so QuickFill's
            // fingerprint-gated reads (OTP / API / SSH) refresh
            // lastAuthFlowAt — needed because the trailing 0x23
            // LOCK_REQUEST arrives milliseconds after the OTP response
            // on the same BLE callback queue, and isVerifying flips to
            // false before handleLockRequest can read it.
            p.onAuthSuccess = { [weak self] in
                self?.lastAuthFlowAt = Date()
            }
            p.show()
            quickFillPanel = p
        }
    }

    // MARK: - Static Helpers

    static func hasAccessibilityPermission() -> Bool {
        return AXIsProcessTrusted()
    }

    static func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
}
