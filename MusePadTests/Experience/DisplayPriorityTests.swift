#if os(iOS)
import XCTest
import SwiftUI
@testable import MusePad

final class DisplayPriorityTests: XCTestCase {
    @MainActor func testOpeningEachSideUsesItsOwnScheduleAndKeepsAnOrdinaryChatAvailable() throws {
        let room = scheduledRoom()
        let bus = room.bus
        bus.player = { AnyView(EmptyView()) }
        bus.scheduledWidgetsBySide = [.widgets: "clouds", .chat: "agenda"]
        room.move(to: .center)
        room.move(to: .widgets)
        XCTAssertEqual(bus.selectedWidget, "clouds")
        room.move(to: .center)
        room.move(to: .chat)
        XCTAssertTrue(room.rightWidget)
        XCTAssertEqual(bus.selectedWidget, "agenda")
        room.move(to: .chat)
        XCTAssertFalse(room.rightWidget)
        XCTAssertNil(bus.selectedWidget)
        bus.scheduledWidgetsBySide = [:]
        bus.scheduledWidget = nil
        room.move(to: .widgets)
        XCTAssertEqual(bus.selectedWidget, "shopping")
        room.move(to: .chat)
        XCTAssertFalse(room.rightWidget)
        XCTAssertNil(bus.selectedWidget)
    }

    @MainActor func testFullDeckIndicatorsWrapAndInterruptedSwipeLeavesCurrentCardIntact() throws {
        let room = scheduledRoom()
        let bus = room.bus
        room.foreground = true
        bus.widgets = (0..<12).map { RoomWidget(id: "w\($0)", name: "w\($0)", full: $0.isMultiple(of: 2)) }
        bus.scheduledWidget = nil
        bus.player = { AnyView(EmptyView()) }
        room.open(NativeCard.player)
        let portrait = CGSize(width: 320, height: 694)
        let turn = RoomPageDrag(room: room, size: portrait, scrolling: false)
        turn.finish(room: room, size: CGSize(width: 694, height: 320), movement: .next)
        XCTAssertEqual(bus.selectedWidget, NativeCard.player)
        turn.finish(room: room, size: portrait, movement: .next)
        XCTAssertEqual(bus.selectedWidget, "w0")
        let entries = CardIndicator.entries(room)
        XCTAssertEqual(entries.map(\.id), room.nextCards)
        XCTAssertEqual(entries.count, 16)
        XCTAssertEqual(entries.filter(\.selected).map(\.id), ["w0"])
        XCTAssertEqual(entries.filter(\.full).count, 6)
        XCTAssertGreaterThan(entries[1].height, entries[2].height)
        for _ in 0..<entries.count { room.swipe(.next) }
        XCTAssertEqual(bus.selectedWidget, "w0")
        let old = RoomPageDrag(room: room, size: portrait, scrolling: false)
        room.overlay = .settings
        room.overlay = nil
        old.finish(room: room, size: portrait, movement: .previous)
        XCTAssertEqual(bus.selectedWidget, "w0")
        XCTAssertTrue(bus.showWidget("w2", 5))
        let obsolete = room.closeAction(for: "w2")
        let firstDeadline = try XCTUnwrap(room.temporaryDeadline)
        XCTAssertTrue(bus.showWidget("w2", 60))
        let current = room.temporaryDeadline
        obsolete()
        room.restoreDisplay(at: firstDeadline)
        XCTAssertEqual(room.temporaryDeadline, current)
        XCTAssertEqual(bus.selectedWidget, "w2")
        XCTAssertTrue(bus.hideWidget())
    }

    @MainActor func testOldPageButtonsAndShortcutCannotCancelAReplacementOrFillAnIncomingCall() throws {
        let room = RoomController(installFeatures: { _, _ in })
        defer { room.phaseChanged(.background, protectedData: true) }
        room.foreground = true
        let bus = room.bus
        bus.link.vaultAccess = .ready
        bus.widgets = [RoomWidget(id: "first", name: "first"), RoomWidget(id: "next", name: "next")]
        XCTAssertTrue(bus.showWidget("first", 10))
        let former = RoomCardPosition(room)
        let close = room.closeAction(for: "first")
        XCTAssertTrue(bus.showWidget("first", 55))
        let deadline = try XCTUnwrap(room.temporaryDeadline)
        former.open(NativeCard.timer, in: room)
        former.turn(.previous, in: room)
        close()
        XCTAssertEqual(bus.selectedWidget, "first")
        XCTAssertEqual(room.temporaryDeadline, deadline)

        let incoming = RoomCardPosition(room)
        bus.media.phase = .listen
        room.sync()
        XCTAssertTrue(bus.showWidget("next", 65))
        let during = try XCTUnwrap(room.temporaryDeadline)
        incoming.turn(.next, in: room)
        incoming.open(NativeCard.memo, in: room)
        XCTAssertEqual(room.secondary, "next")
        XCTAssertEqual(bus.selectedWidget, "next")
        XCTAssertEqual(room.temporaryDeadline, during)
        XCTAssertTrue(bus.media.inCall)
        XCTAssertTrue(bus.hideWidget())
    }

