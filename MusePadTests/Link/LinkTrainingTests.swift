import Foundation
import XCTest
@testable import MusePad

@MainActor private final class EnrollmentChannel {
    let peer = LinkTestService()
    var scope = UUID().uuidString
    var destination = LinkDestination(name: "Practice desk", id: UUID())
    var revision = UUID()
    var node = "fixture"
    var clock = Date(timeIntervalSince1970: 1_830_000_000)
    var started = 0
    var ended = 0
    var postBytes = Data()
    var incorrectReceipt = false
    var loseReceipt = false
    var rejected = false
    var afterSubscribe: (() -> Void)?
    var afterPiece: (() -> Void)?
    var capturePermission: () throws -> () -> Bool = { { true } }

    lazy var service = LinkTrainingService(target: { [weak self] in
        guard let self else { throw LinkFailure.closed }
        return LinkTrainingTarget(scope: self.scope, chat: self.destination, revision: self.revision,
                                  client: LinkChatClient(mux: self.peer.mux, node: self.node))
    }, now: { [weak self] in self?.clock ?? .distantFuture }, capturePermission: { [weak self] in
        guard let self else { throw LinkFailure.closed }
        return try self.capturePermission()
    }, begin: { [weak self] _ in
        self?.started += 1
    }, finish: { [weak self] _ in self?.ended += 1 })

    init() {
        peer.handle = { [weak self] request in
            guard let self, request.kind != 5 else { return }
            XCTAssertEqual(request.service, 0)
            if request.path == "/chat/subscribe" {
                let sub = try LinkWire.object(request.body)
                XCTAssertEqual(sub["session_id"] as? String, self.destination.thread)
                try self.peer.send(request.stream, status: self.rejected ? 404 : 200, end: self.rejected)
                self.afterSubscribe?()
                return
            }
            if request.kind == 2 { XCTAssertEqual(request.path, "/chat/stream") }
            self.postBytes.append(request.body)
            if request.kind == 4 { self.afterPiece?() }
            guard request.closed else { return }
            if self.loseReceipt { throw LinkFailure.closed }
            var receipt: LinkObject = ["message_id": "test-event"]
            if let side = self.destination.thread {
                receipt["is_thread"] = true
                receipt["session_id"] = self.incorrectReceipt ? UUID().uuidString : side
            }
            try self.peer.send(request.stream, status: 200, body: LinkWire.encode(["result": receipt]), end: true)
        }
    }

    func check(_ choice: TrainerDestination = .pairedVM) throws -> TrainerPreflight {
        let content: LinkObject = [
            "python": [3, 12], "disk_mb": 3200, "memory_mb": 1600, "self_test": true,
            "checked_at": Int64(clock.timeIntervalSince1970), "version": TrainerPreflight.version,
            "extractor": TrainerPreflight.extractor, "destination": choice.rawValue
        ]
        return try TrainerPreflight.verify(LinkWire.encode(content), destination: choice, now: clock)
    }

    func label() throws -> WakeLabel { try XCTUnwrap(WakeLabel("青い\"星", reading: "あおい ほし")) }

    func samples() -> [Data] {
        // Synthetic non-speech samples, each at least 350 ms long.
        (0..<25).map { Data(repeating: UInt8($0 + 1), count: 17_280) }
    }

    func ticket(_ choice: TrainerDestination = .pairedVM) async throws -> LinkTrainingTicket {
        let preflight = try check(choice)
        let route = try service.route(label(), preflight, manualHandoffApproved: choice == .ownerComputer)
        return try await service.prepare(route, preflight, samples())
    }
}

