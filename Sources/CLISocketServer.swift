import ApprovalKit
/*
 * CLISocketServer.swift - Unix socket server for imk CLI communication
 *
 * Listens on ~/.immurok/cli.sock for key read requests from imk CLI.
 * Protocol: line-based text, similar to PAMSocketServer pattern.
 *
 * Commands:
 *   PING           → OK:immurok
 *   LIST:cat       → OK:count\n
 *                    <line>\n × count\n
 *                    \n
 *                    line format:
 *                      otp/api: <name>
 *                      ssh:     <name>\t<algo> <base64-pubkey>
 *   GET:cat:name   → OK:value
 *   PAM_KEY        → OK:key_hex64          （仅 root 对端；imk pam-key install 用）
 *   PAM_KEY_ID     → OK:key_id16           （本用户或 root）
 *   ERROR:reason
 *
 * root 对端（euid 0）只放行 PING / PAM_KEY / PAM_KEY_ID，LIST/GET 一律拒绝。
 * server 无条件启动；「imk CLI」开关（immurok.cliEnabled）关闭时 LIST/GET 回
 * ERROR:CLI_DISABLED，PING / PAM_KEY / PAM_KEY_ID 不受影响。
 */

import Foundation
import AuthInjectionKit

class CLISocketServer {
    private let socketPath: String
    private let clientSlots = DispatchSemaphore(value: 32)
    private var serverSocket: Int32 = -1
    private var isRunning = false
    private let bleManager: BLEManager

    init(bleManager: BLEManager) {
        self.bleManager = bleManager
        socketPath = LocalSocket.path("cli.sock")
    }

    func start() throws {
        var addr = try LocalSocket.address(socketPath)
        // Ensure ~/.immurok/ exists
        let dir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        // Remove existing socket
        unlink(socketPath)

        // Create socket
        serverSocket = socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverSocket >= 0 else {
            throw CLISocketError.socketCreationFailed
        }

        // Bind
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                bind(serverSocket, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard bindResult >= 0 else {
            close(serverSocket)
            throw CLISocketError.bindFailed
        }

        // Owner-only access (0o600)
        chmod(socketPath, 0o600)

        guard listen(serverSocket, 5) >= 0 else {
            close(serverSocket)
            throw CLISocketError.listenFailed
        }

        isRunning = true
        NSLog("CLISocketServer: Listening on %@", socketPath)

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        isRunning = false
        if serverSocket >= 0 {
            close(serverSocket)
            serverSocket = -1
        }
        unlink(socketPath)
        NSLog("CLISocketServer: Stopped")
    }

    // MARK: - Accept Loop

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
                if isRunning { NSLog("CLISocketServer: Accept failed") }
                continue
            }

