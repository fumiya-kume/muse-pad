import Foundation
import XCTest
@testable import MusePad

final class LinkCallTests: XCTestCase {
    private let room = LinkDestination(name: "Study", id: UUID())

    private func create(_ place: LinkDestination = .main) -> LinkAdmission {
        LinkAdmission(scope: "test", node: "sample", destination: place,
                      now: Date(timeIntervalSince1970: 1_770_000_000))
    }

    private func session(_ call: LinkAdmission) -> LinkObject {
        var object: LinkObject = ["type": "hatch.voice.session", "call_id": call.id, "session_id": "remote"]
        object["thread_id"] = call.destination.thread
        return object
    }

    func testIdentityAndServerErrors() throws {
        let call = create(room)
        var conversation = LinkVoiceConversation(admission: call)
        var response = session(call)
        response["thread_id"] = "wrong"
        XCTAssertThrowsError(try conversation.receive(response))
        var fresh = LinkVoiceConversation(admission: call)
        response = session(call)
        response["call_id"] = UUID().uuidString
        XCTAssertThrowsError(try fresh.receive(response))
        response["call_id"] = call.id
        response["session_id"] = ""
        XCTAssertThrowsError(try fresh.receive(response))
        XCTAssertThrowsError(try fresh.receive(["type": "error"]))
        XCTAssertEqual(try fresh.receive(session(call)), [.ready])
        XCTAssertThrowsError(try fresh.receive(session(call)))
        XCTAssertTrue(try fresh.receive(["type": "error", "error": ["code": "advisory"]]).isEmpty)
        XCTAssertThrowsError(try fresh.receive(["type": "error", "error": ["code": "session_dead"]]))
        XCTAssertThrowsError(try fresh.receive(["type": "hatch.voice.switch_input_hold", "held": 1]))
        XCTAssertEqual(try fresh.receive(["type": "hatch.voice.switch_input_hold", "held": true]), [.hold(true)])
    }

    func testAudioContract() throws {
        let bytes = Data(count: 1920)
        let date = Date(timeIntervalSince1970: 12345.125)
        let packet = try LinkWire.object(LinkPCM.input(bytes, now: date))
        XCTAssertEqual(LinkWire.integer(packet["send_timestamp_ms"]), 12_345_125)
        XCTAssertEqual(packet["audio"] as? String, bytes.base64EncodedString())
        for bad in [Data(), Data(count: 3), Data(count: 1922)] {
            XCTAssertThrowsError(try LinkPCM.input(bad))
        }
        let legacy: LinkObject = ["type": "response.audio.delta", "delta": bytes.base64EncodedString()]
        XCTAssertEqual(try LinkPCM.output(legacy), bytes)
        let modern = "continuous_audio_video.delta"
        XCTAssertNil(try LinkPCM.output(["type": modern]))
        var audio: LinkObject = ["audio_frames": bytes.base64EncodedString(), "num_channels": 1,
                                 "format": ["rate": 24_000, "type": "audio/pcm"] as LinkObject]
        XCTAssertEqual(try LinkPCM.output(["type": modern, "audio_delta": audio]), bytes)
        audio["format"] = ["rate": 48_000]
        XCTAssertThrowsError(try LinkPCM.output(["type": modern, "audio_delta": audio]))
        for invalid in ["%%", "AQ==", Data(count: 192_002).base64EncodedString()] {
            XCTAssertThrowsError(try LinkPCM.output(["type": "response.audio.delta", "delta": invalid]))
        }
    }

