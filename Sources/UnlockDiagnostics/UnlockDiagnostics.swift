#if UNLOCK_DIAGNOSTICS
import SwiftUI
import Carbon

// Main queue only. A fresh, explicitly armed round is required for every post.
@MainActor
final class UnlockDiagnostics: ObservableObject {
    static let shared = UnlockDiagnostics()
    enum Phase { case ready, armed, locked, feedback, stopped }
    @Published private(set) var phase = Phase.ready
    @Published private(set) var plan = UnlockPlan()
    @Published private(set) var status = ""
    private var timer: Timer?
    private var start = 0.0
    private var last = ""
    private var markerTarget: String?
    private var matched = false
    private var posted = false
    private var pending: (() -> Void)?
    private var expires = 0.0
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private var elapsed: Double { now - start }
    private(set) var active = false

    func open() {
        stop()
        plan = UnlockPlan()
        markerTarget = nil
        phase = .ready
        status = ""
        active = true
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        pending = nil
        active = false
        phase = .stopped
    }

    func arm() {
        guard active, phase == .ready, let trial = plan.next, LockProbe.locked != true else { return }
        var strategy = trial
        if trial == .verify {
            guard let candidate = plan.candidate, markerTarget != nil else { return }
            strategy = candidate
        }
        plan.rounds.append(UnlockRound(trial: trial, strategy: strategy, events: [LockProbe.environment()]))
        phase = .armed
        start = now
        last = ""
        status = ""
        matched = false
        posted = false
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func record(_ value: String) {
        let idx = plan.rounds.count - 1
        plan.rounds[idx].events.append("+\(Int(elapsed * 1000))ms \(value)")
    }

    private func sample() -> LockProbe {
        let probe = LockProbe()
        if probe.summary != last { last = probe.summary; record(last) }
        return probe
    }

    func unlocked() {
        guard phase == .locked else { return }
        record("unlock notification/session transition")
        endRound()
    }

    private func endRound() {
        timer?.invalidate()
        timer = nil
        let interrupted = pending != nil || (!matched && plan.next != .manual)
        pending = nil
        if posted {
            phase = .feedback
        } else if interrupted {
            status = "Unlocked before the test ran. Repeat this round."
            record(status)
            answer(.interrupted)
        } else {
            answer(plan.next == .manual || plan.next == .focus ? .observed : .blocked)
        }
    }

    func answer(_ result: TrialResult) {
        plan.finish(result)
        phase = plan.next == nil ? .stopped : .ready
    }

    private func tick() {
        guard phase == .armed || phase == .locked else { return }
        if elapsed > 90 {
            record("timeout")
            status = "Timed out. Round incomplete."
            timer?.invalidate()
            timer = nil
            pending = nil
            phase = .stopped
            return
        }
        guard LockProbe.locked == true else {
            if phase == .locked {
                if LockProbe.locked == false { unlocked() }
                else if pending != nil {
                    pending = nil
                    record("cancelled: session status unavailable")
                }
            }
            return
        }
        if phase == .armed {
            phase = .locked
            start = now
            record("locked")
        }
        guard phase == .locked else { return }
        if let action = pending {
            if now > expires {
                pending = nil
                record("action expired")
                status = "Skipped. No stable target before the deadline."
            }
            else { action() }
        } else {
            _ = sample()
        }
    }

    func match(_ app: AppDelegate) {
        guard active, phase == .armed || phase == .locked, !matched, plan.next != .manual else { return }
        tick()
        guard phase == .locked, LockProbe.locked == true, let round = plan.rounds.last else { return }
        matched = true
        record("verified fingerprint")
        let strategy = round.strategy
        let initial = sample()
        if strategy.activate && ![LockProbe.login, LockProbe.saver].contains(initial.front?.bundleIdentifier ?? "") {
            for pid in initial.windows.keys {
                guard let target = NSRunningApplication(processIdentifier: pid),
                      target.bundleIdentifier != LockProbe.psso, LockProbe.trusted(target) else { continue }
                target.activate(options: [])
                let ax = AXUIElementCreateApplication(pid)
                let result = AXUIElementSetAttributeValue(ax, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                record("activate \(LockProbe.label(pid)) AX=\(result.rawValue)")
            }
        }
        guard round.trial != .focus else { return }
        let password = round.trial == .verify
        expires = now + 1.6
        var readyAt: Double?
        var stablePID: pid_t?
        pending = { [weak self, weak app] in
            guard let self, let app else { return }
            let probe = self.sample()
            if strategy.activate && ![LockProbe.login, LockProbe.saver].contains(probe.front?.bundleIdentifier ?? "") {
                return
            }
            if readyAt == nil {
                stablePID = probe.front?.processIdentifier
                readyAt = self.now + strategy.delay
            }
            guard self.now >= (readyAt ?? 0) else { return }
            self.pending = nil
            if let reason = probe.rejection(password: password, activate: strategy.activate) {
                self.record("blocked: " + reason)
                self.status = "Skipped. " + reason
                return
            }
            guard let pid = probe.front?.processIdentifier, let id = probe.front?.bundleIdentifier,
                  pid == stablePID, self.now <= self.expires, !password || id == self.markerTarget else {
                self.record("blocked: target changed or deadline passed")
                self.status = "Skipped. Target or access could not be confirmed."
                return
            }
            self.record("Apple signature verified, target=\(LockProbe.label(pid))")
            if let reason = app.postDiagnosticEvent(strategy, pid: pid, verify: password) {
                self.record("stopped: " + reason)
                self.status = "Stopped. " + reason
                return
            }
            self.posted = true
            if !password { self.markerTarget = id }
            self.record(password ? "PID-directed password events posted, standard Return" : "single marker posted, no Return")
        }
        pending?()
    }

    func export(json: Bool) throws {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "immurok-unlock." + (json ? "json" : "md")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try json ? encoder.encode(plan) : Data(plan.markdown.utf8)
        try data.write(to: url, options: .atomic)
    }
}
#endif
