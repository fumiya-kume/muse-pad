#if os(iOS)
import XCTest
import SwiftUI
@testable import MusePad

final class RoomIntegrationTests: XCTestCase {
    /// Inspect the resulting conditions without starting the link, requesting
    /// permissions, or opening a microphone on the native test runner.
    @MainActor private func callState(_ fixture: RoomController? = nil) -> RoomController {
        let room = fixture ?? RoomController()
        room.foreground = true
        room.bus.link.owner = "local-test"
        // This fixture does not run foreground restoration. Publish the same
        // access decision as a loaded owner without an iPhone requirement.
        room.bus.link.vaultAccess = .ready
        room.bus.link.status = .ready
        PhonePriority.apply(PhoneArchive(owner: "local-test"), liveProof: false, busy: false, to: room.bus)
        room.bus.link.activeChat = "Main"
        room.bus.media.phase = .listen
        room.bus.panel = .chat
        return room
    }


    @MainActor func testPhoneAdmissionWaitsForMatchingPreferencesAndDefaultsOpen() throws {
        let room = RoomController()
        let bus = room.bus
        room.foreground = true
        bus.link.owner = "fixture"
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        XCTAssertFalse(bus.presenceAllowed)
        XCTAssertFalse(room.currentConditions().permitsConversation(existing: false))
        PhonePriority.apply(PhoneArchive(owner: "another"), liveProof: true, busy: false, to: bus)
        XCTAssertFalse(bus.presenceAllowed)
        let data = try JSONEncoder().encode(PhoneArchive(owner: "fixture"))
        let restored = try JSONDecoder().decode(PhoneArchive.self, from: data)
        PhonePriority.apply(restored, liveProof: false, busy: false, to: bus)
        XCTAssertTrue(room.currentConditions().permitsConversation(existing: false))
        XCTAssertFalse(bus.trustedDevicePresent)
    }

    @MainActor func testSelectingNextChatAndCheckingAccessPreservesOnlyExistingSession() {
        let room = callState()
        room.bus.passcodeSet = true
        room.expectedOverlay = .nextChat
        for sheet in [RoomOverlay.unlock, .nextChat, .consent] {
            room.overlay = sheet
            let state = room.currentConditions()
            XCTAssertTrue(state.modal && state.preserveCall && state.holdInput)
            XCTAssertTrue(state.permitsConversation(existing: true))
            XCTAssertFalse(state.permitsConversation(existing: false))
        }
        room.bus.link.selection = "Weekend"
        room.overlay = nil
        XCTAssertEqual(room.bus.link.activeChat, "Main")
        XCTAssertFalse(room.currentConditions().holdInput)
        room.overlay = .settings
        XCTAssertFalse(room.currentConditions().permitsConversation(existing: true))
    }

    @MainActor func testBrowserAndPhoneApprovalBlockCompetitionWithoutDroppingChat() {
        let room = callState()
        room.bus.browserVisible = true
        let browsing = room.currentConditions()
        XCTAssertTrue(browsing.modal && browsing.preserveCall)
        XCTAssertTrue(browsing.permitsConversation(existing: true))
        XCTAssertFalse(browsing.permitsConversation(existing: false))
        room.bus.browserVisible = false
        room.bus.phonePromptVisible = true
        var pending = room.currentConditions()
        XCTAssertTrue(room.protecting)
        XCTAssertTrue(pending.holdInput && pending.pendingDecision)
        XCTAssertTrue(pending.permitsConversation(existing: true))
        XCTAssertFalse(pending.permitsConversation(existing: false))
        room.bus.phonePromptVisible = false
        pending = room.currentConditions()
        XCTAssertTrue(pending.permitsConversation(existing: true))
        XCTAssertFalse(pending.holdInput)
        XCTAssertEqual(room.bus.link.activeChat, "Main")
    }