    @MainActor func testCardNavigationUsesTheDisplayedOrderAndTheCurrentVisitEvenAtTheSameName() {
        let room = RoomController(installFeatures: { _, _ in })
        defer { room.phaseChanged(.background, protectedData: true) }
        room.foreground = true
        let bus = room.bus
        bus.link.vaultAccess = .ready
        bus.widgets = [RoomWidget(id: "first", name: "first"), RoomWidget(id: "next", name: "next")]
        room.open("first")
        let old = RoomCardPosition(room)
        let close = room.closeAction(for: "first")
        let size = CGSize(width: 320, height: 694)
        let drag = RoomPageDrag(room: room, size: size, scrolling: false)
        bus.widgets.insert(RoomWidget(id: "new", name: "new"), at: 1)
        room.reconcileDeck()
        old.turn(.next, in: room)
        drag.finish(room: room, size: size, movement: .next)
        XCTAssertEqual(bus.selectedWidget, "first")
        RoomCardPosition(room).turn(.next, in: room)
        XCTAssertEqual(bus.selectedWidget, "new")
        bus.widgets.remove(at: 1)
        room.reconcileDeck()
        room.open("first")
        close()
        old.open(NativeCard.timer, in: room)
        XCTAssertEqual(bus.selectedWidget, "first")
        XCTAssertEqual(CardIndicator.entries(room).filter(\.selected).map(\.id), ["first"])
        RoomCardPosition(room).open(NativeCard.timer, in: room)
        XCTAssertEqual(bus.selectedWidget, NativeCard.timer)
    }

    @MainActor func testDismissedInCallCardCannotReturnWithDataOrAStaleTap() throws {
        let room = RoomController(installFeatures: { _, _ in })
        let bus = room.bus
        bus.widgets = [RoomWidget(id: "agenda", name: "agenda", right: true),
                       RoomWidget(id: "clouds", name: "clouds"),
                       RoomWidget(id: "shopping", name: "shopping")]
        bus.scheduledWidget = "agenda"
        room.resumeSchedule()
        bus.media.phase = .listen
        room.sync()
        XCTAssertTrue(bus.showWidget("clouds", 30))
        let close = room.closeAction(for: "clouds")
        close()
        XCTAssertNil(room.secondary)
        XCTAssertTrue(bus.media.inCall)
        let update = try XCTUnwrap(bus.showWidgetOnUpdate)
        XCTAssertFalse(update("clouds", 30))
        XCTAssertTrue(update("shopping", 30))
        close()
        XCTAssertEqual(room.secondary, "shopping")
        XCTAssertTrue(bus.showWidget("clouds", 60))
        close()
        XCTAssertEqual(room.secondary, "clouds")
        room.closeCard()
        XCTAssertFalse(update("clouds", 30))
        bus.media.phase = .idle
        room.finishedActivity(deferred: false)
        XCTAssertEqual(bus.selectedWidget, "agenda")
        XCTAssertEqual(bus.widgets.count, 3)
        bus.media.phase = .listen
        room.sync()
        XCTAssertTrue(update("clouds", 30))
        XCTAssertTrue(bus.hideWidget())
    }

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

    @MainActor private func restoredMemoRoom() -> RoomController {
        let room = RoomController(installFeatures: { _, _ in })
        room.foreground = true
        let bus = room.bus
        bus.link.vaultAccess = .ready
        bus.widgets = [RoomWidget(id: "agenda", name: "agenda", right: true),
                       RoomWidget(id: "clouds", name: "clouds")]
        bus.memo = "Saved here"
        bus.saveMemo = { [weak room] text in room?.bus.memo = text }
        room.resumeSchedule()
        return room
    }

