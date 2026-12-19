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
        case .manual: return "Lock with ⌃⌘Q. Wait five seconds, then unlock by typing your password. Do not touch the reader."
        case .focus: return "Lock with ⌃⌘Q. With the display awake, touch the reader once. We’ll try to activate the lock window without typing. Wait five seconds, then unlock manually."
        case .verify: return "This round uses your saved Mac password once, only after a verified fingerprint and secure focus checks. Lock with ⌃⌘Q. With the password field empty, touch once. Wait ten seconds. If still locked, clear the field before unlocking manually."
        default: return "Lock with ⌃⌘Q. With the display awake and the password field empty, touch the reader once. Look for one dot. We won’t press Return. Wait five seconds, clear the field, then unlock manually."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Screen unlock diagnostics", systemImage: "lock.display").font(.title2.bold())
                Spacer()
                Button("Close") { session.stop(); dismiss() }
            }
            Text("Normal fingerprint unlock pauses during the wizard. No keystrokes, field contents or screenshots are recorded. Reports stay on this Mac until you share them.")
                .foregroundStyle(.secondary)
            Divider()
            if session.phase != .stopped, let trial {
                Text("Round \(session.plan.rounds.count + (session.phase == .ready ? 1 : 0)) · \(trial.rawValue)".uppercased())
                    .font(.caption.bold()).foregroundStyle(Color.accentColor)
                Text(instruction).fixedSize(horizontal: false, vertical: true)
                if session.phase == .ready {
                    Button(trial == .verify ? "Allow one password test" : "Start round") { session.arm() }
                        .buttonStyle(.borderedProminent)
                } else if session.phase == .feedback {
                    if trial == .verify {
                        Text("Did the fingerprint unlock your Mac without any other action or Apple Watch?")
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
                    Text("Waiting for lock and unlock · 90 second limit").foregroundStyle(.secondary)
                }
            } else {
                Text("Session ended").font(.headline)
                Button("Start over") { session.open() }
            }
            if !session.status.isEmpty { Text(session.status).foregroundStyle(.orange) }
            Divider()
            Text(session.plan.finding).font(.headline)
            ScrollView {
                Text(session.plan.markdown).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if session.phase != .stopped { Button("Stop") { session.stop() } }
                Spacer()
                Button("Export Markdown…") { save(false) }
                Button("Export JSON…") { save(true) }
            }
        }
        .padding(24)
        .frame(width: 570, height: 560)
        .onAppear { session.open() }
        .onDisappear { session.stop() }
        .alert("Unable to save report", isPresented: $exportError) { Button("OK") {} }
    }

    private func save(_ json: Bool) {
        do { try session.export(json: json) } catch { exportError = true }
    }
}
#endif
