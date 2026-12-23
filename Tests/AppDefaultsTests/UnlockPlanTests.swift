#if UNLOCK_DIAGNOSTICS
import XCTest
@testable import immurokApp

final class UnlockPlanTests: XCTestCase {
    private func play(_ results: [TrialResult]) -> UnlockPlan {
        var plan = UnlockPlan()
        for result in results {
            guard let trial = plan.next, let strategy = plan.strategy else { XCTFail("Unexpected end"); break }
            plan.rounds.append(UnlockRound(trial: trial, strategy: strategy))
            plan.finish(result)
        }
        return plan
    }

    private func markers(_ results: [TrialResult]) -> UnlockPlan {
        play([.observed, .skipped] + results)
    }

    func testDesktopAndLockPreflight() {
        for ax in [true, false] {
            for post in [true, false] {
                let access = UnlockAccess(ax: ax, post: post)
                XCTAssertEqual(access.blocker == nil, ax && post)
            }
        }
        // #13: the 27.4 report had AX=true, post=false in all nine rounds.
        let blocked = UnlockAccess(ax: true, post: false)
        var plan = UnlockPlan()
        plan.rounds.append(UnlockRound(trial: .manual, strategy: .manual, desktop: blocked))
        plan.halt(blocked.blocker!)
        plan.finish(.observed)
        XCTAssertNil(plan.next)
        XCTAssertEqual(plan.rounds.count, 1)
        XCTAssertEqual(plan.rounds[0].result, .blocked)
        XCTAssertNil(plan.rounds[0].dispatchMs)
        XCTAssertTrue(plan.markdown.contains("preflight failed"))

        var lost = markers([.noDot])
        lost.rounds.append(UnlockRound(trial: .B, strategy: .B, desktop: UnlockAccess(ax: true, post: true), locked: blocked))
        lost.halt("Locked: event posting unavailable")
        XCTAssertNil(lost.next)
        XCTAssertNil(lost.candidate)
        XCTAssertEqual(lost.rounds.last?.locked, blocked)
    }

    func testRegularUnlockStopsWithoutCandidate() {
        XCTAssertEqual(play([.observed]).next, .baseline)
        let good = play([.observed, .automatic])
        XCTAssertNil(good.next)
        XCTAssertNil(good.candidate)
        XCTAssertEqual(good.successes, 0)
        for result: TrialResult in [.manual, .uncertain, .blocked, .skipped] {
            XCTAssertEqual(play([.observed, result]).next, .A)
        }
    }

    func testOptionalActivationDoesNotRequirePasswordOrMarker() {
        var plan = play([.observed])
        plan.skipBaseline(observeFocus: true)
        XCTAssertEqual(plan.next, .focus)
        XCTAssertEqual(plan.rounds.last?.result, .skipped)
        var round = UnlockRound(trial: .focus, strategy: .focus)
        XCTAssertFalse(round.trial.usesPassword)
        XCTAssertTrue(round.acceptMatch(at: 10))
        XCTAssertFalse(round.canSubmitBaseline)
        XCTAssertEqual(round.resultAtUnlock(pending: false), .observed)
        plan.rounds.append(round)
        plan.finish(.observed)
        XCTAssertEqual(plan.next, .A)
    }

    func testRepeatedMatchesCannotStartAnotherSubmission() {
        var baseline = UnlockRound(trial: .baseline, strategy: .baseline)
        XCTAssertFalse(baseline.canSubmitBaseline)
        XCTAssertTrue(baseline.acceptMatch(at: 4000))
        XCTAssertTrue(baseline.canSubmitBaseline)
        baseline.dispatchMs = 4465
        XCTAssertFalse(baseline.canSubmitBaseline)
        XCTAssertFalse(baseline.acceptMatch(at: 6000))
        XCTAssertFalse(baseline.acceptMatch(at: 9000))
        XCTAssertEqual(baseline.extraMatches, 2)
        XCTAssertEqual(baseline.matchMs, 4000)
        XCTAssertNil(baseline.resultAtUnlock(pending: false))
    }

