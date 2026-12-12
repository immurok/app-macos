import XCTest
@testable import AuthInjectionKit

final class AutomationIPCTests: XCTestCase {
    func testParsesAllAutomationCommandsAndStatus() {
        XCTAssertEqual(AutomationIPCCommand.parse("STATUS"), .success(.status))
        XCTAssertEqual(AutomationIPCCommand.parse("AUTOMATION:LIST"), .success(.list))
        XCTAssertNil(AutomationIPCCommand.parse("PING"))

        let id = UUID()
        let b64Secret = Data("my-secret".utf8).base64EncodedString()
        XCTAssertEqual(
            AutomationIPCCommand.parse("AUTOMATION:SET_SECRET:\(id.uuidString):\(b64Secret)"),
            .success(.setSecret(id: id, secretData: Data("my-secret".utf8)))
        )
        XCTAssertEqual(
            AutomationIPCCommand.parse("AUTOMATION:TOGGLE:\(id.uuidString):1"),
            .success(.toggle(id: id, enabled: true))
        )
        XCTAssertEqual(
            AutomationIPCCommand.parse("AUTOMATION:DELETE:\(id.uuidString)"),
            .success(.delete(id: id))
        )
        XCTAssertEqual(
            AutomationIPCCommand.parse("AUTOMATION:DELETE:not-a-uuid"),
            .failure(.invalidFormat)
        )
    }

    func testValidatorBlocksRequirementInjectionAndLoginPasswordOverwrite() {
        let malicious = AutomationItem(
            id: UUID(),
            name: "Bad",
            enabled: true,
            builtinKey: nil,
            targetKind: .app,
            bundleIDs: ["com.bad\" or \"1\"=\"1"],
            signing: .applePlatform,
            extensionOrigin: nil,
            urlFragment: nil,
            fieldAXIdentifier: nil,
            submitStrategy: .generic
        )
        XCTAssertEqual(AutomationIPCValidator.validateUpsert(malicious), .failure(.invalidItem))

        let touchID = AutomationItem.builtinDefaults().first { $0.isTouchIDAutoFill }!
        XCTAssertFalse(AutomationIPCValidator.canSetSecret(for: touchID))

        let onePass = AutomationItem.builtinDefaults().first { $0.builtinKey == "1password" }!
        XCTAssertTrue(AutomationIPCValidator.canSetSecret(for: onePass))
    }

    func testRedactedLogLineMasksSecretsAndListNeverSerializesPasswords() throws {
        let id = UUID()
        let redacted = AutomationIPCValidator.redactedLogLine(
            for: "AUTOMATION:SET_SECRET:\(id.uuidString):c3VwZXItc2VjcmV0"
        )
        XCTAssertFalse(redacted.contains("c3VwZXItc2VjcmV0"))
        XCTAssertTrue(redacted.contains("<redacted>"))

        let item = AutomationItem.builtinDefaults().first { $0.builtinKey == "appstore" }!
        let resp = AutomationListResponse(items: [AutomationListEntry(item: item, hasPassword: true)])
        let json = String(data: try JSONEncoder().encode(resp), encoding: .utf8)!
        XCTAssertTrue(json.contains("\"hasPassword\":true"))
        XCTAssertFalse(json.contains("secret"))
    }
}
