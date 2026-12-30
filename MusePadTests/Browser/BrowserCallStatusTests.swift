#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import MusePad

final class BrowserCallStatusTests: XCTestCase {
    @MainActor func testOnlyVisibleForegroundWebPlaybackCanKeepTheDisplayAwake() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let prior = UIApplication.shared.isIdleTimerDisabled
        defer {
            defaults.removePersistentDomain(forName: suite)
            UIApplication.shared.isIdleTimerDisabled = prior
        }
        let room = RoomController(defaults: defaults, installFeatures: { _, _ in })
        room.bus.link.vaultAccess = .ready
        room.foreground = true
        room.bus.browserVisible = true
        room.sync()
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        room.bus.browserPlaying = true
        room.sync()
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        room.foreground = false
        room.sync()
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        room.foreground = true
        room.bus.phoneBusy = true
        room.sync()
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        room.bus.phoneBusy = false
        room.bus.browserVisible = false
        room.sync()
        XCTAssertFalse(room.bus.browserPlaying)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }

    @MainActor func testReadoutUsesLiveCaptureAndOnlyTheFinalFiveSeconds() throws {
        var media = RoomMediaState()
        for phase in [RoomPhase.idle, .sleep, .incoming, .music] {
            media.phase = phase
            XCTAssertNil(BrowserCallStatus(media, held: false))
        }
        for phase in [RoomPhase.connect, .listen, .think, .speak, .wait] {
            media.phase = phase
            media.countdown = 4
            let state = try XCTUnwrap(BrowserCallStatus(media, held: false))
            XCTAssertEqual(state.state, phase.title)
            XCTAssertFalse(state.microphone)
            XCTAssertNil(state.seconds)
            XCTAssertNil(state.warning)
        }
        media.phase = .listen
        media.capturing = true
        media.level = 0.6
        for tick in (0...6).reversed() {
            media.countdown = tick
            let state = try XCTUnwrap(BrowserCallStatus(media, held: false))
            XCTAssertTrue(state.microphone)
            XCTAssertEqual(state.level, 0.6)
            if (1...5).contains(tick) {
                XCTAssertEqual(state.seconds, tick)
                let notice = try XCTUnwrap(state.warning)
                XCTAssertTrue(notice.contains(String(tick)))
                XCTAssertTrue(state.spoken.contains(notice))
            } else {
                XCTAssertNil(state.seconds)
                XCTAssertNil(state.warning)
            }
        }
        media.video = true
        media.countdown = 1
        media.level = .nan
        let live = try XCTUnwrap(BrowserCallStatus(media, held: false))
        XCTAssertEqual(live.level, 0)
        XCTAssertTrue(live.spoken.contains(cabinText("Video call", "ビデオ通話", "视频通话", "視訊通話")))
        let paused = try XCTUnwrap(BrowserCallStatus(media, held: true))
        XCTAssertFalse(paused.microphone)
        XCTAssertNotEqual(paused.input, live.input)
        XCTAssertNotEqual(paused.state, live.state)
        XCTAssertNil(paused.seconds)
        XCTAssertNil(paused.warning)
        media.announcement = true
        XCTAssertNil(BrowserCallStatus(media, held: true))
    }

    @MainActor func testCompactReadoutAndVideoGuidanceFitNarrowAccessibleLayout() throws {
        var media = RoomMediaState()
        media.phase = .listen
        media.video = true
        media.capturing = true
        media.countdown = 5
        let status = try XCTUnwrap(BrowserCallStatus(media, held: false))
        for size in [DynamicTypeSize.large, .accessibility3] {
            let view = VStack(spacing: 4) {
                BrowserCallReadout(status: status, compact: true)
                BrowserVideoRecovery {}
            }.environment(\.dynamicTypeSize, size)
            let host = UIHostingController(rootView: view)
            let fit = host.sizeThatFits(in: CGSize(width: 300, height: 200))
            XCTAssertGreaterThanOrEqual(fit.height, 68)
            XCTAssertLessThanOrEqual(fit.height, 200)
            XCTAssertGreaterThan(fit.width, 0)
            XCTAssertLessThanOrEqual(fit.width, 300)
        }
    }

    /// Construct conditions without activating the room's real services.
    /// Media receives synthetic PCM on a separate bus with no transport.
    @MainActor func testBrowsingPreservesCallAndApprovalAloneHoldsInputAndIdleClock() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let room = RoomController(defaults: defaults)
        room.bus.refreshBrowserDecision = nil
        room.foreground = true
        room.bus.link.owner = "fixture"
        room.bus.presenceAllowed = true
        room.bus.link.vaultAccess = .ready
        room.bus.link.status = .ready
        room.bus.link.activeChat = "Main"
        room.bus.media.phase = .listen
        room.bus.browserVisible = true
        let browsing = room.currentConditions()
        XCTAssertTrue(browsing.modal && browsing.preserveCall)
        XCTAssertFalse(browsing.holdInput || browsing.pendingDecision || browsing.browserDecisionOnly)
        XCTAssertTrue(browsing.permitsConversation(existing: true))
        XCTAssertFalse(browsing.permitsConversation(existing: false))

        let bus = RoomBus()
        bus.update(browsing)
        let media = MuseMedia(bus: bus)
        let call = LiveAudioCall(origin: .tap, video: false, now: 0, chat: "Main", previous: [], wait: .standard)
        call.ready = true
        media.call = call
        let block = [Int16](repeating: 500, count: 480)
        media.microphone(block, in: call)
        XCTAssertEqual(call.pacer.count, 1)
        XCTAssertEqual(call.clock.check(now: 0, available: true, busy: false), .waiting(nil))
        XCTAssertEqual(call.clock.check(now: 6, available: true, busy: false), .waiting(1))

        room.bus.browserDecisionVisible = true
        let held = room.currentConditions()
        XCTAssertTrue(held.holdInput && held.pendingDecision && held.browserDecisionOnly)
        XCTAssertTrue(held.permitsConversation(existing: true))
        XCTAssertFalse(held.permitsConversation(existing: false))
        bus.update(held)
        media.synchronizePrivacy(call, held: held.holdInput)
        XCTAssertTrue(call.privacyHeld)
        XCTAssertEqual(call.pacer.count, 0)
        media.microphone(block, in: call)
        XCTAssertEqual(call.pacer.count, 0)
        XCTAssertEqual(call.clock.check(now: 25, available: !held.pendingDecision, busy: false), .waiting(nil))

        room.bus.phonePromptVisible = true
        XCTAssertFalse(room.currentConditions().browserDecisionOnly)
        room.bus.browserDecisionVisible = false
        XCTAssertTrue(room.currentConditions().holdInput)
        room.bus.phonePromptVisible = false
        let resumed = room.currentConditions()
        XCTAssertEqual(resumed, browsing)
        bus.update(resumed)
        media.synchronizePrivacy(call, held: resumed.holdInput)
        XCTAssertFalse(call.privacyHeld)
        XCTAssertEqual(call.pacer.count, 0)
        media.microphone(block, in: call)
        XCTAssertEqual(call.pacer.count, 1)
        XCTAssertEqual(call.clock.check(now: 26, available: !resumed.pendingDecision, busy: false), .waiting(nil))
        XCTAssertEqual(call.clock.check(now: 28, available: true, busy: false), .waiting(5))
        XCTAssertEqual(call.clock.check(now: 1_800, available: !held.pendingDecision, busy: false), .finish)

        room.bus.browserDecisionVisible = true
        room.bus.browserVisible = false
        let closed = room.currentConditions()
        XCTAssertFalse(room.bus.browserDecisionVisible || closed.pendingDecision || closed.holdInput)
        XCTAssertTrue(closed.permitsConversation(existing: true))
        XCTAssertEqual(room.bus.link.activeChat, "Main")
    }
}
#endif
