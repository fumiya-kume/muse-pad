import Foundation
import XCTest
@testable import MusePad

final class LinkChatStorageTests: XCTestCase {
    @MainActor private final class Local {
        var contents: Data?
        var unreadable = false
        var writable = true
        var writeFailed = false
        var writes = 0

        func open(new: Bool = false) -> LinkChatStorage {
            let result = LinkChatStorage(read: {
                guard !self.unreadable else { throw LinkFailure.locked }
                return self.contents
            }, write: { data in
                guard !self.writeFailed else { throw LinkFailure.noSpace }
                self.writes += 1
                self.contents = data
            }, writable: { self.writable })
            result.load(newPairing: new)
            return result
        }
    }

    private func invalidSelection(_ room: UUID, reserved: UUID) throws -> Data {
        try LinkWire.encode(["rooms": [["id": room.uuidString, "name": "Quiet"]],
                             "selected": UUID().uuidString, "damaged": false,
                             "attemptedDeviceChats": [reserved.uuidString]])
    }

    @MainActor func testMissingOnlyInitializesOnNewPairingAndCannotBeRechosen() async throws {
        let local = Local()
        let restored = local.open()
        XCTAssertEqual(restored.state, .missing)
        XCTAssertThrowsError(try restored.choose("Main"))
        XCTAssertThrowsError(try restored.beginCreation("A"))
        XCTAssertEqual(local.writes, 0)
        let new = local.open(new: true)
        XCTAssertEqual(try new.active(), .main)
        XCTAssertEqual(local.writes, 1)
        let copy = local.open()
        local.contents = nil
        XCTAssertThrowsError(try copy.active())
        XCTAssertEqual(copy.state, .missing)
        XCTAssertThrowsError(try copy.choose("Main"))
        XCTAssertThrowsError(try copy.claimDeviceChat(UUID()))
        XCTAssertEqual(local.writes, 1)
    }

    @MainActor func testDamagedMissingOrUnknownChoiceNeverPromptPostOrWrite() async throws {
        let cases: [Data?] = [Data("not JSON".utf8), nil, try invalidSelection(UUID(), reserved: UUID())]
        for original in cases {
            let local = Local()
            local.contents = original
            let routes = local.open()
            let peer = LinkTestService()
            peer.handle = { _ in XCTFail("No message is authorized"); throw LinkFailure.refused }
            let api = LinkChatClient(mux: peer.mux, node: "device")
            XCTAssertThrowsError(try routes.choose("Main"))
            XCTAssertThrowsError(try routes.choose("Quiet"))
            do {
                try await routes.create("Late", select: true, greeting: "Opening", client: api,
                                        authorized: { true }, confirm: { _, _ in XCTFail(); return true })
                XCTFail()
            } catch {}
            XCTAssertTrue(peer.seen.isEmpty)
            XCTAssertFalse(routes.creating)
            XCTAssertEqual(local.contents, original)
            XCTAssertEqual(local.writes, 0)
            peer.mux.close()
        }
    }

    @MainActor func testUnknownSelectionRetainsValidNamesAndDeviceReservationsOnlyOnApproval() async throws {
        let local = Local()
        let id = UUID(), reserved = UUID()
        local.contents = try invalidSelection(id, reserved: reserved)
        let routes = local.open()
        XCTAssertEqual(routes.state, .unknownSelection)
        XCTAssertThrowsError(try routes.active())
        do { _ = try await routes.review { false }; XCTFail() } catch LinkFailure.refused {}
        let declined = try await routes.review { true }
        XCTAssertThrowsError(try routes.repair(declined, approved: false))
        XCTAssertThrowsError(try routes.repair(declined, approved: true))
        XCTAssertEqual(local.writes, 0)
        let allowed = try await routes.review { true }
        try routes.repair(allowed, approved: true)
        XCTAssertThrowsError(try routes.repair(allowed, approved: true))
        XCTAssertEqual(local.writes, 1)
        let restored = local.open()
        XCTAssertEqual(try restored.active(), .main)
        XCTAssertFalse(try restored.claimDeviceChat(reserved))
        try restored.choose("Quiet")
        XCTAssertEqual(try restored.active().id, id)
        XCTAssertTrue(LinkChatBook.restore(try invalidSelection(id, reserved: id)).damaged)
    }

    @MainActor func testReviewCannotCrossFilesOwnersOrCancelledScreens() async throws {
        let a = Local(), b = Local()
        a.contents = Data([1])
        b.contents = a.contents
        let first = a.open(), second = b.open()
        let cancelled = try await first.review { true }
        first.cancelReview()
        XCTAssertThrowsError(try first.repair(cancelled, approved: true))
        let accepted = try await first.review { true }
        XCTAssertThrowsError(try second.repair(accepted, approved: true))
        a.contents = Data([2])
        XCTAssertThrowsError(try first.repair(accepted, approved: true))
        do {
            _ = try await first.review { a.contents = Data([3]); return true }
            XCTFail()
        } catch LinkFailure.closed {}
        XCTAssertEqual(a.writes, 0)
        XCTAssertEqual(b.writes, 0)
        let review = try await first.review { true }
        a.writeFailed = true
        XCTAssertThrowsError(try first.repair(review, approved: true))
        XCTAssertEqual(a.contents, Data([3]))
        XCTAssertEqual(first.state, .damaged)
        a.writeFailed = false
        XCTAssertThrowsError(try first.repair(review, approved: true))
        let retried = try await first.review { true }
        try first.repair(retried, approved: true)
        XCTAssertEqual(try first.active(), .main)
        XCTAssertEqual(a.writes, 1)
    }

