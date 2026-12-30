#if os(iOS)
import XCTest
@testable import MusePad

final class PhoneRestTests: XCTestCase {
    @MainActor func testSceneUsesVerifiedSuspensionAcrossReconnectWithoutHidingMusicOrCalls() {
        let room = RoomController(installFeatures: { _, _ in })
        room.foreground = true
        let bus = room.bus
        bus.link.owner = "fixture"
        bus.link.vaultAccess = .ready
        var library = RoomLibrary()
        library.day = RoomAsset(.image, bytes: 1)
        for name in ["sleep", "sleep-night", "music", "speak", "connect", "incoming"] {
            library.actions[name] = RoomAsset(.video, bytes: 1)
        }
        @MainActor func check(_ expected: RoomPhase, dark: Bool = false, line: UInt = #line) {
            let actual = room.currentConditions().phase
            XCTAssertEqual(actual, expected, line: line)
            let key = dark && expected == .sleep ? "sleep-night" : expected.rawValue
            let clip = expected == .idle ? library.day : library.actions[key]
            XCTAssertNotNil(clip, line: line)
            XCTAssertEqual(library.loop(phase: actual, dark: dark), clip, line: line)
        }

        for status in [LinkStatus.offline, .reconnecting, .serviceUnavailable] {
            bus.link.status = status
            check(.idle)
        }
        bus.link.suspended = true
        for status in [LinkStatus.serviceUnavailable, .reconnecting, .offline, .reconnecting] {
            bus.link.status = status
            check(.sleep)
            check(.sleep, dark: true)
        }
        bus.media.playing = true
        check(.music)
        bus.media.phase = .connect
        check(.connect)
        bus.media.phase = .speak
        check(.speak)
        bus.phoneCardVisible = true
        check(.incoming)
        bus.phoneCardVisible = false
        bus.media.phase = .idle
        bus.media.playing = false
        check(.sleep)
        bus.link.vaultAccess = .locked
        check(.idle)
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.link.suspended = false
        check(.idle)
        room.resting = .automatic
        check(.sleep)
        room.resting = .manual
        check(.sleep)
    }

    @MainActor func testManualRestRemainsEffectiveAcrossRingingDismissalBackgroundAndCallWaiting() {
        let room = RoomController()
        room.resting = .manual
        room.foreground = true
        room.bus.link.owner = "test"
        room.bus.link.vaultAccess = .ready
        room.bus.link.status = .ready
        PhonePriority.apply(PhoneArchive(owner: "test"), liveProof: false, busy: false, to: room.bus)
        room.bus.media.wakeEnabled = true
        let events: [(busy: Bool, card: Bool, active: Bool)] = [
            (true, true, true), (true, false, true), (true, false, false),
            (true, true, true), (true, false, true), (true, true, true),
            (false, true, true), (false, false, true)
        ]
        for event in events {
            room.foreground = event.active
            room.bus.phoneBusy = event.busy
            room.bus.phoneCardVisible = event.card
            room.reconcilePhoneActivity()
            let state = room.currentConditions()
            XCTAssertEqual(room.resting, .manual)
            XCTAssertEqual(room.restingCoverVisible, !event.card)
            XCTAssertEqual(state.phase, event.card ? .incoming : .sleep)
            XCTAssertTrue(state.manualRest)
            XCTAssertFalse(state.permitsConversation(existing: false))
            XCTAssertNil(room.idleDeadline)
        }
        room.finishedActivity(deferred: false)
        XCTAssertTrue(room.currentConditions().manualRest)
        XCTAssertTrue(room.restingCoverVisible)
        // Avoid any real foreground service transition during the test.
        room.foreground = false
        room.wake()
        XCTAssertEqual(room.resting, .awake)
        XCTAssertFalse(room.currentConditions().manualRest)
    }

    @MainActor func testHiddenCardDefersTheIdleTimerUntilThePhoneIsFree() throws {
        let room = RoomController()
        room.foreground = true
        room.touch()
        let original = try XCTUnwrap(room.idleDeadline)
        room.bus.phoneBusy = true
        room.bus.phoneCardVisible = true
        room.reconcilePhoneActivity()
        XCTAssertNil(room.idleDeadline)
        room.bus.phoneCardVisible = false
        room.reconcilePhoneActivity()
        room.finishedActivity(deferred: false)
        XCTAssertNil(room.idleDeadline)
        room.bus.phoneBusy = false
        room.reconcilePhoneActivity()
        let refreshed = try XCTUnwrap(room.idleDeadline)
        XCTAssertGreaterThanOrEqual(refreshed, original)
        room.reconcilePhoneActivity()
        XCTAssertEqual(room.idleDeadline, refreshed)
    }

    @MainActor func testAutomaticRestCanShowTheCallAndWaitsForTheEndingCardToClear() {
        let room = RoomController()
        room.foreground = true
        room.resting = .automatic
        room.bus.phoneBusy = true
        room.bus.phoneCardVisible = true
        room.reconcilePhoneActivity()
        XCTAssertEqual(room.resting, .awake)
        XCTAssertFalse(room.restingCoverVisible)
        room.bus.phoneBusy = false
        room.reconcilePhoneActivity()
        XCTAssertNil(room.idleDeadline)
        room.bus.phoneCardVisible = false
        room.reconcilePhoneActivity()
        XCTAssertNotNil(room.idleDeadline)
    }
}
#endif
