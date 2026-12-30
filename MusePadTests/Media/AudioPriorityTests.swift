#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

@MainActor private final class PrivacyTestCall: LinkVoiceSession {
    var discarded = 0
    var ended = 0
    var interrupts = 0
    func discardInput() { discarded += 1 }
    func send(_ frame: Data) { XCTFail("Unexpected input") }
    func close() { ended += 1 }
    func interrupt() { interrupts += 1 }
}

final class AudioPriorityTests: XCTestCase {
    @MainActor func testNoteCannotBeginAfterLosingChatOrOwner() async {
        let bus = RoomBus()
        let id = UUID()
        var target = VoiceNoteDestination(owner: "scope", bus: bus, generation: id)
        bus.panel = .chat
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.link.owner = "scope"
        bus.update(RoomConditions(owner: "scope"))
        XCTAssertFalse(target.matches(bus, generation: id), "A request made before registration cannot become valid")
        target = VoiceNoteDestination(owner: "scope", bus: bus, generation: id)
        XCTAssertTrue(target.matches(bus, generation: id))
        bus.panel = .center
        XCTAssertFalse(target.matches(bus, generation: id))
        bus.panel = .chat
        bus.link.selection = "other"
        XCTAssertFalse(target.matches(bus, generation: id))
        bus.link.selection = "Main"
        XCTAssertFalse(target.matches(bus, generation: id))
        target = VoiceNoteDestination(owner: "scope", bus: bus, generation: id)
        XCTAssertTrue(target.matches(bus, generation: id))
        bus.link.owner = "replacement"
        XCTAssertFalse(target.matches(bus, generation: id))
        bus.link.owner = "scope"
        XCTAssertFalse(target.matches(bus, generation: UUID()))
        bus.trainingVisible = true
        XCTAssertFalse(target.matches(bus, generation: id))
        bus.trainingVisible = false
        bus.presenceAllowed = false
        XCTAssertFalse(target.matches(bus, generation: id))
        bus.presenceAllowed = true
        XCTAssertFalse(target.matches(bus, generation: id))
        bus.link.selection = "Other"
        bus.link.selectionID = UUID()
        var fresh = VoiceNoteDestination(owner: "scope", bus: bus, generation: id)
        XCTAssertTrue(fresh.matches(bus, generation: id))
        bus.link.selectionID = UUID()
        XCTAssertFalse(fresh.matches(bus, generation: id))
        bus.link.selectionID = fresh.thread
        XCTAssertFalse(fresh.matches(bus, generation: id))
        fresh = VoiceNoteDestination(owner: "scope", bus: bus, generation: id)
        XCTAssertTrue(fresh.matches(bus, generation: id))
        bus.link.chatGeneration &+= 1
        XCTAssertFalse(fresh.matches(bus, generation: id))
    }

    @MainActor func testPrivatePromptFlushesBothInputQueuesWithoutInterruptingReply() async {
        for video in [true, false] {
            let bus = RoomBus()
            defer { withExtendedLifetime(bus) {} }
            let media = MuseMedia(bus: bus)
            let run = LiveAudioCall(origin: .wake, video: video, now: 0, chat: "Main", previous: [], wait: .standard)
            let wire = PrivacyTestCall()
            media.call = run
            run.session = wire
            run.preRoll = true
            let sample = [Int16](repeating: 650, count: 480)
            run.pacer.add(sample)
            media.synchronizePrivacy(run, held: true)
            media.synchronizePrivacy(run, held: true)
            XCTAssertEqual(wire.discarded, 1)
            XCTAssertFalse(run.preRoll)
            media.microphone(sample, in: run)
            XCTAssertEqual(run.pacer.count, 0)
            media.synchronizePrivacy(run, held: false)
            XCTAssertEqual(wire.discarded, 2)
            XCTAssertEqual(wire.interrupts, 0)
            XCTAssertEqual(wire.ended, 0)
            XCTAssertEqual(run.pacer.packet(now: 1), Data(count: 1_920))
        }
    }