    func testDeferredAudioSuppressionAndInterruption() throws {
        let call = create()
        var state = LinkVoiceConversation(admission: call)
        _ = try state.receive(session(call))
        let start: LinkObject = ["type": "input_audio_buffer.speech_started", "item_id": "a"]
        XCTAssertTrue(try state.receive(start).contains(.speechStarted))
        XCTAssertTrue(try state.receive(start).isEmpty)
        let created: LinkObject = ["type": "response.created", "response": ["id": "reply", "submission_message_id": "s"]]
        _ = try state.receive(created)
        let pcm = Data([1, 2])
        let sound: LinkObject = ["type": "response.output_audio.delta", "response_id": "provider", "delta": pcm.base64EncodedString()]
        XCTAssertTrue(try state.receive(sound).isEmpty)
        let caption: LinkObject = ["type": "response.output_audio_transcript.delta", "response_id": "reply", "delta": "Hi"]
        XCTAssertTrue(try state.receive(caption).isEmpty)
        var dropped = state
        _ = try dropped.receive(["type": "hatch.voice.input_suppressed", "item_id": "a"])
        let accepted: LinkObject = ["type": "hatch.voice.turn_started", "item_id": "a", "submission_message_id": "s"]
        XCTAssertTrue(try dropped.receive(accepted).isEmpty)
        XCTAssertTrue(try dropped.receive(sound).isEmpty)
        let released = try state.receive(accepted)
        XCTAssertTrue(released.contains(.audio(pcm)))
        XCTAssertTrue(released.contains(.response(id: "reply", text: "Hi", final: false)))
        XCTAssertTrue(try state.receive(accepted).isEmpty)
        var conflict = accepted
        conflict["submission_message_id"] = "conflict"
        XCTAssertThrowsError(try state.receive(conflict))
        let pending = try state.receive(["type": "hatch.voice.turn_settled",
                                         "response_message_id": "s", "async_handoffs_pending": 1])
        XCTAssertTrue(pending.contains(.pending(true)))
        XCTAssertTrue(pending.contains(.thinking(false)))
        XCTAssertEqual(state.interrupt(), "reply")
        XCTAssertNil(state.interrupt())
        XCTAssertTrue(try state.receive(sound).isEmpty)
        XCTAssertTrue(try state.receive(caption).isEmpty)
    }

    func testSuppressionRetiresOnlyTheMatchingInputBeforeAReplacementCaption() throws {
        let call = create()
        var state = LinkVoiceConversation(admission: call)
        _ = try state.receive(session(call))
        let accept: LinkObject = ["type": "hatch.voice.turn_started", "item_id": "a",
                                  "submission_message_id": "first"]
        XCTAssertEqual(try state.receive(accept), [.pending(true), .thinking(true)])
        let suppress: LinkObject = ["type": "hatch.voice.input_suppressed", "item_id": "a"]
        XCTAssertEqual(try state.receive(suppress), [.inputRetired, .pending(false), .thinking(false)])
        XCTAssertTrue(try state.receive(suppress).isEmpty)
        XCTAssertTrue(try state.receive(accept).isEmpty)
        XCTAssertTrue(try state.receive(["type": "conversation.item.input_audio_transcription.completed",
                                         "item_id": "a", "transcript": "bye"]).isEmpty)
        let next: LinkObject = ["type": "conversation.item.input_audio_transcription.completed",
                                "item_id": "b", "transcript": "大丈夫"]
        XCTAssertEqual(try state.receive(next), [.transcript(id: "b", text: "大丈夫")])
        XCTAssertTrue(try state.receive(suppress).isEmpty)
        XCTAssertTrue(try state.receive(["type": "input_audio_buffer.speech_started", "item_id": "a"]).isEmpty)
        XCTAssertEqual(try state.receive(["type": "hatch.voice.turn_started", "item_id": "b",
                                          "submission_message_id": "second"]), [.pending(true), .thinking(true)])
    }

    func testDifferentCaptionRetiresOpeningBeforeDeliveryWithoutDroppingAcceptedReply() throws {
        let call = create()
        var state = LinkVoiceConversation(admission: call)
        _ = try state.receive(session(call))
        _ = try state.receive(["type": "hatch.voice.turn_started", "item_id": "a",
                               "submission_message_id": "first"])
        _ = try state.receive(["type": "response.created",
                               "response": ["id": "answer", "submission_message_id": "first"]])
        var caption: LinkObject = ["type": "conversation.item.input_audio_transcription.completed",
                                   "item_id": "b", "transcript": "  "]
        XCTAssertTrue(try state.receive(caption).isEmpty)
        caption["transcript"] = "  another request  "
        XCTAssertEqual(try state.receive(caption), [.inputRetired, .transcript(id: "b", text: "another request")])
        XCTAssertTrue(try state.receive(caption).isEmpty)
        XCTAssertEqual(try state.receive(["type": "response.output_audio_transcript.done",
                                          "response_id": "answer", "transcript": "Done"]),
                       [.response(id: "answer", text: "Done", final: true)])
        XCTAssertEqual(try state.receive(["type": "input_audio_buffer.speech_started", "item_id": "b"]),
                       [.inputRetired, .speechStarted, .thinking(false), .pending(false)])
        XCTAssertTrue(try state.receive(["type": "response.audio.delta", "response_id": "answer",
                                         "delta": "AQA="]).isEmpty)
    }

