import XCTest
import ApprovalKit
@testable import immurokApp

final class AuthRequestLayoutTests: XCTestCase {
    private typealias Metrics = AuthRequestPanelMetrics

    func testSudoHelpFollowsTheRequestedScope() throws {
        func detail(_ tool: String, allow: Bool = false) -> AuthRequestDetail? {
            AuthRequestDetail.sudo(for: AgentApprovalBody(agent: true, argv: [tool],
                allowSudo: allow, references: [:], inputs: []))
        }
        XCTAssertNil(detail("/bin/echo"))
        let direct = try XCTUnwrap(detail("/usr/bin/sudo"))
        let tree = try XCTUnwrap(detail("/bin/bash", allow: true))
        XCTAssertEqual(direct.content, "approval.direct".localized)
        XCTAssertEqual(detail("/usr/bin/sudo", allow: true)?.content, direct.content)
        XCTAssertEqual(tree.content, "approval.tree".localized)
        XCTAssertEqual(direct.help, "approval.sudo.help".localized)
        XCTAssertEqual(tree.help, direct.help)
        XCTAssertNil(AuthRequestDetail(title: "sudo", content: "example").help)
    }

    func testSigningAndReadingUseDistinctPrompts() {
        let signing = AuthRequestKind.sshSigning
        let reading = AuthRequestKind.secretAccess
        XCTAssertTrue(signing.usesKey && reading.usesKey)
        XCTAssertFalse(AuthRequestKind.commandRun.usesKey)
        XCTAssertEqual(signing.waitingTitle, "auth.overlay.waiting.signing".localized)
        XCTAssertEqual(signing.touchHint, "auth.overlay.subtitle.touch.signing".localized)
        XCTAssertEqual(reading.waitingTitle, "auth.overlay.waiting.secret".localized)
        XCTAssertEqual(reading.touchHint, "auth.overlay.subtitle.touch.secret".localized)
    }

    func testDirectoryKeepsPathAndEscapesLineBreaks() {
        let path = "/项目/" + String(repeating: "subfolder/", count: 70) + "end"
        XCTAssertEqual(AuthRequestOverlay.visible(path, singleLine: true), path)
        XCTAssertEqual(AuthRequestOverlay.visible("/a\nb\tc\u{202E}", singleLine: true),
                       "/a⟨U+000A⟩b⟨U+0009⟩c⟨U+202E⟩")
        XCTAssertEqual(AuthRequestOverlay.visible("a\nb\tc"), "a\nb\tc")
    }

    @MainActor
    func testDirectoryUsesOneRowOutsideScrollableInputs() {
        let command = "/bin/echo hello"
        let basic = Metrics.layout(command: command, hasDirectory: true, inputs: [],
                                   hasKeys: false, hasStart: false)
        let extra = Metrics.layout(command: command, hasDirectory: true,
                                   inputs: [.init(title: "stdin", content: "hello")],
                                   hasKeys: false, hasStart: true)
        XCTAssertEqual(basic.inputsHeight, 0)
        XCTAssertLessThan(basic.height, Metrics.heightWithCommand)
        XCTAssertGreaterThan(extra.inputsHeight, 0)
        XCTAssertEqual(extra.height, basic.height + 32 + extra.inputsHeight)
        XCTAssertEqual(extra.commandHeight, basic.commandHeight)
    }

    @MainActor
    func testOtherPromptsKeepTheirOriginalHeights() {
        let dialog = Metrics.layout(command: nil, hasDirectory: false, inputs: [],
                                    hasKeys: false, hasStart: false)
        let sudo = Metrics.layout(command: "sudo whoami", hasDirectory: false, inputs: [],
                                  hasKeys: false, hasStart: false)
        XCTAssertEqual(dialog.height, Metrics.heightCompact)
        XCTAssertEqual(sudo.height, Metrics.heightWithCommand)
    }

    @MainActor
    func testLongCommandAndInputsFitAboveScreenBottom() {
        let text = String(repeating: "echo hello\n", count: 500)
        let layout = Metrics.layout(command: text, hasDirectory: true,
                                    inputs: [.init(title: "script", content: text)],
                                    hasKeys: true, hasStart: true)
        XCTAssertEqual(layout.commandHeight, Metrics.commandMaxHeight)
        XCTAssertGreaterThan(layout.inputsHeight, 0)
        XCTAssertLessThanOrEqual(layout.height + Metrics.topInset, Metrics.screenHeight)
    }
}