final class LinkTrainingTests: XCTestCase {
    @MainActor func testEnrolledTargetSurvivesStorageButNotReassignment() async throws {
        let channel = EnrollmentChannel()
        let check = try channel.check()
        let route = try channel.service.route(channel.label(), check)
        let restored = try JSONDecoder().decode(LinkTrainingRoute.self, from: JSONEncoder().encode(route))
        XCTAssertEqual(route, restored)
        XCTAssertTrue(channel.service.matchesCurrentChat(restored))
        XCTAssertEqual(restored.trainerVersion, TrainerPreflight.version)
        XCTAssertEqual(restored.chatName, channel.destination.name)
        let note = try restored.note()
        let rows = note.split(separator: "\n")
        XCTAssertEqual(rows.count, 4)
        let label = try LinkWire.object(Data(rows[1].utf8))
        XCTAssertEqual(label["phrase"] as? String, route.label.phrase)
        XCTAssertEqual(label["reading"] as? String, route.label.reading)
        XCTAssertFalse(note.contains(channel.scope))
        XCTAssertTrue(note.contains("delete") || note.contains("削除"))
        let original = channel.destination
        channel.destination = LinkDestination(name: original.name, id: UUID())
        XCTAssertFalse(channel.service.matchesCurrentChat(restored))
        do { _ = try await channel.service.prepare(restored, check, []); XCTFail() } catch LinkFailure.refused {}
        channel.destination = original
        channel.scope = UUID().uuidString
        XCTAssertFalse(channel.service.matchesCurrentChat(restored))
        do { _ = try await channel.service.prepare(restored, check, []); XCTFail() } catch LinkFailure.refused {}
        XCTAssertTrue(channel.peer.seen.isEmpty)
    }

    @MainActor func testMainAndSimilarlyNamedSidesKeepDistinctTrainingReviewsAndBindings() throws {
        let channel = EnrollmentChannel()
        let check = try channel.check()
        let label = try channel.label()
        channel.destination = .main
        let primary = try channel.service.route(label, check)
        XCTAssertEqual(primary.chatDestination, .main)
        for name in ["Main", "メイン", "主对话", "主對話"] {
            channel.destination = LinkDestination(name: name, id: UUID())
            let side = try channel.service.route(label, check)
            let saved = try JSONDecoder().decode(LinkTrainingRoute.self, from: JSONEncoder().encode(side))
            XCTAssertFalse(channel.service.matchesCurrentChat(primary))
            XCTAssertTrue(channel.service.matchesCurrentChat(saved))
            XCTAssertEqual(saved.chatDestination, channel.destination)
            XCTAssertNotEqual(saved.chatDestination.label, primary.chatDestination.label)
            XCTAssertNotEqual(saved.chatDestination.label, name)
            channel.destination = .main
            XCTAssertFalse(channel.service.matchesCurrentChat(saved))
            XCTAssertTrue(channel.service.matchesCurrentChat(primary))
        }
        channel.destination = LinkDestination(name: "Study", id: nil)
        XCTAssertThrowsError(try channel.service.route(label, check))
        XCTAssertTrue(channel.peer.seen.isEmpty)
    }

    @MainActor func testManualTransferAndPreflightBoundaries() async throws {
        let channel = EnrollmentChannel()
        let check = try channel.check(.ownerComputer)
        let label = try channel.label()
        XCTAssertThrowsError(try channel.service.route(label, check))
        let route = try channel.service.route(label, check, manualHandoffApproved: true)
        XCTAssertTrue(try route.note().contains(".mrwake"))
        let other = try channel.check(.pairedVM)
        do { _ = try await channel.service.prepare(route, other, []); XCTFail() } catch LinkFailure.refused {}
        channel.clock.addTimeInterval(3601)
        XCTAssertTrue(channel.service.matchesCurrentChat(route))
        XCTAssertThrowsError(try channel.service.route(label, check, manualHandoffApproved: true))
        XCTAssertTrue(channel.peer.seen.isEmpty)
    }

    @MainActor func testInvalidEnrollmentNeverReachesChat() async throws {
        let channel = EnrollmentChannel()
        let check = try channel.check()
        let route = try channel.service.route(channel.label(), check)
        let incomplete = Array(channel.samples().dropLast())
        do { _ = try await channel.service.prepare(route, check, incomplete); XCTFail() } catch {}
        XCTAssertEqual(channel.started, 0)
        XCTAssertTrue(channel.peer.seen.isEmpty)
        XCTAssertThrowsError(try LinkAttachment(file: TrainerArchive.filename, mime: TrainerArchive.mimeType,
                                                bytes: Data(count: 2_097_153)).item())
    }

