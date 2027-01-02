import ApprovalKit
import Foundation

/// A process and when it started, so that a reused pid is not taken for it.
struct ProcessIdentity {
    let pid: pid_t
    private let started: timeval

    init?(pid: pid_t) {
        guard let info = AuthCallerClassifier.processInfo(pid) else { return nil }
        self.pid = pid
        started = info.kp_proc.p_un.__p_starttime
    }
    init?(peerOf socket: Int32) {
        guard let pid = AuthCallerClassifier.peerPid(of: socket) else { return nil }
        self.init(pid: pid)
    }

    func matches(_ other: ProcessIdentity?) -> Bool {
        guard let other else { return false }
        return pid == other.pid && started.tv_sec == other.started.tv_sec && started.tv_usec == other.started.tv_usec
    }

    var alive: Bool { matches(ProcessIdentity(pid: pid)) }

    func childLeading(to peer: ProcessIdentity) -> ProcessIdentity? {
        guard alive, peer.alive else { return nil }
        var node = peer
        for _ in 0..<64 {
            guard let parent = AuthCallerClassifier.parentPid(of: node.pid), parent > 1 else { break }
            if parent == pid { return node.alive && alive ? node : nil }
            guard let next = ProcessIdentity(pid: parent) else { break }
            node = next
        }
        return nil
    }

    var path: String? { AuthCallerClassifier.procPath(pid: pid) }

    struct ExecutableIdentity: Equatable {
        let path: String
        let device: dev_t
        let inode: ino_t
        let seconds: Int
        let nanos: Int
    }

    var executableIdentity: ExecutableIdentity? {
        var info = stat()
        guard alive, let path, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              access(path, X_OK) == 0, self.path == path, alive else { return nil }
        return ExecutableIdentity(path: path, device: info.st_dev, inode: info.st_ino,
                                  seconds: info.st_ctimespec.tv_sec, nanos: info.st_ctimespec.tv_nsec)
    }

    static func isGitPath(_ path: String) -> Bool {
        if ["/usr/bin/git", "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git"].contains(path) { return true }
        return path.range(of: #"^/(opt/homebrew|usr/local)/Cellar/git/[0-9]+(\.[0-9]+)+(_[0-9]+)?/(bin|libexec/git-core)/git\z"#,
                          options: .regularExpression) != nil
    }

    var signingRoot: ProcessIdentity {
        var node = self
        var root = self
        for _ in 0..<16 {
            guard let parent = AuthCallerClassifier.parentPid(of: node.pid),
                  parent > 1, let next = ProcessIdentity(pid: parent), let path = next.path else { break }
            if Self.isGitPath(path), next.executableIdentity?.path == path {
                root = next
            } else if !["git-lfs","git-remote-https","git-submodule","git-submodule--helper"].contains((path as NSString).lastPathComponent) {
                break
            }
            node = next
        }
        return root
    }
}

enum AuthCallerClassifier {
    /// Command line of the program that asks. ps can read those of root, like sudo, we cannot.
    static func commandLine(socketFD: Int32) -> String? {
        guard let pid = peerPid(of: socketFD) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-ww", "-o", "command=", "-p", String(pid)]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        return process.terminationStatus == 0 && !text.isEmpty ? text : nil
    }

    // MARK: - Process introspection

    /// nil as well when another process has used the connection since it was accepted: the
    /// kernel names the last one, so a shared socket could pose as part of an approved command.
    static func peerPid(of socket: Int32) -> pid_t? {
        guard let pid = lastPeerPid(of: socket) else { return nil }
        acceptedPeersLock.lock(); defer { acceptedPeersLock.unlock() }
        guard let (accepted, token) = acceptedPeers[socket], accepted.pid == pid, accepted.alive,
              (try? peerAuditToken(fd: socket)) == token else { return nil }
        return pid
    }

    private static let acceptedPeersLock = NSLock()
    private static var acceptedPeers: [Int32: (ProcessIdentity, Data)] = [:]

    /// Call right after accept(), and `forgetPeer` before close().
    static func rememberPeer(of socket: Int32) {
        let pid = lastPeerPid(of: socket)
        acceptedPeersLock.lock(); defer { acceptedPeersLock.unlock() }
        if let pid, let identity = ProcessIdentity(pid: pid), let token = try? peerAuditToken(fd: socket) {
            acceptedPeers[socket] = (identity, token)
        } else {
            acceptedPeers[socket] = nil
        }
    }

    static func forgetPeer(of socket: Int32) {
        acceptedPeersLock.lock(); defer { acceptedPeersLock.unlock() }
        acceptedPeers[socket] = nil
    }

    private static func lastPeerPid(of socket: Int32) -> pid_t? {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        if getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) != 0 {
            return nil
        }
        return pid
    }

    static func procPath(pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        if n <= 0 { return nil }
        return String(cString: buf)
    }

    static func parentPid(of pid: pid_t) -> pid_t? {
        processInfo(pid)?.kp_eproc.e_ppid
    }

    static func processInfo(_ pid: pid_t) -> kinfo_proc? {
        var info = kinfo_proc()
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var size = MemoryLayout<kinfo_proc>.stride
        let result = mib.withUnsafeMutableBufferPointer { buf -> Int32 in
            sysctl(buf.baseAddress, UInt32(buf.count), &info, &size, nil, 0)
        }
        if result != 0 || size == 0 { return nil }
        return info
    }
}