    @MainActor func testUnavailableAndUnwritableStorageCannotBeReset() async throws {
        let local = Local()
        var book = LinkChatBook()
        let side = try book.proposed("Today")
        try book.insert(side, select: true)
        local.contents = try JSONEncoder().encode(book)
        local.unreadable = true
        let routes = local.open(new: true)
        XCTAssertEqual(routes.state, .unavailable)
        do { _ = try await routes.review { XCTFail(); return true }; XCTFail() }
        catch LinkFailure.refused {}
        local.unreadable = false
        routes.load()
        XCTAssertEqual(try routes.active(), side)
        local.writable = false
        XCTAssertThrowsError(try routes.beginCreation("Next"))
        XCTAssertThrowsError(try routes.choose("Main"))
        XCTAssertEqual(local.writes, 0)
        XCTAssertEqual(try routes.active(), side)
    }

    @MainActor func testSelectionIsLockedFromPromptThroughReceipt() async throws {
        let local = Local()
        let routes = local.open(new: true)
        let peer = LinkTestService()
        let api = LinkChatClient(mux: peer.mux, node: "device")
        var receivedID: String?
        peer.handle = { [weak peer] request in
            guard let peer, request.kind == 2 else { return }
            XCTAssertTrue(routes.creating)
            XCTAssertThrowsError(try routes.choose("Main"))
            if request.path == "/chat/subscribe" {
                try peer.send(request.stream, status: 200)
            } else {
                XCTAssertEqual(request.path, "/chat/stream")
                let post = try LinkWire.object(request.body)
                let id = try XCTUnwrap(post["session_id"] as? String)
                receivedID = id
                XCTAssertEqual(post["message"] as? String, "Opening")
                let receipt: LinkObject = ["message_id": "first", "session_id": id, "is_thread": true]
                try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
            }
        }
        try await routes.create("Side", select: true, greeting: "Opening", client: api, authorized: { true }) {
            label, greeting in
            XCTAssertEqual(label, "Side")
            XCTAssertEqual(greeting, "Opening")
            XCTAssertTrue(routes.creating)
            do { try routes.choose("Main"); XCTFail() } catch {}
            do { _ = try routes.beginCreation("Other"); XCTFail() } catch {}
            return true
        }
        XCTAssertFalse(routes.creating)
        XCTAssertEqual(try local.open().active().thread, try XCTUnwrap(receivedID))
        try routes.choose("Main")
        XCTAssertEqual(try routes.active(), .main)
        XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
        peer.mux.close()
    }

    @MainActor func testVanishingStorageBeforeAndAfterMessageOrOwnerLossPreventsCommit() async throws {
        enum Loss: CaseIterable { case consent, subscription, acknowledgement, owner }
        for moment in Loss.allCases {
            let local = Local()
            let routes = local.open(new: true)
            let peer = LinkTestService()
            let client = LinkChatClient(mux: peer.mux, node: "device")
            var sameOwner = true
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                if request.path == "/chat/subscribe" {
                    if moment == .subscription { local.contents = nil }
                    if moment == .owner { sameOwner = false }
                    try peer.send(request.stream, status: 200)
                } else {
                    let data = try LinkWire.object(request.body)
                    let id = try XCTUnwrap(data["session_id"] as? String)
                    local.contents = nil
                    let receipt: LinkObject = ["message_id": "send", "session_id": id, "is_thread": true]
                    try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
                }
            }
            do {
                try await routes.create("Late", select: true, greeting: "Greeting", client: client,
                                        authorized: { sameOwner }, confirm: { _, _ in
                    if moment == .consent { local.contents = nil }
                    return true
                })
                XCTFail()
            } catch {}
            XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, moment == .acknowledgement ? 1 : 0)
            XCTAssertEqual(local.writes, 1)
            XCTAssertFalse(routes.creating)
            XCTAssertFalse(routes.book?.all.contains(where: { $0.name == "Late" }) == true)
            peer.mux.close()
        }
    }

    @MainActor func testLateCompletionCannotCommitOverANewerCreationOrAnUnexpectedFile() async throws {
        let local = Local()
        let routes = local.open(new: true)
        let first = try routes.beginCreation("First")
        routes.disconnect()
        let second = try routes.beginCreation("Second")
        routes.finish(first)
        XCTAssertThrowsError(try routes.complete(first, select: true))
        XCTAssertTrue(routes.permits(second))
        var replacement = LinkChatBook()
        let side = try replacement.proposed("Replacement")
        try replacement.insert(side, select: true)
        local.contents = try JSONEncoder().encode(replacement)
        XCTAssertThrowsError(try routes.complete(second, select: true))
        XCTAssertFalse(routes.creating)
        XCTAssertEqual(routes.state, .unavailable)
        XCTAssertThrowsError(try routes.choose("Main"))
        XCTAssertEqual(local.writes, 1)
        routes.load()
        XCTAssertEqual(try routes.active(), side)
    }
}
