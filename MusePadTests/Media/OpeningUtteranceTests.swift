#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

/// Feed synthetic protocol events through the real item and response filter.
/// Bypass the hardware readiness callback and keep all device audio off.
@MainActor private final class TurnRoom {
    let bus: RoomBus
    let media: MuseMedia
    let run: LiveAudioCall
    private var stream: LinkVoiceConversation

    init(_ origin: LiveAudioCall.Origin = .tap) throws {
        let launch = LinkAdmission(scope: "sample", node: "test", destination: .main)
        var conversation = LinkVoiceConversation(admission: launch)
        let events = try conversation.receive(["type": "hatch.voice.session",
                                                "call_id": launch.id, "session_id": "session"])
        guard case .ready? = events.first else { throw LinkFailure.invalid }
        stream = conversation
        let room = RoomBus()
        room.link.vaultAccess = .ready
        room.link.status = .ready
        room.link.owner = "sample"
        room.update(RoomConditions(foreground: true, linked: true, ready: true, owner: "sample"))
        bus = room
        let live = MuseMedia(bus: room)
        live.volume = 0
        live.owner = "sample"
        live.bind()
        media = live
        run = LiveAudioCall(origin: origin, video: false, now: live.now,
                            chat: "Main", previous: [], wait: .standard)
        run.allowShortcuts = origin == .wake
        run.ready = true
        live.call = run
    }

    func receive(_ object: LinkObject) throws {
        for event in try stream.receive(object) {
            if case .speechStarted = event, let id = object["item_id"] as? String {
                bus.linkAudio.speechItemBegan?(id)
            }
            media.event(event, for: run)
        }
    }

    func begin(_ id: String) throws {
        try receive(["type": "input_audio_buffer.speech_started", "item_id": id])
    }

    func caption(_ id: String, _ text: String) throws {
        try receive(["type": "conversation.item.input_audio_transcription.completed",
                     "item_id": id, "transcript": text])
    }

    func answeredWithoutCaption(_ id: String) throws {
        try receive(["type": "hatch.voice.turn_started", "item_id": id, "submission_message_id": "request"])
        try receive(["type": "response.created", "response": ["id": "answer", "submission_message_id": "request"]])
        try receive(["type": "response.output_audio_transcript.done",
                     "response_id": "answer", "transcript": "こちらです。"])
        try receive(["type": "response.done", "response": ["id": "answer"]])
        try receive(["type": "hatch.voice.turn_settled", "response_message_id": "request"])
        XCTAssertFalse(run.pending)
        XCTAssertFalse(run.thinking)
        XCTAssertTrue(run.transcriptIDs.isEmpty)
    }
}

final class OpeningUtteranceTests: XCTestCase {
    @MainActor func testNewSpeechCannotInheritFirstOnlyGoodbyeFromSuppressedTranscript() throws {
        for observedStart in [true, false] {
            let room = try TurnRoom()
            if observedStart { try room.begin("one") }
            try room.answeredWithoutCaption("one")
            try room.begin("two")
            try room.caption("one", "終わり")
            XCTAssertTrue(room.run.transcriptIDs.isEmpty)
            try room.caption("two", "大丈夫")
            XCTAssertTrue(room.media.call === room.run)
            XCTAssertEqual(room.run.transcriptIDs, ["two"])
            XCTAssertEqual(room.bus.lines.map(\.text), ["こちらです。", "大丈夫"])
            try room.caption("two", "bye")
            XCTAssertTrue(room.media.call === room.run)
            try room.begin("three")
            try room.caption("three", "またね、またね")
            XCTAssertNil(room.media.call)
        }
    }

    @MainActor func testFirstTranscriptCanStillEndItsOwnTurnAfterTheReply() throws {
        for observedStart in [true, false] {
            let room = try TurnRoom()
            if observedStart {
                try room.begin("one")
                try room.begin("one")
                XCTAssertEqual(room.run.speechStarts, 1)
            }
            try room.answeredWithoutCaption("one")
            try room.caption("one", "   ")
            XCTAssertTrue(room.media.call === room.run)
            try room.caption("one", "大丈夫")
            XCTAssertNil(room.media.call)
        }
    }

    @MainActor func testUnconfirmedResponseAndItsPartialCaptionCannotConsumeOrEndFirstTurn() throws {
        let room = try TurnRoom()
        try room.receive(["type": "response.created", "response": ["id": "greeting"]])
        try room.receive(["type": "response.output_audio_transcript.delta", "response_id": "greeting",
                          "delta": "stop"])
        XCTAssertTrue(room.run.pending)
        XCTAssertTrue(room.media.call === room.run)
        try room.begin("one")
        try room.caption("one", "stop")
        XCTAssertNil(room.media.call)
    }

    @MainActor func testOnlyOpeningWakeCaptionCanRunShortcutOrUseItsRemoteCompletion() throws {
        for later in [true, false] {
            let room = try TurnRoom(.wake)
            var settings = [Int]()
            room.bus.setBrightness = { settings.append($0); return $0 }
            _ = try room.media.choices.shortcuts.register("stop", rules: [
                ["command": "display.set_brightness", "params": ["percent": 37]]
            ], widgets: [])
            try room.begin("one")
            if later {
                let old = try XCTUnwrap(room.media.observeRemoteAction("widget.hide", input: [:]))
                try room.answeredWithoutCaption("one")
                try room.begin("two")
                old(["hidden": true])
                XCTAssertNil(room.media.observeRemoteAction("widget.hide", input: [:]))
                try room.caption("two", "stop")
                XCTAssertTrue(room.media.call === room.run)
                XCTAssertTrue(settings.isEmpty)
                XCTAssertNil(room.run.intentUntil)
                XCTAssertFalse(room.run.remoteSuccess.hasSuccess(now: room.media.now))
                try room.begin("three")
                try room.caption("three", "hang up")
                XCTAssertNil(room.media.call)
            } else {
                try room.caption("one", "stop")
                XCTAssertEqual(settings, [37])
                XCTAssertNil(room.media.call)
            }
        }
    }

