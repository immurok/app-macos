import XCTest
@testable import AuthInjectionKit

final class ButtonTargetTests: XCTestCase {
    func testExistingConfigurationWithoutButtonStillDecodes() throws {
        var item = AutomationItem.newCustom()
        item.bundleIDs = ["com.example.app"]
        let legacy = try JSONEncoder().encode(item)
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("buttonTarget"))
        let restored = try JSONDecoder().decode(AutomationItem.self, from: legacy)
        XCTAssertEqual(restored, item)
        XCTAssertTrue(restored.isValid)
    }

    func testPressButtonRequiresIdentifiableControlAndValidApp() throws {
        var item = AutomationItem.newCustom()
        item.bundleIDs = ["com.example.app"]
        item.submitStrategy = .pressButton
        XCTAssertFalse(item.isValid)
        item.buttonTarget = ButtonTarget(role: "AXButton", identifier: nil, label: " ")
        XCTAssertFalse(item.isValid)
        item.buttonTarget = ButtonTarget(role: "AXButton", identifier: "confirm", label: nil)
        XCTAssertTrue(item.isValid)
        item.buttonTarget = ButtonTarget(role: "AXLink", identifier: nil, label: "Unlock")
        XCTAssertTrue(item.isValid)
        let data = try JSONEncoder().encode(item)
        XCTAssertEqual(try JSONDecoder().decode(AutomationItem.self, from: data), item)
        item.bundleIDs = ["bad id"]
        XCTAssertFalse(item.isValid)
    }
}
