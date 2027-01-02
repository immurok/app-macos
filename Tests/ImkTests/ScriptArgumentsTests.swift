import XCTest
@testable import imk

final class ScriptArgumentsTests: XCTestCase {
    private var directory: URL!
    private var previousDirectory = ""

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("lib"), withIntermediateDirectories: true)
        for name in ["x.sh", "x.py", "hook.js", "x.js", "-odd.sh"] {
            try "echo \(name)\n".write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        mkfifo(directory.appendingPathComponent("fifo").path, 0o600)
        previousDirectory = FileManager.default.currentDirectoryPath
        FileManager.default.changeCurrentDirectoryPath(directory.path)
    }

    override func tearDown() {
        FileManager.default.changeCurrentDirectoryPath(previousDirectory)
        try? FileManager.default.removeItem(at: directory)
    }

    func testFindsScripts() throws {
        let cases: [(String, [String])] = [
            ("bash x.sh", ["x.sh"]),
            ("bash x.sh missing-argument", ["x.sh"]),
            ("bash -x x.sh argument", ["x.sh"]),
            ("bash -euo pipefail x.sh", ["x.sh"]),
            ("zsh -onoclobber x.sh", ["x.sh"]),
            ("bash -- -odd.sh", ["-odd.sh"]),
            ("bash - x.sh", ["x.sh"]),
            ("/BIN/BASH x.sh", ["x.sh"]),
            ("python3 x.py --flag", ["x.py"]),
            ("python3.12 -u x.py", ["x.py"]),
            ("python3 -Wdefault::DeprecationWarning x.py", ["x.py"]),
            ("node -r ./hook.js x.js", ["./hook.js", "x.js"]),
            ("perl -I lib -Mstrict x.sh", ["x.sh"]),
            ("sudo bash x.sh", ["x.sh"]),
            ("sudo -nu root bash x.sh", ["x.sh"]),
            ("sudo -uroot bash x.sh", ["x.sh"]),
            ("sudo --user root A=1 bash x.sh", ["x.sh"]),
            ("env -i A=1 bash x.sh", ["x.sh"]),
            ("timeout -k 5 10 nice -n 5 bash x.sh", ["x.sh"]),
            ("./x.sh argument", ["./x.sh"]),
            ("sudo ./x.sh", ["./x.sh"]),
            ("perl -CS x.sh", ["x.sh"]),
            ("ruby -W0 -Ku x.sh", ["x.sh"]),
            ("node --print-bytecode x.js", ["x.js"]),
            ("node --require=./hook.js x.js", ["./hook.js", "x.js"]),
            ("expect -c pass x.sh", ["x.sh"]),
            ("lua -e pass x.sh", ["x.sh"]),
            ("php -B pass -F x.sh", ["x.sh"]),
        ]
        for (command, expected) in cases {
            XCTAssertEqual(try ScriptArguments.find(in: command.components(separatedBy: " ")), expected, command)
        }
    }

    func testIgnoresCommandsWithoutLocalScript() throws {
        for command in ["git push origin main", "ssh bb8 bash x.sh", "scp x.sh bb8:", "cat x.sh",
                        "sudo -n ssh bb8 bash x.sh", "/bin/cat x.sh", "/usr/bin/sudo ls", "bash", "bash -s x.sh",
                        "bash -lc ls x.sh", "python3 -m http.server", "python3 - x.py", "python3 -c pass x.py",
                        "node -e 1", "node --eval=1 x.js", "expect -c pass", "perl -pe 1 x.sh", "osascript -e beep", "bash /dev/stdin"] {
            XCTAssertEqual(try ScriptArguments.find(in: command.components(separatedBy: " ")), [], command)
        }
    }

    func testLiveInterpreterInput() throws {
        for command in ["bash -x", "sudo bash -es", "env python3.12 -", "node", "bash /dev/stdin"] {
            XCTAssertThrowsError(try ScriptArguments.find(in: command.components(separatedBy: " "), terminal: true))
        }
        for command in ["sudo bash -c true", "python3 -m test", "bash x.sh", "cat"] {
            XCTAssertNoThrow(try ScriptArguments.find(in: command.components(separatedBy: " "), terminal: true))
        }
    }

    func testRefusesWhatItCannotPinDown() {
        for command in ["bash missing.sh", "bash fifo", "bash lib", "sudo -D lib bash x.sh", "env -C lib bash x.sh",
                        "env -S bash_x.sh", "sudo --chdir=lib bash x.sh", "ruby -C lib x.sh", "perl -S x.sh",
                        "ruby -vC lib x.sh", "ruby -xlib x.sh", "ruby -KuC lib x.sh", "perl -tS x.sh", "perl -x x.sh", "perl -CSx x.sh",
                        "python3 -B lib", "node --trace-warnings x"] {
            XCTAssertThrowsError(try ScriptArguments.find(in: command.components(separatedBy: " ")), command)
        }
    }
}
