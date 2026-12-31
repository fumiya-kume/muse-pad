import XCTest
import Foundation
#if os(iOS)
import SwiftUI
#endif
@testable import MusePad

final class LinkMaterialTests: XCTestCase {
    func testImportBudgetRejectsExcessBeforeGrowingTheSelection() throws {
        var batch = LinkRecordingLimits()
        for _ in 0..<16 { try batch.include(2_097_152) }
        XCTAssertEqual(batch.remaining, 0)
        XCTAssertThrowsError(try batch.include(1))
        XCTAssertEqual(batch.count, 16)
        var tiny = LinkRecordingLimits()
        for _ in 0..<128 { try tiny.include(150) }
        XCTAssertThrowsError(try tiny.include(150))
        XCTAssertEqual(tiny.count, 128)
        var single = LinkRecordingLimits()
        for size in [-1, 0, 2_097_153, Int.max] {
            XCTAssertThrowsError(try single.include(size))
        }
        XCTAssertEqual(single.remaining, 33_554_432)
        XCTAssertEqual(single.count, 0)
    }

    /// Synthetic container metadata with 20 ms silence packets. Generate page
    /// checksums bit by bit independently of the production validation table.
    private func ogg(packets: Int = 50, skip: Int = 0, endTrim: Int = 0, offset: Int = 0,
                     codec: String = "OpusHead", serial: Int = 17, toc: UInt8 = 0xf8) -> Data {
        func little(_ number: Int, _ size: Int = 4) -> [UInt8] {
            (0..<size).map { UInt8(truncatingIfNeeded: number >> (8 * $0)) }
        }
        func page(_ sequence: Int, _ flags: UInt8, _ position: Int, _ chunks: [[UInt8]]) -> Data {
            var bytes = Array("OggS".utf8) + [0, flags]
            bytes += little(position, 8)
            bytes += little(sequence == 0 ? 17 : serial)
            bytes += little(sequence)
            bytes += [0, 0, 0, 0, UInt8(chunks.count)]
            bytes += chunks.map { UInt8($0.count) }
            bytes += chunks.flatMap { $0 }
            var crc: UInt32 = 0
            for byte in bytes {
                crc ^= UInt32(byte) << 24
                for _ in 0..<8 {
                    let high = crc & 0x8000_0000
                    crc <<= 1
                    if high != 0 { crc ^= 0x04c1_1db7 }
                }
            }
            bytes.replaceSubrange(22..<26, with: little(Int(crc)))
            return Data(bytes)
        }
        var head = Array(codec.utf8) + [1, 1]
        head += little(skip, 2)
        head += little(48_000) + [0, 0, 0]
        let tags = Array("OpusTags".utf8) + little(0) + little(0)
        var data = page(0, 2, 0, [head]) + page(1, 0, 0, [tags])
        var sequence = 2
        for start in stride(from: 0, to: packets, by: 100) {
            let end = min(start + 100, packets)
            let last = end == packets
            let granule = offset + end * 960 - (last ? endTrim : 0)
            let chunks = Array(repeating: [toc, 0xff, 0xfe], count: end - start)
            data += page(sequence, last ? 4 : 0, granule, chunks)
            sequence += 1
        }
        return data
    }

    private func part(_ n: Int, bytes: Data? = nil) throws -> LinkRecordingPart {
        try LinkRecordingPart(LinkTransferFile(name: "part-\(n).ogg", mime: "audio/ogg", bytes: bytes ?? ogg()))
    }

    func testOnlyCompleteOpusAttachmentsAndConsistentTimingAreAccepted() throws {
        let source = ogg(packets: 151, skip: 312, endTrim: 648, offset: 48_000)
        let sample = try part(1, bytes: source)
        XCTAssertEqual(sample.source.bytes, source)
        XCTAssertEqual(sample.samples, 3 * 48_000)
        XCTAssertEqual(sample.length, "0:03.000")
        var damaged = source
        damaged[damaged.count - 1] ^= 1
        let rejected = [
            ogg(codec: "\u{1}vorbis"), ogg(packets: 0), ogg(serial: 99), ogg(toc: 0xff),
            ogg(packets: 1, skip: 960), ogg(packets: 101, endTrim: 960), damaged,
            source + source, Data(source.dropLast()), Data(source.prefix(47))
        ]
        for bytes in rejected { XCTAssertThrowsError(try part(1, bytes: bytes)) }
    }

