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
        let blocked = UnlockAccess(ax: true, post: false)
        for trial in [UnlockTrial.baseline, .focus, .A, .B, .C, .D, .E, .directed, .verify] {
            XCTAssertNotNil(blocked.blocker(for: trial))
        }
        let denied = UnlockAccess(ax: false, post: true)
        XCTAssertNotNil(denied.blocker(for: .manual))
        XCTAssertNotNil(denied.blocker(for: .scopedMarker))
        var plan = UnlockPlan()
        plan.rounds.append(UnlockRound(trial: .manual, strategy: .manual, desktop: denied))
        plan.halt(denied.blocker!)
        plan.finish(.observed)
        XCTAssertNil(plan.next)
        XCTAssertEqual(plan.rounds[0].result, .blocked)
        XCTAssertNil(plan.rounds[0].dispatchMs)
        XCTAssertTrue(plan.markdown.contains("Accessibility check failed"))

        var lost = markers([.noDot])
        lost.rounds.append(UnlockRound(trial: .B, strategy: .B, desktop: UnlockAccess(ax: true, post: true), locked: blocked))
        lost.halt("Locked: event posting unavailable")
        XCTAssertNil(lost.next)
        XCTAssertNil(lost.candidate)
        XCTAssertEqual(lost.rounds.last?.locked, blocked)
    }

    func testScopedAccessNeverOffersPasswordOrGlobalInput() throws {
        let scoped = UnlockAccess(ax: true, post: false)
        let full = UnlockAccess(ax: true, post: true)
        XCTAssertNil(scoped.blocker(for: .manual))
        XCTAssertNil(scoped.blocker(for: .scopedMarker))
        XCTAssertNotNil(scoped.scopedMarkerBlocker(targetAX: nil))
        XCTAssertNotNil(scoped.scopedMarkerBlocker(targetAX: false))
        XCTAssertNil(scoped.scopedMarkerBlocker(targetAX: true))
        XCTAssertNotNil(UnlockAccess(ax: false, post: false).scopedMarkerBlocker(targetAX: true))
        for (desktop, locked) in [(scoped, scoped), (full, scoped), (scoped, full)] {
            var plan = UnlockPlan()
            var manual = UnlockRound(trial: .manual, strategy: .manual, desktop: desktop, locked: locked)
            manual.target = "loginwindow"
            for grant in [nil, false] as [Bool?] {
                var denied = UnlockPlan()
                manual.targetAX = grant
                denied.rounds.append(manual)
                denied.finish(.observed)
                XCTAssertNil(denied.next)
            }
            manual.targetAX = true
            plan.rounds.append(manual)
            plan.finish(.observed)
            let trial = try XCTUnwrap(plan.next)
            XCTAssertEqual(trial, .scopedMarker)
            XCTAssertTrue(trial.isDirected)
            XCTAssertFalse(trial.activate)
            XCTAssertFalse(trial.usesPassword)
            var marker = UnlockRound(trial: trial, strategy: trial)
            XCTAssertTrue(marker.acceptMatch(at: 10))
            XCTAssertFalse(marker.canSubmitBaseline)
            XCTAssertFalse(marker.acceptMatch(at: 20))
            plan.rounds.append(marker)
            for result in [TrialResult.dot, .noDot, .blocked, .uncertain, .disappeared] {
                var finished = plan
                finished.finish(result)
                XCTAssertNil(finished.next)
                XCTAssertNil(finished.candidate)
                XCTAssertEqual(finished.successes, 0)
            }
            plan.finish(.interrupted)
            XCTAssertEqual(plan.next, .scopedMarker)
        }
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
        XCTAssertEqual(decoded.schema, 4)
        XCTAssertEqual(decoded.rounds.last?.extraMatches, 2)
        XCTAssertEqual(decoded.rounds.last?.dispatchMs, 185)
        XCTAssertEqual(decoded.successes, 0)
        XCTAssertTrue(plan.markdown.contains("verify (B)"))
    }
}
#endif
