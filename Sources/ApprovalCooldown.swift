import AuthInjectionKit
import ApprovalKit
import Foundation

/// The deadline is fixed at approval. SSH activity cannot extend sudo.
struct SudoGrant {
    private let directOnly: Bool
    private let deadline: TimeInterval
    private var available: Bool

    init(_ request: AgentApprovalBody, now: TimeInterval) {
        directOnly = request.directSudo
        available = request.agent && (directOnly || request.allowSudo)
        deadline = now + 10
    }

    mutating func consume(directChild: Bool, now: TimeInterval) -> Bool {
        guard available, now < deadline, directChild || !directOnly else { return false }
        available = false
        return true
    }
}

/// Device authority expires independently of the reviewed task and its sudo decision.
struct DeviceGrant {
    var key: Data?
    var signingUntil: TimeInterval = 0
    var readingUntil: TimeInterval = 0

    func allows(_ requested: Data, at now: TimeInterval) -> Bool {
        key == requested && now < signingUntil
    }
}

struct TaskGrants {
    let id: UUID
    var sudo: SudoGrant?
    var device: DeviceGrant
    private(set) var references: [String: String]

    init(_ request: AgentApprovalBody, key: Data?, now: TimeInterval) {
        id = request.id
        sudo = SudoGrant(request, now: now)
        device = DeviceGrant(key: key, signingUntil: now + 10, readingUntil: now + 10)
        references = request.references.filter { !$0.value.hasPrefix("imk://ssh/") }
    }

    mutating func take(_ reference: String) -> Bool {
        guard let dest = references.first(where: { $0.value.utf8.elementsEqual(reference.utf8) })?.key else { return false }
        references.removeValue(forKey: dest)
        return true
    }

    mutating func supersede(except task: UUID?) {
        guard task != id else { return }
        sudo = nil
        device = DeviceGrant()
    }
}

struct ReadScope {
    let id: UUID
    let reusable: Bool
    let reviewed: [String: String]
}

/// A live control connection belongs exclusively to one signed wrapper.
/// imk spawns exactly one direct child and waits for it. Bind that child
/// lazily on the first nested request, without stopping its terminal job.
private final class LaunchSession {
    let id: UUID
    let owner: ProcessIdentity
    let token: Data
    let fd: Int32
    private let monitor: DispatchSourceRead
    let agent: Bool
    var grants: TaskGrants
    var child: ProcessIdentity?
    var directRead: String?

    init?(owner: ProcessIdentity, token: Data, socket: Int32, body: AgentApprovalBody, key: Data?, now: TimeInterval) {
        let copy = fcntl(socket, F_DUPFD_CLOEXEC, 3)
        guard copy >= 0 else { return nil }
        fd = copy
        monitor = DispatchSource.makeReadSource(fileDescriptor: copy, queue: .global(qos: .utility))
        monitor.setCancelHandler { close(copy) }
        id = body.id
        self.owner = owner
        self.token = token
        agent = body.agent
        grants = TaskGrants(body, key: key, now: now)
        if agent, body.argv.count == 3, (body.argv[0] as NSString).lastPathComponent == "imk",
           body.argv[1] == "get", AgentApprovalBody.validReference(body.argv[2]) {
            directRead = body.argv[2]
        }
    }

    // The protocol allows no input after approval. Treat both EOF and
    // unexpected bytes as the end of this particular wrapper's authority.
    func watch(_ invalidate: @escaping () -> Void) {
        monitor.setEventHandler(handler: invalidate)
        monitor.resume()
    }

    deinit { monitor.cancel() }

    var live: Bool {
        owner.alive && ApprovalWire.idle(fd) && (try? verifyPeer(fd: fd, requirement: cliRequirement)) == token
    }

    func contains(_ peer: ProcessIdentity) -> Bool {
        guard agent, live, let root = owner.childLeading(to: peer) else { return false }
        if child == nil { child = root }
        return root.matches(child)
    }
}

final class ApprovalCooldown {
    static let shared = ApprovalCooldown()
    private let lock = NSLock()
    private var connection = UUID()
    var generation: UUID {
        lock.lock(); defer { lock.unlock() }
        return connection
    }

    func disconnected() {
        lock.lock(); defer { lock.unlock() }
        connection = UUID()
        sessions.removeAll()
        signing = nil
    }

