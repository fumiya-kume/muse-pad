#if os(iOS)
import XCTest
@testable import MusePad

/// Wall time and elapsed time are deliberately independent. Neither the
/// system time nor the simulator's current time zone is changed.
@MainActor private final class NoticeClock {
    let sunday = ISO8601DateFormatter().date(from: "2026-01-04T23:55:00Z")!
    let week: TimeInterval = 604800
    var offset: TimeInterval = -7200
    var zone = TimeZone(secondsFromGMT: 0)!
    var elapsed = ContinuousClock.now
    var fields: RoomCommand.Object {
        ["name": "weekly", "request": "Monday brief", "time": "00:05", "days": "Mon"]
    }

    func room() -> RoomFixture {
        let room = RoomFixture(now: { self.sunday.addingTimeInterval(self.offset) })
        room.model.delivery.zone = { self.zone }
        room.model.delivery.instant = { self.elapsed }
        let boot = elapsed
        room.model.delivery.uptime = {
            let interval = boot.duration(to: self.elapsed).components
            return 2_000 + Double(interval.seconds) + Double(interval.attoseconds) / 1e18
        }
        return room
    }
}

final class NoticeDeliveryTests: XCTestCase {
    @MainActor private func settle(_ done: @MainActor () -> Bool) async throws {
        for _ in 0..<500 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(done(), "Scheduled operation did not settle")
    }

    /// Keep the last good index in this fixture. A nonempty directory at
    /// its path prevents both atomic replacement and a successful read.
    private struct HeldIndex {
        let url: URL
        let bytes: Data

        init(root: URL) throws {
            url = root.appendingPathComponent("Library.plist")
            bytes = try Data(contentsOf: url)
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            try Data([1]).write(to: url.appendingPathComponent("fixture"))
        }

        func restore() throws {
            try FileManager.default.removeItem(at: url)
            try bytes.write(to: url, options: .atomic)
        }
    }

