import ApprovalKit
import Security
import XCTest

final class PeerSigningTests: XCTestCase {
    func testBothPeersRequireTheExpectedSignerAndIdentifier() throws {
        for (id, policy) in [("com.immurok.app", immurokAppRequirement),
                             ("com.immurok.imk", cliRequirement)] {
            let prefix = "identifier \"\(id)\" and "
            XCTAssertTrue(policy.hasPrefix(prefix))
            let signer = String(policy.dropFirst(prefix.count))
            #if IMMUROK_LOCAL_DEVELOPMENT
            XCTAssertNotNil(signer.range(of: #"^certificate leaf = H"[0-9A-Fa-f]{40}"$"#,
                                         options: .regularExpression))
            #else
            XCTAssertEqual(signer, "anchor apple generic and "
                + "certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and "
                + "certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and "
                + "certificate leaf[subject.OU] = UH43X23J62")
            #endif
            var requirement: SecRequirement?
            XCTAssertEqual(SecRequirementCreateWithString(policy as CFString, [], &requirement), errSecSuccess)
            XCTAssertNotNil(requirement)
        }
        XCTAssertEqual(cliRequirement, immurokAppRequirement.replacingOccurrences(
            of: "com.immurok.app", with: "com.immurok.imk"))
    }
}
