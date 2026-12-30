import SwiftUI
import AppKit

@MainActor
final class DisabledAuthHint {
    static let touchID = DisabledAuthHint()
    static let gui = DisabledAuthHint(gui: true)
    static func matchesPrivacyPrompt(front: String, owner: String, role: String) -> Bool {
        front == "com.apple.systempreferences" &&
        owner == "com.apple.settings.PrivacySecurity.extension" &&
        role == "AXSecureTextField"
    }
    private let isGUI: Bool
    private let defaults: UserDefaults
    private let muted: String
    private var panel: NSPanel?

    init(defaults: UserDefaults = .standard, gui: Bool = false) {
        isGUI = gui
        let prefix = gui ? "immurok.guiAuthHint" : "immurok.touchIDHint"
        muted = prefix + ".muted"
        self.defaults = defaults
    }

    func shouldShow() -> Bool {
        panel == nil && !defaults.bool(forKey: muted)
    }

    func show(open: @escaping () -> Void) {
        guard shouldShow() else { return }
        let point = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main else { return }
        let frame = screen.visibleFrame
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        let feature = isGUI ? "permission.authorization".localized : "Touch ID auto-fill"
        let tab = (isGUI ? "tab.permissions" : "tab.automation").localized
        let view = VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("immurok", systemImage: "touchid").foregroundStyle(.secondary)
                Spacer()
                Button { self.dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel(Text("authHint.close".localized))
            }
            Text("authHint.title".localized(feature)).font(.headline)
            Text("authHint.body".localized(feature, tab))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("authHint.mute".localized) {
                    self.defaults.set(true, forKey: self.muted)
                    self.dismiss()
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                Button("authHint.open".localized) {
                    self.dismiss()
                    open()
                }.buttonStyle(.borderedProminent)
            }
        }.padding(16).frame(width: 400).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        p.contentView = host
        p.setFrame(NSRect(x: frame.maxX-size.width-16, y: frame.maxY-size.height-16,
                          width: size.width, height: size.height), display: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .floating
        p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        panel = p
        p.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self, weak p] in
            if let p, self?.panel === p { self?.dismiss() }
        }
    }

    func dismiss() {
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }
}
