import ApprovalKit
import AppKit
import SwiftUI
import Combine

/// Self-drawn HUD overlay shown when an out-of-app process (sudo, screen unlock,
/// future MCP/agent integrations) requests fingerprint authorization. macOS
/// system notifications need explicit user permission and get suppressed by
/// Do-Not-Disturb / focus modes — neither acceptable for "you must touch the
/// device right now" prompts. So we paint our own.
///
/// The panel floats above all spaces and full-screen apps without stealing
/// focus, so a user typing in a terminal sees the prompt without losing their
/// caret.
@MainActor
final class AuthRequestOverlay {
    static let shared = AuthRequestOverlay()

    private var panel: NSPanel?
    private let state = AuthRequestState()
    private var dismissTimer: Timer?
    /// A manual PAM dismissal falls back to password authentication.
    var onReject: (() -> Void)?

    /// UserDefaults key + default for the prompt sound. Empty string = silent.
    /// Written by the picker in Settings → 权限 → imk CLI, mirroring
    /// `immurok.unlockSound` / `immurok.lockSound`.
    /// `nonisolated` so the settings UI can name them in a property
    /// initializer without hopping to the main actor.
    nonisolated static let soundDefaultsKey = "immurok.agentAuthSound"
    nonisolated static let defaultSoundName = "Ping"

    private init() {}

    func show(
        user: String,
        service: String,
        command: String? = nil,
        workingDirectory: String? = nil,
        inputs: [AuthRequestDetail] = [],
        sshKeys: [String] = [],
        chooseKey: ((Int) -> Void)? = nil,
        kind: AuthRequestKind = .commandRun,
        timeout: TimeInterval = 30.0,
        onReject: (() -> Void)? = nil
    ) {
        // 连发场景（imk run --agent 每条命令一次请求）：上一条的成功/失败
        // 终态还在 0.6s/1.2s 延迟隐藏中，新请求的 show() 已把面板拉回。
        // 不取消旧定时器的话，它到点会把新请求的等待面板悄悄 hide 掉。
        dismissTimer?.invalidate()
        dismissTimer = nil
        state.user = user
        state.service = service
        state.arm = nil
        state.command = command.map { Self.visible($0) }
        state.workingDirectory = workingDirectory.map { Self.visible($0, singleLine: true) }
        state.inputs = inputs
        state.sshKeys = sshKeys.map { Self.visible($0) }
        state.selectedKey = sshKeys.count > 1 ? -1 : 0
        state.chooseKey = chooseKey
        state.kind = kind
        state.timeout = timeout
        state.startedAt = ProcessInfo.processInfo.systemUptime
        state.status = .waiting
        self.onReject = onReject

        ensurePanel()
        resizePanelForCurrentState()
        positionPanelAtTopCenter()
        panel?.orderFrontRegardless()
        // The user just clicked a button in a system dialog — they are
        // looking at the screen, a beep would only be noise.
        if kind != .systemDialog { playPromptSound() }
    }

    /// Ask for an explicit start after recent fingerprint activity on legacy devices.
    func setConfirmation(_ confirm: (() -> Void)?) {
        state.arm = confirm
        resizePanelForCurrentState()
        positionPanelAtTopCenter()
    }

    /// Take the panel down immediately, without a terminal-state flash.
    /// Used when the user closes a system-dialog prompt to type a password.
    func hideNow() {
        hide()
    }

    /// Audible cue for the approval prompt. The panel deliberately never
    /// steals focus, so a user looking at another window (or another Space)
    /// can miss it entirely and the request just times out. A short beep is
    /// what makes an agent request noticeable while the terminal is in the
    /// background.
    private func playPromptSound() {
        let name = UserDefaults.standard.string(forKey: Self.soundDefaultsKey)
            ?? Self.defaultSoundName
        guard !name.isEmpty else { return }
        NSSound(named: name)?.play()
    }

    func reportRetry(remaining: Int) {
        state.status = .retrying(remaining: remaining)
    }

    /// True while the overlay panel is on screen (including the brief
    /// success/failure terminal-state delay between `dismiss()` and `hide()`).
    /// Used by AppDelegate.handleLockRequest to suppress long-press lock when
    /// the user is actively authenticating an agent request — the immurok
    /// overlay isn't an OS AXSecureTextField/SecurityAgent, so the AX-based
    /// auth-context probe in handleLockRequest can't see it.
    var isShowing: Bool {
        panel?.isVisible ?? false
    }