    @MainActor func testSubscriptionAndEveryBodyChunkAreGuarded() async throws {
        let channel = EnrollmentChannel()
        var allowed = true
        let api = LinkChatClient(mux: channel.peer.mux, node: channel.node)
        let file = LinkAttachment(file: "synthetic.bin", mime: "application/octet-stream",
                                  bytes: Data(count: 153_600))
        let post = LinkPost(destination: channel.destination, text: "example", attachment: file)
        channel.afterSubscribe = { allowed = false }
        do { _ = try await api.post(post, creating: false, authorized: { allowed }); XCTFail() } catch {}
        XCTAssertTrue(channel.postBytes.isEmpty)
        XCTAssertFalse(channel.peer.seen.contains { $0.path == "/chat/stream" })
        channel.afterSubscribe = nil
        allowed = true
        channel.afterPiece = { allowed = false }
        do { _ = try await api.post(post, creating: false, authorized: { allowed }); XCTFail() } catch {}
        XCTAssertEqual(channel.postBytes.count, 16_384)
        XCTAssertFalse(channel.peer.seen.contains { $0.kind == 4 && $0.closed })
        channel.peer.mux.close()
    }

    #if canImport(zlib)
    #if os(iOS)
    @MainActor func testTrainingPermissionRoundTripCannotResumeSubscriptionOrArchiveBody() async throws {
        for duringBody in [false, true] {
            let channel = EnrollmentChannel()
            defer { channel.peer.mux.close() }
            let bus = RoomBus()
            channel.capturePermission = { try bus.chatPermission() }
            var interruptions = 0
            let leaveAndReturn = {
                interruptions += 1
                bus.presenceAllowed = false
                bus.presenceAllowed = true
                // The room snapshot has not been updated yet.
                XCTAssertTrue(bus.conditions.presenceAllowed)
                XCTAssertTrue(bus.chatAllowed)
            }
            if duringBody { channel.afterPiece = leaveAndReturn }
            else { channel.afterSubscribe = leaveAndReturn }

            let ticket = try await channel.ticket()
            do { try await ticket.sendAfterLocalApproval(); XCTFail("Transfer outlived its approval") }
            catch LinkFailure.uncertain { XCTAssertTrue(duringBody) }
            catch LinkFailure.refused { XCTAssertFalse(duringBody) }
            XCTAssertEqual(interruptions, 1)
            XCTAssertEqual(channel.postBytes.count, duringBody ? 16_384 : 0)
            XCTAssertFalse(channel.peer.seen.contains { $0.kind == 4 && $0.closed })
            XCTAssertFalse(ticket.isCurrent)
            do { try await ticket.sendAfterLocalApproval(); XCTFail() } catch LinkFailure.refused {}
            XCTAssertEqual(channel.peer.seen.filter { $0.path == "/chat/stream" }.count, duringBody ? 1 : 0)
            XCTAssertEqual(channel.ended, 1)

            channel.afterSubscribe = nil
            channel.afterPiece = nil
            channel.postBytes.removeAll()
            let fresh = try await channel.ticket()
            try await fresh.sendAfterLocalApproval()
            let body = try LinkWire.object(channel.postBytes)
            XCTAssertEqual(body["session_id"] as? String, channel.destination.thread)
            XCTAssertEqual(channel.ended, 2)
            XCTAssertEqual(channel.peer.seen.filter { $0.path == "/chat/stream" }.count, duringBody ? 2 : 1)
        }
    }
    #endif

