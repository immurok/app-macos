/*
 * PAMSocketServer.swift - Unix socket server for PAM module communication
 *
 * Listens on ~/.immurok/pam.sock for authentication requests from pam_immurok
 * Protocol: "AUTH:username:service[:nonce_hex32]" -> "OK[:mac_hex32]" / "DENY" / "SKIP"
 * (feature disabled — PAM module stays silent and falls through to password).
 * 有 nonce 时 OK 带对该 nonce 的 HMAC，见 spec 2026-09-03-pam-channel-mac-design.md。
 */

import Foundation
import AuthInjectionKit

/// Whether the overlay's Reject button was clicked. Timeout is folded into
/// reject by the server response logic — the user-visible behavior matches.
enum UserAuthIntent {
    case none
    case reject
    /// The terminal client went away mid-wait (Ctrl+C). Not a rejection —
    /// there is nobody left to answer, so we just drop the device gate.
    case cancel
    /// GUI auth dialog only: the user closed the prompt to type a password
    /// instead. Drops the device gate and answers DENY so the stack falls
    /// through to the password check. Never REJECT (that kills the host).
    case usePassword
}

class PAMSocketServer {
    private let socketPath: String
    private var serverSocket: Int32 = -1
    private var isRunning = false
    private let bleManager: BLEManager

    // For proactive fingerprint approval
    private var pendingRequestSemaphore: DispatchSemaphore?
    private var pendingRequestApproved = false
    private let pendingLock = NSLock()

    // Pre-authorization: auto-approve PAM requests within a time window
    private var preAuthExpiry: Date?
    private var preAuthServices: Set<String>?  // nil = any service (legacy; new code should always pass services)
    private let preAuthLock = NSLock()
    private var preAuthGeneration: Int = 0

    // Enrollment status tracking
    private var enrollStatus: EnrollEvent = .waiting
    private var enrollCurrent: Int = 0
    private var enrollTotal: Int = 0
    private var enrollActive: Bool = false
    private let enrollLock = NSLock()

    /// Fired right before an OK response is written for any AUTH path
    /// (pre-auth consumed OR BLE-backed AUTH success). AppDelegate uses this
    /// to refresh its lock-suppression window so a held finger after a sudo
    /// auth doesn't fall into the 0x23 long-press lock.
    var onAuthSuccess: (() -> Void)?

    /// Fired when an "authorization"-scoped pre-auth window expires WITHOUT
    /// being consumed — a heuristic that the pam_immurok line may be missing
    /// from /etc/pam.d/authorization (so no PAM request ever arrived). The
    /// handler should re-check the file (truth source); it must NOT repair
    /// blindly, since a user simply not touching the sensor also expires it.
    var onAuthorizationPreAuthExpiredUnconsumed: (() -> Void)?

    init(bleManager: BLEManager) {
        self.bleManager = bleManager
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        socketPath = "\(home)/.immurok/pam.sock"
    }

