#if os(iOS)
import Foundation
import XCTest
@testable import MusePad

final class LinkChatPermissionTests: XCTestCase {
    @MainActor func testTextGreetingAndRecordedNoteRefuseBeforeAccessingTheService() async throws {
        let bus = RoomBus()
        // Install callbacks only. No foreground transition or microphone access.
        MuseLink().install(in: bus)
        bus.presenceAllowed = false
        let send = try XCTUnwrap(bus.sendText)
        let create = try XCTUnwrap(bus.createChat)
        let note = try XCTUnwrap(bus.linkAudio.sendNote)
        let expected = cabinText("Reconnect the required phone to send messages.",
                                 "メッセージを送るには、指定したスマートフォンを再接続してください。")
        do { try await send("Hello"); XCTFail() }
        catch let reason as RoomFailure { XCTAssertEqual(reason.reason, expected) }
        do { try await create("Test", true); XCTFail() }
        catch let reason as RoomFailure { XCTAssertEqual(reason.reason, expected) }
        do { try await note(Data([1]), true, { true }); XCTFail() }
        catch let reason as RoomFailure { XCTAssertEqual(reason.reason, expected) }
        XCTAssertFalse(bus.link.sending)
        XCTAssertNil(bus.link.owner)
    }

    @MainActor func testBothPresenceUpdatesRevokePendingSendWithoutGrantingOtherAccess() async throws {
        let bus = RoomBus()
        let original = try bus.chatPermission()
        XCTAssertTrue(original())
        bus.presenceAllowed = false
        XCTAssertFalse(original())
        bus.presenceAllowed = true
        XCTAssertFalse(original())
        let current = try bus.chatPermission()
        bus.update(RoomConditions(presenceAllowed: false))
        XCTAssertThrowsError(try bus.chatPermission())
        bus.update(RoomConditions(presenceAllowed: true))
        XCTAssertFalse(current())
        XCTAssertTrue(try bus.chatPermission()())
        XCTAssertFalse(bus.trustedDevicePresent)
        XCTAssertFalse(bus.conditions.authorized)
        XCTAssertFalse(bus.conditions.linked)
    }

    @MainActor func testPresenceRevokedAtSubscriptionCannotResumeAnOldPost() async throws {
        for kind in ["text", "greeting", "note"] {
            let bus = RoomBus()
            let peer = LinkTestService()
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                XCTAssertEqual(request.path, "/chat/subscribe")
                bus.presenceAllowed = false
                bus.presenceAllowed = true
                try peer.send(request.stream, status: 200)
            }
            let api = LinkChatClient(mux: peer.mux, node: "test")
            let permission = try bus.chatPermission()
            var saved = try JSONEncoder().encode(LinkChatBook())
            let routes = LinkChatStorage(read: { saved }, write: { saved = $0 })
            routes.load()
            do {
                if kind == "greeting" {
                    try await routes.create("Other", select: true, greeting: "Opening", client: api,
                                            authorized: permission, confirm: { _, _ in true })
                } else {
                    let attachment = LinkAttachment(file: "voice_note.wav", mime: "audio/wav", bytes: Data([1]))
                    let post = LinkPost(destination: .main, text: kind == "text" ? "Text" : "",
                                        attachment: kind == "note" ? attachment : nil)
                    _ = try await api.post(post, creating: false, authorized: permission)
                }
                XCTFail()
            } catch {}
            XCTAssertFalse(permission())
            XCTAssertTrue(bus.chatAllowed)
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map(\.path), ["/chat/subscribe"])
            XCTAssertEqual(LinkChatBook.restore(saved).all, [.main])
            peer.mux.close()
        }
    }

    @MainActor func testLossDuringLongVoiceNoteStopsAllLaterBodyChunks() async throws {
        let bus = RoomBus()
        let peer = LinkTestService()
        peer.handle = { [weak peer] request in
            guard let peer else { return }
            if request.path == "/chat/subscribe" {
                try peer.send(request.stream, status: 200)
            } else if request.kind == 4 {
                bus.presenceAllowed = false
                bus.presenceAllowed = true
            }
        }
        let api = LinkChatClient(mux: peer.mux, node: "test")
        let item = LinkAttachment(file: "voice_note.wav", mime: "audio/wav", bytes: Data(count: 80_000))
        let post = LinkPost(destination: .main, text: "", attachment: item)
        do {
            _ = try await api.post(post, creating: false, authorized: bus.chatPermission())
            XCTFail()
        } catch LinkFailure.uncertain {}
        XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
        XCTAssertEqual(peer.seen.filter { $0.kind == 4 }.map { $0.body.count }, [16_384])
        XCTAssertFalse(peer.seen.contains { $0.kind == 4 && $0.closed })
        peer.mux.close()
    }

    @MainActor func testPresenceLossDuringGreetingApprovalDoesNotSendOrBlockLocalSelection() async throws {
        let bus = RoomBus()
        let peer = LinkTestService()
        peer.handle = { _ in XCTFail(); throw LinkFailure.refused }
        let api = LinkChatClient(mux: peer.mux, node: "test")
        var list = LinkChatBook()
        let side = try list.proposed("Local")
        try list.insert(side, select: false)
        var saved = try JSONEncoder().encode(list)
        let routes = LinkChatStorage(read: { saved }, write: { saved = $0 })
        routes.load()
        let permission = try bus.chatPermission()
        do {
            try await routes.create("Other", select: true, greeting: "Hello", client: api, authorized: permission) {
                _, _ in
                bus.presenceAllowed = false
                return true
            }
            XCTFail()
        } catch {}
        XCTAssertTrue(peer.seen.isEmpty)
        XCTAssertFalse(routes.creating)
        try routes.choose(side.name)
        XCTAssertEqual(try routes.active(), side)
        XCTAssertTrue(try routes.claimDeviceChat(UUID()))
        XCTAssertFalse(bus.chatAllowed)
        peer.mux.close()
    }
}
#endif
