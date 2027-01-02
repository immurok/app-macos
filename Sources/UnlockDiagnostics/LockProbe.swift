#if UNLOCK_DIAGNOSTICS
import AppKit
import Carbon
import AuthInjectionKit

@MainActor
struct LockProbe {
    static let login = "com.apple.loginwindow"
    static let saver = "com.apple.ScreenSaver.Engine"
    static let psso = "com.apple.PlatformSSO.PlatformSSOUIAgent"
    static let names = [login: "loginwindow", saver: "saver", psso: "PSSO"]
    static var locked: Bool? {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?["CGSSessionScreenIsLocked"] ?? session?["ScreenIsLocked"]) as? Bool
    }

    // Resolve the macOS 27.3 SDK constant at runtime for builds using older SDKs.
    // An unknown option could silently fall back to generic AX trust.
    private static let targetKey: String? = {
        guard #available(macOS 27.3, *), let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "kAXTrustedCheckOptionTargetBundleIdentifier"),
              let key = symbol.load(as: Unmanaged<CFString>?.self) else { return nil }
        return key.takeUnretainedValue() as String
    }()

    static func targetAccess(_ app: NSRunningApplication) -> Bool? {
        guard let targetKey, let id = app.bundleIdentifier, trusted(app) else { return nil }
        return AXIsProcessTrustedWithOptions([targetKey: id] as CFDictionary)
    }

    static func environment(_ access: UnlockAccess) -> String {
        var size = 0
        var model = "unknown"
        if sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 {
            var bytes = [CChar](repeating: 0, count: size)
            if sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 { model = String(cString: bytes) }
        }
        let app = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let fw = BLEManager.shared.firmwareVersion ?? "?"
        let external = NSScreen.screens.filter { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayIsBuiltin(number.uint32Value) == 0
        }.count
        let layout = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
        var keyboard = "other"
        if let layout, let ptr = TISGetInputSourceProperty(layout, kTISPropertyInputSourceID) {
            let id = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
            if id.hasPrefix("com.apple.keylayout.") { keyboard = id }
        }
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(ProcessInfo.processInfo.operatingSystemVersionString) model=\(model) app=\(app) build=\(build) fw=\(fw) displays=\(NSScreen.screens.count) external=\(external) keyboard=\(keyboard) AX=\(access.ax) post=\(access.post)"
    }

    let front = NSWorkspace.shared.frontmostApplication
    var windows: [pid_t: Int] = [:]
    var active: pid_t?
    var owner: pid_t?
    var secure = false
    var summary = ""

    static func label(_ pid: pid_t?) -> String {
        guard let pid, let app = NSRunningApplication(processIdentifier: pid) else { return "unknown" }
        return names[app.bundleIdentifier ?? ""] ?? "other"
    }

    static func trusted(_ app: NSRunningApplication) -> Bool {
        guard let id = app.bundleIdentifier, names[id] != nil else { return false }
        return InjectionWhitelist.processSatisfies(pid: app.processIdentifier, bundleID: id, signing: .applePlatform)
    }

    init() {
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let rect = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (rect["Width"] ?? 0) > 100, (rect["Height"] ?? 0) > 100,
                  let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                  Self.names[id] != nil else { continue }
            windows[pid] = w[kCGWindowLayer as String] as? Int ?? -1
        }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        defer { AXUIElementSetMessagingTimeout(system, 0) }
        var errors: [String] = []
        func read(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(node, key as CFString, &value)
            if status != .success { errors.append("\(key)=\(status.rawValue)") }
            return value
        }
        func pid(_ node: AXUIElement) -> pid_t? {
            var id: pid_t = 0
            return AXUIElementGetPid(node, &id) == .success ? id : nil
        }
        if let value = read(system, kAXFocusedApplicationAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
            active = pid(value as! AXUIElement)
        }
        var role = "unknown"
        if let value = read(system, kAXFocusedUIElementAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
            let field = value as! AXUIElement
            AXUIElementSetMessagingTimeout(field, 0.05)
            owner = pid(field)
            if let name = read(field, kAXRoleAttribute) as? String {
                role = ["AXTextField", "AXWindow", "AXButton", "AXGroup"].contains(name) ? name : "other"
            }
            secure = (read(field, kAXSubroleAttribute) as? String) == "AXSecureTextField" && role == "AXTextField"
        }
        let visible = windows.map { "\(Self.label($0.key))@\($0.value)" }.sorted().joined(separator: ",")
        summary = "front=\(Self.label(front?.processIdentifier)) windows=\(visible) AXapp=\(Self.label(active)) field=\(Self.label(owner)) role=\(role) secure=\(secure) secureInput=\(IsSecureEventInputEnabled()) errors=\(errors.joined(separator: ","))"
    }

    // A hidden field can be probed with a harmless marker only. Never infer
    // password focus from a bundle identifier or from window visibility.
    func rejection(trial: UnlockTrial, activate: Bool) -> String? {
        let password = trial.usesPassword
        guard let front, Self.trusted(front) else { return "unverified front process" }
        let pid = front.processIdentifier
        if activate && front.bundleIdentifier == Self.psso { return "activation did not persist" }
        if windows[pid] == nil {
            // Some authentication agents use a host window. Only a harmless
            // marker is allowed in that case, with a verified lock window.
            guard !password, trial != .scopedMarker, windows.keys.contains(where: { id in
                guard let app = NSRunningApplication(processIdentifier: id) else { return false }
                return app.bundleIdentifier == Self.login && Self.trusted(app)
            }) else { return "no visible window owned by target" }
        }
        let access = UnlockAccess.current
        if let blocker = access.blocker(for: trial) { return blocker }
        if trial == .scopedMarker, let blocker = access.scopedMarkerBlocker(targetAX: Self.targetAccess(front)) {
            return blocker
        }
        guard UnlockPlan.focusAllowsInput(password: password, front: pid, active: active, owner: owner, secure: secure)
        else { return password && !secure ? "secure field unavailable" : "AX owner mismatch" }
        guard Self.locked == true, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        else { return "lock or focus changed" }
        return nil
    }
}
#endif
