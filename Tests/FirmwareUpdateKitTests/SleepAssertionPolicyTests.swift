// Tests/FirmwareUpdateKitTests/SleepAssertionPolicyTests.swift
import XCTest
@testable import FirmwareUpdateKit

final class SleepAssertionPolicyTests: XCTestCase {
    func testOldFirmwareHolds() {
        XCTAssertTrue(SleepAssertionPolicy.shouldHold(firmware: "1.9.1"))
        XCTAssertTrue(SleepAssertionPolicy.shouldHold(firmware: "1.9.1.911a"))
        XCTAssertTrue(SleepAssertionPolicy.shouldHold(firmware: "1.2.27"))
    }

    func testFixedFirmwareDoesNotHold() {
        XCTAssertFalse(SleepAssertionPolicy.shouldHold(firmware: "1.9.2"))
        XCTAssertFalse(SleepAssertionPolicy.shouldHold(firmware: "1.9.3.3482"))
        XCTAssertFalse(SleepAssertionPolicy.shouldHold(firmware: "1.10.0"))
        XCTAssertFalse(SleepAssertionPolicy.shouldHold(firmware: "2.0.0.abcd"))
    }

    func testNeverConnectedDoesNotHold() {
        XCTAssertFalse(SleepAssertionPolicy.shouldHold(firmware: nil))
    }

    func testUnparsableHolds() {
        XCTAssertTrue(SleepAssertionPolicy.shouldHold(firmware: ""))
        XCTAssertTrue(SleepAssertionPolicy.shouldHold(firmware: "1.9"))
        XCTAssertTrue(SleepAssertionPolicy.shouldHold(firmware: "garbage"))
    }
}