    func hasPendingRequest() -> Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return pendingRequestSemaphore != nil
    }

    func approvePendingRequest() {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        if let sem = pendingRequestSemaphore {
            pendingRequestApproved = true
            sem.signal()
        }
    }

    // MARK: - Pre-Authorization

    /// Set pre-authorization window (auto-approve PAM requests within duration)
    /// - Parameters:
    ///   - duration: Time window in seconds
    ///   - services: Set of PAM service names that may consume this window.
    ///               nil means "any service" (legacy/unused — callers should
    ///               always pass an explicit set to avoid cross-service drift).
    func setPreAuthorization(duration: TimeInterval = 3.0, services: Set<String>? = nil) {
        preAuthLock.lock()
        preAuthExpiry = Date().addingTimeInterval(duration)
        preAuthServices = services
        preAuthGeneration &+= 1
        let gen = preAuthGeneration
        preAuthLock.unlock()

        if let s = services {
            NSLog("PAMSocketServer: Pre-authorization set for %.1f s (services=%@)", duration, s.sorted().joined(separator: ","))
        } else {
            NSLog("PAMSocketServer: Pre-authorization set for %.1f s (any service)", duration)
        }

        // 仅对 authorization 作用域安排空转过期检查
        guard services?.contains("authorization") == true else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + duration + 0.5) { [weak self] in
            guard let self = self else { return }
            self.preAuthLock.lock()
            // 同一代且窗口仍未被消费/清除(expiry 非 nil)→ 空转过期
            let expiredUnconsumed = (self.preAuthGeneration == gen && self.preAuthExpiry != nil)
            if expiredUnconsumed {
                self.preAuthExpiry = nil
                self.preAuthServices = nil
            }
            self.preAuthLock.unlock()
            if expiredUnconsumed {
                self.onAuthorizationPreAuthExpiredUnconsumed?()
            }
        }
    }

    /// Cancel any active pre-authorization without consuming it.
    /// Used when a long-press lock request supersedes a just-armed pre-auth
    /// from a 0x21 fingerprint match.
    /// Intentionally does NOT bump preAuthGeneration: nulling preAuthExpiry is
    /// the authoritative guard the idle-expiry timer checks, so a cleared
    /// window already fails the `expiry != nil` test and won't fire its callback.
    func clearPreAuthorization() {
        preAuthLock.lock()
        defer { preAuthLock.unlock() }
        if preAuthExpiry != nil {
            preAuthExpiry = nil
            preAuthServices = nil
            NSLog("PAMSocketServer: Pre-authorization cleared")
        }
    }

    /// Check if pre-authorization is active and consume it
    private func consumePreAuthorization(service: String) -> Bool {
        preAuthLock.lock()
        defer { preAuthLock.unlock() }
        guard let expiry = preAuthExpiry else { return false }
        if Date() < expiry {
            // If a specific set of services is required, check membership
            if let allowed = preAuthServices, !allowed.contains(service) {
                return false  // Service not in allowed set — don't consume
            }
            preAuthExpiry = nil  // Consume the pre-auth
            preAuthServices = nil
            NSLog("PAMSocketServer: Pre-authorization consumed (service=%@)", service)
            return true
        }
        preAuthExpiry = nil  // Expired
        preAuthServices = nil
        return false
    }

    /// Check if a PAM service is enabled in app settings
    private func isServiceEnabled(_ service: String) -> Bool {
        switch service {
        case "sudo", "sudo_local":
            return UserDefaults.standard.bool(forKey: "immurok.sudoAuthEnabled")
        case "authorization":
            return UserDefaults.standard.bool(forKey: "immurok.authorizationEnabled")
        default:
            // Unknown services: allow if any PAM feature is enabled
            return UserDefaults.standard.bool(forKey: "immurok.sudoAuthEnabled")
                || UserDefaults.standard.bool(forKey: "immurok.authorizationEnabled")
        }
    }

    // MARK: - Enrollment Status

    func updateEnrollStatus(event: EnrollEvent, current: Int, total: Int) {
        enrollLock.lock()
        defer { enrollLock.unlock() }
        enrollStatus = event
        enrollCurrent = current
        enrollTotal = total
        NSLog("PAMSocketServer: Enroll status updated: event=%d, progress=%d/%d", event.rawValue, current, total)
    }

    func startEnrollment() {
        enrollLock.lock()
        defer { enrollLock.unlock() }
        enrollActive = true
        enrollStatus = .waiting
        enrollCurrent = 0
        enrollTotal = 6  // Match firmware FP_ENROLL_CAPTURES (overwritten by first 0x11 status frame anyway)
    }

    func endEnrollment() {
        enrollLock.lock()
        defer { enrollLock.unlock() }
        enrollActive = false
    }

    func start() throws {
        // Ensure ~/.immurok/ directory exists
        let dir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        // Remove existing socket file
        unlink(socketPath)

        // Create socket
        serverSocket = socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverSocket >= 0 else {
            throw PAMSocketError.socketCreationFailed
        }

        // Bind to socket path
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        socketPath.withCString { ptr in
            withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
                _ = strcpy(pathPtr.withMemoryRebound(to: CChar.self, capacity: 104) { $0 }, ptr)
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                bind(serverSocket, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard bindResult >= 0 else {
            close(serverSocket)
            throw PAMSocketError.bindFailed
        }

        // Owner-only access; PAM runs as root which bypasses file permissions
        chmod(socketPath, 0o600)

        // Listen for connections
        guard listen(serverSocket, 5) >= 0 else {
            close(serverSocket)
            throw PAMSocketError.listenFailed
        }

        isRunning = true
        NSLog("PAMSocketServer: Listening on %@", socketPath)

        // Accept loop in background
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop()
        }
    }

    private func acceptLoop() {
        while isRunning {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)

            let clientSocket = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    accept(serverSocket, sockaddrPtr, &clientLen)
                }
            }

            if clientSocket < 0 {
                if isRunning {
                    NSLog("PAMSocketServer: Accept failed")
                }
                continue
            }

            // Handle each client in its own thread
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(clientSocket)
            }
        }
    }

    private func handleClient(_ clientSocket: Int32) {
        defer { close(clientSocket) }

        // Verify peer identity: only allow root (UID 0) or current user
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(clientSocket, &euid, &egid) == 0 else {
            NSLog("PAMSocketServer: getpeereid() failed")
            return
        }
        let myUid = getuid()
        guard euid == 0 || euid == myUid else {
            NSLog("PAMSocketServer: Rejected UID %d (expected 0 or %d)", euid, myUid)
            return
        }

        // Set receive timeout (5 seconds)
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(clientSocket, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // Read request
        var buffer = [CChar](repeating: 0, count: 256)
        let n = recv(clientSocket, &buffer, buffer.count - 1, 0)

        guard n > 0 else {
            NSLog("PAMSocketServer: No data received")
            return
        }

        let request = String(cString: buffer)
        NSLog("PAMSocketServer: Received: %@", request)

        // Parse request
        let parts = request.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count >= 1 else {
            NSLog("PAMSocketServer: Empty request")
            sendResponse(clientSocket, response: "ERROR")
            return
        }

        let command = String(parts[0])

        // Handle different commands
        switch command {
        case "STATUS":
            handleStatus(clientSocket)
            return
        case "FP":
            handleFingerprint(clientSocket, parts: Array(parts))
            return
        case "OTA":
            handleOTASession(clientSocket, firstParts: Array(parts))
            return
        case "AUTH":
            break  // Continue to auth handling below
        case "AGENT_APPROVE":
            // Body is everything after the first colon — the command may
            // legitimately contain ':', so we re-join the split parts.
            let cmdString = parts.dropFirst().joined(separator: ":")
            handleAgentApprove(clientSocket, command: cmdString)
            return
        default:
            NSLog("PAMSocketServer: Unknown command: %@", command)
            sendResponse(clientSocket, response: "ERROR")
            return
        }

        // AUTH command handling
        guard parts.count >= 2 else {
            NSLog("PAMSocketServer: Invalid AUTH format")
            sendResponse(clientSocket, response: "ERROR")
            return
        }

        let user = String(parts[1])
        let service = parts.count >= 3 ? String(parts[2]) : "unknown"
        let nonce = parseNonce(parts.count >= 4 ? parts[3] : nil)

        NSLog("PAMSocketServer: Auth request for user=%@, service=%@", user, service)

        // Check pre-authorization first (user already verified fingerprint).
        // This intentionally runs BEFORE the enabled-toggle check: pre-auth
        // only exists because the user explicitly approved via AGENT_APPROVE
        // (imk run --agent) seconds ago, so it must work even when passive
        // sudo gating is switched off — otherwise the imk agent flow would
        // dead-end at a password prompt.
        if consumePreAuthorization(service: service) {
            NSLog("PAMSocketServer: Auth approved via pre-authorization for %@", user)
            onAuthSuccess?()
            sendResponse(clientSocket, response: okResponse(nonce: nonce, user: user, service: service))
            return
        }

        // Check if this service is enabled in app settings. SKIP (not DENY)
        // keeps the PAM module silent — no "✗ Denied" flash on the terminal,
        // sudo falls straight through to the password prompt.
        if !isServiceEnabled(service) {
            NSLog("PAMSocketServer: Service '%@' is disabled, skipping silently", service)
            sendResponse(clientSocket, response: "SKIP")
            return
        }

        // Serialize gated device flows: only one BLE-backed AUTH at a time,
        // and none while a keystore maintenance operation (batch delete /
        // import / export) owns the device — swap-delete reindexing and gate
        // state would be torn apart by an interleaved AUTH_REQUEST. BUSY
        // falls through to password in the PAM module.
        guard let activityToken = DeviceActivityCoordinator.shared.tryBegin(.auth) else {
            NSLog("PAMSocketServer: AUTH busy (%@ in flight), denying",
                  DeviceActivityCoordinator.shared.currentActivity?.rawValue ?? "?")
            sendResponse(clientSocket, response: "BUSY")
            return
        }
        defer { DeviceActivityCoordinator.shared.end(activityToken) }

        // Check BLE device connection and verification
        guard bleManager.deviceState.isConnected else {
            NSLog("PAMSocketServer: BLE device not connected")
            sendResponse(clientSocket, response: "DENY")
            return
        }
        guard bleManager.isDeviceVerified else {
            NSLog("PAMSocketServer: BLE device not verified, denying")
            sendResponse(clientSocket, response: "DENY")
            return
        }

        // Set up pending request for proactive fingerprint approval
        let semaphore = DispatchSemaphore(value: 0)
        pendingLock.lock()
        pendingRequestSemaphore = semaphore
        pendingRequestApproved = false
        pendingLock.unlock()

        // Classify the originator. We only show the on-screen overlay when the
        // request comes from an AI agent (`imk run --agent ...` marker, or a
        // known agent binary in the parent chain). Manual sudo / ssh from a
        // terminal already implies the user knows what they initiated; an
        // extra HUD would just be noise.
        let caller = AuthCallerClassifier.classify(socketFD: clientSocket)
        let showOverlay: Bool
        let isAgent: Bool
        let agentCommand: String?
        switch caller {
        case .agent(let cmd):
            showOverlay = true
            isAgent = true
            agentCommand = cmd
            NSLog("PAMSocketServer: Auth originated from AI agent — showing overlay (cmd=%@)",
                  cmd ?? "<unknown>")
            Task { @MainActor in
                LogManager.shared.log("PAM AUTH \(service): overlay shown (caller=agent, marker=\(cmd != nil ? "yes" : "no"))")
            }
        case .manual:
            isAgent = false
            agentCommand = nil
            // A system authorization dialog gives no hint that it is waiting
            // on the fingerprint sensor: the user clicks the confirm button
            // and nothing visibly happens for up to 30 s. Show a prompt for
            // it. A terminal sudo already prints its own "verify your
            // fingerprint" spinner, so that one stays quiet.
            showOverlay = (service == "authorization")
            NSLog("PAMSocketServer: Auth originated from manual user action — overlay %@",
                  showOverlay ? "shown (system dialog)" : "suppressed")
            // NSLog from this app reaches neither immurok.log nor the unified
            // log, so without this line "LED blinks but no window" is
            // undiagnosable after the fact.
            Task { @MainActor in
                LogManager.shared.log(showOverlay
                    ? "PAM AUTH \(service): overlay shown (caller=manual, system dialog prompt)"
                    : "PAM AUTH \(service): overlay suppressed (caller=manual — no imk marker / unknown agent binary in parent chain)")
            }
        }

        // User-action intent — captured by overlay button callbacks, read
        // after BLE wait returns. Wrapped so closures can mutate. Memory
        // ordering is provided by the semaphore signal that follows
        // cancelUnlock().
        final class IntentBox { var value: UserAuthIntent = .none }
        let intent = IntentBox()

        if showOverlay {
            DispatchQueue.main.async { [weak self] in
                AuthRequestOverlay.shared.show(
                    user: user,
                    service: service,
                    command: agentCommand,
                    kind: isAgent ? .commandRun : .systemDialog,
                    timeout: 30.0,
                    onReject: { [weak self] in
                        if isAgent {
                            NSLog("PAMSocketServer: Auth REJECTED by user — will kill sudo")
                            intent.value = .reject
                        } else {
                            // Closing the prompt on a system dialog means
                            // "I'll type my password", not "abort".
                            NSLog("PAMSocketServer: Prompt closed by user — falling back to password")
                            intent.value = .usePassword
                            AuthRequestOverlay.shared.hideNow()
                        }
                        self?.bleManager.cancelUnlock()
                    }
                )
            }
        }

        // Hook fingerprint failure to send RETRY to PAM module + update overlay
        let previousAttemptFailed = bleManager.onFingerprintAttemptFailed
        bleManager.onFingerprintAttemptFailed = { [weak self] remaining in
            self?.sendResponse(clientSocket, response: "RETRY:\(remaining)")
            if showOverlay {
                DispatchQueue.main.async {
                    AuthRequestOverlay.shared.reportRetry(remaining: remaining)
                }
            }
        }

        // Ctrl+C in the terminal: the PAM module closes its socket and returns
        // so sudo can fall through to the password prompt. Without this the
        // App stayed parked on the semaphore below and the device kept
        // blinking for the rest of the 30 s gate. Cancelling drops the gate
        // (GATE_CANCEL) as soon as the peer is gone.
        let disconnectWatcher = ClientDisconnectWatcher.start(socket: clientSocket) { [weak self] in
            NSLog("PAMSocketServer: PAM client gone (Ctrl+C) — cancelling fingerprint gate")
            intent.value = .cancel
            if showOverlay {
                DispatchQueue.main.async { AuthRequestOverlay.shared.dismiss(status: .denied) }
            }
            self?.bleManager.cancelUnlock()
        }
        defer { disconnectWatcher.stop() }

        // Request unlock from device (wait for fingerprint)
        var authResult = false
        var isTimeout = false
        let startTime = Date()

        bleManager.requestUnlock(timeout: 30.0) { [weak self] success in
            self?.pendingLock.lock()
            if self?.pendingRequestApproved == true {
                // Already approved by proactive fingerprint match
                authResult = true
            } else {
                authResult = success
                // Fingerprint mismatch responds in <3s; timeout takes ~30s
                if !success {
                    isTimeout = Date().timeIntervalSince(startTime) >= 25.0
                }
            }
            self?.pendingRequestSemaphore = nil
            self?.pendingLock.unlock()
            semaphore.signal()
        }

        // Wait for result (with timeout)
        let waitResult = semaphore.wait(timeout: .now() + 35)
        bleManager.onFingerprintAttemptFailed = previousAttemptFailed

        pendingLock.lock()
        pendingRequestSemaphore = nil
        let approved = pendingRequestApproved
        pendingRequestApproved = false
        pendingLock.unlock()

        if waitResult == .timedOut && !approved {
            NSLog("PAMSocketServer: Auth timeout waiting for device")
            if showOverlay {
                DispatchQueue.main.async { AuthRequestOverlay.shared.dismiss(status: .timedOut) }
            }
            sendResponse(clientSocket, response: "TIMEOUT")
            return
        }

        // Check if approved by proactive fingerprint
        if approved {
            authResult = true
        }

        let response: String
        if authResult {
            response = okResponse(nonce: nonce, user: user, service: service)
            onAuthSuccess?()
        } else if intent.value == .cancel {
            // Client hit Ctrl+C — the socket is already closed, so this is
            // only for the log. Never REJECT here: that code path kills the
            // caller, and the user asked to fall back to a password, not to
            // abort the command.
            response = "DENY"
        } else if intent.value == .usePassword {
            // System dialog prompt closed — check the typed password instead.
            response = "DENY"
        } else if intent.value == .reject || (isTimeout && isAgent) {
            // User clicked Reject OR didn't act in time on an agent request —
            // both kill sudo. Treating timeout as reject matches user
            // expectation: "I walked away, I don't want this agent's command
            // to run".
            //
            // Only for agent callers. REJECT makes the PAM module SIGTERM its
            // host process; for a manual request that host may be the system
            // authorization process behind a GUI dialog, and killing it would
            // abort the dialog instead of falling back to the typed password.
            // Manual timeouts take the DENY branch below.
            response = "REJECT"
        } else {
            // Fingerprint mismatch exhausted retries / device error / other
            // failure — fall through to password (sudo's normal fallback).
            response = "DENY"
        }

        if showOverlay {
            DispatchQueue.main.async {
                let status: AuthRequestState.Status
                switch response {
                case let r where r.hasPrefix("OK"): status = .approved
                case "TIMEOUT":         status = .timedOut
                // Manual timeouts answer DENY (password fallback) but the
                // prompt should still say what happened.
                default:                status = isTimeout ? .timedOut : .denied
                }
                // usePassword already hid the panel; don't flash "denied".
                if intent.value != .usePassword {
                    AuthRequestOverlay.shared.dismiss(status: status)
                }
            }
        }

        NSLog("PAMSocketServer: Auth result for %@: %@", user, response.hasPrefix("OK") ? "OK(mac=\(response.count > 2))" : response)
        sendResponse(clientSocket, response: response)
    }

    /// 有 nonce 且本机有 pam_key 时回 `OK:<mac>`，否则回裸 `OK`（兼容旧 PAM 模块）。
    /// PAM 侧是否要求 MAC 由 root 目录里的密钥文件决定，这里只负责能给就给。
    private func okResponse(nonce: Data?, user: String, service: String) -> String {
        guard let nonce = nonce else { return "OK" }
        guard let key = ImmurokSecurity.shared.loadPamKey() else {
            NSLog("PAMSocketServer: nonce present but no pam_key in Keychain — replying bare OK")
            return "OK"
        }
        return "OK:" + ImmurokSecurity.pamMac(key: key, nonce: nonce, user: user, service: service)
    }

    /// 解析 32 位十六进制 nonce；格式不对视为没有 nonce。
    private func parseNonce(_ s: Substring?) -> Data? {
        guard let s = s, s.count == 32 else { return nil }
        var d = Data(capacity: 16)
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
            d.append(b); i = j
        }
        return d
    }

    private func sendResponse(_ socket: Int32, response: String) {
        _ = response.withCString { ptr in
            send(socket, ptr, strlen(ptr), 0)
        }
    }

    // MARK: - Agent Approval Command

    /// `imk run --agent` calls this BEFORE launching the wrapped command. We
    /// surface the overlay with the command string, wait for fingerprint
    /// match (or close-button reject / timeout), then arm a 10-second sudo
    /// pre-auth window. Required because firmware's CMD_AUTH_REQUEST (used
    /// by sudo PAM) unconditionally re-enters the FP gate even when
    /// FP_CAT_AUTH cooldown is active — without this software window,
    /// every wrapped sudo would prompt for a second touch right after the
    /// AGENT_APPROVE overlay completes. 10s is tight enough that
    /// `sudo -k` outside the launch burst restores fresh-fingerprint
    /// behavior.
    private func handleAgentApprove(_ clientSocket: Int32, command: String) {
        NSLog("PAMSocketServer: AGENT_APPROVE for command: %@", command)

        guard bleManager.deviceState.isConnected, bleManager.isDeviceVerified else {
            NSLog("PAMSocketServer: AGENT_APPROVE rejected — device not ready")
            Task { @MainActor in LogManager.shared.log("AGENT_APPROVE: ERROR (device not connected/verified)") }
            sendResponse(clientSocket, response: "ERROR")
            return
        }

        // Same exclusive slot as AUTH: never two auths concurrently, and
        // never an agent approval while keystore maintenance owns the device.
        guard let activityToken = DeviceActivityCoordinator.shared.tryBegin(.auth) else {
            let blocker = DeviceActivityCoordinator.shared.currentActivity?.rawValue ?? "?"
            Task { @MainActor in LogManager.shared.log("AGENT_APPROVE: BUSY (\(blocker) in flight)") }
            sendResponse(clientSocket, response: "BUSY")
            return
        }
        Task { @MainActor in LogManager.shared.log("AGENT_APPROVE: overlay shown") }
        defer { DeviceActivityCoordinator.shared.end(activityToken) }

        final class IntentBox { var value: UserAuthIntent = .none }
        let intent = IntentBox()

        // Heuristic: if the wrapped command is `imk get`, `imk run -- imk get`,
        // or otherwise looks like a direct secret read, surface it with the
        // secret-access overlay variant (key icon + amber accent + distinct
        // copy) so the user notices it's a key access, not a benign command
        // run. Anything else stays on the default command-run treatment.
        let kind = AuthRequestOverlay.classify(command: command)

        DispatchQueue.main.async { [weak self] in
            AuthRequestOverlay.shared.show(
                user: NSUserName(),
                service: "agent",
                command: command,
                kind: kind,
                timeout: 30.0,
                onReject: { [weak self] in
                    NSLog("PAMSocketServer: AGENT_APPROVE rejected by user")
                    intent.value = .reject
                    self?.bleManager.cancelUnlock()
                }
            )
        }

        // Ctrl+C while the approval overlay is up: `imk run --agent` dies and
        // its socket closes. Tear the overlay + device gate down immediately
        // instead of leaving both hanging for the full 30 s.
        let disconnectWatcher = ClientDisconnectWatcher.start(socket: clientSocket) { [weak self] in
            NSLog("PAMSocketServer: AGENT_APPROVE client gone (Ctrl+C) — cancelling")
            intent.value = .cancel
            DispatchQueue.main.async { AuthRequestOverlay.shared.dismiss(status: .denied) }
            self?.bleManager.cancelUnlock()
        }
        defer { disconnectWatcher.stop() }

        // Wait for fingerprint result via BLE.
        let semaphore = DispatchSemaphore(value: 0)
        var bleResult = false
        bleManager.requestUnlock(timeout: 30.0) { success in
            bleResult = success
            semaphore.signal()
        }
        let waitResult = semaphore.wait(timeout: .now() + 35)

        let approved = (waitResult == .success)
            && bleResult
            && intent.value != .reject

        let response: String
        if approved {
            response = "OK"
            // 10s sudo pre-auth bridge: covers the latency between
            // AGENT_APPROVE returning and the wrapped command's sudo
            // hitting PAM. Firmware does NOT short-circuit
            // CMD_AUTH_REQUEST on cooldown (only KEY_SIGN etc. ride
            // FP_CAT_AUTH cooldown via the && check), so without
            // this software window every wrapped sudo would
            // re-prompt for fingerprint right after the overlay.
            // 10s is tight enough that sudo -k outside the launch
            // burst restores fresh-fingerprint behavior.
            setPreAuthorization(
                duration: 10,
                services: ["sudo", "sudo_local", "auth-gui"]
            )
        } else {
            response = "REJECT"
        }

        DispatchQueue.main.async {
            AuthRequestOverlay.shared.dismiss(
                status: approved ? .approved : .denied
            )
        }

        NSLog("PAMSocketServer: AGENT_APPROVE result: %@", response)
        Task { @MainActor in LogManager.shared.log("AGENT_APPROVE: \(response)") }
        sendResponse(clientSocket, response: response)
    }

    // MARK: - Status Command

    private func handleStatus(_ clientSocket: Int32) {
        let connected = bleManager.deviceState.isConnected
        let deviceName: String
        if case .connected(let name) = bleManager.deviceState {
            deviceName = name
        } else {
            deviceName = ""
        }

        let response = "STATUS:\(connected ? "1" : "0"):\(deviceName)"
        NSLog("PAMSocketServer: Status response: %@", response)
        sendResponse(clientSocket, response: response)
    }

    // MARK: - Fingerprint Commands

    private func handleFingerprint(_ clientSocket: Int32, parts: [Substring]) {
        guard parts.count >= 2 else {
            NSLog("PAMSocketServer: Invalid FP command format")
            sendResponse(clientSocket, response: "ERROR:INVALID_FORMAT")
            return
        }

        let subCommand = String(parts[1])

        switch subCommand {
        case "ENROLL":
            handleEnroll(clientSocket, parts: parts)
        case "DELETE":
            handleDelete(clientSocket, parts: parts)
        case "LIST":
            handleList(clientSocket)
        case "STATUS":
            handleEnrollStatus(clientSocket)
        default:
            NSLog("PAMSocketServer: Unknown FP subcommand: %@", subCommand)
            sendResponse(clientSocket, response: "ERROR:UNKNOWN_COMMAND")
        }
    }

    private func handleEnroll(_ clientSocket: Int32, parts: [Substring]) {
        guard parts.count >= 3, let slotId = UInt8(String(parts[2])) else {
            sendResponse(clientSocket, response: "ERROR:INVALID_SLOT")
            return
        }

        guard bleManager.deviceState.isConnected else {
            sendResponse(clientSocket, response: "ERROR:NOT_CONNECTED")
            return
        }

        NSLog("PAMSocketServer: Starting enrollment for slot %d", slotId)

        // Mark enrollment as active
        startEnrollment()

        let semaphore = DispatchSemaphore(value: 0)
        var success = false

        bleManager.startEnrollment(slotId: slotId) { result in
            success = result
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + 5)

        if success {
            sendResponse(clientSocket, response: "OK:ENROLL_STARTED")
        } else {
            endEnrollment()
            sendResponse(clientSocket, response: "ERROR:ENROLL_FAILED")
        }
    }

    private func handleDelete(_ clientSocket: Int32, parts: [Substring]) {
        guard parts.count >= 3, let slotId = UInt8(String(parts[2])) else {
            sendResponse(clientSocket, response: "ERROR:INVALID_SLOT")
            return
        }

        guard bleManager.deviceState.isConnected else {
            sendResponse(clientSocket, response: "ERROR:NOT_CONNECTED")
            return
        }

        NSLog("PAMSocketServer: Deleting fingerprint slot %d", slotId)

        let semaphore = DispatchSemaphore(value: 0)
        var success = false

        bleManager.deleteFingerprint(slotId: slotId) { result in
            success = result
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + 5)

        if success {
            sendResponse(clientSocket, response: "OK:DELETED")
        } else {
            sendResponse(clientSocket, response: "ERROR:DELETE_FAILED")
        }
    }

    private func handleList(_ clientSocket: Int32) {
        guard bleManager.deviceState.isConnected else {
            sendResponse(clientSocket, response: "ERROR:NOT_CONNECTED")
            return
        }

        let semaphore = DispatchSemaphore(value: 0)
        var count = 0

        bleManager.getFingerprintCount { result in
            count = result
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + 5)

        sendResponse(clientSocket, response: "OK:\(count)")
    }

    private func handleEnrollStatus(_ clientSocket: Int32) {
        enrollLock.lock()
        let active = enrollActive
        let status = enrollStatus
        let current = enrollCurrent
        let total = enrollTotal
        enrollLock.unlock()

        // Always return final status (complete/failed) even if enrollment ended
        // This ensures the app can see the result before we return IDLE
        if status == .complete || status == .failed {
            sendResponse(clientSocket, response: "OK:\(status.rawValue):\(current):\(total)")
            return
        }

        if !active {
            sendResponse(clientSocket, response: "OK:IDLE")
            return
        }

        // Format: OK:event:current:total
        // event: 0=waiting, 1=captured, 2=processing, 3=liftFinger, 4=complete,
        //        6=overlap (mode-1 shift-finger, non-terminal), 255=failed
        // 失败帧（255）的 current 是原因码：0=通用，1=这根手指已录在别的槽位（固件 1.8.9+）
        sendResponse(clientSocket, response: "OK:\(status.rawValue):\(current):\(total)")
    }

    // MARK: - OTA Commands

    // OTA protocol constants (must match firmware ota.h V1 layout)
    private static let IMAGE_B_START: UInt32 = 0x00037000  // IMAGE_A_START(0x1000) + IMAGE_SIZE(216KB)
    private static let FLASH_BLOCK_SIZE: UInt32 = 4096
    private static let IMAGE_B_BLOCKS: UInt16 = 54  // 216KB / 4KB
    private static let OTA_MAX_DATA: Int = 240  // ≤243, 16-byte aligned

    private func handleOTASession(_ clientSocket: Int32, firstParts: [Substring]) {
        NSLog("PAMSocketServer: OTA session started")

        // Increase socket timeout for OTA session
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(clientSocket, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // Process the first command (already parsed)
        if firstParts.count >= 2 {
            let handled = processOTACommand(clientSocket, parts: firstParts)
            if !handled { return }
        } else {
            sendLine(clientSocket, line: "ERROR:INVALID_FORMAT")
            return
        }

        // Persistent connection: read more commands line by line
        var buffer = Data()
        var readBuf = [UInt8](repeating: 0, count: 4096)

        while true {
            let n = recv(clientSocket, &readBuf, readBuf.count, 0)
            if n <= 0 { break }

            buffer.append(contentsOf: readBuf[0..<n])

            // Process complete lines
            while let newlineRange = buffer.range(of: Data([0x0A])) {
                let lineData = buffer[buffer.startIndex..<newlineRange.lowerBound]
                buffer.removeSubrange(buffer.startIndex...newlineRange.lowerBound)

                guard let line = String(data: lineData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                      !line.isEmpty else { continue }

                let parts = line.split(separator: ":")
                guard parts.count >= 1 else { continue }

                let shouldContinue = processOTACommand(clientSocket, parts: Array(parts))
                if !shouldContinue { return }
            }
        }

        NSLog("PAMSocketServer: OTA session ended")
    }

    /// Process a single OTA command. Returns false if session should end.
    private func processOTACommand(_ clientSocket: Int32, parts: [Substring]) -> Bool {
        // parts[0] is "OTA", subcommand is parts[1]
        guard parts.count >= 2 else {
            sendLine(clientSocket, line: "ERROR:INVALID_FORMAT")
            return true
        }

        let subCmd = String(parts[1])
        if subCmd != "WRITE" {
            NSLog("PAMSocketServer: OTA cmd: %@", subCmd)
        }

        switch subCmd {
        case "VERSION":
            let ver = bleManager.firmwareVersion ?? "unknown"
            sendLine(clientSocket, line: "OK:\(ver)")
        case "INFO":
            handleOTAInfo(clientSocket)
        case "ERASE":
            handleOTAErase(clientSocket)
        case "HEADER":
            handleOTAHeader(clientSocket, parts: parts)
        case "WRITE":
            handleOTAWrite(clientSocket, parts: parts)
        case "VERIFY":
            handleOTAVerify(clientSocket, parts: parts)
        case "END":
            handleOTAEnd(clientSocket)
            return false  // Session ends after END
        default:
            sendLine(clientSocket, line: "ERROR:UNKNOWN_OTA_CMD")
        }
        return true
    }

    private func sendLine(_ socket: Int32, line: String) {
        let msg = line + "\n"
        _ = msg.withCString { ptr in
            send(socket, ptr, strlen(ptr), 0)
        }
    }

    // OTA:INFO → query device info
    private func handleOTAInfo(_ clientSocket: Int32) {
        guard bleManager.isOTAAvailable else {
            sendLine(clientSocket, line: "ERROR:OTA_NOT_AVAILABLE")
            return
        }

        // CMD_IAP_INFO: [0x84, 0x02, 0x00, 0x00]
        let cmd = Data([0x84, 0x02, 0x00, 0x00])
        let sem = DispatchSemaphore(value: 0)
        var result: Data?

        bleManager.otaWriteAndRead(data: cmd, timeout: 5.0) { data in
            result = data
            sem.signal()
        }

        _ = sem.wait(timeout: .now() + 8)

        guard let resp = result, resp.count >= 9 else {
            sendLine(clientSocket, line: "ERROR:NO_RESPONSE")
            return
        }

        // Parse: [image_flag, size[4], block_size[2], chip_id[2], ...]
        let imageFlag = resp[0]
        let imageSize = UInt32(resp[1]) | (UInt32(resp[2]) << 8) |
                       (UInt32(resp[3]) << 16) | (UInt32(resp[4]) << 24)
        let blockSize = UInt16(resp[5]) | (UInt16(resp[6]) << 8)
        let chipId = UInt16(resp[7]) | (UInt16(resp[8]) << 8)

        let reply = String(format: "OK:%02x:%08x:%04x:%04x", imageFlag, imageSize, blockSize, chipId)
        NSLog("PAMSocketServer: OTA INFO: %@", reply)
        sendLine(clientSocket, line: reply)
    }

    // OTA:ERASE → erase entire Image B
    private func handleOTAErase(_ clientSocket: Int32) {
        guard bleManager.isOTAAvailable else {
            sendLine(clientSocket, line: "ERROR:OTA_NOT_AVAILABLE")
            return
        }

        // Erase from offset 0, 54 blocks
        // Address encoding: addr * 16 + IMAGE_B_START = target flash address
        // So addr = 0 (offset 0 from Image B start)
        let startAddr: UInt16 = 0
        let blockNum = Self.IMAGE_B_BLOCKS

        // CMD_IAP_ERASE: [0x81, 0x04, addr_lo, addr_hi, blocks_lo, blocks_hi]
        let cmd = Data([
            0x81, 0x04,
            UInt8(startAddr & 0xFF), UInt8(startAddr >> 8),
            UInt8(blockNum & 0xFF), UInt8(blockNum >> 8)
        ])

        let sem = DispatchSemaphore(value: 0)
        var result: Data?

        // Erase is async on device - can take several seconds
        bleManager.otaWriteAndRead(data: cmd, timeout: 15.0) { data in
            result = data
            sem.signal()
        }

        _ = sem.wait(timeout: .now() + 20)

        guard let resp = result, resp.count >= 1 else {
            sendLine(clientSocket, line: "ERROR:ERASE_TIMEOUT")
            return
        }

        if resp[0] == 0x00 {
            NSLog("PAMSocketServer: OTA ERASE success")
            sendLine(clientSocket, line: "OK")
        } else {
            NSLog("PAMSocketServer: OTA ERASE failed: 0x%02x", resp[0])
            sendLine(clientSocket, line: "ERROR:ERASE_FAILED:\(String(format: "%02x", resp[0]))")
        }
    }

    // OTA:WRITE:offset_hex:base64data → write data to Image B
    private func handleOTAWrite(_ clientSocket: Int32, parts: [Substring]) {
        guard parts.count >= 4 else {
            sendLine(clientSocket, line: "ERROR:INVALID_FORMAT")
            return
        }

        guard bleManager.isOTAAvailable else {
            sendLine(clientSocket, line: "ERROR:OTA_NOT_AVAILABLE")
            return
        }

        guard let offset = UInt32(String(parts[2]), radix: 16) else {
            sendLine(clientSocket, line: "ERROR:INVALID_OFFSET")
            return
        }

        guard let data = Data(base64Encoded: String(parts[3])) else {
            sendLine(clientSocket, line: "ERROR:INVALID_DATA")
            return
        }

        // Address encoding: encoded_addr = offset / 16 (offset is relative to Image B start)
        let encodedAddr = UInt16(offset / 16)

        // CMD_IAP_PROM: [0x80, len, addr_lo, addr_hi, data...]
        var cmd = Data([
            0x80,
            UInt8(data.count),
            UInt8(encodedAddr & 0xFF),
            UInt8(encodedAddr >> 8)
        ])
        cmd.append(data)

        // Write Without Response for throughput — integrity verified by SHA256+HMAC at END
        let sem = DispatchSemaphore(value: 0)
        var ok = false

        bleManager.otaWriteOnly(data: cmd) { success in
            ok = success
            sem.signal()
        }

        _ = sem.wait(timeout: .now() + 8)

        if ok {
            sendLine(clientSocket, line: "OK")
        } else {
            sendLine(clientSocket, line: "ERROR:WRITE_FAILED")
        }
    }

    // OTA:VERIFY:offset_hex:base64data → verify data in Image B
    private func handleOTAVerify(_ clientSocket: Int32, parts: [Substring]) {
        guard parts.count >= 4 else {
            sendLine(clientSocket, line: "ERROR:INVALID_FORMAT")
            return
        }

        guard bleManager.isOTAAvailable else {
            sendLine(clientSocket, line: "ERROR:OTA_NOT_AVAILABLE")
            return
        }

        guard let offset = UInt32(String(parts[2]), radix: 16) else {
            sendLine(clientSocket, line: "ERROR:INVALID_OFFSET")
            return
        }

        guard let data = Data(base64Encoded: String(parts[3])) else {
            sendLine(clientSocket, line: "ERROR:INVALID_DATA")
            return
        }

        let encodedAddr = UInt16(offset / 16)

        // CMD_IAP_VERIFY: [0x82, len, addr_lo, addr_hi, data...]
        var cmd = Data([
            0x82,
            UInt8(data.count),
            UInt8(encodedAddr & 0xFF),
            UInt8(encodedAddr >> 8)
        ])
        cmd.append(data)

        let sem = DispatchSemaphore(value: 0)
        var result: Data?

        bleManager.otaWriteAndRead(data: cmd, timeout: 5.0) { resp in
            result = resp
            sem.signal()
        }

        _ = sem.wait(timeout: .now() + 8)

        guard let resp = result, resp.count >= 1 else {
            sendLine(clientSocket, line: "ERROR:VERIFY_TIMEOUT")
            return
        }

        if resp[0] == 0x00 {
            sendLine(clientSocket, line: "OK")
        } else {
            sendLine(clientSocket, line: "ERROR:VERIFY_FAILED:\(String(format: "%02x", resp[0]))")
        }
    }

    // OTA:HEADER:base64data → send .imfw header to device.
    // 96 bytes = v1 (HMAC, <=1.5.x bootstrap); 128 bytes = v2 (ECDSA, 1.6.0+).
    private func handleOTAHeader(_ clientSocket: Int32, parts: [Substring]) {
        guard parts.count >= 3 else {
            sendLine(clientSocket, line: "ERROR:INVALID_FORMAT")
            return
        }

        guard bleManager.isOTAAvailable else {
            sendLine(clientSocket, line: "ERROR:OTA_NOT_AVAILABLE")
            return
        }

        guard let headerData = Data(base64Encoded: String(parts[2])) else {
            sendLine(clientSocket, line: "ERROR:INVALID_DATA")
            return
        }

        guard headerData.count == 96 || headerData.count == 128 else {
            sendLine(clientSocket, line: "ERROR:INVALID_HEADER_SIZE")
            return
        }

        // CMD_IAP_HEADER: [0x85, len, header_data...] (len = 96 v1 / 128 v2)
        var cmd = Data([0x85, UInt8(headerData.count)])
        cmd.append(headerData)

        let sem = DispatchSemaphore(value: 0)
        var result: Data?

        bleManager.otaWriteAndRead(data: cmd, timeout: 5.0) { data in
            result = data
            sem.signal()
        }

        _ = sem.wait(timeout: .now() + 8)

        guard let resp = result, resp.count >= 1 else {
            sendLine(clientSocket, line: "ERROR:HEADER_TIMEOUT")
            return
        }

        if resp[0] == 0x00 {
            NSLog("PAMSocketServer: OTA HEADER accepted")
            sendLine(clientSocket, line: "OK")
        } else {
            NSLog("PAMSocketServer: OTA HEADER rejected: 0x%02x", resp[0])
            sendLine(clientSocket, line: "ERROR:HEADER_REJECTED:\(String(format: "%02x", resp[0]))")
        }
    }

    // OTA:END → finish upgrade, device reboots (with security verification)
    private func handleOTAEnd(_ clientSocket: Int32) {
        guard bleManager.isOTAAvailable else {
            sendLine(clientSocket, line: "ERROR:OTA_NOT_AVAILABLE")
            return
        }

        // CMD_IAP_END: [0x83, 0x02, 0x00, 0x00]
        let cmd = Data([0x83, 0x02, 0x00, 0x00])

        let sem = DispatchSemaphore(value: 0)
        var result: Data?

        // Device may reboot (success) or respond with error code
        bleManager.otaWriteAndRead(data: cmd, timeout: 5.0) { data in
            result = data
            sem.signal()
        }

        _ = sem.wait(timeout: .now() + 8)

        let respHex = result.map { $0.map { String(format: "%02x", $0) }.joined() } ?? "nil"
        NSLog("PAMSocketServer: OTA END response: %@", respHex)

        if let resp = result, resp.count >= 1 {
            switch resp[0] {
            case 0xF1:
                sendLine(clientSocket, line: "ERROR:SHA256_MISMATCH")
                return
            case 0xF2:
                sendLine(clientSocket, line: "ERROR:HMAC_MISMATCH")
                return
            default:
                break
            }
        }

        // No response or success (device rebooted)
        sendLine(clientSocket, line: "OK")
    }

    func stop() {
        isRunning = false
        if serverSocket >= 0 {
            close(serverSocket)
            serverSocket = -1
        }
        unlink(socketPath)
        NSLog("PAMSocketServer: Stopped")
    }
}

// MARK: - Errors

enum PAMSocketError: Error {
    case socketCreationFailed
    case bindFailed
    case listenFailed

    var localizedDescription: String {
        switch self {
        case .socketCreationFailed:
            return "Failed to create socket"
        case .bindFailed:
            return "Failed to bind to socket path"
        case .listenFailed:
            return "Failed to listen on socket"
        }
    }
}
