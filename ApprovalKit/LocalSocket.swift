import Darwin
import Foundation

public enum LocalSocket {
    public static let home: String? = {
        var account = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var storage = [CChar](repeating: 0, count: 32768)
        return storage.withUnsafeMutableBufferPointer { buffer -> String? in
            guard getpwuid_r(getuid(), &account, buffer.baseAddress!, buffer.count, &result) == 0,
                  result != nil, let dir = account.pw_dir, let path = String(validatingUTF8: dir),
                  path.hasPrefix("/") else { return nil }
            return path
        }
    }()

    public static func path(_ name: String) -> String {
        home.map { "\($0)/.immurok/\(name)" } ?? ""
    }

    public static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw ApprovalWire.Failure.invalid
        }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return address
    }

    /// Read only the discriminator so the next reader owns the payload.
    public static func prefix(_ fd: Int32, initial: [UInt8], choices: [String]) throws -> [UInt8] {
        var bytes = initial
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !choices.contains(where: { bytes.starts(with: $0.utf8) }) {
            guard choices.contains(where: { $0.utf8.starts(with: bytes) }) else { throw ApprovalWire.Failure.invalid }
            let left = deadline - ProcessInfo.processInfo.systemUptime
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            var byte: UInt8 = 0
            guard left > 0, poll(&event, 1, Int32(left * 1000)) > 0,
                  recv(fd, &byte, 1, MSG_DONTWAIT) == 1 else { throw ApprovalWire.Failure.disconnected }
            bytes.append(byte)
        }
        return bytes
    }
}
