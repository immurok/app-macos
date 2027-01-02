import Foundation

/// Finds the local script files a command line runs (`bash x.sh`, `sudo python3 -u x.py`,
/// `./x.sh`), so their content can be shown for approval.
///
/// Limit: only the interpreters and wrappers listed here are understood. Scripts that
/// are started indirectly (`bash -c 'bash x.sh'`, `make`, `npm run`, a program found via
/// PATH) are not found; extend the tables when one of them matters.
enum ScriptArguments {
    struct Refusal: Error, Equatable {
        let message: String
    }

    private struct Options {
        var short = ""                // short options that take a value
        var long: Set<String> = []    // long options that take a separate value
        var refused = ""              // short options that change which file runs
        var refusedLong: Set<String> = []
        var operands = 0              // operands before the wrapped command
    }

    private static let wrappers: [String: Options] = [
        "sudo": Options(short: "CghpRrTtUuD",
                        long: ["--close-from", "--group", "--host", "--prompt", "--role", "--type",
                               "--command-timeout", "--other-user", "--user"],
                        refused: "DR", refusedLong: ["--chdir", "--chroot"]),
        "env": Options(short: "uPSC", long: ["--unset"],
                       refused: "PSC", refusedLong: ["--split-string", "--chdir"]),
        "nice": Options(short: "n", long: ["--adjustment"]),
        "nohup": Options(),
        "time": Options(short: "o"),
        "caffeinate": Options(short: "tw"),
        "timeout": Options(short: "ks", long: ["--kill-after", "--signal"], operands: 1),
        "gtimeout": Options(short: "ks", long: ["--kill-after", "--signal"], operands: 1),
    ]

