import Foundation
import XCTest
@testable import MusePad

/// Exercise ordinary chat traffic on fresh in-memory connections. The
/// observations are outbound requests, live captions and spoken answers.
final class ConsultationJourneyTests: XCTestCase {
    private typealias Record = [String: Any]

    private func answer(_ id: String, _ text: String, task: String? = nil,
                        session: String? = nil, parent: String? = nil) -> Record {
        var body: Record = ["id": id, "content": text]
        body["task_id"] = task
        body["parent_message_id"] = parent
        var event: Record = ["type": "event", "event": "message.assistant", "payload": body]
        event["session_id"] = session
        return event
    }

    @MainActor private func connect(_ peer: LinkTestService, thread: String?, user: String,
                                    question: String, replies: [Record]) -> LinkChatClient {
        var subscription: UInt64?
        peer.handle = { [weak peer] request in
            guard let peer, request.kind == 2 else { return }
            if request.path.hasPrefix("/api/voice/tts-stream") {
                try peer.send(request.stream, status: 200, body: Data([1]), end: true)
                return
            }
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? Record)
            XCTAssertEqual(json["session_id"] as? String, thread)
            if request.path == "/chat/subscribe" {
                XCTAssertNil(subscription)
                subscription = request.stream
                try peer.send(request.stream, status: 200)
                return
            }
            XCTAssertEqual(request.path, "/chat/stream")
            XCTAssertEqual(json["message"] as? String, question)
            XCTAssertEqual(json["output_modality"] as? String, thread == nil ? "voice" : "text")
            let stream = try XCTUnwrap(subscription)
            var receipt: Record = ["message_id": user, "is_thread": thread != nil]
            receipt["session_id"] = thread
            try peer.send(request.stream, status: 200, body: JSONSerialization.data(withJSONObject: receipt), end: true)
            for reply in replies {
                var line = try JSONSerialization.data(withJSONObject: reply)
                line.append(10)
                try peer.send(stream, body: line)
            }
            try peer.send(stream, end: true)
        }
        return LinkChatClient(mux: peer.mux, node: "unit")
    }

    @MainActor private func askMain(_ question: String, replay: LinkChatReplay, events: [Record],
                                    expected: [String], spokenIDs: [String]) async throws {
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let echo: Record = ["type": "event", "event": "message.user", "payload": ["id": question]]
        let client = connect(peer, thread: nil, user: question, question: question, replies: [echo] + events)
        let (receipt, channel) = try await client.post(LinkPost(destination: .main, text: question, voice: true),
                                                       creating: false)
        let response = try await client.replies(replay.turn(.main, receipt: receipt),
                                                stream: XCTUnwrap(channel), replay: replay) { update in
            let visible = update.rows.map(\.text)
            XCTAssertEqual(visible, Array(expected.prefix(visible.count)), question)
        }
        XCTAssertEqual(response.rows.map(\.text), expected, question)
        var spoken = [String]()
        await client.speak(response.rows, authorized: { true }) { _, text in spoken.append(text) }
        XCTAssertEqual(spoken, expected, question)
        let expectedPaths = ["/chat/subscribe", "/chat/stream"] +
            spokenIDs.map { "/api/voice/tts-stream?message_id=" + $0 }
        XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map(\.path), expectedPaths, question)
    }

    @MainActor func testDelayedPrivateReplyAndItsNewlyIdentifiedSiblingsStayOutOfLaterConversations() async throws {
        for explicitSide in [false, true] {
            let replay = LinkChatReplay()
            let side = LinkDestination(name: "Separate", id: UUID())
            let thread = try XCTUnwrap(side.thread)
            let peer = LinkTestService()
            let client = connect(peer, thread: thread, user: "private-question", question: "Note",
                                 replies: [answer("a", "Private", session: thread, parent: "private-question")])
            let note = LinkConsultation(owner: "owner", destination: side, text: "Note", visible: { true })
            await note.deliver(using: client, replay: replay, authorized: { true })
            peer.mux.close()
            XCTAssertEqual(note.outcome, .accepted("Private"))
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map(\.path), ["/chat/subscribe", "/chat/stream"])

            // No task was present in the private reply. Learn it only from
            // the persistent alias arriving during the first Main turn.
            try await askMain("first", replay: replay, events: [
                answer("assistant-msg-a", "Delayed", task: "work", session: explicitSide ? thread : nil),
                answer("one", "First public reply")
            ], expected: ["First public reply"], spokenIDs: ["one"])

            try await askMain("second", replay: replay, events: [
                answer("b", "Later sibling", task: "work"),
                answer("two", "Second public reply", session: "main")
            ], expected: ["Second public reply"], spokenIDs: ["two"])

            // This last replay carries neither a route nor a task. An
            // explicitly routed Main answer can still reuse the same ID.
            try await askMain("third", replay: replay, events: [
                answer("assistant-msg-b", "Later correction"),
                answer("b", "Explicit Main", session: "main"),
                answer("three", "Unrelated")
            ], expected: ["Explicit Main", "Unrelated"], spokenIDs: ["b", "three"])
        }
    }
}