    func dismiss(status: AuthRequestState.Status) {
        onReject = nil
        state.chooseKey = nil
        state.arm = nil
        state.status = status
        // Brief delay so the user sees the success/failure terminal state
        // before the panel slides out.
        dismissTimer?.invalidate()
        let delay: TimeInterval = (status == .approved) ? 0.6 : 1.2
        dismissTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] timer in
            Task { @MainActor in
                guard let self, self.dismissTimer === timer else { return }
                self.hide()
            }
        }
    }

    /// Replaces characters that are invisible or reorder their neighbours (control characters,
    /// bidi overrides, zero-width spaces) with a marker like `⟨U+202E⟩`.
    nonisolated static func visible(_ text: String, singleLine: Bool = false) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let isPlain: Bool
            switch scalar.properties.generalCategory {
            case .control: isPlain = !singleLine && (scalar == "\n" || scalar == "\t")
            case .spaceSeparator: isPlain = scalar == " "
            case .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: isPlain = false
            default: isPlain = !scalar.properties.isDefaultIgnorableCodePoint && scalar != "\u{2800}"
            }
            if isPlain { result.append(scalar) }
            else { result.append(contentsOf: String(format: "⟨U+%04X⟩", scalar.value).unicodeScalars) }
        }
        return String(result)
    }

    /// Decide whether a wrapped command looks like a secret read.
    /// Conservative — only matches direct top-level `imk get` / `imk-cli`
    /// invocations. A command like `bash -c 'imk get ...'` or `python
    /// uses-imk-internally.py` falls through to .commandRun; we'd need
    /// inner-call notifications (separate feature) to flag those.
    /// `nonisolated` because callers (PAM socket thread) aren't on the
    /// main actor — pure string parsing, no UI state touched.
    nonisolated static func classify(command: String) -> AuthRequestKind {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        let first = trimmed.split(separator: " ").first.map(String.init) ?? ""
        // Strip any path prefix: /usr/local/bin/imk, ./imk, etc.
        let bin = (first as NSString).lastPathComponent
        guard bin == "imk" else { return .commandRun }
        // The next token determines whether this is a read.
        let parts = trimmed.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return .commandRun }
        let sub = String(parts[1])
        return (sub == "get") ? .secretAccess : .commandRun
    }

    private func hide() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        onReject = nil
        state.command = nil
        state.workingDirectory = nil
        state.inputs = []
        state.arm = nil
        state.sshKeys = []
        state.chooseKey = nil
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let initialFrame = NSRect(
            x: 0, y: 0,
            width: AuthRequestPanelMetrics.width,
            height: AuthRequestPanelMetrics.heightCompact
        )
        let hosting = NSHostingView(rootView: AuthRequestView(
            state: state,
            onReject: { [weak self] in self?.onReject?() }
        ))
        hosting.frame = initialFrame
        hosting.autoresizingMask = [.width, .height]

        let p = NSPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.contentView = hosting
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.isMovableByWindowBackground = false
        p.hidesOnDeactivate = false
        // Don't steal keyboard focus from the user's terminal. A button click
        // would otherwise route through the panel as key window, leaving the
        // terminal unable to receive keystrokes (visible after Cancel: sudo
        // prompts for password but typing goes nowhere).
        p.becomesKeyOnlyIfNeeded = true
        panel = p
    }

    private func positionPanelAtTopCenter() {
        guard let panel = panel else { return }
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let x = visible.midX - size.width / 2
        // 24pt below the menu bar
        let y = visible.maxY - size.height - AuthRequestPanelMetrics.topInset
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// Match the panel height to the content. Without a command line we can
    /// stay at the compact height; with a command the panel grows with the
    /// command text up to `commandMaxHeight`, beyond that the pill scrolls.
    private func resizePanelForCurrentState() {
        guard let panel = panel else { return }
        let layout = AuthRequestPanelMetrics.layout(
            command: state.command, hasDirectory: state.workingDirectory != nil,
            inputs: state.inputs, hasKeys: !state.sshKeys.isEmpty, hasStart: state.arm != nil)
        state.layout = layout
        var f = panel.frame
        f.size = NSSize(width: AuthRequestPanelMetrics.width, height: layout.height)
        panel.setFrame(f, display: true)
    }
}