    @MainActor func testTimeLimitsAreCheckedDuringSelectionAndAgainBeforeSubmission() async throws {
        let full = ogg(packets: 480 * 50)
        XCTAssertThrowsError(try part(1, bytes: ogg(packets: 480 * 50 + 1)))
        let parts = try (1...8).map { try part($0, bytes: full) }
        var limits = LinkRecordingLimits()
        for piece in parts { try limits.include(piece) }
        XCTAssertEqual(limits.minimumSeconds, 64 * 60)
        let more = try part(9)
        XCTAssertThrowsError(try limits.include(more))
        XCTAssertEqual(limits.count, 8)
        let peer = LinkTestService()
        defer { peer.mux.close() }
        let client = LinkChatClient(mux: peer.mux, node: "node")
        let access = LinkTransferAccess { true }
        let start = Date(timeIntervalSince1970: 100)
        let review = try LinkRecordingReview(parts: parts, date: start, seconds: 4_000,
                                             owner: "owner", destination: .main, client: client, access: access)
        XCTAssertEqual(review.documents.count, 8)
        XCTAssertEqual(review.documents.last?.attachment.bytes, full)
        XCTAssertThrowsError(try LinkRecordingReview(parts: parts + [more], date: start, seconds: 4_000,
                                                    owner: "owner", destination: .main, client: client, access: access))
        XCTAssertThrowsError(try LinkRecordingReview(parts: parts, date: start, seconds: 3_839,
                                                    owner: "owner", destination: .main, client: client, access: access))
    }

    func testMaterialUsesExplicitNullAndRefusesAmbiguousDestinationOrNegativeReceipt() throws {
        let file = LinkAttachment(file: "sample.zip", mime: "application/zip", bytes: Data([0, 255]))
        let main = LinkMaterial(chat: .main, note: "Sample material", attachment: file)
        let json = try LinkWire.object(main.request(node: "node").body)
        XCTAssertTrue(json["session_id"] is NSNull)
        XCTAssertEqual(json["device_id"] as? String, "node")
        XCTAssertEqual(json["output_modality"] as? String, "text")
        let items = try XCTUnwrap(json["items"] as? [LinkObject])
        XCTAssertEqual(items.first?["text"] as? String, json["message"] as? String)
        XCTAssertEqual(items.last?["type"] as? String, "file")
        XCTAssertEqual(items.last?["data_base64"] as? String, file.bytes.base64EncodedString())
        XCTAssertThrowsError(try LinkMaterial(chat: .init(name: "Missing", id: nil), note: "Sample",
                                              attachment: file).request(node: "node"))
        try main.check(LinkReply(status: 204, headers: [], body: Data()))
        try main.check(LinkReply(status: 202, headers: [], body: LinkWire.encode(["ok": true])))
        let errors: [LinkObject] = [["error": "no"], ["ok": false], ["result": ["ok": false]],
                                    ["accepted": false], ["result": ["is_thread": true]], ["status": "failed"]]
        for error in errors {
            XCTAssertThrowsError(try main.check(LinkReply(status: 202, headers: [], body: LinkWire.encode(error))))
        }
        XCTAssertThrowsError(try main.check(LinkReply(status: 500, headers: [], body: Data())))
        XCTAssertThrowsError(try main.check(LinkReply(status: 200, headers: [], body: Data([0]))))
    }

