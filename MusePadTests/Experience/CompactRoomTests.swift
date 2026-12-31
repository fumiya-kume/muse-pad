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

    @MainActor func testInitialAvatarStatusKeepsClockAndSettingsAndYieldsToRealMedia() {
        let room = makeRoom()
        let bus = room.bus
        bus.link.owner = "new-owner"
        bus.link.status = .ready
        bus.panel = .center
        let size = CGSize(width: 320, height: 694)
        let layout = RoomPaneLayout(size: size, room: room, largeText: true)
        for language in CabinLanguage.allCases {
            let names = LinkAvatarSync.Phase.allCases.map { $0.caption(in: language) }
            XCTAssertEqual(Set(names).count, 3)
            XCTAssertFalse(names.contains(""))
        }
        for status in LinkAvatarSync.Phase.allCases {
            bus.link.avatarSync = LinkAvatarSync(owner: "new-owner", phase: status)
            XCTAssertEqual(CabinAvatarBadge.visible(in: bus), status)
            _ = fitted(CabinAvatarBadge(status: status), room: room, width: 131, height: 131,
                       type: .accessibility5)
            let current = RoomPaneLayout(size: size, room: room, largeText: true)
            XCTAssertTrue(current.showClock)
            XCTAssertEqual(current.settings, .header)
            XCTAssertEqual(current.headerTop, layout.headerTop)
            XCTAssertEqual(current.settingsSize, layout.settingsSize)
            room.present(.settings)
            XCTAssertEqual(room.overlay, .settings)
            room.closeOverlay()
        }
        bus.scene = { _, _, _, _ in AnyView(EmptyView()) }
        bus.customScene = true
        XCTAssertNil(CabinAvatarBadge.visible(in: bus))
        bus.customScene = false
        bus.media.video = true
        XCTAssertNil(CabinAvatarBadge.visible(in: bus))
        bus.media.video = false
        bus.link.avatar = URL.temporaryDirectory.appendingPathComponent("local-still")
        XCTAssertNil(CabinAvatarBadge.visible(in: bus))
        bus.link.avatar = nil
        bus.link.vaultAccess = .locked
        XCTAssertNil(CabinAvatarBadge.visible(in: bus))
        bus.link.vaultAccess = .ready
        bus.link.owner = "different-owner"
        XCTAssertNil(CabinAvatarBadge.visible(in: bus))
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

    @MainActor func testPairingStatusAndConsentActionsFitNarrowFormsAtLargeSizes() {
        let room = makeRoom()
        // The form and the padded 320-point permission card can leave just
        // 220 points for labels. Both have vertically scrolling content.
        for (count, valid) in [(5, false), (48, false), (48, true)] {
            let row = PairingTokenStatus(count: count, valid: valid)
            let regular = fitted(row, room: room, width: 430, height: 150, type: .large)
            for type in [DynamicTypeSize.accessibility1, .accessibility3, .accessibility5] {
                let stacked = fitted(row, room: room, width: 220, height: 580, type: type)
                XCTAssertGreaterThan(stacked.height, regular.height)
            }
        }
        for language in CabinLanguage.allCases {
            let links = PairingTokenLinks(language: language)
            let wide = fitted(links, room: room, width: 650, height: 160, type: .large)
            let narrow = fitted(links, room: room, width: 220, height: 960, type: .accessibility5)
            XCTAssertGreaterThan(narrow.height, wide.height)
            XCTAssertGreaterThanOrEqual(narrow.height, 44 + 8 + 44)

            let label = language.select("Allow this version", "この版だけ許可", "允许此版本", "允許此版本")
            let action = Button(label) {}.buttonStyle(CabinPill(wrap: true))
            _ = fitted(action, room: room, width: 220, height: 580, type: .accessibility5)
            let alternatives = RoomActionPair {
                Button(language.select("Decline", "拒否", "拒绝", "拒絕")) {}
                    .buttonStyle(CabinPill(primary: false, wrap: true))
                Button(language.select("Later", "あとで", "稍后", "稍後")) {}
                    .buttonStyle(.plain).frame(minHeight: 44).padding(.horizontal)
            }
            let pair = fitted(alternatives, room: room, width: 220, height: 580, type: .accessibility5)
            XCTAssertGreaterThanOrEqual(pair.height, 49 + 12 + 44)
        }
    }

    @MainActor func testEachSDKLinkHasOneActivationForTouchAndVoiceOver() {
        for language in CabinLanguage.allCases {
            let links = PairingTokenLinks(language: language)
            let terms = language.select("Review SDK terms", "SDK利用規約を確認", "查看 SDK 条款", "檢視 SDK 條款")
            let token = language.select("Get your personal SDK token", "自分のSDKトークンを取得",
                                        "获取个人 SDK 令牌", "取得個人 SDK 權杖")
            let control = PairingTokenLinks.Control(frame: .zero)
            for (page, name, id, expected) in [
                (links.terms, terms, "setup.sdkTerms", "https://gadgets.muse.ai/sdk-terms"),
                (links.token, token, "setup.getToken", "https://gadgets.muse.ai/settings/sdk-tokens")
            ] {
                // Reconfigure the same view as a layout update would. Capture
                // all requests locally, including any obsolete callbacks.
                var opened = [String]()
                control.configure(page, pointSize: 17, enabled: true) { _ in XCTFail("Outdated link action") }
                control.configure(page, pointSize: 35, enabled: true) { opened.append($0.absoluteString) }
                control.frame = CGRect(origin: .zero, size: control.fitting(width: 220))
                control.layoutIfNeeded()
                XCTAssertTrue(control.isAccessibilityElement)
                XCTAssertTrue(control.accessibilityTraits.contains(.link))
                XCTAssertFalse(control.accessibilityTraits.contains(.button))
                XCTAssertEqual(control.accessibilityLabel, name)
                XCTAssertEqual(control.accessibilityIdentifier, id)
                XCTAssertFalse(control.subviews.contains(where: { $0.isAccessibilityElement }))
                XCTAssertGreaterThanOrEqual(control.bounds.height, 44)
                let point = CGPoint(x: control.bounds.midX, y: control.bounds.midY)
                XCTAssertTrue(control.hitTest(point, with: nil) === control)
                XCTAssertTrue(opened.isEmpty)
                control.sendActions(for: .touchUpInside)
                XCTAssertEqual(opened, [expected])
                XCTAssertTrue(control.accessibilityActivate())
                XCTAssertEqual(opened, [expected, expected])

                control.configure(page, pointSize: 17, enabled: false) { _ in XCTFail("Disabled link") }
                control.sendActions(for: .touchUpInside)
                XCTAssertFalse(control.accessibilityActivate())
                control.configure(page, pointSize: 17, enabled: true) { _ in XCTFail("Retired link") }
                PairingTokenLinks.Page.dismantleUIView(control, coordinator: ())
                control.sendActions(for: .touchUpInside)
                XCTAssertFalse(control.accessibilityActivate())
            }
        }
    }

    @MainActor func testTokenCorrectionKeepsItsOwnActionBelowTheTranslatedErrorAtLargeSizes() {
        let room = makeRoom()
        for language in CabinLanguage.allCases {
            let message = language.select("Check all 48 characters, starting with mgst_.",
                                          "mgst_で始まる48文字すべてを確認してください。",
                                          "请检查以 mgst_ 开头的全部 48 个字符。",
                                          "請檢查以 mgst_ 開頭的全部 48 個字元。")
            let correction = PairingCorrection(message: message) {}
            let regular = fitted(correction, room: room, width: 500, height: 230, type: .large)
            let narrow = fitted(correction, room: room, width: 320, height: 820, type: .accessibility5)
            XCTAssertGreaterThan(regular.height, 44)
            XCTAssertGreaterThan(narrow.height, regular.height)
        }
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

    /// Measure the production row at its minimum width. At the normal
    /// proposed width three flexible buttons fill the same space as four.
    private struct MinimumActionRow: Layout {
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            subviews.first?.sizeThatFits(ProposedViewSize(width: 0, height: proposal.height)) ?? .zero
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        }
    }

    @MainActor func testShortScheduledRightWidgetKeepsAConversationButtonAndTextEntry() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        bus.link.owner = "small-room"
        bus.link.status = .ready
        PhonePriority.apply(PhoneArchive(owner: bus.link.owner), liveProof: false, busy: false, to: bus)
        bus.startCall = { XCTFail("Opening the transcript must not place a call") }
        bus.widgets = [RoomWidget(id: "agenda", name: "agenda", right: true)]
        bus.scheduledWidget = "agenda"
        bus.scheduledWidgetsBySide = [.chat: "agenda"]
        room.sync()
        room.move(to: .center)
        room.swipe(.forward)
        XCTAssertTrue(room.rightWidget)
        for size in [CGSize(width: 320, height: 520), CGSize(width: 694, height: 320)] {
            for type in [DynamicTypeSize.large, .accessibility5] {
                let layout = RoomPaneLayout(size: size, room: room, largeText: type.isAccessibilitySize)
                XCTAssertEqual(layout.settings, .panel)
                let row = WidgetQuickActions(key: room.chosen)
                let width = layout.paneSize.width - 42
                _ = fitted(row, room: room, width: width, height: 84, type: type)
                let measure = MinimumActionRow()
                let controls = fitted(measure { row }, room: room, width: width, height: 84, type: type)
                XCTAssertGreaterThanOrEqual(controls.width, 4 * 44 + 3 * 4)
            }
        }
        let open = try XCTUnwrap(RoomCardPosition(room).conversationAction(in: room))
        open()
        XCTAssertEqual(bus.panel, .chat)
        XCTAssertFalse(room.rightWidget)
        XCTAssertNil(bus.selectedWidget)
        XCTAssertEqual(bus.scheduledWidget, "agenda")
        XCTAssertFalse(bus.media.inCall)
        let thread = try XCTUnwrap(room.draftDestination)
        room.editDraft("ひとこと", for: thread)
        XCTAssertEqual(room.draft(for: thread)?.text, "ひとこと")
        XCTAssertNil(RoomCardPosition(room).conversationAction(in: room))
    }

    @MainActor func testStaleConversationButtonCannotDismissAReplacementRightWidget() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        bus.link.owner = "small-room"
        bus.link.status = .ready
        bus.widgets = [RoomWidget(id: "agenda", name: "agenda", right: true)]
        XCTAssertTrue(bus.showWidget("agenda", 10))
        let old = try XCTUnwrap(RoomCardPosition(room).conversationAction(in: room))
        XCTAssertTrue(bus.showWidget("agenda", 30))
        let end = try XCTUnwrap(room.temporaryDeadline)
        old()
        XCTAssertTrue(room.rightWidget)
        XCTAssertEqual(room.temporaryDeadline, end)
        let current = try XCTUnwrap(RoomCardPosition(room).conversationAction(in: room))
        room.present(.settings)
        current()
        room.closeOverlay()
        current()
        XCTAssertTrue(room.rightWidget)
        XCTAssertEqual(room.temporaryDeadline, end)
        let beforeLoss = try XCTUnwrap(RoomCardPosition(room).conversationAction(in: room))
        bus.link.vaultAccess = .locked
        beforeLoss()
        XCTAssertNil(RoomCardPosition(room).conversationAction(in: room))
        XCTAssertEqual(room.temporaryDeadline, end)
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

    @MainActor func testTourStartsTodayWithOneTapAndStaysVisibleUntilSampleOrDismissal() throws {
        try withLiveRoom { room in
            let bus = room.bus
            room.sync()
            let tap = try XCTUnwrap(room.tourButtonAction)
            tap()
            bus.scheduledWidget = "right"
            let afterTap = Date.now.addingTimeInterval(4)
            room.scheduleChanged(at: afterTap)
            room.reconcileDeck()
            room.restoreDisplay(at: afterTap)
            room.sync()
            XCTAssertEqual(room.tour, .widgets)
            XCTAssertEqual(bus.panel, .widgets)
            XCTAssertEqual(room.chosen, NativeCard.today)
            XCTAssertEqual(bus.selectedWidget, NativeCard.today)
            XCTAssertNil(room.tourButtonAction)
            room.sample()
            XCTAssertEqual(room.tour, .sample)
            XCTAssertEqual(bus.panel, .chat)
            XCTAssertNil(bus.selectedWidget)
            XCTAssertTrue(bus.lines.isEmpty)
            XCTAssertFalse(bus.media.capturing)
            room.move(to: .center)
            tap()
            room.sample()
            XCTAssertEqual(bus.panel, .center)
            XCTAssertEqual(room.tour, .off)
            XCTAssertNotNil(room.tourButtonAction)
        }
    }

    @MainActor func testSampleBackRestoresEachWidgetWhileFinishAndDirectCloseReturnHome() throws {
        try withLiveRoom { room in
            let bus = room.bus
            bus.memo = "波の音"
            bus.scheduledWidgetsBySide = [.chat: "right"]
            room.startTour()
            for card in [NativeCard.today, NativeCard.timer, NativeCard.memo] {
                room.open(card)
                let before = CardIndicator.entries(room)
                room.sampleButtonAction()
                XCTAssertEqual(room.tour, .sample)
                XCTAssertEqual(bus.panel, .chat)
                XCTAssertNil(bus.selectedWidget)
                let source = try XCTUnwrap(room.sampleBackWidget)
                XCTAssertEqual(source, card)
                let back = room.sampleExitAction(backTo: source)
                let finish = room.sampleExitAction()
                let choice = room.sampleChoiceAction(0)
                choice()
                XCTAssertEqual(room.sampleAnswer, 0)
                back()
                XCTAssertEqual(room.tour, .widgets)
                XCTAssertEqual(bus.panel, .widgets)
                XCTAssertEqual(bus.selectedWidget, card)
                XCTAssertEqual(CardIndicator.entries(room), before)
                XCTAssertNil(room.sampleAnswer)
                XCTAssertNil(room.sampleBackWidget)

                room.sampleButtonAction()
                back()
                finish()
                choice()
                XCTAssertEqual(room.tour, .sample)
                XCTAssertNil(room.sampleAnswer)
                let current = room.sampleExitAction(backTo: room.sampleBackWidget)
                current()
                XCTAssertEqual(bus.selectedWidget, card)
            }
            room.sampleButtonAction()
            let finish = room.sampleExitAction()
            finish()
            XCTAssertEqual(bus.panel, .center)
            XCTAssertEqual(room.tour, .off)
            bus.scheduledWidgetsBySide = [:]
            room.move(to: .chat)
            room.sampleButtonAction()
            XCTAssertEqual(room.tour, .sample)
            XCTAssertNil(room.sampleBackWidget)
            let close = room.sampleExitAction(backTo: room.sampleBackWidget)
            close()
            XCTAssertEqual(bus.panel, .center)
            XCTAssertEqual(bus.memo, "波の音")
            XCTAssertTrue(bus.lines.isEmpty)
            XCTAssertFalse(bus.media.capturing)
        }
    }

    @MainActor func testSampleNavigationRejectsAStaleTapAfterRestSettingsCallOrLock() throws {
        try withLiveRoom { room in
            let bus = room.bus
            room.sync()
            room.startTour()
            let first = room.sampleButtonAction
            room.open(NativeCard.timer)
            first()
            XCTAssertEqual(bus.selectedWidget, NativeCard.timer)
            room.sampleButtonAction()
            let beforeRest = room.sampleExitAction(backTo: room.sampleBackWidget)
            room.sleep(manual: true)
            beforeRest()
            XCTAssertEqual(room.resting, .manual)
            room.wake()
            beforeRest()
            XCTAssertEqual(room.tour, .sample)
            let beforeSheet = room.sampleExitAction(backTo: room.sampleBackWidget)
            room.present(.settings)
            beforeSheet()
            room.closeOverlay()
            beforeSheet()
            XCTAssertEqual(room.tour, .sample)
            let beforeCall = room.sampleExitAction(backTo: room.sampleBackWidget)
            bus.phoneBusy = true
            beforeCall()
            XCTAssertEqual(room.tour, .sample)
            room.sync()
            bus.phoneBusy = false
            room.sync()
            beforeCall()
            XCTAssertEqual(room.tour, .off)
            XCTAssertNil(room.sampleBackWidget)
            room.move(to: .center)
            room.startTour()
            room.sampleButtonAction()
            let beforeLock = room.sampleExitAction(backTo: room.sampleBackWidget)
            bus.link.vaultAccess = .locked
            beforeLock()
            XCTAssertEqual(bus.panel, .chat)
            room.sync()
            beforeLock()
            XCTAssertEqual(bus.panel, .center)
            XCTAssertNil(room.sampleBackWidget)
        }
    }

    @MainActor func testPanelPositionsHaveDistinctLocalizedNamesAndBackFitsTheCloseSlot() {
        for language in CabinLanguage.allCases {
            let ordinary = RoomPanel.allCases.map { $0.positionLabel(sample: false, in: language) }
            let sample = RoomPanel.chat.positionLabel(sample: true, in: language)
            XCTAssertEqual(Set(ordinary + [sample]).count, 4)
            XCTAssertNotEqual(sample, language.select("Sample chat", "サンプル会話", "示例对话", "範例對話"))
        }
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        room.startTour()
        room.sampleButtonAction()
        let controls = RoomPanelActions(showSettings: true, closeID: "chat.close", backToWidgets: true,
                                        close: room.sampleExitAction(backTo: room.sampleBackWidget))
        let size = fitted(controls, room: room, width: 240, height: 44, type: .accessibility5)
        XCTAssertEqual(size.width, 98, accuracy: 0.5)
    }

    @MainActor func testExampleAnswersStayOutsideMessagesMicrophoneAndSavedContent() throws {
        try withLiveRoom { room in
            let bus = room.bus
            let original = [RoomLine(id: "original", speaker: .owner, text: "青い本")]
            bus.lines = original
            bus.sendText = { _ in XCTFail("A local example must never send a message") }
            bus.startCall = { XCTFail("A local example must never start a call") }
            bus.saveMemo = { _ in XCTFail("A local example must never save content") }
            room.startTour()
            room.sample()
            room.chooseSample(0)
            XCTAssertEqual(room.sampleAnswer, 0)
            room.chooseSample(nil)
            room.chooseSample(1)
            XCTAssertEqual(room.sampleAnswer, 1)
            room.move(to: .center)
            room.chooseSample(0)
            XCTAssertEqual(room.tour, .off)
            XCTAssertNil(room.sampleAnswer)
            room.move(to: .chat)
            XCTAssertEqual(room.tour, .off)
            XCTAssertEqual(bus.lines, original)
            XCTAssertFalse(bus.link.sending)
            XCTAssertFalse(bus.media.capturing)
            XCTAssertFalse(bus.media.noteRecording)
            XCTAssertFalse(bus.media.inCall)
            room.sample()
            XCTAssertEqual(room.tour, .sample)
            XCTAssertNil(room.sampleAnswer)
            bus.phoneBusy = true
            room.chooseSample(1)
            XCTAssertNil(room.sampleAnswer)
        }
    }

    @MainActor func testHiddenCallBlocksTourUntilAFreshTapAfterHangup() throws {
        try withLiveRoom { room in
            let bus = room.bus
            let archive = PhoneArchive(owner: nil)
            var observed = ObservedCalls()
            var event = PhoneObservation(id: UUID(), outgoing: false, connected: true, held: false, ended: false)
            let delayedTap = try XCTUnwrap(room.tourButtonAction)
            XCTAssertTrue(observed.receive(event, now: .now))
            PhonePriority.apply(archive, liveProof: false, busy: observed.busy, to: bus)
            // The busy flag can arrive before SwiftUI presents the phone card.
            delayedTap()
            XCTAssertEqual(room.tour, .off)
            XCTAssertEqual(bus.panel, .center)
            bus.phoneCardVisible = observed.card != nil
            room.sync()
            XCTAssertTrue(room.rightOccupied)
            observed.dismiss(event.id)
            bus.phoneCardVisible = observed.card != nil
            room.sync()
            room.finishedActivity(deferred: false)
            XCTAssertTrue(bus.phoneBusy)
            XCTAssertFalse(room.rightOccupied)
            XCTAssertNil(room.tourButtonAction)
            _ = fitted(RoomWelcomeActions(), room: room, width: 320, height: 315, type: .accessibility5)
            room.startTour()
            XCTAssertEqual(bus.panel, .center)
            XCTAssertNil(bus.selectedWidget)
            XCTAssertEqual(room.tour, .off)
            room.move(to: .widgets)
            XCTAssertEqual(room.tour, .off)
            room.move(to: .chat)
            room.sample()
            XCTAssertEqual(room.tour, .off)
            XCTAssertNotNil(room.toast)
            room.move(to: .center)

            event.ended = true
            XCTAssertTrue(observed.receive(event, now: .now))
            PhonePriority.apply(archive, liveProof: false, busy: observed.busy, to: bus)
            room.sync()
            XCTAssertFalse(bus.phoneBusy)
            XCTAssertEqual(bus.panel, .center)
            XCTAssertEqual(room.tour, .off)
            delayedTap()
            XCTAssertEqual(bus.panel, .center)
            XCTAssertEqual(room.tour, .off)
            let freshTap = try XCTUnwrap(room.tourButtonAction)
            freshTap()
            XCTAssertEqual(bus.panel, .widgets)
            XCTAssertEqual(room.tour, .widgets)
            XCTAssertEqual(bus.selectedWidget, NativeCard.today)
        }
    }

    @MainActor func testCallWithoutCardRetiresInvitationEvenWhenCenterNeverMoves() throws {
        try withLiveRoom { room in
            let bus = room.bus
            let delayedTap = try XCTUnwrap(room.tourButtonAction)
            bus.phoneBusy = true
            room.sync()
            XCTAssertFalse(bus.phoneCardVisible)
            XCTAssertEqual(bus.panel, .center)
            XCTAssertNil(room.tourButtonAction)
            bus.phoneBusy = false
            room.sync()
            delayedTap()
            XCTAssertEqual(bus.panel, .center)
            XCTAssertEqual(room.tour, .off)
            let freshTap = try XCTUnwrap(room.tourButtonAction)
            freshTap()
            XCTAssertEqual(room.tour, .widgets)

            bus.phoneBusy = true
            room.sync()
            room.sample()
            bus.phoneBusy = false
            room.sync()
            XCTAssertEqual(room.tour, .off)
            XCTAssertNil(room.sampleAnswer)
        }
    }

    @MainActor func testTourDeclinesStaleOrObscuredActionsWithoutLeavingSampleModeArmed() throws {
        try withLiveRoom { room in
            let bus = room.bus
            let tap = try XCTUnwrap(room.tourButtonAction)
            room.foreground = false
            tap()
            room.foreground = true
            bus.browserVisible = true
            tap()
            bus.browserVisible = false
            bus.phonePromptVisible = true
            tap()
            bus.phonePromptVisible = false
            bus.media.invitation = "Example"
            tap()
            bus.media.invitation = nil
            room.resting = .manual
            tap()
            room.resting = .awake
            bus.link.vaultAccess = .locked
            tap()
            bus.link.vaultAccess = .ready
            bus.link.owner = "example"
            bus.link.status = .ready
            tap()
            bus.link.owner = nil
            bus.link.status = .unpaired
            room.overlay = .setup
            room.startTour()
            room.overlay = nil
            tap()
            XCTAssertEqual(room.tour, .off)
            XCTAssertEqual(bus.panel, .center)
            XCTAssertNil(bus.selectedWidget)
            XCTAssertNil(room.secondary)
            XCTAssertNotNil(room.tourButtonAction)
        }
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
                            if music {
                                XCTAssertTrue(live.docked)
                                XCTAssertGreaterThanOrEqual(live.top - top - layout.paneSize.height, 7.99)
                                XCTAssertLessThanOrEqual(live.top + live.height, size.height - 53)
                            } else {
                                XCTAssertFalse(live.docked)
                                XCTAssertGreaterThanOrEqual(top - live.top - live.height, 7.99)
                            }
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

    @MainActor func testInCallCardsKeepCaptionAndEndControlSpaceAcrossRotation() throws {
        try withLiveRoom { room in
            let bus = room.bus
            bus.link.owner = "owner"
            bus.link.status = .ready
            bus.media.phase = .speak
            bus.panel = .chat
            let sizes = [CGSize(width: 320, height: 320), CGSize(width: 320, height: 694),
                         CGSize(width: 694, height: 320), CGSize(width: 1024, height: 768),
                         CGSize(width: 768, height: 1024)]
            for video in [false, true] {
                bus.media.video = video
                for item in ["right", NativeCard.player] {
                    XCTAssertTrue(bus.showWidget(item, 30))
                    let deadline = room.temporaryDeadline
                    for size in sizes {
                        let layout = RoomPaneLayout(size: size, room: room, largeText: true)
                        let card = try XCTUnwrap(layout.secondaryFrame)
                        XCTAssertGreaterThanOrEqual(card.minX, 0)
                        XCTAssertGreaterThanOrEqual(card.minY, 0)
                        XCTAssertLessThanOrEqual(card.maxX, size.width)
                        XCTAssertLessThanOrEqual(card.maxY, size.height)
                        let chat = CGRect(x: size.width - layout.inset - layout.paneSize.width,
                                          y: size.height - layout.bottom - layout.paneSize.height,
                                          width: layout.paneSize.width, height: layout.paneSize.height)
                        XCTAssertFalse(card.intersects(chat))
                        XCTAssertGreaterThanOrEqual(chat.height, 191)
                        XCTAssertFalse(layout.showClock)
                        if layout.sideBySide {
                            XCTAssertEqual(card.maxY, chat.maxY, accuracy: 0.5)
                            if item == "right" { XCTAssertGreaterThanOrEqual(card.height, chat.height - 1) }
                        }
                        XCTAssertEqual(room.temporaryDeadline, deadline)
                    }
                    room.closeCard()
                    XCTAssertTrue(bus.media.inCall)
                    XCTAssertNil(room.secondary)
                }
            }
        }
    }

    @MainActor func testNotesAndLocalMessagesAvoidSettingsUpdateCloseAndReconnectAtEveryWidth() throws {
        try withLiveRoom { room in
            let bus = room.bus
            bus.link.owner = "fixture"
            bus.link.status = .ready
            bus.passcodeSet = false
            bus.phoneNoticeIDs = [UUID(), UUID()]
            room.toast = "Saved"
            let sizes = [CGSize(width: 320, height: 320), CGSize(width: 320, height: 1024),
                         CGSize(width: 579, height: 750), CGSize(width: 580, height: 750),
                         CGSize(width: 694, height: 320), CGSize(width: 1024, height: 320),
                         CGSize(width: 1024, height: 768), CGSize(width: 768, height: 1024)]
            for outage in [false, true] {
                bus.link.status = outage ? .offline : .ready
                bus.link.unavailableSince = outage ? Date.now.addingTimeInterval(-180) : nil
                for panel in [RoomPanel.widgets, .chat, .center] {
                    room.move(to: panel, preferScheduled: false)
                    for size in sizes {
                        for large in [false, true] {
                            for bold in [false, true] {
                                let pane = RoomPaneLayout(size: size, room: room, largeText: large)
                                let notes = RoomNoticeLayout(size: size, room: room, largeText: large, bold: bold)
                                let phone = try XCTUnwrap(notes.banners)
                                let local = try XCTUnwrap(notes.toast)
                                let tag = "\(panel) \(size) bold=\(bold) large=\(large) offline=\(outage)"
                                XCTAssertFalse(phone.intersects(local), tag)
                                var reserved = [CGRect]()
                                if pane.settings == .header {
                                    reserved.append(CGRect(x: 0, y: pane.headerTop, width: size.width,
                                                           height: pane.settingsSize))
                                }
                                if panel != .center {
                                    let x = panel == .widgets ? pane.inset : size.width - pane.inset - pane.paneSize.width
                                    let y = size.height - pane.bottom - pane.paneSize.height
                                    // Includes inline update, settings, and independent close.
                                    reserved.append(CGRect(x: x, y: y, width: pane.paneSize.width, height: 76))
                                }
                                if let top = pane.attentionTop {
                                    reserved.append(CGRect(x: 0, y: top, width: size.width, height: 44))
                                }
                                for frame in [phone, local] {
                                    XCTAssertGreaterThanOrEqual(frame.height, 44, tag)
                                    XCTAssertGreaterThanOrEqual(frame.width, 88, tag)
                                    XCTAssertTrue(CGRect(origin: .zero, size: size).contains(frame), tag)
                                    XCTAssertFalse(reserved.contains(where: { $0.intersects(frame) }), tag)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @MainActor func testBothRestModesHideClockAndCardsWhileKeepingTheSleepingSceneAndSelection() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        bus.link.owner = "rest-display"
        bus.link.status = .ready
        PhonePriority.apply(PhoneArchive(owner: bus.link.owner), liveProof: false, busy: false, to: bus)
        bus.media.wakeEnabled = true
        bus.startCall = { XCTFail("Waking the screen must not place a call") }
        // Keep the sleeping art identical across panels so a visible clock,
        // memo or control would change the rendered image.
        bus.customScene = true
        bus.scene = { _, _, _, _ in AnyView(Color.indigo) }
        room.sync()
        @MainActor func picture() throws -> Data {
            let view = RoomSurface().environmentObject(room).environmentObject(bus)
                .frame(width: 768, height: 1024)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 0.25
            return try XCTUnwrap(renderer.uiImage?.pngData())
        }
        let awake = try picture()
        room.sleep(manual: true)
        let asleep = try picture()
        XCTAssertNotEqual(awake, asleep)
        XCTAssertEqual(bus.conditions.phase, .sleep)
        XCTAssertFalse(bus.conditions.permitsConversation(existing: false))
        room.wake()
        XCTAssertEqual(bus.panel, .center)
        bus.memo = "予定のメモ"
        room.open(NativeCard.memo)
        room.sleep(manual: false)
        room.now = room.now.addingTimeInterval(5400)
        XCTAssertEqual(try picture(), asleep)
        XCTAssertTrue(bus.conditions.autoRest)
        XCTAssertTrue(bus.conditions.permitsConversation(existing: false))
        room.wake()
        XCTAssertEqual(bus.selectedWidget, NativeCard.memo)
        XCTAssertNotEqual(try picture(), asleep)
        room.present(.settings)
        room.sleep(manual: true)
        XCTAssertNil(room.overlay)
        XCTAssertEqual(try picture(), asleep)
        bus.scene = { _, _, _, _ in AnyView(Color.orange) }
        let otherArt = try picture()
        XCTAssertNotEqual(otherArt, asleep)
        bus.phoneCard = { AnyView(Color.green) }
        bus.phoneCardVisible = true
        room.sync()
        XCTAssertTrue(bus.conditions.manualRest)
        XCTAssertFalse(room.restingCoverVisible)
        XCTAssertNotEqual(try picture(), otherArt)
        XCTAssertFalse(bus.conditions.permitsConversation(existing: false))
    }

    @MainActor func testRestAndFirstWakePreserveDraftWithoutSendingOrStartingVoice() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        bus.link.owner = "rest-display"
        bus.link.status = .ready
        PhonePriority.apply(PhoneArchive(owner: bus.link.owner), liveProof: false, busy: false, to: bus)
        bus.startCall = { XCTFail("The wake action must not place a call") }
        bus.sendText = { _ in XCTFail("Waking must not send an unfinished draft") }
        room.sync()
        room.move(to: .chat)
        let destination = try XCTUnwrap(room.draftDestination)
        room.editDraft("まだ送らない文章", for: destination)
        for manual in [true, false] {
            room.sleep(manual: manual)
            XCTAssertTrue(room.restingCoverVisible)
            room.wake()
            XCTAssertEqual(bus.panel, .chat)
            XCTAssertEqual(room.draft(for: destination)?.text, "まだ送らない文章")
            XCTAssertFalse(bus.link.sending)
            XCTAssertFalse(bus.media.inCall)
        }
    }

    @MainActor func testManualRestShowsOnlyPermittedPhoneCardsAndReservesWakeSpaceAcrossRotation() throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        bus.link.owner = "fixture"
        bus.link.status = .ready
        bus.media.wakeEnabled = true
        room.sleep(manual: true)
        room.toast = "Private room status"
        let first = UUID(), second = UUID()
        let sizes = [CGSize(width: 320, height: 320), CGSize(width: 320, height: 694),
                     CGSize(width: 694, height: 320), CGSize(width: 1024, height: 768)]
        for ids in [[first], [first, second], [second], [second]] {
            bus.phoneNoticeIDs = ids
            room.sync()
            for size in sizes {
                let layout = RoomNoticeLayout(size: size, room: room, largeText: true, bold: true)
                let notes = try XCTUnwrap(layout.banners)
                XCTAssertTrue(CGRect(origin: .zero, size: size).contains(notes))
                XCTAssertGreaterThanOrEqual(notes.width, 120)
                XCTAssertGreaterThanOrEqual(notes.height, 44)
                XCTAssertLessThanOrEqual(notes.maxY, size.height - 200)
                XCTAssertNil(layout.toast)
            }
            XCTAssertTrue(room.restingCoverVisible)
            XCTAssertTrue(bus.conditions.manualRest)
            XCTAssertFalse(bus.conditions.permitsConversation(existing: false))
            XCTAssertNil(room.interruptionInput)
        }
        @MainActor func visible(_ room: RoomController) -> Bool {
            RoomNoticeLayout(size: CGSize(width: 320, height: 320), room: room,
                             largeText: true, bold: true).banners != nil
        }
        bus.phoneCardVisible = true
        XCTAssertFalse(visible(room))
        bus.phoneCardVisible = false
        bus.phonePromptVisible = true
        XCTAssertFalse(visible(room))
        bus.phonePromptVisible = false
        bus.link.vaultAccess = .locked
        XCTAssertFalse(visible(room))
        bus.link.vaultAccess = .ready
        XCTAssertTrue(visible(room))
        bus.phoneNoticeIDs = []
        room.sync()
        XCTAssertFalse(visible(room))
        XCTAssertEqual(room.resting, .manual)
        room.wake()
        XCTAssertEqual(room.resting, .awake)
    }

    @MainActor func testMountedNoticesFitBoldTextAndActionsStayIndependentWithoutPhoneServices() async throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        bus.link.owner = "fixture"
        bus.link.status = .ready
        room.move(to: .widgets)
        let build = PublishedBuild(version: try XCTUnwrap(CabinVersion("2")), date: "2025-03-01", changes: [])
        let releases = RoomReleases(current: "1", load: { [build] })
        releases.install(in: bus)
        room.sync()
        await releases.lookup()
        let card = PhoneNotice(id: UUID(), time: Date(), title: "Example",
                               message: String(repeating: "確認用メッセージ ", count: 20), bundleID: "fixture")
        let next = PhoneNotice(id: UUID(), time: Date(), title: "Next", message: "Hello", bundleID: "fixture")
        var stack = PhoneBannerStack()
        stack.show(card, now: next.time)
        stack.show(next, now: next.time)
        bus.phoneNoticeIDs = stack.cards.map(\.id)
        let dismiss: (UUID) -> Void = { [weak bus] id in
            stack.remove(id)
            bus?.phoneNoticeIDs = stack.cards.map(\.id)
        }
        bus.phoneOverlay = { AnyView(PhoneNoticeCards(cards: stack.cards, dismiss: dismiss)) }
        room.toast = "Check the connection before opening the room again."
        let first = try XCTUnwrap(room.toast)
        let badge = try XCTUnwrap(RoomStandbyAction.visible(in: room, releases: releases))
        XCTAssertEqual(badge, .updates)
        let view = ZStack {
            RoomSurface()
            RoomNoticeLayer()
        }
        .environmentObject(room).environmentObject(bus)
        .environment(\.dynamicTypeSize, .accessibility5)
        let host = UIHostingController(rootView: view)
        host.safeAreaRegions = []
        host.traitOverrides.legibilityWeight = .bold
        for size in [CGSize(width: 320, height: 1024), CGSize(width: 1024, height: 320),
                     CGSize(width: 694, height: 320), CGSize(width: 1024, height: 768)] {
            host.view.frame = CGRect(origin: .zero, size: size)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            let fitted = host.sizeThatFits(in: size)
            XCTAssertGreaterThan(fitted.width, 0)
            XCTAssertGreaterThan(fitted.height, 0)
            XCTAssertLessThanOrEqual(fitted.width, size.width + 1)
            XCTAssertLessThanOrEqual(fitted.height, size.height + 1)
        }

        // Run the actual actions while both notifications are mounted.
        dismiss(card.id)
        XCTAssertEqual(bus.phoneNoticeIDs, [next.id])
        XCTAssertEqual(room.toast, first)
        room.present(.settings)
        XCTAssertEqual(room.overlay, .settings)
        room.closeOverlay()
        var retries = 0
        bus.reconnect = { retries += 1 }
        bus.link.status = .offline
        bus.link.unavailableSince = Date.now.addingTimeInterval(-180)
        let problem = try XCTUnwrap(room.attention)
        badge.perform(in: room, releases: releases)
        XCTAssertNil(room.overlay)
        room.performAttention(problem)
        XCTAssertEqual(retries, 1)
        let followup = try XCTUnwrap(room.toast)
        XCTAssertNotEqual(followup, first)
        RoomNoticeLayer.dismiss(first, in: room)
        XCTAssertEqual(room.toast, followup)
        bus.phoneCardVisible = true
        let ringing = RoomNoticeLayout(size: CGSize(width: 320, height: 320), room: room, largeText: true, bold: true)
        XCTAssertNil(ringing.banners)
        XCTAssertNil(ringing.toast)
        RoomNoticeLayer.dismiss(followup, in: room)
        XCTAssertEqual(room.toast, followup)
        room.performAttention(problem)
        XCTAssertEqual(retries, 1)
        bus.phoneCardVisible = false
        bus.link.status = .ready
        bus.link.unavailableSince = nil
        room.performAttention(problem)
        XCTAssertEqual(retries, 1)
        RoomNoticeLayer.dismiss(followup, in: room)
        XCTAssertNil(room.toast)
        dismiss(next.id)
        XCTAssertTrue(bus.phoneNoticeIDs.isEmpty)
        let live = try XCTUnwrap(RoomStandbyAction.visible(in: room, releases: releases))
        live.perform(in: room, releases: releases)
        XCTAssertEqual(room.overlay, .updates)
    }

    @MainActor func testStandbyActionStaysBoundToTrackOrVerifiedUpdateAndYieldsToPriorityAlerts() async throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        let release = PublishedBuild(version: try XCTUnwrap(CabinVersion("1.5")), date: "2025-02-01", changes: [])
        let store = RoomReleases(current: "1.2", load: { [release] })
        store.install(in: bus)
        bus.update(RoomConditions(foreground: true))
        await store.lookup()
        XCTAssertEqual(store.state, .newer)
        XCTAssertNil(room.overlay)
        for panel in [RoomPanel.widgets, .chat, .center] {
            room.move(to: panel)
            XCTAssertEqual(RoomStandbyAction.visible(in: room, releases: store), .updates)
        }
        bus.player = { AnyView(Color.clear) }
        bus.media.playerTitle = "Morning"
        bus.media.playing = true
        let song = try XCTUnwrap(RoomStandbyAction.visible(in: room, releases: store))
        XCTAssertEqual(song, .track("Morning"))
        RoomStandbyAction.updates.perform(in: room, releases: store)
        XCTAssertNil(room.overlay)
        bus.phoneCardVisible = true
        XCTAssertNil(RoomStandbyAction.visible(in: room, releases: store))
        song.perform(in: room, releases: store)
        XCTAssertNil(room.temporary)
        bus.phoneCardVisible = false
        bus.media.wakeUnavailable = true
        XCTAssertNil(RoomStandbyAction.visible(in: room, releases: store))
        bus.media.wakeUnavailable = false
        song.perform(in: room, releases: store)
        XCTAssertEqual(bus.selectedWidget, NativeCard.player)
        room.closeCard()
        bus.media.playing = false
        song.perform(in: room, releases: store)
        XCTAssertNil(room.temporary)
        bus.passcodeSet = true
        let update = try XCTUnwrap(RoomStandbyAction.visible(in: room, releases: store))
        XCTAssertEqual(update, .updates)
        update.perform(in: room, releases: store)
        XCTAssertEqual(room.overlay, .unlock)
        XCTAssertEqual(room.expectedOverlay, .updates)
        let unlock = try XCTUnwrap(room.unlockTarget)
        XCTAssertTrue(room.acceptUnlock(unlock))
        XCTAssertEqual(room.destination(for: .unlock), .updates)
    }

    @MainActor func testIdenticalStandbyLabelsCannotReuseThePreviousSheetOrOwnerTap() async throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        bus.link.owner = "first"
        bus.link.status = .ready
        let release = PublishedBuild(version: try XCTUnwrap(CabinVersion("2")), date: "2025-03-01", changes: [])
        let store = RoomReleases(current: "1", load: { [release] })
        store.install(in: bus)
        room.sync()
        await store.lookup()
        let update = try XCTUnwrap(RoomStandbyAction.visible(in: room, releases: store))
        XCTAssertEqual(update, .updates)
        let previous = update.tap(in: room, releases: store)
        room.present(.settings)
        room.closeOverlay()
        previous()
        XCTAssertNil(room.overlay)
        update.tap(in: room, releases: store)()
        XCTAssertEqual(room.overlay, .updates)
        room.closeOverlay()

        bus.player = { AnyView(Color.clear) }
        bus.media.playerTitle = "Morning"
        bus.media.playing = true
        let track = try XCTUnwrap(RoomStandbyAction.visible(in: room, releases: store))
        XCTAssertEqual(track, .track("Morning"))
        let old = track.tap(in: room, releases: store)
        bus.link.owner = "second"
        room.sync()
        old()
        XCTAssertNil(bus.selectedWidget)
        track.tap(in: room, releases: store)()
        XCTAssertEqual(bus.selectedWidget, NativeCard.player)
        room.closeCard()
    }

    @MainActor func testReleaseBadgeCannotCancelAudioOrPreparationBeforeOwnerUnlock() async throws {
        let room = makeRoom()
        defer { room.phaseChanged(.background, protectedData: true) }
        let bus = room.bus
        let release = PublishedBuild(version: try XCTUnwrap(CabinVersion("2")), date: "2025-03-01", changes: [])
        let store = RoomReleases(current: "1", load: { [release] })
        store.install(in: bus)
        bus.link.owner = "owner"
        bus.link.status = .ready
        bus.panel = .chat
        bus.passcodeSet = true
        room.sync()
        await store.lookup()
        let badge = try XCTUnwrap(RoomStandbyAction.visible(in: room, releases: store))
        XCTAssertEqual(badge, .updates)
        let session = room.accessSession
        var endings = 0
        bus.endCall = { endings += 1 }

        func rejectTransition() {
            XCTAssertNil(RoomStandbyAction.visible(in: room, releases: store))
            badge.perform(in: room, releases: store)
            room.present(.updates)
            XCTAssertNil(room.overlay)
            XCTAssertEqual(room.accessSession, session)
            XCTAssertFalse(bus.conditions.modal)
            XCTAssertEqual(endings, 0)
        }

        // The SwiftUI snapshot can still be from the previous idle frame.
        bus.media.announcement = true
        bus.media.phase = .speak
        rejectTransition()
        XCTAssertTrue(bus.media.announcement)
        bus.media.phase = .idle
        bus.media.announcement = false
        bus.media.noteRecording = true
        rejectTransition()
        XCTAssertTrue(bus.media.noteRecording)
        bus.media.noteRecording = false
        bus.media.capturing = true
        rejectTransition()
        bus.media.capturing = false
        let request = try XCTUnwrap(RoomCallRequest(room))
        room.preparingConversation = request
        rejectTransition()
        XCTAssertEqual(room.preparingConversation?.id, request.id)
        room.cancelPreparedConversation()
        bus.link.closingCall = true
        rejectTransition()
        bus.link.closingCall = false
        bus.link.sending = true
        rejectTransition()
        bus.link.sending = false
        bus.trainingVisible = true
        rejectTransition()
        bus.trainingVisible = false
        room.sync()
        XCTAssertNil(room.overlay)
        let restored = try XCTUnwrap(RoomStandbyAction.visible(in: room, releases: store))
        restored.perform(in: room, releases: store)
        XCTAssertEqual(room.overlay, .unlock)
        XCTAssertEqual(room.destination(for: .unlock), .unlock)
        XCTAssertTrue(room.acceptUnlock(try XCTUnwrap(room.unlockTarget)))
        XCTAssertEqual(room.destination(for: .unlock), .updates)
        XCTAssertEqual(endings, 0)
    }

    func testTranscriptCoastingAndIndirectMovementHoldTheReadingPositionThroughNewCaptions() {
        let full = CGSize(width: 320, height: 200)
        let reading = CGSize(width: 320, height: 150)
        for afterLift in [false, true] {
            for growsDuringScroll in [false, true] {
                var position = TranscriptPosition()
                XCTAssertFalse(position.measure(CGRect(x: 0, y: -400, width: 320, height: 600), in: full))
                XCTAssertTrue(position.shouldScroll)
                if afterLift {
                    // No geometry change before lifting. The first displacement
                    // arrives during deceleration. Indirect input skips this gesture.
                    position.drag(true)
                    XCTAssertFalse(position.drag(false))
                }
                let firstHeight: CGFloat = growsDuringScroll ? 640 : 600
                XCTAssertFalse(position.measure(CGRect(x: 0, y: -360, width: 320, height: firstHeight), in: full))
                XCTAssertFalse(position.following)
                // Showing Latest shrinks the viewport, then another caption arrives.
                XCTAssertFalse(position.measure(CGRect(x: 0, y: -360, width: 320, height: firstHeight), in: reading))
                XCTAssertFalse(position.measure(CGRect(x: 0, y: -360, width: 320, height: 680), in: reading))
                XCTAssertFalse(position.shouldScroll)
                XCTAssertFalse(position.measure(CGRect(x: 0, y: -528, width: 320, height: 680), in: reading))
                XCTAssertFalse(position.following)
                XCTAssertFalse(position.measure(CGRect(x: 0, y: -530, width: 320, height: 680), in: reading))
                XCTAssertTrue(position.following)
                XCTAssertTrue(position.shouldScroll)
            }
        }
    }

    func testTranscriptGrowthAndRotationFollowOnlyAtTheEnd() {
        var position = TranscriptPosition()
        let portrait = CGSize(width: 320, height: 200)
        let landscape = CGSize(width: 568, height: 130)
        XCTAssertTrue(position.measure(CGRect(x: 0, y: 0, width: 320, height: 600), in: portrait))
        XCTAssertFalse(position.measure(CGRect(x: 0, y: -400, width: 320, height: 600), in: portrait))
        XCTAssertTrue(position.measure(CGRect(x: 0, y: -400, width: 320, height: 660), in: portrait))
        XCTAssertFalse(position.measure(CGRect(x: 0, y: -460, width: 320, height: 660), in: portrait))
        // Rewrapping the text can move the top toward the viewport during rotation.
        // The content can also lay out at its new width before the viewport settles.
        XCTAssertTrue(position.measure(CGRect(x: 0, y: -200, width: 568, height: 410), in: portrait))
        XCTAssertTrue(position.measure(CGRect(x: 0, y: -200, width: 568, height: 410), in: landscape))
        XCTAssertTrue(position.following)
        XCTAssertFalse(position.measure(CGRect(x: 0, y: -280, width: 568, height: 410), in: landscape))
        XCTAssertFalse(position.measure(CGRect(x: 0, y: -210, width: 568, height: 410), in: landscape))
        XCTAssertFalse(position.following)
        let earlier = CGRect(x: 0, y: -300, width: 320, height: 600)
        XCTAssertFalse(position.measure(earlier, in: portrait))
        XCTAssertFalse(position.following)
        XCTAssertFalse(position.measure(earlier, in: CGSize(width: 320, height: 300)))
        XCTAssertTrue(position.following)
    }

    func testTranscriptLatestButtonRestartsFollowingAfterTheViewportExpands() {
        var position = TranscriptPosition()
        let full = CGSize(width: 320, height: 200)
        let earlier = CGRect(x: 0, y: -300, width: 320, height: 600)
        let bottom = CGRect(x: 0, y: -400, width: 320, height: 600)
        position.measure(bottom, in: full)
        position.measure(earlier, in: full)
        position.measure(earlier, in: CGSize(width: 320, height: 150))
        XCTAssertFalse(position.following)
        position.latest()
        XCTAssertTrue(position.shouldScroll)
        XCTAssertTrue(position.measure(earlier, in: full))
        XCTAssertFalse(position.measure(bottom, in: full))
        XCTAssertTrue(position.shouldScroll)
        XCTAssertTrue(position.measure(CGRect(x: 0, y: -400, width: 320, height: 650), in: full))
        XCTAssertFalse(position.measure(CGRect(x: 0, y: -450, width: 320, height: 650), in: full))
        position.measure(earlier, in: full)
        XCTAssertFalse(position.following)
    }

    func testTranscriptHeldAtBottomDefersNewCaptionUntilReleaseUnlessTheOwnerScrollsBack() {
        let viewport = CGSize(width: 320, height: 200)
        for movesBack in [false, true] {
            var position = TranscriptPosition()
            position.measure(CGRect(x: 0, y: -400, width: 320, height: 600), in: viewport)
            position.drag(true)
            XCTAssertFalse(position.measure(CGRect(x: 0, y: -400, width: 320, height: 680), in: viewport))
            XCTAssertTrue(position.following)
            XCTAssertFalse(position.shouldScroll)
            if movesBack {
                XCTAssertFalse(position.measure(CGRect(x: 0, y: -350, width: 320, height: 680), in: viewport))
                XCTAssertFalse(position.following)
            }
            XCTAssertEqual(position.drag(false), !movesBack)
            XCTAssertFalse(position.drag(false))
            XCTAssertEqual(position.shouldScroll, !movesBack)
        }
    }

    func testTranscriptBounceAndShorterFinalCaptionDoNotOfferAnUnnecessaryJump() {
        let viewport = CGSize(width: 320, height: 200)
        var position = TranscriptPosition()
        position.measure(CGRect(x: 0, y: 0, width: 320, height: 190), in: viewport)
        XCTAssertFalse(position.measure(CGRect(x: 0, y: 40, width: 320, height: 190), in: viewport))
        XCTAssertTrue(position.following)
        XCTAssertTrue(position.measure(CGRect(x: 0, y: 0, width: 320, height: 320), in: viewport))
        position.measure(CGRect(x: 0, y: -120, width: 320, height: 320), in: viewport)
        // A bounce beyond the end springs back as another partial is appended.
        position.measure(CGRect(x: 0, y: -150, width: 320, height: 320), in: viewport)
        XCTAssertTrue(position.measure(CGRect(x: 0, y: -120, width: 320, height: 380), in: viewport))
        position.measure(CGRect(x: 0, y: -180, width: 320, height: 380), in: viewport)
        // Final recognition takes fewer lines and clamps the offset at the end.
        XCTAssertFalse(position.measure(CGRect(x: 0, y: -90, width: 320, height: 290), in: viewport))
        XCTAssertTrue(position.following)
        XCTAssertTrue(position.shouldScroll)
    }

    func testTranscriptLatestDisappearsAtBottomOrWhenResizingRevealsIt() {
        var position = TranscriptPosition()
        position.resize(200)
        position.move(to: 200)
        XCTAssertTrue(position.shouldScroll)
        position.drag(true)
        position.move(to: 210)
        position.drag(false)
        XCTAssertFalse(position.following)
        position.move(to: 350)
        XCTAssertFalse(position.shouldScroll)
        position.move(to: 200)
        XCTAssertTrue(position.following)
        position.drag(true)
        position.move(to: 280)
        position.drag(false)
        XCTAssertFalse(position.following)
        position.resize(300)
        XCTAssertTrue(position.following)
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