    func testDelayedStartAndUnrelatedSuppressionKeepOpeningThroughReplyCompletion() throws {
        let call = create()
        var state = LinkVoiceConversation(admission: call)
        _ = try state.receive(session(call))
        _ = try state.receive(["type": "hatch.voice.turn_started", "item_id": "a",
                               "submission_message_id": "first"])
        _ = try state.receive(["type": "response.created",
                               "response": ["id": "answer", "submission_message_id": "first"]])
        XCTAssertTrue(try state.receive(["type": "hatch.voice.input_suppressed", "item_id": "other"]).isEmpty)
        XCTAssertTrue(try state.receive(["type": "input_audio_buffer.speech_started", "item_id": "a"]).isEmpty)
        XCTAssertEqual(try state.receive(["type": "response.done", "response": ["id": "answer"]]),
                       [.thinking(false), .pending(true)])
        XCTAssertEqual(try state.receive(["type": "hatch.voice.turn_settled", "response_message_id": "first"]),
                       [.thinking(false), .pending(false)])
        XCTAssertEqual(try state.receive(["type": "conversation.item.input_audio_transcription.completed",
                                          "item_id": "a", "transcript": "大丈夫"]),
                       [.transcript(id: "a", text: "大丈夫")])
    }

    func testUnacceptedOldReplyCannotDisplaceAcceptedInterruptingTurn() throws {
        let call = create()
        var state = LinkVoiceConversation(admission: call)
        let now = ContinuousClock().now
        _ = try state.receive(session(call), at: now)
        for item in ["a", "b"] {
            _ = try state.receive(["type": "input_audio_buffer.speech_started", "item_id": item], at: now)
        }
        _ = try state.receive(["type": "hatch.voice.turn_started", "item_id": "b",
                               "submission_message_id": "sb"], at: now)
        _ = try state.receive(["type": "response.created",
                               "response": ["id": "rb", "submission_message_id": "sb"]], at: now)
        let interrupted: LinkObject = ["type": "response.created",
                                       "response": ["id": "ra", "submission_message_id": "sa"]]
        XCTAssertTrue(try state.receive(interrupted, at: now).isEmpty)
        XCTAssertNil(state.pendingTurn)
        XCTAssertTrue(try state.receive(["type": "response.audio.delta", "response_id": "ra",
                                         "delta": "AQA="], at: now).isEmpty)
        XCTAssertTrue(try state.receive(["type": "response.output_audio_transcript.done", "response_id": "ra",
                                         "transcript": "old"], at: now).isEmpty)
        let later = now.advanced(by: .milliseconds(3_001))
        XCTAssertTrue(state.expirePending(at: later).isEmpty)
        let audio: LinkObject = ["type": "response.audio.delta", "response_id": "rb", "delta": "AgA="]
        XCTAssertEqual(try state.receive(audio, at: later), [.audio(Data([2, 0]))])
        XCTAssertEqual(try state.receive(["type": "response.output_audio_transcript.done", "response_id": "rb",
                                          "transcript": "new"], at: later),
                       [.response(id: "rb", text: "new", final: true)])
        XCTAssertEqual(state.interrupt(), "rb")
    }

    func testUnmatchedResponseExpiryDoesNotSuppressFreshInput() throws {
        let call = create()
        var state = LinkVoiceConversation(admission: call)
        let now = ContinuousClock().now
        _ = try state.receive(session(call), at: now)
        _ = try state.receive(["type": "input_audio_buffer.speech_started", "item_id": "fresh"], at: now)
        _ = try state.receive(["type": "response.created",
                               "response": ["id": "old", "submission_message_id": "unknown"]], at: now)
        XCTAssertEqual(state.waitingFor, "unknown")
        XCTAssertTrue(state.expirePending(at: now.advanced(by: .milliseconds(2_999))).isEmpty)
        let later = now.advanced(by: .seconds(3))
        XCTAssertEqual(state.expirePending(at: later), [.pending(false), .thinking(false)])
        XCTAssertNil(state.waitingFor)
        let acceptance: LinkObject = ["type": "hatch.voice.turn_started", "item_id": "fresh",
                                      "submission_message_id": "accepted"]
        XCTAssertEqual(try state.receive(acceptance, at: later), [.pending(true), .thinking(true)])
    }

