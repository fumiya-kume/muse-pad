#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

@MainActor private final class RecordedSession: LinkVoiceSession {
    var closed = 0
    var interrupted = 0
    var sent = [Data]()
    func send(_ frame: Data) { sent.append(frame) }
    func close() { closed += 1 }
    func interrupt() { interrupted += 1 }
}

final class NativeMediaTests: XCTestCase {
    func testProtectedPreferencesRejectCorruptionAndDifferentPairings() throws {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: container) }
        let storage = MediaStorage(container: container)
        var preferences = MediaChoices()
        preferences.enabled = true
        preferences.personalText = "試験用"
        preferences.method = .text
        preferences.controlMusic = true
        try storage.save(preferences, owner: "first")
        XCTAssertEqual(try storage.read(owner: "first"), preferences)
        let root = container.appendingPathComponent("Voice")
        let file = root.appendingPathComponent("choices")
        let excluded = try root.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(excluded.isExcludedFromBackup, true)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(protection, .complete)
        }
        var corrupt = try Data(contentsOf: file)
        corrupt[corrupt.count / 2] ^= 15
        try corrupt.write(to: file)
        XCTAssertThrowsError(try storage.read(owner: "first"))
        try storage.save(preferences, owner: "first")
        XCTAssertEqual(try storage.read(owner: "second"), MediaChoices())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor func testInstallationAvoidsPermissionRequestsAndUnsupportedCommands() async throws {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        MuseMedia.install(in: bus)
        XCTAssertFalse(bus.media.wakeEnabled)
        XCTAssertFalse(bus.media.wakeListening)
        XCTAssertFalse(bus.media.capturing)
        XCTAssertFalse(bus.trustedDevicePresent)
        XCTAssertNil(bus.player)
        XCTAssertNil(bus.videoSurface)
        XCTAssertNotNil(bus.voiceNote)
        XCTAssertNotNil(bus.mediaSettings)
        XCTAssertNotNil(bus.commands["wakeword.status"])
        XCTAssertNotNil(bus.commands["wakeword.record"])
        XCTAssertEqual(bus.commands["wakeword.send"]?.timeoutMS, 180_000)
        XCTAssertEqual(bus.commands["wakeword.add"]?.timeoutMS, 120_000)
        XCTAssertNotNil(bus.commands["wakeword.delete_recordings"])
        XCTAssertNotNil(bus.trainingOverlay)
        XCTAssertFalse(bus.trainingVisible)
        XCTAssertNil(bus.commands["audio.volume_up"])
        XCTAssertEqual(bus.commands["muserooms.call"]?.timeoutMS, 120_000)
        XCTAssertEqual(bus.commands["sound.play"]?.timeoutMS, 55_000)
        let operation = try XCTUnwrap(bus.commands["media.queue"])
        do {
            _ = try await operation.run([:])
            XCTFail("Unpaired access should fail")
        } catch { XCTAssertTrue(error is RoomFailure) }
    }

    @MainActor func testNextDestinationCannotInheritCallCaptionsEvenAfterSynchronousClose() {
        let bus = RoomBus()
        let media = MuseMedia(bus: bus)
        bus.lineDestination = "Main"
        bus.lines = [RoomLine(id: "prior", speaker: .owner, text: "Main only")]
        bus.link.selection = "Side"
        XCTAssertTrue(bus.priorLines(in: "Side").isEmpty)
        bus.link.activeChat = "Side"
        let call = LiveAudioCall(origin: .tap, video: false, now: 0, chat: "Side",
                                 previous: bus.priorLines(in: "Side"), wait: .standard)
        media.call = call
        call.log.owner(id: "event", text: "Side only")
        media.updateLines(call)
        XCTAssertEqual(bus.lineDestination, "Side")
        XCTAssertEqual(bus.lines.map(\.text), ["Side only"])
        bus.link.selection = "Main"
        bus.reconcileChatLines()
        XCTAssertEqual(bus.lines.map(\.text), ["Side only"])
        bus.link.activeChat = nil
        bus.reconcileChatLines()
        media.finishCall(cue: false)
        XCTAssertEqual(bus.lineDestination, "Main")
        XCTAssertTrue(bus.lines.isEmpty)
        XCTAssertTrue(bus.priorLines(in: "Main").isEmpty)
        media.updateLines(call)
        XCTAssertTrue(bus.lines.isEmpty)
    }

    @MainActor func testSingleInvitationDecisionAndLateCallbackIsolation() async {
        let bus = RoomBus()
        let media = MuseMedia(bus: bus)
        media.volume = 0
        let prompt = SoundOperation("muserooms.call", started: 0, chat: "Main", pairing: media.generation)
        let reply = LiveAudioCall(origin: .answer, video: false, now: 0, chat: "Main", previous: [], wait: .standard)
        let wire = RecordedSession()
        reply.session = wire
        media.sound = prompt
        media.call = reply
        bus.media.invitation = "Test invitation"
        media.event(.response(id: "r", text: "Later", final: true), for: reply)
        XCTAssertTrue(bus.lines.isEmpty)
        media.event(.transcript(id: "first", text: "うん、どうしたの？"), for: reply)
        XCTAssertNil(media.sound)
        XCTAssertEqual(bus.lines.map(\.text), ["うん、どうしたの？", "Later"])
        XCTAssertTrue(media.call === reply)
        media.answerByTouch(false)
        guard case let .success(value)? = prompt.result else { return XCTFail("Missing decision") }
        XCTAssertEqual(value["answer"] as? String, "accepted")
        media.finishCall(cue: false)
        media.event(.transcript(id: "late", text: "stale"), for: reply)
        XCTAssertEqual(wire.closed, 1)
        XCTAssertEqual(bus.lines.count, 2)
        XCTAssertNil(bus.media.invitation)
        XCTAssertNil(media.call)
    }

    @MainActor func testVisibleDeclineBeforeAndAfterInterruptionBelongsOnlyToThatOffer() throws {
        for edge in ["beforeRing", "ring", "afterRing", "thread", "presence", "permission", "expired", "stop"] {
            let bus = RoomBus()
            defer { withExtendedLifetime(bus) {} }
            bus.link.vaultAccess = .ready
            bus.link.status = .ready
            bus.link.owner = "scope"
            bus.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "scope"))
            let media = MuseMedia(bus: bus)
            media.owner = "scope"
            media.choices.enabled = true
            media.bind()
            let start = media.now - (edge == "expired" ? 120 : 0)
            let op = SoundOperation("muserooms.call", started: start, chat: "Main", pairing: media.generation)
            media.stageSound(op, invitationTopic: "Same topic")
            let reply = try XCTUnwrap(bus.answer)
            switch edge {
            case "beforeRing":
                reply(false)
                bus.phoneBusy = true
                bus.enforcePhonePriority()
            case "ring":
                bus.phoneBusy = true
                reply(false)
                bus.enforcePhonePriority()
            case "afterRing":
                bus.phoneBusy = true
                bus.enforcePhonePriority()
            case "thread":
                bus.link.selectionID = UUID()
                bus.link.selectionID = nil
            case "presence":
                bus.presenceAllowed = false
                bus.presenceAllowed = true
            case "permission":
                media.choices.enabled = false
                media.choices.enabled = true
            case "stop": bus.endCall()
            default: break
            }
            bus.phoneBusy = false
            reply(false)
            let decision = try XCTUnwrap(op.result).get()
            XCTAssertEqual(decision["answer"] as? String, edge == "beforeRing" ? "declined" : "no_answer", edge)
            if edge == "ring" || edge == "afterRing" {
                XCTAssertTrue((decision["note"] as? String)?.contains("phone") == true)
            }
            XCTAssertNil(bus.answer)
            XCTAssertNil(media.sound)
            XCTAssertNil(media.call)
            let next = SoundOperation("muserooms.call", started: media.now, chat: "Main", pairing: media.generation)
            media.stageSound(next, invitationTopic: "Same topic")
            reply(false)
            reply(true)
            XCTAssertNil(next.result)
            let decline = try XCTUnwrap(bus.answer)
            decline(false)
            let answer = try XCTUnwrap(next.result).get()
            XCTAssertEqual(answer["answer"] as? String, "declined")
            XCTAssertFalse(media.device.capturing)
        }
    }

    @MainActor func testDeclineCancelsOpenAnswerBeforeAnyOtherDecision() async {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        let start = media.now
        let prompt = SoundOperation("muserooms.call", started: start, chat: "Main", pairing: media.generation)
        prompt.phase = .answering
        prompt.window.ready(at: start)
        let run = LiveAudioCall(origin: .answer, video: false, now: start, chat: "Main", previous: [], wait: .standard)
        let wire = RecordedSession()
        run.session = wire
        media.call = run
        media.sound = prompt
        media.answerByTouch(false)
        media.event(.transcript(id: "first", text: "yes"), for: run)
        media.settleInvitation(.missed)
        guard case let .success(value)? = prompt.result else { return XCTFail("Missing decision") }
        XCTAssertEqual(value["answer"] as? String, "declined")
        XCTAssertNil(media.call)
        XCTAssertEqual(wire.closed, 1)
        XCTAssertTrue(wire.sent.isEmpty)
    }

    @MainActor func testGuardedAudioAndNewOwnerAbort() async {
        let bus = RoomBus()
        let media = MuseMedia(bus: bus)
        let run = LiveAudioCall(origin: .wake, video: false, now: 0, chat: "Main", previous: [], wait: .standard)
        let session = RecordedSession()
        run.session = session
        media.call = run
        media.microphone(Array(repeating: 450, count: 480), in: run)
        XCTAssertEqual(run.pacer.count, 0)
        run.ready = true
        media.microphone(Array(repeating: 35, count: 480), in: run)
        XCTAssertEqual(run.pacer.count, 1)
        media.event(.hold(true), for: run)
        media.microphone(Array(repeating: 700, count: 480), in: run)
        XCTAssertEqual(run.pacer.count, 0)
        media.invalidate()
        XCTAssertEqual(session.closed, 1)
        XCTAssertNil(media.call)
        XCTAssertFalse(bus.media.capturing)
        XCTAssertTrue(session.sent.isEmpty)
    }

    @MainActor func testNoNestedOrLateConsent() async {
        let bus = RoomBus()
        defer { withExtendedLifetime(bus) {} }
        let media = MuseMedia(bus: bus)
        let run = LiveAudioCall(origin: .tap, video: false, now: 0, chat: "Main", previous: [], wait: .standard)
        run.ready = true
        media.call = run
        var grants = [UUID]()
        bus.consumeSpokenAnswer = { _, ticket in grants.append(ticket); return true }
        bus.spokenPromptID = UUID()
        run.incomingSpeechID = "old"
        media.event(.speechStarted, for: run)
        let next = UUID()
        bus.spokenPromptID = next
        media.event(.transcript(id: "old", text: "yes"), for: run)
        XCTAssertTrue(grants.isEmpty)
        run.incomingSpeechID = "new"
        media.event(.speechStarted, for: run)
        media.event(.transcript(id: "new", text: "yes"), for: run)
        XCTAssertEqual(grants, [next])
        media.event(.transcript(id: "duplicate", text: "yes"), for: run)
        XCTAssertEqual(grants, [next])
    }
}
#endif

