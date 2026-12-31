import Foundation
import XCTest
@testable import MusePad

/// Exercise the existing, authenticated reply path without a device or a real delay.
final class CompanionCallQuestionExpiryTests: XCTestCase {
    func testUnansweredActivityCannotStartAfterFifteenMinutesOfPolling() throws {
        var tablet = CompanionCallPause()
        tablet.request()
        let activity = try XCTUnwrap(tablet.scope)
        let start = ContinuousClock.now
        let waiting = NearbyFrame(accepted: true, pauseScope: activity)
        for second in stride(from: 0, to: 900, by: 2) {
            tablet.receive(waiting, requested: activity, at: start.advanced(by: .seconds(second)))
        }
        XCTAssertEqual(tablet.status, .waiting)

        let late = NearbyFrame(accepted: true, pauseScope: activity, callActivity: true)
        tablet.receive(late, requested: activity, at: start.advanced(by: .seconds(900)))
        XCTAssertNil(tablet.scope)
        XCTAssertFalse(tablet.blocking)
        XCTAssertNil(tablet.card)
    }

    func testLateCountsCannotStartSharingButApprovedActivityStillPausesAudio() throws {
        var tablet = CompanionCallPause()
        tablet.request()
        let activity = try XCTUnwrap(tablet.scope)
        let idle = NearbyFrame(accepted: true, pauseScope: activity, callActivity: false)
        tablet.receive(idle, requested: activity, at: .now)
        tablet.requestCounts()
        let counts = try XCTUnwrap(tablet.countScope)
        let start = ContinuousClock.now
        let waiting = NearbyFrame(accepted: true, pauseScope: activity, callActivity: false, callCounts: .waiting)
        for second in 0..<900 {
            tablet.receive(waiting, requested: activity, requestedCounts: counts, at: start.advanced(by: .seconds(second)))
        }
        XCTAssertEqual(tablet.countStatus, .waiting)

        var report = CompanionCallCounts()
        report.observe(outgoing: false, connected: false, held: false, ended: false)
        let late = NearbyFrame(accepted: true, pauseScope: activity, callActivity: true, callCounts: report)
        let expiry = start.advanced(by: .seconds(900))
        tablet.receive(late, requested: activity, requestedCounts: counts, at: expiry)
        XCTAssertNil(tablet.countScope)
        XCTAssertNil(tablet.currentCounts(at: expiry))
        XCTAssertEqual(tablet.scope, activity)
        XCTAssertEqual(tablet.status, .observed)
        XCTAssertTrue(tablet.blocking)
    }
}