    @MainActor func testReceiptNeedsCompletionButNoChatTurnIdentifier() async throws {
        enum Response: CaseIterable { case noHeader, interrupted, empty, separateEnd, accepted, declined }
        for mode in Response.allCases {
            let peer = LinkTestService()
            defer { peer.mux.close() }
            let document = LinkMaterial(chat: .main, note: "Reference data",
                attachment: LinkAttachment(file: "sample.zip", mime: "application/zip", bytes: Data([0, 1])))
            let client = LinkChatClient(mux: peer.mux, node: "node")
            peer.handle = { [weak peer] frame in
                guard let peer, frame.kind == 2 else { return }
                if frame.path == "/chat/subscribe" {
                    try peer.send(frame.stream, status: 200)
                    return
                }
                XCTAssertEqual(frame.path, "/chat/stream")
                switch mode {
                case .noHeader:
                    try peer.reset(frame.stream)
                case .interrupted, .separateEnd:
                    try peer.send(frame.stream, status: 200)
                    if mode == .interrupted { try peer.reset(frame.stream) }
                    else { try peer.send(frame.stream, end: true) }
                case .empty:
                    try peer.send(frame.stream, status: 200, end: true)
                case .accepted, .declined:
                    let reply = try LinkWire.encode(["accepted": mode == .accepted])
                    try peer.send(frame.stream, status: 202, body: reply, end: true)
                }
            }
            do {
                try await client.deliver(document, authorized: { true })
                XCTAssertTrue([Response.empty, .accepted, .separateEnd].contains(mode))
            } catch LinkFailure.uncertain {
                XCTAssertTrue(mode == .noHeader || mode == .interrupted)
            } catch LinkFailure.refused {
                XCTAssertEqual(mode, .declined)
            }
            XCTAssertFalse(peer.mux.closed)
            XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
        }
    }

    @MainActor func testApprovedOggPartsShareOneDestinationAndNeverAwaitRepliesOrRepeat() async throws {
        for mode in ["ok", "changed", "lost", "timeout", "refused", "declined", "unapproved"] {
            let ambiguous = mode == "lost" || mode == "timeout"
            let original = ogg().base64EncodedString()
            let peer = LinkTestService()
            let client = LinkChatClient(mux: peer.mux, node: "node")
            let room = LinkDestination(name: "Workshop", id: UUID())
            var allowed = true
            let access = LinkTransferAccess { allowed }
            let request = try LinkRecordingReview(parts: [part(1), part(2), part(3)],
                date: Date(timeIntervalSince1970: 12), seconds: 210,
                owner: "test", destination: room, client: client, access: access)
            var posts = 0
            peer.handle = { [weak peer] frame in
                guard let peer, frame.kind == 2 else { return }
                if frame.path == "/chat/subscribe" {
                    try peer.send(frame.stream, status: 200)
                    return
                }
                XCTAssertEqual(frame.path, "/chat/stream")
                posts += 1
                let body = try LinkWire.object(frame.body)
                XCTAssertEqual(body["session_id"] as? String, room.thread)
                XCTAssertEqual(body["output_modality"] as? String, "text")
                let text = try XCTUnwrap(body["message"] as? String)
                XCTAssertTrue(text.contains("\(posts)/3"))
                XCTAssertTrue(text.contains("210"))
                XCTAssertTrue(text.contains("0:01.000"))
                XCTAssertTrue(["delete", "削除", "删除", "刪除"].contains { text.contains($0) })
                XCTAssertTrue(text.contains("1970-01-01T00:00:12Z"))
                let items = try XCTUnwrap(body["items"] as? [LinkObject])
                XCTAssertEqual(items.first?["text"] as? String, text)
                XCTAssertEqual(items.last?["mime_type"] as? String, "audio/ogg")
                XCTAssertEqual(items.last?["filename"] as? String, "part-\(posts).ogg")
                XCTAssertEqual(items.last?["data_base64"] as? String, original)
                if posts == 2 && ["timeout", "refused"].contains(mode) {
                    try peer.send(frame.stream, status: mode == "timeout" ? 504 : 429, end: true)
                    return
                }
                if posts == 2 && mode == "lost" { throw LinkFailure.closed }
                let ok = posts != 2 || mode != "declined"
                try peer.send(frame.stream, status: 202, body: LinkWire.encode(["ok": ok]), end: true)
            }
            do {
                try await request.submit(approved: mode != "unapproved", scope: "test", client: client,
                                         current: room, authorized: { true }) { progress in
                    if mode == "changed", progress == 1 { allowed = false }
                }
                XCTAssertEqual(mode, "ok")
            } catch { XCTAssertNotEqual(mode, "ok") }
            let previous = posts
            do {
                try await request.submit(approved: true, scope: "test", client: client,
                                         current: room, authorized: { true })
                XCTFail()
            } catch {}
            XCTAssertEqual(previous, posts)
            XCTAssertEqual(request.accepted, mode == "ok" ? 3 : mode == "unapproved" ? 0 : 1)
            XCTAssertEqual(request.uncertain, ambiguous ? 2 : nil)
            XCTAssertEqual(request.remaining, 3 - request.accepted - (ambiguous ? 1 : 0))
            XCTAssertTrue(request.documents.isEmpty, "A completed or revoked review cannot retain audio")
            XCTAssertEqual(posts, mode == "unapproved" ? 0 : mode == "ok" ? 3 : mode == "changed" ? 1 : 2)
            peer.mux.close()
        }
    }
}