    @MainActor func testTourKeepsTheSameMemoPageAcrossSaveClearAndWrapWithoutChangingOrdinaryPinning() async throws {
        let room = RoomController(installFeatures: { _, _ in })
        defer { room.phaseChanged(.background, protectedData: true) }
        room.foreground = true
        let bus = room.bus
        bus.link.vaultAccess = .ready
        bus.saveMemo = { [weak room] text in room?.bus.memo = text }
        let order = [NativeCard.today, NativeCard.timer, NativeCard.memo]
        room.startTour()
        XCTAssertEqual(room.nextCards, order)
        RoomCardPosition(room).turn(.previous, in: room)
        for note in ["海辺の予定", "", "明日の持ち物"] {
            XCTAssertEqual(bus.selectedWidget, NativeCard.memo)
            room.present(.memo)
            let access = try XCTUnwrap(room.memoAccess)
            try await room.saveMemo(note, for: access)
            room.scheduleChanged()
            XCTAssertEqual(bus.memo, note)
            XCTAssertEqual(room.tour, .widgets)
            XCTAssertEqual(room.nextCards, order)
            XCTAssertEqual(room.chosen, NativeCard.memo)
            XCTAssertEqual(bus.selectedWidget, room.chosen)
            let dots = CardIndicator.entries(room)
            XCTAssertEqual(dots.map(\.selected), [false, false, true])
            XCTAssertEqual(CardIndicator.position(dots, in: .japanese), "3枚中3枚目、標準")
            XCTAssertEqual(CardIndicator.position(dots, in: .english), "3 of 3, Short")
            XCTAssertEqual(CardIndicator.position(dots, in: .simplified), "第 3 个，共 3 个，矮卡片")
            XCTAssertEqual(CardIndicator.position(dots, in: .traditional), "第 3 個，共 3 個，矮卡片")
            RoomCardPosition(room).turn(.next, in: room)
            XCTAssertEqual(bus.selectedWidget, NativeCard.today)
            room.swipe(.previous)
        }
        room.closeCard()
        XCTAssertEqual(room.nextCards.first, NativeCard.memo)
        room.startTour()
        XCTAssertEqual(room.nextCards, order)
        XCTAssertEqual(room.chosen, NativeCard.today)
        room.closeCard()
        room.resumeSchedule()
        XCTAssertEqual(bus.selectedWidget, NativeCard.memo)
        XCTAssertEqual(bus.memo, "明日の持ち物")
        bus.player = { AnyView(EmptyView()) }
        XCTAssertEqual(Array(room.nextCards.prefix(2)), [NativeCard.player, NativeCard.memo])
    }

    @MainActor func testClearingAnAutomaticallyOpenedMemoShowsItsEmptyCardUntilTheIdleDeadline() async throws {
        for scheduled in [false, true] {
            let room = restoredMemoRoom()
            defer { room.phaseChanged(.background, protectedData: true) }
            let bus = room.bus
            XCTAssertEqual(bus.selectedWidget, NativeCard.memo)
            room.present(.memo)
            let access = try XCTUnwrap(room.memoAccess)
            if scheduled {
                bus.scheduledWidget = "agenda"
                room.scheduleChanged() // The schedule changed underneath the editor.
            }
            let before = Date()
            try await room.saveMemo("", for: access)
            XCTAssertNil(room.overlay)
            XCTAssertTrue(bus.memo.isEmpty)
            room.scheduleChanged() // SwiftUI observes the cleared pin.
            let deadline = try XCTUnwrap(room.idleDeadline)
            XCTAssertGreaterThanOrEqual(deadline, before.addingTimeInterval(60))
            room.restoreDisplay(at: deadline.addingTimeInterval(-1))
            XCTAssertEqual(bus.panel, .widgets)
            XCTAssertEqual(bus.selectedWidget, NativeCard.memo)
            XCTAssertEqual(CardIndicator.entries(room).filter(\.selected).map(\.id), [NativeCard.memo])
            room.restoreDisplay(at: deadline)
            XCTAssertEqual(bus.panel, scheduled ? .chat : .center)
            XCTAssertEqual(bus.selectedWidget, scheduled ? "agenda" : nil)
            XCTAssertEqual(room.rightWidget, scheduled)
        }
    }

    @MainActor func testMemoCancelResumesTheScheduleAndSaveNeverBlocksLaterExplicitNavigation() async throws {
        let room = restoredMemoRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        room.present(.memo)
        bus.scheduledWidget = "agenda"
        room.scheduleChanged()
        room.closeOverlay()
        XCTAssertEqual(bus.memo, "Saved here")
        XCTAssertEqual(bus.selectedWidget, "agenda")
        bus.scheduledWidget = nil
        room.scheduleChanged()
        XCTAssertEqual(bus.selectedWidget, NativeCard.memo)
        room.present(.memo)
        let access = try XCTUnwrap(room.memoAccess)
        try await room.saveMemo("Updated", for: access)
        XCTAssertEqual(bus.memo, "Updated")
        room.move(to: .chat, preferScheduled: false)
        bus.scheduledWidget = "agenda"
        room.scheduleChanged()
        XCTAssertEqual(bus.panel, .chat)
        XCTAssertNil(bus.selectedWidget)
        XCTAssertTrue(bus.showWidget("clouds", 10))
        XCTAssertEqual(bus.selectedWidget, "clouds")
        let end = try XCTUnwrap(room.temporaryDeadline)
        room.restoreDisplay(at: end)
        XCTAssertEqual(bus.selectedWidget, "agenda")
        XCTAssertTrue(room.rightWidget)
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