/// Only the app supplies help text. Wire inputs carry a title and content only.
struct AuthRequestDetail {
    let title: String
    let content: String
    let help: String?

    init(title: String, content: String, help: String? = nil) {
        self.title = AuthRequestOverlay.visible(title)
        self.content = AuthRequestOverlay.visible(content)
        self.help = help
    }

    static func sudo(for request: AgentApprovalBody) -> Self? {
        guard request.agent, request.directSudo || request.allowSudo else { return nil }
        return Self(title: "sudo", content: (request.directSudo ? "approval.direct" : "approval.tree").localized,
                    help: "approval.sudo.help".localized)
    }
}

enum AuthRequestPanelMetrics {
    static let width: CGFloat = 440
    static let topInset: CGFloat = 24
    static let directorySpacing: CGFloat = 7
    static let directoryHeight: CGFloat = 16
    static let heightCompact: CGFloat = 110
    /// Panel height with a command of up to two lines.
    static let heightWithCommand: CGFloat = 156

    static let commandFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    /// Width the command text wraps at: panel minus paddings, icon, "$" and pill insets.
    /// Estimated, not measured from the layout. Too small only adds blank
    /// space, too large lets the pill scroll a bit early; nothing is ever cut off.
    static let commandTextWidth: CGFloat = 320
    /// The panel grows with the command up to 40 % of the height of the
    /// smallest screen (~28 lines on a laptop), so typical commands are fully visible
    /// without scrolling; only beyond that the pill scrolls.
    static var screenHeight: CGFloat { NSScreen.screens.map(\.visibleFrame.height).min() ?? 800 }
    static var commandMaxHeight: CGFloat { floor(screenHeight * 0.4) }
    /// Title, spacing and pill insets around the text of one input.
    static let inputChrome: CGFloat = 34

    struct Layout {
        var height: CGFloat = heightCompact
        var commandHeight: CGFloat = 0
        var inputsHeight: CGFloat = 0
    }

    static func layout(command: String?, hasDirectory: Bool, inputs: [AuthRequestDetail],
                       hasKeys: Bool, hasStart: Bool) -> Layout {
        var layout = Layout()
        if let command, !command.isEmpty {
            layout.commandHeight = commandTextHeight(command)
            if hasDirectory {
                // Header, pill insets, footer and outer padding. The directory
                // replaces the extra space previously reserved above the footer.
                layout.height = 100 + layout.commandHeight
            } else {
                layout.height = heightWithCommand + max(0, layout.commandHeight - 2 * commandLineHeight)
            }
        }
        if hasDirectory { layout.height += directorySpacing + directoryHeight }
        if hasKeys { layout.height += 30 }
        if hasStart { layout.height += 32 }
        let total = inputs.reduce(CGFloat(0)) { $0 + inputChrome + inputTextHeight($1.content, sharedBy: inputs.count) }
        let available = max(0, screenHeight - topInset - layout.height)
        layout.inputsHeight = min(total, commandMaxHeight * 0.8, available)
        layout.height += layout.inputsHeight
        return layout
    }

    /// All inputs together get a third of the screen height; beyond their share they scroll.
    static func inputTextHeight(_ text: String, sharedBy count: Int) -> CGFloat {
        let share = floor(commandMaxHeight * 0.8 / CGFloat(max(1, count))) - inputChrome
        return min(commandTextHeight(text), max(share, 2 * commandLineHeight))
    }
    static var commandLineHeight: CGFloat {
        ceil(commandFont.ascender - commandFont.descender + commandFont.leading)
    }

    /// Height of the full command text when wrapped, capped at `commandMaxHeight`.
    static func commandTextHeight(_ text: String) -> CGFloat {
        let full = (text as NSString).boundingRect(
            with: NSSize(width: commandTextWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin],
            attributes: [.font: commandFont]
        ).height
        return min(max(ceil(full), commandLineHeight), commandMaxHeight)
    }
}

@MainActor
final class AuthRequestState: ObservableObject {
    enum Status: Equatable {
        case waiting
        case retrying(remaining: Int)
        case approved
        case denied
        case timedOut
    }

