import AppKit
import Carbon.HIToolbox
import XCTest
@testable import immurokApp

final class GlobalHotKeyTests: XCTestCase {
    func testCarbonModifiersMapping() {
        XCTAssertEqual(GlobalHotKey.carbonModifiers([.control]), UInt32(controlKey))
        XCTAssertEqual(GlobalHotKey.carbonModifiers([.command, .shift]), UInt32(cmdKey | shiftKey))
        XCTAssertEqual(GlobalHotKey.carbonModifiers([.option, .capsLock]), UInt32(optionKey))
        XCTAssertEqual(GlobalHotKey.carbonModifiers([]), 0)
    }
}
