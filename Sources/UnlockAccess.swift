import ApplicationServices
import CoreGraphics

/// AX trust can be scoped to individual apps. It does not imply permission
/// to send keyboard events through the global HID event stream.
struct UnlockAccess: Codable, Equatable {
    let ax: Bool
    let post: Bool

    static var current: Self {
        Self(ax: AXIsProcessTrusted(), post: CGPreflightPostEventAccess())
    }

    var blocker: String? {
        if !ax { return "Accessibility check failed" }
        if !post { return "Event posting preflight failed" }
        return nil
    }
}