    @MainActor func testClosingGuardDoesNotReportFailureOrPreventAnExplicitCall() {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.link.owner = "scope"
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "scope"))
        media.owner = "scope"
        media.bind()
        var warnings = [String]()
        bus.notify = { warnings.append($0) }
        bus.linkAudio.wakeClosing(true)
        XCTAssertTrue(media.waitingForClose)
        XCTAssertFalse(media.cleanupPending)
        XCTAssertTrue(media.canCall)
        XCTAssertTrue(warnings.isEmpty)
        bus.linkAudio.wakeClosing(false)
        XCTAssertFalse(media.waitingForClose)
        XCTAssertTrue(warnings.isEmpty)
        bus.linkAudio.wakeClosing(true)
        bus.linkAudio.wakePaused(true)
        bus.linkAudio.wakeClosing(false)
        XCTAssertTrue(media.cleanupPending)
        XCTAssertTrue(media.canCall)
        XCTAssertEqual(warnings.count, 1)
        bus.link.owner = "different"
        XCTAssertFalse(media.canCall)
    }

    @MainActor func testPhoneRevokesBeforeViewRefresh() async {
        let bus = RoomBus()
        let media = MuseMedia(bus: bus)
        media.bind()
        let wire = PrivacyTestCall()
        let call = LiveAudioCall(origin: .tap, video: false, now: 0, chat: "Main", previous: [], wait: .standard)
        media.call = call
        call.session = wire
        media.permissionWaiting = true
        let pending = media.permissionID
        bus.phoneBusy = true
        bus.enforcePhonePriority()
        XCTAssertEqual(wire.ended, 1)
        XCTAssertNil(media.call)
        XCTAssertFalse(media.permissionWaiting)
        XCTAssertNotEqual(media.permissionID, pending)
        XCTAssertFalse(bus.media.capturing)
    }

    func testPhonePauseRequiresOwnedAuthorizedPlayingItemAndUnchangedPosition() throws {
        let owner = UUID()
        let queue = UUID()
        func receipt(_ owned: Bool, _ permitted: Bool, _ playing: Bool) -> MusicPauseReceipt? {
            MusicPauseReceipt(owner: owner, queue: queue, song: 71, index: 1, position: 50,
                              owned: owned, permitted: permitted, playing: playing, now: 0)
        }
        XCTAssertNil(receipt(false, true, true))
        XCTAssertNil(receipt(true, false, true))
        XCTAssertNil(receipt(true, true, false))
        let pause = try XCTUnwrap(receipt(true, true, true))
        XCTAssertTrue(pause.matches(owner: owner, queue: queue, song: 71, index: 1, position: 50.05))
        XCTAssertFalse(pause.matches(owner: owner, queue: UUID(), song: 71, index: 1, position: 50))
        XCTAssertFalse(pause.matches(owner: owner, queue: queue, song: 72, index: 1, position: 50))
        XCTAssertFalse(pause.matches(owner: owner, queue: queue, song: 71, index: 1, position: 64))
        XCTAssertFalse(pause.matches(owner: UUID(), queue: queue, song: 71, index: 1, position: 50))
    }

    func testPhoneResumeRejectsMissingOrChangedOutputEvenIfTheOriginalRouteReturns() {
        let initial = [AudioRoute.Port(kind: "wired", id: "first", source: 1)]
        let speaker = [AudioRoute.Port(kind: "speaker", id: "internal", source: nil)]
        let other = [AudioRoute.Port(kind: "wired", id: "second", source: 1)]
        let sourceChanged = [AudioRoute.Port(kind: "wired", id: "first", source: 2)]
        let unknown = [AudioRoute.Port(kind: "wired", id: "", source: 1)]
        var safety = MusicResumeSafety()
        XCTAssertFalse(safety.permits(.automatic(initial), phoneBusy: false, interrupted: false))
        for route in [[], unknown] {
            safety.observePlayback(through: route)
            XCTAssertFalse(safety.permits(.automatic(route), phoneBusy: false, interrupted: false))
            XCTAssertTrue(safety.permits(.explicit, phoneBusy: false, interrupted: false))
        }
        for route in [[], speaker, other, sourceChanged, initial + speaker] {
            safety.observePlayback(through: initial)
            XCTAssertTrue(safety.permits(.automatic(initial), phoneBusy: false, interrupted: false))
            // The last read must also catch a change whose notification is delayed.
            XCTAssertFalse(safety.permits(.automatic(route), phoneBusy: false, interrupted: false))
            safety.verifyOutput(route)
            safety.verifyOutput(initial)
            XCTAssertFalse(safety.permits(.automatic(initial), phoneBusy: false, interrupted: false))
        }
        safety.observePlayback(through: initial)
        safety.verifyOutput(initial, removed: true)
        XCTAssertFalse(safety.permits(.automatic(initial), phoneBusy: false, interrupted: false))
        XCTAssertTrue(safety.permits(.explicit, phoneBusy: false, interrupted: false))
        safety.observePlayback(through: speaker)
        XCTAssertTrue(safety.permits(.automatic(speaker), phoneBusy: false, interrupted: false))
    }

    func testAnInterruptedPauseNeedsSystemApprovalButManualPlayRemainsAvailableWhenIdle() {
        let outputs = [AudioRoute.Port(kind: "wireless", id: "first", source: nil)]
        let track = MusicTrack(id: 42, title: nil, artist: nil)
        for answer: Bool? in [nil, false, true] {
            var safety = MusicResumeSafety()
            safety.observePlayback(through: outputs)
            safety.interruption(began: true, shouldResume: nil)
            XCTAssertFalse(safety.permits(.explicit, phoneBusy: false, interrupted: true))
            XCTAssertFalse(safety.permits(.automatic(outputs), phoneBusy: false, interrupted: false))
            safety.interruption(began: false, shouldResume: answer)
            XCTAssertFalse(safety.permits(.automatic(outputs), phoneBusy: true, interrupted: false))
            XCTAssertFalse(safety.permits(.explicit, phoneBusy: true, interrupted: false))
            XCTAssertEqual(safety.permits(.automatic(outputs), phoneBusy: false, interrupted: false), answer == true)
            var dispatched = [MusicRequest]()
            if safety.permits(.explicit, phoneBusy: false, interrupted: false) {
                _ = MusicDispatch(request: .play, state: "paused", position: 12, before: track) {
                    dispatched.append($0)
                }
            }
            XCTAssertEqual(dispatched, [.play])
        }
    }

    func testSystemPermissionCannotRestoreAnInvalidatedRouteOrResolveAnAmbiguousInterruption() {
        let outputs = [AudioRoute.Port(kind: "wired", id: "first", source: nil)]
        for cause in ["outputLost", "repeatedBegin", "orphanEnd"] {
            var safety = MusicResumeSafety()
            safety.observePlayback(through: outputs)
            if cause != "orphanEnd" { safety.interruption(began: true, shouldResume: nil) }
            if cause == "outputLost" { safety.verifyOutput([]) }
            if cause == "repeatedBegin" { safety.interruption(began: true, shouldResume: nil) }
            safety.interruption(began: false, shouldResume: true)
            XCTAssertFalse(safety.permits(.automatic(outputs), phoneBusy: false, interrupted: false), cause)
            XCTAssertTrue(safety.permits(.explicit, phoneBusy: false, interrupted: false), cause)
        }
    }
}
#endif