    @MainActor func testOneExactArchivePerLocalDecision() async throws {
        for main in [false, true] {
            let channel = EnrollmentChannel()
            if main { channel.destination = .main }
            let ticket = try await channel.ticket()
            XCTAssertTrue(ticket.isCurrent)
            XCTAssertTrue(channel.peer.seen.isEmpty)
            let expected = try TrainerArchive.make(label: channel.label(), recordings: channel.samples())
            XCTAssertEqual(ticket.byteCount, expected.count)
            XCTAssertLessThanOrEqual(ticket.byteCount, 2_097_152)
            try await ticket.sendAfterLocalApproval()
            XCTAssertFalse(ticket.isCurrent)
            let request = try LinkWire.object(channel.postBytes)
            XCTAssertEqual(request["session_id"] as? String, channel.destination.thread)
            if main { XCTAssertTrue(request["session_id"] is NSNull) }
            XCTAssertEqual(request["device_id"] as? String, channel.node)
            XCTAssertEqual(request["output_modality"] as? String, "text")
            XCTAssertEqual(request["message"] as? String, ticket.note)
            let items = try XCTUnwrap(request["items"] as? [LinkObject])
            XCTAssertEqual(items.count, 2)
            let note = try XCTUnwrap(items.first)
            XCTAssertEqual(note["type"] as? String, "text")
            XCTAssertEqual(note["text"] as? String, ticket.note)
            let file = try XCTUnwrap(items.last)
            XCTAssertEqual(file["type"] as? String, "file")
            XCTAssertEqual(file["mime_type"] as? String, "application/zip")
            XCTAssertEqual(file["filename"] as? String, "wake-word-voice.zip")
            XCTAssertTrue((file["data_base64"] as? String) == expected.base64EncodedString())
            do { try await ticket.sendAfterLocalApproval(); XCTFail() } catch LinkFailure.refused {}
            XCTAssertEqual(channel.started, 1)
            XCTAssertEqual(channel.ended, 1)
            XCTAssertEqual(channel.peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
            XCTAssertFalse(channel.peer.seen.contains { $0.path.hasPrefix("/fs/") })
            channel.peer.mux.close()
        }
    }

    @MainActor func testExpiryCancellationSelectionAndManualHandling() async throws {
        let channel = EnrollmentChannel()
        let cancelled = try await channel.ticket()
        cancelled.cancel()
        do { try await cancelled.sendAfterLocalApproval(); XCTFail() } catch LinkFailure.refused {}
        let expired = try await channel.ticket()
        channel.clock.addTimeInterval(121)
        do { try await expired.sendAfterLocalApproval(); XCTFail() } catch LinkFailure.refused {}
        let switchedAwayAndBack = try await channel.ticket()
        channel.revision = UUID()
        do { try await switchedAwayAndBack.sendAfterLocalApproval(); XCTFail() } catch LinkFailure.refused {}
        let needsHandoff = try await channel.ticket(.ownerComputer)
        do { try await needsHandoff.sendAfterLocalApproval(); XCTFail() } catch LinkFailure.refused {}
        XCTAssertTrue(channel.peer.seen.isEmpty)
        let approved = try await channel.ticket(.ownerComputer)
        try await approved.sendAfterLocalApproval(manualHandoffApproved: true)
        XCTAssertEqual(channel.started, 1)
        XCTAssertEqual(channel.ended, 1)
        channel.peer.mux.close()
    }

    @MainActor func testReceiptLossRejectionAndWrongThreadNeverRetry() async throws {
        for mode in 0...2 {
            let channel = EnrollmentChannel()
            channel.rejected = mode == 0
            channel.incorrectReceipt = mode == 1
            channel.loseReceipt = mode == 2
            let ticket = try await channel.ticket()
            do { try await ticket.sendAfterLocalApproval(); XCTFail() } catch {}
            XCTAssertFalse(ticket.isCurrent)
            do { try await ticket.sendAfterLocalApproval(); XCTFail() } catch LinkFailure.refused {}
            XCTAssertEqual(channel.peer.seen.filter { $0.path == "/chat/stream" }.count, mode == 0 ? 0 : 1)
            XCTAssertEqual(channel.ended, 1)
            channel.peer.mux.close()
        }
    }
    #endif
}
