import Foundation
import XCTest
@testable import MusePad

final class LinkChatReplayTests: XCTestCase {
    private func line(_ room: LinkDestination, _ name: String, _ payload: LinkObject) throws -> Data {
        var event: LinkObject = ["type": "event", "event": name, "payload": payload]
        event["session_id"] = room.thread
        return try LinkWire.line(event)
    }

    private func receipt(_ room: LinkDestination, user: String) throws -> LinkReceipt {
        try LinkReceipt(["message_id": user, "session_id": try XCTUnwrap(room.thread), "is_thread": true],
                        destination: room)
    }

    @MainActor private func subscription(_ client: LinkChatClient, peer: LinkTestService,
                                         room: LinkDestination, bytes: Data) async throws -> LinkChatClient.Subscription {
        peer.handle = { [weak peer] request in
            if request.path == "/chat/subscribe" {
                try peer?.send(request.stream, status: 200, body: bytes)
            }
        }
        return try await client.subscribe(room)
    }

    @MainActor private func completed(_ memory: LinkChatReplay, room: LinkDestination,
                                      user: String, events: Data) async throws -> LinkTurn {
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let client = LinkChatClient(mux: peer.mux, node: "unit")
        let channel = try await subscription(client, peer: peer, room: room, bytes: events)
        try peer.send(channel.stream.id, end: true)
        return try await client.replies(memory.turn(room, receipt: receipt(room, user: user)),
                                        stream: channel, replay: memory) { _ in }
    }

    @MainActor func testLongSideChatRetiresOldRowsAndTasksWithoutLosingFirstOrMultipleNewReplies() async throws {
        let memory = LinkChatReplay()
        let room = LinkDestination(name: "Side", id: UUID())
        for start in [0, 100, 200] {
            var events = Data()
            for number in start..<(start + 100) {
                events += try line(room, "message.assistant", ["id": "row-" + String(number),
                    "task_id": "task-" + String(number), "content": "Earlier"])
            }
            let prior = try await completed(memory, room: room, user: "turn-" + String(start), events: events)
            XCTAssertEqual(prior.rows.count, 100)
        }

        var events = try line(room, "message.assistant", ["id": "assistant-msg-row-0", "content": "Old"])
        events += try line(room, "task.status", ["task_id": "task-0", "status": "failed"])
        events += try line(room, "delta.message_start", ["id": "alias", "task_id": "task-1"])
        events += try line(room, "message.assistant", ["id": "assistant-msg-alias", "content": "Old"])
        events += try line(room, "message.assistant", ["id": "first", "content": "First"])
        events += try line(room, "message.assistant", ["id": "second", "content": "Second",
                                                       "reply_to_message_id": "current"])
        events += try line(room, "message.assistant", ["id": "third", "content": "Third",
                                                       "parent_message_id": "assistant-msg-first"])
        let current = try await completed(memory, room: room, user: "current", events: events)
        XCTAssertEqual(current.rows.map(\.text), ["First", "Second", "Third"])

        let audio = LinkTestService()
        defer { audio.mux.close() }
        audio.handle = { [weak audio] request in
            guard request.kind == 2 else { return }
            try audio?.send(request.stream, status: 200, body: Data([1]), end: true)
        }
        var spoken: [String] = []
        let client = LinkChatClient(mux: audio.mux, node: "unit")
        await client.speak(current.rows, authorized: { true }) { _, text in spoken.append(text) }
        XCTAssertEqual(spoken, ["First", "Second", "Third"])
        XCTAssertEqual(audio.seen.filter { $0.kind == 2 }.map(\.path),
                       ["first", "second", "third"].map { "/api/voice/tts-stream?message_id=" + $0 })

        let other = LinkDestination(name: "Side", id: UUID())
        for (scope, chat) in [(memory, other), (LinkChatReplay(), room)] {
            let new = try line(chat, "message.assistant", ["id": "row-0", "task_id": "task-0", "content": "Separate"])
            let reply = try await completed(scope, room: chat, user: "current", events: new)
            XCTAssertEqual(reply.rows.map(\.text), ["Separate"])
        }
    }