            guard clientSlots.wait(timeout: .now()) == .success else { close(clientSocket); continue }
            AuthCallerClassifier.rememberPeer(of: clientSocket)
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                defer { clientSlots.signal() }
                handleClient(clientSocket)
            }
        }
    }

    // MARK: - Client Handler

    private func handleClient(_ clientSocket: Int32) {
        defer {
            AuthCallerClassifier.forgetPeer(of: clientSocket)
            close(clientSocket)
        }

        // Verify peer identity: only allow current user
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(clientSocket, &euid, &egid) == 0 else {
            NSLog("CLISocketServer: getpeereid() failed")
            return
        }
        let myUid = getuid()
        // root 只允许拿 pam_key（imk pam-key install 以 sudo 运行）；其余命令仍只认本用户。
        guard euid == myUid || euid == 0 else {
            NSLog("CLISocketServer: Rejected UID %d (expected %d or 0)", euid, myUid)
            return
        }
        let isRoot = euid == 0 && myUid != 0

        // 10s receive timeout
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(clientSocket, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // Read request
        var buffer = [CChar](repeating: 0, count: 1024)
        let n = recv(clientSocket, &buffer, buffer.count - 1, 0)
        guard n > 0 else { return }

        var request = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        if buffer[0] == 71 { // G
            guard !isRoot, let bytes = try? LocalSocket.prefix(clientSocket,
                initial: buffer.prefix(n).map { UInt8(bitPattern: $0) }, choices: ["GET:", "GET2:"]) else { return }
            if bytes.starts(with: "GET:".utf8) {
                guard let data = try? ApprovalWire.receive(clientSocket, initial: bytes, terminator: 10),
                      let line = String(data: data, encoding: .utf8), !line.utf8.contains(0) else { return }
                request = line.trimmingCharacters(in: .newlines)
            } else {
                guard let data = try? ApprovalWire.receive(clientSocket, initial: bytes),
                      let message = String(data: data, encoding: .utf8) else { return }
                let fields = message.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
                guard fields.count == 4, UUID(uuidString: String(fields[1])) != nil,
                      let cat = parseCategory(String(fields[2])),
                      AgentApprovalBody.validReference("imk://\(fields[2])/\(fields[3])") else { return }
                let result = cliEnabled ? get(clientSocket, cat: cat, name: String(fields[3])) : "ERROR:CLI_DISABLED"
                _ = fcntl(clientSocket, F_SETNOSIGPIPE, 1)
                try? ApprovalWire.sendBytes(Array("\(fields[1]):\(result)".utf8) + [0], to: clientSocket)
                var last: UInt8 = 0
                _ = recv(clientSocket, &last, 1, 0)
                return
            }
        }

        // 真机自动化测试控制面，只在 -DTEST_HOOKS 构建里存在；root 不放行。
        if request.hasPrefix("TEST:") {
            #if TEST_HOOKS
            if isRoot { sendLine(clientSocket, "ERROR:UNKNOWN_COMMAND"); return }
            TestHooks.shared.handle(socket: clientSocket, request: request)
            #else
            sendLine(clientSocket, "ERROR:UNKNOWN_COMMAND")
            #endif
            return
        }

        let parts = request.split(separator: ":", maxSplits: 2)
        guard let command = parts.first else {
            sendLine(clientSocket, "ERROR:EMPTY_REQUEST")
            return
        }

        switch command {
        case "PING":
            sendLine(clientSocket, "OK:immurok")

        case "PAM_KEY":
            guard isRoot else {
                sendLine(clientSocket, "ERROR:ROOT_REQUIRED")
                return
            }
            guard let key = ImmurokSecurity.shared.loadOrCreatePamKey() else {
                sendLine(clientSocket, "ERROR:KEYCHAIN")
                return
            }
            NSLog("CLISocketServer: pam_key handed to root peer (imk pam-key install)")
            sendLine(clientSocket, "OK:" + key.map { String(format: "%02x", $0) }.joined())

        case "PAM_KEY_ID":
            guard let id = ImmurokSecurity.shared.pamKeyId() else {
                sendLine(clientSocket, "ERROR:NO_KEY")
                return
            }
            sendLine(clientSocket, "OK:" + id)

        case "LIST":
            if isRoot { sendLine(clientSocket, "ERROR:UNKNOWN_COMMAND"); return }
            guard cliEnabled else { sendLine(clientSocket, "ERROR:CLI_DISABLED"); return }
            guard parts.count >= 2, let cat = parseCategory(String(parts[1])) else {
                sendLine(clientSocket, "ERROR:INVALID_CATEGORY")
                return
            }
            handleList(clientSocket, cat: cat)

        case "GET":
            if isRoot { sendLine(clientSocket, "ERROR:UNKNOWN_COMMAND"); return }
            guard cliEnabled else { sendLine(clientSocket, "ERROR:CLI_DISABLED"); return }
            // GET:category:name → parts = ["GET", "category", "name"]
            guard parts.count >= 3,
                  let cat = parseCategory(String(parts[1])) else {
                sendLine(clientSocket, "ERROR:INVALID_FORMAT")
                return
            }
            let name = String(parts[2])
            sendLine(clientSocket, get(clientSocket, cat: cat, name: name))

        default:
            sendLine(clientSocket, "ERROR:UNKNOWN_COMMAND")
        }
    }

    /// 「imk CLI」开关只关掉 LIST/GET；PING / PAM_KEY / PAM_KEY_ID 始终可用，
    /// 否则关了开关就装不上 PAM 强认证密钥。
    private var cliEnabled: Bool {
        UserDefaults.standard.bool(forKey: "immurok.cliEnabled")
    }

    // MARK: - Category Parsing

    private func parseCategory(_ str: String) -> KeystoreCategory? {
        switch str.lowercased() {
        case "ssh": return .ssh
        case "otp": return .otp
        case "api": return .api
        default: return nil
        }
    }

    // MARK: - LIST

    private func handleList(_ clientSocket: Int32, cat: KeystoreCategory) {
        // Route through the App's cache layer so digest-matched listings
        // come straight from disk (one ~6-byte BLE round-trip for the
        // checksum, zero per-entry reads). Falls back to full BLE fetch
        // only when the device-reported (count, checksum) differs from
        // what we have cached.
        let sem = DispatchSemaphore(value: 0)
        if cat == .ssh {
            SSHKeyCache.shared.sync { sem.signal() }
        } else {
            KeyNameCache.shared.syncCategory(cat) { sem.signal() }
        }
        // 10 s budget covers a worst-case full re-fetch on a slow link.
        // If the device is disconnected, sync completes immediately with
        // whatever's in the cache — we still serve stale entries rather
        // than fail outright.
        _ = sem.wait(timeout: .now() + 10)

        // Format:
        //   OK:count\n
        //   <name>\n                                  (otp/api)
        //   <name>\t<algo> <base64-pubkey>\n          (ssh)
        //   ...
        //   \n   (terminator blank line)
        var response: String
        switch cat {
        case .ssh:
            let entries = SSHKeyCache.shared.entries
            response = "OK:\(entries.count)\n"
            for e in entries {
                let b64 = e.publicKeyBlob.base64EncodedString()
                response += "\(e.name)\tecdsa-sha2-nistp256 \(b64)\n"
            }
        default:
            let entries = KeyNameCache.shared.entries(for: cat)
            response = "OK:\(entries.count)\n"
            for e in entries {
                response += "\(e.name)\n"
            }
        }
        response += "\n"
        sendRaw(clientSocket, response)
    }

    // MARK: - GET

    private func get(_ fd: Int32, cat: KeystoreCategory, name: String) -> String {
        guard bleManager.deviceState.isConnected, bleManager.readiness.wait() != nil else { return "ERROR:NOT_CONNECTED" }
        if cat == .ssh {
            guard let entry = SSHKeyCache.shared.entries.first(where: { $0.name == name }) else { return "ERROR:NOT_FOUND" }
            return "OK:" + SSHKeyCache.formatOpenSSHPublicKey(blob: entry.publicKeyBlob, comment: entry.name)
        }
        guard let activity = DeviceActivityCoordinator.shared.tryBegin(.auth) else { return "ERROR:BUSY" }
        defer { DeviceActivityCoordinator.shared.end(activity) }
        let generation = ApprovalCooldown.shared.generation
        guard let peer = ProcessIdentity(peerOf: fd),
              let idx = findKeyIndex(cat: cat, name: name) else { return "ERROR:NOT_FOUND" }
        let ref = "imk://\(cat == .api ? "api" : "otp")/\(name)"
        // Check scope before a KEY_READ probe, which itself refreshes cooldown.
        let scope = ApprovalCooldown.shared.consume(socket: fd, reference: ref)
        let touch = OwnTouch(owner: activity, needed: scope?.reusable != true, task: scope?.id ?? ApprovalCooldown.shared.task(for: peer))
        let remaining = scope?.reviewed.sorted { $0.key < $1.key }.map { "\($0.key) → \($0.value)" } ?? []
        let display = (["imk get \(ref)"] + remaining).joined(separator: "\n")
        let spinner = TerminalSpinner(clientSocket: fd)
        let overlay = AgentGateOverlaySession(socketFD: fd, service: "imk-cli",
            requested: display, kind: .secretAccess, onReject: { touch.cancelGate() })
        let previous = bleManager.onFingerprintAttemptFailed
        let previousGate = bleManager.onFingerprintGateRequired
        bleManager.onFingerprintAttemptFailed = { remaining in
            spinner?.showTryAgain(remaining: remaining)
            overlay?.attemptFailed(remaining: remaining)
        }
        let show = { spinner?.start(); overlay?.gateRequired() }
        bleManager.onFingerprintGateRequired = { show() }
        let watcher = ClientDisconnectWatcher.start(socket: fd) { touch.cancelGate() }
        var ok = false
        defer {
            watcher.stop()
            bleManager.onFingerprintAttemptFailed = previous
            bleManager.onFingerprintGateRequired = previousGate
            if touch.isNeeded || touch.result != .unavailable { spinner?.stop(ok ? .approved : .tryAgain) }
            overlay?.finish(ok ? .approved : (touch.result == .timedOut ? .timedOut : .denied))
        }
        func valid() -> Bool {
            if let scope, !ApprovalCooldown.shared.ownsRead(scope, peer: peer) { return false }
            return generation == touch.generation && touch.active && peer.matches(ProcessIdentity(peerOf: fd)) && ApprovalWire.idle(fd)
                && bleManager.isDeviceVerified
        }
        guard valid(), touch.obtain(onWaiting: { show() }), valid() else { return "ERROR:FINGERPRINT_DENIED" }
        var value: String?
        var dispatchedAt = ProcessInfo.processInfo.systemUptime
        for attempt in 0...1 {
            let done = DispatchSemaphore(value: 0)
            var expired = false
            dispatchedAt = ProcessInfo.processInfo.systemUptime
            if cat == .otp {
                bleManager.requestOTP(owner: activity, idx: UInt8(idx)) { value = $0; done.signal() }
            } else {
                bleManager.readKeyEntry(cat: .api, idx: UInt8(idx), onExpired: { expired = true }) { data in
                    if let data, data.count > 32,
                       String(data: data.prefix(32).prefix { $0 != 0 }, encoding: .utf8)?.utf8.elementsEqual(name.utf8) == true {
                        value = String(data: data.dropFirst(32).prefix { $0 != 0 }, encoding: .utf8)
                    }
                    done.signal()
                }
            }
            guard done.wait(timeout: .now() + 35) == .success, valid() else { return "ERROR:READ_FAILED" }
            if !expired { break }
            guard attempt == 0, !touch.isNeeded, touch.obtain(force: true, onWaiting: { show() }), valid()
                else { return "ERROR:FINGERPRINT_DENIED" }
        }
        guard let value, !value.isEmpty else { return "ERROR:READ_FAILED" }
        if let scope, !ApprovalCooldown.shared.ownsRead(scope, peer: peer, dispatchedAt: dispatchedAt) {
            return "ERROR:FINGERPRINT_DENIED"
        }
        ok = true
        return "OK:" + value
    }

    // MARK: - Helpers

    /// Require one exact name in the synchronized device index.
    private func findKeyIndex(cat: KeystoreCategory, name: String) -> Int? {
        // Sync cache to current device state.
        let sem = DispatchSemaphore(value: 0)
        if cat == .ssh {
            SSHKeyCache.shared.sync { sem.signal() }
        } else {
            KeyNameCache.shared.syncCategory(cat) { sem.signal() }
        }
        guard sem.wait(timeout: .now() + 10) == .success else { return nil }
        let hits = KeyNameCache.shared.entries(for: cat).filter { $0.name.utf8.elementsEqual(name.utf8) }
        return hits.count == 1 ? hits[0].index : nil
    }

    private func sendLine(_ socket: Int32, _ line: String) {
        let msg = line + "\n"
        _ = msg.withCString { ptr in
            send(socket, ptr, strlen(ptr), 0)
        }
    }

    private func sendRaw(_ socket: Int32, _ text: String) {
        _ = text.withCString { ptr in
            send(socket, ptr, strlen(ptr), 0)
        }
    }
}

// MARK: - Errors

enum CLISocketError: Error {
    case socketCreationFailed
    case bindFailed
    case listenFailed
}
