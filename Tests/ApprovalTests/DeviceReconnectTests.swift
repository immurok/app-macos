import XCTest
@testable import immurokApp

final class DeviceReconnectTests: XCTestCase {
    private let saved = UUID()
    private let other = UUID()

    func testPreferredDeviceWinsRegardlessOfServiceDiscoveryOrder() {
        var search = DeviceReconnectPolicy()
        XCTAssertEqual(search.next(in: [other, saved], preferred: saved, now: 0), saved)
        XCTAssertEqual(search.next(in: [saved, other], preferred: saved, now: 0), saved)
        XCTAssertEqual(search.next(in: [other], preferred: saved, now: 0), other)
        XCTAssertEqual(search.next(in: [other], preferred: nil, now: 0), other)
        XCTAssertNil(search.next(in: [], preferred: saved, now: 0))
    }

    func testNamesAreOptionalDisplayData() {
        XCTAssertEqual(DeviceReconnectPolicy.displayName(nil), "immurok")
        XCTAssertEqual(DeviceReconnectPolicy.displayName(""), "immurok")
        for name in ["Katsu Key", "我的钥匙 🔑", "Host 2"] {
            XCTAssertEqual(DeviceReconnectPolicy.displayName(name), name)
        }
    }

    func testRejectedIdentitySkipsToNextCandidateEvenAfterWake() {
        var search = DeviceReconnectPolicy()
        search.failed(other, identityMismatch: true, now: 10)
        XCTAssertEqual(search.next(in: [other, saved], preferred: nil, now: 10), saved)
        search.restart()
        XCTAssertNil(search.next(in: [other], preferred: nil, now: 69))
        XCTAssertEqual(search.next(in: [other], preferred: nil, now: 70), other)
    }

    func testAllRejectedCandidatesSleepUntilRetryOrEarlierPoll() {
        var search = DeviceReconnectPolicy()
        search.failed(saved, identityMismatch: true, now: 0)
        search.failed(other, identityMismatch: true, now: 2)
        let ids = [saved, other]
        var now: TimeInterval = 2
        for delay: TimeInterval in [1, 5, 10, 30, 12] {
            XCTAssertNil(search.next(in: ids, preferred: saved, now: now))
            XCTAssertEqual(search.nextDelay(in: ids, now: now), delay)
            now += delay
        }
        XCTAssertEqual(now, 60)
        XCTAssertEqual(search.next(in: ids, preferred: saved, now: now), saved)
    }

    func testNoDeviceBackoffIsBoundedAndRefreshRestartsIt() {
        var search = DeviceReconnectPolicy()
        for delay: TimeInterval in [1, 5, 10, 30, 30, 30] {
            XCTAssertEqual(search.nextDelay(in: [], now: 0), delay)
        }
        search.restart()
        XCTAssertEqual(search.nextDelay(in: [], now: 0), 1)
    }

    func testFailedConnectionDoesNotStarveOtherDevices() {
        var search = DeviceReconnectPolicy()
        search.failed(saved, identityMismatch: false, now: 0)
        XCTAssertEqual(search.next(in: [saved, other], preferred: saved, now: 0), other)
        XCTAssertNil(search.next(in: [saved], preferred: saved, now: 0))
        XCTAssertEqual(search.nextDelay(in: [saved], now: 0), 1)
        XCTAssertEqual(search.next(in: [saved], preferred: saved, now: 1), saved)
    }

    func testSlowFailuresCannotAlternateWithoutBackoff() {
        var search = DeviceReconnectPolicy()
        let ids = [saved, other]
        search.failed(saved, identityMismatch: false, now: 10)
        XCTAssertEqual(search.next(in: ids, preferred: saved, now: 10), other)
        search.failed(other, identityMismatch: false, now: 20)
        XCTAssertNil(search.next(in: ids, preferred: saved, now: 20))
        XCTAssertEqual(search.nextDelay(in: ids, now: 20), 1)
        XCTAssertEqual(search.next(in: ids, preferred: saved, now: 21), saved)
    }

    func testNewIdentityNeedsSuccessfulChallenge() {
        let payload = Data(repeating: 7, count: 8)
        let response = Data([0x38]) + payload
        XCTAssertEqual(DeviceReconnectPolicy.decision(response: response, soleCandidate: false) {
            $0 == payload
        }, .verified)
        XCTAssertEqual(DeviceReconnectPolicy.decision(response: response, soleCandidate: true) {
            _ in false
        }, .reject)
    }

    func testUnpairedReplyOnlyOffersSetupForSoleCandidate() {
        for status: UInt8 in [0xF2, 0xFF] {
            let response = Data([0x38, status])
            for sole in [true, false] {
                XCTAssertEqual(DeviceReconnectPolicy.decision(response: response, soleCandidate: sole) { _ in
                    XCTFail("A pairing status has no proof to verify")
                    return true
                }, sole ? .setup : .reject)
            }
        }
    }

    func testLostOrMalformedReplyNeverAuthorizesOrStartsPairing() {
        for response in [nil, Data(), Data([0xFD]), Data([0x38]), Data([0x38, 0x00]),
                         Data(repeating: 0x38, count: 10), Data(repeating: 0x11, count: 9)] {
            XCTAssertEqual(DeviceReconnectPolicy.decision(response: response, soleCandidate: true) { _ in
                XCTFail("Invalid response")
                return true
            }, .retry)
        }
    }
}
