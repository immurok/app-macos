import AppKit
import XCTest
@testable import immurokApp

final class SettingsPreferencesTests: XCTestCase {
    func testFeatureDefaultsRespectSavedChoices() throws {
        let suite = "com.immurok.tests.features.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let features = ["sudoAuthEnabled", "screenUnlockEnabled", "authorizationEnabled", "quickFillEnabled"]
        AppDefaults.register(in: defaults)
        for feature in features {
            let key = "immurok.\(feature)"
            XCTAssertTrue(defaults.bool(forKey: key), feature)
            defaults.set(false, forKey: key)
        }
        AppDefaults.register(in: defaults)
        for feature in features {
            XCTAssertFalse(defaults.bool(forKey: "immurok.\(feature)"), feature)
        }
    }

    @MainActor
    func testWindowAppliesPinOnAttachmentAndOnToggle() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let view = WindowLevelSetter.LevelView()
        view.desiredLevel = .floating
        window.contentView = view
        XCTAssertEqual(window.level, .floating)
        view.desiredLevel = .normal
        XCTAssertEqual(window.level, .normal)
        view.desiredLevel = .floating
        XCTAssertEqual(window.level, .floating)
    }
}