    @Published var user: String = ""
    @Published var service: String = ""
    @Published var sshKeys: [String] = []
    @Published var selectedKey = 0
    @Published var arm: (() -> Void)?
    var chooseKey: ((Int) -> Void)?
    @Published var command: String? = nil
    @Published var workingDirectory: String?
    @Published var layout = AuthRequestPanelMetrics.Layout()
    @Published var inputs: [AuthRequestDetail] = []
    @Published var kind: AuthRequestKind = .commandRun
    @Published var timeout: TimeInterval = 30
    @Published var startedAt = ProcessInfo.processInfo.systemUptime
    @Published var status: Status = .waiting
}

/// Describe the operation independently of which client initiated it.
enum AuthRequestKind {
    case commandRun
    case secretAccess
    case sshSigning
    case systemDialog

    var usesKey: Bool { self == .secretAccess || self == .sshSigning }

    var waitingTitle: String {
        switch self {
        case .sshSigning: return "auth.overlay.waiting.signing".localized
        case .secretAccess: return "auth.overlay.waiting.secret".localized
        case .commandRun, .systemDialog: return "auth.overlay.waiting".localized
        }
    }

    var touchHint: String {
        switch self {
        case .sshSigning: return "auth.overlay.subtitle.touch.signing".localized
        case .secretAccess: return "auth.overlay.subtitle.touch.secret".localized
        case .systemDialog: return "auth.overlay.subtitle.touch.dialog".localized
        case .commandRun: return "auth.overlay.subtitle.touch".localized
        }
    }
}

private struct AuthRequestView: View {
    @ObservedObject var state: AuthRequestState
    let onReject: () -> Void
    private let timer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
    @State private var now = ProcessInfo.processInfo.systemUptime

    private var canReject: Bool {
        switch state.status {
        case .waiting, .retrying: return true
        default:                  return false
        }
    }

    private var remainingSeconds: Int {
        max(0, Int(ceil(state.timeout - (now - state.startedAt))))
    }