    private var sessions: [UUID: LaunchSession] = [:]
    private var signing: (root: ProcessIdentity, executable: ProcessIdentity.ExecutableIdentity, key: Data, expiry: TimeInterval)?
    private let clock: () -> TimeInterval

    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    func begin(socket: Int32, token: Data, body: AgentApprovalBody, key: Data?, generation: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard generation == connection, let owner = ProcessIdentity(peerOf: socket), ApprovalWire.idle(socket),
              (try? verifyPeer(fd: socket, requirement: cliRequirement)) == token else { return false }
        guard sessions.count < 64, sessions[body.id] == nil,
              let session = LaunchSession(owner: owner, token: token, socket: socket, body: body, key: key, now: clock()) else { return false }
        supersedeLocked(except: nil)
        sessions[session.id] = session
        session.watch { [weak self, weak session] in
            guard let self, let session else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            if self.sessions[session.id] === session { self.sessions[session.id] = nil }
        }
        return true
    }

    private func supersedeLocked(except task: UUID?) {
        signing = nil
        for session in sessions.values { session.grants.supersede(except: task) }
    }

    /// Hardware revocation alone does not end a process or consume its sudo ticket.
    func revokeDevice() {
        lock.lock(); defer { lock.unlock() }
        signing = nil
        for session in sessions.values { session.grants.device = DeviceGrant() }
    }

    func end(except task: UUID? = nil) {
        lock.lock(); defer { lock.unlock() }
        supersedeLocked(except: task)
    }

    private func session(for peer: ProcessIdentity) -> LaunchSession? {
        // Nested wrappers must not borrow an outer task's broader privileges.
        guard !sessions.isEmpty else { return nil }
        var node = peer
        for _ in 0..<64 {
            guard let parent = AuthCallerClassifier.parentPid(of: node.pid), parent > 1 else { break }
            if let owner = sessions.values.first(where: { $0.owner.pid == parent }) {
                return owner.contains(peer) ? owner : nil
            }
            guard let next = ProcessIdentity(pid: parent) else { break }
            node = next
        }
        return nil
    }

    func task(for peer: ProcessIdentity) -> UUID? {
        lock.lock(); defer { lock.unlock() }
        return session(for: peer)?.id
    }

    func sudo(socket: Int32, service: String, user: String) -> (task: UUID?, allowed: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard ["sudo","sudo_local"].contains(service), user == NSUserName(),
              let peer = ProcessIdentity(peerOf: socket), peer.path == "/usr/bin/sudo",
              let session = session(for: peer) else { return (nil, false) }
        let allowed = session.grants.sudo?.consume(directChild: peer.matches(session.child), now: clock()) ?? false
        return (session.id, allowed)
    }

    func consume(socket: Int32, reference: String) -> ReadScope? {
        lock.lock(); defer { lock.unlock() }
        guard let peer = ProcessIdentity(peerOf: socket),
              let token = try? verifyPeer(fd: socket, requirement: cliRequirement) else { return nil }
        if let owner = sessions.values.first(where: { peer.matches($0.owner) && token == $0.token && $0.live }) {
            let list = owner.grants.references
            guard owner.grants.take(reference) else { return nil }
            return ReadScope(id: owner.id, reusable: clock() < owner.grants.device.readingUntil, reviewed: list)
        }
        if let session = session(for: peer), peer.matches(session.child),
           session.directRead?.utf8.elementsEqual(reference.utf8) == true {
            session.directRead = nil
            return ReadScope(id: session.id, reusable: clock() < session.grants.device.readingUntil, reviewed: [:])
        }
        return nil
    }

    func ownsRead(_ scope: ReadScope, peer: ProcessIdentity, dispatchedAt dispatch: TimeInterval? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let session = sessions[scope.id], session.live,
              session.owner.matches(peer) || (session.contains(peer) && peer.matches(session.child)) else { return false }
        if let dispatch, session.owner.matches(peer) { session.grants.device.readingUntil = dispatch + 10 }
        return true
    }

    func canSign(peer: ProcessIdentity, key: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let grant = session(for: peer) {
            return grant.grants.device.allows(key, at: clock())
        }
        guard let signing, clock() < signing.expiry else { return false }
        return signing.key == key && signing.root.alive && signing.root.executableIdentity == signing.executable
            && signing.root.matches(peer.signingRoot)
    }

