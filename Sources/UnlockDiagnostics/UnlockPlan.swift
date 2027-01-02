#if UNLOCK_DIAGNOSTICS
import Foundation

enum UnlockTrial: String, Codable {
    case manual, baseline, focus, A, B, C, D, E, directed, scopedMarker, verify

    var activate: Bool { self == .baseline || self == .focus || self == .A || self == .E }
    var delay: Double {
        switch self {
        case .C, .D: return 0.3
        case .E: return 0.5
        default: return 0
        }
    }
    var isDirected: Bool { self == .directed || self == .scopedMarker || self == .verify }
    var usesPassword: Bool { self == .baseline || self == .verify }
}

enum TrialResult: String, Codable {
    case interrupted, observed, dot, noDot, disappeared, uncertain, blocked, automatic, manual, skipped
}

extension UnlockAccess {
    // Only observation and a separately authorized, non-secret PID marker
    // are independent of the global posting preflight.
    func blocker(for trial: UnlockTrial) -> String? {
        if ax && (trial == .manual || trial == .scopedMarker) { return nil }
        return blocker
    }

    func scopedMarkerBlocker(targetAX: Bool?) -> String? {
        guard ax else { return "Accessibility check failed" }
        guard let targetAX else { return "Per-app access check unavailable" }
        return targetAX ? nil : "No confirmed access to the foreground lock app"
    }
}

struct UnlockRound: Codable {
    let trial: UnlockTrial
    let strategy: UnlockTrial
    var events: [String] = []
    var result: TrialResult?
    var desktop: UnlockAccess?
    var locked: UnlockAccess?
    var target: String?
    var targetAX: Bool?
    var matchMs: Int?
    var dispatchMs: Int?
    var unlockMs: Int?
    var extraMatches = 0
    var blocker: String?

    mutating func acceptMatch(at time: Int) -> Bool {
        guard trial != .manual, matchMs == nil, result == nil, blocker == nil else {
            extraMatches += 1
            return false
        }
        matchMs = time
        return true
    }

    var canSubmitBaseline: Bool {
        trial == .baseline && matchMs != nil && dispatchMs == nil && result == nil && blocker == nil
    }

    // A transition proves only that the session unlocked. Once we tried
    // posting an event, only the user's answer can identify what happened.
    func resultAtUnlock(pending: Bool) -> TrialResult? {
        if dispatchMs != nil { return nil }
        if trial == .manual { return .observed }
        if pending || matchMs == nil { return .interrupted }
        if trial == .focus && blocker == nil { return .observed }
        return .blocked
    }

    var summary: String {
        let path = trial == strategy ? trial.rawValue : "\(trial.rawValue) (\(strategy.rawValue))"
        return "\(path) — \(result?.rawValue ?? "incomplete")" + (blocker.map { " · \($0)" } ?? "")
    }
}

struct UnlockPlan: Codable {
    var schema = 4
    var rounds: [UnlockRound] = []
    var next: UnlockTrial? = .manual
    var candidate: UnlockTrial?
    var successes = 0
    var finding = "Start with a manual unlock. No typing by immurok in this round."

    var strategy: UnlockTrial? {
        next == .directed || next == .verify ? candidate : next
    }

    static func focusAllowsInput(password: Bool, front: Int32, active: Int32?, owner: Int32?, secure: Bool) -> Bool {
        guard front > 0, active == nil || active == front, owner == nil || owner == front else { return false }
        return !password || (owner == front && secure)
    }

    mutating func skipBaseline(observeFocus: Bool) {
        guard next == .baseline else { return }
        rounds.append(UnlockRound(trial: .baseline, strategy: .baseline))
        finish(.skipped)
        if observeFocus {
            next = .focus
            finding = "Observe lock window activation without entering anything."
        }
    }

    mutating func halt(_ reason: String) {
        guard next != nil, !rounds.isEmpty, rounds.last?.result == nil else { return }
        rounds[rounds.count - 1].blocker = reason
        rounds[rounds.count - 1].result = .blocked
        next = nil
        finding = "\(reason). Testing stopped. Export this report before starting over."
    }

    mutating func finish(_ result: TrialResult) {
        guard let trial = next, rounds.last?.trial == trial, rounds.last?.result == nil else { return }
        rounds[rounds.count - 1].result = result
        if result == .interrupted {
            finding = "Unlocked before the test ran. Repeat this round."
            return
        }
        next = nil
        switch trial {
        case .manual:
            if rounds.last?.desktop?.post == false || rounds.last?.locked?.post == false {
                guard rounds.last?.targetAX == true, let target = rounds.last?.target else {
                    finding = "Global keyboard input unavailable. Could not confirm access to the foreground lock app. No input attempted."
                    return
                }
                finding = "Global keyboard input unavailable. Test one character in \(target) with per-app access. No password or Return."
                next = .scopedMarker
                return
            }
            finding = "Manual reference recorded. The regular unlock test is optional."
            next = .baseline
        case .baseline:
            if result == .automatic {
                finding = "User confirmed regular unlock. The failure was not reproduced."
            } else {
                finding = "No confirmed regular unlock. Compare single markers without Return."
                next = .A
            }
        case .focus:
            finding = "Activation observed. Compare single markers without Return."
            next = .A
        case .scopedMarker:
            finding = result == .dot
                ? "You saw a dot after the targeted test. Password delivery and unlock remain unverified."
                : "No confirmed targeted marker. Check the report for access or focus changes."
        case .directed:
            guard result == .dot else {
                finding = "No confirmed PID-directed marker. No password test."
                return
            }
            finding = "Both marker routes produced a dot. Password verification is optional."
            next = .verify
        case .verify:
            guard result == .automatic else {
                finding = "Verification stopped. No confirmed automatic unlock in the last round."
                return
            }
            successes += 1
            if successes < 3 { next = .verify }
            else { finding = "Three user-confirmed automatic unlocks with strategy \(candidate?.rawValue ?? "?")." }
        case .A, .B, .C, .D, .E:
            if result == .dot {
                guard trial != .D else {
                    finding = "A virtual key produced a dot. No password test with layout-dependent keys."
                    return
                }
                candidate = trial
                next = .directed
                finding = "Marker visible in \(trial.rawValue). Compare PID delivery with the same focus and delay."
                return
            }
            switch trial {
            case .A: next = .B
            case .B: next = .C
            case .C: next = .D
            case .D: next = .E
            default: break
            }
            finding = next == nil ? "No confirmed dot. Check blocked rounds before interpreting results."
                                  : "No confirmed dot. Try the next marker."
        }
    }

    var markdown: String {
        var lines = ["# immurok unlock diagnostics v\(schema)", "", finding, "", "Confirmed candidate unlocks: \(successes)/3"]
        for round in rounds {
            lines += ["", "## \(round.summary)", "", "Additional matches: \(round.extraMatches)", "", "```text"]
            lines += round.events
            lines.append("```")
        }
        return lines.joined(separator: "\n")
    }
}
#endif
