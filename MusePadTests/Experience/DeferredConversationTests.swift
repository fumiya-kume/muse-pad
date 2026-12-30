#if os(iOS)
import XCTest
@testable import MusePad

final class DeferredConversationTests: XCTestCase {
    /// Exercise only room presentation. No foreground event, hardware request
    /// or real voice connection is issued by this test.
    @MainActor private func automaticWake() -> RoomController {
        let room = RoomController()
        room.resting = .automatic
        room.foreground = true
        room.bus.link.owner = "local-wake-test"
        room.bus.link.vaultAccess = .ready
        room.bus.link.status = .ready
        room.bus.media.wakeEnabled = true
        room.bus.media.phase = .connect
        room.bus.media.deferringCard = true
        XCTAssertFalse(room.bus.presenceAllowed)
        room.revealAutomaticWake()
        XCTAssertEqual(room.resting, .automatic)
        XCTAssertNil(room.deferredConversation)
        PhonePriority.apply(PhoneArchive(owner: "local-wake-test"), liveProof: false, busy: false, to: room.bus)
        XCTAssertTrue(room.bus.presenceAllowed)
        return room
    }

    @MainActor func testSilentTriggerShowsConnectionCountdownAndAnOperableEndControl() throws {
        let room = automaticWake()
        let bus = room.bus
        var ended = 0
        bus.endCall = { [weak bus] in
            ended += 1
            bus?.media = RoomMediaState()
        }
        room.revealAutomaticWake()
        XCTAssertEqual(room.resting, .awake)
        XCTAssertTrue(room.protecting)
        XCTAssertFalse(room.rightOccupied)
        XCTAssertEqual(room.deferredConversation?.phase, .connect)
        XCTAssertEqual(room.deferredConversation?.capturing, false)
        XCTAssertNil(room.deferredConversation?.countdown)
        XCTAssertTrue(bus.lines.isEmpty)
        bus.media.phase = .listen
        bus.media.capturing = true
        var clock = CallClock(now: 0, preset: .standard)
        for instant in 0...6 {
            guard case .waiting(let remaining) = clock.check(now: Double(instant), available: true, busy: false) else {
                XCTFail("A silent wake ended before its response window")
                return
            }
            bus.media.countdown = remaining
            let controls = try XCTUnwrap(room.deferredConversation)
            XCTAssertTrue(controls.capturing)
            XCTAssertEqual(controls.phase, .listen)
            XCTAssertEqual(controls.countdown, instant < 2 ? nil : 7 - instant)
        }
        XCTAssertEqual(clock.check(now: 7, available: true, busy: false), .finish)
        let controls = try XCTUnwrap(room.deferredConversation)
        controls.end()
        XCTAssertEqual(ended, 1)
        XCTAssertNil(room.deferredConversation)
    }

    @MainActor func testShortcutArrivingBeforeSceneRefreshWakesRoomAndSurvivesDeferredHangup() throws {
        let room = automaticWake()
        let bus = room.bus
        bus.widgets = [
            RoomWidget(id: "agenda", name: "agenda", right: true),
            RoomWidget(id: "forecast", name: "forecast")
        ]
        bus.scheduledWidget = "agenda"
        XCTAssertTrue(bus.showWidget("forecast", 60))
        XCTAssertEqual(room.resting, .awake)
        XCTAssertEqual(bus.selectedWidget, "forecast")
        XCTAssertNotNil(room.deferredConversation)
        let deadline = try XCTUnwrap(room.temporaryDeadline)
        bus.media.phase = .idle
        bus.media.deferringCard = false
        room.finishedActivity(deferred: true)
        XCTAssertEqual(bus.selectedWidget, "forecast")
        XCTAssertNil(room.deferredConversation)
        room.restoreDisplay(at: deadline)
        XCTAssertEqual(bus.selectedWidget, "agenda")
        XCTAssertTrue(room.rightWidget)
    }

    @MainActor func testManualRestAndPrivacyGatesNeverWakeForAStaleDeferredPhase() {
        enum Block: CaseIterable { case manual, disabled, background, busy, absent, offline, invitationOnly, locked }
        for block in Block.allCases {
            let room = automaticWake()
            let bus = room.bus
            switch block {
            case .manual: room.resting = .manual
            case .disabled: bus.media.wakeEnabled = false
            case .background: room.foreground = false
            case .busy: bus.phoneBusy = true
            case .absent: bus.presenceAllowed = false
            case .offline: bus.link.status = .offline
            case .locked: bus.link.vaultAccess = .locked
            case .invitationOnly: bus.media.announcement = true
            }
            let previous = room.resting
            room.revealAutomaticWake()
            XCTAssertEqual(room.resting, previous)
            XCTAssertNil(room.deferredConversation)
            XCTAssertFalse(bus.showWidget(NativeCard.today, 5))
        }
    }

    @MainActor func testExpandedCallTakesOverWithoutShowingDuplicateControls() {
        let room = automaticWake()
        let bus = room.bus
        room.revealAutomaticWake()
        bus.media.phase = .listen
        bus.media.countdown = 2
        XCTAssertEqual(room.deferredConversation?.countdown, 2)
        bus.media.phase = .think
        bus.media.countdown = nil
        XCTAssertNil(room.deferredConversation?.countdown)
        bus.media.deferringCard = false
        XCTAssertTrue(room.rightOccupied)
        XCTAssertNil(room.deferredConversation)
    }
}
#endif
