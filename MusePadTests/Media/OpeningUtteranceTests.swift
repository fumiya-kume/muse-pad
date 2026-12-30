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

    func accept(_ id: String) throws {
        try receive(["type": "hatch.voice.turn_started", "item_id": id,
                     "submission_message_id": "submission-" + id])
    }

    func suppress(_ id: String) throws {
        try receive(["type": "hatch.voice.input_suppressed", "item_id": id])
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

    /// Keep the control channel live until the caption has been processed.
    /// Both the registered command and the local shortcut use this display
    /// callback, so repeating the same setting is observable without hardware.
    func withRemoteBrightnessBeforeCaption(_ caption: () throws -> Void) async throws {
        var levels = [Int]()
        bus.setBrightness = { levels.append($0); return $0 }
        DisplayCommands.install(in: bus)
        let operation = try XCTUnwrap(bus.commands["display.set_brightness"])
        let control = LinkControl(commands: [operation.name: operation])
        control.onAction = bus.remoteAction
        let peer = LinkTestService()
        var result: LinkObject?
        peer.handle = { [weak peer] frame in
            guard let peer, frame.kind == 4 else { return }
            var decoder = LinkRecords()
            let record = try XCTUnwrap(decoder.read(frame.body).first)
            if record["method"] as? String == "link.register" {
                let id = try XCTUnwrap(record["id"] as? String)
                let acknowledgement = try LinkRecords.encode(["id": id, "ok": true])
                let invocation = try LinkRecords.encode(["method": "link.invoke", "id": "brightness",
                                                         "command": operation.name, "params": ["percent": 40]])
                try peer.send(frame.stream, status: 200, body: acknowledgement + invocation)
            } else {
                result = record
            }
        }
        let worker = Task { @MainActor in try await control.run(peer.mux, node: "sample") }
        defer { control.stop(); peer.mux.close(); worker.cancel() }
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while result == nil {
            guard ContinuousClock.now < limit else { throw LinkFailure.timeout }
            await Task.yield()
        }
        let record = try XCTUnwrap(result)
        XCTAssertEqual(record["method"] as? String, "link.result")
        XCTAssertEqual(record["id"] as? String, "brightness")
        XCTAssertEqual(LinkWire.bool(record["ok"]), true)
        let payload = try XCTUnwrap(record["payload"] as? LinkObject)
        XCTAssertEqual(LinkWire.integer(payload["percent"]), 40)
        XCTAssertEqual(levels, [40])
        XCTAssertTrue(media.call === run)
        XCTAssertTrue(run.transcriptIDs.isEmpty)
        try caption()
        XCTAssertEqual(levels, [40], "The caption must not repeat the completed display action.")
    }
}

final class OpeningUtteranceTests: XCTestCase {
    @MainActor func testAcceptedWakeWithoutSpeechStartUsesEarlySuccessOnceOnItsOwnCaption() async throws {
        for saved in [false, true] {
            let room = try TurnRoom(.wake)
            room.bus.media.deferringCard = true
            let phrase = saved ? "朝の明るさ" : "Set brightness to forty percent now"
            if saved {
                _ = try room.media.choices.shortcuts.register(phrase, rules: [
                    ["command": "display.set_brightness", "params": ["percent": 40]]
                ], widgets: [])
            }
            try room.accept("opening")
            XCTAssertEqual(room.run.firstAcceptedAtStart, 0)
            XCTAssertEqual(room.run.speechStarts, 0)
            XCTAssertTrue(room.run.thinking)
            try await room.withRemoteBrightnessBeforeCaption {
                XCTAssertTrue(room.run.remoteSuccess.hasSuccess(now: room.media.now))
                XCTAssertTrue(room.bus.media.deferringCard)
                try room.caption("opening", "ねえ Muse, " + phrase)
                XCTAssertEqual(room.run.transcriptIDs, ["opening"])
                XCTAssertNil(room.media.call)
                XCTAssertNil(room.media.pendingAction)
                XCTAssertFalse(room.bus.media.deferringCard)
                XCTAssertTrue(room.bus.lines.isEmpty)
            }
        }
    }

    @MainActor func testIdleGreetingAndUnacceptedResponseDoNotCreditTheNextWakeRequest() async throws {
        enum Stage: CaseIterable { case idle, greeting, awaitingAcceptance }
        for stage in Stage.allCases {
            let room = try TurnRoom(.wake)
            if stage != .idle {
                var response: LinkObject = ["id": "answer"]
                if stage == .awaitingAcceptance { response["submission_message_id"] = "submission-opening" }
                try room.receive(["type": "response.created", "response": response])
            }
            XCTAssertEqual(room.run.pending, stage != .idle)
            XCTAssertFalse(room.run.thinking)
            XCTAssertNil(room.run.firstAcceptedAtStart)
            try await room.withRemoteBrightnessBeforeCaption {
                XCTAssertFalse(room.run.remoteSuccess.hasSuccess(now: room.media.now))
                try room.accept("opening")
                let phrase = "ねえ Muse, Set brightness to forty percent now"
                try room.caption("opening", phrase)
                XCTAssertTrue(room.media.call === room.run)
                XCTAssertNotNil(room.run.intentUntil)
                XCTAssertEqual(room.bus.lines.last?.text, phrase)
            }
            room.media.finishCall(cue: false)
        }
    }