#if os(iOS)
extension AudioPriorityTests {
    @MainActor func testObservedPhoneCallInterruptsOneInvitationInEveryPhase() {
        for phase in [SoundOperation.Phase.preparing, .playing, .answering] {
            let bus = RoomBus()
            let media = MuseMedia(bus: bus)
            media.bind()
            let op = SoundOperation("muserooms.call", started: media.now, chat: "Main", pairing: media.generation)
            op.phase = phase
            media.sound = op
            bus.media.invitation = "Sample"
            let wire = PrivacyTestCall()
            if phase == .answering {
                let run = LiveAudioCall(origin: .answer, video: false, now: media.now, chat: "Main",
                                        previous: [], wait: .standard)
                media.call = run
                run.session = wire
                run.bufferedAnswer = [.audio(Data(count: 48))]
            }
            bus.phoneBusy = true
            bus.enforcePhonePriority()
            bus.phoneBusy = false
            media.answerByTouch(true)
            media.advance(op, now: media.now + 150)
            guard case .success(let payload)? = op.result else { return XCTFail("No decision") }
            XCTAssertEqual(payload["answer"] as? String, "no_answer")
            XCTAssertTrue((payload["note"] as? String)?.contains("phone") == true)
            XCTAssertNil(media.sound)
            XCTAssertNil(media.call)
            XCTAssertNil(bus.media.invitation)
            XCTAssertFalse(bus.media.capturing || bus.media.announcement)
            XCTAssertEqual(wire.ended, phase == .answering ? 1 : 0)
        }
    }
}
#endif

