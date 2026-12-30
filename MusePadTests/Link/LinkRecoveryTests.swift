import Foundation
import XCTest
@testable import MusePad

final class LinkRecoveryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testActualProofIsSingleUseExpiresAndCannotBypassServerOrAnActiveAttempt() {
        let now: TimeInterval = 10_000
        var recovery = LinkNetworkRecovery()
        XCTAssertTrue(recovery.beginCheck(at: now))
        XCTAssertFalse(recovery.expedite(waiting: true, deadline: 0, at: now))
        recovery.confirmed(at: now)
        XCTAssertFalse(recovery.expedite(waiting: false, deadline: 0, at: now))
        XCTAssertFalse(recovery.expedite(waiting: true, deadline: now + 15, at: now))
        XCTAssertTrue(recovery.expedite(waiting: true, deadline: 0, at: now + 120))
        XCTAssertFalse(recovery.expedite(waiting: true, deadline: 0, at: now + 131))
        recovery.confirmed(at: now + 132)
        XCTAssertFalse(recovery.expedite(waiting: true, deadline: 0, at: now + 253))
    }

    func testFlappingCannotAccumulateCreditOrExpediteTwiceWithinTenSeconds() {
        let now: TimeInterval = 10_000
        var recovery = LinkNetworkRecovery()
        XCTAssertTrue(recovery.beginCheck(at: now))
        recovery.confirmed(at: now)
        recovery.lost()
        XCTAssertFalse(recovery.expedite(waiting: true, deadline: 0, at: now))
        XCTAssertFalse(recovery.beginCheck(at: now + 9.99))
        let second = now + 10
        XCTAssertTrue(recovery.beginCheck(at: second))
        recovery.confirmed(at: second)
        XCTAssertTrue(recovery.expedite(waiting: true, deadline: 0, at: second))
        recovery.lost()
        recovery.confirmed(at: second + 1)
        XCTAssertFalse(recovery.expedite(waiting: true, deadline: 0, at: second + 9))
        XCTAssertTrue(recovery.expedite(waiting: true, deadline: 0, at: second + 10))
    }

    func testWallClockCorrectionsCannotSpendRecoveryProofOrOverrideManualCooldown() {
        for shift: TimeInterval in [3_600, -3_600] {
            let before = LinkInstant(wall: now, elapsed: 240)
            let after = LinkInstant(wall: now.addingTimeInterval(shift), elapsed: 245)
            var route = LinkNetworkRecovery()
            XCTAssertTrue(route.beginCheck(at: before.elapsed))
            route.confirmed(at: before.elapsed)
            XCTAssertTrue(route.expedite(waiting: true, deadline: 0, at: before.elapsed))
            route.lost()
            XCTAssertFalse(route.beginCheck(at: after.elapsed))
            XCTAssertEqual(route.delay(at: after.elapsed), 5)
            XCTAssertTrue(route.beginCheck(at: after.elapsed + 5))
            route.confirmed(at: after.elapsed + 5)
            XCTAssertTrue(route.expedite(waiting: true, deadline: 0, at: after.elapsed + 125))
            var reconnect = LinkReconnect()
            reconnect.wait()
            let until = before.elapsed + 30
            XCTAssertFalse(reconnect.request(running: true, deadline: until, now: after.elapsed))
            XCTAssertTrue(reconnect.request(running: true, deadline: until, now: after.elapsed + 25))
        }
    }

    func testOnlyExplicitSuspensionOfTheAuthenticatedBoundVMCounts() throws {
        let current: LinkObject = ["vm_id": "chosen", "vm_auth_token": "unit",
                                   "vm_url": "https://chosen.invalid"]
        let sleeping: LinkObject = ["vm_id": "another", "vm_state": "SUSPENDED"]
        let response: LinkObject = ["vm_list": [current, sleeping]]
        let chosen = try LinkVM.select(response, preferred: nil, bound: "chosen")
        XCTAssertFalse(chosen.suspended)
        XCTAssertThrowsError(try LinkVM.select(response, preferred: nil, bound: "another")) {
            XCTAssertEqual($0 as? LinkSuspension, LinkSuspension(vm: "another"))
        }
        var rejected = response
        rejected["error_title"] = "unavailable"
        XCTAssertThrowsError(try LinkVM.select(rejected, preferred: nil, bound: "another")) {
            XCTAssertNil($0 as? LinkSuspension)
        }
        var row = current
        row["vm_state"] = "SUSPENDED"
        XCTAssertTrue(try LinkVM.select(["vm_list": [row]], preferred: nil, bound: "chosen").suspended)
        row["vm_state"] = "delayed"
        XCTAssertFalse(try LinkVM.select(["vm_list": [row]], preferred: nil, bound: "chosen").suspended)
        var poll = LinkSuspendedPoll()
        XCTAssertEqual((0..<5).map { _ in poll.delay() }, [15, 30, 60, 120, 120])
    }
}

extension LinkRecoveryTests {
    func testPreparedLinkIsValidOnceForThisOwnerVMCallAndCredentialOnly() {
        let revision = UUID()
        func take(owner: String = "owner", vm: String = "current", call: String = "call",
                  key: UUID? = nil, connected: Bool = true, admitted: Bool = false, age: Double = 0) -> Bool {
            var item = LinkMediaPreparation(scope: "owner", vm: "current", call: "call", revision: revision, checked: now)
            let first = item.take(scope: owner, vm: vm, call: call, revision: key ?? revision,
                                  connected: connected, admitted: admitted, at: now.addingTimeInterval(age))
            XCTAssertFalse(item.take(scope: "owner", vm: "current", call: "call", revision: revision,
                                     connected: true, admitted: false, at: now))
            return first
        }
        XCTAssertTrue(take(age: 1_500))
        XCTAssertFalse(take(age: 1_500.01))
        XCTAssertFalse(take(age: -1))
        XCTAssertFalse(take(owner: "replacement"))
        XCTAssertFalse(take(vm: "another"))
        XCTAssertFalse(take(call: "other"))
        XCTAssertFalse(take(key: UUID()))
        XCTAssertFalse(take(connected: false))
        XCTAssertFalse(take(admitted: true))
    }

    func testSecondSocketIsRestrictedToManualPreAdmissionConnectionFailures() {
        var retry = LinkMediaRetry()
        XCTAssertFalse(retry.reserve(LinkFailure.timeout, manual: false, admitted: false))
        XCTAssertFalse(retry.reserve(LinkFailure.timeout, manual: true, admitted: true))
        XCTAssertFalse(retry.reserve(LinkFailure.http(503, 35), manual: true, admitted: false))
        XCTAssertFalse(retry.reserve(LinkFailure.invalid, manual: true, admitted: false))
        XCTAssertFalse(retry.reserve(LinkFailure.uncertain, manual: true, admitted: false))
        XCTAssertTrue(retry.reserve(LinkFailure.http(502, nil), manual: true, admitted: false))
        XCTAssertFalse(retry.reserve(LinkSuspension(vm: "unit"), manual: true, admitted: false))
        var another = LinkMediaRetry()
        XCTAssertTrue(another.reserve(LinkSuspension(vm: "unit"), manual: true, admitted: false))
    }
}
