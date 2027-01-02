import Foundation

/// Used only on the BLE queue. Candidates have already been filtered by
/// the immurok service UUID. A display name is never an identity.
struct DeviceReconnectPolicy {
    private static let delays: [TimeInterval] = [1, 5, 10, 30]
    private var misses = 0
    private var attempted = Set<UUID>()
    private var retryAfter: [UUID: TimeInterval] = [:]

    mutating func restart() {
        // A wake or user refresh should look immediately for a new device,
        // but must not repeatedly challenge a rejected one.
        misses = 0
        attempted.removeAll()
    }

    mutating func next(in devices: [UUID], preferred: UUID?, now: TimeInterval) -> UUID? {
        retryAfter = retryAfter.filter { $0.value > now }
        let available = devices.filter { retryAfter[$0] == nil && !attempted.contains($0) }
        if let preferred, available.contains(preferred) { return preferred }
        return available.first
    }

    mutating func failed(_ id: UUID, identityMismatch: Bool, now: TimeInterval) {
        // Two slow failures must not take turns indefinitely, even when
        // each attempt takes longer than the first retry interval.
        attempted.insert(id)
        if identityMismatch { retryAfter[id] = now + 60 }
    }

    mutating func nextDelay(in devices: [UUID], now: TimeInterval) -> TimeInterval {
        attempted.removeAll()
        let delay = Self.delays[misses]
        misses = min(misses + 1, Self.delays.count - 1)
        let earliest = devices.compactMap { retryAfter[$0] }.filter { $0 > now }.min()
        return earliest.map { min(delay, $0 - now) } ?? delay
    }

    enum Decision: Equatable {
        case verified, setup, reject, retry
    }

    /// A reset device can still be bound through the existing confirmation
    /// flow. A failed challenge must never be interpreted as a new pairing.
    static func decision(response: Data?, soleCandidate: @autoclosure () -> Bool,
                         verify: (Data) -> Bool) -> Decision {
        let opcode = ImmurokCommand.challenge.rawValue
        guard let response, response.first == opcode else { return .retry }
        if response.count == 9 {
            return verify(Data(response.dropFirst())) ? .verified : .reject
        }
        // Current firmware rejects commands in an unpaired slot with F2.
        // Older revisions report FF from the challenge handler itself.
        if response == Data([opcode, 0xF2]) || response == Data([opcode, 0xFF]) {
            return soleCandidate() ? .setup : .reject
        }
        return .retry
    }

    static func displayName(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "immurok" }
        return name
    }
}
