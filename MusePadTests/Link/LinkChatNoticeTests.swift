import Foundation
import XCTest
@testable import MusePad

/// Only the Content module decides which civil day is due. Model that
/// decision separately from the durable device-thread allowance.
@MainActor private final class NoticeFixture {
    let thread = UUID()
    var day = 1
    var revision = UUID()
    var eligible = true
    var writeFails = false
    var confirmations = 0
    var committed = Set<Int>()
    var bytes: Data
    var store: LinkChatStorage!

    init() throws {
        bytes = try JSONEncoder().encode(LinkChatBook())
        reload()
    }

    func reload() {
        store = LinkChatStorage(read: { [weak self] in self?.bytes }, write: { [weak self] bytes in
            guard let self, !self.writeFails else { throw LinkFailure.storage }
            self.bytes = bytes
        })
        store.load()
    }

    func canCreate(_ id: UUID? = nil) throws -> Bool {
        var copy = LinkChatBook.restore(bytes)
        return try copy.claimDeviceChat(id ?? thread)
    }

    func post(_ peer: LinkTestService, text: String = "Prepare",
              checked: @escaping @MainActor () -> Void = {},
              confirm: @escaping @MainActor () throws -> Void = {}) async throws {
        let due = day
        let original = revision
        let client = LinkChatClient(mux: peer.mux, node: "notice")
        try await store.postNotice(text, thread: thread, client: client, authorized: {
            checked()
            return self.eligible && self.day == due && self.revision == original
        }, beforeWrite: {
            XCTAssertFalse(try self.canCreate())
            self.confirmations += 1
            guard !self.committed.contains(due) else { throw LinkFailure.refused }
            try confirm()
            self.committed.insert(due)
        })
    }

    func deliver(_ message: String, first: Bool) async throws {
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let id = thread.uuidString.lowercased()
        var posts = 0
        peer.handle = { [weak peer] request in
            guard let peer, request.kind == 2 else { return }
            let payload = try LinkWire.object(request.body)
            XCTAssertEqual(payload["session_id"] as? String, id)
            if request.path == "/chat/subscribe" {
                let missing = first && posts == 0
                XCTAssertEqual(try self.canCreate(), missing)
                try peer.send(request.stream, status: missing ? 404 : 200, end: missing)
            } else {
                XCTAssertEqual(request.path, "/chat/stream")
                XCTAssertTrue(self.committed.contains(self.day))
                XCTAssertFalse(try self.canCreate())
                XCTAssertEqual(payload["message"] as? String, message)
                XCTAssertEqual(payload["output_modality"] as? String, "text")
                posts += 1
                let receipt: LinkObject = ["message_id": "receipt", "session_id": id, "is_thread": true]
                try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
            }
        }
        try await post(peer, text: message)
        XCTAssertEqual(posts, 1)
        XCTAssertEqual(peer.seen.filter { $0.path == "/chat/subscribe" }.count, first ? 2 : 1)
    }
}

