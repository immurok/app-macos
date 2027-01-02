#if UNLOCK_DIAGNOSTICS
import SwiftUI
import Carbon

// Only the explicitly armed baseline can enter the ordinary unlock path.
// A generation binds delayed callbacks to that round, including after Close.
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
    private var observedFront: pid_t?
    private var observedRetryPoint = false
    private var pending: (() -> Void)?
    private var expires = 0.0
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private var elapsed: Double { now - start }
    private var ms: Int { Int(elapsed * 1000) }
    private var index: Int { plan.rounds.count - 1 }
    private(set) var generation: UInt64 = 0
    private(set) var active = false

    func open() {
        stop()
        plan = UnlockPlan()
        markerTarget = nil
        phase = .ready
        status = ""
        active = true
    }

    private func cancelWork() {
        generation &+= 1
        timer?.invalidate()
        timer = nil
        pending = nil
    }

    func stop() {
        cancelWork()
        active = false
        phase = .stopped
    }

    func skipBaseline(observeFocus: Bool = false) {
        guard active, phase == .ready, plan.next == .baseline else { return }
        plan.skipBaseline(observeFocus: observeFocus)
    }

    func arm() {
        guard active, phase == .ready, let trial = plan.next, let strategy = plan.strategy,
              LockProbe.locked != true else { return }
        if trial.isDirected && markerTarget == nil { return }
        let access = UnlockAccess.current
        plan.rounds.append(UnlockRound(trial: trial, strategy: strategy,
                                     events: [LockProbe.environment(access)], desktop: access))
        if let reason = access.blocker(for: trial) {
            halt("Desktop: " + reason)
            return
        }
        phase = .armed
        observedRetryPoint = false
        observedFront = nil
        start = now
        last = ""
        status = ""
        let token = generation
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.tick()
            }
        }
    }

    private func halt(_ reason: String) {
        cancelWork()
        plan.halt(reason)
        status = ""
        phase = .stopped
    }

    private func record(_ value: String) {
        let i = index
        let line = "+\(ms)ms \(value)"
        plan.rounds[i].events.append(line)
    }

    @discardableResult private func sample() -> LockProbe {
        let probe = LockProbe()
        if probe.summary != last { last = probe.summary; record(last) }
        let i = index
        let round = plan.rounds[i]
        if (round.trial == .manual && (round.desktop?.post == false || round.locked?.post == false))
            || round.trial == .scopedMarker,
           let front = probe.front, front.processIdentifier != observedFront {
            observedFront = front.processIdentifier
            if LockProbe.trusted(front) {
                let label = LockProbe.label(front.processIdentifier)
                let grant = LockProbe.targetAccess(front)
                plan.rounds[i].target = label
                plan.rounds[i].targetAX = grant
                record("target=\(label) targetAX=\(grant.map(String.init) ?? "unknown")")
                if round.trial == .manual { markerTarget = grant == true ? front.bundleIdentifier : nil }
            }
        }
        return probe
    }

    private func block(_ reason: String) {
        pending = nil
        record("blocked: " + reason)
        if let failure = UnlockAccess.current.blocker(for: plan.rounds[index].trial) {
            halt("Locked: " + failure)
            return
        }
        let i = index
        plan.rounds[i].blocker = reason
        status = "Skipped. " + reason
    }

    func unlocked(source: String = "notification") {
        guard phase == .locked else { return }
        let i = index
        let time = ms
        plan.rounds[i].unlockMs = time
        if plan.rounds[i].trial == .baseline, plan.rounds[i].matchMs != nil,
           plan.rounds[i].dispatchMs == nil, plan.rounds[i].blocker == nil {
            plan.rounds[i].blocker = "No regular submission before unlock"
        }
        record("unlock observed via " + source)
        let result = plan.rounds[i].resultAtUnlock(pending: pending != nil)
        cancelWork()
        if let result { finish(result) }
        else { phase = .feedback }
    }

    func answer(_ result: TrialResult) {
        guard phase == .feedback else { return }
        finish(result)
    }

    private func finish(_ result: TrialResult) {
        plan.finish(result)
        phase = plan.next == nil ? .stopped : .ready
    }

    private func tick() {
        guard phase == .armed || phase == .locked else { return }
        if AppDelegate.deviceBusyForUnlock {
            halt("Another device operation took priority")
            return
        }
        if elapsed > 90 {
            record("timeout")
            halt("Round timed out")
            return
        }
        let locked = LockProbe.locked
        guard locked == true else {
            if phase == .locked {
                if locked == false { unlocked(source: "session") }
                else { halt("Lock state unavailable") }
            }
            return
        }
        if phase == .armed {
            phase = .locked
            start = now
            let i = index
            let access = UnlockAccess.current
            plan.rounds[i].locked = access
            record("locked AX=\(access.ax) post=\(access.post)")
            if let reason = access.blocker(for: plan.rounds[i].trial) {
                halt("Locked: " + reason)
                return
            }
        }
        if let action = pending {
            if now > expires { block("No stable target before the deadline") }
            else { action() }
        } else {
            let probe = sample()
            // Snapshot the original retry point. Never submit another password.
            if !observedRetryPoint, plan.next == .baseline,
               let sent = plan.rounds.last?.dispatchMs, ms - sent >= 2000 {
                observedRetryPoint = true
                record("still locked at retry check, front=\(LockProbe.label(probe.front?.processIdentifier)), retry suppressed")
            }
        }
    }

    // Return true only for the single ordinary flow explicitly requested by the user.
    func match(_ app: AppDelegate) -> Bool {
        guard active, phase == .armed || phase == .locked else { return false }
        if phase == .armed { tick() }
        guard phase == .locked, LockProbe.locked == true, let round = plan.rounds.last else { return false }
        let i = index
        let time = ms
        guard plan.rounds[i].acceptMatch(at: time) else {
            record("additional fingerprint ignored")
            return false
        }
        let flags = CGEventSource.flagsState(.hidSystemState)
        let modifiers = !flags.intersection([.maskCommand, .maskShift, .maskAlternate]).isEmpty
        record("verified fingerprint ctrl=\(flags.contains(.maskControl)) modifiers=\(modifiers)")
        if let reason = UnlockAccess.current.blocker(for: round.trial) { halt("Locked: " + reason); return false }
        let initial = sample()
        if round.trial == .baseline {
            guard let owner = initial.front, LockProbe.trusted(owner) else {
                block("Unverified foreground")
                return false
            }
            if UserDefaults.standard.bool(forKey: "immurok.autoUnlockSuspended") {
                halt("Automatic unlock is suspended")
                return false
            }
            expires = now + 3
            record("regular unlock started, automatic retry disabled")
            return true
        }
        runMarkerOrVerification(app, round: round, initial: initial)
        return false
    }

    // Ordinary unlock callbacks also pass here when the wizard is closed. Never
    // let an attempt survive opening, closing, or advancing the wizard.
    func checkpoint(_ token: UInt64, _ event: String) -> Bool {
        guard token == generation else { return false }
        guard active else { return true }
        guard phase == .locked, plan.rounds.last?.canSubmitBaseline == true else { return false }
        if AppDelegate.deviceBusyForUnlock || now > expires || LockProbe.locked != true || !BLEManager.shared.isDeviceVerified {
            block("Baseline expired or session changed")
            return false
        }
        record(event)
        return true
    }

    func allowBaseline(_ token: UInt64, conflict: String?) -> Bool {
        guard checkpoint(token, "regular pre-submit checks") else { return false }
        guard active else { return true }
        if let conflict { block(conflict); return false }
        guard UserDefaults.standard.bool(forKey: "immurok.screenUnlockEnabled"),
              !UserDefaults.standard.bool(forKey: "immurok.autoUnlockSuspended") else {
            block("Unlock disabled or suspended")
            return false
        }
        let probe = sample()
        if let reason = probe.rejection(trial: .baseline, activate: true) { block(reason); return false }
        return checkpoint(token, "verified secure focus, legacy event path")
    }

    func dispatched(_ route: String) {
        let i = index
        let time = ms
        plan.rounds[i].dispatchMs = time
        record(route + " attempted; delivery unconfirmed")
    }

    private func runMarkerOrVerification(_ app: AppDelegate, round: UnlockRound, initial: LockProbe) {
        let strategy = round.strategy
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
        let directed = round.trial.isDirected
        expires = now + 1.6
        var readyAt: Double?
        var stablePID: pid_t?
        pending = { [weak self, weak app] in
            guard let self, let app else { return }
            let probe = self.sample()
            if let stablePID, probe.front?.processIdentifier != stablePID {
                self.block("Target changed while waiting")
                return
            }
            if strategy.activate && ![LockProbe.login, LockProbe.saver].contains(probe.front?.bundleIdentifier ?? "") {
                return
            }
            if readyAt == nil {
                stablePID = probe.front?.processIdentifier
                readyAt = self.now + strategy.delay
            }
            guard self.now >= (readyAt ?? 0) else { return }
            self.pending = nil
            if let reason = probe.rejection(trial: round.trial, activate: strategy.activate) {
                self.block(reason)
                return
            }
            guard let pid = probe.front?.processIdentifier, let id = probe.front?.bundleIdentifier,
                  pid == stablePID, self.now <= self.expires, !directed || id == self.markerTarget else {
                self.block("Target changed or deadline passed")
                return
            }
            self.record("Apple signature verified, target=\(LockProbe.label(pid))")
            if let reason = app.postDiagnosticEvent(strategy, pid: pid, trial: round.trial) {
                self.block(reason)
                return
            }
            if !directed { self.markerTarget = id }
            self.dispatched(password ? "PID password + standard Return" : (directed ? "PID marker" : "global marker"))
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
