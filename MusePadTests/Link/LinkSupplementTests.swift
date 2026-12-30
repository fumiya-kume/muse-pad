import Foundation
import XCTest
@testable import MusePad

final class LinkSupplementTests: XCTestCase {
    private let side = LinkDestination(name: "Study", id: UUID())

    private func admission(_ destination: LinkDestination = .main) -> LinkAdmission {
        LinkAdmission(scope: "local", node: "device", destination: destination, now: Date(timeIntervalSince1970: 50))
    }

    private func event(_ name: String, _ id: String, _ fields: LinkObject = [:]) throws -> LinkChatEvent {
        var payload = fields
        payload["id"] = id
        let bytes = try LinkWire.encode(["type": "event", "event": name, "payload": payload])
        return try XCTUnwrap(LinkChatEvent(bytes))
    }

    func testInterleavedFragmentsFinishByIDAndNeverEmitPartialOrDuplicateRows() throws {
        var rows = LinkSupplementRows(admission())
        XCTAssertNil(try rows.receive(event("delta.message_start", "a", ["seq": 1])))
        XCTAssertNil(try rows.receive(event("delta.text_append", "a", ["seq": 2, "text": "**明日の"])))
        XCTAssertNil(try rows.receive(event("delta.text_append", "a", ["seq": 2, "text": "**明日の"])))
        XCTAssertNil(try rows.receive(event("delta.text_append", "b", ["seq": 3, "text": "別の返信"])))
        XCTAssertNil(try rows.receive(event("delta.text_append", "a", ["seq": 4, "text": "予定**[[hatch_wid"])))
        XCTAssertNil(try rows.receive(event("delta.text_append", "a", ["seq": 5, "text": "get:one]]"])))
        XCTAssertEqual(try rows.receive(event("delta.message_done", "assistant-msg-a", ["seq": 6])),
                       .supplemental(id: "a", text: "明日の予定"))
        XCTAssertEqual(try rows.receive(event("delta.message_done", "b")), .supplemental(id: "b", text: "別の返信"))
        XCTAssertNil(try rows.receive(event("delta.message_done", "a")))
        XCTAssertNil(try rows.receive(event("message.assistant", "assistant-msg-a", ["content": "明日の予定"])))
        XCTAssertNil(try rows.receive(event("delta.text_append", "a", ["text": "old"])))
    }

    func testFinalPriorityEmptyDisplayAndOrderedPersistentCorrections() throws {
        var rows = LinkSupplementRows(admission())
        XCTAssertNil(try rows.receive(event("delta.text_append", "quiet", ["text": "never"])))
        XCTAssertNil(try rows.receive(event("delta.message_done", "quiet", ["display_text": "", "content": "never"])))
        XCTAssertNil(try rows.receive(event("delta.message_done", "quiet")))
        XCTAssertNil(try rows.receive(event("delta.text_append", "a", ["text": "fragment", "seq": 10])))
        XCTAssertEqual(try rows.receive(event("delta.message_done", "a", ["seq": 11, "transcript": "first",
                                                                            "content": "ignored"])),
                       .supplemental(id: "a", text: "first"))
        XCTAssertNil(try rows.receive(event("message.assistant", "assistant-msg-a",
                                            ["seq": 1, "display_text_ready": false, "content": "not final"])))
        XCTAssertEqual(try rows.receive(event("message.assistant", "assistant-msg-a",
                                              ["seq": 2, "display_text": "corrected", "content": "ignored"])),
                       .supplemental(id: "a", text: "corrected"))
        XCTAssertNil(try rows.receive(event("message.assistant", "a", ["seq": 1, "content": "late"])))
        XCTAssertNil(try rows.receive(event("message.assistant", "a", ["seq": 3, "display_text": "corrected"])))
        XCTAssertEqual(try rows.receive(event("message.assistant", "a", ["seq": 4, "display_text": ""])),
                       .supplemental(id: "a", text: ""))
        XCTAssertNil(try rows.receive(event("message.assistant", "a", ["seq": 4, "display_text": ""])))
    }

    func testHiddenOlderOrForeignMessagesDoNotLeakThroughLaterPackets() throws {
        var rows = LinkSupplementRows(admission())
        for (id, fields) in [("prior", ["created_at_ms": 49_999] as LinkObject),
                             ("hidden", ["metadata": ["is_commentary": true]] as LinkObject),
                             ("private", ["recipient": "commentary"] as LinkObject)] {
            XCTAssertNil(try rows.receive(event("delta.message_start", id, fields)))
            XCTAssertNil(try rows.receive(event("delta.text_append", id, ["text": "private"])))
            XCTAssertNil(try rows.receive(event("delta.message_done", "assistant-msg-" + id)))
            XCTAssertNil(try rows.receive(event("message.assistant", id, ["content": "private"])))
        }
        let thread = try XCTUnwrap(side.thread)
        XCTAssertNil(try rows.receive(event("delta.text_append", "a", ["session_id": thread, "text": "foreign"])))
        XCTAssertNil(try rows.receive(event("delta.message_done", "a")))
        XCTAssertEqual(try rows.receive(event("message.assistant", "public", ["content": "was public", "seq": 8])),
                       .supplemental(id: "public", text: "was public"))
        XCTAssertEqual(try rows.receive(event("message.assistant", "assistant-msg-public",
                                              ["seq": 1, "channel": "commentary"])),
                       .supplemental(id: "public", text: ""))
        XCTAssertNil(try rows.receive(event("message.assistant", "public", ["content": "now hidden", "seq": 9])))
    }

