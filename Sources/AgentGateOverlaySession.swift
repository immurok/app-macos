import ApprovalKit
import Foundation

/// One non-activating HUD per request, shown only when a touch is needed.
final class AgentGateOverlaySession {
    /// What the overlay prints as the command line.
    private let command: String
    private let inputs: [AgentApprovalBody.Input]
    private let service: String
    private let kind: AuthRequestKind
    private let onReject: () -> Void
    private let lock = NSLock()
    private var shown = false
    private var finished = false

    init?(
        socketFD: Int32,
        service: String,
        requested: String,
        kind: AuthRequestKind,
        onReject: @escaping () -> Void
    ) {
        command = requested
        inputs = AuthCallerClassifier.commandLine(socketFD: socketFD).map { [.init(title: "approval.caller".localized, content: $0)] } ?? []
        self.service = service
        self.kind = kind
        self.onReject = onReject
    }

    /// Show before AUTH_REQUEST or when a device gate requires another touch.
    func gateRequired() {
        lock.lock()
        let alreadyShown = shown || finished
        shown = true
        lock.unlock()
        guard !alreadyShown else { return }

        let command = self.command
        let inputs = self.inputs
        let service = self.service
        let kind = self.kind
        let onReject = self.onReject
        DispatchQueue.main.async {
            LogManager.shared.log("gate overlay: \(service) shown")
            AuthRequestOverlay.shared.show(
                user: NSUserName(),
                service: service,
                command: command,
                inputs: inputs,
                kind: kind,
                timeout: 25.0,
                onReject: onReject
            )
        }
    }

    func attemptFailed(remaining: Int) {
        guard isShown else { return }
        Task { @MainActor in AuthRequestOverlay.shared.reportRetry(remaining: remaining) }
    }

    /// Terminal state. No-op unless the overlay was actually shown, so a
    /// cooldown-covered gate never flashes a panel. Idempotent.
    func finish(_ status: AuthRequestState.Status) {
        lock.lock()
        let shouldDismiss = shown && !finished
        finished = true
        lock.unlock()
        guard shouldDismiss else { return }
        DispatchQueue.main.async { AuthRequestOverlay.shared.dismiss(status: status) }
    }

    private var isShown: Bool {
        lock.lock(); defer { lock.unlock() }
        return shown
    }
}