    @MainActor
    func testScheduledPostRejectedAtHandoffRetriesOnlyTheSameAuthorizedDay() async throws {
        enum Change: CaseIterable { case recovered, revoked, expired }
        for change in Change.allCases {
            let time = NoticeClock()
            let room = time.room()
            let peer = LinkTestService()
            defer { room.close(); peer.mux.close() }
            let thread = UUID()
            try room.model.commit { $0.deviceChat = thread }
            var chatFile: Data?
            var locked = false
            let chats = LinkChatStorage(read: {
                guard !locked else { throw LinkFailure.locked }
                return chatFile
            }, write: { chatFile = $0 })
            chats.changed = { [weak chats, weak room] in
                guard let chats, let room else { return }
                room.bus.link.chatStorage = chats.state
            }
            chats.load(newPairing: true)
            XCTAssertTrue(try chats.claimDeviceChat(thread))
            let client = LinkChatClient(mux: peer.mux, node: "notice-test")
            var calls = 0
            var posts = 0
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                let fields = try LinkWire.object(request.body)
                let id = try XCTUnwrap(fields["session_id"] as? String)
                XCTAssertEqual(UUID(uuidString: id), thread)
                if request.path == "/chat/subscribe" {
                    try peer.send(request.stream, status: 200)
                    return
                }
                XCTAssertEqual(request.path, "/chat/stream")
                XCTAssertTrue(change == .recovered)
                XCTAssertEqual(calls, 2)
                posts += 1
                let receipt: LinkObject = ["message_id": "accepted", "session_id": id, "is_thread": true]
                try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
            }
            room.bus.postDevice = { message, id, allowed, submit in
                calls += 1
                XCTAssertEqual(id, thread)
                try await chats.postNotice(message, thread: id, client: client, authorized: allowed) {
                    try submit()
                    if calls == 1 { locked = true }
                }
            }
            _ = try await room.command(.schedule, time.fields)
            let start = time.elapsed
            time.offset = 0
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(posts, 0)
            XCTAssertEqual(chats.state, .unavailable)
            let archive = try XCTUnwrap(room.model.archive)
            let waiting = try XCTUnwrap(archive.load().pendingNotices?["weekly"])
            XCTAssertEqual(waiting.attempts, 1)
            XCTAssertEqual(waiting.day, 20260105)
            locked = false
            chats.load()
            if change == .revoked {
                room.bus.presenceAllowed = false
                room.bus.presenceAllowed = true
            }
            time.offset = change == .expired ? 3601 : 29
            time.elapsed = start.advanced(by: .seconds(time.offset))
            room.model.tick()
            XCTAssertEqual(posts, 0)
            // The preparation started on Sunday but still targets Monday.
            time.offset = 301
            time.elapsed = max(time.elapsed, start.advanced(by: .seconds(301)))
            room.model.retry()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(calls, change == .recovered ? 2 : 1)
            XCTAssertEqual(posts, change == .recovered ? 1 : 0)
            XCTAssertNil(room.model.library.pendingNotices)
            XCTAssertEqual(room.model.library.attempted["weekly"], 20260105)
            XCTAssertEqual(try chats.active(), .main)
        }
    }

    @MainActor
    func testLockedChatDuringReceiptKeepsOnlyConfirmedRefusalAndItsDelay() async throws {
        for (status, beforeReply) in [(410, false), (410, true), (429, false), (429, true), (200, true), (503, false)] {
            let time = NoticeClock()
            let room = time.room()
            let peer = LinkTestService()
            defer { room.close(); peer.mux.close() }
            let client = LinkChatClient(mux: peer.mux, node: "notice-test")
            let original = UUID()
            try room.model.commit { $0.deviceChat = original }
            var file: Data?
            var locked = false
            let chats = LinkChatStorage(read: {
                guard !locked else { throw LinkFailure.locked }
                return file
            }, write: { file = $0 })
            chats.changed = { [weak chats, weak room] in
                guard let chats, let room else { return }
                room.bus.link.chatStorage = chats.state
            }
            chats.load(newPairing: true)
            var ids = [UUID]()
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                if request.path == "/chat/subscribe" {
                    try peer.send(request.stream, status: 200)
                    return
                }
                XCTAssertEqual(request.path, "/chat/stream")
                let fields = try LinkWire.object(request.body)
                let id = try XCTUnwrap(fields["session_id"] as? String)
                ids.append(try XCTUnwrap(UUID(uuidString: id)))
                let receipt: LinkObject = ["message_id": "received", "session_id": id, "is_thread": true]
                if ids.count == 1 {
                    locked = true
                    if beforeReply {
                        XCTAssertThrowsError(try chats.active())
                        room.model.tick()
                        XCTAssertTrue(room.model.delivery.busy)
                    }
                    let body = status == 200 ? try LinkWire.encode(receipt) : Data("{}".utf8)
                    try peer.send(request.stream, status: status, body: body,
                                  headers: status == 429 ? [("Retry-After", "90")] : [], end: true)
                } else {
                    try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
                }
            }
            room.bus.postDevice = { message, id, allowed, submit in
                try await chats.postNotice(message, thread: id, client: client,
                                           authorized: allowed, beforeWrite: submit)
            }
            _ = try await room.command(.schedule, time.fields)
            let start = time.elapsed
            time.offset = 0
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(ids, [original])
            XCTAssertEqual(room.bus.link.chatStorage, .unavailable)
            let saved = try XCTUnwrap(room.model.archive).load()
            let rejected = status == 410 || status == 429
            XCTAssertEqual(saved.pendingNotices?["weekly"]?.attempts, rejected ? 1 : nil)
            XCTAssertEqual(saved.deviceChat, status == 410 ? nil : original)
            room.model.retry()
            XCTAssertFalse(room.model.delivery.busy)
            locked = false
            chats.load()
            for seconds in [29.0, 30, 89, 90, 120] {
                time.offset = seconds
                time.elapsed = start.advanced(by: .seconds(seconds))
                room.model.retry()
                try await settle { !room.model.delivery.busy }
                let due = rejected && seconds >= (status == 429 ? 90 : 30)
                XCTAssertEqual(ids.count, due ? 2 : 1)
            }
            XCTAssertEqual(ids.last != original, status == 410)
            XCTAssertNil(room.model.library.pendingNotices)
        }
    }

    @MainActor
    func testUnsentRetrySaveFailureRecoversAndRotatesTheRefusedThreadWithoutResettingBudget() async throws {
        let time = NoticeClock()
        let room = time.room()
        let peer = LinkTestService()
        defer { room.close(); peer.mux.close() }
        var chatFile: Data?
        let chats = LinkChatStorage(read: { chatFile }, write: { chatFile = $0 })
        chats.load(newPairing: true)
        let client = LinkChatClient(mux: peer.mux, node: "notice-test")
        let archive = try XCTUnwrap(room.model.archive)
        let asset = RoomAsset(.image, bytes: 3)
        let payload = try archive.stage(Data([2, 4, 6]), as: asset.id)
        let withheld = room.root.appendingPathComponent("payload.fixture")
        try room.model.commit { $0.day = asset }
        var threads = [String]()
        peer.handle = { [weak peer] request in
            guard let peer, request.kind == 2 else { return }
            let fields = try LinkWire.object(request.body)
            let id = try XCTUnwrap(fields["session_id"] as? String)
            if request.path == "/chat/subscribe" {
                try peer.send(request.stream, status: 200)
                return
            }
            XCTAssertEqual(request.path, "/chat/stream")
            XCTAssertTrue(try archive.matchesPublished(room.model.library))
            XCTAssertNil(room.model.library.pendingNotices)
            threads.append(id)
            // The index still matches. Only publication of the new
            // snapshot fails while the immutable payload is missing.
            if threads.count == 1 { try FileManager.default.moveItem(at: payload, to: withheld) }
            if threads.count == 2 {
                try peer.send(request.stream, status: 429, body: Data("{}".utf8),
                              headers: [("Retry-After", "90")], end: true)
            } else {
                try peer.send(request.stream, status: 410, body: Data("{}".utf8), end: true)
            }
        }
        room.bus.postDevice = { message, id, allowed, submit in
            try await chats.postNotice(message, thread: id, client: client, authorized: allowed, beforeWrite: submit)
        }
        _ = try await room.command(.schedule, time.fields)
        let start = time.elapsed
        time.offset = 0
        room.model.tick()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(threads.count, 1)
        XCTAssertTrue(try archive.matchesPublished(room.model.library))
        let index = try HeldIndex(root: room.root)
        XCTAssertNil(room.model.library.pendingNotices)
        XCTAssertEqual(room.model.library.deviceChat?.uuidString.lowercased(), threads.first)
        XCTAssertThrowsError(try archive.matchesPublished(room.model.library))
        time.offset = 15
        time.elapsed = start.advanced(by: .seconds(15))
        room.model.tick()
        XCTAssertEqual(threads.count, 1)
        XCTAssertEqual(try Data(contentsOf: index.url.appendingPathComponent("fixture")), Data([1]))
        try index.restore()
        try FileManager.default.moveItem(at: withheld, to: payload)
        time.offset = 29
        time.elapsed = start.advanced(by: .seconds(29))
        room.model.tick()
        XCTAssertEqual(threads.count, 1)
        let saved = try archive.load()
        XCTAssertEqual(saved.pendingNotices?["weekly"]?.attempts, 1)
        XCTAssertNil(saved.deviceChat)
        for offset in [30.0, 119, 301, 600, 0, 900] {
            time.offset = offset
            time.elapsed = max(time.elapsed, start.advanced(by: .seconds(offset)))
            room.model.retry()
            try await settle { !room.model.delivery.busy }
            if offset == 30 || offset == 119 {
                XCTAssertEqual(threads.count, 2)
                XCTAssertEqual(room.model.library.pendingNotices?["weekly"]?.attempts, 2)
            }
        }
        XCTAssertEqual(threads.count, 3)
        XCTAssertNotEqual(threads.first, threads.dropFirst().first)
        XCTAssertEqual(threads.dropFirst().first, threads.last)
        XCTAssertNil(room.model.library.pendingNotices)
        XCTAssertNil(room.model.library.deviceChat)
        XCTAssertEqual(room.model.library.attempted["weekly"], 20260105)
        XCTAssertEqual(try chats.active(), .main)
    }

    @MainActor
    func testFailedRetrySaveNeverOverwritesAnotherRoomOrRevivesAnInvalidDay() async throws {
        enum Change: CaseIterable {
            case changedAtRefusal, otherStoredOwner, newerLibrary, revoked, cancelled, replaced, owner, expired
            case remounted, uncertain
        }
        for change in Change.allCases {
            let time = NoticeClock()
            let room = time.room()
            defer { room.close() }
            let archive = try XCTUnwrap(room.model.archive)
            var calls = 0
            var held: HeldIndex?
            var replacement: Data?
            room.bus.postDevice = { _, _, allowed, submit in
                calls += 1
                XCTAssertEqual(calls, 1)
                XCTAssertTrue(allowed())
                if change == .uncertain { try submit() }
                let index = try HeldIndex(root: room.root)
                held = index
                if change == .changedAtRefusal {
                    try index.restore()
                    let other = RoomArchive.Envelope(scope: "another", library: room.model.library)
                    let bytes = try PropertyListEncoder().encode(other)
                    try bytes.write(to: index.url, options: .atomic)
                    replacement = bytes
                }
                if change == .uncertain { throw LinkFailure.uncertain }
                throw LinkFailure.closed
            }
            _ = try await room.command(.schedule, time.fields)
            let start = time.elapsed
            time.offset = 0
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            let index = try XCTUnwrap(held)
            XCTAssertEqual(calls, 1)
            XCTAssertNil(room.model.library.pendingNotices)
            if let replacement { XCTAssertEqual(try Data(contentsOf: index.url), replacement) }
            try index.restore()
            time.offset = 1
            switch change {
            case .changedAtRefusal:
                XCTAssertNotNil(replacement)
            case .otherStoredOwner, .newerLibrary:
                var library = room.model.library
                if change == .newerLibrary { library.memo = "Newer content" }
                let scope = change == .otherStoredOwner ? "another" : "one"
                let saved = RoomArchive.Envelope(scope: scope, library: library)
                let other = try PropertyListEncoder().encode(saved)
                try other.write(to: index.url, options: .atomic)
                XCTAssertFalse(try archive.matchesPublished(room.model.library))
                room.model.tick()
                XCTAssertEqual(try Data(contentsOf: index.url), other)
                // Even changing back to the first file cannot revive a
                // reservation invalidated by the intervening replacement.
                try index.bytes.write(to: index.url, options: .atomic)
            case .revoked:
                room.bus.presenceAllowed = false
                room.bus.presenceAllowed = true
            case .cancelled:
                _ = try await room.command(.cancel, ["name": "weekly"])
            case .replaced:
                var fields = time.fields
                fields["request"] = "New agenda"
                _ = try await room.command(.schedule, fields)
            case .owner:
                room.change(owner: "other")
            case .expired:
                time.offset = 3601
            case .remounted:
                room.model.retry()
            case .uncertain:
                break
            }
            room.model.tick()
            time.offset = 301
            time.elapsed = start.advanced(by: .seconds(301))
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(calls, 1)
            XCTAssertNil(room.model.library.pendingNotices)
        }
    }

    @MainActor
    func testReplacingOnlyThePublishedRoomBlocksEveryOldWriterAndTheNextSchedule() async throws {
        enum Stage: CaseIterable {
            case reservation, handoff, delivered, uncertain, thirdRefusal
            case connect, timeout, rewind, expired, revoked
        }
        for stage in Stage.allCases {
            for otherOwner in [false, true] {
                let time = NoticeClock()
                let room = time.room()
                defer { room.close() }
                let store = try XCTUnwrap(room.model.archive)
                let index = room.root.appendingPathComponent("Library.plist")
                var replacement: Data?
                @MainActor func replacePublishedRoom() throws {
                    var newer = room.model.library
                    if !otherOwner {
                        var edited = time.fields
                        edited["request"] = "Revised schedule"
                        try newer.put(PanelNotice(edited, at: room.model.now()))
                    }
                    let next = RoomArchive.Envelope(scope: otherOwner ? "new" : "one", library: newer)
                    let bytes = try PropertyListEncoder().encode(next)
                    try bytes.write(to: index, options: .atomic)
                    replacement = bytes
                    XCTAssertFalse(try store.matchesPublished(room.model.library))
                }
                var calls = 0
                var posts = 0
                room.bus.postDevice = { message, _, allowed, submit in
                    XCTAssertTrue(message.contains("Monday brief"))
                    XCTAssertTrue(allowed())
                    calls += 1
                    if stage == .handoff {
                        try replacePublishedRoom()
                        XCTAssertThrowsError(try submit())
                        throw LinkFailure.closed
                    }
                    try submit()
                    posts += 1
                    if stage == .thirdRefusal, posts < 3 { throw LinkFailure.http(429, nil) }
                    try replacePublishedRoom()
                    switch stage {
                    case .delivered: return
                    case .uncertain: throw LinkFailure.uncertain
                    case .thirdRefusal: throw LinkFailure.http(429, nil)
                    default: XCTFail("The old reservation was handed off")
                    }
                }
                _ = try await room.command(.schedule, time.fields)
                var neighbor = time.fields
                neighbor["name"] = "z"
                neighbor["request"] = "Other schedule"
                if stage == .thirdRefusal { neighbor["time"] = "00:06" }
                _ = try await room.command(.schedule, neighbor)
                let start = time.elapsed
                time.offset = 0
                if stage == .reservation { try replacePublishedRoom() }
                switch stage {
                case .connect, .timeout, .rewind, .expired, .revoked:
                    room.bus.link.status = .offline
                    room.model.tick()
                    XCTAssertTrue(room.model.delivery.busy)
                    try replacePublishedRoom()
                    switch stage {
                    case .connect: room.bus.link.status = .ready
                    case .timeout: time.elapsed = start.advanced(by: .seconds(241))
                    case .rewind: time.offset = -3600
                    case .expired: time.offset = 3601
                    case .revoked:
                        room.bus.presenceAllowed = false
                        room.bus.presenceAllowed = true
                    default: break
                    }
                    room.model.tick()
                default:
                    let points: [TimeInterval] = stage == .thirdRefusal ? [0, 30, 60] : [0]
                    for offset in points {
                        time.offset = offset
                        time.elapsed = start.advanced(by: .seconds(offset))
                        room.model.tick()
                        try await settle { !room.model.delivery.busy }
                    }
                }
                let bytes = try XCTUnwrap(replacement)
                XCTAssertEqual(try Data(contentsOf: index), bytes)
                room.bus.link.status = .ready
                time.offset = 300
                time.elapsed = start.advanced(by: .seconds(300))
                room.model.tick()
                try await settle { !room.model.delivery.busy }
                XCTAssertEqual(try Data(contentsOf: index), bytes)
                let expected = stage == .thirdRefusal ? 3 : (stage == .delivered || stage == .uncertain ? 1 : 0)
                XCTAssertEqual(posts, expected)
                XCTAssertEqual(calls, stage == .handoff ? 1 : expected)
            }
        }
    }

    @MainActor
    func testSchedulePersistsOnlyThePendingWidgetDenialBeforeHandoff() async throws {
        let time = NoticeClock()
        let room = time.room()
        defer { room.close() }
        let store = try XCTUnwrap(room.model.archive)
        let index = room.root.appendingPathComponent("Library.plist")
        _ = try await room.command(.schedule, time.fields)
        let hosts = ["one.example.org", "two.example.org"]
        room.source["note.htm"] = Data("<p>Note</p>".utf8)
        _ = try await room.command(.save, ["name": "note", "path": "note.htm", "hosts": hosts])
        let question = try XCTUnwrap(room.model.prompt)
        let initial = try XCTUnwrap(room.model.library.panel("note"))
        let original = try Data(contentsOf: index)
        let snapshot = try PropertyListDecoder().decode(RoomArchive.Envelope.self, from: original)
        let payload = store.file(initial.asset)
        let hold = room.root.appendingPathComponent("missing.fixture")
        try FileManager.default.moveItem(at: payload, to: hold)
        room.model.promptAppeared(question)
        room.model.choose(.decline, for: question)
        XCTAssertTrue(room.model.widgetStopsPending)
        XCTAssertTrue(room.model.stopPending(initial, host: hosts[0]))
        XCTAssertFalse(room.model.stopPending(initial, host: hosts[1]))
        XCTAssertFalse(try store.matchesPublished(room.model.library))
        XCTAssertTrue(try store.matchesPublished(room.model.library, applyingStops: {
            room.model.stopPending($0, host: $1)
        }))
        var posts = 0
        room.bus.postDevice = { _, _, allowed, submit in
            XCTAssertTrue(allowed())
            XCTAssertTrue(try store.matchesPublished(room.model.library))
            XCTAssertFalse(room.model.widgetStopsPending)
            let saved = try XCTUnwrap(store.load().panel("note"))
            XCTAssertEqual(saved.access.denied, [hosts[0]])
            XCTAssertEqual(saved.access.pending, [hosts[1]])
            XCTAssertTrue(saved.access.allowed.isEmpty)
            try submit()
            posts += 1
        }
        time.offset = 0
        room.model.tick()
        XCTAssertFalse(room.model.delivery.busy)
        XCTAssertEqual(try Data(contentsOf: index), original)
        try FileManager.default.moveItem(at: hold, to: payload)
        enum Difference: CaseIterable { case owner, schedule, revision, decision, otherHost, memo }
        for difference in Difference.allCases {
            var other = snapshot.library
            switch difference {
            case .owner: break
            case .schedule:
                try other.removeNotice("weekly")
            case .revision:
                try other.edit("note") { $0.access = WidgetAccess(requesting: hosts) }
            case .decision, .otherHost:
                let host = hosts[difference == .decision ? 0 : 1]
                try other.edit("note") {
                    try $0.access.decide(.remember, hosts: [host], revision: initial.access.revision)
                }
            case .memo:
                other.memo = "Changed"
            }
            let changed = RoomArchive.Envelope(scope: difference == .owner ? "other" : "one", library: other)
            let bytes = try PropertyListEncoder().encode(changed)
            try bytes.write(to: index, options: .atomic)
            room.model.tick()
            XCTAssertFalse(room.model.delivery.busy)
            XCTAssertTrue(room.model.widgetStopsPending)
            XCTAssertEqual(try Data(contentsOf: index), bytes)
            XCTAssertEqual(posts, 0)
        }
        try original.write(to: index, options: .atomic)
        room.model.retry()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(posts, 1)
        XCTAssertFalse(room.model.widgetStopsPending)
        XCTAssertEqual(try store.load().panel("note")?.access.denied, [hosts[0]])
    }

    @MainActor
    func testMondayBudgetSurvivesSundayRollbackSaveFailureAndRemountWithoutBlockingOtherSchedules() async throws {
        for blocked in [false, true] {
            let time = NoticeClock()
            time.offset = -2 * 86400 // Create both on Friday and skip the weekend.
            let room = time.room()
            defer { room.close() }
            let store = try XCTUnwrap(room.model.archive)
            let monday = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-05T08:50:00Z"))
            let trigger = monday.timeIntervalSince(time.sunday)
            let start = time.elapsed
            var daily = 0
            var sunday = 0
            room.bus.postDevice = { message, _, allowed, submit in
                XCTAssertTrue(allowed())
                try submit()
                if message.contains("Sunday only") {
                    sunday += 1
                    XCTAssertLessThan(time.offset, trigger)
                    return
                }
                XCTAssertTrue(message.contains("Daily request"))
                XCTAssertGreaterThanOrEqual(time.offset, trigger)
                daily += 1
                throw LinkFailure.http(429, nil)
            }
            _ = try await room.command(.schedule, ["name": "daily", "request": "Daily request", "time": "09:00"])
            _ = try await room.command(.schedule, ["name": "sun", "request": "Sunday only",
                                                    "time": "09:00", "days": "Sun"])
            for offset in [0.0, 30] {
                time.offset = trigger + offset
                time.elapsed = start.advanced(by: .seconds(offset))
                room.model.tick()
                try await settle { !room.model.delivery.busy }
            }
            XCTAssertEqual(daily, 2)
            room.bus.link.status = .offline
            time.offset = trigger + 60
            time.elapsed = start.advanced(by: .seconds(60))
            room.model.tick()
            XCTAssertTrue(room.model.delivery.busy)
            XCTAssertEqual(try store.load().pendingNotices?["daily"]?.attempts, 2)

            let held = blocked ? try HeldIndex(root: room.root) : nil
            time.offset = trigger - 86400 + 120
            time.elapsed = start.advanced(by: .seconds(120))
            room.bus.link.status = .ready
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            if let held {
                XCTAssertEqual(sunday, 0)
                try held.restore()
            }
            room.model.retry()
            try await settle { !room.model.delivery.busy }
            let saved = try store.load()
            XCTAssertEqual(saved.pendingNotices?["daily"]?.day, 20260105)
            XCTAssertEqual(saved.pendingNotices?["daily"]?.attempts, 2)
            XCTAssertEqual(saved.attempted["sun"], 20260104)
            XCTAssertEqual(daily, 2)
            XCTAssertEqual(sunday, 1)
            for offset in [180.0, 210, 240, 300] {
                time.offset = trigger + offset
                time.elapsed = start.advanced(by: .seconds(offset))
                room.model.retry()
                try await settle { !room.model.delivery.busy }
            }
            XCTAssertEqual(daily, 3)
            XCTAssertEqual(sunday, 1)
            let closed = try store.load()
            XCTAssertNil(closed.pendingNotices)
            XCTAssertEqual(closed.attempted, ["daily": 20260105, "sun": 20260104])
        }
    }

    @MainActor
    func testFirstPermissionCheckCanResumeAStoredRetryOnlyWithoutAnActualRevocation() async throws {
        enum Decision: CaseIterable { case unrestricted, phoneRequired, changed }
        for decision in Decision.allCases {
            let time = NoticeClock()
            let room = time.room()
            defer { room.close() }
            let notice = try PanelNotice(time.fields, at: room.model.now())
            let saved = PendingNotice(revision: notice.id, day: 20260105, previous: nil,
                                      attempts: 2, retryAfter: time.sunday)
            try room.model.commit {
                try $0.put(notice)
                $0.attempted[notice.name] = saved.day
                $0.setPending(saved, for: notice.name)
            }
            room.bus.beginNoticePermissionCheck()
            room.bus.presenceAllowed = false
            var calls = 0
            room.bus.postDevice = { _, _, allowed, submit in
                XCTAssertEqual(decision, .unrestricted)
                XCTAssertFalse(room.bus.noticePermissionPending)
                XCTAssertTrue(allowed())
                try submit()
                calls += 1
                throw LinkFailure.http(429, nil)
            }
            time.offset = 30
            room.model.retry()
            XCTAssertEqual(room.model.library.pendingNotices?[notice.name], saved)
            XCTAssertFalse(room.model.delivery.busy)
            room.bus.presenceAllowed = true
            room.model.tick()
            XCTAssertEqual(room.model.library.pendingNotices?[notice.name], saved)
            XCTAssertFalse(room.model.delivery.busy)
            room.bus.finishNoticePermissionCheck(requiresPhone: decision == .phoneRequired)
            if decision == .changed { room.bus.invalidateNoticePermission() }
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            time.offset = 90
            room.model.retry()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(calls, decision == .unrestricted ? 1 : 0)
            XCTAssertEqual(room.model.library.attempted[notice.name], saved.day)
            XCTAssertNil(room.model.library.pendingNotices)
        }
    }

    @MainActor
    func testStoredChatRotatesOnlyAfterConfirmedRepairAndNeverRestartsTheDailyBudget() async throws {
        for previous: UUID? in [nil, UUID()] {
            let time = NoticeClock()
            let room = time.room()
            defer { room.close() }
            let old = UUID()
            let next = UUID()
            let store = try XCTUnwrap(room.model.archive)
            room.bus.link.deviceChatGeneration = previous
            try room.model.commit {
                $0.deviceChat = old
                $0.deviceChatGeneration = previous
            }
            var used = [UUID]()
            room.bus.postDevice = { _, thread, allowed, submit in
                let saved = try store.load()
                XCTAssertEqual(saved.deviceChat, thread)
                XCTAssertEqual(saved.deviceChatGeneration, room.bus.link.deviceChatGeneration)
                XCTAssertEqual(room.bus.link.chatStorage, .ready)
                XCTAssertTrue(allowed())
                try submit()
                used.append(thread)
                throw LinkFailure.http(429, nil)
            }
            _ = try await room.command(.schedule, time.fields)
            let start = time.elapsed
            time.offset = 0
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(used, [old])
            time.offset = 30
            time.elapsed = start.advanced(by: .seconds(30))
            for state: LinkChatStorage.State in [.missing, .damaged, .unknownSelection, .unavailable] {
                room.bus.link.chatStorage = state
                room.bus.link.deviceChatGeneration = next
                room.model.retry()
                XCTAssertFalse(room.model.delivery.busy)
                XCTAssertEqual(try store.load().deviceChat, old)
                XCTAssertEqual(room.model.library.deviceChatGeneration, previous)
                XCTAssertEqual(room.model.library.pendingNotices?["weekly"]?.attempts, 1)
            }
            if previous != nil {
                room.bus.link.deviceChatGeneration = nil
                room.bus.link.chatStorage = .ready
                room.model.retry()
                XCTAssertFalse(room.model.delivery.busy)
                XCTAssertEqual(room.model.library.deviceChat, old)
                XCTAssertEqual(room.model.library.deviceChatGeneration, previous)
            }
            room.bus.link.deviceChatGeneration = next
            room.bus.link.chatStorage = .ready
            let held = try HeldIndex(root: room.root)
            room.model.tick()
            XCTAssertFalse(room.model.delivery.busy)
            XCTAssertEqual(used, [old])
            XCTAssertEqual(room.model.library.deviceChat, old)
            XCTAssertEqual(room.model.library.deviceChatGeneration, previous)
            try held.restore()
            for offset in [30.0, 60, 90, 180] {
                time.offset = offset
                time.elapsed = start.advanced(by: .seconds(offset))
                room.model.retry()
                try await settle { !room.model.delivery.busy }
            }
            let saved = try store.load()
            let fresh = try XCTUnwrap(saved.deviceChat)
            XCTAssertNotEqual(fresh, old)
            XCTAssertEqual(used, [old, fresh, fresh])
            XCTAssertEqual(saved.deviceChatGeneration, next)
            XCTAssertNil(saved.pendingNotices)
        }
    }

    @MainActor
    func testQueuedWriterLosesAdmissionAcrossPhoneCheckOrChatRepairEvenBetweenPulses() async throws {
        for repair in [false, true] {
            for sent in [false, true] {
                let time = NoticeClock()
                let room = time.room()
                defer { room.close() }
                var pending: CheckedContinuation<Void, Never>?
                defer { pending?.resume() }
                var firstAllowed: (@MainActor () -> Bool)?
                var ids = [UUID]()
                var resumed = false
                room.bus.postDevice = { _, id, allowed, submit in
                    XCTAssertTrue(allowed())
                    ids.append(id)
                    if ids.count == 1 {
                        firstAllowed = allowed
                        if sent { try submit() }
                        await withCheckedContinuation { pending = $0 }
                        XCTAssertFalse(allowed())
                        XCTAssertThrowsError(try submit())
                        resumed = true
                        throw LinkFailure.closed
                    }
                    XCTAssertFalse(sent)
                    XCTAssertEqual(id != ids.first, repair)
                    try submit()
                }
                _ = try await room.command(.schedule, time.fields)
                time.offset = 0
                room.model.tick()
                try await settle { pending != nil }
                let check = try XCTUnwrap(firstAllowed)
                XCTAssertTrue(check())
                if repair {
                    room.bus.link.chatStorage = .missing
                    XCTAssertFalse(check())
                    room.bus.link.deviceChatGeneration = UUID()
                    room.bus.link.chatStorage = .ready
                } else {
                    room.bus.beginNoticePermissionCheck()
                    XCTAssertFalse(check())
                    room.bus.presenceAllowed = false
                    room.bus.presenceAllowed = true
                    room.bus.finishNoticePermissionCheck(requiresPhone: false)
                }
                XCTAssertFalse(check())
                room.model.tick()
                pending?.resume()
                pending = nil
                try await settle { resumed }
                XCTAssertEqual(room.model.library.pendingNotices?["weekly"]?.attempts, sent ? nil : 1)
                time.offset = 30
                time.elapsed = time.elapsed.advanced(by: .seconds(30))
                room.model.retry()
                try await settle { !room.model.delivery.busy }
                XCTAssertEqual(ids.count, sent ? 1 : 2)
                XCTAssertNil(room.model.library.pendingNotices)
                XCTAssertFalse(check())
            }
        }
    }

    @MainActor
    func testExpiryDuringPhoneOrStorageWaitSurvivesRewindAndKeepsTheNextWeekEligible() async throws {
        enum Block: CaseIterable { case phone, chat, connection, unsavedRefusal }
        for block in Block.allCases {
            let time = NoticeClock()
            let room = time.room()
            defer { room.close() }
            let old = UUID()
            try room.model.commit { $0.deviceChat = old }
            var held: HeldIndex?
            var posted = [UUID]()
            room.bus.postDevice = { _, thread, allowed, submit in
                XCTAssertTrue(allowed())
                try submit()
                posted.append(thread)
                if time.offset < time.week {
                    if block == .unsavedRefusal {
                        held = try HeldIndex(root: room.root)
                        throw LinkFailure.http(410, nil)
                    }
                    throw LinkFailure.http(429, nil)
                }
            }
            _ = try await room.command(.schedule, time.fields)
            if block == .connection { room.bus.link.status = .offline }
            time.offset = 0
            room.model.tick()
            if block == .connection { XCTAssertTrue(room.model.delivery.busy) }
            else { try await settle { !room.model.delivery.busy } }
            let initial = block == .connection ? 0 : 1
            XCTAssertEqual(posted.count, initial)
            if block == .phone {
                room.bus.beginNoticePermissionCheck()
                room.bus.presenceAllowed = false
            } else if block != .connection { room.bus.link.chatStorage = .unavailable }
            if held == nil { held = try HeldIndex(root: room.root) }
            time.offset = 3601
            time.elapsed = time.elapsed.advanced(by: .seconds(3601))
            room.model.tick()
            XCTAssertFalse(room.model.delivery.busy)
            try XCTUnwrap(held).restore()
            time.offset = 301
            room.bus.link.status = .ready
            room.bus.link.chatStorage = .ready
            if block == .phone {
                room.bus.presenceAllowed = true
                room.bus.finishNoticePermissionCheck(requiresPhone: false)
            }
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            room.model.retry()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(posted.count, initial)
            XCTAssertNil(room.model.library.pendingNotices)
            XCTAssertEqual(room.model.library.attempted["weekly"], 20260105)
            if block == .unsavedRefusal { XCTAssertNil(room.model.library.deviceChat) }
            time.offset = time.week
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(posted.count, initial + 1)
            XCTAssertEqual(posted.last != old, block == .unsavedRefusal)
        }
    }

    @MainActor
    func testFreshLaunchAfterLockedIndexAndRewindClosesOnlyTheExpiredDayOrRefusedThread() async throws {
        enum Scenario: CaseIterable { case connection, phone, chat, refused, otherOwner, replacement }
        for scenario in Scenario.allCases {
            let time = NoticeClock()
            let room = time.room()
            defer { room.close() }
            let store = try XCTUnwrap(room.model.archive)
            let thread = UUID()
            try room.model.commit { $0.deviceChat = thread }
            var held: HeldIndex?
            var initial = 0
            room.bus.postDevice = { message, id, _, submit in
                XCTAssertTrue(message.contains("Monday brief"))
                XCTAssertEqual(id, thread)
                try submit()
                initial += 1
                if scenario == .refused {
                    held = try HeldIndex(root: room.root)
                    throw LinkFailure.http(410, nil)
                }
                throw LinkFailure.http(429, nil)
            }
            _ = try await room.command(.schedule, time.fields)
            var other = time.fields
            other["name"] = "later"
            other["request"] = "Later brief"
            other["time"] = "00:10"
            _ = try await room.command(.schedule, other)
            let offline = scenario == .connection || scenario == .otherOwner || scenario == .replacement
            if offline { room.bus.link.status = .offline }
            time.offset = 0
            room.model.tick()
            if offline { XCTAssertTrue(room.model.delivery.busy) }
            else { try await settle { !room.model.delivery.busy } }
            XCTAssertEqual(initial, offline ? 0 : 1)
            if scenario == .phone {
                room.bus.beginNoticePermissionCheck()
                room.bus.presenceAllowed = false
            } else if !offline { room.bus.link.chatStorage = .unavailable }
            if held == nil { held = try HeldIndex(root: room.root) }
            time.offset = 3601
            time.elapsed = time.elapsed.advanced(by: .seconds(3601))
            room.model.tick()
            let index = try XCTUnwrap(held)
            XCTAssertEqual(try store.loadNoticeStops().count, 1)
            let file = room.root.appendingPathComponent("NoticeStops.plist")
            let bytes = try Data(contentsOf: file)
            XCTAssertNil(bytes.range(of: Data(thread.uuidString.utf8)))
            XCTAssertNil(bytes.range(of: Data(thread.uuidString.lowercased().utf8)))
            XCTAssertNil(bytes.range(of: Data("Monday brief".utf8)))
            XCTAssertTrue(try room.root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
            // Terminate before the old process can read the index again.
            room.bus.update(RoomConditions())
            room.model.delivery.stop()
            try index.restore()
            time.offset = 301
            let owner = scenario == .otherOwner ? "another" : "one"
            if scenario == .otherOwner || scenario == .replacement {
                var snapshot = try PropertyListDecoder().decode(RoomArchive.Envelope.self, from: index.bytes).library
                if scenario == .replacement {
                    try snapshot.removeNotice("weekly")
                    var fields = time.fields
                    fields["request"] = "New revision"
                    try snapshot.put(PanelNotice(fields, at: time.sunday.addingTimeInterval(-7200)))
                }
                let revised = RoomArchive.Envelope(scope: owner, library: snapshot)
                try PropertyListEncoder().encode(revised).write(to: index.url, options: .atomic)
            }

            let bus = RoomBus()
            let fresh = MuseContent(root: room.root, defaults: room.preferences,
                                    now: { time.sunday.addingTimeInterval(time.offset) })
            fresh.delivery.zone = { time.zone }
            fresh.delivery.instant = { time.elapsed }
            fresh.delivery.uptime = { 5601 }
            bus.link.owner = owner
            bus.link.vaultAccess = .ready
            bus.link.status = .ready
            var requests = [String]()
            var ids = [UUID]()
            bus.postDevice = { message, id, allowed, submit in
                XCTAssertTrue(allowed())
                XCTAssertTrue(try store.loadNoticeStops().isEmpty)
                try submit()
                requests.append(message)
                ids.append(id)
            }
            fresh.install(in: bus)
            defer { bus.update(RoomConditions()) }
            bus.update(RoomConditions(foreground: true, authorized: true, linked: true, ready: true, owner: owner))
            try await settle { !fresh.delivery.busy }
            let count = scenario == .otherOwner || scenario == .replacement ? 2 : 1
            XCTAssertEqual(requests.count, count)
            XCTAssertTrue(requests.first?.contains("Later brief") == true)
            XCTAssertEqual(requests.contains { $0.contains("Monday brief") }, scenario == .otherOwner)
            XCTAssertEqual(requests.contains { $0.contains("New revision") }, scenario == .replacement)
            XCTAssertEqual(ids.first != thread, scenario == .refused)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertNil(fresh.library.pendingNotices)
            XCTAssertEqual(fresh.library.attempted["weekly"], 20260105)
            time.offset = time.week
            fresh.tick()
            try await settle { !fresh.delivery.busy }
            XCTAssertEqual(requests.count, count + 1)
            XCTAssertEqual(Set(ids).count, 1)
            XCTAssertEqual(fresh.library.attempted["weekly"], 20260112)
        }
    }

    @MainActor
    func testPersistedPolicyIsInheritedByWaitAndRefusalButNotByAChangedPhonePolicy() async throws {
        for original: UUID? in [nil, UUID()] {
            for changed in [false, true] {
                let time = NoticeClock()
                let room = time.room()
                defer { room.close() }
                let store = try XCTUnwrap(room.model.archive)
                room.bus.noticePolicyID = original
                var posts = 0
                room.bus.postDevice = { _, _, allowed, submit in
                    XCTAssertTrue(allowed())
                    try submit()
                    posts += 1
                    throw LinkFailure.http(429, nil)
                }
                _ = try await room.command(.schedule, time.fields)
                let start = time.elapsed
                room.bus.link.status = .offline
                time.offset = 0
                room.model.tick()
                let wait = try XCTUnwrap(store.load().pendingNotices?["weekly"])
                XCTAssertEqual(wait.attempts, 0)
                XCTAssertEqual(wait.noticePolicyID, original)
                room.bus.link.status = .ready
                room.model.tick()
                try await settle { !room.model.delivery.busy }
                let retry = try XCTUnwrap(store.load().pendingNotices?["weekly"])
                XCTAssertEqual(retry.attempts, 1)
                XCTAssertEqual(retry.noticePolicyID, original)

                time.offset = 30
                time.elapsed = start.advanced(by: .seconds(30))
                room.bus.beginNoticePermissionCheck()
                room.bus.noticePolicyID = nil
                room.bus.presenceAllowed = false
                room.model.retry()
                XCTAssertEqual(try store.load().pendingNotices?["weekly"], retry)
                XCTAssertEqual(posts, 1)
                // Only the saved token changes. No old in-memory policy
                // revision is needed to reject the stale reservation.
                let live = room.bus.noticePermissionRevision
                room.bus.noticePolicyID = changed ? UUID() : original
                room.bus.presenceAllowed = true
                room.bus.finishNoticePermissionCheck(requiresPhone: false)
                XCTAssertEqual(room.bus.noticePermissionRevision, live)
                for seconds in [30.0, 60, 120] {
                    time.offset = seconds
                    time.elapsed = start.advanced(by: .seconds(seconds))
                    room.model.retry()
                    try await settle { !room.model.delivery.busy }
                    if !changed && seconds == 30 {
                        let second = try XCTUnwrap(store.load().pendingNotices?["weekly"])
                        XCTAssertEqual(second.noticePolicyID, original)
                        XCTAssertEqual(second.attempts, 2)
                    }
                }
                XCTAssertEqual(posts, changed ? 1 : 3)
                XCTAssertNil(room.model.library.pendingNotices)
                XCTAssertEqual(room.model.library.attempted["weekly"], 20260105)
                time.offset = time.week
                room.model.tick()
                try await settle { !room.model.delivery.busy }
                let following = try XCTUnwrap(store.load().pendingNotices?["weekly"])
                XCTAssertEqual(following.day, 20260112)
                XCTAssertEqual(following.noticePolicyID, room.bus.noticePolicyID)
                XCTAssertEqual(following.attempts, 1)
            }
        }
    }

    @MainActor
    func testUnreadableStopRecordAtHandoffBlocksPostingUntilRecoveryWithoutResettingAttempts() async throws {
        let time = NoticeClock()
        let room = time.room()
        defer { room.close() }
        let path = room.root.appendingPathComponent("NoticeStops.plist")
        let unreadable = Data([0, 1, 0])
        var started = 0
        var posted = 0
        room.bus.postDevice = { _, _, allowed, submit in
            started += 1
            XCTAssertTrue(allowed())
            if started == 1 {
                try unreadable.write(to: path, options: [.atomic, .completeFileProtection])
                XCTAssertThrowsError(try submit())
                throw LinkFailure.closed
            }
            try submit()
            posted += 1
            throw LinkFailure.uncertain
        }
        _ = try await room.command(.schedule, time.fields)
        time.offset = 0
        room.model.tick()
        try await settle { !room.model.delivery.busy }
        time.offset = 30
        time.elapsed = time.elapsed.advanced(by: .seconds(30))
        room.model.retry()
        XCTAssertFalse(room.model.delivery.busy)
        XCTAssertEqual(try Data(contentsOf: path), unreadable)
        XCTAssertEqual(room.model.library.pendingNotices?["weekly"]?.attempts, 1)
        XCTAssertEqual(started, 1)
        XCTAssertEqual(posted, 0)
        try FileManager.default.removeItem(at: path)
        room.model.tick()
        try await settle { !room.model.delivery.busy }
        time.offset = 300
        room.model.retry()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(started, 2)
        XCTAssertEqual(posted, 1)
        XCTAssertNil(room.model.library.pendingNotices)
    }

    @MainActor
    func testWaitingForVMReleasesOnlyTheUnsentDayOnRollback() async throws {
        let time = NoticeClock()
        let room = time.room()
        defer { room.close() }
        let store = RoomArchive(root: room.root, scope: "one")
        var posts = [UUID]()
        var wakes = 0
        room.bus.reconnect = {
            wakes += 1
            do {
                let saved = try store.load()
                XCTAssertEqual(saved.attempted["weekly"], 20260112)
            } catch {
                XCTFail("Could not read the saved schedule before reconnecting")
            }
        }
        room.bus.postDevice = { _, thread, allowed, submit in
            let saved = try store.load()
            XCTAssertEqual(saved.deviceChat, thread)
            XCTAssertEqual(saved.attempted["weekly"], posts.isEmpty ? 20260105 : 20260112)
            XCTAssertTrue(allowed())
            try submit()
            XCTAssertTrue(allowed())
            posts.append(thread)
        }
        _ = try await room.command(.schedule, time.fields)
        time.offset = 0
        room.model.tick()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(posts.count, 1)

        room.bus.link.status = .serviceUnavailable
        time.offset = time.week
        room.model.tick()
        room.model.tick()
        XCTAssertEqual(wakes, 1)
        XCTAssertTrue(room.model.delivery.busy)
        time.offset -= 3600
        time.elapsed = time.elapsed.advanced(by: .seconds(15))
        room.bus.link.status = .ready
        room.model.tick()
        XCTAssertFalse(room.model.delivery.busy)
        XCTAssertEqual(try store.load().attempted["weekly"], 20260105)
        room.model.retry()
        time.offset = time.week - 1
        room.model.tick()
        XCTAssertEqual(posts.count, 1)
        time.offset += 1
        room.model.tick()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(Set(posts).count, 1)
        for delay in [540.0, 3600, -3600, 0] {
            time.offset = time.week + delay
            room.model.retry()
            room.model.tick()
            XCTAssertFalse(room.model.delivery.busy)
        }
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(try store.load().attempted["weekly"], 20260112)
    }

    @MainActor
    func testZoneRetreatDuringSubscriptionAndRollbackAfterAmbiguousWrite() async throws {
        let time = NoticeClock()
        let room = time.room()
        defer { room.close() }
        var messages = 0
        var subscriptions = 0
        var original: UUID?
        room.bus.postDevice = { _, id, allowed, submit in
            subscriptions += 1
            XCTAssertTrue(allowed())
            if subscriptions == 1 {
                original = id
                time.zone = try XCTUnwrap(TimeZone(secondsFromGMT: -3600))
                XCTAssertThrowsError(try submit())
                XCTAssertFalse(allowed())
                throw LinkFailure.refused
            }
            XCTAssertEqual(id, original)
            try submit()
            XCTAssertTrue(allowed())
            XCTAssertThrowsError(try submit())
            messages += 1
            time.offset -= 3600
            XCTAssertFalse(allowed())
            throw LinkFailure.uncertain
        }
        _ = try await room.command(.schedule, time.fields)
        time.offset = 0
        room.model.tick()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(subscriptions, 1)
        XCTAssertEqual(messages, 0)
        XCTAssertNil(room.model.library.attempted["weekly"])
        room.model.retry()
        time.offset = 3600
        room.model.tick()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(time.offset, 0)
        XCTAssertEqual(room.model.library.attempted["weekly"], 20260105)
        time.offset = 3600
        room.model.retry()
        room.model.tick()
        XCTAssertFalse(room.model.delivery.busy)
        XCTAssertEqual(subscriptions, 2)
        XCTAssertEqual(messages, 1)
    }

    @MainActor
    func testTimeoutUsesElapsedTimeAndForwardJumpsCannotSendAnExpiredDay() async throws {
        let time = NoticeClock()
        let room = time.room()
        defer { room.close() }
        var sent = 0
        room.bus.postDevice = { _, _, _, submit in
            try submit()
            sent += 1
        }
        _ = try await room.command(.schedule, time.fields)
        for week in 0...3 {
            let start = time.week * Double(week)
            time.offset = start
            room.bus.link.status = .offline
            room.model.tick()
            XCTAssertTrue(room.model.delivery.busy)
            switch week {
            case 0:
                time.elapsed = time.elapsed.advanced(by: .seconds(240))
                time.offset -= 3600
            case 1: time.offset += 3601
            case 2: time.offset += 86400
            default: time.elapsed = time.elapsed.advanced(by: .seconds(239))
            }
            room.bus.link.status = .ready
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(sent, week == 0 ? 0 : (week == 3 ? 2 : 1))
            time.offset = start
            room.model.tick()
            // An elapsed connection timeout leaves a never-sent day open.
            // Jumping beyond the one-hour window permanently closes it.
            try await settle { !room.model.delivery.busy }
            XCTAssertFalse(room.model.delivery.busy)
            XCTAssertEqual(sent, week == 3 ? 2 : 1)
        }
    }

    @MainActor
    func testWaitingRechecksBothSilentAndSuspendedOwnerAndDoesNotSpendAttempts() async throws {
        let time = NoticeClock()
        let room = time.room()
        defer { room.close() }
        var checks = 0
        var posts = 0
        var previous: (@MainActor () -> Bool)?
        room.bus.prepareNotice = { owner, allowed in
            XCTAssertEqual(owner, "one")
            XCTAssertTrue(allowed())
            checks += 1
            previous = allowed
        }
        room.bus.postDevice = { _, _, allowed, beforeWrite in
            XCTAssertTrue(allowed())
            XCTAssertFalse(previous?() ?? true)
            try beforeWrite()
            posts += 1
        }
        _ = try await room.command(.schedule, time.fields)
        time.offset = 0
        room.bus.link.status = .offline
        room.model.tick()
        try await settle { checks == 1 }
        time.elapsed = time.elapsed.advanced(by: .seconds(14))
        room.model.tick()
        await Task.yield()
        XCTAssertEqual(checks, 1)
        room.bus.link.suspended = true
        room.bus.link.status = .ready
        time.elapsed = time.elapsed.advanced(by: .seconds(1))
        room.model.tick()
        try await settle { checks == 2 }
        XCTAssertEqual(posts, 0)
        time.offset = 240
        time.elapsed = time.elapsed.advanced(by: .seconds(225))
        room.model.tick()
        XCTAssertFalse(room.model.delivery.busy)
        XCTAssertFalse(previous?() ?? true)
        XCTAssertEqual(room.model.library.pendingNotices?["weekly"]?.attempts, 0)
        room.bus.link.suspended = false
        time.offset += 30
        time.elapsed = time.elapsed.advanced(by: .seconds(30))
        room.model.retry()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(posts, 1)
        XCTAssertNil(room.model.library.pendingNotices)
        time.offset = 0
        room.model.retry()
        XCTAssertFalse(room.model.delivery.busy)
        XCTAssertEqual(posts, 1)
    }

    @MainActor
    func testPermissionOffAndOnInvalidatesWaiterAndItsSavedRetry() async throws {
        let time = NoticeClock()
        let room = time.room()
        defer { room.close() }
        var previous: (@MainActor () -> Bool)?
        room.bus.prepareNotice = { _, allowed in previous = allowed }
        room.bus.postDevice = { _, _, _, _ in XCTFail("Permission changed during the wait") }
        _ = try await room.command(.schedule, time.fields)
        time.offset = 0
        room.bus.link.status = .reconnecting
        room.model.tick()
        try await settle { previous != nil }
        let stillAllowed = try XCTUnwrap(previous)
        XCTAssertTrue(stillAllowed())
        room.bus.presenceAllowed = false
        room.bus.presenceAllowed = true
        XCTAssertFalse(stillAllowed())
        room.model.tick()
        room.bus.link.status = .ready
        time.offset = 310
        room.model.retry()
        XCTAssertFalse(room.model.delivery.busy)
        XCTAssertNil(room.model.library.pendingNotices)
    }

    @MainActor
    func testRewoundReservationStaysClosedAfterRevocationOrExpiryButNextMondayStillRuns() async throws {
        enum Invalidation: CaseIterable { case permission, expired }
        for reason in Invalidation.allCases {
            let time = NoticeClock()
            let room = time.room()
            defer { room.close() }
            let store = RoomArchive(root: room.root, scope: "one")
            var sends = 0
            room.bus.postDevice = { _, _, allowed, submit in
                XCTAssertTrue(allowed())
                try submit()
                sends += 1
            }
            _ = try await room.command(.schedule, time.fields)
            time.offset = 0
            room.bus.link.status = .reconnecting
            room.model.tick()
            XCTAssertTrue(room.model.delivery.busy)
            // Move Sunday 23:55 back before Monday's preparation window.
            time.offset = -3600
            room.model.tick()
            XCTAssertNil(room.model.library.attempted["weekly"])
            XCTAssertEqual(room.model.library.pendingNotices?["weekly"]?.day, 20260105)
            XCTAssertFalse(room.model.delivery.busy)
            switch reason {
            case .permission:
                room.bus.presenceAllowed = false
                room.bus.presenceAllowed = true
            case .expired:
                time.offset = 3601
            }
            room.model.tick()
            let closed = try store.load()
            XCTAssertNil(closed.pendingNotices)
            XCTAssertEqual(closed.attempted["weekly"], 20260105)
            room.bus.link.status = .ready
            time.offset = 60
            room.model.retry()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(sends, 0)
            time.offset = time.week
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(sends, 1)
            XCTAssertEqual(try store.load().attempted["weekly"], 20260112)
        }
    }

    @MainActor
    func testLostSubscriptionThenRejectedDestinationThenOneAcknowledgementAcrossRestarts() async throws {
        let time = NoticeClock()
        let room = time.room()
        defer { room.close() }
        let store = RoomArchive(root: room.root, scope: "one")
        var threads = [UUID]()
        var accepted = 0
        room.bus.postDevice = { message, thread, allowed, submit in
            let disk = try store.load()
            XCTAssertEqual(disk.attempted["weekly"], 20260105)
            XCTAssertNil(disk.pendingNotices)
            XCTAssertEqual(disk.deviceChat, thread)
            XCTAssertTrue(message.contains("Monday brief"))
            XCTAssertTrue(allowed())
            threads.append(thread)
            if threads.count == 1 { throw LinkFailure.closed }
            try submit()
            if threads.count == 2 { throw LinkFailure.http(410, nil) }
            accepted += 1
        }
        _ = try await room.command(.schedule, time.fields)
        let start = time.elapsed
        for index in 1...3 {
            time.offset = Double(index - 1) * 30
            time.elapsed = start.advanced(by: .seconds(time.offset))
            room.model.retry()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(threads.count, index)
            let disk = try store.load()
            if index < 3 {
                XCTAssertEqual(disk.pendingNotices?["weekly"]?.attempts, index)
                XCTAssertEqual(disk.deviceChat, index == 1 ? threads.first : nil)
            } else {
                XCTAssertNil(disk.pendingNotices)
            }
        }
        XCTAssertEqual(threads.first, threads.dropFirst().first)
        XCTAssertNotEqual(threads.first, threads.last)
        for offset in [0.0, 90, 300, 3600] {
            time.offset = offset
            room.model.retry()
            XCTAssertFalse(room.model.delivery.busy)
        }
        XCTAssertEqual(threads.count, 3)
        XCTAssertEqual(accepted, 1)
        XCTAssertEqual(room.bus.link.selection, "Main")
    }

    @MainActor
    func testPreflightRetryLimitAndUncertainDeliverySurviveRestartAndRollback() async throws {
        for failure: LinkFailure in [.busy, .uncertain, .timeout, .http(502, nil), .http(429, 60)] {
            let time = NoticeClock()
            let room = time.room()
            defer { room.close() }
            var sends = 0
            room.bus.postDevice = { _, _, _, submit in
                sends += 1
                if failure != .busy && failure != .uncertain { try submit() }
                throw failure
            }
            _ = try await room.command(.schedule, time.fields)
            let start = time.elapsed
            for offset in [0.0, 30, 60, 90, 120, 180, 600, 0, 3600] {
                time.offset = offset
                time.elapsed = max(time.elapsed, start.advanced(by: .seconds(offset)))
                room.model.retry()
                try await settle { !room.model.delivery.busy }
                if failure == .http(429, 60), offset == 30 { XCTAssertEqual(sends, 1) }
            }
            let retryable = failure == .busy || failure == .http(429, 60)
            XCTAssertEqual(sends, retryable ? 3 : 1)
            XCTAssertNil(room.model.library.pendingNotices)
            XCTAssertEqual(room.model.library.attempted["weekly"], 20260105)
        }
    }

    @MainActor
    func testReplacedOrRemovedScheduleDoesNotInheritRejectedMessage() async throws {
        for remove in [false, true] {
            let time = NoticeClock()
            let room = time.room()
            defer { room.close() }
            var messages = [String]()
            room.bus.postDevice = { message, _, _, _ in
                messages.append(message)
                throw LinkFailure.closed
            }
            _ = try await room.command(.schedule, time.fields)
            time.offset = 0
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(room.model.library.pendingNotices?["weekly"]?.attempts, 1)
            time.offset = 1
            if remove {
                _ = try await room.command(.cancel, ["name": "weekly"])
            } else {
                var fields = time.fields
                fields["request"] = "Revised request"
                _ = try await room.command(.schedule, fields)
            }
            time.offset = 60
            room.model.retry()
            XCTAssertNil(room.model.library.pendingNotices)
            XCTAssertFalse(room.model.delivery.busy)
            XCTAssertEqual(messages.count, 1)
            time.offset = time.week
            room.model.tick()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(messages.count, remove ? 1 : 2)
            if !remove {
                XCTAssertTrue(messages.last?.contains("Revised request") == true)
                XCTAssertFalse(messages.last?.contains("Monday brief") == true)
            }
        }
    }

    @MainActor
    func testQueuedWriteLosesAuthorityOnScheduleAndSessionChanges() async throws {
        enum Change: CaseIterable { case edit, remove, suspend, owner }
        for change in Change.allCases {
            let time = NoticeClock()
            let room = time.room()
            defer { room.close() }
            var allowed: (@MainActor () -> Bool)?
            var submit: (@MainActor () throws -> Void)?
            var pending: CheckedContinuation<Void, Never>?
            var resumed = false
            var count = 0
            defer { pending?.resume() }
            room.bus.postDevice = { _, _, permit, write in
                count += 1
                allowed = permit
                submit = write
                await withCheckedContinuation { pending = $0 }
                resumed = true
                throw LinkFailure.closed
            }
            _ = try await room.command(.schedule, time.fields)
            time.offset = 0
            room.model.tick()
            try await settle { pending != nil }
            let check = try XCTUnwrap(allowed)
            let send = try XCTUnwrap(submit)
            XCTAssertTrue(check())
            switch change {
            case .edit:
                var next = time.fields
                next["request"] = "Revised"
                _ = try await room.command(.schedule, next)
            case .remove:
                _ = try await room.command(.cancel, ["name": "weekly"])
            case .suspend:
                let original = room.bus.conditions
                var away = original
                away.foreground = false
                room.bus.update(away)
                room.bus.update(original)
            case .owner:
                room.change(owner: "other")
            }
            XCTAssertFalse(check())
            XCTAssertThrowsError(try send())
            pending?.resume()
            pending = nil
            try await settle { resumed }
            room.model.tick()
            XCTAssertFalse(room.model.delivery.busy)
            XCTAssertEqual(count, 1)
        }
    }

    @MainActor
    func testForegroundRecoveryOnlyReservesTheUnsubmittedSameDayForTheSamePermission() async throws {
        enum Situation: CaseIterable, Equatable { case subscription, submitted, revoked, replaced, expired }
        for situation in Situation.allCases {
            let time = NoticeClock()
            let room = time.room()
            defer { room.close() }
            var pending: CheckedContinuation<Void, Never>?
            defer { pending?.resume() }
            var calls = [UUID]()
            var writes = 0
            var finished = false
            room.bus.postDevice = { _, thread, allowed, submit in
                XCTAssertTrue(allowed())
                calls.append(thread)
                if calls.count == 1 {
                    if situation == .submitted {
                        try submit()
                        writes += 1
                    }
                    await withCheckedContinuation { pending = $0 }
                    XCTAssertFalse(allowed())
                    XCTAssertThrowsError(try submit())
                    finished = true
                    throw LinkFailure.closed
                }
                XCTAssertEqual(situation, .subscription)
                try submit()
                writes += 1
            }
            _ = try await room.command(.schedule, time.fields)
            time.offset = 0
            room.model.tick()
            try await settle { pending != nil }
            let active = room.bus.conditions
            var away = active
            away.foreground = false
            room.bus.update(away)
            XCTAssertFalse(room.model.delivery.busy)
            if situation == .revoked {
                room.bus.presenceAllowed = false
                room.bus.presenceAllowed = true
            }
            if situation == .expired { time.offset = 3601 }
            room.bus.update(active)
            if situation == .replaced {
                time.offset = 1
                var revised = time.fields
                revised["request"] = "Replacement"
                _ = try await room.command(.schedule, revised)
            }
            pending?.resume()
            pending = nil
            try await settle { finished }
            XCTAssertEqual(calls.count, 1)
            if situation == .subscription {
                XCTAssertEqual(room.model.library.pendingNotices?["weekly"]?.attempts, 1)
            } else {
                XCTAssertNil(room.model.library.pendingNotices)
            }
            let start = time.elapsed
            time.offset = 29
            time.elapsed = start.advanced(by: .seconds(29))
            room.model.retry()
            XCTAssertFalse(room.model.delivery.busy)
            XCTAssertEqual(calls.count, 1)
            for seconds in [30.0, 90, 0, 300] {
                time.offset = seconds
                time.elapsed = max(time.elapsed, start.advanced(by: .seconds(seconds)))
                room.model.tick()
                try await settle { !room.model.delivery.busy }
            }
            XCTAssertEqual(calls.count, situation == .subscription ? 2 : 1)
            XCTAssertEqual(Set(calls).count, 1)
            XCTAssertEqual(writes, situation == .subscription || situation == .submitted ? 1 : 0)
        }
    }

    @MainActor
    func testThreeInterruptedSubscriptionsExhaustTheDayWithoutAuthorizingOldWriters() async throws {
        let time = NoticeClock()
        let room = time.room()
        defer { room.close() }
        var subscriptions = 0
        var completed = 0
        var pending: CheckedContinuation<Void, Never>?
        defer { pending?.resume() }
        room.bus.postDevice = { _, _, allowed, submit in
            XCTAssertTrue(allowed())
            subscriptions += 1
            await withCheckedContinuation { pending = $0 }
            XCTAssertFalse(allowed())
            XCTAssertThrowsError(try submit())
            completed += 1
            throw LinkFailure.closed
        }
        _ = try await room.command(.schedule, time.fields)
        let start = time.elapsed
        for expected in 1...3 {
            time.offset = Double(expected - 1) * 30
            time.elapsed = start.advanced(by: .seconds(time.offset))
            room.model.tick()
            try await settle { pending != nil }
            let active = room.bus.conditions
            var away = active
            away.foreground = false
            room.bus.update(away)
            room.bus.update(active)
            pending?.resume()
            pending = nil
            try await settle { completed == expected }
            XCTAssertEqual(subscriptions, expected)
            XCTAssertFalse(room.model.delivery.busy)
        }
        XCTAssertNil(room.model.library.pendingNotices)
        time.offset = 300
        room.model.retry()
        XCTAssertFalse(room.model.delivery.busy)
        XCTAssertEqual(subscriptions, 3)
    }

    @MainActor
    func testFirstSubscriptionDisconnectPreservesCreationForNextMonday() async throws {
        let time = NoticeClock()
        let room = time.room()
        defer { room.close() }
        var chatFile: Data?
        let storage = LinkChatStorage(read: { chatFile }, write: { chatFile = $0 })
        storage.load(newPairing: true)
        let first = LinkTestService()
        let next = LinkTestService()
        defer { first.mux.close(); next.mux.close() }
        first.handle = { [weak first] request in
            guard request.kind == 2 else { return }
            XCTAssertEqual(request.path, "/chat/subscribe")
            first?.mux.close()
        }
        var status404 = 0
        var sent = 0
        var expected: UUID?
        next.handle = { [weak next] request in
            guard let next, request.kind == 2 else { return }
            let values = try LinkWire.object(request.body)
            let thread = try XCTUnwrap(expected).uuidString.lowercased()
            XCTAssertEqual(values["session_id"] as? String, thread)
            switch request.path {
            case "/chat/subscribe" where sent == 0:
                status404 += 1
                try next.send(request.stream, status: 404, end: true)
            case "/chat/stream":
                sent += 1
                XCTAssertEqual(status404, 1)
                XCTAssertTrue((values["message"] as? String)?.contains("Monday brief") == true)
                XCTAssertEqual(values["output_modality"] as? String, "text")
                let receipt: LinkObject = ["message_id": "accepted", "session_id": thread, "is_thread": true]
                try next.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
            case "/chat/subscribe":
                try next.send(request.stream, status: 200)
            default:
                XCTFail("Unexpected scheduled request")
                throw LinkFailure.invalid
            }
        }
        var routes = [UUID]()
        var acknowledged = 0
        room.bus.postDevice = { message, thread, permitted, write in
            routes.append(thread)
            let service = routes.count == 1 ? first : next
            let client = LinkChatClient(mux: service.mux, node: "test")
            try await storage.postNotice(message, thread: thread, client: client,
                                         authorized: permitted, beforeWrite: write)
            acknowledged += 1
        }
        _ = try await room.command(.schedule, time.fields)
        time.offset = 0
        room.model.tick()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(first.seen.filter { $0.kind == 2 }.map(\.path), ["/chat/subscribe"])
        XCTAssertEqual(acknowledged, 0)
        let thread = try XCTUnwrap(room.model.library.deviceChat)
        expected = thread
        XCTAssertEqual(routes, [thread])
        room.model.retry()
        storage.load()
        XCTAssertFalse(room.model.delivery.busy)
        time.offset = time.week
        room.model.tick()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(routes, [thread, thread])
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(status404, 1)
        XCTAssertEqual(acknowledged, 1)
        XCTAssertEqual(room.model.library.deviceChat, thread)
        XCTAssertEqual(try storage.active(), .main)
        XCTAssertEqual(room.bus.link.selection, "Main")
        room.model.retry()
        XCTAssertFalse(room.model.delivery.busy)
        XCTAssertEqual(sent, 1)
    }
}
#endif