    private var progressFraction: Double {
        let elapsed = (now - state.startedAt)
        return max(0, min(1, 1 - elapsed / state.timeout))
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            // Main content. The text column expands vertically so meta-row
            // can stick to the bottom regardless of whether a command pill
            // is shown above it.
            HStack(alignment: .top, spacing: 14) {
                AuthIconView(status: state.status, color: iconColor, symbol: iconSymbol)
                VStack(alignment: .leading, spacing: 0) {
                    headlineBlock
                    if let arm = state.arm {
                        Button("approval.arm".localized, action: arm).frame(height: 32)
                    }
                    if state.sshKeys.count == 1 {
                        Text("SSH  " + state.sshKeys[0]).font(.caption).frame(height: 30)
                    } else if state.sshKeys.count > 1 {
                        Picker("SSH", selection: Binding(get: { state.selectedKey }, set: { index in
                            guard index == -1 || state.sshKeys.indices.contains(index), let choose = state.chooseKey else { return }
                            state.selectedKey = index
                            choose(index)
                        })) {
                            Text("approval.chooseLater".localized).tag(-1)
                            ForEach(state.sshKeys.indices, id: \.self) { i in Text(state.sshKeys[i]).tag(i) }
                        }.frame(height: 30)
                    }
                    if let cmd = state.command, !cmd.isEmpty {
                        CommandPill(text: cmd, textHeight: state.layout.commandHeight)
                            .padding(.top, 6)
                    }
                    if let directory = state.workingDirectory {
                        WorkingDirectoryRow(path: directory)
                            .padding(.top, AuthRequestPanelMetrics.directorySpacing)
                    }
                    if !state.inputs.isEmpty {
                        ScrollView(.vertical) {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(state.inputs.enumerated()), id: \.offset) { _, input in
                                    HStack(spacing: 4) {
                                        Text(verbatim: input.title)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if input.help != nil {
                                            Image(systemName: "info.circle")
                                                .foregroundStyle(.secondary)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                    .font(.system(size: 11, weight: .semibold))
                                    .frame(height: 14)
                                    .padding(.top, 7)
                                    .padding(.bottom, 3)
                                    .contentShape(Rectangle())
                                    .help(input.help ?? input.title)
                                    .accessibilityElement(children: .combine)
                                    .accessibilityHint(Text(verbatim: input.help ?? ""))
                                    CommandPill(text: input.content, prompt: nil, textHeight: AuthRequestPanelMetrics
                                        .inputTextHeight(input.content, sharedBy: state.inputs.count))
                                }
                            }
                        }
                        .frame(height: state.layout.inputsHeight)
                    }
                    Spacer(minLength: 6)
                    metaRow
                }
                .frame(maxHeight: .infinity, alignment: .topLeading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            // Top-right close button (= reject)
            if canReject {
                CloseButton(
                    action: onReject,
                    tooltip: state.kind == .systemDialog
                        ? "auth.overlay.close.tooltip.dialog".localized
                        : "auth.overlay.reject.tooltip".localized,
                    destructive: state.kind != .systemDialog
                )
                    .padding(.top, 8)
                    .padding(.trailing, 8)
            }
        }
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.regularMaterial)
                // Subtle accent tint that hints at status
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(iconColor.opacity(0.05))
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(iconColor.opacity(0.32), lineWidth: 0.8)
        )
        .overlay(alignment: .top) {
            // Inner highlight at the top — gives the material a glassy lip
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                .padding(0.5)
                .mask(
                    LinearGradient(
                        colors: [.white, .clear],
                        startPoint: .top, endPoint: .center
                    )
                )
        }
        .onReceive(timer) { _ in now = ProcessInfo.processInfo.systemUptime }
    }

    // MARK: - Pieces

    @ViewBuilder
    private var headlineBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(headlineText)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(.primary)
                .lineLimit(1)
            if let sub = subheadlineText {
                Text(sub)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var metaRow: some View {
        HStack(spacing: 8) {
            Text(serviceDisplayName(state.service))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(.secondary)
            Circle()
                .fill(Color.secondary.opacity(0.4))
                .frame(width: 2.5, height: 2.5)
            Text(state.user)
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if canReject {
                CountdownBar(
                    fraction: progressFraction,
                    remaining: remainingSeconds,
                    accent: progressColor
                )
                .frame(width: 90)
            }
        }
        .padding(.top, 1)
    }

    // MARK: - Status-derived bits

    private var iconSymbol: String {
        switch state.status {
        case .approved:  return "checkmark.circle.fill"
        case .denied:    return "xmark.octagon.fill"
        case .timedOut:  return "clock.badge.xmark.fill"
        default:
            return state.kind.usesKey ? "key.fill" : "touchid"
        }
    }

    private var iconColor: Color {
        switch state.status {
        case .approved:  return .green
        case .denied:    return .red
        case .timedOut:  return .orange
        default:
            return state.kind.usesKey ? .orange : .blue
        }
    }

    /// Progress bar shifts blue → orange → red as the 30s window drains.
    private var progressColor: Color {
        let f = progressFraction
        if f > 0.5  { return .blue }
        if f > 0.2  { return .orange }
        return .red
    }

    private var headlineText: String {
        switch state.status {
        case .waiting:
            return state.kind.waitingTitle
        case .retrying(let r):       return String(format: "auth.overlay.retrying".localized, r)
        case .approved:              return "auth.overlay.approved".localized
        case .denied:                return "auth.overlay.denied".localized
        case .timedOut:              return "auth.overlay.timedout".localized
        }
    }

    private var subheadlineText: String? {
        switch state.status {
        case .waiting, .retrying:
            return state.kind.touchHint
        // Fingerprint failed or timed out on a system dialog: tell the user
        // what to do next instead of leaving a bare "denied".
        case .denied, .timedOut:
            return state.kind == .systemDialog
                ? "auth.overlay.subtitle.fallback.dialog".localized
                : nil
        default: return nil
        }
    }

    private func serviceDisplayName(_ raw: String) -> String {
        switch raw {
        case "sudo":              return "sudo"
        case "authorization":     return "auth.overlay.svc.authgui".localized
        case "screen-unlock":     return "auth.overlay.svc.unlock".localized
        case "auth-gui":          return "auth.overlay.svc.authgui".localized
        case "ssh-agent":         return "SSH Agent"
        case "imk-cli":           return "imk CLI"
        default:                  return raw
        }
    }
}

// MARK: - Subviews

