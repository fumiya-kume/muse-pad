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

    func testReservationAndPerVMRefusalUseIndependentClocks() throws {
        for code in [401, 403, 404] {
            var state = try owner()
            XCTAssertTrue(state.reserveWake("unit", at: start))
            XCTAssertTrue(state.finishWake("unit", reserved: start, status: code, retry: 30, now: start))
            var restored = try JSONDecoder().decode(LinkAccount.self, from: JSONEncoder().encode(state))
            restored.boundVM = "another"
            XCTAssertFalse(restored.reserveWake("another", at: start.addingTimeInterval(29)))
            XCTAssertTrue(restored.reserveWake("another", at: start.addingTimeInterval(30)))
            restored.boundVM = "unit"
            XCTAssertFalse(restored.finishWake("unit", reserved: start, status: 200, retry: nil, now: start))
            XCTAssertFalse(restored.reserveWake("unit", at: start.addingTimeInterval(599.99)))
            XCTAssertTrue(restored.reserveWake("unit", at: start.addingTimeInterval(600)))
            var replacement = try owner()
            XCTAssertTrue(replacement.reserveWake("unit", at: start))
        }
    }

    func testServerIntervalIsBoundedAtReceipt() throws {
        let cases: [(Double, Double)] = [(0, 30), (180, 180), (8_000, 3_600)]
        for code in [429, 503] {
            for (after, hold) in cases {
                var state = try owner()
                XCTAssertTrue(state.reserveWake("unit", at: start))
                let response = start.addingTimeInterval(5)
                XCTAssertTrue(state.finishWake("unit", reserved: start, status: code, retry: after, now: response))
                XCTAssertFalse(state.reserveWake("unit", at: response.addingTimeInterval(hold - 0.1)))
                XCTAssertTrue(state.reserveWake("unit", at: response.addingTimeInterval(hold)))
            }
        }
    }

    func testIncreasingWaitSurvivesRefreshAndSuccessRestartsTheSequence() throws {
        var state = try owner()
        var now = start
        XCTAssertTrue(state.reserveWake("unit", at: now))
        for delay in [60.0, 120, 240, 480, 960, 1920, 3600, 3600] {
            XCTAssertTrue(state.finishWake("unit", reserved: now, status: 503, retry: nil, now: now, jitter: 1))
            try state.commitRefresh(["access_token": UUID().uuidString, "refresh_token": UUID().uuidString], now: now)
            now.addTimeInterval(delay)
            XCTAssertFalse(state.reserveWake("unit", at: now.addingTimeInterval(-0.1)))
            XCTAssertTrue(state.reserveWake("unit", at: now))
        }
        XCTAssertTrue(state.finishWake("unit", reserved: now, status: nil, retry: nil, now: now))
        now.addTimeInterval(30)
        XCTAssertTrue(state.reserveWake("unit", at: now))
        XCTAssertTrue(state.finishWake("unit", reserved: now, status: 429, retry: nil, now: now, jitter: 2))
        XCTAssertFalse(state.reserveWake("unit", at: now.addingTimeInterval(74)))
        XCTAssertTrue(state.reserveWake("unit", at: now.addingTimeInterval(75)))
    }
}