#if os(iOS)
extension LinkMaterialTests {
    /// Exercise the real settings session and its permission observers with
    /// synthetic Opus parts and the in-memory chat service.
    @MainActor private func recordingRoom() throws -> RoomController {
        let suite = "LinkMaterialTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let room = RoomController(defaults: defaults, installFeatures: { _, _ in })
        room.foreground = true
        room.bus.link.owner = "recording-fixture"
        room.bus.link.status = .ready
        room.bus.link.vaultAccess = .ready
        room.bus.passcodeSet = true
        room.bus.presenceAllowed = true
        room.sync()
        try openRecordingSettings(room)
        return room
    }

    @MainActor private func openRecordingSettings(_ room: RoomController) throws {
        room.present(.settings)
        XCTAssertEqual(room.overlay, .unlock)
        XCTAssertNil(LinkRecordingNotice.current(in: room))
        let target = try XCTUnwrap(room.unlockTarget)
        XCTAssertTrue(room.acceptUnlock(target))
        room.sync()
        XCTAssertTrue(room.bus.conditions.authorized)
        XCTAssertEqual(room.destination(for: .unlock), .settings)
    }

    @MainActor private func recordingAccess(in room: RoomController, owner: String) throws -> LinkTransferAccess {
        let entry = room.accessSession
        let settings = LinkTransferAccess.Settings(
            foreground: room.$foreground, overlay: room.$overlay, entry: room.overlay,
            destination: { [weak room] in room?.destination(for: $0) },
            unlocked: room.$unlocked, verifiedLocally: room.unlocked)
        return try LinkTransferAccess.review(in: room.bus, settings: settings, owner: owner,
            target: .chat(.main, ""), notifications: NotificationCenter()) { [weak room] in
                room?.accessSession == entry
            }
    }

    @MainActor private func recordingReview(in room: RoomController, client: LinkChatClient) throws -> LinkRecordingReview {
        let owner = try XCTUnwrap(room.bus.link.verifiedMediaOwner)
        let access = try recordingAccess(in: room, owner: owner)
        return try LinkRecordingReview(parts: [part(1), part(2), part(3)], date: Date(timeIntervalSince1970: 12),
            seconds: 210, owner: owner, destination: .main, client: client, access: access)
    }

    @MainActor func testInterruptedRecordingReportSurvivesPermissionLossAndAReopenedSettingsSession() async throws {
        for secondPostStarted in [false, true] {
            let room = try recordingRoom()
            let bus = room.bus
            let peer = LinkTestService()
            defer { room.phaseChanged(.background); peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "node")
            let item = try recordingReview(in: room, client: client)
            var task: Task<Void, Never>?
            var posts = 0
            @MainActor func losePermission() {
                bus.presenceAllowed = false
                room.sync()
                XCTAssertTrue(room.settingsAllowed)
                XCTAssertFalse(item.access.permits())
                XCTAssertNil(LinkRecordingNotice.current(in: room))
                // Same effects as clearing a still-open sheet on permission loss.
                item.revoke()
                task?.cancel()
                XCTAssertTrue(item.documents.isEmpty)
            }
            peer.handle = { [weak peer] frame in
                guard let peer, frame.kind == 2 else { return }
                if frame.path == "/chat/subscribe" {
                    try peer.send(frame.stream, status: 200)
                    return
                }
                XCTAssertEqual(frame.path, "/chat/stream")
                posts += 1
                if posts == 2 && secondPostStarted { losePermission() }
                try peer.send(frame.stream, status: 202, end: true)
            }
            task = LinkRecordingNotice.submit(item, in: bus, send: { progress in
                try await item.submit(approved: true, scope: item.owner, client: client,
                                      current: .main, authorized: { bus.chatAllowed }) { accepted in
                    progress(accepted)
                    XCTAssertEqual(LinkRecordingNotice.current(in: room)?.accepted, accepted)
                    if accepted == 1 && !secondPostStarted { losePermission() }
                }
            })
            let started = try XCTUnwrap(task)
            XCTAssertFalse(try XCTUnwrap(LinkRecordingNotice.current(in: room)).finished)
            await started.value
            XCTAssertTrue(started.isCancelled)
            XCTAssertTrue(item.documents.isEmpty)
            XCTAssertNil(LinkRecordingNotice.current(in: room))
            room.closeOverlay()
            bus.presenceAllowed = true
            room.sync()
            XCTAssertNil(LinkRecordingNotice.current(in: room))
            try openRecordingSettings(room)
            let result = try XCTUnwrap(LinkRecordingNotice.current(in: room))
            XCTAssertTrue(result.finished)
            XCTAssertEqual(result.id, item.id)
            XCTAssertEqual(result.total, 3)
            XCTAssertEqual(result.accepted, 1)
            XCTAssertEqual(result.uncertain, secondPostStarted ? 2 : nil)
            XCTAssertEqual(result.remaining, secondPostStarted ? 1 : 2)
            for language in CabinLanguage.allCases {
                let message = result.message(in: language)
                XCTAssertEqual(message.contains("Muse"), secondPostStarted)
                XCTAssertFalse(message.contains("part-"))
                XCTAssertFalse(message.contains(item.owner))
                XCTAssertFalse(message.contains("1970"))
                XCTAssertFalse(message.contains(language.select("All 3", "すべて", "全部", "全部")))
            }
            XCTAssertFalse(item.access.permits())
            XCTAssertNil(LinkRecordingNotice.submit(item, in: bus, send: { _ in XCTFail("Replayed a submission") }))
            result.dismiss(in: room)
            XCTAssertNil(bus.recordingNotice)
            XCTAssertEqual(posts, secondPostStarted ? 2 : 1)
        }
    }

