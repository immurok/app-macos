import SwiftUI

enum LowBatteryWarning {
    case ready, pending, acknowledged

    static func lowLevel(_ level: Int?) -> Int? {
        guard let level, (0...15).contains(level) else { return nil }
        return level
    }

    // A missing reading (including a disconnect) does not start a new warning cycle.
    mutating func update(level: Int?, screenLocked: Bool) -> (notify: Bool, panelLevel: Int?) {
        if let level, (30...100).contains(level) { self = .ready }
        guard let low = Self.lowLevel(level) else { return (false, nil) }
        let notify = self == .ready
        if notify { self = .pending }
        return (notify, self == .pending && !screenLocked ? low : nil)
    }
}

@MainActor
final class LowBatteryPanel {
    private var panel: NSPanel?
    private var displayedLevel: Int?

    func update(level: Int?, onDismiss: @escaping () -> Void) {
        guard level != displayedLevel else { return }
        guard let level else {
            panel?.orderOut(nil)
            panel?.contentView = nil
            panel = nil
            displayedLevel = nil
            return
        }

        let screen = panel?.screen ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let screen else { return }
        let window = panel ?? NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: false)
        let content = NSHostingView(rootView: LowBatteryCard(level: level, onDismiss: onDismiss))
        window.contentView = content
        window.setContentSize(content.fittingSize)
        let visible = screen.visibleFrame
        window.setFrameOrigin(NSPoint(x: visible.maxX - window.frame.width - 16, y: visible.minY + 16))
        if panel == nil {
            window.title = "notify.battery.low.subtitle".localized
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = true
            window.hidesOnDeactivate = false
            window.becomesKeyOnlyIfNeeded = true
            panel = window
            window.orderFrontRegardless()
        }
        displayedLevel = level
    }
}

private struct LowBatteryCard: View {
    let level: Int
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "battery.0")
                .font(.title)
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("notify.battery.low.subtitle".localized).font(.headline)
                Text("notify.battery.low.body".localized(level))
                    .fixedSize(horizontal: false, vertical: true)
                Button("common.ok".localized, action: onDismiss)
                    .padding(.top, 3)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(width: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}
