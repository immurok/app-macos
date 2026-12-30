import Foundation

/// Stable, window-local accessibility attributes. Never store field values or screen coordinates.
public struct ButtonTarget: Codable, Equatable {
    public let role: String
    public let identifier: String?
    public let label: String?

    public init(role: String, identifier: String?, label: String?) {
        self.role = role
        self.identifier = identifier
        self.label = label
    }

    public var isValid: Bool {
        !role.isEmpty && [identifier, label].compactMap { $0 }.contains {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}