    func testOverlappingAndLateCompletion() throws {
        let call = create()
        var state = LinkVoiceConversation(admission: call)
        _ = try state.receive(session(call))
        _ = try state.receive(["type": "response.created", "response": ["id": "old"]])
        _ = try state.receive(["type": "response.created", "response": ["id": "new"]])
        XCTAssertTrue(try state.receive(["type": "response.done", "response": ["id": "old"]]).isEmpty)
        let old: LinkObject = ["type": "response.audio.delta", "delta": "AQA=", "response_id": "old"]
        XCTAssertTrue(try state.receive(old).isEmpty)
        XCTAssertEqual(try state.receive(["type": "response.output_audio_transcript.done", "transcript": "Hello"]),
                       [.response(id: "new", text: "Hello", final: true)])
        let stop: LinkObject = ["type": "session_control", "name": "stop", "call_id": "control-only"]
        XCTAssertEqual(try state.receive(["type": "conversation.item.added", "item": stop]), [.remoteStop])
        XCTAssertEqual(state.admission.id, call.id)
        XCTAssertTrue(state.stopped)
    }

    func testCleanupNoticeAndConfirmedRetry() throws {
        let call = create(room)
        let notice = try LinkEndNotice(call: call, thread: room.thread, now: call.start)
        XCTAssertEqual(notice.request.path, "/voice/end-call")
        let object = try LinkWire.object(notice.request.body)
        XCTAssertTrue((object["call_started_at"] as? String)?.hasSuffix(".000Z") == true)
        XCTAssertTrue((object["call_ended_at"] as? String)?.hasSuffix(".001Z") == true)
        XCTAssertEqual(object["thread_id"] as? String, room.thread)
        XCTAssertEqual(object["call_id"] as? String, call.id)
        let ok = LinkReply(status: 200, headers: [], body: try LinkWire.encode(["ok": true, "result": ["ok": true]]))
        XCTAssertTrue(LinkEndNotice.confirmed(ok))
        XCTAssertFalse(LinkEndNotice.confirmed(LinkReply(status: 200, headers: [],
                                                         body: try LinkWire.encode(["ok": 1, "result": ["ok": true]]))))
        var queue = LinkEndQueue()
        queue.failed(notice, status: nil)
        XCTAssertTrue(queue.paused)
        XCTAssertNil(queue.next(scope: "other", now: notice.end))
        let retry = try XCTUnwrap(queue.next(scope: call.scope, now: notice.end))
        XCTAssertEqual(retry.body, notice.body)
        let different = try LinkEndNotice(call: call, thread: nil, now: call.start.addingTimeInterval(2))
        queue.confirmed(different)
        XCTAssertTrue(queue.paused)
        queue.confirmed(retry)
        XCTAssertFalse(queue.paused)
        queue.failed(notice, status: 403)
        XCTAssertNil(queue.next(scope: call.scope, now: notice.end))
        XCTAssertFalse(queue.paused)
        XCTAssertEqual(queue.resolution, .clientRefusal)
        var restored = LinkEndQueue()
        restored.restorePause()
        restored.confirmed(notice)
        XCTAssertTrue(restored.paused)
        restored.explicitResume()
        XCTAssertFalse(restored.paused)
        queue.explicitResume()
        XCTAssertFalse(queue.paused)
    }

