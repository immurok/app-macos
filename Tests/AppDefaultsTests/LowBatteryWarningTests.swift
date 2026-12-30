import XCTest
@testable import immurokApp

final class LowBatteryWarningTests: XCTestCase {
    func testThresholdAndLivePercentage() {
        var warning = LowBatteryWarning.ready
        XCTAssertNil(warning.update(level: 16, screenLocked: false).panelLevel)
        let first = warning.update(level: 15, screenLocked: false)
        XCTAssertTrue(first.notify)
        XCTAssertEqual(first.panelLevel, 15)
        let next = warning.update(level: 0, screenLocked: false)
        XCTAssertFalse(next.notify)
        XCTAssertEqual(next.panelLevel, 0)
        XCTAssertNil(warning.update(level: 18, screenLocked: false).panelLevel)
    }

    func testDismissalSurvivesReconnectUntilChargeReachesThirtyPercent() {
        var warning = LowBatteryWarning.ready
        _ = warning.update(level: 14, screenLocked: false)
        warning = .acknowledged
        for level: Int? in [nil, 11, 29, 255, 15] {
            let result = warning.update(level: level, screenLocked: false)
            XCTAssertFalse(result.notify)
            XCTAssertNil(result.panelLevel)
        }
        XCTAssertEqual(LowBatteryWarning.lowLevel(11), 11)
        XCTAssertNil(warning.update(level: 30, screenLocked: false).panelLevel)
        XCTAssertTrue(warning.update(level: 15, screenLocked: false).notify)
    }

    func testPendingWarningResumesAfterUnlockOrReconnect() {
        var warning = LowBatteryWarning.ready
        let locked = warning.update(level: 10, screenLocked: true)
        XCTAssertTrue(locked.notify)
        XCTAssertNil(locked.panelLevel)
        XCTAssertNil(warning.update(level: nil, screenLocked: false).panelLevel)
        let visible = warning.update(level: 9, screenLocked: false)
        XCTAssertFalse(visible.notify)
        XCTAssertEqual(visible.panelLevel, 9)
        XCTAssertNil(warning.update(level: 9, screenLocked: true).panelLevel)
        _ = warning.update(level: 36, screenLocked: true)
        XCTAssertNil(warning.update(level: 36, screenLocked: false).panelLevel)
    }
}
