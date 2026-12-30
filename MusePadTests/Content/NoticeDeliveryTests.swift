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
