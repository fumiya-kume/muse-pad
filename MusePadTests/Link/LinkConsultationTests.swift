import Foundation
import XCTest
@testable import MusePad

final class LinkConsultationTests: XCTestCase {
    @MainActor func testOnlyChosenTextAndRouteLeaveTheDeviceAndPrivateReplyCannotReplay() async throws {
        for room in [LinkDestination.main, LinkDestination(name: "Other", id: UUID())] {
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "unit")
            let replay = LinkChatReplay()
            let request = LinkConsultation(owner: "owner", destination: room, text: "A question", visible: { true })
            var subscription: UInt64?
            var receipt: LinkObject = ["message_id": "question", "is_thread": room.id != nil]
            receipt["session_id"] = room.thread
            var answer: LinkObject = ["type": "event", "event": "message.assistant",
                "payload": ["id": "answer", "parent_message_id": "question", "content": "A reply"]]
            answer["session_id"] = room.thread
            peer.handle = { [weak peer] frame in
                guard let peer, frame.kind == 2 else { return }
                let json = try LinkWire.object(frame.body)
                XCTAssertEqual(json["session_id"] as? String, room.thread)
                if frame.path == "/chat/subscribe" {
                    subscription = frame.stream
                    XCTAssertEqual(json.count, room.id == nil ? 0 : 1)
                    try peer.send(frame.stream, status: 200)
                } else {
                    XCTAssertEqual(frame.path, "/chat/stream")
                    XCTAssertEqual(json.count, room.id == nil ? 3 : 4)
                    XCTAssertEqual(json["message"] as? String, "A question")
                    XCTAssertEqual(json["device_id"] as? String, "unit")
                    XCTAssertEqual(json["output_modality"] as? String, "text")
                    XCTAssertNil(json["items"])
                    XCTAssertNil(json["owner"])
                    XCTAssertNil(json["call_id"])
                    try peer.send(XCTUnwrap(subscription), body: LinkWire.line(answer), end: true)
                    try peer.send(frame.stream, status: 200, body: LinkWire.encode(receipt), end: true)
                }
            }
            await request.deliver(using: client, replay: replay, authorized: { true })
            XCTAssertEqual(request.outcome, .accepted("A reply"))
            await request.deliver(using: client, replay: replay, authorized: { true })
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map(\.path), ["/chat/subscribe", "/chat/stream"])