    @MainActor func testEarlySuccessCannotCloseAQuestionOrAnotherAcceptedUtterance() async throws {
        enum Change: CaseIterable { case question, newSpeech, replacedWithoutSpeechStart }
        for change in Change.allCases {
            let room = try TurnRoom(.wake)
            try room.accept("opening")
            try await room.withRemoteBrightnessBeforeCaption {
                XCTAssertTrue(room.run.remoteSuccess.hasSuccess(now: room.media.now))
                let request = "ねえ Muse, Set brightness to forty percent now"
                if change == .question {
                    try room.caption("opening", request + "?")
                    XCTAssertEqual(room.bus.lines.last?.text, request + "?")
                } else {
                    if change == .newSpeech {
                        try room.begin("another")
                    } else {
                        try room.receive(["type": "hatch.voice.input_suppressed", "item_id": "opening"])
                    }
                    try room.accept("another")
                    try room.caption("opening", request)
                    XCTAssertTrue(room.run.transcriptIDs.isEmpty)
                    try room.caption("another", request)
                    XCTAssertEqual(room.run.transcriptIDs, ["another"])
                    XCTAssertEqual(room.bus.lines.last?.text, request)
                }
                XCTAssertTrue(room.media.call === room.run)
                XCTAssertNil(room.run.intentUntil)
                XCTAssertNil(room.bus.remoteAction("display.set_brightness", ["percent": 40]))
            }
            room.media.finishCall(cue: false)
        }
    }

    @MainActor func testSuppressedSuccessCannotCloseOrExecuteAnotherCaptionBeforeAcceptance() async throws {
        for saved in [false, true] {
            let room = try TurnRoom(.wake)
            room.bus.media.deferringCard = true
            let phrase = saved ? "読書の明るさ" : "Set brightness to forty percent now"
            if saved {
                // An action different from the early success must not run either.
                _ = try room.media.choices.shortcuts.register(phrase, rules: [
                    ["command": "display.set_brightness", "params": ["percent": 65]]
                ], widgets: [])
            }
            try room.accept("opening")
            try await room.withRemoteBrightnessBeforeCaption {
                XCTAssertTrue(room.run.remoteSuccess.hasSuccess(now: room.media.now))
                try room.suppress("opening")
                XCTAssertFalse(room.run.thinking)
                XCTAssertFalse(room.run.pending)
                try room.caption("opening", "bye")
                XCTAssertTrue(room.run.transcriptIDs.isEmpty)
                // No speech-start or accepted turn has announced the second item.
                try room.caption("another", phrase)
                XCTAssertTrue(room.media.call === room.run)
                XCTAssertEqual(room.run.transcriptIDs, ["another"])
                XCTAssertEqual(room.bus.lines.map(\.text), [phrase])
                XCTAssertNil(room.run.intentUntil)
                XCTAssertNil(room.media.pendingAction)
                XCTAssertNil(room.bus.remoteAction("display.set_brightness", ["percent": 40]))
                try room.accept("another")
                XCTAssertTrue(room.run.thinking)
                XCTAssertTrue(room.media.call === room.run)
            }
            room.media.finishCall(cue: false)
        }
    }

    @MainActor func testCaptionAfterSuppressionCannotInheritFirstOnlyGoodbyeWithoutAnotherSpeechStart() throws {
        for observedStart in [false, true] {
            let room = try TurnRoom()
            if observedStart { try room.begin("opening") }
            try room.accept("opening")
            XCTAssertTrue(room.run.thinking)
            try room.suppress("opening")
            XCTAssertTrue(room.run.transcriptIDs.isEmpty)
            try room.caption("another", "大丈夫")
            XCTAssertTrue(room.media.call === room.run)
            XCTAssertEqual(room.run.transcriptIDs, ["another"])
            XCTAssertEqual(room.bus.lines.map(\.text), ["大丈夫"])
            try room.begin("closing")
            try room.caption("closing", "またね")
            XCTAssertNil(room.media.call)
        }
    }

    @MainActor func testUnrelatedSuppressionKeepsSuccessForTheAcceptedOpeningItem() async throws {
        let room = try TurnRoom(.wake)
        try room.accept("opening")
        try await room.withRemoteBrightnessBeforeCaption {
            try room.suppress("unrelated")
            XCTAssertTrue(room.run.thinking)
            try room.caption("unrelated", "bye")
            XCTAssertTrue(room.run.transcriptIDs.isEmpty)
            try room.caption("opening", "Set brightness to forty percent now")
            XCTAssertEqual(room.run.transcriptIDs, ["opening"])
            XCTAssertNil(room.media.call)
            XCTAssertTrue(room.bus.lines.isEmpty)
        }
    }

    @MainActor func testDifferentCaptionIDCannotInheritTheOpeningTurnEvenWithoutSuppression() async throws {
        for wake in [true, false] {
            let room = try TurnRoom(wake ? .wake : .tap)
            try room.accept("opening")
            XCTAssertTrue(room.run.thinking)
            // The item ID is the only indication that this is another utterance.
            let phrase = wake ? "Set brightness to forty percent now" : "大丈夫"
            if wake {
                try await room.withRemoteBrightnessBeforeCaption {
                    XCTAssertTrue(room.run.remoteSuccess.hasSuccess(now: room.media.now))
                    try room.caption("another", phrase)
                }
            } else {
                try room.caption("another", phrase)
            }
            XCTAssertTrue(room.media.call === room.run)
            XCTAssertEqual(room.run.transcriptIDs, ["another"])
            XCTAssertEqual(room.bus.lines.map(\.text), [phrase])
            XCTAssertNil(room.run.intentUntil)
            room.media.finishCall(cue: false)
        }
    }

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