final class LinkChatNoticeTests: XCTestCase {
    @MainActor func testSubscriptionOrLocalFailureLeavesFirst404ForNextEligibleDay() async throws {
        for fault in ["offline", "reset", "closed", "rejected", "lostAfter404", "threadWrite", "dayWrite"] {
            let f = try NoticeFixture()
            let peer = LinkTestService()
            if fault == "offline" { peer.mux.close() }
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                XCTAssertEqual(request.path, "/chat/subscribe")
                XCTAssertTrue(try f.canCreate())
                switch fault {
                case "reset": peer.mux.close()
                case "closed": try peer.send(request.stream, status: 200, end: true)
                case "rejected": try peer.send(request.stream, status: 503, end: true)
                default:
                    try peer.send(request.stream, status: 404, end: true)
                    if fault == "lostAfter404" { peer.mux.close() }
                    if fault == "threadWrite" { f.writeFails = true }
                }
            }
            do {
                try await f.post(peer, confirm: { if fault == "dayWrite" { throw LinkFailure.storage } })
                XCTFail(fault)
            } catch { XCTAssertNotEqual(error as? LinkFailure, .uncertain, fault) }
            XCTAssertTrue(f.committed.isEmpty, fault)
            XCTAssertEqual(f.confirmations, fault == "dayWrite" ? 1 : 0, fault)
            XCTAssertFalse(peer.seen.contains { $0.path == "/chat/stream" })
            peer.mux.close()
            f.day += 1
            f.writeFails = false
            f.reload()
            XCTAssertTrue(try f.canCreate())
            try await f.deliver("Next day", first: true)
            XCTAssertEqual(f.committed, [2])
        }
    }

    @MainActor func testQueuedTextCannotOutliveCancellationOwnerOrCivilTime() async throws {
        for change in ["cancel", "replace", "rewind", "advance", "zone", "disconnect"] {
            let f = try NoticeFixture()
            let peer = LinkTestService()
            let hold = try await peer.mux.open(LinkRequest("/hold"), duplex: true)
            let subscribed = expectation(description: "Subscription awaiting response")
            var subscription: UInt64 = 0
            var released = false
            var posting = false
            peer.handle = { [weak peer] request in
                if request.path == "/chat/subscribe" {
                    subscription = request.stream
                    subscribed.fulfill()
                } else if request.path == "/chat/stream" {
                    XCTFail("Obsolete notice was written")
                    try peer?.send(request.stream, status: 403, end: true)
                }
            }
            let job = Task { @MainActor in
                try await f.post(peer, text: "Old item", checked: { if released { posting = true } })
            }
            await fulfillment(of: [subscribed], timeout: 2)
            // Hold the actual writer until the scheduler has processed the
            // first 404 and reached the POST on another task.
            do {
                try await hold.write(Data([1]), revalidate: {
                    do { try peer.send(subscription, status: 404, end: true) }
                    catch { XCTFail("Missing synthetic subscription"); return false }
                    released = true
                    let limit = ContinuousClock.now.advanced(by: .seconds(2))
                    while !posting && ContinuousClock.now < limit { await Task.yield() }
                    XCTAssertTrue(posting)
                    XCTAssertEqual(f.confirmations, 0)
                    switch change {
                    case "cancel": job.cancel()
                    case "replace": f.revision = UUID()
                    case "rewind": f.day -= 1
                    case "advance": f.day += 1
                    case "zone": f.eligible = false
                    default: peer.mux.close()
                    }
                    return true
                })
            } catch { XCTAssertEqual(change, "disconnect") }
            do { try await job.value; XCTFail(change) }
            catch { XCTAssertNotEqual(error as? LinkFailure, .uncertain, change) }
            XCTAssertFalse(peer.seen.contains { $0.path == "/chat/stream" })
            XCTAssertTrue(f.committed.isEmpty)
            XCTAssertEqual(f.confirmations, 0)
            peer.mux.close()
            f.eligible = true
            f.day = 3
            f.reload()
            try await f.deliver("Replacement", first: true)
        }
    }

    @MainActor func testCancellationDuringCommitIsRecheckedBeforeFirstByte() async throws {
        for cancel in [false, true] {
            let f = try NoticeFixture()
            let peer = LinkTestService()
            defer { peer.mux.close() }
            peer.handle = { [weak peer] request in
                guard request.kind == 2 else { return }
                XCTAssertEqual(request.path, "/chat/subscribe")
                try peer?.send(request.stream, status: 404, end: true)
            }
            var pending: Task<Void, Error>?
            let job = Task { @MainActor in
                try await f.post(peer, confirm: {
                    if cancel { pending?.cancel() }
                    else { f.eligible = false }
                })
            }
            pending = job
            do { try await job.value; XCTFail() }
            catch { XCTAssertNotEqual(error as? LinkFailure, .uncertain) }
            pending = nil
            XCTAssertEqual(f.confirmations, 1)
            XCTAssertEqual(f.committed, [1])
            XCTAssertTrue(try f.canCreate())
            XCTAssertFalse(peer.seen.contains { $0.path == "/chat/stream" })
            XCTAssertFalse(peer.mux.closed)
        }
    }

    @MainActor func testLostNoticeWithFullLegacyListKeepsItsReservationWithoutKeepingTheDestination() async throws {
        let f = try NoticeFixture()
        let old = (0..<512).map { _ in UUID() }
        f.bytes = try LinkWire.encode(["rooms": [], "damaged": false,
                                      "attemptedDeviceChats": old.map(\.uuidString)])
        f.reload()
        let lost = LinkTestService()
        lost.handle = { [weak lost] request in
            guard let lost, request.kind == 2 else { return }
            if request.path == "/chat/subscribe" { try lost.send(request.stream, status: 404, end: true) }
            else { lost.mux.close() }
        }
        do { try await f.post(lost); XCTFail() } catch LinkFailure.uncertain {}
        XCTAssertEqual(lost.seen.filter { $0.path == "/chat/stream" }.count, 1)
        XCTAssertEqual(f.confirmations, 1)
        let bytes = f.bytes
        XCTAssertNil(bytes.range(of: Data(f.thread.uuidString.utf8)))
        XCTAssertNil(try LinkWire.object(bytes)["attemptedDeviceChats"])
        f.reload()
        XCTAssertFalse(try f.canCreate())
        XCTAssertFalse(try f.canCreate(try XCTUnwrap(old.first)))
        let missing = LinkTestService()
        defer { missing.mux.close() }
        missing.handle = { [weak missing] request in
            if request.kind == 2 { try missing?.send(request.stream, status: 404, end: true) }
        }
        f.day = 2
        do { try await f.post(missing); XCTFail() } catch LinkFailure.http(404, _) {}
        XCTAssertEqual(missing.seen.filter { $0.kind == 2 }.map(\.path), ["/chat/subscribe"])
        XCTAssertEqual(f.confirmations, 1)
        XCTAssertEqual(f.bytes, bytes)
        f.day = 3
        try await f.deliver("Existing chat", first: false)
        XCTAssertEqual(f.confirmations, 2)
        XCTAssertEqual(f.bytes, bytes)
        XCTAssertEqual(try f.store.active(), .main)
    }

    @MainActor func testLostReceiptDoesNotReopenTheFirstPostException() async throws {
        let f = try NoticeFixture()
        let lost = LinkTestService()
        lost.handle = { [weak lost] request in
            guard let lost, request.kind == 2 else { return }
            if request.path == "/chat/subscribe" {
                try lost.send(request.stream, status: 404, end: true)
            } else {
                XCTAssertEqual(f.committed, [1])
                XCTAssertFalse(try f.canCreate())
                lost.mux.close()
            }
        }
        do { try await f.post(lost); XCTFail() } catch LinkFailure.uncertain {}
        XCTAssertEqual(lost.seen.filter { $0.path == "/chat/stream" }.count, 1)
        f.reload()
        let gone = LinkTestService()
        defer { gone.mux.close() }
        gone.handle = { [weak gone] request in
            guard request.kind == 2 else { return }
            try gone?.send(request.stream, status: 404, end: true)
        }
        f.day = 2
        do { try await f.post(gone); XCTFail() } catch LinkFailure.http(404, _) {}
        XCTAssertEqual(gone.seen.filter { $0.kind == 2 }.map(\.path), ["/chat/subscribe"])
        XCTAssertEqual(f.confirmations, 1)
        XCTAssertEqual(f.committed, [1])
    }

    @MainActor func testNewScheduleDaysDoNotConsumeVersionApprovalOrChangeVisibleChat() async throws {
        let f = try NoticeFixture()
        let update = UUID()
        let draft = try f.store.beginCreation("Local")
        try await f.deliver("First", first: true)
        XCTAssertTrue(f.store.permits(draft))
        try f.store.complete(draft, select: true)
        XCTAssertTrue(try f.canCreate(update))
        f.day += 1
        f.reload()
        try await f.deliver("Second", first: false)
        XCTAssertEqual(f.committed, [1, 2])
        XCTAssertEqual(f.confirmations, 2)
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let client = LinkChatClient(mux: peer.mux, node: "test")
        do {
            try await f.store.postUpdate("Version", thread: update, client: client,
                                         authorized: { false }, beforePost: { XCTFail() })
            XCTFail()
        } catch LinkFailure.refused {}
        XCTAssertTrue(peer.seen.isEmpty)
        XCTAssertTrue(try f.canCreate(update))
        XCTAssertEqual(try f.store.active(), draft.room)
        XCTAssertEqual(f.store.book?.rooms, [draft.room])
    }

    @MainActor func testRevocationDuringBodyTransferStopsLaterChunksWithoutNewCommit() async throws {
        let f = try NoticeFixture()
        let peer = LinkTestService()
        defer { peer.mux.close() }
        peer.handle = { [weak peer] request in
            if request.path == "/chat/subscribe" {
                try peer?.send(request.stream, status: 404, end: true)
            } else if request.kind == 4 {
                f.eligible = false
            }
        }
        // Exercise the shared transport's multi-chunk path independently
        // of the scheduler's much smaller input limit.
        do { try await f.post(peer, text: String(repeating: "x", count: 65_536)); XCTFail() }
        catch LinkFailure.uncertain {}
        XCTAssertEqual(f.confirmations, 1)
        XCTAssertEqual(f.committed, [1])
        XCTAssertFalse(try f.canCreate())
        XCTAssertEqual(peer.seen.filter { $0.kind == 4 }.map { $0.body.count }, [16_384])
        XCTAssertFalse(peer.seen.contains { $0.kind == 4 && $0.closed })
    }

    @MainActor func testWriterChecksAgainAfterCommitAndDoesNotCloseUnrelatedStreams() async throws {
        let peer = LinkTestService()
        defer { peer.mux.close() }
        var allowed = true
        var calls = 0
        let admission = LinkMultiplexer.Admission {
            calls += 1
            allowed = false
        }
        peer.handle = { [weak peer] request in
            guard request.kind == 2 else { return }
            XCTAssertEqual(request.path, "/ordinary")
            try peer?.send(request.stream, status: 200, end: true)
        }
        for _ in 0..<2 {
            allowed = true
            do {
                _ = try await peer.mux.request(LinkRequest("/expired"), admission: admission,
                                               authorized: { allowed })
                XCTFail()
            } catch LinkFailure.refused {}
        }
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(admission.started)
        let reply = try await peer.mux.request(LinkRequest("/ordinary"))
        XCTAssertTrue(reply.success)
        XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map(\.path), ["/ordinary"])
    }
}