    @MainActor func testAnotherAuthorsLiveRowsStayExcludedAcrossOwnerEchoAndNextPost() async throws {
        let memory = LinkChatReplay()
        let room = LinkDestination(name: "Side", id: UUID())
        var events = try line(room, "message.user", ["id": "guest"])
        events += try line(room, "delta.message_start", ["id": "hidden", "task_id": "other-task"])
        events += try line(room, "message.user", ["id": "one"])
        events += try line(room, "message.assistant", ["id": "assistant-msg-hidden", "content": "Other reply"])
        events += try line(room, "task.status", ["task_id": "other-task", "status": "failed"])
        events += try line(room, "delta.message_start", ["id": "late", "task_id": "other-task"])
        events += try line(room, "message.assistant", ["id": "assistant-msg-late", "content": "Other reply"])
        events += try line(room, "delta.message_start", ["id": "detached", "parent_message_id": "guest"])
        events += try line(room, "delta.message_start", ["id": "first", "task_id": "my-task"])
        events += try line(room, "message.user", ["id": "guest-again"])
        events += try line(room, "message.assistant", ["id": "assistant-msg-first", "content": "My correction"])
        events += try line(room, "task.status", ["task_id": "my-task", "status": "completed"])
        events += try line(room, "message.assistant", ["id": "second", "parent_message_id": "one",
                                                       "content": "My second reply"])
        let first = try await completed(memory, room: room, user: "one", events: events)
        XCTAssertEqual(first.rows.map(\.text), ["My correction", "My second reply"])

        var next = try line(room, "task.status", ["task_id": "other-task", "status": "failed"])
        for key in ["hidden", "late", "detached"] {
            next += try line(room, "message.assistant", ["id": "assistant-msg-" + key, "content": "Stale"])
        }
        next += try line(room, "message.assistant", ["id": "fresh", "content": "Next reply"])
        let second = try await completed(memory, room: room, user: "two", events: next)
        XCTAssertEqual(second.rows.map(\.text), ["Next reply"])
    }

    @MainActor func testLateTaskOnAnExcludedAliasCannotAddSpeechOrFailTheNewTurn() async throws {
        for previousPost in [true, false] {
            let memory = LinkChatReplay()
            let room = LinkDestination(name: "Side", id: UUID())
            var events = Data()
            if previousPost {
                let old = try line(room, "message.assistant", ["id": "x", "content": "Earlier"])
                let initial = try await completed(memory, room: room, user: "earlier", events: old)
                XCTAssertEqual(initial.rows.map(\.text), ["Earlier"])
            } else {
                events += try line(room, "message.user", ["id": "guest"])
                events += try line(room, "delta.message_start", ["id": "x"])
            }
            events += try line(room, "message.user", ["id": "mine"])
            events += try line(room, "delta.message_start", ["id": "first", "task_id": "active",
                                                             "reply_to_message_id": "mine"])
            events += try line(room, "delta.text_append", ["id": "first", "text": "Draft"])
            events += try line(room, "message.assistant", ["id": "assistant-msg-x", "task_id": "late",
                                                           "content": "Earlier"])
            events += try line(room, "message.assistant", ["id": "y", "task_id": "late", "content": "Stale sibling"])
            events += try line(room, "message.assistant", ["id": "assistant-msg-y", "content": "Stale correction"])
            events += try line(room, "task.status", ["task_id": "late", "status": "failed"])
            // A duplicate of x cannot invalidate a known current task.
            events += try line(room, "message.assistant", ["id": "x", "task_id": "active", "content": "Stale"])
            events += try line(room, "message.assistant", ["id": "assistant-msg-first", "content": "Current"])
            events += try line(room, "message.assistant", ["id": "sibling", "task_id": "active", "content": "More"])
            events += try line(room, "task.status", ["task_id": "active", "status": "completed"])
            let current = try await completed(memory, room: room, user: "mine", events: events)
            XCTAssertEqual(current.rows.map(\.text), ["Current", "More"])

            let audio = LinkTestService()
            defer { audio.mux.close() }
            audio.handle = { [weak audio] request in
                guard request.kind == 2 else { return }
                try audio?.send(request.stream, status: 200, body: Data([1]), end: true)
            }
            var spoken = [String]()
            let client = LinkChatClient(mux: audio.mux, node: "unit")
            await client.speak(current.rows, authorized: { true }) { _, text in spoken.append(text) }
            XCTAssertEqual(spoken, ["Current", "More"])
            XCTAssertEqual(audio.seen.filter { $0.kind == 2 }.map(\.path), [
                "/api/voice/tts-stream?message_id=assistant-msg-first", "/api/voice/tts-stream?message_id=sibling"
            ])

            var next = try line(room, "task.status", ["task_id": "late", "status": "failed"])
            next += try line(room, "message.assistant", ["id": "y", "content": "Old"])
            next += try line(room, "message.assistant", ["id": "new", "content": "New"])
            let last = try await completed(memory, room: room, user: "again", events: next)
            XCTAssertEqual(last.rows.map(\.text), ["New"])
        }
    }

