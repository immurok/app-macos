import XCTest
@testable import imk

final class AgentInputTests: XCTestCase {
    /// Runs `body` with `descriptor` as standard input of this process.
    private func withStdin<T>(_ descriptor: Int32, _ body: () throws -> T) rethrows -> T {
        let saved = dup(STDIN_FILENO)
        dup2(descriptor, STDIN_FILENO)
        defer { dup2(saved, STDIN_FILENO); close(saved) }
        return try body()
    }

    private func capture(_ command: [String], environment: [String: String] = [:]) throws -> AgentInput {
        try AgentInput.capture(arguments: command, envFiles: [], environment: environment)
    }

    func testStandardInputAndScriptAreShown() throws {
        let path = NSTemporaryDirectory() + UUID().uuidString + ".sh"
        try "echo shown\n".write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let descriptor = open(path, O_RDONLY)
        defer { close(descriptor) }
        let input = try withStdin(descriptor) { try capture(["bash", path]) }
        XCTAssertEqual(input.shown.map(\.title), ["standard input", "script \(path)"])
        XCTAssertEqual(input.shown.map(\.content), ["echo shown\n", "echo shown\n"])
        XCTAssertTrue(input.scriptsUnchanged(arguments: ["bash", path]))
        try "echo other\n".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertFalse(input.scriptsUnchanged(arguments: ["bash", path]))
    }

