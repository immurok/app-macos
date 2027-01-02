import XCTest
import AuthInjectionKit
import ApprovalKit
@testable import immurokApp

final class AuthorizationStateTests: XCTestCase {
    func testLegacyStartUsesRemainingTimeSinceTouchAndRechecksAtExpiry() {
        var touch = LegacyTouchGuard()
        let start = DispatchTime.now()
        XCTAssertNil(touch.confirmationDeadline(modern: false, now: start))
        touch.record(at: start)
        XCTAssertNil(touch.confirmationDeadline(modern: true, now: start))
        var now = start + .seconds(7)
        let deadline = now + .seconds(25)
        var requests: [Bool] = []
        let result = LegacyTouchGuard.resolve(deadline: deadline, now: { now }, request: { confirmed in
            requests.append(confirmed)
            if let until = touch.confirmationDeadline(modern: false, now: now) {
                return .needsConfirmation(until: until)
            }
            return .denied
        }, waitForStart: { until in
            XCTAssertEqual(until, start + .seconds(10))
            now = until
            return false
        })
        XCTAssertEqual(requests, [false, false])
        XCTAssertEqual(result, .denied)
    }

    func testNewActivityExtendsStartWaitButCannotExtendPrompt() {
        var touch = LegacyTouchGuard()
        let start = DispatchTime.now()
        var now = start
        touch.record(at: start)
        let deadline = start + .seconds(25)
        var waits: [DispatchTime] = []
        let result = LegacyTouchGuard.resolve(deadline: deadline, now: { now }, request: { confirmed in
            XCTAssertFalse(confirmed)
            guard let until = touch.confirmationDeadline(modern: false, now: now) else {
                XCTFail("New activity should keep the guard active")
                return .denied
            }
            return .needsConfirmation(until: until)
        }, waitForStart: { until in
            waits.append(until)
            touch.record(at: until - .seconds(1))
            now = until
            return false
        })
        XCTAssertEqual(waits, [start + .seconds(10), start + .seconds(19), deadline])
        XCTAssertEqual(result, .timedOut)
    }

    func testStartClickStillRequiresDeviceDecision() {
        let start = DispatchTime.now()
        var requests: [Bool] = []
        let result = LegacyTouchGuard.resolve(deadline: start + .seconds(25), request: { confirmed in
            requests.append(confirmed)
            return confirmed ? .denied : .needsConfirmation(until: start + .seconds(10))
        }, waitForStart: { _ in true })
        XCTAssertEqual(requests, [false, true])
        XCTAssertEqual(result, .denied)
    }

    func testIdleRequestNeedsNoStartAndNeverRetriesCancellation() {
        let result = LegacyTouchGuard.resolve(deadline: .now() + .seconds(25), request: { confirmed in
            XCTAssertFalse(confirmed)
            return .cancelled
        }, waitForStart: { _ in XCTFail("Idle requests should not wait for Start"); return false })
        XCTAssertEqual(result, .cancelled)
    }

    func testGateKeepsItsOwnerAndFullKeyGenerationResult() throws {
        let coordinator = DeviceActivityCoordinator()
        let owner = try XCTUnwrap(coordinator.tryBegin(.keystoreMaintenance))
        let result = Data([0, 64, 7])
        var replies: [Data?] = []
        let gate = PendingFingerprintGate(owner: owner, command: .keyGenerate) { replies.append($0) }
        XCTAssertNil(coordinator.tryBegin(.auth))
        XCTAssertTrue(gate.acceptsCancellation(from: owner, current: coordinator.currentToken))
        gate.resolve(result, current: coordinator.currentToken)
        XCTAssertEqual(replies, [result])
        coordinator.end(owner)

        let next = try XCTUnwrap(coordinator.tryBegin(.auth))
        XCTAssertFalse(gate.acceptsCancellation(from: owner, current: next))
        XCTAssertFalse(gate.acceptsCancellation(from: next, current: next))
        let late = PendingFingerprintGate(owner: owner, command: .slotClear) { replies.append($0) }
        late.resolve(Data([0]), current: next)
        XCTAssertEqual(replies, [result, nil])
        XCTAssertEqual(coordinator.currentToken, next)
    }

