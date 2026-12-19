#if UNLOCK_DIAGNOSTICS
import Foundation

enum UnlockTrial: String, Codable {
    case manual, focus, A, B, C, D, E, verify

    var activate: Bool { self == .focus || self == .A || self == .E }
    var delay: Double {
        switch self {
        case .C, .D: return 0.3
        case .E: return 0.5
        default: return 0
        }
    }
}

enum TrialResult: String, Codable {
    case interrupted, observed, dot, noDot, disappeared, uncertain, blocked, automatic, manual
}

struct UnlockRound: Codable {
    let trial: UnlockTrial
    let strategy: UnlockTrial
    var events: [String] = []
    var result: TrialResult?
}

struct UnlockPlan: Codable {
    var rounds: [UnlockRound] = []
    var next: UnlockTrial? = .manual
    var candidate: UnlockTrial?
    var successes = 0
    var finding = "Collecting baseline"

    static func focusAllowsInput(password: Bool, front: Int32, active: Int32?, owner: Int32?, secure: Bool) -> Bool {
        guard front > 0, active == nil || active == front, owner == nil || owner == front else { return false }
        return !password || (owner == front && secure)
    }

    mutating func finish(_ result: TrialResult) {
        guard let trial = next, rounds.last?.trial == trial, rounds.last?.result == nil else { return }
        rounds[rounds.count - 1].result = result
        if result == .interrupted { return }
        next = nil
        if trial == .verify {
            guard result == .automatic else {
                finding = "Verification stopped. No confirmed automatic unlock in the last round."
                return
            }
            successes += 1
            if successes < 3 { next = .verify }
            else { finding = "Three user-confirmed automatic unlocks with strategy \(candidate?.rawValue ?? "?")." }
            return
        }
        if trial == .manual { finding = "Baseline recorded. Next, compare focus after activation."; next = .focus; return }
        if trial == .focus { finding = "Testing a single character without Return."; next = .A; return }
        if result == .dot {
            if trial == .D {
                finding = "The virtual-key test produced a dot. Check Unicode compatibility. No password test with layout-dependent keys."
                return
            }
            candidate = trial
            next = .verify
            switch trial {
            case .A: finding = "Marker visible after activation. Test PID delivery and standard Return."
            case .B: finding = "Preserving focus produced a dot. Check the activation timeline."
            case .C: finding = "Delayed input with original focus produced a dot."
            case .E: finding = "Delayed input after activation produced a dot."
            default: break
            }
            return
        }
        switch trial {
        case .A: next = .B
        case .B: next = .C
        case .C: next = .D
        case .D: next = .E
        default:
            finding = "No confirmed dot. Review blocked trials, focus and AX availability. System filtering is unproven."
        }
    }

    var markdown: String {
        var lines = ["# immurok unlock diagnostics", "", finding, "", "Confirmed automatic unlocks: \(successes)/3"]
        for round in rounds {
            lines += ["", "## \(round.trial.rawValue) (\(round.strategy.rawValue)) — \(round.result?.rawValue ?? "incomplete")", "","```text"]
            lines += round.events
            lines.append("```")
        }
        return lines.joined(separator: "\n")
    }
}
#endif
