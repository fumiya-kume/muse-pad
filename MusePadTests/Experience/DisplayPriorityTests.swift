#if os(iOS)
import XCTest
import SwiftUI
@testable import MusePad

final class DisplayPriorityTests: XCTestCase {
    @MainActor private func scheduledRoom() -> RoomController {
        let room = RoomController()
        room.bus.widgets = [
            RoomWidget(id: "agenda", name: "agenda", right: true),
            RoomWidget(id: "clouds", name: "clouds"),
            RoomWidget(id: "shopping", name: "shopping")
        ]
        room.bus.scheduledWidget = "agenda"
        room.resumeSchedule()
        return room
    }

    @MainActor func testExpirationUnderSettingsBrowserAndRestRestoresDuePanelImmediately() throws {
        enum Surface: CaseIterable { case settings, browser, sleep }
        for surface in Surface.allCases {
            let room = scheduledRoom()
            let bus = room.bus
            XCTAssertTrue(room.rightWidget)
            XCTAssertTrue(bus.showWidget("clouds", 5))
            let deadline = try XCTUnwrap(room.temporaryDeadline)
            if surface == .settings { room.overlay = .settings }
            else if surface == .browser { bus.browserVisible = true }
            else { room.resting = .manual }
            room.restoreDisplay(at: deadline.addingTimeInterval(-0.1))
            XCTAssertEqual(bus.selectedWidget, "clouds")
            room.restoreDisplay(at: deadline)
            XCTAssertNil(room.temporary)
            XCTAssertNil(bus.selectedWidget)
            XCTAssertEqual(bus.panel, .center)
            if surface == .settings { room.closeOverlay() }
            else if surface == .browser { bus.browserVisible = false; room.sync() }
            else { room.wake() }
            XCTAssertTrue(room.rightWidget)
            XCTAssertEqual(bus.panel, .chat)
            XCTAssertEqual(bus.selectedWidget, "agenda")
            XCTAssertEqual(room.chosen, "agenda")
        }
    }

    @MainActor func testCloseReturnsToDuePanelAndCancelsTemporarySelection() {
        let room = scheduledRoom()
        let bus = room.bus
        XCTAssertTrue(bus.showWidget("clouds", 60))
        room.closeCard()
        XCTAssertNil(room.temporary)
        XCTAssertNil(room.temporaryDeadline)
        XCTAssertEqual(bus.selectedWidget, "agenda")
        XCTAssertTrue(room.rightWidget)
        room.closeCard()
        XCTAssertNil(bus.selectedWidget)
        XCTAssertEqual(bus.panel, .center)
        room.scheduleChanged()
        XCTAssertEqual(bus.panel, .center)
        XCTAssertFalse(bus.hideWidget())
    }

    @MainActor func testUserChoiceBlocksScheduleAndTrackUntilMinuteHasElapsed() {
        let room = scheduledRoom()
        let bus = room.bus
        bus.player = { AnyView(EmptyView()) }
        let before = Date()
        room.open("shopping")
        let after = Date()
        bus.scheduledWidget = "clouds"
        room.scheduleChanged(at: before.addingTimeInterval(59))
        bus.spotlightMusic?(15)
        XCTAssertEqual(bus.selectedWidget, "shopping")
        XCTAssertNil(room.temporary)
        room.restoreDisplay(at: after.addingTimeInterval(60))
        XCTAssertEqual(bus.selectedWidget, "clouds")
        XCTAssertEqual(bus.panel, .widgets)
        bus.spotlightMusic?(15)
        XCTAssertEqual(bus.selectedWidget, NativeCard.player)
        room.closeCard()
        XCTAssertEqual(bus.selectedWidget, "clouds")
    }

    @MainActor func testRightWidgetPagesButTranscriptAndScrollableControlsKeepVerticalDrags() {
        let room = scheduledRoom()
        let bus = room.bus
        XCTAssertTrue(room.rightWidget)
        room.swipe(.next)
        XCTAssertEqual(bus.selectedWidget, "clouds")
        room.open(NativeCard.memo)
        room.swipe(.next, scrollingContent: true)
        XCTAssertEqual(bus.selectedWidget, NativeCard.memo)
        bus.player = { AnyView(EmptyView()) }
        room.open(NativeCard.player)
        room.swipe(.previous, scrollingContent: true)
        XCTAssertEqual(bus.selectedWidget, NativeCard.player)
        room.swipe(.previous)
        XCTAssertEqual(bus.selectedWidget, NativeCard.memo)
        room.move(to: .chat)
        room.swipe(.next)
        XCTAssertNil(bus.selectedWidget)
        XCTAssertEqual(bus.panel, .chat)
    }

    @MainActor func testWaitingScheduleIsRecomputedOnExitAndDeletionCannotLeaveAStaleCard() throws {
        let room = scheduledRoom()
        let bus = room.bus
        XCTAssertTrue(bus.showWidget("clouds", 5))
        let deadline = try XCTUnwrap(room.temporaryDeadline)
        bus.browserVisible = true
        room.restoreDisplay(at: deadline)
        bus.scheduledWidget = "shopping"
        room.scheduleChanged()
        bus.browserVisible = false
        room.restoreDisplay()
        XCTAssertEqual(room.chosen, "shopping")
        XCTAssertEqual(bus.selectedWidget, "shopping")
        XCTAssertTrue(bus.showWidget("clouds", 5))
        room.overlay = .settings
        bus.widgets.removeAll { $0.id == "clouds" }
        room.reconcileDeck()
        XCTAssertNil(bus.selectedWidget)
        XCTAssertNil(room.temporary)
        room.closeOverlay()
        XCTAssertEqual(room.chosen, "shopping")
        XCTAssertEqual(bus.selectedWidget, "shopping")
    }
}
#endif
