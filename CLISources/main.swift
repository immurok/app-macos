import ApprovalKit
/*
 * imk - immurok CLI key injection tool
 *
 * Usage:
 *   imk list [ssh|otp|api]              List key names
 *   imk get imk://category/name         Output secret to stdout
 *   imk run [--env-file FILE] -- CMD    Inject secrets and run subprocess
 *   imk version                         Print version
 */

import Foundation

// `version` 在 CLISources/Version.swift 里，由 packaging/sync-cli-version.sh
// 从 app 的 CFBundleShortVersionString 生成。

// MARK: - Main

func main() -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())

    guard let command = args.first else {
        printUsage()
        return 1
    }

    switch command {
    case "list":
        return cmdList(Array(args.dropFirst()))
    case "get":
        return cmdGet(Array(args.dropFirst()))
    case "run":
        return cmdRun(Array(args.dropFirst()))
    case "pam-key":
        return cmdPamKey(Array(args.dropFirst()))
    case "version", "--version", "-v":
        print("imk \(version)")
        return 0
    case "help", "--help", "-h":
        printUsage()
        return 0
    default:
        stderr("Unknown command: \(command)")
        printUsage()
        return 1
    }
}

// MARK: - list

func cmdList(_ args: [String]) -> Int32 {
    let category = args.first ?? ""

    if category.isEmpty {
        stderr("Usage: imk list <ssh|otp|api>")
        return 1
    }

    guard ["ssh", "otp", "api"].contains(category) else {
        stderr("Unknown category: \(category)")
        return 1
    }

    do {
        let response = try CLIClient.send("LIST:\(category)")

        if let error = CLIClient.checkError(response) {
            stderr("Error: \(error)")
            return 1
        }

        // Parse multi-line response: OK:count\nname1\nname2...
        let lines = response.split(separator: "\n", omittingEmptySubsequences: false)
        guard let firstLine = lines.first, firstLine.hasPrefix("OK:") else {
            stderr("Unexpected response")
            return 1
        }

        let countStr = firstLine.dropFirst(3)
        guard let count = Int(countStr) else {
            stderr("Invalid count: \(countStr)")
            return 1
        }

        if count == 0 {
            stderr("No \(category) keys found")
            return 0
        }

        // Print names (lines after the first)
        for i in 1..<lines.count {
            let name = lines[i]
            if !name.isEmpty {
                print(name)
            }
        }

        return 0
    } catch {
        stderr("Error: \(error)")
        return 1
    }
}

// MARK: - get

func cmdGet(_ args: [String]) -> Int32 {
    guard let ref = args.first else {
        stderr("Usage: imk get imk://category/name")
        return 1
    }

    let prefix = "imk://"
    let refBody: String
    if ref.hasPrefix(prefix) {
        refBody = String(ref.dropFirst(prefix.count))
    } else {
        // Also accept category/name directly
        refBody = ref
    }

    let parts = refBody.split(separator: "/", maxSplits: 1)
    guard parts.count == 2 else {
        stderr("Invalid reference: \(ref) (expected imk://category/name)")
        return 1
    }

    let category = String(parts[0])
    let name = String(parts[1])

    do {
        let response = try CLIClient.send("GET:\(category):\(name)")

        if let error = CLIClient.checkError(response) {
            stderr("Error: \(error)")
            return 1
        }

        guard response.hasPrefix("OK:") else {
            stderr("Unexpected response")
            return 1
        }

        // Output value to stdout. Add a trailing newline only when stdout
        // is a TTY (interactive use) — keeps `export X=$(imk get ...)`
        // command-substitution behavior (which strips trailing \n anyway)
        // unchanged while avoiding zsh's "%" no-newline marker on direct
        // calls. Pipes / redirects still get raw bytes only.
        let value = String(response.dropFirst(3))
        if isatty(fileno(stdout)) != 0 {
            print(value)
        } else {
            print(value, terminator: "")
        }

        return 0
    } catch {
        stderr("Error: \(error)")
        return 1
    }
}

// MARK: - run