    func testSideSubscriptionNeverAcceptsMainEvenWithSameID() throws {
        let session = try XCTUnwrap(side.thread)
        var rows = LinkSupplementRows(admission(side))
        XCTAssertNil(try rows.receive(event("delta.text_append", "x", ["text": "not selected"])))
        XCTAssertNil(try rows.receive(event("delta.text_append", "x", ["session_id": session, "text": "here"])))
        XCTAssertNil(try rows.receive(event("delta.message_done", "x", ["session_id": "other"])))
        XCTAssertNil(try rows.receive(event("message.assistant", "x", ["session_id": session, "is_thread": false,
                                                                       "content": "other"])))
        XCTAssertEqual(try rows.receive(event("delta.message_done", "assistant-msg-x", ["session_id": session])),
                       .supplemental(id: "x", text: "here"))
    }

    func testMissingMiddleAfterReconnectNeedsNewStartOrFullFinalBody() throws {
        var rows = LinkSupplementRows(admission())
        XCTAssertNil(try rows.receive(event("delta.text_append", "a", ["text": "incomplete"])))
        rows.interrupted()
        XCTAssertNil(try rows.receive(event("delta.text_append", "a", ["text": "suffix"])))
        XCTAssertNil(try rows.receive(event("delta.message_done", "a")))
        let parts: [LinkObject] = [["type": "text", "text": "correct"], ["type": "text", "text": "private",
                                                                         "recipient": "commentary"]]
        let message: LinkObject = ["role": "assistant", "id": "a", "content": parts]
        let body: LinkObject = ["transcript": ["messages": [message]]]
        XCTAssertEqual(try rows.receive(event("message.assistant", "assistant-msg-a", body)),
                       .supplemental(id: "a", text: "correct"))
        rows.interrupted()
        XCTAssertNil(try rows.receive(event("message.assistant", "assistant-msg-a", body)))
    }

    func testThirtyMinuteCaptionStreamPreservesDraftsLateCorrectionsAndPrivacy() throws {
        var rows = LinkSupplementRows(admission())
        XCTAssertNil(try rows.receive(event("delta.text_append", "draft", ["text": "前半"])))
        XCTAssertNil(try rows.receive(event("delta.message_start", "private", ["is_private": true])))
        XCTAssertNil(try rows.receive(event("message.assistant", "old", ["ts_ms": 49_999, "content": "earlier"])))
        for i in 0..<600 {
            let id = "answer-\(i)"
            let fields: LinkObject = ["seq": 1, "ts_ms": 50_000 + i * 3_000, "content": "朝"]
            XCTAssertEqual(try rows.receive(event("message.assistant", id, fields)), .supplemental(id: id, text: "朝"))
        }
        XCTAssertEqual(try rows.receive(event("delta.message_done", "assistant-msg-draft")),
                       .supplemental(id: "draft", text: "前半"))
        rows.interrupted()
        XCTAssertNil(try rows.receive(event("message.assistant", "assistant-msg-old", ["content": "old alias"])))
        XCTAssertNil(try rows.receive(event("message.assistant", "assistant-msg-private", ["content": "secret"])))
        for id in ["answer-0", "answer-599"] {
            let alias = "assistant-msg-" + id
            XCTAssertNil(try rows.receive(event("message.assistant", alias, ["seq": 1, "content": "朝"])))
            XCTAssertNil(try rows.receive(event("delta.message_done", id, ["content": "old live"])))
            XCTAssertEqual(try rows.receive(event("message.assistant", alias, ["seq": 2, "content": "午後"])),
                           .supplemental(id: id, text: "午後"))
            XCTAssertNil(try rows.receive(event("message.assistant", id, ["seq": 1, "content": "late"])))
            XCTAssertEqual(try rows.receive(event("message.assistant", alias, ["seq": 1, "is_private": true])),
                           .supplemental(id: id, text: ""))
            XCTAssertNil(try rows.receive(event("message.assistant", id, ["seq": 3, "content": "private"])))
        }
        XCTAssertEqual(try rows.receive(event("message.assistant", "new", ["content": "最新"])),
                       .supplemental(id: "new", text: "最新"))
    }

