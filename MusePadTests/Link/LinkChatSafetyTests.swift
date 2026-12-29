import Foundation
import XCTest
@testable import MusePad

final class LinkChatSafetyTests: XCTestCase {
    private func event(_ type: String, _ row: LinkObject, room: LinkDestination = .main) throws -> LinkChatEvent {
        var envelope: LinkObject = ["type": "event", "event": type, "payload": row]
        envelope["session_id"] = room.thread
        return try XCTUnwrap(LinkChatEvent(LinkWire.encode(envelope)))
    }

    @MainActor func testSideChatAuthorBoundaryFiltersCaptionAndSpeech() async throws {
        let room = LinkDestination(name: "Study", id: UUID())
        let receipt = try LinkReceipt(["message_id": "me", "is_thread": true,
                                       "session_id": room.thread ?? ""], destination: room)
        var turn = LinkTurn(room: room, receipt: receipt)
        try turn.receive(event("message.user", ["id": "me", "content": "hello"], room: room))
        try turn.receive(event("message.user", ["id": "guest", "content": "other"], room: room))
        try turn.receive(event("message.assistant", ["id": "other", "content": "wrong"], room: room))
        XCTAssertTrue(turn.rows.isEmpty)
        try turn.receive(event("message.assistant", ["id": "right", "reply_to_message_id": "me",
                                                     "content": "welcome"], room: room))
        XCTAssertEqual(turn.ownerText, "hello")
        XCTAssertEqual(turn.rows.map(\.text), ["welcome"])
        let peer = LinkTestService()
        peer.handle = { [weak peer] request in
            try peer?.send(request.stream, status: 200, body: Data([77]), end: true)
        }
        var spoken = [String]()
        await LinkChatClient(mux: peer.mux, node: "test").speak(turn.rows, authorized: { true }) { bytes, text in
            XCTAssertEqual(bytes, Data([77]))
            spoken.append(text)
        }
        XCTAssertEqual(spoken, ["welcome"])
        XCTAssertEqual(peer.seen.map(\.path), ["/api/voice/tts-stream?message_id=right"])
        peer.mux.close()
    }

    @MainActor func testHiddenStartAppliesToDeltasAndPersistentAliasWithoutFlags() async throws {
        let receipt = try LinkReceipt(["message_id": "me"], destination: .main)
        var turn = LinkTurn(room: .main, receipt: receipt)
        let rows = try [
            event("message.user", ["id": "me"]),
            event("delta.message_start", ["id": "hidden", "metadata": ["is_commentary": true]]),
            event("delta.text_append", ["id": "hidden", "text": "never visible"]),
            event("delta.message_done", ["id": "hidden"]),
            event("message.assistant", ["id": "assistant-msg-hidden", "content": "still private"]),
            event("delta.message_start", ["id": "second", "recipient": "commentary"]),
            event("delta.text_append", ["id": "second", "text": "skip"]),
            event("delta.message_done", ["id": "second", "display_text": "", "content": "skip"]),
            event("message.assistant", ["id": "blank", "display_text": "", "content": "no fallback"])
        ]
        for row in rows {
            try turn.receive(row)
            XCTAssertTrue(turn.rows.allSatisfy { $0.text.isEmpty })
        }
        XCTAssertNotNil(turn.settles)
        let peer = LinkTestService()
        peer.handle = { _ in XCTFail(); throw LinkFailure.refused }
        await LinkChatClient(mux: peer.mux, node: "test").speak(turn.rows, authorized: { true }) { _, _ in XCTFail() }
        XCTAssertTrue(peer.seen.isEmpty)
        peer.mux.close()
    }

    func testPrivacySurvivesOldSequenceNumbersAndNestedCommentary() throws {
        let receipt = try LinkReceipt(["message_id": "mine"], destination: .main)
        var turn = LinkTurn(room: .main, receipt: receipt)
        try turn.receive(event("message.user", ["id": "mine"]))
        try turn.receive(event("delta.message_done", ["id": "first", "seq": 9, "display_text": "allowed"]))
        try turn.receive(event("delta.message_start", ["id": "late", "seq": 8, "recipient": "commentary"]))
        try turn.receive(event("delta.text_append", ["id": "late", "seq": 10, "text": "private"]))
        try turn.receive(event("delta.message_done", ["id": "late", "seq": 11]))
        let nested: LinkObject = ["role": "assistant", "id": "nested", "metadata": ["is_commentary": true]]
        try turn.receive(event("message.assistant", ["id": "assistant-msg-nested", "display_text": "private",
                                                     "transcript": ["messages": [nested]]]))
        try turn.receive(event("message.assistant", ["id": "nested", "content": "still hidden"]))
        try turn.receive(event("delta.message_start", ["id": "other", "parent_message_id": "guest"]))
        try turn.receive(event("delta.text_append", ["id": "other", "text": "foreign"]))
        try turn.receive(event("delta.message_done", ["id": "other"]))
        XCTAssertEqual(turn.rows.map(\.text), ["allowed"])
        XCTAssertNotNil(turn.settles)
    }

