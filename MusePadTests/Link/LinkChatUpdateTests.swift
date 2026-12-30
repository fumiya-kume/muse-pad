import Foundation
import XCTest
@testable import MusePad

@MainActor private final class UpdateDevice {
    var bytes: Data?
    var writable = true
    var writeFails = false
    var savingVersion = true
    var versionSent = false
    var revision = UUID()
    var approvals = 0
    var onValidation: () -> Void = {}
    let thread = UUID()
    var storage: LinkChatStorage!

    init() throws {
        bytes = try JSONEncoder().encode(LinkChatBook())
        reopen()
    }

    func reopen() {
        let store = LinkChatStorage(read: { [weak self] in self?.bytes }, write: { [weak self] in
            guard let self, self.writable, !self.writeFails else { throw LinkFailure.storage }
            self.bytes = $0
        }, writable: { [weak self] in self?.writable == true })
        store.load()
        storage = store
    }

    func submit(to peer: LinkTestService) async throws {
        let grant = revision
        let client = LinkChatClient(mux: peer.mux, node: "test")
        try await storage.postUpdate("Version", thread: thread, client: client,
                                     authorized: { [weak self] in
            self?.onValidation()
            return self?.revision == grant
        }) {
            self.approvals += 1
            guard self.savingVersion, !self.versionSent else { throw LinkFailure.storage }
            self.versionSent = true
        }
    }

    func canCreate() throws -> Bool {
        var book = LinkChatBook.restore(try XCTUnwrap(bytes))
        return try book.claimDeviceChat(thread)
    }

    func successfulFirstPost(to peer: LinkTestService) async throws {
        let id = thread.uuidString.lowercased()
        peer.handle = { [weak peer] request in
            guard let peer, request.kind == 2 else { return }
            XCTAssertEqual(try LinkWire.object(request.body)["session_id"] as? String, id)
            switch request.path {
            case "/chat/subscribe":
                if self.versionSent { try peer.send(request.stream, status: 200) }
                else { try peer.send(request.stream, status: 404, end: true) }
            case "/chat/stream":
                XCTAssertTrue(self.versionSent)
                XCTAssertFalse(try self.canCreate())
                let reply: LinkObject = ["message_id": "sent", "session_id": id, "is_thread": true]
                try peer.send(request.stream, status: 200, body: LinkWire.encode(reply), end: true)
            default: XCTFail("Unexpected request")
            }
        }
        try await submit(to: peer)
        XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map { $0.path },
                       ["/chat/subscribe", "/chat/stream", "/chat/subscribe"])
        peer.mux.close()
    }
}