func cmdRun(_ args: [String]) -> Int32 {
    var envFiles: [String] = []
    var isAgent = false
    var allowSudo = false
    var cmdArgs: [String] = []
    var parsingFlags = true

    var i = 0
    while i < args.count {
        if parsingFlags {
            if args[i] == "--" {
                parsingFlags = false
                i += 1
                continue
            } else if args[i] == "--env-file" {
                i += 1
                guard i < args.count else {
                    stderr("--env-file requires an argument")
                    return 1
                }
                envFiles.append(args[i])
                i += 1
                continue
            } else if args[i].hasPrefix("--env-file=") {
                let val = String(args[i].dropFirst("--env-file=".count))
                envFiles.append(val)
                i += 1
                continue
            } else if args[i] == "--allow-sudo" {
                allowSudo = true
                i += 1
                continue
            } else if args[i] == "--agent" {
                isAgent = true
                i += 1
                continue
            } else if args[i].hasPrefix("-") {
                stderr("imk: unknown run option. Use -- before the command.")
                return 64
            }
        }
        parsingFlags = false
        cmdArgs.append(args[i])
        i += 1
    }

    guard !cmdArgs.isEmpty else {
        stderr("Usage: imk run [--env-file FILE] [--agent] -- COMMAND [ARGS...]")
        return 1
    }

    guard !allowSudo || isAgent else { stderr("--allow-sudo requires --agent"); return 64 }
    var env = ProcessInfo.processInfo.environment
    var agentInput = AgentInput()
    var control: Int32 = -1
    defer { if control >= 0 { close(control) } }
    do {
        if isAgent {
            guard !userHomeDirectory.isEmpty else { throw CLIError.serverError("Missing account directory") }
            env = AgentInput.cleanEnvironment(env)
            cmdArgs[0] = try AgentInput.resolve(cmdArgs[0])
        }
        var files: [(path: String, pairs: [(key: String, value: String)])] = []
        for file in envFiles {
            let pairs = try EnvScanner.parseEnvFile(at: file)
            files.append((file, pairs))
            for (key, value) in pairs {
                if isAgent && AgentInput.reserved(key) { throw CLIError.serverError("Restricted environment variable: \(key)") }
                env[key] = value
            }
        }
        let refs = env.filter { $0.value.hasPrefix("imk://") }
        guard refs.values.allSatisfy(AgentApprovalBody.validReference) else { throw CLIError.serverError("Invalid secret reference") }
        if isAgent {
            agentInput = try AgentInput.capture(arguments: cmdArgs, envFiles: files, environment: env)
        }
        // No helper process or preflight. A verified wrapper has exactly one
        // command child, and a manual launch without secrets never connects.
        if isAgent || refs.values.contains(where: { !$0.hasPrefix("imk://ssh/") }) {
            let approval = try AgentApproval.request(AgentApprovalBody(agent: isAgent, argv: cmdArgs,
                allowSudo: allowSudo, references: refs, inputs: agentInput.shown))
            control = approval.fd
            if isAgent { env["SSH_AUTH_SOCK"] = approval.sshSocket }
        }
        try EnvScanner.resolveReferences(&env)
    } catch let error as AgentInput.Refusal {
        stderr("imk: \(error.message)")
        return error.exitCode
    } catch ApprovalWire.Failure.tooLarge {
        stderr("imk: approval exceeds 64 KiB")
        return 65
    } catch {
        stderr("imk: \(error). Check that imk and the app are from the same signed release.")
        return 1
    }

    // Launch the subprocess with posix_spawn rather than Foundation's
    // Process. Process puts the child in a NEW process group, which breaks
    // terminal semantics for anything interactive:
    //   - Ctrl+C goes to the terminal's foreground process group (ours), so
    //     the wrapped command never sees it.
    //   - Worse, a child in a background process group that reads /dev/tty
    //     (sudo's password prompt) takes SIGTTIN and STOPS. `imk run -- sudo`
    //     printed "Password:" and then froze, ignoring every Ctrl+C.
    // posix_spawn without POSIX_SPAWN_SETPGROUP leaves the child in our
    // process group — i.e. in the terminal's foreground group — so signals
    // and tty reads behave exactly as they would without the wrapper.
    var childPid: pid_t = 0
    let argvStrings = isAgent ? cmdArgs : ["/usr/bin/env"] + cmdArgs
    var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
    argv.append(nil)
    var envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") }
    envp.append(nil)
    defer {
        for p in argv where p != nil { free(p) }
        for p in envp where p != nil { free(p) }
    }

    // Install the no-op handlers BEFORE spawning, so a Ctrl+C landing in the
    // window between spawn and waitpid can't kill us before we've reaped the
    // child and closed its control connection. A handler (unlike SIG_IGN) is reset
    // to SIG_DFL by exec, so the child still dies on Ctrl+C normally.
    for sig in [SIGINT, SIGTERM] {
        signal(sig, { _ in })
    }

    guard argv.dropLast().allSatisfy({ $0 != nil }), envp.dropLast().allSatisfy({ $0 != nil }) else { return 1 }
    if control >= 0 {
        guard ApprovalWire.idle(control), (try? verifyPeer(fd: control, requirement: immurokAppRequirement)) != nil else {
            stderr("imk: approval session ended")
            return 77
        }
        if !isAgent { close(control); control = -1 }
    }
    guard !isAgent || agentInput.scriptsUnchanged(arguments: cmdArgs) else {
        stderr("imk: executable or script changed after review")
        return 65
    }
    let spawnResult = isAgent
        ? agentInput.spawn(&childPid, executable: cmdArgs[0], argv: argv, envp: envp)
        : posix_spawn(&childPid, "/usr/bin/env", nil, nil, argv, envp)
    guard spawnResult == 0 else {
        stderr("Failed to run \(cmdArgs[0]): \(String(cString: strerror(spawnResult)))")
        return 1
    }

    let sigSources = setupSignalForwarding(toChild: childPid)

    var status: Int32 = 0
    while waitpid(childPid, &status, 0) < 0 {
        if errno != EINTR {
            stderr("waitpid failed: \(String(cString: strerror(errno)))")
            return 1
        }
    }

    // Clean up signal sources
    for src in sigSources { src.cancel() }

    // If the wrapped command died from a signal (Ctrl+C → SIGINT), die the
    // same way instead of exiting with the bare signal number. That's what
    // the shell expects: it prints ^C and reports 130, exactly as if the
    // command had not been wrapped at all.
    if _WSTATUS(status) != 0 {
        let sig = _WSTATUS(status)
        if control >= 0 { close(control); control = -1 }
        signal(sig, SIG_DFL)
        raise(sig)
    }

    return (status >> 8) & 0xFF
}

