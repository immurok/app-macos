import XCTest
@testable import immurokApp

final class ApprovalCooldownTests: XCTestCase {
    func testSigningScopeAndInactivity() throws {
        var t: TimeInterval = 100
        let cooldown = ApprovalCooldown(clock: { t })
        let owner = try XCTUnwrap(ProcessIdentity(pid: getpid()))
        let key = Data([1])
        XCTAssertFalse(cooldown.canSign(peer: owner, key: key))
        cooldown.signed(peer: owner, key: key, generation: cooldown.generation)
        t += 9
        XCTAssertTrue(cooldown.canSign(peer: owner, key: key))
        XCTAssertFalse(cooldown.canSign(peer: owner, key: Data([2])))
        cooldown.signed(peer: owner, key: key, generation: cooldown.generation)
        t += 9
        XCTAssertTrue(cooldown.canSign(peer: owner, key: key))
        t += 1
        XCTAssertFalse(cooldown.canSign(peer: owner, key: key))
        cooldown.signed(peer: owner, key: key, generation: cooldown.generation)
        cooldown.end()
        XCTAssertFalse(cooldown.signed(peer: owner, key: key, generation: cooldown.generation, reused: true))
        XCTAssertFalse(cooldown.canSign(peer: owner, key: key))
    }

    func testDisconnectRejectsOldCompletion() throws {
        let policy = ApprovalCooldown()
        let owner = try XCTUnwrap(ProcessIdentity(pid: getpid()))
        let key = Data([1])
        let generation = policy.generation
        XCTAssertTrue(policy.signed(peer: owner, key: key, generation: generation))
        policy.disconnected()
        XCTAssertFalse(policy.canSign(peer: owner, key: key))
        XCTAssertFalse(policy.signed(peer: owner, key: key, generation: generation))
        XCTAssertFalse(policy.canSign(peer: owner, key: key))
    }

    func testRevokeSupport() {
        XCTAssertNil(BLEManager.supportsRevoke(nil))
        XCTAssertNil(BLEManager.supportsRevoke("unknown"))
        XCTAssertEqual(BLEManager.supportsRevoke("1.9.6"), false)
        XCTAssertEqual(BLEManager.supportsRevoke("1.9.7.abc"), true)
        XCTAssertEqual(BLEManager.supportsRevoke("1.10.0"), true)
    }

    /// The kernel names the last process that used a socket, not the one that connected.
    func testSharedSocketHasNoPeer() throws {
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        AuthCallerClassifier.rememberPeer(of: pair[0])
        defer { AuthCallerClassifier.forgetPeer(of: pair[0]); pair.forEach { close($0) } }
        XCTAssertEqual(AuthCallerClassifier.peerPid(of: pair[0]), getpid())
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/echo")
        process.standardOutput = FileHandle(fileDescriptor: pair[1], closeOnDealloc: false)
        try process.run()
        process.waitUntilExit()
        XCTAssertNil(AuthCallerClassifier.peerPid(of: pair[0]))
    }

}