    @MainActor func testPrivateSheetNeverOverridesForegroundMutePhoneOrOwnershipGuards() {
        let room = callState()
        room.overlay = .nextChat
        let state = room.currentConditions()
        XCTAssertTrue(state.permitsConversation(existing: true))
        let gates: [WritableKeyPath<RoomConditions, Bool>] =
            [\.foreground, \.presenceAllowed, \.ready, \.linked, \.inCall]
        for gate in gates {
            var blocked = state
            blocked[keyPath: gate] = false
            XCTAssertFalse(blocked.permitsConversation(existing: true))
        }
        let vetoes: [WritableKeyPath<RoomConditions, Bool>] = [\.muted, \.phoneBusy, \.manualRest]
        for gate in vetoes {
            var blocked = state
            blocked[keyPath: gate] = true
            XCTAssertFalse(blocked.permitsConversation(existing: true))
        }
        var missing = state
        missing.owner = nil
        XCTAssertFalse(missing.permitsConversation(existing: true))
    }

    @MainActor func testAuthenticatedPresenceIsDistinctFromAnOpenGate() {
        let room = callState()
        room.bus.passcodeSet = true
        XCTAssertFalse(room.settingsAllowed)
        room.bus.trustedDevicePresent = true
        XCTAssertTrue(room.settingsAllowed)
        room.bus.presenceAllowed = false
        XCTAssertFalse(room.settingsAllowed)
        room.bus.trustedDevicePresent = false
        room.bus.presenceAllowed = true
        XCTAssertFalse(room.settingsAllowed)
        room.unlocked = true
        XCTAssertTrue(room.settingsAllowed)
        room.foreground = false
        XCTAssertFalse(room.settingsAllowed)
    }

    @MainActor func testHeldMicDropsFramesAndDecisionCannotExtendCallCeiling() throws {
        let suite = "MusePad.HeldMic." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let room = callState(RoomController(defaults: defaults, installFeatures: { _, _ in }))
        let bus = room.bus
        bus.update(room.currentConditions())
        let media = MuseMedia(bus: bus)
        media.owner = bus.link.verifiedMediaOwner
        let call = LiveAudioCall(origin: .tap, video: false, now: 0, chat: "Main", previous: [], wait: .standard)
        call.ready = true
        media.call = call

        // Use the active microphone path before and during the sheet.
        // A detached call would ignore both callbacks, leaving its queue intact.
        XCTAssertFalse(bus.conditions.holdInput)
        media.microphone(Array(repeating: 32, count: 480), in: call)
        XCTAssertEqual(call.pacer.count, 1)
        room.overlay = .nextChat
        let state = room.currentConditions()
        XCTAssertTrue(state.preserveCall && state.holdInput && state.pendingDecision)
        bus.update(state)
        media.microphone(Array(repeating: 800, count: 480), in: call)
        XCTAssertEqual(call.pacer.count, 0)
        XCTAssertTrue(media.call === call)

        // Closing the sheet must not release any held samples while the
        // microphone is still switching back to the conversation.
        media.synchronizePrivacy(call, held: state.holdInput)
        room.overlay = nil
        bus.update(room.currentConditions())
        XCTAssertFalse(bus.conditions.holdInput)
        media.microphone(Array(repeating: 900, count: 480), in: call)
        XCTAssertEqual(call.pacer.count, 0)
        media.synchronizePrivacy(call, held: bus.conditions.holdInput)
        let fresh = [Int16](repeating: 64, count: 480)
        media.microphone(fresh, in: call)
        XCTAssertEqual(call.pacer.packet(now: 1), VoicePCM.bytes(fresh))
        XCTAssertEqual(call.pacer.count, 0)

        // Apply the decision again at the ceiling. Compare the idle and
        // final-reply branches at explicit times, with no real-time waits.
        room.overlay = .nextChat
        bus.update(room.currentConditions())
        let decision = bus.conditions
        XCTAssertTrue(decision.pendingDecision && decision.holdInput)
        media.synchronizePrivacy(call, held: decision.holdInput)
        XCTAssertEqual(call.clock.check(now: 1_799, available: !decision.pendingDecision, busy: false), .waiting(nil))
        var replying = call.clock
        XCTAssertEqual(call.clock.check(now: 1_800, available: !decision.pendingDecision, busy: false), .finish)
        XCTAssertEqual(replying.check(now: 1_800, available: false, busy: true), .waiting(nil))
        XCTAssertEqual(replying.check(now: 1_919, available: false, busy: true), .waiting(nil))
        XCTAssertEqual(replying.check(now: 1_920, available: false, busy: true), .finish)
    }