final class LinkChatUpdateTests: XCTestCase {
    @MainActor func testNewVersionDestinationCanPostAfter512OldReservationsButNoOldIDCanCreateAgain() async throws {
        let device = try UpdateDevice()
        let older = (0..<512).map { _ in UUID() }
        let retired = try XCTUnwrap(older.first)
        device.bytes = try LinkWire.encode(["rooms": [], "damaged": false,
                                            "attemptedDeviceChats": older.map(\.uuidString)])
        device.reopen()
        XCTAssertTrue(try device.canCreate())
        try await device.successfulFirstPost(to: LinkTestService())
        XCTAssertEqual(device.approvals, 1)
        let saved = try XCTUnwrap(device.bytes)
        XCTAssertNil(saved.range(of: Data(device.thread.uuidString.utf8)))
        XCTAssertNil(saved.range(of: Data(retired.uuidString.utf8)))
        device.reopen()
        XCTAssertFalse(try device.canCreate())
        let peer = LinkTestService()
        defer { peer.mux.close() }
        peer.handle = { [weak peer] request in
            if request.kind == 2 { try peer?.send(request.stream, status: 404, end: true) }
        }
        let api = LinkChatClient(mux: peer.mux, node: "unit")
        do {
            try await device.storage.postUpdate("New version", thread: retired, client: api, authorized: { true },
                                                beforePost: { XCTFail("An earlier 404 exception was reused") })
            XCTFail()
        } catch LinkFailure.http(404, _) {}
        XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map(\.path), ["/chat/subscribe"])
        XCTAssertEqual(device.bytes, saved)
        XCTAssertEqual(device.approvals, 1)
    }

    @MainActor func testFinalPublicationFailureReturns404ReservationOnlyToTheUnchangedBook() async throws {
        for replaced in [false, true] {
            let device = try UpdateDevice()
            var other = LinkChatBook()
            let destination = try other.proposed("Other")
            try other.insert(destination, select: true)
            let replacement = try other.serialized()
            let peer = LinkTestService()
            defer { peer.mux.close() }
            peer.handle = { [weak peer] request in
                if request.kind == 2 { try peer?.send(request.stream, status: 404, end: true) }
            }
            let api = LinkChatClient(mux: peer.mux, node: "unit")
            var finalChecks = 0
            do {
                try await device.storage.postUpdate("Version", thread: device.thread, client: api, authorized: { true }) {
                    XCTAssertFalse(try device.canCreate())
                    try LinkMultiplexer.Admission.atHandoff { check in
                        XCTAssertTrue(check())
                        finalChecks += 1
                        if replaced { device.bytes = replacement }
                        throw LinkFailure.storage
                    }
                }
                XCTFail()
            } catch LinkFailure.storage {}
            XCTAssertEqual(finalChecks, 1)
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map(\.path), ["/chat/subscribe"])
            if replaced {
                XCTAssertEqual(device.bytes, replacement)
                XCTAssertEqual(device.storage.state, .unavailable)
            }
            device.reopen()
            XCTAssertEqual(try device.storage.active(), replaced ? destination : .main)
            XCTAssertTrue(try device.canCreate())
            try await device.successfulFirstPost(to: LinkTestService())
        }
    }

    @MainActor func testFailedPreconditionsAndInterruptedSubscriptionPreserveFirst404Allowance() async throws {
        for failure in ["offline", "storage", "busy", "closed", "lost", "closedAfter404", "withdrawn", "unwritable", "write", "version"] {
            let device = try UpdateDevice()
            let peer = LinkTestService()
            var draft: LinkChatStorage.Creation?
            switch failure {
            case "offline": peer.mux.close()
            case "storage": device.writable = false
            case "write": device.writeFails = true
            case "busy": draft = try device.storage.beginCreation("Other")
            case "version": device.savingVersion = false
            default: break
            }
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                XCTAssertEqual(request.path, "/chat/subscribe")
                XCTAssertTrue(try device.canCreate())
                if failure == "withdrawn" { device.revision = UUID() }
                if failure == "unwritable" { device.writable = false }
                if failure == "lost" { peer.mux.close(); return }
                try peer.send(request.stream, status: failure == "closed" ? 200 : 404, end: true)
                if failure == "closedAfter404" { peer.mux.close() }
            }
            do { try await device.submit(to: peer); XCTFail(failure) }
            catch { XCTAssertNotEqual(error as? LinkFailure, .uncertain) }
            XCTAssertFalse(device.versionSent, failure)
            XCTAssertEqual(device.approvals, failure == "version" ? 1 : 0)
            XCTAssertFalse(peer.seen.contains { $0.path == "/chat/stream" })
            if let draft { device.storage.finish(draft) }
            peer.mux.close()
            device.savingVersion = true
            device.writable = true
            device.writeFails = false
            device.reopen()
            XCTAssertTrue(try device.canCreate())
            try await device.successfulFirstPost(to: LinkTestService())
        }
    }

    @MainActor func testLostReceiptRetainsBothMarkersAndPreventsASecondCreation() async throws {
        let device = try UpdateDevice()
        let first = LinkTestService()
        first.handle = { [weak first] request in
            guard let first, request.kind == 2 else { return }
            if request.path == "/chat/subscribe" { try first.send(request.stream, status: 404, end: true) }
            else {
                XCTAssertEqual(request.path, "/chat/stream")
                XCTAssertTrue(device.versionSent)
                first.mux.close()
            }
        }
        do { try await device.submit(to: first); XCTFail() }
        catch LinkFailure.uncertain {}
        XCTAssertEqual(first.seen.filter { $0.path == "/chat/stream" }.count, 1)
        device.reopen()
        XCTAssertFalse(try device.canCreate())
        XCTAssertTrue(device.versionSent)
        let second = LinkTestService()
        defer { second.mux.close() }
        second.handle = { [weak second] request in
            if request.kind == 2 { try second?.send(request.stream, status: 404, end: true) }
        }
        do { try await device.submit(to: second); XCTFail() } catch LinkFailure.http(404, _) {}
        XCTAssertEqual(device.approvals, 1)
        XCTAssertEqual(second.seen.filter { $0.kind == 2 }.map { $0.path }, ["/chat/subscribe"])
    }

    @MainActor func testInvalidatedStorageNeverConsumesVersion() async throws {
        for broken in [nil, Data([0])] as [Data?] {
            let device = try UpdateDevice()
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let original = device.bytes
            peer.handle = { [weak peer] request in
                guard request.kind == 2 else { return }
                device.bytes = broken
                try peer?.send(request.stream, status: 200)
            }
            do { try await device.submit(to: peer); XCTFail() } catch {}
            XCTAssertEqual(device.approvals, 0)
            XCTAssertFalse(device.versionSent)
            XCTAssertEqual(device.bytes, broken)
            XCTAssertEqual(peer.seen.filter { $0.kind == 2 }.map { $0.path }, ["/chat/subscribe"])
            device.bytes = original
            device.reopen()
            try await device.successfulFirstPost(to: LinkTestService())
        }
    }

    @MainActor func testWaitingWriterCannotPostAfterRevocationEvenWhenPermissionReturns() async throws {
        for condition in ["sharing", "storage", "voice"] {
            let device = try UpdateDevice()
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let blocker = try await peer.mux.open(LinkRequest("/test"), duplex: true)
            let started = expectation(description: "Subscribed, awaiting headers")
            var stream: UInt64 = 0
            var released = false
            var checked = false
            let approval = device.revision
            device.onValidation = { if released { checked = true } }
            peer.handle = { [weak peer] request in
                if request.path == "/chat/subscribe" {
                    stream = request.stream
                    started.fulfill()
                } else if request.path == "/chat/stream" {
                    XCTFail("A revoked message reached the service")
                    try peer?.send(request.stream, status: 403, end: true)
                }
            }
            let job = Task { @MainActor in
                if condition == "voice" {
                    let api = LinkChatClient(mux: peer.mux, node: "unit")
                    let item = LinkAttachment(file: "voice_note.wav", mime: "audio/wav", bytes: Data([1]))
                    let post = LinkPost(destination: .main, text: "", voice: true, attachment: item)
                    _ = try await api.post(post, creating: false, uploadAllowed: {
                        if released { checked = true }
                        return device.revision == approval
                    })
                } else { try await device.submit(to: peer) }
            }
            await fulfillment(of: [started], timeout: 2)
            try await blocker.write(Data([0]), revalidate: {
                released = true
                do { try peer.send(stream, status: 200) }
                catch { XCTFail("Could not release synthetic subscription"); return false }
                let limit = ContinuousClock.now.advanced(by: .seconds(2))
                while !checked && device.approvals == 0 && ContinuousClock.now < limit { await Task.yield() }
                XCTAssertTrue(checked)
                XCTAssertFalse(device.versionSent)
                if condition == "storage" { device.bytes = nil }
                else { device.revision = UUID() }
                return true
            })
            do { try await job.value; XCTFail() } catch {}
            XCTAssertFalse(peer.seen.contains { $0.path == "/chat/stream" })
            // U07: revocation while queued is a provably unsent request.
            XCTAssertEqual(device.approvals, 0)
            XCTAssertFalse(device.versionSent)
        }
    }
}
