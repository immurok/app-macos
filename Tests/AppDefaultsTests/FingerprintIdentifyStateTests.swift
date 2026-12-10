import XCTest
@testable import immurokApp

/// Settings → Test Fingerprint identify mode: which saved slot a touch maps to,
/// when touch actions are suppressed, and when the session ends on its own.
final class FingerprintIdentifyStateTests: XCTestCase {

    // MARK: - page_id → slot

    func testPageIdMapsOneToOneToAuthSlots() {
        // Firmware FP_SLOT / FP_FINGER_ID are identity: page_id == enroll slot.
        for slot in 0..<FingerprintViewModel.authSlotMax {
            XCTAssertEqual(FingerprintIdentifyState.slot(forPageId: UInt16(slot)), slot)
        }
    }

    func testSwitchSlotAndOutOfRangeIdsAreNotIdentified() {
        // The switch-host finger reboots the device before reporting, so a
        // page_id of 5 should never arrive — and must not be shown if it does.
        XCTAssertNil(FingerprintIdentifyState.slot(forPageId: UInt16(FingerprintViewModel.switchSlotIndex)))
        XCTAssertNil(FingerprintIdentifyState.slot(forPageId: 6))
        XCTAssertNil(FingerprintIdentifyState.slot(forPageId: 0xFFFF))
    }

    // MARK: - Suppression

    func testTouchActionsRunNormallyWhenIdle() {
        let state = FingerprintIdentifyState()
        XCTAssertFalse(state.isActive)
        XCTAssertFalse(state.suppressesTouchActions)
    }

    func testTouchActionsSuppressedForWholeSession() {
        var state = FingerprintIdentifyState()
        state.start()
        XCTAssertTrue(state.suppressesTouchActions, "suppressed while waiting")

        _ = state.handleMatch(pageId: 2)
        XCTAssertTrue(state.suppressesTouchActions, "still suppressed after a match, until closed")

        state.stop()
        XCTAssertFalse(state.suppressesTouchActions, "actions come back once closed")
    }

    // MARK: - Matching

    func testMatchWhileIdleIsIgnored() {
        var state = FingerprintIdentifyState()
        XCTAssertEqual(state.handleMatch(pageId: 1), .ignored)
        XCTAssertNil(state.matchedSlot)
    }

    func testEachTouchMovesTheMatch() {
        var state = FingerprintIdentifyState()
        state.start()
        XCTAssertEqual(state.handleMatch(pageId: 0), .identified(slot: 0))
        XCTAssertEqual(state.matchedSlot, 0)
        XCTAssertEqual(state.handleMatch(pageId: 3), .identified(slot: 3))
        XCTAssertEqual(state.matchedSlot, 3)
    }

    func testInvalidIdKeepsPreviousMatch() {
        var state = FingerprintIdentifyState()
        state.start()
        _ = state.handleMatch(pageId: 1)
        XCTAssertEqual(state.handleMatch(pageId: 9), .ignored)
        XCTAssertEqual(state.matchedSlot, 1)
    }

    func testStopClearsMatchAndRestartBeginsFresh() {
        var state = FingerprintIdentifyState()
        state.start()
        _ = state.handleMatch(pageId: 4)
        state.stop()
        XCTAssertNil(state.matchedSlot)

        state.start()
        XCTAssertNil(state.matchedSlot)
        XCTAssertEqual(state.countdown, FingerprintIdentifyState.timeout)
    }

    // MARK: - Timeout

    func testTimesOutWithoutAnyMatch() {
        var state = FingerprintIdentifyState()
        state.start()
        for _ in 1..<FingerprintIdentifyState.timeout {
            XCTAssertFalse(state.tick())
        }
        XCTAssertTrue(state.tick(), "last tick ends the session")
        XCTAssertEqual(state.countdown, 0)
    }

    func testNoTimeoutOnceAFingerWasIdentified() {
        var state = FingerprintIdentifyState()
        state.start()
        for _ in 0..<10 { _ = state.tick() }
        _ = state.handleMatch(pageId: 0)
        for _ in 0..<(FingerprintIdentifyState.timeout * 3) {
            XCTAssertFalse(state.tick(), "popup stays until the user closes it")
        }
        XCTAssertTrue(state.isActive)
    }

    func testTickWhileIdleDoesNothing() {
        var state = FingerprintIdentifyState()
        XCTAssertFalse(state.tick())
        XCTAssertEqual(state.countdown, FingerprintIdentifyState.timeout)
    }
}
