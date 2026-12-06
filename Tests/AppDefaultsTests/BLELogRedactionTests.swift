import XCTest
@testable import immurokApp

final class BLELogRedactionTests: XCTestCase {
    func testKeyWriteKeepsHeaderOnly() {
        let packet = Data([0x62, 0x06, 0x02, 0x01, 0x00, 0xAA, 0xBB, 0xCC])
        XCTAssertEqual(BLELogRedaction.tx(command: 0x62, packet: packet), "62 06 02 01 00 <3B redacted>")
    }

    func testOtherTxUntouched() {
        XCTAssertEqual(BLELogRedaction.tx(command: 0x01, packet: Data([0x01, 0x00])), "01 00")
    }

    func testFingerprintMatchHidesHmac() {
        let frame = Data([0x21, 0x03, 0x00] + [UInt8](repeating: 0xEE, count: 8))
        let out = BLELogRedaction.rx(frame, inFlight: nil, gateDataPending: false)
        XCTAssertEqual(out, "21 03 00 <8B redacted>")
        XCTAssertFalse(out.contains("ee"))
    }

    func testKeyReadAndOtpKeepStatusOnly() {
        let resp = Data([0x00, 0x11, 0x22, 0x33])
        XCTAssertEqual(BLELogRedaction.rx(resp, inFlight: 0x61, gateDataPending: false), "00 <3B redacted>")
        XCTAssertEqual(BLELogRedaction.rx(resp, inFlight: 0x69, gateDataPending: false), "00 <3B redacted>")
        XCTAssertEqual(BLELogRedaction.rx(Data([0x11]), inFlight: 0x61, gateDataPending: false), "11")
    }

    func testGateDataResultRedacted() {
        let resp = Data([0x00, 1, 2, 3, 4, 5, 6])
        XCTAssertEqual(BLELogRedaction.rx(resp, inFlight: nil, gateDataPending: true), "00 <6B redacted>")
    }

    func testStatusWithPiggybackedMatch() {
        var resp = Data([UInt8](repeating: 0x01, count: 10))
        resp.append(contentsOf: [0x21, 0x02, 0x00] + [UInt8](repeating: 0xEE, count: 8))
        let out = BLELogRedaction.rx(resp, inFlight: 0x01, gateDataPending: false)
        XCTAssertTrue(out.hasSuffix("21 02 00 <8B redacted>"))
        XCTAssertFalse(out.contains("ee"))
    }

    func testPlainResponsesUntouched() {
        XCTAssertEqual(BLELogRedaction.rx(Data([0x3c, 0xf2]), inFlight: 0x3C, gateDataPending: false), "3c f2")
    }
}
