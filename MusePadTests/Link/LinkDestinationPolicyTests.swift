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
