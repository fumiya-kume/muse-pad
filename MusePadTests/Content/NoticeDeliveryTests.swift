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
            time.offset = start
            room.model.tick()
            XCTAssertFalse(room.model.delivery.busy)
            XCTAssertEqual(sent, week == 3 ? 1 : 0)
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