    func testOlderForeignParentExcludesNewerUnaddressedFragments() throws {
        let receipt = try LinkReceipt(["message_id": "mine"], destination: .main)
        var turn = LinkTurn(room: .main, receipt: receipt)
        try turn.receive(event("message.user", ["id": "mine"]))
        try turn.receive(event("delta.message_done", ["id": "safe", "seq": 25, "content": "mine"]))
        try turn.receive(event("delta.message_start", ["id": "guest-reply", "seq": 20,
                                                        "reply_to_message_id": NSNull(),
                                                        "parent_message_id": "other-user"]))
        try turn.receive(event("delta.text_append", ["id": "guest-reply", "seq": 26, "text": "foreign"]))
        XCTAssertEqual(turn.rows.map(\.text), ["mine"])
        try turn.receive(event("delta.message_done", ["id": "guest-reply", "seq": 27]))
        try turn.receive(event("message.assistant", ["id": "assistant-msg-guest-reply", "content": "foreign"]))
        XCTAssertEqual(turn.rows.map(\.text), ["mine"])
        XCTAssertNotNil(turn.settles)
    }

    @MainActor func testStaleSpeechCannotPlayAfterSwitchRoundTripOrCancellation() async {
        for mode in 0...3 {
            let peer = LinkTestService()
            var selected = "Main"
            var revision = UUID()
            let original = revision
            var outputs = [String]()
            var worker: Task<Void, Never>?
            peer.handle = { [weak peer] request in
                guard request.kind == 2 else { return }
                if mode == 2 {
                    worker?.cancel()
                } else {
                    selected = "Side"
                    revision = UUID()
                    if mode == 1 { selected = "Main"; revision = UUID() }
                }
                try peer?.send(request.stream, status: mode == 3 ? 404 : 200, body: Data([11]), end: true)
            }
            let api = LinkChatClient(mux: peer.mux, node: "test")
            let row = LinkChatRow(key: "1", server: "first", text: "first", final: true)
            worker = Task { @MainActor in
                await api.speak([row, row], authorized: { selected == "Main" && revision == original }) { _, text in
                    outputs.append(text)
                }
            }
            await worker?.value
            XCTAssertTrue(outputs.isEmpty)
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.count, 1)
            peer.mux.close()
        }
    }

    @MainActor func testAudioFailureStillAllowsCurrentCaptionAndLocalSpeech() async {
        let peer = LinkTestService()
        peer.handle = { [weak peer] request in
            try peer?.send(request.stream, status: 503, end: true)
        }
        let row = LinkChatRow(key: "key", server: "server", text: "caption", final: true)
        var played = [String]()
        await LinkChatClient(mux: peer.mux, node: "test").speak([row], authorized: { true }) { bytes, text in
            XCTAssertNil(bytes)
            played.append(text)
        }
        XCTAssertEqual(played, ["caption"])
        peer.mux.close()
    }

    @MainActor func testClosedOrResetSubscriptionNeverPostsIncludingFiles() async throws {
        for mode in 0...3 {
            let peer = LinkTestService()
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                if request.path != "/chat/subscribe" { XCTFail(); throw LinkFailure.closed }
                try peer.send(request.stream, status: mode == 3 ? 404 : 200, end: mode == 0 || mode == 3)
                if mode == 1 { try peer.send(request.stream, end: true) }
                if mode == 2 {
                    let reset = LinkProto.number(1, request.stream) + LinkProto.bytes(5, LinkProto.number(1, 1))
                    try peer.mux.receive(LinkProto.bytes(1, reset))
                }
            }
            let api = LinkChatClient(mux: peer.mux, node: "test")
            let file = LinkAttachment(file: "file.bin", mime: "application/octet-stream", bytes: Data(count: 70_000))
            let room = mode == 3 ? LinkDestination.main : LinkDestination(name: "new", id: UUID())
            let post = LinkPost(destination: room, text: "hello", attachment: file)
            do { _ = try await api.post(post, creating: true); XCTFail() } catch {}
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map(\.path), ["/chat/subscribe"])
            XCTAssertFalse(peer.seen.contains { $0.kind == 4 })
            peer.mux.close()
        }
    }

    func testDeviceChatCannotUseCreationExceptionTwice() throws {
        var book = LinkChatBook()
        let dedicated = UUID()
        XCTAssertTrue(try book.claimDeviceChat(dedicated))
        var restored = LinkChatBook.restore(try JSONEncoder().encode(book))
        XCTAssertFalse(try restored.claimDeviceChat(dedicated))
        let active = try restored.proposed("Study")
        try restored.insert(active, select: true)
        XCTAssertThrowsError(try restored.claimDeviceChat(XCTUnwrap(active.id)))
    }

    #if os(iOS)
    @MainActor func testSwitchForNextCallPreservesCurrentCaptionsOnlyUntilClose() {
        let bus = RoomBus()
        bus.lineDestination = "Main"
        bus.lines = [RoomLine(id: "one", speaker: .owner, text: "original")]
        bus.link.selection = "Side"
        bus.reconcileChatLines()
        XCTAssertTrue(bus.lines.isEmpty)
        bus.link.activeChat = "Side"
        bus.lines = [RoomLine(id: "two", speaker: .muse, text: "call caption")]
        bus.link.selection = "Main"
        bus.reconcileChatLines()
        XCTAssertEqual(bus.lines.map(\.text), ["call caption"])
        XCTAssertTrue(bus.priorLines(in: "Main").isEmpty)
        bus.link.activeChat = nil
        bus.reconcileChatLines()
        XCTAssertTrue(bus.lines.isEmpty)
        XCTAssertEqual(bus.lineDestination, "Main")
        bus.lines = bus.priorLines(in: "Main") + [RoomLine(id: "three", speaker: .owner, text: "new")]
        XCTAssertEqual(bus.lines.map(\.text), ["new"])
        bus.discardOwner()
        XCTAssertNil(bus.lineDestination)
        XCTAssertTrue(bus.lines.isEmpty)
    }
    #endif
}
