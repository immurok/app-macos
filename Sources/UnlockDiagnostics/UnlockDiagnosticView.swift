#if UNLOCK_DIAGNOSTICS
import SwiftUI

@MainActor
struct UnlockDiagnosticView: View {
    @ObservedObject private var session = UnlockDiagnostics.shared
    @Environment(\.dismiss) private var dismiss
    @State private var exportError = false

    private var trial: UnlockTrial? { session.plan.next }
    private var instruction: String {
        switch trial {
        case .manual:
            return "Press ⌃⌘Q. Wait five seconds, then unlock by typing your password. Do not touch the reader."
        case .focus:
            return "Press ⌃⌘Q and touch once. We’ll try activating the lock window without typing. Wait five seconds, then unlock manually."
        case .baseline, .verify:
            return "One saved password attempt, no automatic retry. Skip if your account may lock out. Press ⌃⌘Q, keep the display awake and the field empty, then touch once. Wait ten seconds. If still locked, clear the field and unlock manually."
        default:
            return "Press ⌃⌘Q. With the display awake and the password field empty, touch once. Look for one dot. We won’t press Return. Wait five seconds, clear the field, then unlock manually."
        }
    }

    private var startTitle: String {
        switch trial {
        case .scopedMarker: return "Allow one targeted test character"
        case .baseline: return "Allow one password attempt"
        case .verify: return "Allow one candidate password attempt"
        default: return "Check access and start"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Screen unlock diagnostics", systemImage: "lock.display").font(.title2.bold())
                Spacer()
                Button("Close") { session.stop(); dismiss() }
            }
            Text("Normal unlock pauses while testing. Avoid Touch ID and Apple Watch. The report stays on this Mac and excludes passwords, typed text and screenshots.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            if session.phase != .stopped, let trial {
                Text("Round \(session.plan.rounds.count + (session.phase == .ready ? 1 : 0)) · \(trial.rawValue)".uppercased())
                    .font(.caption.bold()).foregroundStyle(Color.accentColor)
                if session.phase == .feedback {
                    if trial.usesPassword {
                        Text("Did the fingerprint alone unlock your Mac?")
                        HStack {
                            Button("Yes, fingerprint only") { session.answer(.automatic) }
                            Button("No, manual unlock") { session.answer(.manual) }
                            Button("Unsure") { session.answer(.uncertain) }
                        }
                    } else {
                        Text("What happened before you typed?")
                        HStack {
                            Button("One dot") { session.answer(.dot) }
                            Button("No dot") { session.answer(.noDot) }
                            Button("Field disappeared") { session.answer(.disappeared) }
                            Button("Unsure") { session.answer(.uncertain) }
                        }
                    }
                } else {
                    Text(instruction).fixedSize(horizontal: false, vertical: true)
                    if session.phase == .ready {
                        HStack {
                            Button(startTitle) { session.arm() }.buttonStyle(.borderedProminent)
                            if trial == .baseline {
                                Button("Observe focus only") { session.skipBaseline(observeFocus: true) }
                                Button("Skip to markers") { session.skipBaseline() }
                            }
                        }
                    } else {
                        Text("Waiting for lock and unlock · 90 second limit").foregroundStyle(.secondary)
                    }
                }
            } else {
                Button("Start over") { session.open() }
            }
            if !session.status.isEmpty { Text(session.status).foregroundStyle(.orange) }
            Divider()
            Text(session.plan.finding).font(.headline).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                if session.phase != .locked {
                    Text(session.plan.markdown).font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack {
                if session.phase != .stopped { Button("Stop") { session.stop() } }
                Spacer()
                Button("Export Markdown…") { save(false) }
                Button("Export JSON…") { save(true) }
            }
        }
        .padding(24)
        .frame(width: 590, height: 570)
        .onAppear { session.open() }
        .onDisappear { session.stop() }
        .alert("Unable to save report", isPresented: $exportError) { Button("OK") {} }
    }

    private func save(_ json: Bool) {
        do { try session.export(json: json) } catch { exportError = true }
    }
}
#endif