    func testLongMixedSubscriptionNeverAcceptsForeignAliasesOrForgetsRetiredIDs() throws {
        var rows = LinkSupplementRows(admission())
        let extended = "朝" + String(repeating: "🌞", count: 599)
        for index in 0..<540 {
            let other = "side-\(index)"
            let local = "main-\(index)"
            XCTAssertNil(try rows.receive(event("delta.message_start", other, ["is_thread": true])))
            XCTAssertEqual(try rows.receive(event("message.assistant", local, ["content": extended])),
                           .supplemental(id: local, text: extended))
        }
        rows.interrupted()
        XCTAssertNil(try rows.receive(event("message.assistant", "assistant-msg-main-0", ["content": "replay"])))
        XCTAssertEqual(try rows.receive(event("message.assistant", "main-0", ["channel": "commentary"])),
                       .supplemental(id: "main-0", text: ""))
        XCTAssertNil(try rows.receive(event("message.assistant", "main-0", ["channel": "commentary"])))
        for id in ["side-0", "side-539"] {
            XCTAssertNil(try rows.receive(event("message.assistant", "assistant-msg-" + id, ["content": "foreign"])))
            XCTAssertEqual(try rows.receive(event("message.assistant", id, ["is_thread": false, "content": "local"])),
                           .supplemental(id: id, text: "local"))
            XCTAssertNil(try rows.receive(event("message.assistant", id, ["content": "foreign suffix"])))
        }
        XCTAssertEqual(try rows.receive(event("message.assistant", "ordinary", ["content": "normal"])),
                       .supplemental(id: "ordinary", text: "normal"))
    }

    func testOutstandingDraftCountAndTotalBytesStayBounded() throws {
        var rows = LinkSupplementRows(admission())
        for index in 0..<512 {
            XCTAssertNil(try rows.receive(event("delta.message_start", String(index))))
        }
        XCTAssertThrowsError(try rows.receive(event("delta.message_start", "overflow")))
        var bytes = LinkSupplementRows(admission())
        let block = String(repeating: "x", count: 65_536)
        for index in 0..<16 {
            XCTAssertNil(try bytes.receive(event("delta.text_append", String(index), ["text": block])))
        }
        XCTAssertThrowsError(try bytes.receive(event("delta.text_append", "overflow", ["text": "x"])))
    }

    func testDraftAndVisibleBounds() throws {
        var rows = LinkSupplementRows(admission())
        let content = String(repeating: "花", count: 601)
        XCTAssertEqual(try rows.receive(event("message.assistant", "a", ["content": content])),
                       .supplemental(id: "a", text: String(content.prefix(600)) + "…"))
        XCTAssertNil(try rows.receive(event("delta.text_append", "b", ["text": String(repeating: "x", count: 65_536)])))
        XCTAssertThrowsError(try rows.receive(event("delta.text_append", "b", ["text": "x"])))
    }

    @MainActor func testFollowerReassemblesUnicodeAndDeduplicatesAcrossFiveSubscriptionRetries() async throws {
        let peer = LinkTestService()
        let api = LinkChatClient(mux: peer.mux, node: "test")
        var output = [LinkVoiceEvent]()
        var delays = 0
        var stream: UInt64 = 0
        let first = try LinkWire.line(["type": "event", "event": "delta.text_append",
                                      "payload": ["id": "a", "text": "山の"]])
        let second = try LinkWire.line(["type": "event", "event": "delta.text_append",
                                       "payload": ["id": "a", "text": "朝"]])
        let last = try LinkWire.encode(["type": "event", "event": "delta.message_done", "payload": ["id": "a"]])
        let split = try XCTUnwrap(first.firstIndex(of: 0xE5)) + 1
        peer.handle = { [weak peer] request in
            guard let peer, request.kind == 2 else { return }
            XCTAssertEqual(request.path, "/chat/subscribe")
            XCTAssertTrue(try LinkWire.object(request.body).isEmpty)
            stream = request.stream
            let checkpoint = try LinkWire.line(["type": "event", "event": "message.assistant",
                                                 "payload": ["id": "marker-\(stream)", "content": "complete"]])
            try peer.send(request.stream, status: 200, body: Data(first.prefix(split)))
            var remainder = Data(first.dropFirst(split))
            remainder.append(second)
            remainder.append(checkpoint)
            remainder.append(last)
            try peer.send(request.stream, body: remainder)
        }
        await LinkSupplement.follow(api, call: admission(), wait: { delays += 1 }) { update in
            if case .supplemental(let id, _) = update, id.hasPrefix("marker-") {
                // End only once the consumer has accepted this subscription.
                // A final unterminated row is still buffered by LinkLines.
                do { try peer.send(stream, end: true) }
                catch { XCTFail("Synthetic subscription did not close") }
            } else {
                output.append(update)
            }
        }
        XCTAssertEqual(output, [.supplemental(id: "a", text: "山の朝")])
        XCTAssertEqual(delays, 5)
        XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.count, 6)
        peer.mux.close()
    }
}
