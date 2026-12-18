import AppKit

extension NSScreen {
    /// The display under the mouse pointer, i.e. the one the user is working on.
    /// immurok is a menu-bar app without a key window, so `NSScreen.main` does not
    /// follow the user and often points at another display.
    static var underMouse: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? main
    }
}
