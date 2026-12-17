import AppKit
import Carbon.HIToolbox

/// 全局热键监听器（默认 Ctrl+\，可自定义）
/// Registered via Carbon `RegisterEventHotKey`, not an `NSEvent` monitor: global
/// monitors receive nothing while Secure Event Input is active (any focused password
/// field), which is exactly where Quick Fill is needed. Carbon hotkeys keep firing
/// there, except combinations of only Option or Option+Shift.
class GlobalHotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    var onTrigger: (() -> Void)?

    // UserDefaults keys
    static let keyCodeKey = "immurok.quickFillKeyCode"
    static let modifiersKey = "immurok.quickFillModifiers"

    // Default: Ctrl+\ (keyCode 42)
    static let defaultKeyCode: UInt16 = 42
    static let defaultModifiers: UInt = NSEvent.ModifierFlags.control.rawValue

    static var storedKeyCode: UInt16 {
        // keyCode 0 是字母 A，不能拿 0 当"未设置"哨兵，否则 Ctrl+A 等绑定被静默回落
        guard UserDefaults.standard.object(forKey: keyCodeKey) != nil else { return defaultKeyCode }
        return UInt16(UserDefaults.standard.integer(forKey: keyCodeKey))
    }

    static var storedModifiers: NSEvent.ModifierFlags {
        guard UserDefaults.standard.object(forKey: modifiersKey) != nil else {
            return NSEvent.ModifierFlags(rawValue: defaultModifiers)
        }
        return NSEvent.ModifierFlags(rawValue: UInt(UserDefaults.standard.integer(forKey: modifiersKey)))
    }

    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.control) { result |= UInt32(controlKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        return result
    }

    /// Option-only and Option+Shift-only hotkeys do not fire while Secure Event Input
    /// is active (macOS anti-keylogging rule), i.e. not in password fields.
    static func isOptionOnly(_ flags: NSEvent.ModifierFlags) -> Bool {
        let mods = flags.intersection([.control, .option, .command, .shift])
        return mods.contains(.option) && mods.isDisjoint(with: [.control, .command])
    }

    func register() {
        guard hotKeyRef == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        // Only one hotkey is registered, so any hotkey event for this handler is ours.
        let handlerStatus = InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return OSStatus(eventNotHandledErr) }
            let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { hotKey.onTrigger?() }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        guard handlerStatus == noErr else {
            NSLog("GlobalHotKey: InstallEventHandler failed: %d", handlerStatus)
            return
        }

        let hotKeyId = EventHotKeyID(signature: OSType(0x696D_6B71), id: 1) // 'imkq'
        let status = RegisterEventHotKey(UInt32(Self.storedKeyCode),
                                         Self.carbonModifiers(Self.storedModifiers),
                                         hotKeyId, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr {
            // eventHotKeyExistsErr: another app already owns this combination.
            NSLog("GlobalHotKey: RegisterEventHotKey failed: %d", status)
            unregister()
        }
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
    }

    deinit {
        unregister()
    }

    // MARK: - Display

    /// Format a keyCode + modifiers as human-readable string (e.g., "⌃\")
    static func displayString(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> String {
        var parts: [String] = []
        let check = modifiers.intersection([.control, .option, .command, .shift])
        if check.contains(.control) { parts.append("⌃") }
        if check.contains(.option) { parts.append("⌥") }
        if check.contains(.shift) { parts.append("⇧") }
        if check.contains(.command) { parts.append("⌘") }
        parts.append(keyName(for: keyCode))
        return parts.joined()
    }

    static var currentDisplayString: String {
        displayString(keyCode: storedKeyCode, modifiers: storedModifiers)
    }

    private static func keyName(for keyCode: UInt16) -> String {
        // Common key names
        let names: [UInt16: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
            8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
            16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
            23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
            30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P",
            37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\",
            43: ",", 44: "/", 45: "N", 46: "M", 47: ".",
            48: "Tab", 49: "Space", 50: "`",
            51: "⌫", 53: "Esc",
            96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8",
            101: "F9", 103: "F11", 105: "F13", 109: "F10", 111: "F12",
            118: "F4", 120: "F2", 122: "F1",
            123: "←", 124: "→", 125: "↓", 126: "↑",
            36: "↩", 76: "⌅",
        ]
        return names[keyCode] ?? "(\(keyCode))"
    }
}
