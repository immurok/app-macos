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

    func testOptionOnlyDetection() {
        XCTAssertTrue(GlobalHotKey.isOptionOnly([.option]))
        XCTAssertTrue(GlobalHotKey.isOptionOnly([.option, .shift]))
        XCTAssertFalse(GlobalHotKey.isOptionOnly([.option, .control]))
        XCTAssertFalse(GlobalHotKey.isOptionOnly([.option, .command]))
        XCTAssertFalse(GlobalHotKey.isOptionOnly([.control]))
        XCTAssertFalse(GlobalHotKey.isOptionOnly([.shift]))
    }
}
