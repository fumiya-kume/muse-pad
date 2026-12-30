import Foundation
import XCTest
@testable import MusePad

final class LinkDestinationPolicyTests: XCTestCase {
    func testOnlyLocalSelectionMayBeOfflineAndEveryAccessFailureIsDistinct() throws {
        func check(_ expected: LinkChatIssue?, owner: String? = "paired", registered: Bool = true,
                   local: Bool = false, verified: Bool = true, busy: Bool = false,
                   state: LinkChatStorage.State = .ready) {
            do {
                try LinkChatIssue.check(owner: owner, scope: "paired", registered: registered, localChoice: local,
                                        verified: verified, busy: busy, state: state)
                XCTAssertNil(expected)
            } catch { XCTAssertEqual(error as? LinkChatIssue, expected) }
        }
        check(nil, registered: false, local: true)
        check(.disconnected, registered: false)
        check(.unpaired, owner: nil, registered: false, local: true)
        check(.unpaired, verified: false)
        check(.changed, owner: "another", registered: false, local: true)
        check(.busy, busy: true)
        check(.invalidChats, registered: false, local: true, state: .unknownSelection)
        check(.invalidChats, state: .damaged)
        check(.storage, state: .unavailable)
    }

    @MainActor func testFailedCreationPreservesChoiceWithoutAutomaticPostOrMisleadingResults() async throws {
        for mode in ["unapproved", "lost", "unwritable", "saveFailure"] {
            let peer = LinkTestService()
            let client = LinkChatClient(mux: peer.mux, node: "test")
            var book = LinkChatBook()
            let original = try book.proposed("Sketches")
            try book.insert(original, select: true)
            var bytes = try JSONEncoder().encode(book)
            let store = LinkChatStorage(read: { bytes }, write: {
                guard mode != "saveFailure" else { throw LinkFailure.storage }
                bytes = $0
            }, writable: { mode != "unwritable" })
            store.load()
            peer.handle = { [weak peer] frame in
                guard let peer, frame.kind == 2 else { return }
                if frame.path == "/chat/subscribe" {
                    try peer.send(frame.stream, status: 200)
                    return
                }
                if mode == "lost" { throw LinkFailure.closed }
                let chat = try XCTUnwrap(LinkWire.object(frame.body)["session_id"] as? String)
                let result: LinkObject = ["message_id": "ack", "is_thread": true, "session_id": chat]
                try peer.send(frame.stream, status: 200, body: LinkWire.encode(result), end: true)
            }
            do {
                try await store.create("Reading", select: true, greeting: "Opening", client: client,
                                       authorized: { true }) { _, _ in
                    do { try store.choose(destination: .main); XCTFail("Choice changed during review") }
                    catch { XCTAssertEqual(error as? LinkChatIssue, .busy) }
                    return mode != "unapproved"
                }
                XCTFail()
            } catch {
                let issue = try XCTUnwrap(error as? LinkChatIssue)
                XCTAssertEqual(issue, mode == "unapproved" ? .confirmation : mode == "lost" ? .unconfirmed : .storage)
            }
            XCTAssertEqual(try store.active(), original)
            XCTAssertEqual(try LinkChatBook.restore(bytes).active(), original)
            XCTAssertFalse(store.creating)
            XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count,
                           ["unapproved", "unwritable"].contains(mode) ? 0 : 1)
            peer.mux.close()
        }
    }

    @MainActor func testInvalidSwitchIsDistinctFromUnknownNameAndDoesNotChangeStorage() throws {
        var book = LinkChatBook()
        let current = try book.proposed("Library")
        try book.insert(current, select: true)
        let record = try JSONEncoder().encode(book)
        let storage = LinkChatStorage(read: { record }, write: { _ in XCTFail("No destination may change") })
        storage.load()
        for name in ["", "   ", "Bad\nName", String(repeating: "花", count: 33)] {
            XCTAssertThrowsError(try storage.choose(name)) {
                XCTAssertEqual($0 as? LinkChatIssue, .invalidName)
            }
        }
        XCTAssertThrowsError(try storage.choose("Unknown")) {
            XCTAssertEqual($0 as? LinkChatIssue, .unknown)
        }
        XCTAssertEqual(try storage.active(), current)
    }

    @MainActor func testConflictingGreetingReceiptNeverSelectsSavesOrPostsAgain() async throws {
        enum Response: CaseIterable, Equatable { case declined, failed, wrongRoute, wrongFlag, nestedRefusal, accepted }
        for response in Response.allCases {
            var initial = LinkChatBook()
            let previous = try initial.proposed("Sketches")
            try initial.insert(previous, select: true)
            let before = try JSONEncoder().encode(initial)
            var bytes = before
            let storage = LinkChatStorage(read: { bytes }, write: { bytes = $0 })
            storage.load()
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "test")
            var posted: String?
            peer.handle = { [weak peer] frame in
                guard let peer, frame.kind == 2 else { return }
                if frame.path == "/chat/subscribe" {
                    // The first 404 permits precisely one initial message.
                    let missing = posted == nil
                    try peer.send(frame.stream, status: missing ? 404 : 200, end: missing)
                    return
                }
                XCTAssertEqual(frame.path, "/chat/stream")
                XCTAssertNil(posted)
                let post = try LinkWire.object(frame.body)
                XCTAssertEqual(post["message"] as? String, "Opening")
                let session = try XCTUnwrap(post["session_id"] as? String)
                posted = session
                var result: LinkObject = ["message_id": "ack", "session_id": session, "is_thread": true]
                var envelope: LinkObject = ["ok": true]
                switch response {
                case .declined: envelope["accepted"] = false
                case .failed: result["success"] = false
                case .wrongRoute: envelope["session_id"] = previous.thread
                case .wrongFlag: envelope["is_thread"] = false
                case .nestedRefusal: envelope["payload"] = ["status": " Rejected "]
                case .accepted:
                    envelope["accepted"] = true
                    envelope["session_id"] = session
                    envelope["is_thread"] = true
                }
                envelope["result"] = result
                try peer.send(frame.stream, status: 200, body: LinkWire.encode(envelope), end: true)
            }
            do {
                try await storage.create("Reading", select: true, greeting: "Opening", client: client,
                                         authorized: { true }) { name, text in
                    name == "Reading" && text == "Opening"
                }
                XCTAssertEqual(response, .accepted)
            } catch {
                XCTAssertNotEqual(response, .accepted)
                XCTAssertEqual(error as? LinkChatIssue, .unconfirmed)
            }
            XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
            XCTAssertFalse(storage.creating)
            let restored = LinkChatBook.restore(bytes)
            if response == .accepted {
                let selection = try restored.active()
                XCTAssertEqual(selection.name, "Reading")
                XCTAssertNotNil(selection.id)
                XCTAssertEqual(selection.thread, posted)
                XCTAssertEqual(restored.rooms.count, 2)
            } else {
                XCTAssertEqual(bytes, before)
                XCTAssertEqual(try storage.active(), previous)
                XCTAssertEqual(try restored.active(), previous)
            }
        }
    }

    func testMainReceiptRejectsContradictoryEnvelopeButKeepsValidMainIdentifiers() throws {
        let result: LinkObject = ["message_id": "u", "session_id": NSNull(), "is_thread": false]
        let conflicts: [LinkObject] = [
            ["is_thread": true], ["is_thread": "no"], ["session_id": UUID().uuidString],
            ["session_id": 12], ["payload": false], ["status": "failed"]
        ]
        for conflict in conflicts {
            var envelope = conflict
            envelope["result"] = result
            XCTAssertThrowsError(try LinkReceipt(envelope, destination: .main))
        }
        let main = try LinkReceipt(["result": result], destination: .main)
        XCTAssertEqual(main.user, "u")
        XCTAssertNil(main.session)
        let alias = try LinkReceipt(["message_id": "owner", "session_id": "server-main", "is_thread": false],
                                    destination: .main)
        XCTAssertEqual(alias.session, "server-main")
    }

    func testForeignStartKeepsUnaddressedAliasesOutOfCaptionsAndReplies() throws {
        let call = LinkAdmission(scope: "local", node: "node", destination: .main)
        let receipt = try LinkReceipt(["message_id": "mine"], destination: .main)
        func event(_ name: String, _ id: String, outer: LinkObject = [:],
                   fields: LinkObject = [:]) throws -> LinkChatEvent {
            var line = outer
            var payload = fields
            payload["id"] = id
            line["payload"] = payload
            line["type"] = "event"
            line["event"] = name
            return try XCTUnwrap(LinkChatEvent(LinkWire.encode(line)))
        }
        let routes: [LinkObject] = [["is_thread": true, "session_id": ""],
                                    ["session_id": UUID().uuidString.lowercased()]]
        for route in routes {
            var rows = LinkSupplementRows(call)
            var turn = LinkTurn(room: .main, receipt: receipt)
            try turn.receive(event("message.user", "mine"))
            let start = try event("delta.message_start", "elsewhere", outer: route)
            XCTAssertNil(try rows.receive(start))
            try turn.receive(start)
            rows.interrupted()
            for alternative in [
                try event("delta.text_append", "elsewhere", fields: ["text": "side draft"]),
                try event("delta.message_done", "assistant-msg-elsewhere", fields: ["session_id": ""]),
                try event("message.assistant", "assistant-msg-elsewhere",
                          fields: ["content": "side body", "reply_to_message_id": "mine"])
            ] {
                XCTAssertNil(try rows.receive(alternative))
                try turn.receive(alternative)
                XCTAssertTrue(turn.rows.isEmpty)
            }
            let local = try event("message.assistant", "elsewhere",
                                  fields: ["is_thread": false, "content": "explicit Main"])
            let ordinary = try event("message.assistant", "another", fields: ["content": "new reply"])
            XCTAssertEqual(try rows.receive(local), .supplemental(id: "elsewhere", text: "explicit Main"))
            XCTAssertEqual(try rows.receive(ordinary), .supplemental(id: "another", text: "new reply"))
            try turn.receive(local)
            try turn.receive(ordinary)
            let late = try event("message.assistant", "assistant-msg-elsewhere", fields: ["content": "late side"])
            XCTAssertNil(try rows.receive(late))
            try turn.receive(late)
            XCTAssertEqual(turn.rows.map(\.text), ["explicit Main", "new reply"])
        }
    }

    func testCallPeriodAndOuterThreadMetadataOverrideEmptyMainSession() throws {
        let call = LinkAdmission(scope: "owner", node: "node", destination: .main,
                                 now: Date(timeIntervalSince1970: 10))
        var rows = LinkSupplementRows(call)
        func event(_ id: String, _ outer: LinkObject, _ fields: LinkObject) throws -> LinkChatEvent {
            var value = outer
            var body = fields
            body["id"] = id
            value["type"] = "event"
            value["event"] = "message.assistant"
            value["payload"] = body
            return try XCTUnwrap(LinkChatEvent(LinkWire.encode(value)))
        }
        XCTAssertNil(try rows.receive(event("one", ["ts_ms": 9999], ["content": "earlier"])))
        XCTAssertNil(try rows.receive(event("assistant-msg-one", [:], ["content": "late alias"])))
        XCTAssertNil(try rows.receive(event("two", [:], ["ts_ms": 9999, "content": "earlier"])))
        XCTAssertNil(try rows.receive(event("three", ["is_thread": true], ["session_id": "", "content": "side"])))
        XCTAssertNil(try rows.receive(event("four", [:], ["content": "※※\n***\n[[hatch_wid"])))
        XCTAssertNil(try rows.receive(event("five", [:], ["metadata": ["is_private": true], "content": "hidden"])))
        let display = try event("fresh", ["ts_ms": 10_000], ["content": "**Morning**\n----\n[[hatch_wid"])
        XCTAssertEqual(try rows.receive(display), .supplemental(id: "fresh", text: "Morning"))
        XCTAssertNil(try rows.receive(display))
    }
}