    func testNewSheetHasFreshIdentityEvenWithinSameBatch() throws {
        let coordinator = DeviceActivityCoordinator()
        let owner = try XCTUnwrap(coordinator.tryBegin(.keystoreMaintenance))
        let previous = FingerprintGatePresentation(owner: owner)
        let replacement = FingerprintGatePresentation(owner: owner)
        XCTAssertNotEqual(previous, replacement)
        XCTAssertNotEqual(previous.id, replacement.id)
    }

    func testEnrollmentCancellationWaitsForBothDeviceReplies() throws {
        let coordinator = DeviceActivityCoordinator()
        let owner = try XCTUnwrap(coordinator.tryBegin(.enrollment))
        let gate = PendingFingerprintGate(owner: owner, command: .enrollStart) { _ in XCTFail() }
        var commands: [ImmurokCommand] = []
        var receive: ((Data?) -> Void)?
        var results: [Data?] = []
        gate.cancel(send: { command, reply in
            commands.append(command)
            receive = reply
        }) { data in
            results.append(data)
            coordinator.end(owner)
        }
        XCTAssertEqual(commands, [.gateCancel])
        receive?(Data([0]))
        XCTAssertEqual(commands, [.gateCancel, .enrollCancel])
        XCTAssertTrue(results.isEmpty)
        XCTAssertNil(coordinator.tryBegin(.auth))
        receive?(Data([0]))
        XCTAssertEqual(results, [Data([0])])
        XCTAssertNil(coordinator.currentToken)
    }

    func testAmbiguousCancellationDoesNotReportSuccess() throws {
        let coordinator = DeviceActivityCoordinator()
        let owner = try XCTUnwrap(coordinator.tryBegin(.enrollment))
        let gate = PendingFingerprintGate(owner: owner, command: .enrollStart) { _ in XCTFail() }
        for failure in [nil, Data([0xFD]), Data([0xFF])] {
            var commands: [ImmurokCommand] = []
            var replies: [Data?] = []
            gate.cancel(send: { command, reply in
                commands.append(command)
                reply(failure)
            }) { replies.append($0) }
            XCTAssertEqual(commands, [.gateCancel])
            XCTAssertEqual(replies, [failure])
            gate.cancel(send: { command, reply in
                reply(command == .gateCancel ? Data([0]) : failure)
            }) { replies.append($0) }
            XCTAssertEqual(replies, [failure, failure])
        }
    }

    func testLostGateReplyCleanupIsScopedToGatedCommands() throws {
        let coordinator = DeviceActivityCoordinator()
        let owner = try XCTUnwrap(coordinator.tryBegin(.auth))
        XCTAssertTrue(PendingFingerprintGate.canWait(for: .enrollStart))
        for command: ImmurokCommand in [.keyGenerate, .keyCommit, .keyDelete, .slotClear, .deleteFP, .keySign, .keyOTPGet] {
            XCTAssertTrue(PendingFingerprintGate.canWait(for: command))
            let gate = PendingFingerprintGate(owner: owner, command: command) { _ in XCTFail() }
            var sent: [ImmurokCommand] = []
            gate.cancel(send: { command, reply in
                sent.append(command)
                reply(Data([0]))
            }) { XCTAssertEqual($0, Data([0])) }
            XCTAssertEqual(sent, [.gateCancel])
        }
        for command: ImmurokCommand in [.keyWrite, .gateCancel, .enrollCancel, .authRevoke, .getStatus] {
            XCTAssertFalse(PendingFingerprintGate.canWait(for: command))
        }
    }

    func testBusyCleanupKeepsBarrierAndAllowsBatchRecovery() {
        let clean = AuthorizationCleanup.idle
        XCTAssertEqual(clean.afterBusy(requiresBarrier: false), .idle)
        let pending = clean.afterBusy(requiresBarrier: true)
        XCTAssertNotEqual(pending, .idle)
        XCTAssertTrue(pending.canStart)
        XCTAssertFalse(AuthorizationCleanup.inFlight.canStart)
        XCTAssertEqual(pending.retryDelay, 2)
        for _ in 0..<10 {
            XCTAssertEqual(pending.afterBusy(requiresBarrier: false), pending)
            XCTAssertEqual(pending.afterBusy(requiresBarrier: true), pending)
        }
        let second = pending.afterBusy(requiresBarrier: true, backgroundRetry: true)
        XCTAssertEqual(second.retryDelay, 4)
        let third = second.afterBusy(requiresBarrier: true, backgroundRetry: true)
        XCTAssertEqual(third.retryDelay, 8)
        XCTAssertEqual(third.afterBusy(requiresBarrier: true, backgroundRetry: true), .blocked)
        XCTAssertFalse(AuthorizationCleanup.blocked.canStart)
    }

