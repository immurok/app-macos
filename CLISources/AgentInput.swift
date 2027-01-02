import ApprovalKit
import Foundation

/// Standard input, script files and variables of a command run with `imk run --agent`. Captured
/// before the approval, so the user approves what will really run.
struct AgentInput {
    struct Refusal: Error {
        let message: String
        let exitCode: Int32
    }

    static let exitNotShowable: Int32 = 65  // EX_DATAERR
    static let exitPipedStdin: Int32 = 66   // EX_NOINPUT
    private static let maxBytes = 64 * 1024
    private static let maxInputs = 6

    /// Bytes to hand to the command; nil = it inherits our standard input.
    private var stdinBytes: [UInt8]?
    private var scripts: [(path: String, bytes: [UInt8], identity: String)] = []
    private struct Executable: Equatable {
        let target: String
        let file: String
        let entry: String
        let link: String?

        init?(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, let ptr = realpath(path, nil) else { return nil }
            defer { free(ptr) }
            guard let resolved = String(validatingUTF8: ptr), let id = identity(resolved) else { return nil }
            target = resolved
            file = id
            entry = fingerprint(info)
            if info.st_mode & S_IFMT == S_IFLNK {
                guard let value = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return nil }
                link = value
            } else { link = nil }
        }
    }
    private var executableID: Executable?
    private(set) var isolated = false

    private static let path = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"

    static func resolve(_ name: String) throws -> String {
        let candidates = name.contains("/") ? [name] : path.split(separator: ":").map { String($0) + "/" + name }
        for candidate in candidates {
            if let ptr = realpath(candidate, nil) {
                defer { free(ptr) }
                guard let full = String(validatingUTF8: ptr), access(full, X_OK) == 0, identity(full) != nil else { continue }
                if candidate.hasPrefix("/") { return candidate }
                return FileManager.default.currentDirectoryPath + "/" + candidate
            }
        }
        throw CLIError.serverError("Executable not found in agent search path")
    }

    static func reserved(_ key: String) -> Bool {
        let key = key.uppercased()
        return ["EDITOR", "VISUAL", "FCEDIT", "PAGER", "MANPAGER", "LESS", "LESSOPEN", "LESSCLOSE",
                "BROWSER", "SHELL", "CARGO_HOME", "RUSTC", "RUSTC_WRAPPER", "RUSTC_WORKSPACE_WRAPPER",
                "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE", "REQUESTS_CA_BUNDLE", "HTTP_PROXY",
                "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "SSH_ASKPASS", "SUDO_ASKPASS", "XDG_CONFIG_HOME",
                "JDK_JAVA_OPTIONS", "_JAVA_OPTIONS", "CLASSPATH", "CDPATH", "INPUTRC",
                "PATH", "HOME", "SSH_AUTH_SOCK", "TMPDIR", "BASH_ENV", "ENV", "ZDOTDIR", "SHELLOPTS", "BASHOPTS", "PS4", "PROMPT_COMMAND"].contains(key)
            || ["NPM_CONFIG_", "LESSKEY", "DYLD_", "LD_", "GIT_", "PYTHON", "PERL", "NODE_", "RUBY", "BASH_FUNC_", "JAVA_TOOL_OPTIONS"].contains(where: key.hasPrefix)
    }

    static func cleanEnvironment(_ input: [String: String]) -> [String: String] {
        let keep = ["USER","LOGNAME","LANG","LC_ALL","LC_CTYPE","TERM","COLORTERM","TERM_PROGRAM","TZ"]
        var env = input.filter { keep.contains($0.key) || ($0.value.hasPrefix("imk://") && !reserved($0.key)) }
        env["PATH"] = path
        env["HOME"] = userHomeDirectory
        var temp = [CChar](repeating: 0, count: Int(PATH_MAX))
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, &temp, temp.count)
        if size > 1, size <= temp.count, temp[0] == 47 { env["TMPDIR"] = String(cString: temp) }
        return env
    }

    private static func identity(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return fingerprint(info)
    }

    private static func fingerprint(_ info: stat) -> String {
        return "\(info.st_dev)-\(info.st_ino)-\(info.st_size)-\(info.st_ctimespec.tv_sec)-\(info.st_ctimespec.tv_nsec)"
    }
    private(set) var shown: [AgentApprovalBody.Input] = []

    static func capture(arguments: [String], envFiles: [(path: String, pairs: [(key: String, value: String)])],
                        environment: [String: String]) throws -> AgentInput {
        var input = AgentInput()

        input.executableID = arguments.first.flatMap(Executable.init)
        if let path = arguments.first, path.hasPrefix("/") {
            guard let executable = input.executableID else { throw Refusal(message: "executable unavailable", exitCode: 65) }
            // Compare display paths only. Folding ".." across a symlink can
            // change the executable, and spawn must retain the original entry.
            let displayPath = "/" + path.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
            if executable.target != displayPath {
                input.shown.append(.init(title: "realpath", content: executable.target))
            }
        }
        // Descriptors above 2 are not passed on (see `spawn`).
        if let argument = arguments.first(where: {
            $0.hasPrefix("/dev/fd/") && !["/dev/fd/0", "/dev/fd/1", "/dev/fd/2"].contains($0)
        }) {
            throw Refusal(message: "\(argument) (process substitution) cannot be shown for approval; use a file",
                          exitCode: exitPipedStdin)
        }

        for file in envFiles {
            input.shown.append(.init(title: "env file \(file.path)",
                                     content: file.pairs.map { describe($0.key, $0.value) }.joined(separator: "\n")))
        }

        var info = stat()
        if fstat(STDIN_FILENO, &info) != 0 {
            // Closed: occupy descriptor 0, or the next socket we open becomes the command's stdin.
            guard open("/dev/null", O_RDONLY) == STDIN_FILENO else {
                throw Refusal(message: "standard input is closed", exitCode: exitNotShowable)
            }
            _ = fstat(STDIN_FILENO, &info)
        }
        var terminal = false
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            let bytes = try readAll(STDIN_FILENO, name: "standard input")
            input.stdinBytes = bytes
            input.shown.append(.init(title: "standard input", content: try showable(bytes, name: "standard input")))
        case S_IFIFO:
            input.isolated = true
            input.shown.append(.init(title: "stdin", content: "pipe"))
        case S_IFCHR where isNullDevice(info):
            break
        case S_IFCHR where isatty(STDIN_FILENO) != 0:
            terminal = true
            input.shown.append(.init(title: "stdin", content: "terminal"))
        default:
            throw Refusal(message: """
                standard input is a socket or unsupported device, so the approval window could not show it.
                     Input not needed: add `< /dev/null`.
                     Input needed: write it to a file and use `< file`, its content is then shown.
                """, exitCode: exitPipedStdin)
        }

        do {
            for path in try ScriptArguments.find(in: arguments, terminal: terminal) {
                guard let id = identity(path) else { throw Refusal(message: "invalid script", exitCode: 65) }
                let bytes = try read(path)
                input.scripts.append((path, bytes, id))
                input.shown.append(.init(title: "script \(path)", content: try showable(bytes, name: path)))
            }
        } catch let refusal as ScriptArguments.Refusal {
            throw Refusal(message: refusal.message, exitCode: exitNotShowable)
        }
        guard input.shown.count <= maxInputs else {
            throw Refusal(message: "\(input.shown.count) scripts and other inputs do not fit into the approval window (max \(maxInputs))",
                          exitCode: exitNotShowable)
        }
        return input
    }

    /// Compares the scripts with what was shown.
    /// Limit: the interpreter opens the file itself, so a change in the moment between this check
    /// and its read still gets through. `bash -s < x.sh` has no such gap.
    func scriptsUnchanged(arguments: [String]) -> Bool {
        guard let paths = try? ScriptArguments.find(in: arguments), paths == scripts.map(\.path) else { return false }
        guard arguments.first.flatMap(Executable.init) == executableID else { return false }
        return scripts.allSatisfy { Self.identity($0.path) == $0.identity && (try? Self.read($0.path)) == $0.bytes }
    }

    private static func describe(_ name: String, _ value: String) -> String {
        if value.hasPrefix("imk://") || (["CI", "NO_COLOR", "FORCE_COLOR"].contains(name)
            && ["0", "1", "true", "false"].contains(value)) { return "\(name)=\(value)" }
        return "\(name)=(hidden)"
    }

    /// Starts the command with only descriptors 0-2, standard input being the captured bytes.
    func spawn(_ pid: inout pid_t, executable: String, argv: [UnsafeMutablePointer<CChar>?],
               envp: [UnsafeMutablePointer<CChar>?]) -> Int32 {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return EINVAL }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return EINVAL }
        defer {
            posix_spawnattr_destroy(&attributes)
        }
        // Any other open descriptor would be one more input nobody has seen.
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else { return EINVAL }
        for descriptor in [STDOUT_FILENO, STDERR_FILENO] where fcntl(descriptor, F_GETFD) != -1 {
            guard posix_spawn_file_actions_addinherit_np(&actions, descriptor) == 0 else { return EINVAL }
        }

        guard let bytes = stdinBytes else {
            let status = isolated
                ? posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
                : posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO)
            guard status == 0 else { return status }
            return posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        }

        // A pipe, not a temporary file: nobody else can write to it, and nothing reaches the disk.
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { return errno }
        let (readEnd, writeEnd) = (ends[0], ends[1])
        guard posix_spawn_file_actions_adddup2(&actions, readEnd, STDIN_FILENO) == 0 else {
            close(readEnd); close(writeEnd)
            return EINVAL
        }
        let result = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        close(readEnd)
        guard result == 0 else {
            close(writeEnd)
            return result
        }
        _ = fcntl(writeEnd, F_SETNOSIGPIPE, 1)  // the command may exit without reading everything
        DispatchQueue.global().async {
            var offset = 0
            while offset < bytes.count {
                let written = bytes[offset...].withUnsafeBytes { write(writeEnd, $0.baseAddress, $0.count) }
                if written < 0 && errno == EINTR { continue }
                if written <= 0 { break }
                offset += written
            }
            close(writeEnd)
        }
        return 0
    }

    private static func isNullDevice(_ info: stat) -> Bool {
        var null = stat()
        return stat("/dev/null", &null) == 0 && info.st_rdev == null.st_rdev
    }

    /// Reads from the current offset to the end, like the command itself would.
    private static func readAll(_ descriptor: Int32, name: String) throws -> [UInt8] {
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else {
                throw Refusal(message: "cannot read \(name): \(String(cString: strerror(errno)))",
                              exitCode: exitNotShowable)
            }
            if count == 0 { return bytes }
            bytes += chunk[0..<count]
            guard bytes.count < maxBytes else {
                throw Refusal(message: "\(name) is too large (max 64 KiB)", exitCode: exitNotShowable)
            }
        }
    }

    private static func read(_ path: String) throws -> [UInt8] {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Refusal(message: "cannot open script", exitCode: 65) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Refusal(message: "expected regular file", exitCode: 65)
        }
        return try readAll(fd, name: path)
    }

    private static func showable(_ bytes: [UInt8], name: String) throws -> String {
        let text = String(decoding: bytes, as: UTF8.self)
        guard !bytes.contains(0), Array(text.utf8) == bytes else {
            throw Refusal(message: "\(name) is binary or not valid UTF-8 and cannot be shown for approval",
                          exitCode: exitNotShowable)
        }
        return text
    }
}
