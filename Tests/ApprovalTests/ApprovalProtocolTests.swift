import XCTest
import ApprovalKit
@testable import immurokApp

final class ApprovalProtocolTests: XCTestCase {
    func testCommandAndScope() throws {
        let arg = String(repeating: "x", count: 1000)
        let body = AgentApprovalBody(agent: true, argv: ["/bin/echo", "sudo hello", "", arg],
                                     allowSudo: false, references: [:], inputs: [])
        XCTAssertTrue(body.valid)
        XCTAssertFalse(body.directSudo)
        XCTAssertTrue(body.command.hasSuffix(arg))
        XCTAssertTrue(body.command.contains("\"sudo hello\" \"\""))
        XCTAssertFalse(AgentApprovalBody.validReference("imk://api/abc\n"))
        XCTAssertTrue(AgentApprovalBody.validReference("imk://otp/test"))
        let data = try JSONEncoder().encode(body)
        XCTAssertEqual(try JSONDecoder().decode(AgentApprovalBody.self, from: data).argv, body.argv)
    }

    func testFraming() throws {
        var pair: [Int32] = [0,0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { pair.forEach { close($0) } }
        let bytes = ApprovalWire.prefix + [123,125,0]
        try ApprovalWire.sendBytes(Array(bytes.dropFirst()), to: pair[0])
        XCTAssertEqual(try ApprovalWire.receive(pair[1], initial: [bytes[0]]), Data(bytes.dropLast()))
        XCTAssertThrowsError(try ApprovalWire.receive(pair[1], initial: [0,1]))
        XCTAssertThrowsError(try ApprovalWire.receive(pair[1], initial: Array(repeating: 1, count: 65536) + [0]))
        shutdown(pair[0], SHUT_WR)
        XCTAssertThrowsError(try ApprovalWire.receive(pair[1], initial: [1]))
    }

    func testSudoDeadlineAndScope() {
        func grant(_ program: String, allow: Bool = false) -> SudoGrant {
            let request = AgentApprovalBody(agent: true, argv: [program, "sudo"], allowSudo: allow,
                                            references: [:], inputs: [.init(title: "stdin", content: "sudo")])
            return SudoGrant(request, now: 5)
        }
        var direct = grant("/usr/bin/sudo")
        XCTAssertFalse(direct.consume(directChild: false, now: 6))
        XCTAssertTrue(direct.consume(directChild: true, now: 7))
        XCTAssertFalse(direct.consume(directChild: true, now: 8))
        var text = grant("/bin/echo")
        XCTAssertFalse(text.consume(directChild: true, now: 7))
        var nested = grant("/bin/sh", allow: true)
        XCTAssertTrue(nested.consume(directChild: false, now: 14.9))
        XCTAssertFalse(nested.consume(directChild: false, now: 14.95))
        var expired = grant("/bin/sh", allow: true)
        XCTAssertFalse(expired.consume(directChild: false, now: 15))
    }
}
