import Foundation
import XCTest
@testable import MusePad

final class LinkRecoveryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testActualProofIsSingleUseExpiresAndCannotBypassServerOrAnActiveAttempt() {
        var recovery = LinkNetworkRecovery()
        XCTAssertTrue(recovery.beginCheck(at: now))
        XCTAssertFalse(recovery.expedite(waiting: true, deadline: .distantPast, at: now))
        recovery.confirmed(at: now)
        XCTAssertFalse(recovery.expedite(waiting: false, deadline: .distantPast, at: now))
        XCTAssertFalse(recovery.expedite(waiting: true, deadline: now.addingTimeInterval(15), at: now))
        XCTAssertTrue(recovery.expedite(waiting: true, deadline: .distantPast, at: now.addingTimeInterval(120)))
        XCTAssertFalse(recovery.expedite(waiting: true, deadline: .distantPast, at: now.addingTimeInterval(131)))
        recovery.confirmed(at: now.addingTimeInterval(132))
        XCTAssertFalse(recovery.expedite(waiting: true, deadline: .distantPast, at: now.addingTimeInterval(253)))
    }

    func testFlappingCannotAccumulateCreditOrExpediteTwiceWithinTenSeconds() {
        var recovery = LinkNetworkRecovery()
        XCTAssertTrue(recovery.beginCheck(at: now))
        recovery.confirmed(at: now)
        recovery.lost()
        XCTAssertFalse(recovery.expedite(waiting: true, deadline: .distantPast, at: now))
        XCTAssertFalse(recovery.beginCheck(at: now.addingTimeInterval(9.99)))
        let second = now.addingTimeInterval(10)
        XCTAssertTrue(recovery.beginCheck(at: second))
        recovery.confirmed(at: second)
        XCTAssertTrue(recovery.expedite(waiting: true, deadline: .distantPast, at: second))
        recovery.lost()
        recovery.confirmed(at: second.addingTimeInterval(1))
        XCTAssertFalse(recovery.expedite(waiting: true, deadline: .distantPast, at: second.addingTimeInterval(9)))
        XCTAssertTrue(recovery.expedite(waiting: true, deadline: .distantPast, at: second.addingTimeInterval(10)))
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
