import XCTest
@testable import immurokApp

final class KeystoreBatchTests: XCTestCase {
    func testContinuousImportUsesOnlyBoundaryResets() {
        for count in [1, 100, 128] {
            var resets = 0, touches = 0, seconds = 0, expiry = 0
            let batch = KeystoreBatch(current: { true }, reset: { boundary, reply in
                XCTAssertEqual(boundary, resets == 0 ? .start : .finish)
                resets += 1
                expiry = 0
                reply(true)
            })
            var completed: Int?
            batch.run(count: count, row: { index, reply in
                XCTAssertEqual(resets, 1)
                if seconds >= expiry { touches += 1 }
                expiry = seconds + 10
                seconds += 2
                reply(true)
            }, completion: { total, clean in
                XCTAssertTrue(clean)
                completed = total
            })
            XCTAssertEqual(completed, count)
            XCTAssertEqual(touches, 1)
            XCTAssertEqual(resets, 2)
        }
    }

    func testFailedRowStopsAndCleansUpOnlyOriginalDevice() {
        for disconnected in [false, true] {
            var active = true, resets = 0
            var rows: [Int] = []
            var completed: Int?
            let batch = KeystoreBatch(current: { active }, reset: { boundary, reply in
                XCTAssertEqual(boundary, resets == 0 ? .start : .finish)
                resets += 1
                reply(true)
            })
            batch.run(count: 128, row: { index, reply in
                rows.append(index)
                if index == 2 { active = !disconnected }
                reply(index != 2)
            }, completion: { total, clean in
                XCTAssertEqual(clean, !disconnected)
                completed = total
            })
            XCTAssertEqual(rows, [0, 1, 2])
            XCTAssertEqual(completed, 2)
            XCTAssertEqual(resets, disconnected ? 1 : 2)
        }
    }

    func testBusyAfterLastRowSchedulesRecoveryWithoutReplayingWrites() {
        var writes = 0
        var cleanup = AuthorizationCleanup.idle
        let batch = KeystoreBatch(current: { true }, reset: { boundary, reply in
            if boundary == .start {
                XCTAssertFalse(boundary.requiresCleanup)
                reply(true)
            } else {
                cleanup = cleanup.afterBusy(requiresBarrier: boundary.requiresCleanup)
                reply(false)
            }
        })
        batch.run(count: 100, row: { _, reply in
            writes += 1
            reply(true)
        }) { completed, clean in
            XCTAssertEqual(completed, 100)
            XCTAssertFalse(clean)
        }
        XCTAssertEqual(writes, 100)
        XCTAssertEqual(cleanup.retryDelay, 2)
    }

    func testMissingAcknowledgementPreventsWrites() {
        let batch = KeystoreBatch(current: { true }, reset: { boundary, reply in
            XCTAssertEqual(boundary, .start)
            reply(false)
        })
        var finished = false
        batch.run(count: 100, row: { _, _ in XCTFail() }) { completed, clean in
            XCTAssertEqual(completed, 0)
            XCTAssertFalse(clean)
            finished = true
        }
        XCTAssertTrue(finished)
    }
}
