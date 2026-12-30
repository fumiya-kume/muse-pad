import XCTest
import Foundation
@testable import MusePad

final class LinkChatTests: XCTestCase {
    func testConsentDestinationAndCorruptBook() throws {
        var book = LinkChatBook()
        let draft = try book.proposed("  Quiet corner  ")
        XCTAssertEqual(book.all.count, 1)
        XCTAssertEqual(draft.name, "Quiet corner")
        XCTAssertThrowsError(try book.proposed("MAIN CHAT"))
        XCTAssertThrowsError(try book.proposed("メイン"))
        XCTAssertThrowsError(try book.proposed("x\ny"))
        try book.insert(draft, select: true)
        XCTAssertThrowsError(try book.proposed("Quiet corner"))
        let current = try book.active()
        try book.choose("メインチャット")
        XCTAssertEqual(try book.active(), .main)
        XCTAssertEqual(current.id, draft.id)
        let restored = LinkChatBook.restore(try JSONEncoder().encode(book))
        XCTAssertEqual(restored.all, book.all)
        var corrupt = LinkChatBook.restore(Data([1, 2]))
        XCTAssertThrowsError(try corrupt.active())
        XCTAssertThrowsError(try corrupt.choose("Main"))
        XCTAssertThrowsError(try corrupt.proposed("Another"))
        XCTAssertThrowsError(try corrupt.insert(draft, select: true))
        XCTAssertThrowsError(try corrupt.claimDeviceChat(UUID()))
        XCTAssertThrowsError(try corrupt.active())
    }

    func testVoiceItemAndDifferentSession() throws {
        let room = LinkDestination(name: "Side", id: UUID())
        let file = LinkAttachment(file: "voice_note.wav", mime: "audio/wav", bytes: Data([0, 1, 2]))
        let post = LinkPost(destination: room, text: "A note", voice: true, attachment: file)
        let body = try LinkWire.object(post.request(node: "test").body)
        XCTAssertEqual(body["session_id"] as? String, room.thread)
        XCTAssertEqual(body["output_modality"] as? String, "voice")
        XCTAssertEqual((body["items"] as? [LinkObject])?.compactMap { $0["type"] as? String }, ["text", "file"])
        XCTAssertThrowsError(try LinkReceipt(["message_id": "x", "session_id": "other", "is_thread": true],
                                             destination: room))
        XCTAssertThrowsError(try LinkAttachment(file: "v", mime: "audio/wav", bytes: Data()).item())
        let main = LinkPost(destination: .main, text: "Ready")
        XCTAssertNil(try LinkWire.object(main.request(node: "test").body)["session_id"])
    }

    private func event(_ name: String, _ body: LinkObject) throws -> LinkChatEvent {
        try XCTUnwrap(LinkChatEvent(LinkWire.encode(["type": "event", "event": name, "payload": body])))
    }

    func testUserBoundariesDescendantsAndRevisions() throws {
        let receipt = try LinkReceipt(["message_id": "owned"], destination: .main)
        var turn = LinkTurn(room: .main, receipt: receipt)
        try turn.receive(event("message.user", ["id": "owned", "content": "hello"]))
        try turn.receive(event("task.status", ["task_id": "t", "status": "working"]))
        try turn.receive(event("delta.text_append", ["id": "a", "text": "one", "seq": 4]))
        try turn.receive(event("delta.text_append", ["id": "a", "text": "repeat", "seq": 4]))
        XCTAssertEqual(turn.rows.first?.text, "one")
        try turn.receive(event("delta.message_done", ["id": "a", "seq": 5]))
        try turn.receive(event("message.assistant", ["id": "assistant-msg-a", "display_text": "1 [[hatch_widget:q]]", "seq": 1]))
        XCTAssertEqual(turn.rows.first?.text, "1 ")
        XCTAssertEqual(turn.rows.first?.server, "assistant-msg-a")
        try turn.receive(event("message.user", ["id": "different"]))
        try turn.receive(event("message.assistant", ["id": "wrong", "content": "unrelated"]))
        try turn.receive(event("message.assistant", ["id": "b", "parent_message_id": "a", "content": "two"]))
        try turn.receive(event("message.assistant", ["id": "foreign", "parent_message_id": "owned",
                                                     "session_id": "other", "content": "skip"]))
        XCTAssertEqual(turn.rows.map(\.text), ["1 ", "two"])
        XCTAssertNil(turn.settles)
        try turn.receive(event("task.status", ["task_id": "t", "status": "completed"]))
        XCTAssertNotNil(turn.settles)
        try turn.receive(event("message.assistant", ["id": "a", "display_text": "", "content": "old"]))
        XCTAssertEqual(turn.rows.first?.text, "")
    }