    @MainActor func testQuotedServerCaptionNeverExecutesOrSilentlyEndsTheOpeningTurn() throws {
        for phrase in ["『次の曲にして』", "“show weather”", "'next'", "'bye'", "‘stop’",
                       "＇bye＇。", "“显示天气”", "「結束通話」", "Hey Muse, 'next' please."] {
            for early in [false, true] {
                let room = try TurnRoom(.wake)
                room.bus.media.deferringCard = true
                var actions = [String]()
                room.bus.widgets = [RoomWidget(id: "sky", name: "Weather")]
                room.bus.showWidget = { id, _ in actions.append(id); return true }
                room.bus.setBrightness = { actions.append("brightness"); return $0 }
                for command in ["next", "次の曲にして", "显示天气"] {
                    _ = try room.media.choices.shortcuts.register(command, rules: [
                        ["command": "display.set_brightness", "params": ["percent": 37]]
                    ], widgets: [])
                }
                try room.begin("one")
                let completed = try XCTUnwrap(room.media.observeRemoteAction("widget.hide", input: [:]))
                if early {
                    completed(["hidden": true])
                    XCTAssertTrue(room.run.remoteSuccess.hasSuccess(now: room.media.now))
                }
                try room.caption("one", phrase)
                if !early { completed(["hidden": true]) }
                XCTAssertTrue(actions.isEmpty, phrase)
                XCTAssertTrue(room.media.call === room.run, phrase)
                XCTAssertEqual(room.bus.lines.last?.text, phrase)
                XCTAssertNil(room.run.intentUntil)
                XCTAssertNil(room.media.observeRemoteAction("widget.hide", input: [:]))
                let expandAt = try XCTUnwrap(room.run.deferredUntil)
                XCTAssertLessThanOrEqual(expandAt, room.media.now + 0.81)
            }
        }
    }

    @MainActor func testServerCaptionKeepsInternalApostrophesAndOrdinaryRequests() throws {
        for phrase in ["That's all.", "That’s all!", "bye"] {
            let room = try TurnRoom()
            try room.begin("one")
            try room.caption("one", "'bye'.")
            XCTAssertTrue(room.media.call === room.run)
            try room.begin("two")
            try room.caption("two", phrase)
            XCTAssertNil(room.media.call, phrase)
        }
        for phrase in ["Let's begin", "Let’s begin!", "Hey Muse, next please."] {
            let room = try TurnRoom(.wake)
            var levels = [Int]()
            room.bus.setBrightness = { levels.append($0); return $0 }
            for command in ["Let's begin", "next"] {
                _ = try room.media.choices.shortcuts.register(command, rules: [
                    ["command": "display.set_brightness", "params": ["percent": 37]]
                ], widgets: [])
            }
            try room.begin("one")
            try room.caption("one", phrase)
            XCTAssertEqual(levels, [37], phrase)
            XCTAssertNil(room.media.call)
        }
    }

    @MainActor func testInvitationAnswerTakesPriorityOverFirstTurnCancellation() throws {
        let room = try TurnRoom(.answer)
        let prompt = SoundOperation("muserooms.call", started: room.media.now,
                                    chat: "Main", pairing: room.media.generation)
        room.media.sound = prompt
        room.bus.media.invitation = "Test"
        try room.begin("one")
        try room.caption("one", "大丈夫")
        guard case .success(let result)? = prompt.result else { return XCTFail("No invitation decision") }
        XCTAssertEqual(result["answer"] as? String, "accepted")
        XCTAssertFalse(room.run.waitingAnswer)
        XCTAssertTrue(room.media.call === room.run)
        try room.begin("two")
        try room.caption("two", "何でもない")
        XCTAssertTrue(room.media.call === room.run)
        try room.begin("three")
        try room.caption("three", "通話終了")
        XCTAssertNil(room.media.call)
    }
}
#endif

#if os(iOS)
extension OpeningUtteranceTests {
    @MainActor func testSecondUtteranceCancelsRemoteShortcutEvenBeforeCaption() throws {
        let room = try TurnRoom(.wake)
        try room.begin("one")
        try room.caption("one", "雪の便り")
        XCTAssertNotNil(room.run.intentUntil)
        let completion = try XCTUnwrap(room.media.observeRemoteAction("widget.hide", input: [:]))
        try room.begin("two")
        XCTAssertNil(room.run.intentUntil)
        completion(["hidden": true])
        try room.caption("two", "音量を上げて")
        XCTAssertTrue(room.media.call === room.run)
        XCTAssertNil(room.media.observeRemoteAction("widget.hide", input: [:]))
    }

    @MainActor func testInputLevelCannotDismissWorkOrReclassifyItsLastQuestion() throws {
        let room = try TurnRoom()
        room.run.clock.activity(reply: "Anything else?")
        room.media.event(.pending(true), for: room.run)
        room.media.event(.thinking(true), for: room.run)
        for _ in 0..<12 {
            room.media.microphone([Int16](repeating: 2_000, count: 480), in: room.run)
        }
        XCTAssertTrue(room.run.thinking)
        XCTAssertTrue(room.run.pending)
        XCTAssertTrue(room.run.clock.question)
        room.media.event(.thinking(false), for: room.run)
        XCTAssertTrue(room.run.pending)
    }
}
#endif