    func testCleanupTimerIsBoundToConnectionAndCancellation() {
        let generation = UUID()
        let ticket = AuthorizationCleanup.idle.afterBusy(requiresBarrier: true)
        XCTAssertTrue(ticket.shouldRetry(ticket: ticket, generation: generation, current: generation))
        XCTAssertFalse(ticket.shouldRetry(ticket: ticket, generation: generation, current: UUID()))
        for state in [AuthorizationCleanup.idle, .inFlight, .blocked,
                      AuthorizationCleanup.idle.afterBusy(requiresBarrier: true)] {
            XCTAssertFalse(state.shouldRetry(ticket: ticket, generation: generation, current: generation))
        }
    }

    func testBusyRecoveryCannotInterruptOTPBatch() throws {
        let coordinator = DeviceActivityCoordinator()
        let batch = try XCTUnwrap(coordinator.tryBegin(.keystoreMaintenance))
        var resets = 0
        let operation = KeystoreBatch(current: { coordinator.currentToken == batch }, reset: { _, done in
            resets += 1
            done(true)
        })
        operation.run(count: 100, row: { _, done in
            XCTAssertNil(coordinator.tryBegin(.auth))
            XCTAssertNil(coordinator.tryBegin(.enrollment))
            done(true)
        }, completion: { count, clean in
            XCTAssertTrue(clean)
            XCTAssertEqual(count, 100)
            coordinator.end(batch)
        })
        XCTAssertEqual(resets, 2)
        let recovery = try XCTUnwrap(coordinator.tryBegin(.auth))
        coordinator.end(batch)
        XCTAssertEqual(coordinator.currentToken, recovery)
        coordinator.end(recovery)
    }

    func testBlockedReadinessWakesWaiterAndAllowsPairing() {
        let readiness = AuthorizationReadiness()
        readiness.update(.connected)
        let returned = expectation(description: "verification failure wakes the worker")
        DispatchQueue.global().async {
            XCTAssertNil(readiness.wait())
            returned.fulfill()
        }
        readiness.update(.blocked)
        wait(for: [returned], timeout: 1)
        readiness.update(.verified)
        readiness.capabilitiesUnavailable()
        let missing = expectation(description: "missing capability fails promptly")
        DispatchQueue.global().async {
            XCTAssertNil(readiness.wait())
            missing.fulfill()
        }
        wait(for: [missing], timeout: 1)
        readiness.update(.ready(modern: false))
        readiness.capabilitiesUnavailable()
        XCTAssertEqual(readiness.wait(seconds: 0), false)
    }

    func testSocketTimeoutCancelsOnlyTheOriginalGateAndWaitsForCleanup() throws {
        let coordinator = DeviceActivityCoordinator()
        let owner = try XCTUnwrap(coordinator.tryBegin(.auth))
        var completion: ((Bool) -> Void)?
        let result = FingerprintGateWait.run(timeout: 0, start: { done in
            completion = done
        }, cancel: {
            XCTAssertEqual(coordinator.currentToken, owner)
            XCTAssertNil(coordinator.tryBegin(.keystoreMaintenance))
            coordinator.end(owner)
            completion?(false)
        })
        XCTAssertEqual(result, false)
        let next = try XCTUnwrap(coordinator.tryBegin(.auth))
        XCTAssertNotEqual(next, owner)
        XCTAssertNotEqual(coordinator.currentToken, owner)
        XCTAssertEqual(FingerprintGateWait.run(start: { $0(true) }, cancel: { XCTFail() }), true)
        XCTAssertNil(FingerprintGateWait.run(timeout: 0, cleanupTimeout: 0, start: { _ in }, cancel: {}))
    }

