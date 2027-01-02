import ApprovalKit
import Foundation

enum AgentApproval {
    static func request(_ body: AgentApprovalBody) throws -> (fd: Int32, sshSocket: String?) {
        guard !userHomeDirectory.isEmpty, body.valid else { throw ApprovalWire.Failure.invalid }
        let bytes = ApprovalWire.prefix + (try JSONEncoder().encode(body)) + [0]
        guard bytes.count <= ApprovalWire.limit else { throw ApprovalWire.Failure.tooLarge }
        let fd = try CLIClient.connectSocket("\(userHomeDirectory)/.immurok/pam.sock")
        do {
            let peer = try verifyPeer(fd: fd, requirement: immurokAppRequirement)
            guard ApprovalWire.idle(fd) else { throw ApprovalWire.Failure.invalid }
            try ApprovalWire.sendBytes(bytes, to: fd)
            let data = try ApprovalWire.receive(fd, timeout: 45)
            guard try verifyPeer(fd: fd, requirement: immurokAppRequirement) == peer,
                  let reply = String(data: data, encoding: .utf8),
                  reply.hasPrefix(body.id.uuidString + ":") else { throw ApprovalWire.Failure.invalid }
            switch reply.dropFirst(body.id.uuidString.count + 1) {
            case "OK": return (fd, nil)
            case "OK:IMMUROK": return (fd, LocalSocket.path("agent.sock"))
            case let value where value.hasPrefix("OK:EXTERNAL:"):
                let path = String(value.dropFirst("OK:EXTERNAL:".count))
                _ = try LocalSocket.address(path)
                return (fd, path)
            case "TIMEOUT": throw AgentInput.Refusal(message: "approval timed out", exitCode: 77)
            case "NOT_READY": throw CLIError.serverError("device not ready, retry after reconnection")
            case "REJECT": throw AgentInput.Refusal(message: "request denied or expired", exitCode: 77)
            case "BUSY": throw CLIError.serverError("device busy")
            case "NOT_CONNECTED": throw CLIError.serverError("device disconnected. Touch it to wake it, then retry")
            case "NOT_VERIFIED": throw CLIError.serverError("device not verified")
            default: throw ApprovalWire.Failure.invalid
            }
        } catch {
            close(fd)
            throw error
        }
    }
}
