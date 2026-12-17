import Foundation

/// Lightweight status payload returned by `STATUS` on the local CLI Unix socket.
public struct ImmurokStatusSnapshot: Codable, Equatable {
    public var deviceConnected: Bool
    public var deviceVerified: Bool
    public var pendingGateKind: String?
    public var pendingGateTitle: String?

    public init(
        deviceConnected: Bool,
        deviceVerified: Bool,
        pendingGateKind: String? = nil,
        pendingGateTitle: String? = nil
    ) {
        self.deviceConnected = deviceConnected
        self.deviceVerified = deviceVerified
        self.pendingGateKind = pendingGateKind
        self.pendingGateTitle = pendingGateTitle
    }
}

/// Read-only metadata projection of `AutomationItem` returned by `AUTOMATION:LIST`.
/// Intentionally carries `hasPassword` only — never password bytes or Keychain secrets.
public struct AutomationListEntry: Codable, Equatable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var builtinKey: String?
    public var targetKind: TargetKind
    public var bundleIDs: [String]
    public var signing: SigningRequirement
    public var extensionOrigin: String?
    public var urlFragment: String?
    public var fieldAXIdentifier: String?
    public var submitStrategy: SubmitStrategy
    public var hasPassword: Bool

    public init(item: AutomationItem, hasPassword: Bool) {
        self.id = item.id
        self.name = item.name
        self.enabled = item.enabled
        self.builtinKey = item.builtinKey
        self.targetKind = item.targetKind
        self.bundleIDs = item.bundleIDs
        self.signing = item.signing
        self.extensionOrigin = item.extensionOrigin
        self.urlFragment = item.urlFragment
        self.fieldAXIdentifier = item.fieldAXIdentifier
        self.submitStrategy = item.submitStrategy
        self.hasPassword = hasPassword
    }
}

public struct AutomationListResponse: Codable, Equatable {
    public var items: [AutomationListEntry]

    public init(items: [AutomationListEntry]) {
        self.items = items
    }
}

public enum AutomationIPCCommand: Equatable {
    case status
    case list
    case upsert(Data)
    case setSecret(id: UUID, secretData: Data)
    case toggle(id: UUID, enabled: Bool)
    case delete(id: UUID)

    public static func parse(_ request: String) -> Result<AutomationIPCCommand, AutomationIPCError>? {
        if request == "STATUS" {
            return .success(.status)
        }
        guard request.hasPrefix("AUTOMATION:") else {
            return nil
        }
        let body = String(request.dropFirst("AUTOMATION:".count))
        let parts = body.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard let sub = parts.first else {
            return .failure(.invalidFormat)
        }
        switch sub {
        case "LIST":
            return parts.count == 1 ? .success(.list) : .failure(.invalidFormat)
        case "UPSERT":
            guard parts.count == 2, let raw = Data(base64Encoded: String(parts[1])), !raw.isEmpty else {
                return .failure(.invalidFormat)
            }
            return .success(.upsert(raw))
        case "SET_SECRET":
            guard parts.count == 3,
                  let uuid = UUID(uuidString: String(parts[1])),
                  let secretData = Data(base64Encoded: String(parts[2])),
                  !secretData.isEmpty else {
                return .failure(.invalidFormat)
            }
            return .success(.setSecret(id: uuid, secretData: secretData))
        case "TOGGLE":
            guard parts.count == 3,
                  let uuid = UUID(uuidString: String(parts[1])),
                  parts[2] == "0" || parts[2] == "1" else {
                return .failure(.invalidFormat)
            }
            return .success(.toggle(id: uuid, enabled: parts[2] == "1"))
        case "DELETE":
            guard parts.count == 2, let uuid = UUID(uuidString: String(parts[1])) else {
                return .failure(.invalidFormat)
            }
            return .success(.delete(id: uuid))
        default:
            return .failure(.unknownCommand)
        }
    }
}

public enum AutomationIPCError: String, Error, Equatable {
    case invalidFormat = "ERROR:INVALID_FORMAT"
    case invalidItem = "ERROR:INVALID_ITEM"
    case notFound = "ERROR:NOT_FOUND"
    case forbiddenBuiltin = "ERROR:FORBIDDEN_BUILTIN"
    case loginPasswordProtected = "ERROR:LOGIN_PASSWORD_PROTECTED"
    case passwordRequired = "ERROR:PASSWORD_REQUIRED"
    case unknownCommand = "ERROR:UNKNOWN_COMMAND"
}

public enum AutomationIPCValidator {
    /// Rejects malformed identities and keeps login-password built-ins guarded behind
    /// the verified login-password setup flow.
    public static func validateUpsert(_ item: AutomationItem) -> Result<AutomationItem, AutomationIPCError> {
        guard !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, item.isValid else {
            return .failure(.invalidItem)
        }
        return .success(item)
    }

    public static func canSetSecret(for item: AutomationItem) -> Bool {
        !item.usesLoginPassword
    }

    /// Redacts secret-bearing IPC frames before logging to system logs.
    public static func redactedLogLine(for request: String) -> String {
        if request.hasPrefix("AUTOMATION:SET_SECRET:") {
            let parts = request.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
            let idPart = parts.count >= 3 ? String(parts[2]) : "?"
            return "AUTOMATION:SET_SECRET:\(idPart):<redacted>"
        }
        if request.hasPrefix("AUTOMATION:UPSERT:") {
            return "AUTOMATION:UPSERT:<b64>"
        }
        return request
    }
}