    func testUnlockObservationCannotClaimAutomaticSuccess() {
        var manual = UnlockRound(trial: .manual, strategy: .manual)
        XCTAssertFalse(manual.acceptMatch(at: 10))
        XCTAssertEqual(manual.resultAtUnlock(pending: false), .observed)
        var r = UnlockRound(trial: .baseline, strategy: .baseline)
        XCTAssertEqual(r.resultAtUnlock(pending: false), .interrupted)
        XCTAssertTrue(r.acceptMatch(at: 500))
        XCTAssertEqual(r.resultAtUnlock(pending: true), .interrupted)
        r.blocker = "secure field unavailable"
        XCTAssertFalse(r.canSubmitBaseline)
        XCTAssertEqual(r.resultAtUnlock(pending: false), .blocked)
    }

    func testAdaptiveCandidates() {
        XCTAssertEqual(markers([.dot]).candidate, .A)
        XCTAssertEqual(markers([.noDot, .dot]).candidate, .B)
        XCTAssertEqual(markers([.blocked, .noDot, .dot]).candidate, .C)
        XCTAssertEqual(markers([.blocked, .noDot, .noDot, .noDot, .dot]).candidate, .E)
        XCTAssertNil(markers(Array(repeating: .blocked, count: 5)).next)
        let key = markers([.noDot, .noDot, .noDot, .dot])
        XCTAssertNil(key.next)
        XCTAssertNil(key.candidate)
    }

    func testRouteComparisonKeepsTheSameStrategy() {
        let before = markers([.noDot, .noDot, .dot])
        XCTAssertEqual(before.next, .directed)
        XCTAssertEqual(before.strategy, .C)
        XCTAssertEqual(before.strategy?.delay, 0.3)
        XCTAssertEqual(before.strategy?.activate, false)
        let after = markers([.noDot, .noDot, .dot, .dot])
        XCTAssertEqual(after.next, .verify)
        XCTAssertEqual(after.strategy, .C)
        for result: TrialResult in [.noDot, .blocked, .uncertain, .disappeared] {
            XCTAssertNil(markers([.dot, result]).next)
        }
    }

    func testVerificationNeedsThreeConfirmations() {
        XCTAssertEqual(markers([.dot, .dot, .automatic, .automatic]).next, .verify)
        let done = markers([.dot, .dot, .automatic, .automatic, .automatic])
        XCTAssertNil(done.next)
        XCTAssertEqual(done.successes, 3)
        for result: TrialResult in [.manual, .blocked, .uncertain] {
            let stopped = markers([.dot, .dot, result])
            XCTAssertNil(stopped.next)
            XCTAssertEqual(stopped.successes, 0)
        }
    }

    func testInterruptedRoundDoesNotChooseAnotherStrategy() {
        XCTAssertEqual(markers([.interrupted]).next, .A)
        XCTAssertEqual(markers([.interrupted, .dot]).candidate, .A)
        XCTAssertEqual(markers([.dot, .interrupted]).next, .directed)
        let plan = markers([.dot, .dot, .automatic, .interrupted])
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
        XCTAssertFalse(UnlockPlan.focusAllowsInput(password: false, front: 1, active: nil, owner: 2, secure: false))
        XCTAssertFalse(UnlockPlan.focusAllowsInput(password: false, front: 0, active: nil, owner: nil, secure: true))
    }

    func testReport() throws {
        var plan = markers([.noDot, .dot, .dot, .manual])
        let i = plan.rounds.count - 1
        plan.rounds[i].matchMs = 110
        plan.rounds[i].dispatchMs = 185
        plan.rounds[i].unlockMs = 12500
        plan.rounds[i].extraMatches = 2
        let json = try JSONEncoder().encode(plan)
        let decoded = try JSONDecoder().decode(UnlockPlan.self, from: json)
        XCTAssertEqual(plan.markdown, decoded.markdown)
        XCTAssertEqual(decoded.schema, 3)
        XCTAssertEqual(decoded.rounds.last?.extraMatches, 2)
        XCTAssertEqual(decoded.rounds.last?.dispatchMs, 185)
        XCTAssertEqual(decoded.successes, 0)
        XCTAssertTrue(plan.markdown.contains("verify (B)"))
    }
}
#endif
