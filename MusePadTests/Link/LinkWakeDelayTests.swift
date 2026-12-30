import Foundation
import XCTest
@testable import MusePad

final class LinkWakeDelayTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func owner() throws -> LinkAccount {
        var state = try LinkAccount(provision: ["ssid": "", "password": "", "token_type": "device",
            "access_token": UUID().uuidString, "refresh_token": UUID().uuidString], node: "unit")
        state.boundVM = "unit"
        return state
    }

    private func moment(_ date: Date) -> LinkInstant {
        LinkInstant(wall: date, elapsed: date.timeIntervalSince1970)
    }

    func testElapsedTimersSurviveLargeClockCorrectionsAndRelaunch() throws {
        for shift: TimeInterval in [3_600, -3_600] {
            let sent = LinkInstant(wall: start, elapsed: 2_000)
            func instant(_ seconds: TimeInterval) -> LinkInstant {
                LinkInstant(wall: start.addingTimeInterval(shift + seconds), elapsed: sent.elapsed + seconds)
            }
            var state = try owner()
            state.recordTokenTime(at: sent)
            XCTAssertEqual(state.refreshIn(at: instant(5)), 10_795)
            state.markRotation(at: sent, timeout: 15)
            XCTAssertTrue(state.reserveWake("unit", at: sent))
            var pending = try JSONDecoder().decode(LinkAccount.self, from: JSONEncoder().encode(state))
            pending.restoreTimers(at: instant(5))
            XCTAssertEqual(pending.refreshIn(at: instant(5)), 310)
            XCTAssertFalse(pending.reserveWake("unit", at: instant(5)))
            XCTAssertFalse(pending.reserveWake("unit", at: instant(29.999)))
            XCTAssertTrue(pending.reserveWake("unit", at: instant(30)))
            XCTAssertFalse(pending.finishWake("unit", reserved: sent, status: 403, retry: nil, now: instant(30)))

            state.markRotation(at: instant(5))
            XCTAssertTrue(state.finishWake("unit", reserved: sent, status: 403, retry: nil, now: instant(5)))
            var restored = try JSONDecoder().decode(LinkAccount.self, from: JSONEncoder().encode(state))
            // The wall clock is now back at its previous value.
            let fixed = LinkInstant(wall: start, elapsed: sent.elapsed + 10)
            restored.restoreTimers(at: fixed)
            XCTAssertEqual(restored.refreshIn(at: fixed), 295)
            XCTAssertEqual(restored.refreshIn(at: instant(304)), 1)
            XCTAssertEqual(restored.refreshIn(at: instant(305)), 0)
            XCTAssertFalse(restored.reserveWake("unit", at: instant(604.99)))
            XCTAssertTrue(restored.reserveWake("unit", at: instant(605)))
            restored.clearRotation()
            XCTAssertEqual(restored.refreshIn(at: instant(10_799)), 1)
            XCTAssertEqual(restored.refreshIn(at: instant(10_800)), 0)
        }
    }

    func testDeviceRebootCountsOnlyTimeKnownToHaveElapsed() throws {
        let original = LinkInstant(wall: start, elapsed: 80_000)
        var saved = try owner()
        saved.markRotation(at: original)
        XCTAssertTrue(saved.reserveWake("unit", at: original))
        XCTAssertTrue(saved.finishWake("unit", reserved: original, status: 429, retry: 180, now: original))
        let wall = start.addingTimeInterval(3_600)
        var restored = try JSONDecoder().decode(LinkAccount.self, from: JSONEncoder().encode(saved))
        restored.restoreTimers(at: .init(wall: wall, elapsed: 5))
        XCTAssertEqual(restored.refreshIn(at: .init(wall: wall, elapsed: 5)), 295)
        XCTAssertFalse(restored.reserveWake("unit", at: .init(wall: wall, elapsed: 179)))
        XCTAssertTrue(restored.reserveWake("unit", at: .init(wall: wall, elapsed: 180)))
        XCTAssertEqual(restored.refreshIn(at: .init(wall: wall, elapsed: 300)), 0)
    }

    func testRepeatingWallDateDoesNotGiveAnOldWakeResponseANewReservation() throws {
        var state = try owner()
        let first = LinkInstant(wall: start, elapsed: 0)
        let second = LinkInstant(wall: start, elapsed: 30)
        XCTAssertTrue(state.reserveWake("unit", at: first))
        XCTAssertTrue(state.reserveWake("unit", at: second))
        XCTAssertFalse(state.finishWake("unit", reserved: first, status: 401, retry: nil, now: second))
        XCTAssertTrue(state.finishWake("unit", reserved: second, status: 429, retry: 31, now: second))
        XCTAssertFalse(state.reserveWake("unit", at: .init(wall: start, elapsed: 60)))
        XCTAssertTrue(state.reserveWake("unit", at: .init(wall: start, elapsed: 61)))
    }

    func testReservationAndPerVMRefusalUseIndependentClocks() throws {
        for code in [401, 403, 404] {
            var state = try owner()
            XCTAssertTrue(state.reserveWake("unit", at: moment(start)))
            XCTAssertTrue(state.finishWake("unit", reserved: moment(start), status: code, retry: 30, now: moment(start)))
            var restored = try JSONDecoder().decode(LinkAccount.self, from: JSONEncoder().encode(state))
            restored.boundVM = "another"
            XCTAssertFalse(restored.reserveWake("another", at: moment(start.addingTimeInterval(29))))
            XCTAssertTrue(restored.reserveWake("another", at: moment(start.addingTimeInterval(30))))
            restored.boundVM = "unit"
            XCTAssertFalse(restored.finishWake("unit", reserved: moment(start), status: 200, retry: nil, now: moment(start)))
            XCTAssertFalse(restored.reserveWake("unit", at: moment(start.addingTimeInterval(599.99))))
            XCTAssertTrue(restored.reserveWake("unit", at: moment(start.addingTimeInterval(600))))
            var replacement = try owner()
            XCTAssertTrue(replacement.reserveWake("unit", at: moment(start)))
        }
    }

    func testServerIntervalIsBoundedAtReceipt() throws {
        let cases: [(Double, Double)] = [(0, 30), (180, 180), (8_000, 3_600)]
        for code in [429, 503] {
            for (after, hold) in cases {
                var state = try owner()
                XCTAssertTrue(state.reserveWake("unit", at: moment(start)))
                let response = start.addingTimeInterval(5)
                XCTAssertTrue(state.finishWake("unit", reserved: moment(start), status: code, retry: after, now: moment(response)))
                XCTAssertFalse(state.reserveWake("unit", at: moment(response.addingTimeInterval(hold - 0.1))))
                XCTAssertTrue(state.reserveWake("unit", at: moment(response.addingTimeInterval(hold))))
            }
        }
    }

    func testIncreasingWaitSurvivesRefreshAndSuccessRestartsTheSequence() throws {
        var state = try owner()
        var now = start
        XCTAssertTrue(state.reserveWake("unit", at: moment(now)))
        for delay in [60.0, 120, 240, 480, 960, 1920, 3600, 3600] {
            XCTAssertTrue(state.finishWake("unit", reserved: moment(now), status: 503, retry: nil, now: moment(now), jitter: 1))
            try state.commitRefresh(["access_token": UUID().uuidString, "refresh_token": UUID().uuidString], now: now)
            now.addTimeInterval(delay)
            XCTAssertFalse(state.reserveWake("unit", at: moment(now.addingTimeInterval(-0.1))))
            XCTAssertTrue(state.reserveWake("unit", at: moment(now)))
        }
        XCTAssertTrue(state.finishWake("unit", reserved: moment(now), status: nil, retry: nil, now: moment(now)))
        now.addTimeInterval(30)
        XCTAssertTrue(state.reserveWake("unit", at: moment(now)))
        XCTAssertTrue(state.finishWake("unit", reserved: moment(now), status: 429, retry: nil, now: moment(now), jitter: 2))
        XCTAssertFalse(state.reserveWake("unit", at: moment(now.addingTimeInterval(74))))
        XCTAssertTrue(state.reserveWake("unit", at: moment(now.addingTimeInterval(75))))
    }
}
