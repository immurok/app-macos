import XCTest
@testable import AuthInjectionKit

final class PasskeySignInSheetTests: XCTestCase {
    private func press(rows: Int, buttons: Int = 1, enabled: Bool? = true) -> Bool {
        PasskeySignInSheet.shouldPressContinue(credentialRows: rows, continueButtons: buttons, continueEnabled: enabled)
    }

    func testIdentifiersMatchCapturedSheet() {
        // AXIdentifier values captured from Chrome's passkey sign-in sheet.
        XCTAssertEqual(PasskeySignInSheet.sheetIdentifier, "AuthorizationView")
        XCTAssertEqual(PasskeySignInSheet.continueButtonIdentifier, "CredentialPickerContinueButton")
    }

    func testPasswordsBuiltinFillsThePromptAfterContinue() {
        // Path 1b is enabled by the item that can fill the next step; without it, pressing
        // Continue would leave the user at a password prompt nobody fills.
        let pw = AutomationItem.builtinDefaults().first { $0.builtinKey == "passwords" }!
        XCTAssertTrue(pw.matches(bundleID: PasskeySignInSheet.passwordFieldOwnerBundleID))
        XCTAssertEqual(pw.submitStrategy, .generic)
    }

    func testPressesForOnePasskeyAsCaptured() {
        XCTAssertTrue(press(rows: 1))
    }

    func testPressesWhenEnabledStateUnknown() {
        XCTAssertTrue(press(rows: 1, enabled: nil))
    }

    func testRefusesDisabledContinue() {
        XCTAssertFalse(press(rows: 1, enabled: false))
    }

    func testRefusesSeveralPasskeys() {
        // The user has to pick the account: Continue would sign in with whichever row is selected.
        XCTAssertFalse(press(rows: 2))
    }

    func testRefusesSheetWithoutCredentialList() {
        // e.g. a sheet that saves a new passkey, or a changed layout.
        XCTAssertFalse(press(rows: 0))
    }

    func testRefusesMissingOrDuplicateContinue() {
        XCTAssertFalse(press(rows: 1, buttons: 0))
        XCTAssertFalse(press(rows: 1, buttons: 2))
    }
}
