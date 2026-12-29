import XCTest
@testable import MuseRooms

final class StandbyTests: XCTestCase {
    func testOnePagePerHorizontalSwipeIncludingSplitView() {
        XCTAssertEqual(RoomPage.center.swiped(dx: -900, dy: 21, width: 1194), .conversation)
        XCTAssertEqual(RoomPage.conversation.swiped(dx: -900, dy: 0, width: 1194), .conversation)
        XCTAssertEqual(RoomPage.center.swiped(dx: 42, dy: 4, width: 360), .widgets)
        XCTAssertEqual(RoomPage.widgets.swiped(dx: -120, dy: 4, width: 720), .center)
        XCTAssertEqual(RoomPage.center.swiped(dx: 130, dy: 118, width: 640), .center)
        XCTAssertEqual(RoomPage.widgets.swiped(dx: -20, dy: 0, width: 640), .widgets)
    }

    func testCenterDoesNotResetSleepDeadline() {
        var timer = StandbyTimer()
        timer.touch(at: 25)
        XCTAssertNil(timer.due(at: 84, page: .widgets, sleepMinutes: 5, busy: false))
        XCTAssertEqual(timer.due(at: 85, page: .widgets, sleepMinutes: 5, busy: false), .center)
        XCTAssertNil(timer.due(at: 86, page: .widgets, sleepMinutes: 5, busy: false))
        XCTAssertEqual(timer.due(at: 325, page: .center, sleepMinutes: 5, busy: false), .sleep)
    }

    func testActiveSessionSuspendsTimeoutsAndMusicUsesShortTimeout() {
        var timer = StandbyTimer()
        timer.touch(at: 0, panelSeconds: 15)
        XCTAssertEqual(timer.due(at: 15, page: .widgets, sleepMinutes: 0, busy: false), .center)
        XCTAssertNil(timer.due(at: 6000, page: .conversation, sleepMinutes: 1, busy: true))
        XCTAssertNil(timer.due(at: 6010, page: .conversation, sleepMinutes: 1, busy: false))
        XCTAssertNil(timer.due(at: 8000, page: .center, sleepMinutes: 0, busy: false))
    }
}