    @discardableResult
    func signed(peer: ProcessIdentity, key: Data, generation: UUID, reused: Bool = false, dispatchedAt: TimeInterval? = nil, task: UUID? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard generation == connection, peer.alive else { return false }
        let expiry = (dispatchedAt ?? clock()) + 10
        let session = session(for: peer)
        guard session?.id == task else { return false }
        if let session {
            guard !reused || session.grants.device.key == key else { return false }
            session.grants.device.key = key
            session.grants.device.signingUntil = expiry
        } else {
            let root = peer.signingRoot
            if reused {
                guard let signing, signing.key == key, signing.root.matches(root),
                      root.alive, root.executableIdentity == signing.executable else { return false }
            }
            signing = root.executableIdentity.map { (root, $0, key, expiry) }
        }
        return true
    }
}

/// Synchronize cancellation with both phases of a socket operation.
final class OwnTouch {
    private let owner: DeviceActivityCoordinator.Token
    let generation = ApprovalCooldown.shared.generation
    let isNeeded: Bool
    private let lock = NSLock()
    private var cancelled = false
    private var confirmation: DispatchSemaphore?
    private var started = false

    private(set) var result: AuthorizationResult = .unavailable
    private let task: UUID?
    init(owner: DeviceActivityCoordinator.Token, needed: Bool, task: UUID? = nil) {
        self.owner = owner
        isNeeded = needed
        self.task = task
    }

    var active: Bool {
        lock.lock(); defer { lock.unlock() }
        return !cancelled && generation == ApprovalCooldown.shared.generation
    }

    func obtain(force: Bool = false, onWaiting: () -> Void) -> Bool {
        guard !Thread.isMainThread, active, BLEManager.shared.readiness.capability != nil else { return false }
        guard isNeeded || force else { return true }
        onWaiting()
        // CLI and SSH enqueue their HUD on the main queue. Do not arm
        // the sensor before that work has run.
        DispatchQueue.main.sync {}
        let deadline = DispatchTime.now() + 25
        result = LegacyTouchGuard.resolve(deadline: deadline, request: {
            requestDecision(confirmed: $0, deadline: deadline)
        }, waitForStart: waitForStart)
        lock.lock(); defer { lock.unlock() }
        if cancelled && result != .timedOut { result = .cancelled }
        guard result == .approved, generation == ApprovalCooldown.shared.generation else { return false }
        ApprovalCooldown.shared.end(except: task)
        return true
    }

    private func waitForStart(until: DispatchTime) -> Bool {
        // A delayed click on an old button must not confirm a later wait.
        let wake = DispatchSemaphore(value: 0)
        lock.lock()
        guard !cancelled, generation == ApprovalCooldown.shared.generation,
              DispatchTime.now() < until else { lock.unlock(); return false }
        confirmation = wake
        lock.unlock()
        DispatchQueue.main.sync {
            AuthRequestOverlay.shared.setConfirmation { wake.signal() }
        }
        let signalled = wake.wait(timeout: until) == .success
        DispatchQueue.main.sync { AuthRequestOverlay.shared.setConfirmation(nil) }
        lock.lock()
        confirmation = nil
        lock.unlock()
        return signalled && active
    }

    private func requestDecision(confirmed: Bool, deadline: DispatchTime) -> AuthorizationResult {
        let answered = DispatchSemaphore(value: 0)
        var outcome = AuthorizationResult.unavailable
        lock.lock()
        if cancelled || generation != ApprovalCooldown.shared.generation { lock.unlock(); return .cancelled }
        let now = DispatchTime.now()
        guard now < deadline else { lock.unlock(); return .timedOut }
        started = true
        let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9
        BLEManager.shared.requestDecision(owner: owner, timeout: remaining, generation: generation, confirmed: confirmed) { decision in
            outcome = decision
            answered.signal()
        }
        lock.unlock()
        guard answered.wait(timeout: deadline + 11) == .success else { cancelGate(); return .timedOut }
        return outcome
    }

    func cancelGate() {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { return }
        cancelled = true
        confirmation?.signal()
        guard generation == ApprovalCooldown.shared.generation, started || !isNeeded else { return }
        BLEManager.shared.cancelGateAndRelease(owner: owner)
    }
}