    @MainActor func testInterruptedRecordingCountsCanBeReadFromReopenedSettingsBeforeReconnection() async throws {
        let room = try recordingRoom()
        let bus = room.bus
        let peer = LinkTestService()
        defer { room.phaseChanged(.background); peer.mux.close() }
        let client = LinkChatClient(mux: peer.mux, node: "node")
        let item = try recordingReview(in: room, client: client)
        var posts = 0
        peer.handle = { [weak peer] frame in
            guard let peer, frame.kind == 2 else { return }
            if frame.path == "/chat/subscribe" {
                try peer.send(frame.stream, status: 200)
                return
            }
            XCTAssertEqual(frame.path, "/chat/stream")
            posts += 1
            if posts == 2 {
                // The first receipt arrived. The next part left the writer
                // but its response is lost while Settings is dismissed.
                bus.link.status = .offline
                room.sync()
                XCTAssertNil(LinkRecordingNotice.offlineResult(in: room))
                room.closeOverlay()
                room.sync()
                try peer.reset(frame.stream)
                return
            }
            try peer.send(frame.stream, status: 202, end: true)
        }
        let pending = try XCTUnwrap(LinkRecordingNotice.submit(item, in: bus, send: { progress in
            try await item.submit(approved: true, scope: item.owner, client: client,
                                  current: .main, authorized: { bus.chatAllowed }, progress: progress)
        }))
        await pending.value
        XCTAssertEqual(posts, 2)
        XCTAssertTrue(item.documents.isEmpty)
        XCTAssertFalse(item.access.permits())
        XCTAssertNil(LinkRecordingNotice.offlineResult(in: room))
        room.present(.settings)
        XCTAssertEqual(room.overlay, .unlock)
        XCTAssertNil(LinkRecordingNotice.offlineResult(in: room))
        let target = try XCTUnwrap(room.unlockTarget)
        XCTAssertTrue(room.acceptUnlock(target))
        room.sync()
        let result = try XCTUnwrap(LinkRecordingNotice.offlineResult(in: room))
        XCTAssertTrue(result.finished)
        XCTAssertEqual(result.total, 3)
        XCTAssertEqual(result.accepted, 1)
        XCTAssertEqual(result.uncertain, 2)
        XCTAssertEqual(result.remaining, 1)
        for language in CabinLanguage.allCases {
            let text = result.message(in: language)
            XCTAssertTrue(text.contains("3") && text.contains("2") && text.contains("1"))
            XCTAssertTrue(text.contains("Muse"))
            XCTAssertFalse(text.contains("part-") || text.contains(item.owner) || text.contains("1970"))
        }
        for status in [LinkStatus.serviceUnavailable, .reconnecting, .offline] {
            bus.link.status = status
            room.sync()
            XCTAssertFalse(bus.conditions.ready)
            XCTAssertEqual(LinkRecordingNotice.offlineResult(in: room), result)
        }
        bus.presenceAllowed = false
        room.sync()
        XCTAssertNil(LinkRecordingNotice.offlineResult(in: room))
        bus.presenceAllowed = true
        room.sync()
        XCTAssertEqual(LinkRecordingNotice.offlineResult(in: room), result)
        bus.link.status = .ready
        room.sync()
        XCTAssertNil(LinkRecordingNotice.offlineResult(in: room))
        XCTAssertEqual(LinkRecordingNotice.current(in: room), result)
        XCTAssertNil(LinkRecordingNotice.submit(item, in: bus, send: { _ in XCTFail("Old approval reused") }))
        XCTAssertEqual(posts, 2)
        bus.link.status = .offline
        bus.link.owner = "replacement"
        room.sync()
        XCTAssertNil(LinkRecordingNotice.offlineResult(in: room))
        XCTAssertNil(bus.recordingNotice)
    }