extension LinkChatNoticeTests {
    @MainActor func testOnlyAnEntireUncontradictedDeviceRefusalAllowsAnotherApplicationAttempt() async throws {
        let denied = #"{"accepted":false}"#
        let cases: [(status: Int, body: String, dropped: Bool, headers: [(String, String)], retry: Bool)] = [
            (200, denied, false, [], true),
            (200, " { \"accepted\" : false }\r\n", false, [("Content-Type", "application/json")], true),
            (200, #"{"result":{"accepted":false}}"#, false, [], true),
            (200, #"{"status":"declined"}"#, false, [], true),
            (200, denied, true, [], false),
            (201, denied, false, [], false),
            (202, denied, false, [], false),
            (204, denied, false, [], false),
            (206, denied, false, [], false),
            (200, denied, false, [("Retry-After", "90"), ("Retry-After", "12")], false),
            (200, denied, false, [("Retry-After", "bad")], false),
            (200, denied, false, [("Content-Length", "75")], false),
            (200, denied, false, [("Content-Type", "text/plain")], false),
            (200, #"{"ok":false}"#, false, [], false),
            (200, denied, false, [("X-Message-ID", "one")], false),
            (200, #"{"accepted":false,"message_id":"one"}"#, false, [], false),
            (200, #"{"result":{"accepted":false,"reply_to_message_id":"one"}}"#, false, [], false),
            (200, #"{"accepted":false,"payload":{"accepted":true}}"#, false, [], false),
            (200, #"{"accepted":true,"accepted":false}"#, false, [], false),
            (200, #"{"accepted":false,}"#, false, [], false),
            (200, #"{"accepted":0}"#, false, [], false),
            (200, #"{"accepted":false}{}"#, false, [], false),
            (200, #"{"status":"failed"}"#, false, [], false),
            (403, #"{"message_id":"one"}"#, false, [], false),
            (403, #"{"accepted":true}"#, true, [], false),
            (410, #"{"accepted":false,"message_id":"one"}"#, true, [], false),
            (429, #"{"result":{"accepted":true}}"#, false, [("Retry-After", "90")], false),
            (503, denied, false, [], false)
        ]
        for item in cases {
            let f = try NoticeFixture()
            let peer = LinkTestService()
            defer { peer.mux.close() }
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                if request.path == "/chat/subscribe" {
                    try peer.send(request.stream, status: 200)
                    return
                }
                XCTAssertEqual(request.path, "/chat/stream")
                let bytes = Data(item.body.utf8)
                try peer.send(request.stream, status: item.status, body: bytes.prefix(4), headers: item.headers)
                try peer.send(request.stream, body: bytes.dropFirst(4), end: !item.dropped)
                if item.dropped { peer.mux.close() }
            }
            do { try await f.post(peer); XCTFail("Not a valid receipt") }
            catch {
                if item.retry { XCTAssertTrue(error is LinkDevicePost.Declined, item.body) }
                else { XCTAssertEqual(error as? LinkFailure, .uncertain, item.body) }
            }
            XCTAssertEqual(f.confirmations, 1)
            XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
        }
    }

    @MainActor func testOnlyActualMessageRefusalsPermitRetryEvenWhenResponseBodyIsLost() async throws {
        for code in [400, 401, 403, 404, 405, 410, 413, 415, 422, 429, 200, 408, 409, 500, 503] {
            for dropped in [false, true] {
                let f = try NoticeFixture()
                let peer = LinkTestService()
                defer { peer.mux.close() }
                peer.handle = { [weak peer] request in
                    guard let peer, request.kind == 2 else { return }
                    if request.path == "/chat/subscribe" {
                        try peer.send(request.stream, status: 200)
                        return
                    }
                    XCTAssertEqual(request.path, "/chat/stream")
                    XCTAssertEqual(f.committed, [1])
                    try peer.send(request.stream, status: code, body: Data("{}".utf8),
                                  headers: [("retry-after", "91")], end: !dropped)
                    if dropped { peer.mux.close() }
                }
                do { try await f.post(peer); XCTFail("Missing valid receipt") }
                catch {
                    if [200, 408, 409, 500, 503].contains(code) {
                        XCTAssertEqual(error as? LinkFailure, .uncertain)
                    } else {
                        XCTAssertEqual(error as? LinkFailure, .http(code, code == 429 ? 91 : nil))
                    }
                }
                XCTAssertEqual(f.confirmations, 1)
                XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
            }
        }
    }
}

extension LinkChatNoticeTests {
    @MainActor func testSubscriptionCooldownIsNeverConfusedWithAPostRefusalOrPostReceipt() async throws {
        for code in [429, 503] {
            for afterReceipt in [false, true] {
                let f = try NoticeFixture()
                let peer = LinkTestService()
                defer { peer.mux.close() }
                var sent = false
                peer.handle = { [weak peer] request in
                    guard let peer, request.kind == 2 else { return }
                    if request.path == "/chat/stream" {
                        sent = true
                        let receipt: LinkObject = ["message_id": "one", "session_id": f.thread.uuidString.lowercased(),
                                                   "is_thread": true]
                        try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
                    } else if afterReceipt && !sent {
                        try peer.send(request.stream, status: 404, end: true)
                    } else {
                        try peer.send(request.stream, status: code, headers: [("Retry-After", "85")], end: true)
                    }
                }
                if afterReceipt { try await f.post(peer) }
                else {
                    do { try await f.post(peer); XCTFail("Subscription refused") }
                    catch { XCTAssertEqual(error as? LinkFailure, .http(code, 85)) }
                }
                XCTAssertEqual(sent, afterReceipt)
                XCTAssertEqual(f.confirmations, afterReceipt ? 1 : 0)
            }
        }
    }
}