    /// Interpreter name (without version suffix) → pattern of the options after which no
    /// script file follows, because the code is inline, a module, or standard input.
    private static let interpreters: [String: String] = {
        let shell = "^-[a-np-zA-NP-Z0-9]*[cs]|^--command"
        let javascript = "^-(e|p|pe)$|^--(eval|print)(=|$)"
        return [
            "sh": shell, "bash": shell, "zsh": shell, "dash": shell, "ksh": shell,
            "csh": shell, "tcsh": shell, "fish": "^-[a-zA-Z]*c|^--command",
            "python": "^-[bBdEhiIOPqRsSuvVx]*[cm]",
            "perl": "^-[acnpstTuUwWXl0-9]*[eE]",
            "ruby": "^-[alnpsSvw0-9]*e",
            "node": javascript, "php": "^-(r|R)|^--run", "osascript": "^-e",
            "lua": "^-e", "rscript": "^-e", "expect": "^-c", "tclsh": "^$",
        ]
    }()
    /// These still run a script file after the inline code.
    private static let runsBoth: Set<String> = ["lua", "expect"]
    /// Options that make the interpreter look for the script in another directory.
    private static let relocating = [
        "perl": "^-([acdfghlnpstTuUvwWX0-9]|C[0-9IOEioeADSLa]*+)*[Sx]", "ruby": "^-([aclnpsvwyUdhW0-9]|K.|T[0-9]*)*[CXSx]",
    ]
    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "fish"]

    static func find(in command: [String], terminal: Bool = false) throws -> [String] {
        let arguments = command
        var found: [String] = []
        var index = 0
        while index < arguments.count {
            let program = arguments[index]
            index += 1
            if program.contains("/"), isScriptFile(program) { found.append(program) }

            let name = (program as NSString).lastPathComponent.lowercased()  // the file system ignores case
            if let options = wrappers[name] {
                index = try skipOptions(options, of: name, in: arguments, from: index)
                continue
            }
            let family = name.replacingOccurrences(of: #"[0-9.]+$"#, with: "", options: .regularExpression)
            if let inlineCode = interpreters[family] {
                let operands = arguments[index...]
                let files = try scripts(for: family, inlineCode: inlineCode, in: operands)
                if terminal && files.isEmpty {
                    // No script path. Only allow a recognized inline program or
                    // module, including under wrappers such as sudo and env.
                    let inline = operands.prefix(while: { $0.hasPrefix("-") && $0 != "-" && $0 != "--" })
                        .first { $0.range(of: inlineCode, options: .regularExpression) != nil }
                    guard let inline, !(shells.contains(family) && inline.contains("s")) else {
                        throw AgentInput.Refusal(message: "use < file for interpreter input", exitCode: 66)
                    }
                }
                found += files
            }
            break
        }
        return found
    }

    /// Index of the command a wrapper such as `sudo` runs.
    private static func skipOptions(_ options: Options, of name: String,
                                    in arguments: [String], from start: Int) throws -> Int {
        var index = start
        while index < arguments.count, arguments[index].hasPrefix("-"), arguments[index] != "--" {
            let argument = arguments[index]
            index += 1
            if argument.hasPrefix("--") {
                let key = argument.split(separator: "=", maxSplits: 1).first.map(String.init) ?? argument
                if options.refusedLong.contains(key) { throw unclear(argument, name) }
                if key == argument, options.long.contains(key) { index += 1 }
                continue
            }
            let letters = Array(argument.dropFirst())
            if let position = letters.firstIndex(where: { options.short.contains($0) }) {
                if options.refused.contains(letters[position]) { throw unclear(argument, name) }
                if position == letters.count - 1 { index += 1 }  // value is the next argument
            }
        }
        if index < arguments.count, arguments[index] == "--" { index += 1 }
        index += options.operands
        // sudo and env accept NAME=value in front of the command.
        while name == "sudo" || name == "env", index < arguments.count,
              arguments[index].contains("="), name == "env" || !arguments[index].hasPrefix("/") {
            index += 1
        }
        return index
    }

    private static func unclear(_ option: String, _ name: String) -> Refusal {
        Refusal(message: "'\(name) \(option)' changes which file runs, so the script cannot be shown")
    }

    /// An existing file directly after an option can be that option's value or the
    /// script (`node -r hook.js x.js`, `bash -x x.sh`), so it is included and the search goes on.
    private static func scripts(for family: String, inlineCode: String,
                                in arguments: ArraySlice<String>) throws -> [String] {
        var found: [String] = []
        var afterOption = false
        var optionsEnded = false
        for argument in arguments {
            if ["/dev/stdin", "/dev/fd/0"].contains(argument) { return found }  // shown as standard input
            if !optionsEnded, argument == "-" {
                guard shells.contains(family) else { return found }  // "-" is standard input
                (optionsEnded, afterOption) = (true, false)          // shells: same as "--"
                continue
            }
            if !optionsEnded, argument == "--" {
                (optionsEnded, afterOption) = (true, false)
                continue
            }
            if !optionsEnded, argument.hasPrefix("-") || (argument.hasPrefix("+") && shells.contains(family)) {
                if let pattern = relocating[family],
                   argument.range(of: pattern, options: .regularExpression) != nil {
                    throw unclear(argument, family)
                }
                if !runsBoth.contains(family), argument.range(of: inlineCode, options: .regularExpression) != nil { return found }
                // `node --require=./hook.js x.js`
                if let equals = argument.firstIndex(of: "="), fileType(String(argument[argument.index(after: equals)...])) == S_IFREG {
                    found.append(String(argument[argument.index(after: equals)...]))
                }
                afterOption = true
                continue
            }
            switch fileType(argument) {
            case S_IFREG?:
                found.append(argument)
            // node adds the extension itself.
            case nil where family == "node" && [".js", ".json", ".node"].contains { fileType(argument + $0) != nil }:
                throw Refusal(message: "script not found: \(argument), give its full file name")
            // python and node run a directory: its __main__.py or index.js.
            case nil where afterOption, S_IFDIR? where afterOption && !["python", "node"].contains(family):
                break  // value of the option
            case nil where !found.isEmpty, S_IFDIR? where !found.isEmpty, S_IFCHR? where !found.isEmpty:
                return found  // an argument of the script found before
            case nil:
                throw Refusal(message: "script not found: \(argument)")
            default:
                throw Refusal(message: "script is not a regular file: \(argument)")
            }
            if !afterOption { return found }
            afterOption = false
        }
        return found
    }

    private static func fileType(_ path: String) -> mode_t? {
        var info = stat()
        return stat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    /// Everything but a Mach-O binary: execvp hands files without a known format to /bin/sh.
    static func isScriptFile(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            // Unreadable: the caller fails to read it and refuses. Root's setuid
            // programs (/usr/bin/sudo) are unreadable too, but are no scripts.
            return !(info.st_uid == 0 && info.st_mode & S_ISUID != 0)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return true }
        let magic = [UInt8]((try? handle.read(upToCount: 4)) ?? Data())
        let machO: [[UInt8]] = [[0xCF, 0xFA, 0xED, 0xFE], [0xCE, 0xFA, 0xED, 0xFE],
                                [0xCA, 0xFE, 0xBA, 0xBE], [0xCA, 0xFE, 0xBA, 0xBF]]
        return !machO.contains(magic)
    }
}