    func testOnlyRevokeResponsesReachTheCallback() {
        let lateFrames = [Data([0]), Data([6]), Data([7]), Data([0x10]), Data([0x11]),
                          Data([0x21] + Array(repeating: UInt8(0), count: 10)), Data([0x35, 1])]
        let ack = Data([0x35, 0])
        let first = (lateFrames + [ack]).first { Revocation.accepts($0, modern: true) }
        XCTAssertEqual(first, ack)
        XCTAssertEqual(Revocation.result(first, modern: true, retrying: false), .cleared)
        for byte: UInt8 in [6, 7, 0x10, 0x11] {
            XCTAssertFalse(Revocation.accepts(Data([byte]), modern: false))
        }
        XCTAssertEqual(Revocation.result(Data([0]), modern: false, retrying: false), .cleared)
    }

    func testBusyAndDesynchronizationAreDifferent() {
        let busy = Data([0xFD])
        XCTAssertTrue(Revocation.accepts(busy, modern: true))
        XCTAssertEqual(Revocation.result(busy, modern: true, retrying: false), .busy)
        XCTAssertEqual(Revocation.result(Data([0xFF]), modern: true, retrying: false), .incompatible)
        XCTAssertEqual(Revocation.result(nil, modern: true, retrying: false), .retry)
        XCTAssertEqual(Revocation.result(Data([0x35, 0]), modern: true, retrying: true), .cleared)
        XCTAssertEqual(Revocation.result(nil, modern: true, retrying: true), .reconnect)
        XCTAssertEqual(Revocation.result(busy, modern: true, retrying: true), .reconnect)
        XCTAssertEqual(Revocation.result(nil, modern: false, retrying: false), .reconnect)
    }

    func testRevokeTransportRecoversOnceOrRequestsReconnect() {
        let ack = Data([0x35, 0])
        for (responses, expected) in [
            ([nil, ack], Revocation.Action.cleared),
            ([nil, nil], .reconnect),
            ([Data([0xFD])], .busy),
            ([Data([0xFF])], .incompatible)
        ] as [([Data?], Revocation.Action)] {
            var sent: [Bool] = []
            var finishes = 0
            Revocation.run(modern: true, current: { true }, send: { retry, receive in
                sent.append(retry)
                guard sent.count <= responses.count else { return XCTFail("extra command") }
                receive(responses[sent.count - 1])
            }, finish: { action, recovered in
                XCTAssertEqual(action, expected)
                XCTAssertEqual(recovered, responses.count == 2)
                finishes += 1
            })
            XCTAssertEqual(sent, responses.count == 2 ? [false, true] : [false])
            XCTAssertEqual(finishes, 1)
        }
    }

    func testDisconnectDuringRecoveryRejectsStaleAck() {
        var connected = true
        var finished = false
        Revocation.run(modern: true, current: { connected }, send: { retry, receive in
            if retry { connected = false }
            receive(retry ? Data([0x35, 0]) : nil)
        }, finish: { action, _ in
            XCTAssertNil(action)
            finished = true
        })
        XCTAssertTrue(finished)
    }

    func testVerifiedIsNotReadyAndLegacyIsNotUnknown() {
        let ready = AuthorizationReadiness()
        for phase in [AuthorizationReadiness.Phase.disconnected, .connected, .verified, .capable(modern: false)] {
            ready.update(phase)
            XCTAssertNil(ready.wait(seconds: 0))
        }
        ready.update(.ready(modern: false))
        XCTAssertEqual(ready.wait(seconds: 0), false)
        ready.update(.blocked)
        XCTAssertNil(ready.capability)
        ready.update(.disconnected)
        XCTAssertNil(ready.wait(seconds: 0))
        ready.update(.ready(modern: true))
        XCTAssertEqual(ready.wait(seconds: 0), true)
    }

    func testEnrollmentOwnsTheDeviceUntilCompletion() throws {
        let coordinator = DeviceActivityCoordinator()
        let enrollment = try XCTUnwrap(coordinator.tryBegin(.enrollment))
        XCTAssertNil(coordinator.tryBegin(.auth))
        XCTAssertNil(coordinator.tryBegin(.keystoreMaintenance))
        coordinator.end(enrollment)
        let auth = try XCTUnwrap(coordinator.tryBegin(.auth))
        XCTAssertNil(coordinator.tryBegin(.enrollment))
        coordinator.end(auth)
    }

    private func request() -> AgentApprovalBody {
        AgentApprovalBody(agent: true, argv: ["/bin/sh", "deploy.sh"], allowSudo: true,
            references: ["A":"imk://api/a", "B":"imk://api/b", "C":"imk://ssh/c"], inputs: [])
    }

