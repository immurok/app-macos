import AuthInjectionKit
import Foundation

enum AuthorizationResult: Equatable {
    case approved, denied, cancelled, timedOut, busy, unavailable
    case needsConfirmation(until: DispatchTime)
}

/// BLE queue only. Legacy devices cannot report whether a finger was lifted.
/// This interval controls the Start button only and never grants authorization.
struct LegacyTouchGuard {
    private var until: DispatchTime?

    mutating func record(at now: DispatchTime = .now()) {
        until = now + .seconds(10)
    }

    func confirmationDeadline(modern: Bool, now: DispatchTime = .now()) -> DispatchTime? {
        guard !modern, let until, now < until else { return nil }
        return until
    }

    /// A click can start the fingerprint wait early. Expiry only asks the BLE
    /// queue to recheck activity, still within the original prompt deadline.
    static func resolve(deadline: DispatchTime, now: () -> DispatchTime = { .now() },
                        request: (Bool) -> AuthorizationResult,
                        waitForStart: (DispatchTime) -> Bool) -> AuthorizationResult {
        var decision = request(false)
        while case .needsConfirmation(let until) = decision {
            guard now() < deadline else { return .timedOut }
            let clicked = waitForStart(min(until, deadline))
            guard now() < deadline else { return .timedOut }
            decision = request(clicked)
        }
        return decision
    }
}

/// Thread-safe snapshot for socket workers. The BLE queue publishes each
/// transition. A disconnect terminates all waits for the old connection.
final class AuthorizationReadiness {
    enum Phase: Equatable {
        case disconnected, connected, verified, capable(modern: Bool), ready(modern: Bool), blocked
    }
    private let condition = NSCondition()
    private var phase: Phase = .disconnected
    private var epoch: UInt64 = 0

    func update(_ next: Phase) {
        condition.lock()
        if next == .disconnected { epoch &+= 1 }
        phase = next
        condition.broadcast()
        condition.unlock()
    }

    /// A failed status retry must not invalidate a capability published by
    /// a concurrent status refresh. A later valid status can still recover.
    func capabilitiesUnavailable() {
        condition.lock()
        defer { condition.unlock() }
        if phase == .verified {
            phase = .blocked
            condition.broadcast()
        }
    }

    var capability: Bool? {
        condition.lock(); defer { condition.unlock() }
        if case .ready(let modern) = phase { return modern }
        return nil
    }

    /// Never wait on the BLE or UI queue.
    func wait(seconds: TimeInterval = 5, reconnect: Bool = false) -> Bool? {
        let until = Date().addingTimeInterval(seconds)
        condition.lock(); defer { condition.unlock() }
        let initial = epoch
        while initial == epoch {
            switch phase {
            case .ready(let modern): return modern
            case .blocked: return nil
            case .disconnected where !reconnect: return nil
            default: break
            }
            guard condition.wait(until: until) else { return nil }
        }
        return nil
    }
}

enum Revocation {
    enum Action: Equatable { case cleared, busy, retry, incompatible, reconnect }

    static func accepts(_ data: Data, modern: Bool) -> Bool {
        if modern { return data == Data([0x35, 0]) || data == Data([0xFD]) || data == Data([0xFF]) }
        // Legacy cancellation shares its ACK with AUTH_OK. A legacy timeout
        // cannot be safely recovered by accepting another single-byte ACK.
        return data != Data([6]) && data != Data([7]) && data != Data([0x10]) && data != Data([0x11])
    }

    /// Execute at most one recovery exchange. A successful retry restores
    /// synchronization but cannot approve the operation that timed out.
    static func run(modern: Bool, current: @escaping () -> Bool,
                    send: @escaping (Bool, @escaping (Data?) -> Void) -> Void,
                    finish: @escaping (Action?, Bool) -> Void) {
        func attempt(_ retry: Bool) {
            guard current() else { finish(nil, retry); return }
            send(retry) { data in
                guard current() else { finish(nil, retry); return }
                let action = result(data, modern: modern, retrying: retry)
                if action == .retry { attempt(true) }
                else { finish(action, retry) }
            }
        }
        attempt(false)
    }

    static func result(_ data: Data?, modern: Bool, retrying: Bool) -> Action {
        if data == (modern ? Data([0x35, 0]) : Data([0])) { return .cleared }
        if data == Data([0xFF]) { return .incompatible }
        if data == Data([0xFD]), !retrying { return .busy }
        return modern && !retrying ? .retry : .reconnect
    }
}

/// Only the BLE queue transitions this state. A new ticket invalidates any
/// timer from an earlier cancellation on the same connection.
enum AuthorizationCleanup: Equatable {
    case idle
    case inFlight
    case recoveryPending(UUID, Int)
    case blocked

    var canStart: Bool {
        switch self {
        case .idle, .recoveryPending: return true
        case .inFlight, .blocked: return false
        }
    }

    func afterBusy(requiresBarrier: Bool, backgroundRetry: Bool = false) -> Self {
        if case .recoveryPending(_, let attempts) = self {
            // Interactive retries may clear a barrier early but must not
            // consume or restart the scheduled recovery budget.
            guard backgroundRetry else { return self }
            return attempts >= 3 ? .blocked : .recoveryPending(UUID(), attempts + 1)
        }
        return requiresBarrier ? .recoveryPending(UUID(), 1) : .idle
    }

    func shouldRetry(ticket: Self, generation: UUID, current: UUID) -> Bool {
        generation == current && self == ticket && retryDelay != nil
    }

    var retryDelay: TimeInterval? {
        guard case .recoveryPending(_, let attempt) = self else { return nil }
        return TimeInterval(1 << attempt)
    }
}

/// Socket callers wait for the device gate and, on timeout, its cancellation.
/// The completion retains the device lease even if the socket times out first.
enum FingerprintGateWait {
    static func run(timeout: TimeInterval = 30, cleanupTimeout: TimeInterval = 11,
                    start: (@escaping (Bool) -> Void) -> Void,
                    cancel: () -> Void) -> Bool? {
        let done = DispatchSemaphore(value: 0)
        var success = false
        start { result in
            success = result
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            cancel()
            guard done.wait(timeout: .now() + cleanupTimeout) == .success else { return nil }
        }
        return success
    }
}

/// A WAIT_FP reply belongs to the command that produced it, even if its
/// client exits and another request acquires the coordinator in the meantime.
struct PendingFingerprintGate {
    let owner: DeviceActivityCoordinator.Token
    let command: ImmurokCommand
    let reply: (Data?) -> Void
    var awaitingTouch = true

    static func canWait(for command: ImmurokCommand) -> Bool {
        switch command {
        case .enrollStart, .deleteFP, .slotClear, .keyGenerate, .keyCommit, .keyDelete, .keySign, .keyOTPGet:
            return true
        default:
            return false
        }
    }

    func acceptsCancellation(from requester: DeviceActivityCoordinator.Token,
                             current: DeviceActivityCoordinator.Token?) -> Bool {
        owner == requester && current == owner
    }

    func resolve(_ data: Data?, current: DeviceActivityCoordinator.Token?) {
        reply(owner == current ? data : nil)
    }

    /// ENROLL_START may already have progressed from verification to
    /// capture by the time cancellation arrives. Cancel both phases in order.
    func cancel(send: @escaping (ImmurokCommand, @escaping (Data?) -> Void) -> Void,
                completion: @escaping (Data?) -> Void) {
        send(.gateCancel) { response in
            guard command == .enrollStart, response == Data([0]) else {
                completion(response)
                return
            }
            send(.enrollCancel, completion)
        }
    }
}
