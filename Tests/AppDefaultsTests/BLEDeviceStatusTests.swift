import XCTest
@testable import immurokApp

final class BLEDeviceStatusTests: XCTestCase {
    func testReadFailureDiffersFromAnEmptyDevice() throws {
        XCTAssertNil(BLEManager.DeviceStatus(response: nil))
        XCTAssertNil(BLEManager.DeviceStatus(response: Data([0, 0])))
        XCTAssertNil(BLEManager.DeviceStatus(response: Data([0xff, 0, 0])))
        let status = try XCTUnwrap(BLEManager.DeviceStatus(response: Data([0, 0, 0])))
        XCTAssertEqual(status.bitmap, 0)
        XCTAssertFalse(status.paired)
        XCTAssertNil(status.battery)
        XCTAssertNil(status.firmware)
    }

    func testFirmwareVersionWithAndWithoutBuildNumber() throws {
        let packet = Data([0, 5, 1, 80, 1, 9, 6])
        let older = try XCTUnwrap(BLEManager.DeviceStatus(response: packet))
        XCTAssertEqual(older.firmware, "1.9.6")
        let current = try XCTUnwrap(BLEManager.DeviceStatus(response: packet + Data([0xe9, 0x72])))
        XCTAssertEqual(current.bitmap, 5)
        XCTAssertTrue(current.paired)
        XCTAssertEqual(current.battery, 80)
        XCTAssertEqual(current.firmware, "1.9.6.e972")
    }
}