private struct AuthIconView: View {
    let status: AuthRequestState.Status
    let color: Color
    let symbol: String
    @State private var pulse = false

    private var isActive: Bool {
        switch status {
        case .waiting, .retrying: return true
        default:                  return false
        }
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 22, weight: .semibold))
            .foregroundColor(color)
            .symbolRenderingMode(.hierarchical)
            .frame(width: 38, height: 38)
            .background(
                Circle().fill(
                    LinearGradient(
                        colors: [color.opacity(0.22), color.opacity(0.10)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                )
            )
            .scaleEffect(pulse ? 1.08 : 1.0)
            .animation(
                isActive
                    ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true)
                    : .default,
                value: pulse
            )
            .onAppear { pulse = true }
    }
}

private struct WorkingDirectoryRow: View {
    let path: String

    private var pathText: some View {
        Text(verbatim: path)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.primary.opacity(0.8))
            .fixedSize()
            .textSelection(.enabled)
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                pathText
                HStack(spacing: 4) {
                    ScrollView(.horizontal, showsIndicators: false) { pathText }
                        .id(path)
                    Image(systemName: "arrow.left.and.right")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: AuthRequestPanelMetrics.directoryHeight)
        .help(path)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("approval.directory".localized))
        .accessibilityValue(Text(verbatim: path))
    }
}

private struct CommandPill: View {
    let text: String
    var prompt: String? = "$"
    let textHeight: CGFloat

    /// The full command is always shown, never truncated: the fingerprint
    /// touch approves exactly what the user sees. Long commands scroll.

    /// Highlight `imk://category/name` URIs inline so the user spots a
    /// secret access at a glance — even when nested in a wrapper command
    /// like `bash -c '... imk get imk://api/foo'`.
    private var attributedDisplayText: AttributedString {
        let s = text
        var result = AttributedString()
        guard let regex = try? NSRegularExpression(pattern: #"imk://[^\s]+"#) else {
            return AttributedString(s)
        }
        let nsRange = NSRange(s.startIndex..., in: s)
        var lastEnd = s.startIndex
        regex.enumerateMatches(in: s, range: nsRange) { match, _, _ in
            guard let match = match,
                  let range = Range(match.range, in: s) else { return }
            if lastEnd < range.lowerBound {
                result += AttributedString(s[lastEnd..<range.lowerBound])
            }
            var hit = AttributedString(s[range])
            hit.font = .system(size: 11.5, weight: .bold, design: .monospaced)
            hit.foregroundColor = .orange
            result += hit
            lastEnd = range.upperBound
        }
        if lastEnd < s.endIndex {
            result += AttributedString(s[lastEnd..<s.endIndex])
        }
        return result
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            if let prompt {
                Text(prompt)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.6))
                    .padding(.top, 0.5)
            }
            ScrollView(.vertical) {
                Text(attributedDisplayText)
                    .font(Font(AuthRequestPanelMetrics.commandFont))
                    .foregroundColor(.primary.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Always show the scroller when the command overflows, so "there is more" is visible.
            .scrollIndicators(.visible)
            .frame(height: textHeight)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
    }
}

private struct CountdownBar: View {
    let fraction: Double
    let remaining: Int
    let accent: Color

    var body: some View {
        HStack(spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.18))
                    Capsule()
                        .fill(accent)
                        .frame(width: max(2, geo.size.width * CGFloat(fraction)))
                        .animation(.linear(duration: 0.25), value: fraction)
                }
            }
            .frame(height: 3)
            Text("\(remaining)s")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary)
                .monospacedDigit()
                .frame(width: 24, alignment: .trailing)
        }
    }
}

private struct CloseButton: View {
    let action: () -> Void
    let tooltip: String
    /// Red hover = "this kills the command". A system-dialog prompt only
    /// falls back to the password, so it gets a neutral hover.
    let destructive: Bool
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(hovering
                          ? (destructive ? Color.red.opacity(0.85) : Color.secondary.opacity(0.75))
                          : Color.primary.opacity(0.10))
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .heavy))
                    .foregroundColor(hovering ? .white : .secondary)
            }
            .frame(width: 18, height: 18)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(tooltip)
    }
}

private extension AuthRequestState.Status {
    var isRetrying: Bool {
        if case .retrying = self { return true }
        return false
    }
}