    @MainActor func testIncompleteReplayHistoryRequiresCurrentAncestryAndPreservesCorrectionsAndTaskSiblings() async throws {
        for memory in [LinkChatReplay(referenceLimit: 1), LinkChatReplay(byteLimit: 4)] {
            let room = LinkDestination(name: "Side", id: UUID())
            var history = try line(room, "message.assistant", ["id": "past", "content": "Old"])
            history += try line(room, "message.assistant", ["id": "overflow", "task_id": "old-work", "content": "Old"])
            let old = try await completed(memory, room: room, user: "one", events: history)
            XCTAssertEqual(old.rows.count, 2)

            var events = try line(room, "message.user", ["id": "two"])
            events += try line(room, "message.assistant", ["id": "overflow", "content": "Stale"])
            events += try line(room, "task.status", ["task_id": "old-work", "status": "failed"])
            events += try line(room, "delta.message_start", ["id": "first", "parent_message_id": "two",
                                                             "task_id": "fresh"])
            events += try line(room, "delta.text_append", ["id": "first", "text": "Initial"])
            events += try line(room, "delta.message_done", ["id": "first"])
            events += try line(room, "message.assistant", ["id": "assistant-msg-first", "content": "Corrected"])
            events += try line(room, "message.assistant", ["id": "second", "task_id": "fresh", "content": "Sibling"])
            events += try line(room, "message.assistant", ["id": "third", "parent_message_id": "first", "content": "Child"])
            let next = try await completed(memory, room: room, user: "two", events: events)
            XCTAssertEqual(next.rows.map(\.text), ["Corrected", "Sibling", "Child"])
            XCTAssertEqual(next.rows.first?.server, "assistant-msg-first")
            var later = memory.turn(room, receipt: try receipt(room, user: "three"))
            let stale = try line(room, "message.assistant", ["id": "first", "content": "Past correction"])
            try later.receive(XCTUnwrap(LinkChatEvent(stale)))
            XCTAssertTrue(later.rows.isEmpty)
        }
    }