    func testRetryExhaustionExpiryAndLimit() throws {
        let call = create()
        let single = try LinkEndNotice(call: call, thread: nil, now: call.start)
        var queue = LinkEndQueue()
        queue.failed(single, status: 500)
        for _ in 1...3 {
            let next = try XCTUnwrap(queue.next(scope: call.scope, now: single.end))
            queue.failed(next, status: nil)
        }
        XCTAssertNil(queue.next(scope: call.scope, now: single.end))
        XCTAssertFalse(queue.paused)
        XCTAssertEqual(queue.resolution, .exhausted)
        for _ in 1...5 {
            queue.failed(try LinkEndNotice(call: create(), thread: nil, now: call.start), status: 503)
        }
        XCTAssertEqual(queue.pending.count, 4)
        XCTAssertEqual(queue.resolution, .evicted)
        queue.expire(at: single.end.addingTimeInterval(600))
        XCTAssertTrue(queue.pending.isEmpty)
        XCTAssertFalse(queue.paused)
        XCTAssertEqual(queue.resolution, .expired)
    }

    func testVideoAdmissionAndAnswerBounds() throws {
        let call = create(room)
        let offer = Data([6, 7])
        let payload = try LinkWire.object(call.video(offer: offer, cosmos: false).body)
        XCTAssertEqual(payload["thread_id"] as? String, room.thread)
        XCTAssertEqual(payload["call_media_type"] as? String, "video")
        XCTAssertNil(payload["screen"])
        XCTAssertNil(payload["device"])
        for size in [0, 1, 16_384, 16_385] {
            let answer = Data(count: size)
            let json: LinkObject = ["ok": true, "result": ["payload_b64": answer.base64EncodedString()]]
            let reply = LinkReply(status: 200, headers: [], body: try LinkWire.encode(json))
            if size == 0 || size > 16_384 { XCTAssertThrowsError(try LinkAdmission.videoAnswer(reply)) }
            else { XCTAssertEqual(try LinkAdmission.videoAnswer(reply), answer) }
        }
    }

    @MainActor func testDuplexStartPrecedesHeadersAndSplitCaptions() async throws {
        let call = create(room)
        let peer = LinkTestService()
        var received = [LinkVoiceEvent]()
        var admitted = false
        let pipe = LinkVoicePipe(call: call, mux: peer.mux)
        pipe.onAdmission = { admitted = true }
        pipe.onEvent = { received.append($0) }
        pipe.send(Data([1, 0]))
        let ready = try LinkWire.line(session(call))
        peer.handle = { [weak peer] request in
            guard let peer else { return }
            if request.kind == 2 {
                XCTAssertEqual(request.path, "/voice/realtime?call_id=" + call.id)
                XCTAssertTrue(request.body.isEmpty)
                XCTAssertFalse(request.closed)
                return
            }
            guard request.kind == 4 else { return }
            XCTAssertTrue(admitted)
            var lines = LinkLines()
            let initial = try lines.read(request.body).map(LinkWire.object)
            XCTAssertEqual(initial.count, 2)
            XCTAssertEqual(initial.first?["type"] as? String, "hatch.voice.call.start")
            XCTAssertEqual(initial.first?["thread_id"] as? String, self.room.thread)
            XCTAssertNil(initial.first?["device"])
            XCTAssertNil(initial.first?["screen"])
            XCTAssertEqual(initial.last?["type"] as? String, "hatch.voice.capability.offer")
            let speech = try LinkWire.line(["type": "conversation.item.input_audio_transcription.completed",
                                            "item_id": "a", "transcript": "青空"])
            let split = try XCTUnwrap(speech.firstIndex(of: 0xe9)) + 1
            try peer.send(request.stream, status: 200, body: ready + speech.prefix(split))
            try peer.send(request.stream, body: speech.dropFirst(split), end: true)
        }
        try await pipe.run(greeting: false)
        XCTAssertEqual(received, [.ready, .transcript(id: "a", text: "青空")])
        pipe.stop()
        peer.mux.close()
    }

    @MainActor func testLostAdmissionAndEarlyFailure() async throws {
        for code in [200, 403, 0] {
            let peer = LinkTestService()
            let pipe = LinkVoicePipe(call: create(), mux: peer.mux)
            var admitted = false
            pipe.onAdmission = { admitted = true }
            pipe.onEvent = { _ in XCTFail("unexpected media") }
            peer.handle = { [weak peer] req in
                guard req.kind == 4 else { return }
                if code == 0 { throw LinkFailure.closed }
                try peer?.send(req.stream, status: code, end: true)
            }
            do { try await pipe.run(greeting: false); XCTFail() } catch {}
            XCTAssertTrue(admitted)
            pipe.stop()
            peer.mux.close()
        }
    }
}