    func testStructuredCaptionsAndSuppression() {
        let parts: [LinkObject] = [["type": "text", "text": "first"],
                                   ["type": "text", "text": "hidden", "recipient": "commentary"]]
        let row: LinkObject = ["id": "x", "role": "assistant", "content": parts]
        XCTAssertEqual(LinkCaption.final(["transcript": ["messages": [row]]], id: "assistant-msg-x"), "first")
        XCTAssertEqual(LinkCaption.final(["metadata": ["is_commentary": true], "content": "hidden"], id: "x"), "")
        XCTAssertEqual(LinkCaption.clean("A\u{1}\t[[hatch_widget:clock]]B"), "A\tB")
        XCTAssertEqual(LinkCaption.clean("AB[[hatch_widget:unfinished"), "AB")
    }

    @MainActor func testBeforeAckAndTTSFallback() async throws {
        let peer = LinkTestService()
        var subscription: UInt64 = 0
        peer.handle = { [weak peer] request in
            guard let peer, request.kind == 2 else { return }
            switch request.path {
            case "/chat/subscribe":
                subscription = request.stream
                try peer.send(request.stream, status: 200)
            case "/chat/stream":
                let payload = ["id": "m/1", "content": "海", "reply_to_message_id": "u"]
                let event = try LinkWire.encode(["type": "event", "event": "message.assistant", "payload": payload])
                try peer.send(subscription, body: event, end: true)
                try peer.send(request.stream, status: 200, body: LinkWire.encode(["result": ["message_id": "u"]]), end: true)
            case "/api/voice/tts-stream?message_id=m%2F1":
                try peer.send(request.stream, status: 404, end: true)
            case "/voice/tts-stream?message_id=m%2F1":
                try peer.send(request.stream, status: 200, body: Data([42]), end: true)
            default: XCTFail()
            }
        }
        let api = LinkChatClient(mux: peer.mux, node: "test")
        let (receipt, channel) = try await api.post(LinkPost(destination: .main, text: "Hello"), creating: false)
        let turn = try await api.replies(LinkTurn(room: .main, receipt: receipt),
                                         stream: XCTUnwrap(channel), changed: { _ in })
        XCTAssertEqual(turn.rows.map(\.text), ["海"])
        let result = try await api.speech("m/1")
        XCTAssertEqual(result, Data([42]))
        peer.mux.close()
    }

    @MainActor func testFirstCreationPostAndLostAcknowledgement() async throws {
        let room = LinkDestination(name: "Example", id: UUID())
        let peer = LinkTestService()
        var posts = 0
        var subscriptions = 0
        peer.handle = { [weak peer] request in
            guard let peer, request.kind == 2 else { return }
            if request.path == "/chat/subscribe" {
                subscriptions += 1
                try peer.send(request.stream, status: posts == 0 ? 404 : 200, end: posts == 0)
            } else {
                posts += 1
                if posts == 2 { throw LinkFailure.closed }
                let result: LinkObject = ["message_id": "owner", "is_thread": true, "session_id": room.thread ?? ""]
                try peer.send(request.stream, status: 200, body: LinkWire.encode(result), end: true)
            }
        }
        let api = LinkChatClient(mux: peer.mux, node: "test")
        let draft = LinkPost(destination: room, text: "Initial")
        do { _ = try await api.post(draft, creating: false); XCTFail() } catch LinkFailure.http(404, _) {}
        XCTAssertEqual(posts, 0)
        let (_, channel) = try await api.post(draft, creating: true)
        channel?.stream.cancel()
        XCTAssertEqual(subscriptions, 3)
        XCTAssertEqual(posts, 1)
        do { _ = try await api.post(draft, creating: false); XCTFail() } catch LinkFailure.uncertain {}
        XCTAssertEqual(posts, 2)
    }
}
