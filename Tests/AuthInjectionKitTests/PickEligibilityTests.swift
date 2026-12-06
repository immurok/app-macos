import XCTest
@testable import AuthInjectionKit

final class PickEligibilityTests: XCTestCase {
    private func eval(_ host: PickHost, secure: Bool = true,
                      web: PickWebContext = .none, container: String? = "AXWindow") -> PickEligibility {
        PickEligibility.evaluate(host: host, isSecureField: secure, web: web, containerRole: container)
    }

    func testNonPasswordElementRejected() {
        XCTAssertEqual(eval(.app, secure: false), .notPasswordField)
        XCTAssertEqual(eval(.extensionBrowser, secure: false, web: .extensionPage), .notPasswordField)
    }

    func testNativeAppPasswordFieldEligible() {
        XCTAssertEqual(eval(.app), .eligible)
        XCTAssertEqual(eval(.app, container: "AXSheet"), .eligible)
        // 1Password 类 Chromium 内核 App：上行链断，拿不到容器。
        XCTAssertEqual(eval(.app, container: nil), .eligible)
        // Electron App 自己的页面。
        XCTAssertEqual(eval(.app, web: .otherWebContent), .eligible)
        XCTAssertEqual(eval(.app, web: .webPage), .eligible)
    }

    func testExtensionPageInSupportedBrowserEligible() {
        XCTAssertEqual(eval(.extensionBrowser, web: .extensionPage), .eligible)
    }

    func testWebPageLoginFieldInBrowserRejected() {
        XCTAssertEqual(eval(.extensionBrowser, web: .webPage), .webPageField)
        XCTAssertEqual(eval(.extensionBrowser, web: .otherWebContent), .webPageField)
    }

    func testBrowserNativeFieldOnlyInSheet() {
        XCTAssertEqual(eval(.extensionBrowser, container: "AXSheet"), .eligible)
        XCTAssertEqual(eval(.extensionBrowser, container: "AXWindow"), .unsupportedPlacement)
        XCTAssertEqual(eval(.extensionBrowser, container: nil), .unsupportedPlacement)
    }

    func testUnsupportedBrowserRejectedWhateverIsUnderCursor() {
        XCTAssertEqual(eval(.otherBrowser), .unsupportedBrowser)
        XCTAssertEqual(eval(.otherBrowser, secure: false), .unsupportedBrowser)
        XCTAssertEqual(eval(.otherBrowser, web: .extensionPage), .unsupportedBrowser)
        XCTAssertEqual(eval(.otherBrowser, container: "AXSheet"), .unsupportedBrowser)
    }

    func testExtensionPageOutsideKnownBrowserRejected() {
        XCTAssertEqual(eval(.app, web: .extensionPage), .unsupportedBrowser)
    }

    func testClassifyWebAreaURL() {
        XCTAssertEqual(PickWebContext.classify(webAreaURL: "chrome-extension://abc/popup/index.html#/lock"), .extensionPage)
        XCTAssertEqual(PickWebContext.classify(webAreaURL: "moz-extension://uuid/popup.html"), .extensionPage)
        XCTAssertEqual(PickWebContext.classify(webAreaURL: "https://example.com/login"), .webPage)
        XCTAssertEqual(PickWebContext.classify(webAreaURL: "HTTP://example.com"), .webPage)
        XCTAssertEqual(PickWebContext.classify(webAreaURL: "file:///Applications/X.app/index.html"), .otherWebContent)
        XCTAssertEqual(PickWebContext.classify(webAreaURL: "chrome://settings"), .otherWebContent)
        XCTAssertEqual(PickWebContext.classify(webAreaURL: nil), .otherWebContent)
        XCTAssertEqual(PickWebContext.classify(webAreaURL: ""), .otherWebContent)
    }
}
