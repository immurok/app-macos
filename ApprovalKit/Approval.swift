import Foundation
import Darwin

public struct AgentApprovalBody: Codable {
    public struct Input: Codable {
        public let title: String
        public let content: String
        public init(title: String, content: String) {
            self.title = title
            self.content = content
        }
    }

    public let id: UUID
    public let agent: Bool
    public let argv: [String]
    public let cwd: String
    public let allowSudo: Bool
    public let references: [String: String]
    public let inputs: [Input]

    public init(agent: Bool, argv: [String], allowSudo: Bool, references: [String: String], inputs: [Input]) {
        id = UUID()
        self.agent = agent
        self.argv = argv
        cwd = FileManager.default.currentDirectoryPath
        self.allowSudo = allowSudo
        self.references = references
        self.inputs = inputs
    }

    public var command: String {
        argv.map { arg in
            if !arg.isEmpty && arg.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "/_.:-@".contains($0)) }) {
                return arg
            }
            return String(reflecting: arg)
        }.joined(separator: " ")
    }

    public var directSudo: Bool { agent && argv.first == "/usr/bin/sudo" }
    public var requestsSSH: Bool {
        guard agent, let path = argv.first else { return false }
        let tool = (path as NSString).lastPathComponent
        if tool == "git" { return argv.dropFirst().contains { ["pull","push","fetch","clone","ls-remote","submodule"].contains($0) } }
        return ["ssh","scp","rsync","sftp"].contains(tool)
    }
    public var valid: Bool {
        guard !argv.isEmpty, !argv.contains(where: { $0.utf8.contains(0) }),
              agent ? argv[0].hasPrefix("/") : (!allowSudo && !references.isEmpty),
              inputs.count <= 6, references.count <= 128 else { return false }
        return references.values.allSatisfy(Self.validReference)
    }

    public static func validReference(_ value: String) -> Bool {
        guard let prefix = ["imk://api/", "imk://otp/", "imk://ssh/"].first(where: { value.hasPrefix($0) }) else { return false }
        let name = value.dropFirst(prefix.count)
        return !name.isEmpty && name.utf8.count <= 255 && !name.contains(":")
            && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            && name.trimmingCharacters(in: .whitespacesAndNewlines) == name
    }
}

/// One request and one response per control connection. After the response
/// the connection remains idle until the wrapper exits.
public enum ApprovalWire {
    public static let prefix = Array("AGENT_APPROVE2:".utf8)
    public static let limit = 65536
    public enum Failure: Error { case invalid, disconnected, tooLarge }

    public static func sendBytes(_ bytes: [UInt8], to fd: Int32) throws {
        guard bytes.count <= limit else { throw Failure.tooLarge }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        var offset = 0
        while offset < bytes.count {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard remaining > 0 else { throw Failure.disconnected }
            let ready = poll(&event, 1, Int32(remaining * 1000))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { throw Failure.disconnected }
            let n = bytes[offset...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard n > 0 else { throw Failure.disconnected }
            offset += n
        }
    }

    public static func receive(_ fd: Int32, initial: [UInt8] = [], timeout: Int = 5, terminator: UInt8 = 0) throws -> Data {
        var bytes = initial
        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeout)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            guard bytes.count <= limit else { throw Failure.tooLarge }
            if let end = bytes.firstIndex(of: terminator) {
                guard end == bytes.count - 1 else { throw Failure.invalid }
                return Data(bytes[..<end])
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard remaining > 0, poll(&event, 1, Int32(remaining * 1000)) > 0 else { throw Failure.disconnected }
            let n = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
            guard n > 0 else { throw Failure.disconnected }
            bytes.append(contentsOf: buffer.prefix(n))
        }
    }

    public static func idle(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) < 0 && errno == EAGAIN
    }
}
