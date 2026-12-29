#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import MusePad

/// Measure the production controls directly, without activating a second
/// UIWindowScene, loading a real pairing or presenting a system dialog.
final class CompactRoomTests: XCTestCase {
    @MainActor private func makeRoom() -> RoomController {
        let room = RoomController(installFeatures: { _, _ in })
        room.foreground = true
        room.bus.passcodeSet = false
        room.bus.link.vaultAccess = .ready
        room.bus.link.status = .unpaired
        return room
    }

    @MainActor private func fitted<Content: View>(_ content: Content, room: RoomController,
                                                 width: CGFloat, height: CGFloat, type: DynamicTypeSize,
                                                 file: StaticString = #filePath, line: UInt = #line) -> CGSize {
        let view = content.environmentObject(room).environmentObject(room.bus)
            .environment(\.horizontalSizeClass, .compact)
            .environment(\.dynamicTypeSize, type)
        let host = UIHostingController(rootView: view)
        host.safeAreaRegions = []
        let result = host.sizeThatFits(in: CGSize(width: width, height: height))
        XCTAssertGreaterThan(result.width, 0, file: file, line: line)
        XCTAssertGreaterThanOrEqual(result.height, 44, file: file, line: line)
        XCTAssertLessThanOrEqual(result.width, width + 0.5, file: file, line: line)
        XCTAssertLessThanOrEqual(result.height, height + 0.5, file: file, line: line)
        return result
    }

    @MainActor func testPairAndTourStackAtAccessibilitySizesAndShareOneRowOnWideDisplays() {
        let room = makeRoom()
        let wide = fitted(RoomWelcomeActions(), room: room, width: 850, height: 200, type: .large)
        XCTAssertLessThan(wide.height, 98)
        for type in [DynamicTypeSize.accessibility1, .accessibility3, .accessibility5] {
            let compact = fitted(RoomWelcomeActions(), room: room, width: 320, height: 315, type: type)
            // Both 49-point buttons plus the 12-point separation must fit.
            XCTAssertGreaterThanOrEqual(compact.height, 110)
            XCTAssertGreaterThan(compact.height, wide.height)
        }
        XCTAssertNil(room.overlay)
    }

    @MainActor func testWidgetShortcutsSettingsAndCallEndFitActualInsetsAt320Points() {
        let room = makeRoom()
        room.tour = .widgets
        let panelWidth: CGFloat = 320 - 16 * 2
        let widgetWidth = panelWidth - 21 * 2
        let chatWidth = panelWidth - 24 * 2
        room.bus.media.phase = .listen
        room.bus.media.capturing = true
        room.bus.media.countdown = 5
        for type in [DynamicTypeSize.large, .accessibility3, .accessibility5] {
            let controls = fitted(WidgetQuickActions(key: NativeCard.today), room: room,
                                  width: widgetWidth, height: 84, type: type)
            XCTAssertGreaterThanOrEqual(controls.width, 4 * 44 + 3 * 4)
            _ = fitted(RoomLightPicker(), room: room, width: 248, height: 320, type: type)
            let live = fitted(ConversationControls(), room: room, width: chatWidth, height: 190, type: type)
            XCTAssertGreaterThanOrEqual(live.height, 49)
        }
    }

    @MainActor func testSettingsAndCloseUseSeparateTargetsInNarrowAndKeyboardReducedPanes() {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let sizes = [CGSize(width: 320, height: 694), CGSize(width: 694, height: 320),
                     CGSize(width: 320, height: 320), CGSize(width: 1024, height: 320)]
        for panel in [RoomPanel.chat, .widgets] {
            room.move(to: panel)
            for size in sizes {
                for type in [DynamicTypeSize.large, .accessibility5] {
                    let layout = RoomPaneLayout(size: size, room: room, largeText: type.isAccessibilitySize)
                    let inline = size.height == 320
                    XCTAssertEqual(layout.settings, inline ? .panel : .header)
                    // Measure the actual SwiftUI button group after panel padding.
                    // Two 44-point targets require 98 points with their separation.
                    let actions = RoomPanelActions(showSettings: layout.settings == .panel,
                                                   closeID: panel == .chat ? "chat.close" : "widgets.close") {}
                    let available = layout.paneSize.width - (panel == .chat ? 48 : 42)
                    let controls = fitted(actions, room: room, width: available, height: 44, type: type)
                    XCTAssertEqual(controls.width, inline ? 98 : 44, accuracy: 0.5)
                    if panel == .chat {
                        _ = fitted(TalkPane(showSettings: inline), room: room, width: layout.paneSize.width,
                                   height: layout.paneSize.height, type: type)
                    } else {
                        _ = fitted(WidgetPane(showSettings: inline), room: room, width: layout.paneSize.width,
                                   height: layout.paneSize.height, type: type)
                    }
                }
            }
            room.present(.settings)
            XCTAssertEqual(room.overlay, .settings)
            room.closeOverlay()
            XCTAssertEqual(room.bus.panel, panel)
            if panel == .chat { room.move(to: .center) } else { room.closeCard() }
            XCTAssertEqual(room.bus.panel, .center)
        }
    }