#if os(iOS)
extension NoticeDeliveryTests {
    @MainActor
    func testEarlierDeviceUptimeIsSavedBeforeTheNextScheduledAttempt() async throws {
        let clock = NoticeClock()
        let room = clock.room()
        defer { room.close() }
        let disk = RoomArchive(root: room.root, scope: "one")
        var elapsed: TimeInterval = 50
        room.model.delivery.uptime = { elapsed }
        var destinations = [UUID]()
        room.bus.postDevice = { _, thread, allowed, submit in
            XCTAssertTrue(allowed())
            try submit()
            destinations.append(thread)
            if destinations.count == 1 { throw LinkFailure.http(429, 90) }
        }
        _ = try await room.command(.schedule, clock.fields)
        clock.offset = 0
        room.model.tick()
        try await settle { !room.model.delivery.busy }
        let original = try XCTUnwrap(destinations.first)
        XCTAssertEqual(try disk.load().pendingNotices?["weekly"]?.serviceDelay?.start, 50)

        elapsed = 5
        clock.offset = 1800
        room.model.retry()
        let waiting = try XCTUnwrap(disk.load().pendingNotices?["weekly"])
        XCTAssertEqual(waiting.serviceDelay?.start, 0)
        XCTAssertEqual(waiting.attempts, 1)
        XCTAssertEqual(destinations, [original])
        for second in [50.0, 89, 90, 120] {
            elapsed = second
            clock.offset = 1
            room.model.retry()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(destinations, second < 90 ? [original] : [original, original])
        }
        XCTAssertNil(try disk.load().pendingNotices)
    }