    @MainActor func testRecordingReportCannotCrossRegistrationEvenIfTheSameOwnerReturns() async throws {
        for erase in [false, true] {
            let room = try recordingRoom()
            let bus = room.bus
            let peer = LinkTestService()
            defer { room.phaseChanged(.background); peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "node")
            let item = try recordingReview(in: room, client: client)
            peer.handle = { [weak peer] frame in
                guard let peer, frame.kind == 2 else { return }
                try peer.send(frame.stream, status: 200, end: frame.path == "/chat/stream")
            }
            let pending = try XCTUnwrap(LinkRecordingNotice.submit(item, in: bus, send: { progress in
                try await item.submit(approved: true, scope: item.owner, client: client,
                                      current: .main, authorized: { true }) { accepted in
                    progress(accepted)
                    XCTAssertEqual(accepted, 1)
                    XCTAssertEqual(bus.recordingNotice?.accepted, 1)
                    if erase {
                        bus.discardOwner()
                        XCTAssertNil(bus.recordingNotice)
                        bus.link = RoomLinkState()
                    } else { bus.link.owner = "another-registration" }
                    XCTAssertNil(bus.recordingNotice)
                    bus.link.owner = item.owner
                    bus.link.status = .ready
                    bus.link.vaultAccess = .ready
                }
            }))
            await pending.value
            XCTAssertNil(bus.recordingNotice)
            XCTAssertTrue(item.documents.isEmpty)
            XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 1)
        }
    }

    @MainActor func testCompleteReceiptOnReturnWithoutAPasscodeDoesNotPromptReselectionOrPreventANewChoice() async throws {
        let room = try recordingRoom()
        let bus = room.bus
        let peer = LinkTestService()
        defer { room.phaseChanged(.background); peer.mux.close() }
        let client = LinkChatClient(mux: peer.mux, node: "node")
        peer.handle = { [weak peer] frame in
            guard let peer, frame.kind == 2 else { return }
            try peer.send(frame.stream, status: 200, end: frame.path == "/chat/stream")
        }
        let item = try recordingReview(in: room, client: client)
        let prior = LinkRecordingVisit(owner: item.owner, in: room)
        let pending = try XCTUnwrap(LinkRecordingNotice.submit(item, in: bus, send: { progress in
            try await item.submit(approved: true, scope: item.owner, client: client,
                                  current: .main, authorized: { true }, progress: progress)
        }))
        await pending.value
        let complete = try XCTUnwrap(LinkRecordingNotice.current(in: room))
        XCTAssertTrue(complete.finished)
        XCTAssertEqual(complete.accepted, 3)
        XCTAssertEqual(complete.remaining, 0)
        XCTAssertNil(complete.uncertain)
        XCTAssertFalse(complete.needsReview)
        XCTAssertFalse(item.access.permits())
        XCTAssertTrue(item.documents.isEmpty)
        room.closeOverlay()
        XCTAssertNil(LinkRecordingNotice.current(in: room))
        bus.passcodeSet = false
        var checks = 0
        bus.authorizeOwner = { checks += 1; return true }
        room.present(.settings)
        XCTAssertEqual(room.overlay, .settings)
        XCTAssertFalse(room.verifiedOwner)
        XCTAssertEqual(LinkRecordingNotice.current(in: room), complete)
        XCTAssertNil(LinkRecordingGuidance.current(in: room, interrupted: prior))
        XCTAssertFalse(LinkRecordingPasscodeHelp.needed(in: room))
        XCTAssertNil(LinkRecordingNotice.submit(item, in: bus, send: { _ in XCTFail("Old approval was reused") }))
        XCTAssertEqual(checks, 0)
        for language in CabinLanguage.allCases {
            let receipt = complete.message(in: language)
            let again = language.select("again", "選び直", "重新选择", "重新選擇")
            XCTAssertTrue(receipt.contains(language.select("All 3 parts received", "3件すべて受領",
                                                           "全部 3 个片段均已接收", "全部 3 個片段均已接收")))
            XCTAssertFalse(receipt.contains(again))
            XCTAssertFalse(LinkRecordingPasscodeHelp(language: language).steps.contains(again))
            XCTAssertFalse(LinkRecordingGuidance.interrupted.message(in: language).contains(again))
        }

        let fresh = try recordingAccess(in: room, owner: item.owner)
        let choice = try LinkRecordingChoice(in: room, observing: fresh)
        XCTAssertEqual(checks, 0)
        let granted = await choice.verify()
        XCTAssertTrue(granted === fresh)
        XCTAssertEqual(checks, 1)
        choice.cancel()
        XCTAssertFalse(fresh.permits())
        XCTAssertEqual(LinkRecordingNotice.current(in: room), complete)
        complete.dismiss(in: room)
        XCTAssertNil(bus.recordingNotice)
        XCTAssertTrue(LinkRecordingPasscodeHelp.needed(in: room))
        XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 3)
    }

    @MainActor func testRecordingReceiptShowsAllOnlyAfterAllRepliesAndAStaleDismissCannotHideANewerOne() async throws {
        let room = try recordingRoom()
        let bus = room.bus
        let peer = LinkTestService()
        defer { room.phaseChanged(.background); peer.mux.close() }
        let client = LinkChatClient(mux: peer.mux, node: "node")
        peer.handle = { [weak peer] frame in
            guard let peer, frame.kind == 2 else { return }
            try peer.send(frame.stream, status: 200, end: frame.path == "/chat/stream")
        }
        var previous: LinkRecordingNotice?
        for _ in 0..<2 {
            let item = try recordingReview(in: room, client: client)
            let pending = try XCTUnwrap(LinkRecordingNotice.submit(item, in: bus, send: { progress in
                try await item.submit(approved: true, scope: item.owner, client: client,
                                      current: .main, authorized: { true }, progress: progress)
            }))
            XCTAssertNil(LinkRecordingNotice.submit(item, in: bus, send: { _ in XCTFail("Duplicate send") }))
            let waiting = try XCTUnwrap(LinkRecordingNotice.current(in: room))
            waiting.dismiss(in: room)
            XCTAssertEqual(LinkRecordingNotice.current(in: room), waiting)
            await pending.value
            let result = try XCTUnwrap(LinkRecordingNotice.current(in: room))
            XCTAssertTrue(result.finished)
            XCTAssertEqual(result.accepted, 3)
            XCTAssertEqual(result.remaining, 0)
            XCTAssertNil(result.uncertain)
            XCTAssertTrue(result.message(in: .english).contains("Later processing is unconfirmed"))
            XCTAssertTrue(item.documents.isEmpty)
            previous?.dismiss(in: room)
            XCTAssertEqual(bus.recordingNotice, result)
            previous = result
        }
        XCTAssertEqual(peer.seen.filter { $0.path == "/chat/stream" }.count, 6)
        bus.link.vaultAccess = .locked
        room.sync()
        XCTAssertNil(room.overlay)
        XCTAssertNil(LinkRecordingNotice.current(in: room))
        previous?.dismiss(in: room)
        XCTAssertEqual(bus.recordingNotice, previous)
        bus.link.vaultAccess = .ready
        room.sync()
        try openRecordingSettings(room)
        XCTAssertEqual(LinkRecordingNotice.current(in: room), previous)
        bus.discardOwner()
        XCTAssertNil(bus.recordingNotice)
    }
}
#endif