    @MainActor func testKeyboardBoundaryReservesHeaderSpaceAndProtectsLiveControls() {
        let room = makeRoom()
        let keyboard = CGSize(width: 694, height: 320)
        XCTAssertEqual(RoomPaneLayout(size: keyboard, room: room, largeText: true).settings, .header)
        for panel in [RoomPanel.widgets, .chat] {
            room.move(to: panel)
            for height in [CGFloat(579), 580, 620, 694, 768, 834] {
                let size = CGSize(width: 1024, height: height)
                let layout = RoomPaneLayout(size: size, room: room, largeText: true)
                if height < 580 {
                    XCTAssertEqual(layout.settings, .panel)
                } else {
                    XCTAssertEqual(layout.settings, .header)
                    let top = height - layout.bottom - layout.paneSize.height
                    XCTAssertGreaterThanOrEqual(top - layout.headerTop - layout.settingsSize, 7.99)
                }
            }
        }

        room.bus.media.phase = .listen
        XCTAssertEqual(RoomPaneLayout(size: keyboard, room: room, largeText: false).settings, .hidden)
        room.bus.media.deferringCard = true
        XCTAssertEqual(RoomPaneLayout(size: keyboard, room: room, largeText: false).settings, .hidden)
        room.bus.media = RoomMediaState()
        room.bus.phoneCardVisible = true
        XCTAssertEqual(RoomPaneLayout(size: keyboard, room: room, largeText: false).settings, .hidden)
        room.bus.phoneCardVisible = false
        XCTAssertEqual(RoomPaneLayout(size: keyboard, room: room, largeText: false).settings, .panel)
    }

    @MainActor private func withLiveRoom(_ check: @MainActor (RoomController) throws -> Void) throws {
        let suite = "CompactRoomTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let room = RoomController(defaults: defaults, installFeatures: { _, _ in })
        defer {
            room.phaseChanged(.background, protectedData: true)
            room.timer.cancel()
            defaults.removePersistentDomain(forName: suite)
        }
        room.foreground = true
        room.bus.link.vaultAccess = .ready
        room.bus.player = { AnyView(Color.clear) }
        room.bus.media.playerTitle = String(repeating: "曲名とアーティスト · ", count: 10)
        room.bus.widgets = [RoomWidget(id: "right", name: "Example", full: true, right: true)]
        try check(room)
    }