    @MainActor
    func testExplicitNoticeDelayDoesNotFollowTheWallClockThroughARemount() async throws {
        let time = NoticeClock()
        let room = time.room()
        defer { room.close() }
        let start = time.elapsed
        var sends = 0
        room.bus.postDevice = { _, _, allowed, submit in
            XCTAssertTrue(allowed())
            try submit()
            sends += 1
            if sends == 1 { throw LinkFailure.http(429, 90) }
        }
        _ = try await room.command(.schedule, time.fields)
        time.offset = 0
        room.model.tick()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(sends, 1)
        let saved = try XCTUnwrap(RoomArchive(root: room.root, scope: "one").load().pendingNotices?["weekly"])
        XCTAssertFalse(saved.ready(at: .init(wall: time.sunday.addingTimeInterval(3600), elapsed: 5)))
        XCTAssertTrue(saved.ready(at: .init(wall: time.sunday, elapsed: 90)))
        time.offset = 1800
        time.elapsed = start.advanced(by: .seconds(5))
        room.model.retry()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(sends, 1)
        time.offset = 10
        time.elapsed = start.advanced(by: .seconds(89))
        room.model.retry()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(sends, 1)
        time.elapsed = start.advanced(by: .seconds(90))
        room.model.retry()
        try await settle { !room.model.delivery.busy }
        XCTAssertEqual(sends, 2)
        XCTAssertNil(room.model.library.pendingNotices)
    }

