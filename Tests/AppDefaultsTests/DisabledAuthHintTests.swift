import XCTest
@testable import immurokApp

final class DisabledAuthHintTests: XCTestCase {
    @MainActor
    func testPrivacyPromptRequiresAllThreeSignals() async {
        let front = "com.apple.systempreferences"
        let owner = "com.apple.settings.PrivacySecurity.extension"
        let role = "AXSecureTextField"
        XCTAssertTrue(DisabledAuthHint.matchesPrivacyPrompt(front: front, owner: owner, role: role))
        XCTAssertFalse(DisabledAuthHint.matchesPrivacyPrompt(front: "other", owner: owner, role: role))
        XCTAssertFalse(DisabledAuthHint.matchesPrivacyPrompt(front: front, owner: "other", role: role))
        XCTAssertFalse(DisabledAuthHint.matchesPrivacyPrompt(front: front, owner: owner, role: "AXTextField"))
    }

    @MainActor
    func testOnlyExplicitMutePersistsPerFeature() async {
        let name = "DisabledAuthHintTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let touch = DisabledAuthHint(defaults: defaults)
        let gui = DisabledAuthHint(defaults: defaults, gui: true)
        XCTAssertTrue(touch.shouldShow())
        XCTAssertTrue(gui.shouldShow())
        defaults.set(true, forKey: "immurok.guiAuthHint.muted")
        XCTAssertFalse(gui.shouldShow())
        XCTAssertTrue(touch.shouldShow())
        defaults.removeObject(forKey: "immurok.guiAuthHint.muted")
        defaults.set(true, forKey: "immurok.touchIDHint.muted")
        XCTAssertTrue(gui.shouldShow())
        XCTAssertFalse(touch.shouldShow())
    }
}
