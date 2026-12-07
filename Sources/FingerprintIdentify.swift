import SwiftUI

// MARK: - Identify state (pure, unit-tested)
//
// 「测试指纹」= 识别模式：不发 AUTH_REQUEST（那条路成功只回 1 字节 0x00，不带
// 是哪根手指），而是等设备在空闲时主动推的签名匹配通知 0x21 —— 它带 page_id。
// 固件里 page_id 就是录入时的槽号（FP_SLOT / FP_FINGER_ID 均为恒等映射）。
//
// Identify mode does not open a device gate. While it is active every touch
// side effect (screen unlock, PAM approval, password injection, automation,
// long-press lock) is suppressed; the touch only reports which slot matched.

struct FingerprintIdentifyState: Equatable {
    /// Seconds to wait for the first recognized touch before giving up.
    static let timeout = 30

    private(set) var isActive = false
    /// Most recently identified slot; nil until the first recognized touch.
    private(set) var matchedSlot: Int?
    private(set) var countdown = timeout

    enum MatchResult: Equatable {
        case identified(slot: Int)
        case ignored
    }

    /// Touch actions are suppressed for the whole session, i.e. until the popup
    /// is closed or times out — not just until the first match.
    var suppressesTouchActions: Bool { isActive }

    mutating func start() {
        isActive = true
        matchedSlot = nil
        countdown = Self.timeout
    }

    mutating func stop() {
        isActive = false
        matchedSlot = nil
        countdown = Self.timeout
    }

    mutating func handleMatch(pageId: UInt16) -> MatchResult {
        guard isActive, let slot = Self.slot(forPageId: pageId) else { return .ignored }
        matchedSlot = slot
        return .identified(slot: slot)
    }

    /// Advance the one-second countdown. Returns true when the session should
    /// end: the timeout ran out without a single recognized touch. Once a
    /// finger has been identified there is no timeout — the popup stays until
    /// the user closes it.
    mutating func tick() -> Bool {
        guard isActive, matchedSlot == nil else { return false }
        countdown = max(0, countdown - 1)
        return countdown == 0
    }

    /// Map a 0x21 page_id to an authentication slot. The switch-host finger
    /// (slot 5) never reaches the app — firmware swaps hosts and reboots
    /// first — so anything outside the auth range is ignored defensively.
    static func slot(forPageId pageId: UInt16) -> Int? {
        let slot = Int(pageId)
        return (0..<FingerprintViewModel.authSlotMax).contains(slot) ? slot : nil
    }
}

// MARK: - Identify controller

@MainActor
final class FingerprintIdentifyController: ObservableObject {
    static let shared = FingerprintIdentifyController()

    @Published private(set) var state = FingerprintIdentifyState()
    @Published var isPresented = false

    /// Called on every identified touch (e.g. to highlight the tile and
    /// refresh a stale fingerprint list).
    var onIdentified: ((Int) -> Void)?

    private var timerTask: Task<Void, Never>?

    var isActive: Bool { state.isActive }

    func start() {
        guard !state.isActive else { return }
        state.start()
        isPresented = true
        LogManager.shared.log("FP identify: started")
        startTimer()
    }

    func close() {
        guard state.isActive || isPresented else { return }
        timerTask?.cancel()
        timerTask = nil
        state.stop()
        isPresented = false
        onIdentified = nil
        LogManager.shared.log("FP identify: ended")
    }

    /// Route a verified 0x21 match. Returns true when identify mode consumed
    /// it, in which case the caller must not run any touch action.
    @discardableResult
    func handleMatch(pageId: UInt16) -> Bool {
        guard state.isActive else { return false }
        switch state.handleMatch(pageId: pageId) {
        case .identified(let slot):
            LogManager.shared.log("FP identify: matched slot \(slot)")
            onIdentified?(slot)
        case .ignored:
            LogManager.shared.log("FP identify: ignored match id=\(pageId)")
        }
        return true
    }