    @MainActor
    func testApplicationRefusalKeepsScheduleLimitExpiryAndRevocationWhileConflictsCannotRetry() async throws {
        enum Outcome: CaseIterable { case refused, delayed, expired, revoked, conflicting }
        for outcome in Outcome.allCases {
            let clock = NoticeClock()
            let room = clock.room()
            let peer = LinkTestService()
            defer { room.close(); peer.mux.close() }
            var chatFile: Data?
            let chats = LinkChatStorage(read: { chatFile }, write: { chatFile = $0 })
            chats.load(newPairing: true)
            let client = LinkChatClient(mux: peer.mux, node: "schedule-test")
            var posts: [String] = []
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                if request.path == "/chat/subscribe" {
                    try peer.send(request.stream, status: 200)
                    return
                }
                XCTAssertEqual(request.path, "/chat/stream")
                let fields = try LinkWire.object(request.body)
                posts.append(try XCTUnwrap(fields["session_id"] as? String))
                var response: LinkObject = ["accepted": false]
                if outcome == .conflicting { response["message_id"] = "received" }
                let headers = outcome == .delayed ? [("Retry-After", "90")] : []
                try peer.send(request.stream, status: 200, body: LinkWire.encode(response), headers: headers, end: true)
            }
            room.bus.postDevice = { message, thread, allowed, submit in
                try await chats.postNotice(message, thread: thread, client: client,
                                            authorized: allowed, beforeWrite: submit)
            }
            _ = try await room.command(.schedule, clock.fields)
            let start = clock.elapsed
            let offsets = outcome == .expired ? [0.0, 3601, 30] : [0.0, 29, 30, 60, 89, 90, 120, 179, 180, 600, 0]
            for offset in offsets {
                clock.offset = offset
                clock.elapsed = max(clock.elapsed, start.advanced(by: .seconds(offset)))
                room.model.retry()
                try await settle { !room.model.delivery.busy }
                if offset == 29 { XCTAssertEqual(posts.count, 1) }
                if outcome == .delayed, offset > 0 {
                    XCTAssertEqual(posts.count, offset < 90 ? 1 : (offset < 180 ? 2 : 3))
                }
                if outcome == .revoked && offset == 0 {
                    room.bus.presenceAllowed = false
                    room.model.tick()
                    room.bus.presenceAllowed = true
                }
            }
            XCTAssertEqual(posts.count, outcome == .refused || outcome == .delayed ? 3 : 1)
            XCTAssertEqual(Set(posts).count, 1)
            XCTAssertNil(room.model.library.pendingNotices)
            XCTAssertEqual(try chats.active(), .main)
        }
    }

    @MainActor
    func testRealDevicePostHonorsRetryAfterAndNeverRepeatsUncertainDelivery() async throws {
        for code in [429, 403, 410, 408, 409, 503, 200, 0] {
            let time = NoticeClock()
            let room = time.room()
            let peer = LinkTestService()
            defer { room.close(); peer.mux.close() }
            var chatFile: Data?
            let storage = LinkChatStorage(read: { chatFile }, write: { chatFile = $0 })
            storage.load(newPairing: true)
            let client = LinkChatClient(mux: peer.mux, node: "notice-test")
            var threads = [String]()
            peer.handle = { [weak peer] request in
                guard let peer, request.kind == 2 else { return }
                let fields = try LinkWire.object(request.body)
                let id = try XCTUnwrap(fields["session_id"] as? String)
                if request.path == "/chat/subscribe" {
                    try peer.send(request.stream, status: 200)
                    return
                }
                XCTAssertEqual(request.path, "/chat/stream")
                threads.append(id)
                if code == 0 { peer.mux.close(); return }
                if threads.count == 1 {
                    try peer.send(request.stream, status: code, body: Data("{}".utf8),
                                  headers: [("Retry-After", "90")], end: true)
                    return
                }
                let receipt: LinkObject = ["message_id": "accepted", "session_id": id, "is_thread": true]
                try peer.send(request.stream, status: 200, body: LinkWire.encode(receipt), end: true)
            }
            room.bus.postDevice = { message, thread, permitted, write in
                try await storage.postNotice(message, thread: thread, client: client,
                                             authorized: permitted, beforeWrite: write)
            }
            _ = try await room.command(.schedule, time.fields)
            let start = time.elapsed
            for offset in [0.0, 30, 89, 90, 180, 600, 0, 300] {
                time.offset = offset
                time.elapsed = max(time.elapsed, start.advanced(by: .seconds(offset)))
                room.model.retry()
                try await settle { !room.model.delivery.busy }
                if code == 429 && (offset == 30 || offset == 89) { XCTAssertEqual(threads.count, 1) }
                if [0, 200, 408, 409, 503].contains(code) {
                    XCTAssertNil(room.model.library.pendingNotices)
                }
            }
            XCTAssertEqual(threads.count, [403, 410, 429].contains(code) ? 2 : 1)
            if code == 410 { XCTAssertNotEqual(threads.first, threads.last) }
            else { XCTAssertEqual(threads.first, threads.last) }
            XCTAssertNil(room.model.library.pendingNotices)
            XCTAssertEqual(try storage.active(), .main)
            XCTAssertEqual(room.bus.link.selection, "Main")
        }
    }
}
#endif