/// Low 7 bits of a wait(2) status: 0 when the child exited normally,
/// otherwise the signal that killed it. (Darwin's WIFSIGNALED/WTERMSIG
/// macros aren't exposed to Swift.)
private func _WSTATUS(_ status: Int32) -> Int32 { status & 0x7F }

/// Forward SIGINT/SIGTERM to the child when — and only when — the terminal
/// can't reach it itself.
func setupSignalForwarding(toChild pid: pid_t) -> [DispatchSourceSignal] {
    var sources: [DispatchSourceSignal] = []

    // With posix_spawn the child shares our process group, so the tty already
    // delivers Ctrl+C to it directly; forwarding on top would hand it a second
    // SIGINT and cut short whatever cleanup it started on the first. Only
    // forward if the child somehow ended up in a group of its own.
    let childPgid = getpgid(pid)
    let needsForwarding = childPgid != getpgrp()

    guard needsForwarding else { return sources }

    for sig in [SIGINT, SIGTERM] {
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        src.setEventHandler { kill(pid, sig) }
        src.resume()
        sources.append(src)
    }

    return sources
}

// MARK: - Helpers

func stderr(_ msg: String) {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
}

func printUsage() {
    stderr("""
    Usage: imk <command> [options]

    Commands:
      list <ssh|otp|api>               List key names
      get imk://category/name          Output secret value to stdout
      run [opts] -- CMD                Resolve secrets or request approval
                                       opts: --env-file FILE
                                             --agent   (AI agent run: show
                                                        the auth overlay and
                                                        wait for a touch
                                                        before launching CMD)
                                             --allow-sudo (agent only, one scoped sudo within 10s)
                                       Agent pipes deliver EOF. Use < file for reviewed input.
                                       Agent mode uses a minimal environment and fixed PATH.
                                       Separate tasks need separate touches. Path scripts are
                                       rechecked at launch. Imports and later changes are not covered.
      pam-key install|remove|status    Copy the app's PAM channel key to
                                       /etc/immurok/pam (install/remove
                                       need sudo). install verifies the
                                       cli.sock peer is the signed
                                       immurok.app; --allow-unsigned-app
                                       skips that (development only).
                                       status exit codes: 0=matches,
                                       2=not installed, 3=mismatch (incl.
                                       app has no key), 4=app unreachable
      version                          Print version

    Examples:
      imk list api
      imk get imk://api/openai
      export TOKEN=$(imk get imk://api/github)
      imk run --env-file .env -- python3 app.py
    """)
}

// MARK: - Entry Point

exit(main())