    @MainActor func testTimerAndMusicClearTheEntireChatOrRightWidgetIncludingClose() throws {
        try withLiveRoom { room in
            let sizes = [CGSize(width: 1024, height: 768), CGSize(width: 320, height: 694),
                         CGSize(width: 620, height: 580), CGSize(width: 768, height: 1024)]
            for (timer, music) in [(true, false), (false, true), (true, true)] {
                room.timer.cancel()
                if timer {
                    room.timer.choose(180)
                    room.timer.start(at: .now)
                }
                room.bus.media.playing = music
                for right in [false, true] {
                    if right { room.open("right", deliberate: false) }
                    else { room.move(to: .chat) }
                    XCTAssertEqual(room.bus.panel, .chat)
                    XCTAssertEqual(room.rightWidget, right)
                    for size in sizes {
                        for type in [DynamicTypeSize.large, .accessibility5] {
                            let layout = RoomPaneLayout(size: size, room: room, largeText: type.isAccessibilitySize)
                            let live = try XCTUnwrap(layout.strips)
                            XCTAssertEqual(live.timer, timer)
                            XCTAssertEqual(live.title, music ? room.bus.media.playerTitle : nil)
                            XCTAssertGreaterThanOrEqual(live.top - layout.headerTop - layout.settingsSize, 7.99)
                            let top = size.height - layout.bottom - layout.paneSize.height
                            XCTAssertGreaterThanOrEqual(top - live.top - live.height, 7.99)
                            XCTAssertGreaterThanOrEqual(layout.paneSize.height, 299.99)
                            XCTAssertLessThanOrEqual(live.width, size.width - 2 * layout.inset)
                            XCTAssertGreaterThanOrEqual(live.rowHeight, 44)
                            if timer && music {
                                XCTAssertEqual(live.stacked, size.width == 620 || size.width == 768)
                                if !live.stacked {
                                    XCTAssertGreaterThanOrEqual(live.width - live.timerWidth - 8, 44)
                                }
                            }
                            if !right {
                                _ = fitted(RoomLiveStrips(layout: live), room: room,
                                           width: live.width, height: live.height, type: type)
                            }
                        }
                    }
                }
            }
        }
    }

    @MainActor func testLiveStripsReturnAfterLeavingTheirCardAndYieldToConversations() throws {
        try withLiveRoom { room in
            @MainActor func strips() -> RoomLiveStripLayout? {
                RoomPaneLayout(size: CGSize(width: 1024, height: 768), room: room, largeText: true).strips
            }
            room.bus.media.playing = true
            room.timer.start(at: .now)
            room.open(NativeCard.timer)
            XCTAssertFalse(try XCTUnwrap(strips()).timer)
            XCTAssertEqual(strips()?.title, room.bus.media.playerTitle)
            room.open(NativeCard.player)
            XCTAssertTrue(try XCTUnwrap(strips()).timer)
            XCTAssertNil(strips()?.title)
            room.closeCard()
            XCTAssertEqual(room.bus.panel, .center)
            XCTAssertTrue(try XCTUnwrap(strips()).timer)
            XCTAssertEqual(strips()?.title, room.bus.media.playerTitle)
            room.bus.media.phase = .listen
            XCTAssertNil(strips())
            room.bus.media.phase = .idle
            room.bus.phoneCardVisible = true
            XCTAssertNil(strips())
            room.bus.phoneCardVisible = false
            room.bus.player = nil
            XCTAssertNil(strips()?.title)
            XCTAssertTrue(try XCTUnwrap(strips()).timer)
            room.timer.cancel()
            XCTAssertNil(strips())
        }
    }

    @MainActor func testRotationAndAppSwitchKeepTheDraftPrivateAndRestoreItsOwnThread() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        bus.link.owner = "local-room"
        bus.link.status = .ready
        PhonePriority.apply(PhoneArchive(owner: bus.link.owner), liveProof: false, busy: false, to: bus)
        room.sync()
        room.move(to: .chat)
        let thread = try XCTUnwrap(room.draftDestination)
        let text = "明日の予定は？"
        room.editDraft(text, for: thread)
        let view = RoomSurface().environmentObject(room).environmentObject(bus)
            .environment(\.dynamicTypeSize, .accessibility3)
        let host = UIHostingController(rootView: view)
        host.safeAreaRegions = []
        for size in [CGSize(width: 320, height: 694), CGSize(width: 694, height: 320)] {
            host.view.frame = CGRect(origin: .zero, size: size)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            XCTAssertEqual(bus.panel, .chat)
            XCTAssertEqual(room.draft(for: thread)?.text, text)
        }
        room.phaseChanged(.inactive, protectedData: true)
        XCTAssertNil(room.draft(for: thread))
        room.phaseChanged(.background, protectedData: true)
        room.editDraft("Stale composition", for: thread)
        XCTAssertNil(room.draftDestination)
        room.phaseChanged(.active, protectedData: true)
        XCTAssertEqual(room.draftDestination, thread)
        XCTAssertEqual(room.draft(for: thread)?.text, text)
        XCTAssertEqual(bus.panel, .chat)
        bus.link.selection = "Other"
        XCTAssertNil(room.draft(for: thread))
    }
}
#endif