#if os(iOS)
extension NoticeDeliveryTests {
    @MainActor func testArchiveWithDamagedDayAndProofSendsOnlyFreshAndProvablyUnsentRows() async throws {
        let clock = NoticeClock()
        let room = clock.room()
        defer { room.close() }
        let thread = UUID()
        let names = ["accepted", "unknown", "badday", "badproof", "allowed", "fresh"]
        for name in names {
            var fields = clock.fields
            fields["name"] = name
            fields["request"] = "Fixture " + name
            _ = try await room.command(.schedule, fields)
        }
        try room.model.commit { library in
            library.deviceChat = thread
            for notice in library.notices where notice.name != "fresh" {
                library.attempted[notice.name] = 20260105
                if ["allowed", "badday", "badproof"].contains(notice.name) {
                    library.setPending(PendingNotice(revision: notice.id, day: 20260105, previous: nil,
                                                     attempts: 2, retryAfter: clock.sunday.addingTimeInterval(30)),
                                       for: notice.name)
                }
            }
        }
        let index = room.root.appendingPathComponent("Library.plist")
        let bytes = try Data(contentsOf: index)
        var envelope = try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
        var library = try XCTUnwrap(envelope["library"] as? [String: Any])
        var days = try XCTUnwrap(library["attempted"] as? [String: Any])
        days["badday"] = "lost"
        var proofs = try XCTUnwrap(library["pendingNotices"] as? [String: Any])
        proofs["badproof"] = ["attempts": -1]
        library["attempted"] = days
        library["pendingNotices"] = proofs
        envelope["library"] = library
        let changed = try PropertyListSerialization.data(fromPropertyList: envelope, format: .binary, options: 0)
        try changed.write(to: index, options: .atomic)

        var sent = [String]()
        let disk = RoomArchive(root: room.root, scope: "one")
        room.bus.postDevice = { text, actual, permitted, submit in
            let name = try XCTUnwrap(names.first { text.hasSuffix("Fixture " + $0) })
            XCTAssertEqual(actual, thread)
            XCTAssertTrue(permitted())
            let saved = try disk.load()
            XCTAssertEqual(saved.attempted[name], 20260105)
            XCTAssertNil(saved.pendingNotices?[name])
            try submit()
            sent.append(name)
            if name == "allowed" { throw LinkFailure.http(429, 30) }
        }

        clock.offset = 0
        room.model.retry()
        try await settle { !room.model.delivery.busy }
        XCTAssertTrue(room.model.available)
        XCTAssertEqual(sent, ["fresh"])
        XCTAssertEqual(room.model.library.pendingNotices?["allowed"]?.attempts, 2)
        XCTAssertNil(room.model.library.pendingNotices?["badproof"])
        XCTAssertNil(room.model.library.pendingNotices?["badday"])
        let start = clock.elapsed
        for offset in [29.0, 30, 60, 0, 3600] {
            clock.offset = offset
            clock.elapsed = max(clock.elapsed, start.advanced(by: .seconds(offset)))
            room.model.retry()
            try await settle { !room.model.delivery.busy }
            XCTAssertEqual(sent, offset == 29 ? ["fresh"] : ["fresh", "allowed"])
        }
        let final = try disk.load()
        XCTAssertNil(final.pendingNotices, "The third attempted send must exhaust the retry budget")
        for name in ["accepted", "unknown", "badproof", "allowed", "fresh"] {
            XCTAssertEqual(final.attempted[name], 20260105)
        }
    }
}
#endif
