import XCTest
@testable import immurokApp

final class QuickFillTypingTests: XCTestCase {
    /// Uses the machine's current keyboard layout; holds for any Latin layout.
    func testLayoutMapPrefersSimplestStroke() throws {
        let map = QuickFillTyping.currentLayoutMap()
        try XCTSkipIf(map.isEmpty, "no Unicode keyboard layout available")
        let lower = try XCTUnwrap(map["a".utf16.first!])
        let upper = try XCTUnwrap(map["A".utf16.first!])
        XCTAssertEqual(lower.keyCode, upper.keyCode)
        XCTAssertFalse(lower.shift)
        XCTAssertFalse(lower.option)
        XCTAssertTrue(upper.shift)
        XCTAssertFalse(upper.option)
    }
}