    private func startTimer() {
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self = self, !Task.isCancelled, self.state.isActive else { return }
                if self.state.tick() {
                    LogManager.shared.log("FP identify: timed out with no match")
                    self.close()
                    return
                }
            }
        }
    }
}

// MARK: - Identify sheet

struct FingerprintIdentifySheet: View {
    @ObservedObject var controller: FingerprintIdentifyController
    @ObservedObject var viewModel: FingerprintViewModel

    @State private var isRenaming = false
    @State private var renameText = ""
    @FocusState private var renameFocused: Bool

    private var matchedSlot: Int? { controller.state.matchedSlot }

    private var progress: CGFloat {
        CGFloat(controller.state.countdown) / CGFloat(FingerprintIdentifyState.timeout)
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("fingerprint.test".localized)
                .font(.headline)

            ZStack {
                Circle()
                    .stroke(Color.secondary.opacity(0.2), lineWidth: 4)
                    .frame(width: 100, height: 100)

                if matchedSlot == nil {
                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(progress > 0.17 ? Color.accentColor : Color.red,
                                style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .frame(width: 100, height: 100)
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 1), value: controller.state.countdown)
                } else {
                    Circle()
                        .stroke(Color.green, lineWidth: 4)
                        .frame(width: 100, height: 100)
                }

                Image(systemName: matchedSlot == nil ? "touchid" : "checkmark")
                    .font(.system(size: 40))
                    .foregroundColor(matchedSlot == nil ? .accentColor : .green)
                    .animation(.easeInOut(duration: 0.3), value: matchedSlot)
            }

            if let slot = matchedSlot {
                matchedSection(slot: slot)
            } else {
                waitingSection
            }
        }
        .padding(28)
        .frame(width: 320)
        .frame(minHeight: 340)
        .interactiveDismissDisabled()
        .onChange(of: matchedSlot) { _ in
            // A new touch replaces whatever was being renamed.
            isRenaming = false
        }
        .onDisappear {
            // Sheet closed for any external reason (window closed, etc.) —
            // make sure touch actions come back.
            controller.close()
        }
    }

    // MARK: Waiting

    private var waitingSection: some View {
        VStack(spacing: 12) {
            Text("fingerprint.identify.prompt".localized)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if viewModel.hasSwitchFinger {
                Text("fingerprint.identify.switch.note".localized)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button("alert.cancel".localized) {
                controller.close()
            }
            .keyboardShortcut(.cancelAction)
        }
    }

    // MARK: Matched

    @ViewBuilder
    private func matchedSection(slot: Int) -> some View {
        let hasCustomName = viewModel.hasCustomFingerprintName(for: slot)

        VStack(spacing: 10) {
            Text(matchText(slot: slot, hasCustomName: hasCustomName))
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if isRenaming {
                TextField("", text: $renameText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                    .focused($renameFocused)
                    .onSubmit { commitRename(slot: slot) }
                    .onExitCommand { isRenaming = false }
                    .onAppear { renameFocused = true }
            } else if !hasCustomName {
                Text("fingerprint.identify.unnamed.hint".localized)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("fingerprint.identify.again".localized)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 12) {
                if isRenaming {
                    Button("alert.cancel".localized) { isRenaming = false }
                    Button("common.save".localized) { commitRename(slot: slot) }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("fingerprint.identify.rename".localized) {
                        renameText = viewModel.fingerprintName(for: slot)
                        isRenaming = true
                    }
                    Button("fingerprint.identify.done".localized) {
                        controller.close()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private func matchText(slot: Int, hasCustomName: Bool) -> String {
        if hasCustomName {
            return "fingerprint.identify.matched.named".localized(viewModel.fingerprintName(for: slot), slot + 1)
        }
        return "fingerprint.identify.matched".localized(viewModel.fingerprintName(for: slot))
    }

    private func commitRename(slot: Int) {
        let trimmed = renameText.trimmingCharacters(in: .whitespaces)
        viewModel.setFingerprintName(trimmed, for: slot)
        isRenaming = false
    }
}