#if os(iOS)
extension NativeMediaTests {
    @MainActor func testAmbiguousInvitationClearsOldReplyAndReasksAtMostTwice() throws {
        for accepted in [true, false] {
            let bus = RoomBus()
            let media = MuseMedia(bus: bus)
            let prompt = SoundOperation("muserooms.call", started: media.now, chat: "Main", pairing: media.generation)
            prompt.phase = .answering
            prompt.window.ready(at: media.now)
            let call = LiveAudioCall(origin: .answer, video: false, now: media.now, chat: "Main",
                                     previous: [], wait: .standard)
            let wire = RecordedSession()
            call.session = wire
            media.call = call
            media.sound = prompt
            bus.media.invitation = "Summary"
            for attempt in 1...2 {
                media.event(.speechStarted, for: call)
                media.event(.audio(Data(count: 800)), for: call)
                media.event(.response(id: "old", text: "Do not play", final: true), for: call)
                media.event(.transcript(id: "a\(attempt)", text: "たぶん"), for: call)
                media.event(.transcript(id: "a\(attempt)", text: "yes"), for: call)
                media.event(.audio(Data(count: 800)), for: call)
                XCTAssertTrue(call.bufferedAnswer.isEmpty)
                XCTAssertEqual(call.bufferedBytes, 0)
                XCTAssertTrue(bus.lines.isEmpty)
                XCTAssertEqual(bus.media.invitationPresentation, .clarify)
                XCTAssertEqual(wire.interrupted, attempt)
                XCTAssertEqual(prompt.window.retries, attempt)
                XCTAssertNil(prompt.result)
            }
            let final = accepted ? "はい、明日の集合時間をもう一回教えてください。" : "ちょっとわからない"
            media.event(.transcript(id: "last", text: final), for: call)
            media.answerByTouch(false)
            media.settleInvitation(.missed)
            let result = try XCTUnwrap(prompt.result).get()
            XCTAssertEqual(result["answer"] as? String, accepted ? "accepted" : "unclear")
            XCTAssertNil(bus.media.invitation)
            XCTAssertEqual(bus.media.invitationPresentation, .normal)
            XCTAssertEqual(wire.closed, accepted ? 0 : 1)
            if accepted {
                XCTAssertTrue(media.call === call)
                XCTAssertEqual(bus.lines.map(\.text), [final])
                media.finishCall(cue: false)
            } else {
                XCTAssertNil(media.call)
                XCTAssertTrue((result["note"] as? String)?.contains("unclear") == true)
            }
        }
    }

