import XCTest
@testable import AuthInjectionKit

final class SecureFieldClassifierTests: XCTestCase {
    private let accepted: Set<String> = ["secure text field", "安全文本栏"]

    private func isSecure(role: String?, subrole: String?, desc: String?) -> Bool {
        SecureFieldClassifier.isSecureField(role: role, subrole: subrole, roleDescription: desc,
                                            secureRoleDescriptions: accepted)
    }

    func testStandardSubroleAndRole() {
        XCTAssertTrue(isSecure(role: "AXTextField", subrole: "AXSecureTextField", desc: nil))
        XCTAssertTrue(isSecure(role: "AXSecureTextField", subrole: nil, desc: nil))
    }

    /// Enpass 6.12（Qt）实测形态：AXTextField、无 subrole、角色描述是系统原文。
    func testQtFieldWithoutSubroleRecognizedByRoleDescription() {
        XCTAssertTrue(isSecure(role: "AXTextField", subrole: nil, desc: "secure text field"))
        XCTAssertTrue(isSecure(role: "AXTextField", subrole: "", desc: " Secure Text Field "))
        XCTAssertTrue(isSecure(role: "AXTextField", subrole: nil, desc: "安全文本栏"))
    }

    func testPlainAndSearchFieldsRejected() {
        XCTAssertFalse(isSecure(role: "AXTextField", subrole: nil, desc: "text field"))
        XCTAssertFalse(isSecure(role: "AXTextField", subrole: nil, desc: "search text field"))
        XCTAssertFalse(isSecure(role: "AXTextField", subrole: nil, desc: nil))
        XCTAssertFalse(isSecure(role: "AXTextField", subrole: nil, desc: ""))
    }

    /// 上报了别的 subrole 的元素不走角色描述兜底。
    func testOtherSubroleNotOverriddenByRoleDescription() {
        XCTAssertFalse(isSecure(role: "AXTextField", subrole: "AXSearchField", desc: "secure text field"))
    }

    /// 角色描述只对 AXTextField 生效，别的角色写着同一句话也不算。
    func testRoleDescriptionOnlyAppliesToTextField() {
        XCTAssertFalse(isSecure(role: "AXStaticText", subrole: nil, desc: "secure text field"))
        XCTAssertFalse(isSecure(role: nil, subrole: nil, desc: "secure text field"))
    }
}
