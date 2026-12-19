#if UNLOCK_DIAGNOSTICS
import XCTest
@testable import immurokApp

final class UnlockPlanTests: XCTestCase {
    private func runPlan(_ results: [TrialResult]) -> UnlockPlan {
        var plan = UnlockPlan()
        for result in [.observed, .observed] + results {
            guard let trial = plan.next else { XCTFail("Unexpected end"); break }
            plan.rounds.append(UnlockRound(trial: trial, strategy: plan.candidate ?? trial))
            plan.finish(result)
        }
        return plan
    }

    func testAdaptiveCandidates() {
        XCTAssertEqual(runPlan([.dot]).candidate, .A)
        XCTAssertEqual(runPlan([.noDot, .dot]).candidate, .B)
        XCTAssertEqual(runPlan([.blocked, .noDot, .dot]).candidate, .C)
        XCTAssertEqual(runPlan([.blocked, .noDot, .noDot, .noDot, .dot]).candidate, .E)
        XCTAssertNil(runPlan(Array(repeating: .blocked, count: 5)).next)
        XCTAssertNil(runPlan([.noDot, .noDot, .noDot, .dot]).next)
    }

    func testVerificationNeedsThreeConfirmations() {
        XCTAssertEqual(runPlan([.dot, .automatic, .automatic]).next, .verify)
        let done = runPlan([.dot, .automatic, .automatic, .automatic])
        XCTAssertNil(done.next)
        XCTAssertEqual(done.successes, 3)
        for result in [TrialResult.manual, .blocked, .uncertain] {
            let stopped = runPlan([.dot, result])
            XCTAssertNil(stopped.next)
            XCTAssertEqual(stopped.successes, 0)
        }
    }

    func testInterruptedRoundDoesNotChooseAnotherStrategy() {
        XCTAssertEqual(runPlan([.interrupted]).next, .A)
        XCTAssertEqual(runPlan([.interrupted, .dot]).candidate, .A)
        let plan = runPlan([.dot, .automatic, .interrupted])
        XCTAssertEqual(plan.next, .verify)
        XCTAssertEqual(plan.successes, 1)
    }

    func testFocusGate() {
        for active: Int32? in [nil, 1, 2] {
            for owner: Int32? in [nil, 1, 2] {
                for secure in [true, false] {
                    let allowed = UnlockPlan.focusAllowsInput(password: true, front: 1, active: active, owner: owner, secure: secure)
                    XCTAssertEqual(allowed, secure && owner == 1 && active != 2)
                }
            }
        }
        XCTAssertTrue(UnlockPlan.focusAllowsInput(password: false, front: 1, active: nil, owner: nil, secure: false))
        XCTAssertFalse(UnlockPlan.focusAllowsInput(password: false, front: 1, active: 1, owner: 2, secure: false))
    }

    func testReport() throws {
        let plan = runPlan([.noDot, .dot, .manual])
        let json = try JSONEncoder().encode(plan)
        let decoded = try JSONDecoder().decode(UnlockPlan.self, from: json)
        XCTAssertEqual(plan.markdown, decoded.markdown)
        XCTAssertTrue(plan.markdown.contains("verify (B)"))
    }
}
#endif