            receipt["message_id"] = "later"
            var ordinary = replay.turn(room, receipt: try LinkReceipt(receipt, destination: room))
            answer["payload"] = ["id": "answer", "parent_message_id": "later", "content": "Private reply"]
            try ordinary.receive(XCTUnwrap(LinkChatEvent(try LinkWire.line(answer))))
            XCTAssertTrue(ordinary.rows.isEmpty)
            answer["payload"] = ["id": "new", "parent_message_id": "later", "content": "New ordinary reply"]
            try ordinary.receive(XCTUnwrap(LinkChatEvent(try LinkWire.line(answer))))
            XCTAssertEqual(ordinary.rows.map(\.text), ["New ordinary reply"])
        }
    }

    @MainActor func testLossOfAuthorizationOrVisibilityBeforeHandoffPreventsPosting() async throws {
        for stage in ["hidden", "denied", "revoked", "interrupted", "cancelled"] {
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "unit")
            var visible = stage != "hidden"
            var permission = stage != "denied"
            let request = LinkConsultation(owner: "owner", destination: .main, text: "Test", visible: { visible })
            peer.handle = { [weak peer] frame in
                guard let peer, frame.kind == 2 else { return }
                if frame.path == "/chat/subscribe" {
                    switch stage {
                    case "revoked": permission = false
                    case "interrupted":
                        visible = false
                        XCTAssertFalse(request.permitted)
                        visible = true
                    case "cancelled": request.cancel()
                    default: XCTFail(stage)
                    }
                    try peer.send(frame.stream, status: 200)
                } else {
                    XCTFail("A stale decision reached the service")
                    try peer.send(frame.stream, status: 403, end: true)
                }
            }
            await request.deliver(using: client, replay: LinkChatReplay(), authorized: { permission })
            XCTAssertEqual(request.outcome, .notSent, stage)
            visible = true
            permission = true
            await request.deliver(using: client, replay: LinkChatReplay(), authorized: { true })
            let paths = peer.seen.filter { $0.kind == 2 }.map(\.path)
            XCTAssertEqual(paths, ["hidden", "denied"].contains(stage) ? [] : ["/chat/subscribe"], stage)
        }
    }

    @MainActor func testLostReceiptAndLostReplyNeverRetryOrExposeUnattributedReplies() async throws {
        for acknowledged in [true, false] {
            let room = LinkDestination(name: "Separate", id: UUID())
            let peer = LinkTestService()
            let replacement = LinkTestService()
            defer { peer.mux.close(); replacement.mux.close() }
            let replay = LinkChatReplay()
            let request = LinkConsultation(owner: "owner", destination: room, text: "Test", visible: { true })
            var subscription: UInt64?
            let thread = try XCTUnwrap(room.thread)
            let receipt: LinkObject = ["session_id": thread, "message_id": "first", "is_thread": true]
            peer.handle = { [weak peer] frame in
                guard let peer, frame.kind == 2 else { return }
                if frame.path == "/chat/subscribe" {
                    subscription = frame.stream
                    try peer.send(frame.stream, status: 200)
                } else if acknowledged {
                    try peer.send(frame.stream, status: 200, body: LinkWire.encode(receipt), end: true)
                    try peer.send(XCTUnwrap(subscription), end: true)
                } else {
                    try peer.reset(frame.stream)
                }
            }
            let api = LinkChatClient(mux: peer.mux, node: "unit")
            await request.deliver(using: api, replay: replay, authorized: { true })
            XCTAssertEqual(request.outcome, acknowledged ? .accepted(nil) : .unconfirmed)
            let next = LinkChatClient(mux: replacement.mux, node: "unit")
            await request.deliver(using: next, replay: replay, authorized: { true })
            XCTAssertTrue(replacement.seen.isEmpty)
            let later = try LinkReceipt(["session_id": thread, "message_id": "later", "is_thread": true],
                                        destination: room)
            var ordinary = replay.turn(room, receipt: later)
            var event: LinkObject = ["type": "event", "event": "message.assistant", "session_id": thread,
                                     "payload": ["id": "stray", "content": "Private reply"]]
            try ordinary.receive(XCTUnwrap(LinkChatEvent(try LinkWire.line(event))))
            XCTAssertTrue(ordinary.rows.isEmpty)
            event["payload"] = ["id": "other", "content": "New reply", "parent_message_id": "later"]
            try ordinary.receive(XCTUnwrap(LinkChatEvent(try LinkWire.line(event))))
            XCTAssertEqual(ordinary.rows.map(\.text), ["New reply"])
        }
    }

    @MainActor func testCallDuringUploadStopsAllSubsequentChunksAndSealsTheRequest() async throws {
        let peer = LinkTestService()
        defer { peer.mux.close() }
        // The limit on the owner's UTF-8 text is independent of the
        // transport threshold, which includes the JSON envelope.
        let text = String(repeating: "x", count: 65_536)
        let body = try LinkPost(destination: .main, text: text).request(node: "unit").body
        XCTAssertGreaterThan(body.count, 65_536)
        let request = LinkConsultation(owner: "owner", destination: .main, text: text, visible: { true })
        peer.handle = { [weak peer] frame in
            if frame.path == "/chat/subscribe" {
                try peer?.send(frame.stream, status: 200)
            } else if frame.path == "/chat/stream" {
                XCTAssertTrue(frame.body.isEmpty)
                XCTAssertFalse(frame.closed)
                if frame.closed { try peer?.reset(frame.stream) }
            } else if frame.kind == 4 {
                request.cancel()
                if frame.closed { try peer?.reset(frame.stream) }
            }
        }
        let api = LinkChatClient(mux: peer.mux, node: "unit")
        await request.deliver(using: api, replay: LinkChatReplay(), authorized: { true })
        XCTAssertEqual(request.outcome, .unconfirmed)
        XCTAssertFalse(request.permitted)
        XCTAssertEqual(peer.seen.filter { $0.kind == 4 }.map { $0.body.count }, [16_384])
        let first = try XCTUnwrap(peer.seen.first { $0.kind == 4 }?.body)
        XCTAssertNotNil(first.range(of: Data(#""message":""#.utf8)))
        XCTAssertEqual(Data(first.suffix(16_000)), Data(text.utf8.prefix(16_000)))
        XCTAssertFalse(peer.seen.contains { $0.kind == 4 && $0.closed })
        XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
    }
}

extension LinkConsultationTests {
    @MainActor func testCallAfterASingleEnvelopeCannotRecallItOrAuthorizeARetry() async throws {
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let text = String(repeating: "x", count: 50_000)
        let request = LinkConsultation(owner: "owner", destination: .main, text: text, visible: { true })
        peer.handle = { [weak peer] frame in
            guard let peer, frame.kind == 2 else { return }
            if frame.path == "/chat/subscribe" { try peer.send(frame.stream, status: 200) }
            else {
                XCTAssertEqual(frame.path, "/chat/stream")
                XCTAssertTrue(frame.closed)
                XCTAssertEqual(try LinkWire.object(frame.body)["message"] as? String, text)
                request.cancel()
                try peer.reset(frame.stream)
            }
        }
        let api = LinkChatClient(mux: peer.mux, node: "unit")
        let replay = LinkChatReplay()
        await request.deliver(using: api, replay: replay, authorized: { true })
        XCTAssertEqual(request.outcome, .unconfirmed)
        XCTAssertFalse(request.permitted)
        await request.deliver(using: api, replay: replay, authorized: { true })
        XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
        XCTAssertFalse(peer.seen.contains { $0.kind == 4 })
    }

    @MainActor func testMainAfterLostConsultationRequiresTheCurrentParentOrTaskEvenAfterOwnerEcho() async throws {
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let replay = LinkChatReplay()
        let client = LinkChatClient(mux: peer.mux, node: "unit")
        let request = LinkConsultation(owner: "owner", destination: .main, text: "Question", visible: { true })
        peer.handle = { [weak peer] frame in
            guard let peer, frame.kind == 2 else { return }
            if frame.path == "/chat/subscribe" { try peer.send(frame.stream, status: 200) }
            else { try peer.reset(frame.stream) }
        }
        await request.deliver(using: client, replay: replay, authorized: { true })
        XCTAssertEqual(request.outcome, .unconfirmed)
        let next = try LinkReceipt(["message_id": "now", "is_thread": false], destination: .main)
        var turn = replay.turn(.main, receipt: next)
        func event(_ name: String, _ body: LinkObject) throws -> LinkChatEvent {
            try XCTUnwrap(LinkChatEvent(LinkWire.line(["type": "event", "event": name, "payload": body])))
        }
        let owner = try event("message.user", ["id": "now", "task_id": "new-task", "content": "Ordinary"])
        let delayed = try event("message.assistant", ["id": "late", "content": "Unattributed"])
        try turn.receive(owner)
        try turn.receive(delayed)
        try turn.receive(event("message.assistant", ["id": "earlier", "parent_message_id": "prior",
                                                      "content": "Belongs to a different question"]))
        XCTAssertTrue(turn.rows.isEmpty)
        try turn.receive(event("message.assistant", ["id": "related", "task_id": "new-task", "content": "Same task"]))
        try turn.receive(event("message.assistant", ["id": "direct", "parent_message_id": "now", "content": "Direct"]))
        try turn.receive(event("message.assistant", ["id": "direct", "content": "Updated"]))
        XCTAssertEqual(turn.rows.map(\.text), ["Same task", "Updated"])

        // A prior interruption in Main cannot constrain a separate thread.
        let side = LinkDestination(name: "Elsewhere", id: UUID())
        let receipt = try LinkReceipt(["message_id": "other", "is_thread": true,
                                       "session_id": XCTUnwrap(side.thread)], destination: side)
        var unrelated = replay.turn(side, receipt: receipt)
        try unrelated.receive(event("message.assistant", ["id": "side", "content": "Implicit",
                                                           "session_id": XCTUnwrap(side.thread)]))
        XCTAssertEqual(unrelated.rows.map(\.text), ["Implicit"])

        // Ordinary Main sessions keep their existing owner-bound implicit replies.
        var fresh = LinkChatReplay().turn(.main, receipt: next)
        try fresh.receive(owner)
        try fresh.receive(delayed)
        XCTAssertEqual(fresh.rows.map(\.text), ["Unattributed"])
    }
}

extension LinkConsultationTests {
    @MainActor func testEmptyCompletionOrExhaustedReplayStorageStillProtectsMain() async throws {
        for empty in [true, false] {
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let replay = empty ? LinkChatReplay() : LinkChatReplay(referenceLimit: 0)
            let api = LinkChatClient(mux: peer.mux, node: "unit")
            let request = LinkConsultation(owner: "owner", destination: .main, text: "Question", visible: { true })
            var stream: UInt64?
            peer.handle = { [weak peer] frame in
                guard let peer, frame.kind == 2 else { return }
                if frame.path == "/chat/subscribe" {
                    stream = frame.stream
                    try peer.send(frame.stream, status: 200)
                } else {
                    let event: LinkObject
                    if empty {
                        event = ["type": "event", "event": "task.status",
                                 "payload": ["parent_message_id": "private", "status": "completed"]]
                    } else {
                        event = ["type": "event", "event": "message.assistant", "payload": [
                            "parent_message_id": "private", "id": "answer", "content": "Private"]]
                    }
                    try peer.send(XCTUnwrap(stream), body: LinkWire.line(event), end: true)
                    try peer.send(frame.stream, status: 200, body: LinkWire.encode([
                        "message_id": "private", "is_thread": false]), end: true)
                }
            }
            await request.deliver(using: api, replay: replay, authorized: { true })
            XCTAssertEqual(request.outcome, .accepted(empty ? nil : "Private"))
            let receipt = try LinkReceipt(["message_id": "next", "is_thread": false], destination: .main)
            var current = replay.turn(.main, receipt: receipt)
            let echo = try LinkWire.line(["type": "event", "event": "message.user", "payload": ["id": "next"]])
            let late = try LinkWire.line(["type": "event", "event": "message.assistant",
                                          "payload": ["id": "answer", "content": "Private"]])
            try current.receive(XCTUnwrap(LinkChatEvent(echo)))
            try current.receive(XCTUnwrap(LinkChatEvent(late)))
            XCTAssertTrue(current.rows.isEmpty)
        }
    }
}

extension LinkConsultationTests {
    @MainActor private func consultSide(_ replay: LinkChatReplay) async throws -> LinkDestination {
        let room = LinkDestination(name: "Separate", id: UUID())
        let thread = try XCTUnwrap(room.thread)
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let api = LinkChatClient(mux: peer.mux, node: "unit", history: replay)
        let question = LinkConsultation(owner: "owner", destination: room, text: "Question", visible: { true })
        var subscribed: UInt64?
        peer.handle = { [weak peer] request in
            guard let peer, request.kind == 2 else { return }
            if request.path == "/chat/subscribe" {
                subscribed = request.stream
                try peer.send(request.stream, status: 200)
            } else {
                let answer: LinkObject = ["type": "event", "event": "delta.message_done", "session_id": thread,
                    "payload": ["id": "private", "parent_message_id": "question",
                                "task_id": "private-task", "display_text": "Private"]]
                try peer.send(XCTUnwrap(subscribed), body: LinkWire.line(answer), end: true)
                try peer.send(request.stream, status: 200, body: LinkWire.encode([
                    "is_thread": true, "session_id": thread, "message_id": "question"]), end: true)
            }
        }
        await question.deliver(using: api, replay: replay, authorized: { true })
        XCTAssertEqual(question.outcome, .accepted("Private"))
        return room
    }

    @MainActor func testSideConsultationCannotEnterOrdinaryMainCaptionsOrSpeechAfterTheOwnerEcho() async throws {
        func event(_ name: String, _ body: LinkObject) throws -> LinkChatEvent {
            try XCTUnwrap(LinkChatEvent(LinkWire.line(["type": "event", "event": name, "payload": body])))
        }
        for (replay, overflow) in [(LinkChatReplay(), false), (LinkChatReplay(referenceLimit: 0), true),
                                   (LinkChatReplay(byteLimit: 1), true)] {
            let side = try await consultSide(replay)
            XCTAssertEqual(replay.consultationFilter(for: .main).incompleteSides, overflow)
            let receipt = try LinkReceipt(["message_id": "current", "is_thread": false], destination: .main)
            var turn = replay.turn(.main, receipt: receipt)
            let owner = try event("message.user", ["id": "current"])
            let delayed = try event("message.assistant", ["id": "assistant-msg-private", "content": "Private"])
            try turn.receive(owner)
            try turn.receive(delayed)
            try turn.receive(event("delta.text_append", ["id": "private", "text": "Late suffix"]))
            try turn.receive(event("task.status", ["task_id": "private-task", "status": "failed"]))
            try turn.receive(event("delta.message_start", ["id": "sibling", "task_id": "private-task"]))
            try turn.receive(event("message.assistant", ["id": "assistant-msg-sibling", "content": "Late sibling"]))
            try turn.receive(event("message.assistant", ["id": "private", "task_id": "revealed-later",
                                                          "content": "Late task"]))
            try turn.receive(event("message.assistant", ["id": "another-sibling", "task_id": "revealed-later",
                                                          "content": "Hidden sibling"]))
            try turn.receive(event("message.assistant", ["id": "another-sibling", "content": "Hidden update"]))
            XCTAssertTrue(turn.rows.isEmpty)
            try turn.receive(event("message.assistant", ["id": "normal", "is_thread": false, "content": "Current"]))
            try turn.receive(event("message.assistant", ["id": "another", "session_id": "main", "content": "Next"]))
            XCTAssertEqual(turn.rows.map(\.text), ["Current", "Next"])

            let audio = LinkTestService()
            defer { audio.mux.close() }
            audio.handle = { [weak audio] frame in
                guard frame.kind == 2 else { return }
                try audio?.send(frame.stream, status: 200, body: Data([1]), end: true)
            }
            var spoken = [String]()
            let api = LinkChatClient(mux: audio.mux, node: "unit", history: replay)
            await api.speak(turn.rows, authorized: { true }) { _, text in spoken.append(text) }
            XCTAssertEqual(spoken, ["Current", "Next"])
            XCTAssertEqual(audio.seen.filter { $0.kind == 2 }.map(\.path),
                           ["normal", "another"].map { "/api/voice/tts-stream?message_id=" + $0 })

            // A positive route is independent of an ID used elsewhere.
            try turn.receive(event("message.assistant", ["id": "private", "is_thread": false, "content": "Main"]))
            try turn.receive(delayed)
            XCTAssertEqual(turn.rows.map(\.text), ["Current", "Next", "Main"])
            var otherOwner = LinkChatReplay().turn(.main, receipt: receipt)
            try otherOwner.receive(owner)
            try otherOwner.receive(delayed)
            XCTAssertEqual(otherOwner.rows.map(\.text), ["Private"])

            if !overflow {
                try turn.receive(event("message.assistant", ["id": "new", "content": "Unrelated"]))
                XCTAssertEqual(turn.rows.last?.text, "Unrelated")
                let call = LinkAdmission(scope: "owner", node: "unit", destination: side)
                var same = LinkSupplementRows(call, consultations: replay.consultationFilter(for: side))
                let alias = try event("message.assistant", ["id": "assistant-msg-private",
                    "session_id": XCTUnwrap(side.thread), "content": "Private"])
                XCTAssertNil(try same.receive(alias))
            }
        }
    }
}

extension LinkConsultationTests {
    @MainActor private func followMain(_ replay: LinkChatReplay, events: Data) async throws -> [LinkVoiceEvent] {
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let api = LinkChatClient(mux: peer.mux, node: "unit", history: replay)
        let call = LinkAdmission(scope: "owner", node: "unit", destination: .main)
        let current = try LinkWire.line(["type": "event", "event": "message.assistant", "payload": [
            "id": "now", "session_id": "main", "content": "Current"]])
        var stream: UInt64 = 0
        peer.handle = { [weak peer] request in
            guard let peer, request.kind == 2 else { return }
            stream = request.stream
            XCTAssertEqual(request.path, "/chat/subscribe")
            try peer.send(stream, status: 200, body: events + current)
        }
        var output = [LinkVoiceEvent]()
        // Bound a regression that suppresses the final positive marker
        // as well as the delayed private rows.
        let deadline = Task { @MainActor [weak peer] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            peer?.mux.close()
        }
        defer { deadline.cancel() }
        await LinkSupplement.follow(api, call: call, wait: { throw CancellationError() }) { update in
            output.append(update)
            if case .supplemental("now", _) = update {
                do { try peer.send(stream, end: true) }
                catch { XCTFail("Could not end the current caption stream") }
            }
        }
        return output
    }

    @MainActor func testMainSupplementOnANewConnectionExcludesDelayedSideNotesEvenAtCapacity() async throws {
        for replay in [LinkChatReplay(), LinkChatReplay(referenceLimit: 1), LinkChatReplay(byteLimit: 0)] {
            _ = try await consultSide(replay)
            let late = try LinkWire.line(["type": "event", "event": "message.assistant", "payload": [
                "id": "assistant-msg-private", "content": "Private"]])
            let sibling = try LinkWire.line(["type": "event", "event": "message.assistant", "payload": [
                "id": "sibling", "task_id": "private-task", "content": "Later"]])
            let explicit = try LinkWire.line(["type": "event", "event": "message.assistant", "payload": [
                "id": "private", "is_thread": false, "content": "Explicit Main"]])
            let output = try await followMain(replay, events: late + sibling + explicit + late)
            XCTAssertEqual(output, [.supplemental(id: "private", text: "Explicit Main"),
                                    .supplemental(id: "now", text: "Current")])
        }
    }
}

extension LinkConsultationTests {
    @MainActor func testLateSideTaskBindingsCarryFromMainToCallCaptionsAndBack() async throws {
        for replay in [LinkChatReplay(), LinkChatReplay(referenceLimit: 2)] {
            let side = try await consultSide(replay)
            let thread = try XCTUnwrap(side.thread)
            let alias = try LinkWire.line(["type": "event", "event": "message.assistant",
                "session_id": thread, "payload": ["id": "assistant-msg-private",
                "task_id": "delayed", "content": "Late side correction"]])
            let first = try LinkWire.line(["type": "event", "event": "message.assistant", "payload": [
                "id": "public", "is_thread": false, "parent_message_id": "first", "content": "Ordinary"]])
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "unit")
            peer.handle = { [weak peer] request in
                if request.path == "/chat/subscribe" {
                    try peer?.send(request.stream, status: 200, body: alias + first)
                }
            }
            let stream = try await client.subscribe(.main)
            try peer.send(stream.stream.id, end: true)
            let receipt = try LinkReceipt(["message_id": "first"], destination: .main)
            let response = try await client.replies(replay.turn(.main, receipt: receipt),
                                                    stream: stream, replay: replay) { _ in }
            XCTAssertEqual(response.rows.map(\.text), ["Ordinary"])

            let sibling = try LinkWire.line(["type": "event", "event": "message.assistant", "payload": [
                "id": "sibling", "task_id": "delayed", "content": "Private sibling"]])
            let status = try LinkWire.line(["type": "event", "event": "task.status", "session_id": thread,
                "payload": ["message_id": "private", "task_id": "from-caption", "status": "completed"]])
            let output = try await followMain(replay, events: sibling + status)
            XCTAssertEqual(output, [.supplemental(id: "now", text: "Current")])

            let later = try LinkReceipt(["message_id": "second"], destination: .main)
            var next = replay.turn(.main, receipt: later)
            func event(_ name: String, _ payload: LinkObject) throws -> LinkChatEvent {
                try XCTUnwrap(LinkChatEvent(LinkWire.line(["type": "event", "event": name, "payload": payload])))
            }
            try next.receive(event("message.user", ["id": "second"]))
            try next.receive(event("message.assistant", ["id": "assistant-msg-sibling", "content": "Late"]))
            try next.receive(event("message.assistant", ["id": "more", "task_id": "from-caption", "content": "Later"]))
            XCTAssertTrue(next.rows.isEmpty)
            try next.receive(event("message.assistant", ["id": "current", "session_id": "main", "content": "Public"]))
            XCTAssertEqual(next.rows.map(\.text), ["Public"])
        }
    }
}
