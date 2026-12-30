#if os(iOS)
import XCTest
import SwiftUI
import UIKit
@testable import MusePad

final class PlayerPresentationTests: XCTestCase {
    @MainActor func testQueueKeepsAReachableRowAndBackButtonBesideCallControls() throws {
        let room = RoomController(installFeatures: { _, _ in })
        let bus = room.bus
        bus.link.vaultAccess = .ready
        bus.media.phase = .listen
        bus.player = { AnyView(EmptyView()) }
        XCTAssertTrue(bus.requestMusic(60))
        let close = room.closeAction(for: NativeCard.player)
        for size in [CGSize(width: 320, height: 280), CGSize(width: 320, height: 320),
                     CGSize(width: 320, height: 694), CGSize(width: 694, height: 320),
                     CGSize(width: 1024, height: 768)] {
            let pane = RoomPaneLayout(size: size, room: room, largeText: true)
            let card = try XCTUnwrap(pane.secondaryFrame)
            let chat = CGRect(x: size.width - pane.inset - pane.paneSize.width,
                              y: size.height - pane.bottom - pane.paneSize.height,
                              width: pane.paneSize.width, height: pane.paneSize.height)
            XCTAssertFalse(card.intersects(chat))
            let direct = card.height <= 175
            // The short panel places Close beside the player. WidgetPane
            // instead reserves a header and vertical padding above and below.
            let width = card.width - (direct ? 72 : 42) - 16
            let height = card.height - (direct ? 0 : 85)
            let inner = CGSize(width: width, height: height)
            let list = MusicCardLayout(size: inner, canList: true, showingQueue: true)
            let song = MusicCardLayout(size: inner, canList: true, showingQueue: false)
            XCTAssertNotEqual(list.queue, .hidden)
            XCTAssertEqual(song.queue, .hidden)
            XCTAssertEqual(list.needsToggle, list.compact)
            XCTAssertGreaterThanOrEqual(height, 44)
            XCTAssertGreaterThanOrEqual(song.playSize, 44)
            let controls = song.playSize + CGFloat(song.controlCount - 1) * (44 + song.spacing)
            XCTAssertLessThanOrEqual(controls, width + 0.1)
            if list.queue == .inline {
                XCTAssertGreaterThanOrEqual(width - (list.inlinePause ? 96 : 48), 88)
            } else {
                let header: CGFloat = list.queue == .regular ? 50 : 0
                XCTAssertGreaterThanOrEqual(height - list.playSize - 6 - header, 44)
            }
            XCTAssertEqual(MusicCardLayout(size: inner, canList: false, showingQueue: true).queue, .hidden)
        }
        close()
        XCTAssertNil(room.secondary)
        XCTAssertTrue(bus.media.inCall)
    }

    @MainActor func testCompactQueueUsesOriginalNumbersAndRejectsRowsFromAClosedOrReplacedList() {
        let revision = UUID()
        var plays = [MusicQueueChoice]()
        let list = MusicQueueList(count: 75, current: 40, compact: true, revision: revision,
                                  metadata: { ("Long example title number \($0 + 1)", "Artist") },
                                  play: { plays.append($0) }, renew: {})
        for size in [CGSize(width: 96, height: 44), CGSize(width: 152, height: 52),
                     CGSize(width: 177, height: 94)] {
            let host = UIHostingController(rootView: list.dynamicTypeSize(.xxLarge))
            host.safeAreaRegions = []
            let result = host.sizeThatFits(in: size)
            XCTAssertGreaterThanOrEqual(result.height, 44)
            XCTAssertLessThanOrEqual(result.height, size.height + 0.5)
            XCTAssertLessThanOrEqual(result.width, size.width + 0.5)
        }
        list.choose(-1)
        list.choose(75)
        XCTAssertTrue(plays.isEmpty)
        list.choose(39)
        list.choose(74)
        XCTAssertEqual(plays.map(\.number), [40, 75])
        for choice in plays {
            XCTAssertTrue(choice.available(in: revision, count: 75, showing: true))
            XCTAssertFalse(choice.available(in: UUID(), count: 75, showing: true))
            XCTAssertFalse(choice.available(in: revision, count: 75, showing: false))
            XCTAssertFalse(choice.available(in: revision, count: 39, showing: true))
        }
    }

    @MainActor func testAnIdlePlayerCanBeOpenedFromTheDeckUntilItsSourceIsRemoved() {
        let room = RoomController(installFeatures: { _, _ in })
        let bus = room.bus
        bus.link.vaultAccess = .ready
        bus.player = { AnyView(EmptyView()) }
        XCTAssertTrue(bus.requestMusic(300))
        var presentation = MusicPresentation()
        presentation.pause(at: 1)
        let status = presentation.update(song: 4, playing: false, at: 121)
        XCTAssertTrue(status.relinquishFocus)
        if status.relinquishFocus { bus.dismissPlayer() }
        XCTAssertNil(room.temporary)
        XCTAssertTrue(room.nextCards.contains(NativeCard.player))
        room.open(NativeCard.player)
        XCTAssertEqual(bus.selectedWidget, NativeCard.player)
        XCTAssertFalse(presentation.update(song: 4, playing: false, at: 125).relinquishFocus)
        bus.player = nil
        room.reconcileDeck()
        XCTAssertFalse(room.nextCards.contains(NativeCard.player))
        XCTAssertNotEqual(bus.selectedWidget, NativeCard.player)
    }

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
        defer { withExtendedLifetime(bus) {} }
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
