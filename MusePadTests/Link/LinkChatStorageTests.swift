import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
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

    private func legacy(_ side: UUID, selected: Bool, reservations: [UUID]) throws -> Data {
        var fields: LinkObject = ["rooms": [["id": side.uuidString, "name": "Quiet"]],
                                  "damaged": false, "attemptedDeviceChats": reservations.map(\.uuidString)]
        if selected { fields["selected"] = side.uuidString }
        return try LinkWire.encode(fields)
    }

    @MainActor func testLegacyReservationsMigrateOncePreservingBothSelectedAndUnselectedChats() async throws {
        let old = (0..<512).map { _ in UUID() }
        let first = try XCTUnwrap(old.first)
        let last = try XCTUnwrap(old.last)
        for selected in [true, false] {
            let local = Local()
            let side = UUID()
            local.contents = try legacy(side, selected: selected, reservations: old)
            let routes = local.open()
            XCTAssertEqual(try routes.active().id, selected ? side : nil)
            XCTAssertEqual(routes.book?.rooms, [LinkDestination(name: "Quiet", id: side)])
            XCTAssertEqual(local.writes, 1)
            let bytes = try XCTUnwrap(local.contents)
            let fields = try LinkWire.object(bytes)
            XCTAssertNil(fields["attemptedDeviceChats"])
            XCTAssertNil(bytes.range(of: Data(first.uuidString.utf8)))
            XCTAssertNil(bytes.range(of: Data(last.uuidString.lowercased().utf8)))
            let entries = try XCTUnwrap(fields["deviceReservations"] as? [String])
            XCTAssertEqual(entries.count, old.count)
            #if canImport(CryptoKit)
            let marker = Data(SHA256.hash(data: Data(first.uuidString.utf8)))
            XCTAssertTrue(entries.contains(marker.base64EncodedString()))
            XCTAssertTrue(entries.allSatisfy { Data(base64Encoded: $0)?.count == 32 })
            #elseif os(Linux)
            XCTAssertTrue(entries.allSatisfy { Data(base64Encoded: $0)?.count == 20 })
            #endif
            XCTAssertFalse(try routes.claimDeviceChat(first))
            XCTAssertThrowsError(try routes.claimDeviceChat(side))
            XCTAssertEqual(local.writes, 1)
            let next = UUID()
            XCTAssertTrue(try routes.claimDeviceChat(next))
            XCTAssertEqual(local.writes, 2)
            let restored = local.open()
            XCTAssertFalse(try restored.claimDeviceChat(first))
            XCTAssertFalse(try restored.claimDeviceChat(last))
            XCTAssertFalse(try restored.claimDeviceChat(next))
            XCTAssertEqual(try restored.active().id, selected ? side : nil)
            XCTAssertEqual(local.writes, 2)
        }
    }

    @MainActor func testReservationMigrationFailureKeepsOriginalForExplicitRetryAndNeverOverwritesReplacement() async throws {
        let side = UUID(), dedicated = UUID()
        let original = try legacy(side, selected: true, reservations: [dedicated])
        for failure in ["locked", "readOnly", "write"] {
            let local = Local()
            local.contents = original
            local.unreadable = failure == "locked"
            local.writable = failure != "readOnly"
            local.writeFailed = failure == "write"
            let routes = local.open(new: true)
            XCTAssertEqual(routes.state, .unavailable, failure)
            XCTAssertFalse(routes.state.canRepair)
            XCTAssertThrowsError(try routes.active())
            XCTAssertThrowsError(try routes.claimDeviceChat(dedicated))
            XCTAssertEqual(local.contents, original)
            XCTAssertEqual(local.writes, 0)
            local.unreadable = false
            local.writable = true
            local.writeFailed = false
            routes.load()
            XCTAssertEqual(try routes.active().id, side)
            XCTAssertFalse(try routes.claimDeviceChat(dedicated))
            XCTAssertEqual(local.writes, 1)
        }

        var other = LinkChatBook()
        let replacement = try other.proposed("Another chat")
        try other.insert(replacement, select: true)
        let different = try other.serialized()
        var file = original
        let changed = LinkChatStorage(read: { file }, write: { _ in XCTFail("A stale migration overwrote a new chat") },
                                      writable: { file = different; return true })
        changed.load()
        XCTAssertEqual(changed.state, .unavailable)
        XCTAssertEqual(file, different)
        changed.load()
        XCTAssertEqual(try changed.active(), replacement)
        let ignored = LinkChatStorage(read: { original }, write: { _ in })
        ignored.load()
        XCTAssertEqual(ignored.state, .unavailable)
    }

    @MainActor func testInvalidReservationDataIsNotRewrittenOrTreatedAsAnEmptyBook() async throws {
        let old = UUID()
        var book = LinkChatBook()
        XCTAssertTrue(try book.claimDeviceChat(old))
        let fields = try LinkWire.object(book.serialized())
        let marks = try XCTUnwrap(fields["deviceReservations"] as? [String])
        let bad: [LinkObject] = [
            ["deviceReservations": [Data([1]).base64EncodedString()]],
            ["deviceReservations": marks + marks],
            ["deviceChatGeneration": "invalid"],
            ["deviceChatGeneration": NSNull()],
            ["deviceReservations": marks, "attemptedDeviceChats": [old.uuidString]],
            ["deviceReservations": marks, "rooms": [["id": old.uuidString, "name": "Quiet"]]],
            ["attemptedDeviceChats": (0..<513).map { _ in UUID().uuidString }]
        ]
        for patch in bad {
            let initial: LinkObject = ["rooms": [], "damaged": false]
            let original = try LinkWire.encode(initial.merging(patch) { _, b in b })
            let local = Local()
            local.contents = original
            let routes = local.open()
            XCTAssertEqual(routes.state, .damaged)
            XCTAssertNil(routes.book)
            XCTAssertEqual(local.writes, 0)
            XCTAssertEqual(local.contents, original)
            XCTAssertThrowsError(try routes.claimDeviceChat(UUID()))
        }
    }

    func testReservationFileBoundDoesNotEvictOldIDsOrBlockExistingDestinations() throws {
        var book = LinkChatBook()
        let first = UUID()
        XCTAssertTrue(try book.claimDeviceChat(first))
        let limit = LinkChatBook.reservationLimit
        XCTAssertEqual(limit, 32_768)
        for _ in 1..<limit {
            guard try book.claimDeviceChat(UUID()) else { return XCTFail("A distinct reservation was dropped") }
        }
        let bytes = try book.serialized()
        XCTAssertLessThanOrEqual(bytes.count, 47 * limit + 256)
        var cold = LinkChatBook.restore(bytes)
        XCTAssertFalse(try cold.claimDeviceChat(first))
        XCTAssertThrowsError(try cold.claimDeviceChat(UUID())) { error in
            XCTAssertEqual(error as? LinkFailure, .tooLarge)
        }
        let side = try cold.proposed("Study")
        try cold.insert(side, select: true)
        XCTAssertEqual(try cold.active(), side)
        XCTAssertFalse(try cold.needsDeviceChat(first))
        let ordinary = try cold.transferable()
        XCTAssertLessThan(ordinary.count, 256)
        XCTAssertNil(try LinkWire.object(ordinary)["deviceReservations"])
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

    @MainActor func testFullRepairRetiresSavedDeviceThreadsAndOnlyNewOnesCanUseFirst404() async throws {
        for damage in [nil, Data([0xff])] as [Data?] {
            let local = Local()
            let routes = local.open(new: true)
            let old = UUID()
            XCTAssertTrue(try routes.claimDeviceChat(old))
            local.contents = damage
            routes.load()
            XCTAssertEqual(routes.state, damage == nil ? .missing : .damaged)
            let peer = LinkTestService()
            defer { peer.mux.close() }
            peer.handle = { _ in XCTFail("A retired thread must not even subscribe"); throw LinkFailure.refused }
            let api = LinkChatClient(mux: peer.mux, node: "test")
            let notice = damage == nil
            var publications = 0
            @MainActor func send(_ id: UUID, generation: UUID?) async throws {
                if notice {
                    try await routes.postNotice("Notice", thread: id, generation: generation,
                                                client: api, authorized: { true }) { publications += 1 }
                } else {
                    try await routes.postUpdate("Version", thread: id, generation: generation,
                                                client: api, authorized: { true }) { publications += 1 }
                }
            }
            do { try await send(old, generation: nil); XCTFail() } catch LinkFailure.refused {}
            let cancelled = try await routes.review { true }
            XCTAssertThrowsError(try routes.repair(cancelled, approved: false))
            XCTAssertEqual(local.contents, damage)
            XCTAssertNil(routes.book)
            let locked = try await routes.review { true }
            local.writable = false
            XCTAssertThrowsError(try routes.repair(locked, approved: true))
            XCTAssertEqual(local.contents, damage)
            XCTAssertNil(routes.book)
            local.writable = true
            let review = try await routes.review { true }
            try routes.repair(review, approved: true)
            let generation = try XCTUnwrap(routes.book?.deviceChatGeneration)
            routes.load()
            XCTAssertEqual(routes.book?.deviceChatGeneration, generation)
            do { try await send(old, generation: nil); XCTFail() } catch LinkFailure.refused {}
            XCTAssertTrue(peer.seen.isEmpty)
            XCTAssertEqual(publications, 0)

            let new = UUID()
            let id = new.uuidString.lowercased()
            var accepted = false
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                XCTAssertEqual(try LinkWire.object(request.body)["session_id"] as? String, id)
                if request.path == "/chat/subscribe" {
                    try peer.send(request.stream, status: accepted ? 200 : 404, end: !accepted)
                } else {
                    XCTAssertEqual(request.path, "/chat/stream")
                    XCTAssertEqual(publications, 1)
                    accepted = true
                    let receipt: LinkObject = ["message_id": "sent", "is_thread": true, "session_id": id]
                    try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
                }
            }
            try await send(new, generation: generation)
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map { $0.path },
                           ["/chat/subscribe", "/chat/stream", "/chat/subscribe"])
            routes.load()
            accepted = false
            do { try await send(new, generation: generation); XCTFail() } catch LinkFailure.http(404, _) {}
            XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
            XCTAssertEqual(publications, 1)
            XCTAssertEqual(try routes.active(), .main)
            XCTAssertFalse(try routes.claimDeviceChat(new))
            local.contents = damage
            routes.load()
            let another = try await routes.review { true }
            try routes.repair(another, approved: true)
            XCTAssertNotEqual(try XCTUnwrap(routes.book?.deviceChatGeneration), generation)
            do { try await send(new, generation: generation); XCTFail() } catch LinkFailure.refused {}
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.count, 4)
        }
    }

    @MainActor func testRepairGenerationRequiresReadbackSurvivesChoiceRepairAndStaysWithPairing() async throws {
        var bytes: Data? = nil
        var unreadable = false
        let routes = LinkChatStorage(read: {
            guard !unreadable else { throw LinkFailure.locked }
            return bytes
        }, write: { bytes = $0; unreadable = true })
        routes.load()
        let review = try await routes.review { true }
        XCTAssertThrowsError(try routes.repair(review, approved: true))
        XCTAssertEqual(routes.state, .unavailable)
        XCTAssertNil(routes.book)
        unreadable = false
        routes.load()
        let generation = try XCTUnwrap(routes.book?.deviceChatGeneration)
        var book = try routes.checkedBook()
        let side = try book.proposed("Study")
        try book.insert(side, select: true)
        let used = UUID()
        XCTAssertTrue(try book.claimDeviceChat(used))
        let carried = LinkChatBook.restore(try book.transferable())
        XCTAssertNil(carried.deviceChatGeneration)
        XCTAssertTrue(try carried.needsDeviceChat(used))
        XCTAssertEqual(try carried.active(), side)

        var damaged = try LinkWire.object(book.serialized())
        damaged["selected"] = UUID().uuidString
        let local = Local()
        local.contents = try LinkWire.encode(damaged)
        let choice = local.open()
        XCTAssertEqual(choice.state, .unknownSelection)
        let allowed = try await choice.review { true }
        try choice.repair(allowed, approved: true)
        try choice.choose(destination: side)
        let restored = local.open()
        XCTAssertEqual(restored.book?.deviceChatGeneration, generation)
        XCTAssertEqual(try restored.active(), side)
        XCTAssertFalse(try restored.claimDeviceChat(used))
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

    @MainActor func testGreetingCancellationAtWriterStopsQueuedPostButWarnsAfterHandoff() async throws {
        for afterHandoff in [false, true] {
            let local = Local()
            let routes = local.open(new: true)
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let api = LinkChatClient(mux: peer.mux, node: "device")
            let blocker = try await peer.mux.open(LinkRequest("/hold"), duplex: true)
            let subscribed = expectation(description: "Waiting for the new chat")
            let posting = expectation(description: "First message ready for the writer")
            var stream: UInt64 = 0
            var released = false
            var ready = false
            var writing = false
            var warnings = 0
            var pending: Task<Void, Error>?
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                if request.path == "/chat/subscribe" {
                    stream = request.stream
                    subscribed.fulfill()
                } else {
                    XCTAssertEqual(request.path, "/chat/stream")
                    XCTAssertTrue(afterHandoff)
                    pending?.cancel()
                    try peer.reset(request.stream)
                }
            }
            let job = Task { @MainActor in
                try await routes.create("Reading", select: true, greeting: "First", client: api,
                                        authorized: {
                    if released && !ready { ready = true; posting.fulfill() }
                    // Cancellation while the writer is running must take
                    // effect before its queued stream reset can be processed.
                    if writing && !afterHandoff { pending?.cancel() }
                    return true
                }, onUnconfirmed: { warnings += 1 }, confirm: { _, _ in true })
            }
            pending = job
            await fulfillment(of: [subscribed], timeout: 2)
            try await blocker.write(Data([1]), revalidate: {
                do { try peer.send(stream, status: 404, end: true) }
                catch { XCTFail("Could not release the subscription"); return false }
                released = true
                await self.fulfillment(of: [posting], timeout: 2)
                writing = true
                return true
            })
            do { try await job.value; XCTFail() }
            catch { XCTAssertEqual(error as? LinkChatIssue, afterHandoff ? .unconfirmed : nil) }
            pending = nil
            XCTAssertEqual(warnings, afterHandoff ? 1 : 0)
            XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, afterHandoff ? 1 : 0)
            XCTAssertEqual(try routes.active(), .main)
            XCTAssertEqual(local.writes, 1)
            XCTAssertFalse(routes.creating)
            XCTAssertFalse(peer.mux.closed)
        }
    }

    @MainActor func testReadOnlyAfterGreetingNeedsAMatchingReceiptAndCurrentApprovalForStorageError() async throws {
        enum Outcome: CaseIterable { case accepted, conflict, noReceipt, lost, disconnected, revoked }
        for missing in [false, true] {
            for outcome in Outcome.allCases {
                let local = Local()
                var book = LinkChatBook()
                let original = try book.proposed("Current")
                try book.insert(original, select: true)
                let bytes = try book.serialized()
                local.contents = bytes
                let routes = local.open()
                let peer = LinkTestService()
                defer { peer.mux.close() }
                let client = LinkChatClient(mux: peer.mux, node: "device")
                var permitted = true
                var warnings = 0
                peer.handle = { [weak peer] frame in
                    guard let peer, frame.kind == 2 else { return }
                    if frame.path == "/chat/subscribe" {
                        XCTAssertTrue(local.writable, "No further subscription after the book became read-only")
                        try peer.send(frame.stream, status: missing ? 404 : 200, end: missing)
                        return
                    }
                    XCTAssertEqual(frame.path, "/chat/stream")
                    let id = try XCTUnwrap(LinkWire.object(frame.body)["session_id"] as? String)
                    XCTAssertNotEqual(id, original.thread)
                    local.writable = false
                    var reply: LinkObject = ["message_id": "accepted", "is_thread": true, "session_id": id]
                    switch outcome {
                    case .accepted: break
                    case .conflict: reply["session_id"] = original.thread
                    case .noReceipt: reply["message_id"] = nil
                    case .lost: try peer.reset(frame.stream); return
                    case .disconnected: routes.disconnect()
                    case .revoked: permitted = false
                    }
                    try peer.send(frame.stream, status: 200, body: LinkWire.encode(reply), end: true)
                }
                do {
                    try await routes.create("New", select: true, greeting: "First", client: client,
                                            authorized: { permitted }, onUnconfirmed: { warnings += 1 },
                                            confirm: { _, _ in true })
                    XCTFail("No destination can be saved")
                } catch {
                    XCTAssertEqual(error as? LinkChatIssue, outcome == .accepted ? .storage : .unconfirmed)
                }
                XCTAssertEqual(warnings, outcome == .accepted ? 0 : 1)
                XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map { $0.path }, ["/chat/subscribe", "/chat/stream"])
                XCTAssertFalse(routes.creating)
                XCTAssertEqual(local.writes, 0)
                XCTAssertEqual(local.contents, bytes)
                XCTAssertEqual(try routes.active(), original)
            }
        }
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
            } catch {
                if moment == .acknowledgement { XCTAssertEqual(error as? LinkChatIssue, .storage) }
            }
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