    @MainActor func testDisconnectAndCancellationRetireFinalPartialAndTaskIDsBeforeNextReceipt() async throws {
        for partial in [true, false] {
            for disconnect in [true, false] {
                let room = LinkDestination(name: "Private", id: UUID())
                let first = try receipt(room, user: "one")
                let second = try receipt(room, user: "two")
                let memory = LinkChatReplay()
                let peer = LinkTestService()
                let client = LinkChatClient(mux: peer.mux, node: "test")
                let event = partial ? "delta.text_append" : "delta.message_done"
                let original = try line(room, event, ["id": "a", "text": "Shown once", "display_text": "Shown once",
                                                      "task_id": "work"])
                let stream = try await subscription(client, peer: peer, room: room, bytes: original)
                let displayed = expectation(description: "First reply is visible")
                let pending = Task { @MainActor in
                    try await client.replies(memory.turn(room, receipt: first), stream: stream, replay: memory) { value in
                        XCTAssertEqual(value.rows.map { $0.text }, ["Shown once"])
                        XCTAssertEqual(value.rows.first?.final, !partial)
                        XCTAssertEqual(value.settles == nil, partial)
                        // Another turn can be created before the old reader
                        // has even resumed from a lost network connection.
                        var next = memory.turn(room, receipt: second)
                        try next.receive(XCTUnwrap(LinkChatEvent(original)))
                        XCTAssertTrue(next.rows.isEmpty)
                        displayed.fulfill()
                    }
                }
                await fulfillment(of: [displayed], timeout: 2)
                if disconnect { peer.mux.close() } else { pending.cancel() }
                do { _ = try await pending.value; XCTFail("The old turn must not settle") }
                catch { XCTAssertTrue(error is LinkFailure || error is CancellationError) }
                peer.mux.close()

                let reconnected = LinkTestService()
                let next = LinkChatClient(mux: reconnected.mux, node: "test")
                var bytes = try line(room, "message.assistant", ["id": "assistant-msg-a", "content": "Replay"])
                bytes += try line(room, "task.status", ["task_id": "work", "status": "failed"])
                bytes += try line(room, "delta.message_start", ["id": "copy", "task_id": "work"])
                bytes += try line(room, "delta.text_append", ["id": "copy", "text": "Stale"])
                bytes += try line(room, "message.assistant", ["id": "assistant-msg-copy", "content": "Stale"])
                bytes += try line(room, "delta.text_append", ["id": "new", "text": "Draft"])
                bytes += try line(room, "delta.message_done", ["id": "new"])
                bytes += try line(room, "message.assistant", ["id": "assistant-msg-new", "content": "Corrected"])
                let channel = try await subscription(next, peer: reconnected, room: room, bytes: bytes)
                try reconnected.send(channel.stream.id, end: true)
                let final = try await next.replies(memory.turn(room, receipt: second), stream: channel,
                                                   replay: memory) { _ in }
                XCTAssertEqual(final.rows.map { $0.text }, ["Corrected"])
                XCTAssertEqual(final.rows.map { $0.server }, ["assistant-msg-new"])
                reconnected.handle = { [weak reconnected] request in
                    if request.kind == 2 {
                        XCTAssertEqual(request.path, "/api/voice/tts-stream?message_id=assistant-msg-new")
                        try reconnected?.send(request.stream, status: 200, body: Data([1]), end: true)
                    }
                }
                var spoken = [String]()
                await next.speak(final.rows, authorized: { true }) { _, text in spoken.append(text) }
                XCTAssertEqual(spoken, ["Corrected"])
                reconnected.mux.close()
            }
        }
    }

    @MainActor func testFailureInSameBatchRetiresOnlyMatchingOwnerAndThread() async throws {
        let room = LinkDestination(name: "Side", id: UUID())
        let other = LinkDestination(name: "Side", id: UUID())
        let memory = LinkChatReplay()
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let client = LinkChatClient(mux: peer.mux, node: "unit")
        let first = memory.turn(room, receipt: try receipt(room, user: "one"))
        var bytes = try line(room, "delta.message_start", ["id": "x"])
        bytes += try line(other, "message.assistant", ["id": "unrelated", "content": "Other"])
        bytes += try line(room, "task.status", ["task_id": "task", "status": "failed"])
        let channel = try await subscription(client, peer: peer, room: room, bytes: bytes)
        do {
            _ = try await client.replies(first, stream: channel, replay: memory) { _ in XCTFail("Failed batch") }
            XCTFail()
        } catch LinkFailure.refused {}

        let replacement = LinkChatReplay()
        for (store, thread, replayed) in [(memory, room, true), (memory, other, false), (replacement, room, false)] {
            var next = store.turn(thread, receipt: try receipt(thread, user: "two"))
            let old = try line(thread, "message.assistant", ["id": "assistant-msg-x", "content": "Earlier"])
            try next.receive(XCTUnwrap(LinkChatEvent(old)))
            XCTAssertEqual(next.rows.isEmpty, replayed)
            for key in ["unrelated", "task"] {
                let valid = try line(thread, "message.assistant", ["id": key, "content": "New", "parent_message_id": "two"])
                try next.receive(XCTUnwrap(LinkChatEvent(valid)))
            }
            XCTAssertEqual(next.rows.suffix(2).map { $0.key }, ["unrelated", "task"])
        }
    }

