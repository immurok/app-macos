import XCTest
@testable import AuthInjectionKit

final class LocalAuthPageClassifierTests: XCTestCase {
    private func btn(_ title: String?, subrole: String? = nil) -> LocalAuthNodeInfo {
        LocalAuthNodeInfo(role: "AXButton", subrole: subrole, title: title)
    }
    private func img(_ id: String?) -> LocalAuthNodeInfo { LocalAuthNodeInfo(role: "AXImage", identifier: id) }
    private let text = LocalAuthNodeInfo(role: "AXStaticText")

    func testPasswordPage() {
        let nodes = [text, LocalAuthNodeInfo(role: "AXTextField", subrole: "AXSecureTextField"), btn("OK"), btn("Cancel")]
        XCTAssertEqual(LocalAuthPageClassifier.classify(nodes), .passwordPage)
    }

    func testTouchIDPageUnchangedLanguageIndependent() {
        // 原规则：touchid 图标 + 两个按钮 → 第一个，标题无关
        let nodes = [img("touchid"), text, btn("パスワードを使用…"), btn("キャンセル")]
        XCTAssertEqual(LocalAuthPageClassifier.classify(nodes), .biometricPage(passwordButtonIndex: 2))
    }

    func testWatchPageWithoutTouchIDIcon() {
        // Watch 页（实测截图，系统设置解锁）：Watch 图标、无 touchid，[Use Password…, Cancel]
        let nodes = [img("watch"), text, text, btn("Use Password…"), btn("Cancel")]
        XCTAssertEqual(LocalAuthPageClassifier.classify(nodes), .biometricPage(passwordButtonIndex: 3))
    }

    func testWatchPageCancelFirst() {
        let nodes = [text, btn("取消"), btn("输入密码")]
        XCTAssertEqual(LocalAuthPageClassifier.classify(nodes), .biometricPage(passwordButtonIndex: 2))
    }

    func testWatchPageCancelBySubrole() {
        let nodes = [text, btn("Enter Password"), btn("Dismiss", subrole: "AXCancelButton")]
        XCTAssertEqual(LocalAuthPageClassifier.classify(nodes), .biometricPage(passwordButtonIndex: 1))
    }

    func testOnlyCancelMeansNoPasswordFallback() {
        XCTAssertEqual(LocalAuthPageClassifier.classify([img("watch"), btn("Cancel")]), .unknown)
    }

    func testUnknownLanguageWithoutTouchIDIconIsNotGuessed() {
        // 无法识别哪个是取消 → 不猜
        XCTAssertEqual(LocalAuthPageClassifier.classify([btn("Zzz"), btn("Yyy")]), .unknown)
    }

    func testAmbiguousMultipleNonCancelIsNotGuessed() {
        XCTAssertEqual(LocalAuthPageClassifier.classify([btn("A"), btn("B"), btn("Cancel")]), .unknown)
    }

    func testSingleNonCancelButtonAloneIsNotGuessed() {
        XCTAssertEqual(LocalAuthPageClassifier.classify([btn("Enter Password")]), .unknown)
    }
}