    func testPipeIsolation() throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data("private".utf8))
        let input = try withStdin(pipe.fileHandleForReading.fileDescriptor) { try capture(["cat"]) }
        XCTAssertTrue(input.isolated)
        XCTAssertEqual(input.shown.first?.content, "pipe")
        XCTAssertEqual(try pipe.fileHandleForReading.read(upToCount: 7), Data("private".utf8))
    }

    func testEnvironment() throws {
        let pairs = try EnvScanner.parse("""
        export A=first # comment
        export  B="foo # bar"  # comment
        C='ab=cd'
        D=https://example.invalid/#abc
        E=
        """)
        XCTAssertEqual(pairs.map(\.key), ["A","B","C","D","E"])
        XCTAssertEqual(pairs.map(\.value), ["first","foo # bar","ab=cd","https://example.invalid/#abc",""])
        for bad in ["=bad","1NAME=X","export BAD NAME=1","K='missing","K=x\0","missing"] {
            XCTAssertThrowsError(try EnvScanner.parse(bad))
        }
        let env = AgentInput.cleanEnvironment(["PATH":"/tmp","BASH_ENV":"x","HOME":"/tmp","TOKEN":"imk://api/a"])
        XCTAssertNil(env["BASH_ENV"])
        XCTAssertEqual(env["TOKEN"],"imk://api/a")
        XCTAssertEqual(env["HOME"], userHomeDirectory)
        XCTAssertFalse(env["PATH"]!.contains("/tmp"))
    }

    func testEnvironmentPolicy() throws {
        for key in ["EDITOR", "PAGER", "VISUAL", "FCEDIT", "BROWSER", "LESSOPEN", "LESSCLOSE", "CARGO_HOME",
                    "npm_config_script_shell", "NPM_CONFIG_USERCONFIG", "https_proxy", "CURL_CA_BUNDLE",
                    "ALL_PROXY", "SSL_CERT_FILE", "DYLD_INSERT_LIBRARIES"] {
            XCTAssertTrue(AgentInput.reserved(key), key)
        }
        let env = AgentInput.cleanEnvironment(["TMPDIR": "/untrusted", "SSH_AUTH_SOCK": "/untrusted"])
        XCTAssertNil(env["SSH_AUTH_SOCK"])
        XCTAssertNotNil(env["TMPDIR"])
        XCTAssertNotEqual(env["TMPDIR"], "/untrusted")
        let file = [("CI","true"), ("DSN","private-url"), ("FORCE_COLOR","private"), ("TOKEN","imk://api/example")]
        let source = Pipe()
        let input = try withStdin(source.fileHandleForReading.fileDescriptor) {
            try AgentInput.capture(arguments: ["/bin/echo"], envFiles: [("test", file)], environment: env)
        }
        let summary = try XCTUnwrap(input.shown.first(where: { $0.title == "env file test" }))
        XCTAssertTrue(summary.content.contains("CI=true"))
        XCTAssertTrue(summary.content.contains("TOKEN=imk://api/example"))
        XCTAssertFalse(summary.content.contains("private"))
    }

    func testDisplayDropsDotComponentsWithoutSpendingAnInputSlot() throws {
        let entry = try AgentInput.resolve("/usr/./bin/./true")
        let descriptor = open("/dev/null", O_RDONLY)
        defer { close(descriptor) }
        let files = (0..<6).map { ("file-\($0)", [(key: String, value: String)]()) }
        let input = try withStdin(descriptor) {
            try AgentInput.capture(arguments: [entry], envFiles: files, environment: [:])
        }
        XCTAssertEqual(input.shown.count, 6)
        XCTAssertFalse(input.shown.contains { $0.title == "realpath" })
        XCTAssertTrue(input.scriptsUnchanged(arguments: [entry]))
    }

    func testParentAfterSymlinkKeepsFilesystemSemantics() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(symlink("/usr/bin", root.appendingPathComponent("link").path), 0)
        let entry = root.path + "/link/../bin/true"
        XCTAssertEqual(try AgentInput.resolve(entry), entry)
        let pipe = Pipe()
        let input = try withStdin(pipe.fileHandleForReading.fileDescriptor) { try capture([entry]) }
        XCTAssertEqual(input.shown.first(where: { $0.title == "realpath" })?.content, "/usr/bin/true")
        XCTAssertTrue(input.scriptsUnchanged(arguments: [entry]))
    }

    func testSymlinkEntryAndTargetAreRechecked() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let entry = dir.appendingPathComponent("tool").path
        XCTAssertEqual(symlink("/bin/echo", entry), 0)
        let resolved = try AgentInput.resolve(entry)
        XCTAssertEqual(resolved, entry)
        let source = Pipe()
        let input = try withStdin(source.fileHandleForReading.fileDescriptor) { try capture([resolved]) }
        XCTAssertTrue(input.scriptsUnchanged(arguments: [resolved]))
        XCTAssertTrue(input.shown.contains(where: { $0.title == "realpath" }))
        XCTAssertEqual(unlink(entry), 0)
        XCTAssertEqual(symlink("/bin/cat", entry), 0)
        XCTAssertFalse(input.scriptsUnchanged(arguments: [resolved]))
    }

    func testVirtualEnvironmentUsesOriginalEntryForSpawn() throws {
        let locations = ["/opt/local/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3",
                         "/Library/Developer/CommandLineTools/usr/bin/python3",
                         "/Applications/Xcode.app/Contents/Developer/usr/bin/python3"]
        guard let python = locations.first(where: { access($0, X_OK) == 0 }) else {
            throw XCTSkip("No local Python installation")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let create = Process()
        create.executableURL = URL(fileURLWithPath: python)
        create.arguments = ["-I", "-m", "venv", "--without-pip", "--symlinks", root.path]
        try create.run()
        create.waitUntilExit()
        guard create.terminationStatus == 0 else { return XCTFail("Could not prepare a virtual environment") }
        let command = [try AgentInput.resolve(root.appendingPathComponent("bin/python3").path),
                       "-I", "-c", "import sys; sys.exit(0 if sys.prefix != sys.base_prefix else 9)"]
        let pipe = Pipe()
        let input = try withStdin(pipe.fileHandleForReading.fileDescriptor) { try capture(command) }
        XCTAssertTrue(input.scriptsUnchanged(arguments: command))
        let argv = command.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        let rc = input.spawn(&child, executable: command[0], argv: argv, envp: [nil])
        guard rc == 0 else { return XCTFail("spawn failed \(rc)") }
        var status: Int32 = 0
        XCTAssertEqual(waitpid(child, &status, 0), child)
        XCTAssertEqual(status, 0)
    }

    func testSpawnIsolatesPipeAndControlDescriptor() throws {
        let source = Pipe()
        let descriptor = source.fileHandleForReading.fileDescriptor
        let args = ["/bin/sh", "-c", """
        test ! -e /dev/fd/\(descriptor) || exit 10
        test -c /dev/stdin || exit 11
        if read item; then exit 12; fi
        exit 42
        """]
        let input = try withStdin(descriptor) { try capture(args) }
        let argv = args.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        let rc = input.spawn(&child, executable: args[0], argv: argv, envp: [nil])
        guard rc == 0 else { return XCTFail("spawn failed \(rc)") }
        var status: Int32 = 0
        XCTAssertEqual(waitpid(child, &status, 0), child)
        XCTAssertEqual(status, 42 << 8)
    }

    func testSpawnUsesCapturedBytes() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("exit 39\n".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let args = ["/bin/sh", "-s"]
        let input = try withStdin(handle.fileDescriptor) { try capture(args) }
        try Data("exit 55\n".utf8).write(to: file)
        let argv = args.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        let rc = input.spawn(&child, executable: args[0], argv: argv, envp: [nil])
        guard rc == 0 else { return XCTFail("spawn failed \(rc)") }
        var status: Int32 = 0
        XCTAssertEqual(waitpid(child, &status, 0), child)
        XCTAssertEqual(status, 39 << 8)
    }
}