    func testSameTaskReauthenticationPreservesSudoAndOutstandingReferences() {
        let body = request()
        var grants = TaskGrants(body, key: Data([1]), now: 0)
        XCTAssertTrue(grants.take("imk://api/a"))
        XCTAssertFalse(grants.take("imk://api/a"))
        XCTAssertFalse(grants.take("imk://ssh/c"))
        grants.device = DeviceGrant()
        grants.supersede(except: body.id)
        XCTAssertFalse(grants.device.allows(Data([1]), at: 4))
        XCTAssertEqual(grants.references, ["B":"imk://api/b"])
        XCTAssertTrue(grants.take("imk://api/b"))
        XCTAssertEqual(grants.sudo?.consume(directChild: false, now: 5), true)
        XCTAssertEqual(grants.sudo?.consume(directChild: false, now: 6), false)
    }

    func testOtherTaskRevokesTicketsButPreservesIdentity() {
        let body = request()
        var grants = TaskGrants(body, key: Data([7]), now: 1)
        XCTAssertTrue(grants.device.allows(Data([7]), at: 2))
        grants.supersede(except: UUID())
        XCTAssertNil(grants.sudo)
        XCTAssertEqual(grants.id, body.id)
        XCTAssertFalse(grants.device.allows(Data([7]), at: 2))
        XCTAssertTrue(grants.take("imk://api/b"))
        XCTAssertEqual(grants.device.readingUntil, 0)
    }

    func testSigningTimeDoesNotExtendReuse() throws {
        var clock = 15.0
        let policy = ApprovalCooldown(clock: { clock })
        let peer = try XCTUnwrap(ProcessIdentity(pid: getpid()))
        let key = Data([1])
        XCTAssertTrue(policy.signed(peer: peer, key: key, generation: policy.generation, dispatchedAt: 10))
        clock = 19.99
        XCTAssertTrue(policy.canSign(peer: peer, key: key))
        clock = 20
        XCTAssertFalse(policy.canSign(peer: peer, key: key))
    }

    func testGitLocations() {
        for path in ["/usr/bin/git", "/opt/homebrew/Cellar/git/2.49.0/bin/git",
                     "/usr/local/Cellar/git/2.49.0_1/libexec/git-core/git"] {
            XCTAssertTrue(ProcessIdentity.isGitPath(path))
        }
        for path in ["/tmp/git", "/usr/local/Cellar/git/../bin/git",
                     "/opt/homebrew/Cellar/git/2.49.0/bin/git-other"] {
            XCTAssertFalse(ProcessIdentity.isGitPath(path))
        }
    }

    func testSocketPathsCountBytesAndReserveTerminator() throws {
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        let path = "/" + String(repeating: "x", count: capacity - 2)
        XCTAssertNoThrow(try LocalSocket.address(path))
        XCTAssertThrowsError(try LocalSocket.address(path + "a"))
        XCTAssertThrowsError(try LocalSocket.address("/" + String(repeating: "字", count: capacity / 2)))
        XCTAssertThrowsError(try LocalSocket.address("/foo\0bar"))
        XCTAssertThrowsError(try LocalSocket.address(""))
    }

    func testSplitLegacyAndCurrentPrefixes() throws {
        for (line, choices, end) in [
            ("GET:api:foo", ["GET:", "GET2:"], UInt8(10)),
            ("GET2:request:api:foo", ["GET:", "GET2:"], UInt8(0)),
            ("AGENT_APPROVE:command", ["AGENT_APPROVE:", "AGENT_APPROVE2:"], UInt8(0)),
            ("AGENT_APPROVE2:{}", ["AGENT_APPROVE:", "AGENT_APPROVE2:"], UInt8(0))
        ] {
            let bytes = Array(line.utf8) + [end]
            for split in 1..<bytes.count {
                var pair: [Int32] = [0,0]
                XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
                defer { pair.forEach { close($0) } }
                try ApprovalWire.sendBytes(Array(bytes.dropFirst(split)), to: pair[0])
                let prefix = try LocalSocket.prefix(pair[1], initial: Array(bytes.prefix(split)), choices: choices)
                XCTAssertEqual(try ApprovalWire.receive(pair[1], initial: prefix, terminator: end), Data(line.utf8))
            }
        }
    }
}