#if os(iOS)
extension AudioPriorityTests {
    @MainActor func testServerSpeechStartDelayedUntilWidgetAppearsCannotAuthorizeIt() {
        let bus = RoomBus()
        let media = MuseMedia(bus: bus)
        media.bind()
        let run = LiveAudioCall(origin: .tap, video: false, now: media.now, chat: "Main",
                                previous: [], wait: .standard)
        let wire = PrivacyTestCall()
        run.session = wire
        run.ready = true
        media.call = run
        media.attachPhoneVoice(to: run)
        var grants = 0
        bus.consumeSpokenAnswer = { _, _ in grants += 1; return true }
        let block = [Int16](repeating: 600, count: 480)
        run.pacer.add(block)
        for index in 0..<2 {
            bus.spokenPromptID = UUID()
            XCTAssertTrue(run.privacyHeld)
            XCTAssertEqual(run.pacer.count, 0)
            let id = "prior-\(index)"
            bus.linkAudio.speechItemBegan?(id)
            media.event(.speechStarted, for: run)
            media.microphone(block, in: run)
            media.event(.transcript(id: id, text: "yes"), for: run)
            XCTAssertEqual(grants, 0)
            XCTAssertEqual(run.pacer.count, 0)
            XCTAssertTrue(bus.lines.isEmpty)
            bus.spokenPromptID = nil
            XCTAssertFalse(run.privacyHeld)
        }
        XCTAssertEqual(wire.discarded, 4)
        XCTAssertEqual(wire.ended, 0)
        media.finishCall(cue: false)
    }
}
#endif

#if os(iOS)
extension AudioPriorityTests {
    @MainActor func testCallEndReleaseReevaluatesEveryCurrentStandbyPermission() {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.link.owner = "scope"
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "scope"))
        media.owner = "scope"
        media.bind()
        media.choices.enabled = true
        @MainActor func eligible() -> Bool { media.eligibleForStandby(microphoneGranted: true) }
        XCTAssertTrue(eligible())
        bus.linkAudio.wakeClosing(true)
        XCTAssertFalse(eligible())
        bus.linkAudio.wakePaused(true)
        bus.linkAudio.wakeClosing(false)
        XCTAssertFalse(eligible())
        // Keep the transport's other receipt pending until both callback
        // flags have cleared. No callback can start real audio in this test.
        bus.link.awaitingCallEnd = true
        bus.linkAudio.wakePaused(false)
        XCTAssertFalse(eligible())
        bus.link.awaitingCallEnd = false
        XCTAssertTrue(eligible())
        XCTAssertFalse(media.eligibleForStandby(microphoneGranted: false))
        bus.conditions.muted = true
        XCTAssertFalse(eligible())
        bus.conditions.muted = false
        bus.conditions.manualRest = true
        XCTAssertFalse(eligible())
        bus.conditions.manualRest = false
        bus.link.status = .offline
        XCTAssertFalse(eligible())
        bus.link.status = .ready
        bus.link.suspended = true
        XCTAssertFalse(eligible())
        bus.link.suspended = false
        media.choices.enabled = false
        XCTAssertFalse(eligible())
        media.choices.enabled = true
        media.choices.method = .paused
        XCTAssertFalse(eligible())
        media.choices.method = .standard
        XCTAssertTrue(eligible())
        XCTAssertEqual(media.canListen, DeviceAudio.microphoneGranted)
        XCTAssertFalse(media.device.installed)
    }
}
#endif

#if os(iOS)
extension AudioPriorityTests {
    @MainActor func testPrivateOutputLossCancelsDownloadsBeforeLatePlaybackCanStart() async {
        let bus = RoomBus()
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.link.owner = "scope"
        bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "scope"))
        let media = MuseMedia(bus: bus)
        media.owner = "scope"
        media.bind()
        for kind in ["sound.speak", "muserooms.call"] {
            let pending = SoundOperation(kind, started: media.now, chat: "Main", pairing: media.generation)
            media.sound = pending
            media.audioRouteChanged()
            XCTAssertNil(media.sound)
            guard case .failure? = pending.result else { return XCTFail("Not cancelled") }
            do {
                try await media.beginSound(Data(), for: pending)
                XCTFail("A retired operation must never reach playback")
            } catch {}
            XCTAssertNil(media.sound)
            XCTAssertFalse(media.device.effectPlaying)
            XCTAssertFalse(media.device.ducking)
            XCTAssertFalse(bus.media.announcement)
        }
    }
}
#endif