    @MainActor func testClosingRecorderDuringSubscriptionOrFirstChunkPreventsRemainingWrites() async throws {
        for duringSubscription in [true, false] {
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let api = LinkChatClient(mux: peer.mux, node: "unit")
            let item = LinkAttachment(file: "voice_note.wav", mime: "audio/wav", bytes: Data(count: 84_000))
            let post = LinkPost(destination: .main, text: "", voice: true, attachment: item)
            var visible = true
            peer.handle = { [weak peer] request in
                if request.path == "/chat/subscribe" {
                    if duringSubscription { visible = false }
                    try peer?.send(request.stream, status: 200)
                } else if request.kind == 4 {
                    visible = false
                    if request.closed { try peer?.send(request.stream, status: 403, end: true) }
                }
            }
            do {
                _ = try await api.post(post, creating: false, authorized: { true }, uploadAllowed: { visible })
                XCTFail("Stale composer was accepted")
            } catch {}
            XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, duringSubscription ? 0 : 1)
            XCTAssertEqual(peer.seen.filter { $0.kind == 4 }.map { $0.body.count },
                           duringSubscription ? [] : [16_384])
            XCTAssertFalse(peer.seen.contains { $0.kind == 4 && $0.closed })
        }
    }

    @MainActor func testSuccessfulVoiceNoteKeepsReplyWhenComposerClosesAfterUpload() async throws {
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let api = LinkChatClient(mux: peer.mux, node: "unit")
        let item = LinkAttachment(file: "voice_note.wav", mime: "audio/wav", bytes: Data([1, 2]))
        let post = LinkPost(destination: .main, text: "", voice: true, attachment: item)
        let answer = try line(.main, "message.assistant", ["id": "answer", "parent_message_id": "owner",
                                                          "content": "Answer"])
        var visible = true
        var response: UInt64?
        peer.handle = { [weak peer] request in
            guard let peer, request.kind == 2 else { return }
            switch request.path {
            case "/chat/subscribe":
                response = request.stream
                try peer.send(request.stream, status: 200)
            case "/chat/stream":
                XCTAssertEqual(try LinkWire.object(request.body)["output_modality"] as? String, "voice")
                visible = false
                try peer.send(try XCTUnwrap(response), body: answer, end: true)
                try peer.send(request.stream, status: 200, body: LinkWire.encode(["message_id": "owner"]), end: true)
            case "/api/voice/tts-stream?message_id=answer":
                try peer.send(request.stream, status: 200, body: Data([5]), end: true)
            default: XCTFail("Unexpected request")
            }
        }
        let (accepted, stream) = try await api.post(post, creating: false, authorized: { true },
                                                   uploadAllowed: { visible })
        let turn = LinkTurn(room: .main, receipt: accepted)
        let final = try await api.replies(turn, stream: XCTUnwrap(stream)) { _ in }
        XCTAssertFalse(visible)
        XCTAssertEqual(final.rows.map { $0.text }, ["Answer"])
        var spoken = [String]()
        await api.speak(final.rows, authorized: { true }) { bytes, text in
            XCTAssertEqual(bytes, Data([5]))
            spoken.append(text)
        }
        XCTAssertEqual(spoken, ["Answer"])
    }
}