    @MainActor func testSecondaryPanelSelectionUpdatesAndClearsWithoutDisplacingConversation() {
        let room = callState()
        let bus = room.bus
        bus.widgets = [RoomWidget(id: "forecast", name: "forecast")]
        bus.player = { AnyView(EmptyView()) }
        XCTAssertTrue(bus.showWidget("forecast", 30))
        XCTAssertEqual(room.secondary, "forecast")
        XCTAssertEqual(bus.selectedWidget, "forecast")
        bus.spotlightMusic?(8)
        XCTAssertEqual(room.secondary, "forecast")
        XCTAssertTrue(bus.hideWidget())
        XCTAssertNil(room.secondary)
        XCTAssertNil(bus.selectedWidget)
        XCTAssertEqual(bus.panel, .chat)
        XCTAssertEqual(bus.link.activeChat, "Main")
        bus.spotlightMusic?(8)
        XCTAssertEqual(bus.selectedWidget, NativeCard.player)
        bus.dismissPlayer()
        XCTAssertNil(bus.selectedWidget)
    }

    @MainActor func testDeletedPanelAndMusicReturnToScheduledPanel() {
        let room = RoomController()
        let bus = room.bus
        bus.widgets = [
            RoomWidget(id: "morning", name: "morning", right: true),
            RoomWidget(id: "note", name: "note")
        ]
        bus.player = { AnyView(EmptyView()) }
        bus.scheduledWidget = "morning"
        XCTAssertTrue(bus.showWidget("note", 60))
        XCTAssertEqual(bus.selectedWidget, "note")
        bus.media.playing = true
        XCTAssertEqual(room.currentConditions().phase, .music)
        bus.spotlightMusic?(15)
        XCTAssertEqual(room.temporary, "note")
        bus.widgets.removeLast()
        room.reconcileDeck()
        XCTAssertEqual(bus.selectedWidget, "morning")
        XCTAssertEqual(bus.panel, .chat)
        bus.spotlightMusic?(15)
        XCTAssertEqual(bus.selectedWidget, NativeCard.player)
        bus.dismissPlayer()
        XCTAssertEqual(bus.selectedWidget, "morning")
        room.open("morning")
        bus.widgets.removeAll()
        room.reconcileDeck()
        XCTAssertNotEqual(bus.selectedWidget, "morning")
    }

    @MainActor func testHiddenComposerDiscardsVoiceNoteAndRejectsMusicTakeover() {
        let room = RoomController()
        let bus = room.bus
        bus.panel = .chat
        bus.media.noteRecording = true
        bus.player = { AnyView(EmptyView()) }
        var discards = 0
        bus.endCall = {
            discards += 1
            bus.media.noteRecording = false
        }
        bus.spotlightMusic?(15)
        XCTAssertNil(room.temporary)
        XCTAssertEqual(discards, 0)
        room.move(to: .center)
        XCTAssertEqual(discards, 1)
        bus.media.noteRecording = true
        room.sync()
        XCTAssertEqual(discards, 2)
        bus.endCall = {}
    }

    @MainActor func testWidgetPermissionPreventsACompetingActionOrIdleTransition() {
        let room = RoomController()
        let bus = room.bus
        bus.widgets = [RoomWidget(id: "day", name: "day")]
        bus.spokenPromptID = UUID()
        XCTAssertTrue(room.protecting)
        XCTAssertTrue(room.currentConditions().pendingDecision)
        room.present(.settings)
        XCTAssertNil(room.overlay)
        room.sleep(manual: false)
        XCTAssertEqual(room.resting, .awake)
        XCTAssertFalse(bus.showWidget("day", 5))
        bus.spokenPromptID = nil
        XCTAssertTrue(bus.showWidget("day", 5))
        XCTAssertTrue(bus.hideWidget())
    }
}
#endif