    @MainActor func testSpokenInvitationOnlyMovesAnUnambiguousRequestIntoTheLiveSessionOnce() throws {
        let examples = [
            ("はい、今は話せません", "はい、どうしよう", "はい、明日の予定を教えて"),
            ("Yes, please call me back tomorrow", "Yes, I’m undecided", "Yes, how is the weather today?"),
            ("好，现在没时间", "好，我还没决定", "好，告诉我几点出发"),
            ("好，現在沒時間", "好，我還沒決定", "好的，請問有什麼事？")
        ]
        for (refusal, hesitation, request) in examples {
            for accept in [false, true] {
                let bus = RoomBus()
                let media = MuseMedia(bus: bus)
                let prompt = SoundOperation("muserooms.call", started: media.now, chat: "Main", pairing: media.generation)
                prompt.phase = .answering
                prompt.window.ready(at: media.now)
                let call = LiveAudioCall(origin: .answer, video: false, now: media.now, chat: "Main",
                                         previous: [], wait: .standard)
                let wire = RecordedSession()
                call.session = wire
                media.call = call
                media.sound = prompt
                bus.media.invitation = "Summary"
                media.event(.speechStarted, for: call)
                media.event(.transcript(id: "first", text: hesitation), for: call)
                XCTAssertNil(prompt.result)
                XCTAssertEqual(bus.media.invitationPresentation, .clarify)
                XCTAssertTrue(bus.lines.isEmpty)
                media.event(.speechStarted, for: call)
                let reply = accept ? request : refusal
                media.event(.transcript(id: "second", text: reply), for: call)
                media.event(.transcript(id: "second", text: request), for: call)
                let decision = try XCTUnwrap(prompt.result).get()
                XCTAssertEqual(decision["answer"] as? String, accept ? "accepted" : "declined", reply)
                XCTAssertEqual(bus.lines.map(\.text), accept ? [request] : [], reply)
                XCTAssertEqual(media.call === call, accept, reply)
                XCTAssertEqual(wire.closed, accept ? 0 : 1)
                if accept { media.finishCall(cue: false) }
            }
        }
    }
}
#endif
