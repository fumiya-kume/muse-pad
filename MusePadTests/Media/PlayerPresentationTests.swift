#if os(iOS)
import XCTest
import SwiftUI
@testable import MusePad

final class PlayerPresentationTests: XCTestCase {
    @MainActor func testStripRenewalAndQueueRequestAreExplicitAndAutomaticTrackFocusIsNot() throws {
        let room = RoomController()
        let bus = room.bus
        bus.link.vaultAccess = .ready
        bus.player = { AnyView(EmptyView()) }
        bus.openPlayer?()
        XCTAssertEqual(room.temporary, NativeCard.player)
        let original = try XCTUnwrap(room.temporaryDeadline)
        XCTAssertTrue(bus.requestMusic(60))
        let queue = try XCTUnwrap(room.temporaryDeadline)
        XCTAssertGreaterThan(queue.timeIntervalSince(original), 44)
        bus.spotlightMusic?(15)
        XCTAssertEqual(room.temporaryDeadline, queue)
        room.restoreDisplay(at: original)
        XCTAssertEqual(room.temporary, NativeCard.player)
        bus.browserVisible = true
        XCTAssertFalse(bus.requestMusic(60))
        XCTAssertEqual(room.temporaryDeadline, queue)
        bus.browserVisible = false
        room.restoreDisplay(at: queue)
        XCTAssertNil(room.temporary)
    }

    @MainActor func testPlayerTouchExtendsCallFocusAndExplicitDisplayOutlastsShortCall() throws {
        let room = RoomController()
        let bus = room.bus
        bus.link.vaultAccess = .ready
        bus.media.phase = .listen
        bus.player = { AnyView(EmptyView()) }
        bus.spotlightMusic?(8)
        let automatic = try XCTUnwrap(room.temporaryDeadline)
        XCTAssertEqual(room.secondary, NativeCard.player)
        bus.openPlayer?()
        let explicit = try XCTUnwrap(room.temporaryDeadline)
        XCTAssertGreaterThan(explicit.timeIntervalSince(automatic), 11)
        bus.media.phase = .idle
        room.finishedActivity(deferred: false)
        XCTAssertEqual(room.temporaryDeadline, explicit)
        XCTAssertEqual(bus.selectedWidget, NativeCard.player)
        XCTAssertNil(room.secondary)
    }

    @MainActor func testMusicQueueRequiresControlForShortcutsAndSharingForRemote() {
        XCTAssertTrue(MusicDeck.Origin.touch.allowsQueue(control: false, share: false))
        XCTAssertFalse(MusicDeck.Origin.shortcut.allowsQueue(control: false, share: true))
        XCTAssertTrue(MusicDeck.Origin.shortcut.allowsQueue(control: true, share: false))
        XCTAssertFalse(MusicDeck.Origin.remote.allowsQueue(control: true, share: false))
        XCTAssertFalse(MusicDeck.Origin.remote.allowsQueue(control: false, share: true))
        XCTAssertTrue(MusicDeck.Origin.remote.allowsQueue(control: true, share: true))
    }

    @MainActor func testRejectedPlayerDisplayAndEmptyHideDoNotCloseVoice() {
        let bus = RoomBus()
        bus.player = { AnyView(EmptyView()) }
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.link.owner = "test"
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "test"))
        let media = MuseMedia(bus: bus)
        media.owner = "test"
        var calls = [Int]()
        bus.requestMusic = { calls.append($0); return false }
        var attempts = 0
        bus.setBrightness = { _ in attempts += 1; throw RoomFailure("Not permitted") }
        for phrase in ["音楽のウィジェット見せて", "ウィジェットをしまって", "再生リストを見せて", "明るさを下げて"] {
            let call = LiveAudioCall(origin: .wake, video: false, now: media.now,
                                     chat: "Main", previous: [], wait: .standard)
            call.allowShortcuts = true
            media.call = call
            media.ownerCaption(phrase, id: "first", in: call)
            XCTAssertTrue(media.call === call)
            XCTAssertNil(media.pendingAction)
            media.finishCall(cue: false)
        }
        XCTAssertEqual(calls, [60])
        XCTAssertEqual(attempts, 1)
    }
}
#endif

#if os(iOS)
extension PlayerPresentationTests {
    @MainActor func testVoicePauseClosesOnlyTheDirectlyOpenedPlayerAndAnIdleTimeoutDoesNot() {
        let room = RoomController()
        let bus = room.bus
        bus.link.vaultAccess = .ready
        bus.player = { AnyView(EmptyView()) }
        room.open(NativeCard.player)
        XCTAssertEqual(bus.selectedWidget, NativeCard.player)
        XCTAssertNil(room.temporary)
        bus.dismissPlayer()
        XCTAssertEqual(bus.selectedWidget, NativeCard.player)
        bus.dismissPausedPlayer?()
        XCTAssertEqual(bus.panel, .center)
        XCTAssertNil(bus.selectedWidget)
        room.open(NativeCard.today)
        bus.dismissPausedPlayer?()
        XCTAssertEqual(bus.selectedWidget, NativeCard.today)
        XCTAssertEqual(bus.panel, .widgets)
    }
}
#endif
