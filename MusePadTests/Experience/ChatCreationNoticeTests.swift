#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

final class ChatCreationNoticeTests: XCTestCase {
    @MainActor private func room() -> RoomBus {
        let bus = RoomBus()
        bus.link.owner = "local"
        bus.link.vaultAccess = .ready
        bus.link.status = .ready
        bus.update(RoomConditions(foreground: true, modal: true, authorized: true,
                                  linked: true, ready: true, owner: "local"))
        return bus
    }

    @MainActor private func confirmation(_ request: LinkChatStorage.Creation) -> LinkChatStorage.Confirmation {
        LinkChatStorage.Confirmation(request: request, greeting: "Synthetic opening", select: true,
                                     owner: "local", connection: UUID(), revision: UUID(), permission: 0)
    }

    @MainActor func testClosedSettingsRememberOnlyAnUnconfirmedInitialPost() async throws {
        enum Outcome: CaseIterable { case declined, leftBeforeSend, rejected, contradictory, leftAfterSend }
        for outcome in Outcome.allCases {
            let bus = room()
            let visible = bus.conditions
            var record = try JSONEncoder().encode(LinkChatBook())
            let storage = LinkChatStorage(read: { record }, write: { record = $0 })
            storage.load()
            let review = try confirmation(storage.beginCreation("Test chat"))
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "device")
            var task: Task<Void, Never>?
            @MainActor func leave() {
                var hidden = visible
                hidden.modal = false
                hidden.authorized = false
                bus.update(hidden)
                task?.cancel()
            }
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                if request.path == "/chat/subscribe" {
                    if outcome == .leftBeforeSend { leave() }
                    try peer.send(request.stream, status: 200)
                    return
                }
                XCTAssertEqual(request.path, "/chat/stream")
                switch outcome {
                case .declined, .leftBeforeSend:
                    XCTFail("A withdrawn request was posted")
                    try peer.reset(request.stream)
                case .rejected:
                    try peer.send(request.stream, status: 403, end: true)
                case .contradictory:
                    let receipt: LinkObject = ["message_id": "owner", "is_thread": true, "accepted": false,
                                               "session_id": try XCTUnwrap(review.request.room.thread)]
                    try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
                case .leftAfterSend:
                    leave()
                    try peer.reset(request.stream)
                }
            }
            let action = Task { @MainActor in
                do {
                    try await storage.create(review.request.room.name, select: review.select,
                                             greeting: review.greeting, client: client, reserved: review.request,
                                             authorized: { bus.conditions.modal }) { _, _ in outcome != .declined }
                    XCTFail("Creation should not be acknowledged")
                } catch {
                    ChatCreationNotice.record(error, for: review, in: bus)
                    switch outcome {
                    case .declined: XCTAssertEqual(error as? LinkChatIssue, .confirmation)
                    case .leftBeforeSend: XCTAssertTrue(Task.isCancelled)
                    case .rejected: XCTAssertTrue(error is LinkGreetingRefusal)
                    case .contradictory: XCTAssertEqual(error as? LinkChatIssue, .unconfirmed)
                    case .leftAfterSend:
                        XCTAssertTrue(Task.isCancelled)
                        XCTAssertEqual(error as? LinkChatIssue, .unconfirmed)
                        XCTAssertNil(ChatCreationNotice.current(in: bus))
                    }
                }
            }
            task = action
            await action.value
            task = nil
            XCTAssertEqual(try storage.active(), .main)
            XCTAssertEqual(LinkChatBook.restore(record).all, [.main])
            XCTAssertFalse(storage.creating)
            let expected = outcome == .leftAfterSend || outcome == .contradictory
            bus.update(visible)
            XCTAssertEqual(ChatCreationNotice.current(in: bus)?.id, expected ? review.id : nil)
            XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count,
                           outcome == .declined || outcome == .leftBeforeSend ? 0 : 1)
        }
    }

    @MainActor func testConnectionRequestKeepsItsExistingResultCodeAndNeverRetriesARefusal() async throws {
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let bytes = try JSONEncoder().encode(LinkChatBook())
        let storage = LinkChatStorage(read: { bytes }, write: { _ in XCTFail("Unexpected local commit") })
        storage.load()
        peer.handle = { [weak peer] frame in
            guard let peer, frame.kind == 2 else { return }
            if frame.path == "/chat/subscribe" { try peer.send(frame.stream, status: 200) }
            else { try peer.send(frame.stream, status: 403, end: true) }
        }
        do {
            try await storage.create("Study", select: true, greeting: "Opening",
                                     client: LinkChatClient(mux: peer.mux, node: "device"),
                                     authorized: { true }, confirm: { _, _ in true })
            XCTFail("Rejected post was accepted")
        } catch {
            XCTAssertEqual((error as? LinkChatIssue)?.rawValue, "create_unconfirmed")
        }
        XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
        XCTAssertEqual(try storage.active(), .main)
    }

    @MainActor func testNoticeRequiresSameVerifiedOwnerAndCannotDismissAnotherRequest() throws {
        let bus = room()
        let visible = bus.conditions
        @MainActor func review() -> LinkChatStorage.Confirmation {
            confirmation(.init(room: LinkDestination(name: "Private name", id: UUID())))
        }
        let original = review()
        let newer = review()
        ChatCreationNotice.record(LinkChatIssue.unconfirmed, for: original, in: bus)
        let notice = try XCTUnwrap(ChatCreationNotice.current(in: bus))
        var nextChat = visible
        nextChat.pendingDecision = true
        nextChat.holdInput = true
        bus.update(nextChat)
        XCTAssertEqual(ChatCreationNotice.current(in: bus), notice)
        bus.spokenPromptID = UUID()
        XCTAssertNil(ChatCreationNotice.current(in: bus))
        notice.dismiss(in: bus)
        bus.spokenPromptID = nil
        bus.update(visible)
        bus.link.vaultAccess = .locked
        XCTAssertNil(ChatCreationNotice.current(in: bus))
        bus.link.vaultAccess = .ready
        bus.phoneCardVisible = true
        XCTAssertNil(ChatCreationNotice.current(in: bus))
        bus.phoneCardVisible = false
        XCTAssertEqual(ChatCreationNotice.current(in: bus), notice)

        ChatCreationNotice.record(LinkChatIssue.confirmation, for: newer, in: bus)
        ChatCreationNotice.record(CancellationError(), for: newer, in: bus)
        XCTAssertEqual(ChatCreationNotice.current(in: bus), notice)
        ChatCreationNotice.record(LinkChatIssue.unconfirmed, for: newer, in: bus)
        notice.dismiss(in: bus)
        let latest = try XCTUnwrap(ChatCreationNotice.current(in: bus))
        XCTAssertEqual(latest.id, newer.id)
        XCTAssertEqual(bus.link.selection, "Main")
        XCTAssertFalse(bus.link.sending || bus.link.chatCreating)
        latest.dismiss(in: bus)
        XCTAssertNil(ChatCreationNotice.current(in: bus))
        bus.link.owner = "different"
        var other = visible
        other.owner = "different"
        bus.update(other)
        ChatCreationNotice.record(LinkChatIssue.unconfirmed, for: original, in: bus)
        XCTAssertNil(bus.link.chatCreationNotice)
        XCTAssertNil(ChatCreationNotice.current(in: bus))
    }

    @MainActor func testCurrentLanguageExplainsHowToCheckWithoutDisclosingPrivateText() throws {
        let bus = room()
        let review = confirmation(.init(room: LinkDestination(name: "Private name", id: UUID())))
        ChatCreationNotice.record(LinkChatIssue.unconfirmed, for: review, in: bus)
        let notice = try XCTUnwrap(ChatCreationNotice.current(in: bus))
        XCTAssertEqual(notice.message(), notice.message(in: .current))
        for language in CabinLanguage.allCases {
            let advice = notice.message(in: language)
            XCTAssertTrue(advice.contains("Muse"))
            XCTAssertTrue(advice.contains(language.select("phone", "スマートフォン", "手机", "手機")))
            XCTAssertTrue(advice.contains(language.select("first message", "最初の投稿", "第一条消息", "第一則訊息")))
            XCTAssertFalse(advice.contains(review.request.room.name))
            XCTAssertFalse(advice.contains(review.greeting))
            let refusal = ChatCreationNotice.immediateMessage(LinkGreetingRefusal(), state: .ready, in: language)
            let unsent = ChatCreationNotice.immediateMessage(LinkChatIssue.disconnected, state: .ready, in: language)
            XCTAssertEqual(Set([advice, refusal, unsent]).count, 3)
        }
    }
}
#endif
