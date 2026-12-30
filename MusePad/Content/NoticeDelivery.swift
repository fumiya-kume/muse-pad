#if os(iOS)
import Foundation

/// One owner has one dedicated conversation. A reservation is durable before
/// waking the service. Only a clock correction observed before the first
/// possible write can make a reserved display day eligible again.
@MainActor final class NoticeDelivery {
    private final class Attempt {
        let notice: PanelNotice
        let day: Int
        let previous: Int?
        let thread: UUID
        let owner: String
        let epoch: UUID
        let deadline: ContinuousClock.Instant
        var woke = false
        var posting = false
        var submitted = false
        var rejectedTime: PanelNotice.Timing?

        init(_ notice: PanelNotice, day: Int, previous: Int?, thread: UUID, owner: String,
             epoch: UUID, deadline: ContinuousClock.Instant) {
            self.notice = notice
            self.day = day
            self.previous = previous
            self.thread = thread
            self.owner = owner
            self.epoch = epoch
            self.deadline = deadline
        }

        func matches(_ library: RoomLibrary) -> Bool {
            library.deviceChat == thread && library.attempted[notice.name] == day &&
                library.notices.contains(notice)
        }
    }

    var zone: () -> TimeZone = { .autoupdatingCurrent }
    var instant: () -> ContinuousClock.Instant = { ContinuousClock.now }
    private var active: Attempt?
    private var task: Task<Void, Never>?
    var busy: Bool { active != nil }

    deinit { task?.cancel() }

    func stop() {
        active = nil
        task?.cancel()
        task = nil
    }

    func cancelIfChanged(in library: RoomLibrary) {
        if let attempt = active, !attempt.matches(library) { stop() }
    }

    func tick(_ room: MuseContent) {
        guard let bus = room.bus, room.available, let owner = room.owner,
              owner == bus.link.owner, bus.postDevice != nil else { stop(); return }
        if let attempt = active {
            guard current(attempt, in: room) else { stop(); return }
            if timing(attempt, in: room) == .eligible {
                advance(attempt, in: room, bus: bus)
                return
            }
            retire(attempt, in: room)
        }
        let time = room.now()
        let local = zone()
        for notice in room.library.notices.sorted(by: { $0.name < $1.name }) {
            var next = room.library
            guard next.claim(notice, at: time, zone: local), let day = next.attempted[notice.name] else { continue }
            let thread = room.library.deviceChat ?? UUID()
            let attempt = Attempt(notice, day: day, previous: room.library.attempted[notice.name],
                                  thread: thread, owner: owner, epoch: room.epoch,
                                  deadline: instant().advanced(by: .seconds(240)))
            do {
                try room.commit {
                    $0.attempted = next.attempted
                    $0.deviceChat = thread
                }
            } catch { return }
            active = attempt
            advance(attempt, in: room, bus: bus)
            return
        }
    }

    private func current(_ attempt: Attempt, in room: MuseContent) -> Bool {
        active === attempt && room.epoch == attempt.epoch && room.available &&
            room.owner == attempt.owner && attempt.matches(room.library)
    }

    private func timing(_ attempt: Attempt, in room: MuseContent) -> PanelNotice.Timing {
        if !attempt.submitted && instant() >= attempt.deadline { return .expired }
        if let rejected = attempt.rejectedTime { return rejected }
        let result = attempt.notice.timing(for: attempt.day, at: room.now(), zone: zone())
        if result != .eligible { attempt.rejectedTime = result }
        return result
    }

    private func allowed(_ attempt: Attempt, in room: MuseContent) -> Bool {
        current(attempt, in: room) && timing(attempt, in: room) == .eligible &&
            room.bus?.link.status == .ready
    }

    private func advance(_ attempt: Attempt, in room: MuseContent, bus: RoomBus) {
        guard !attempt.posting else { return }
        if bus.link.status == .ready {
            task?.cancel()
            attempt.posting = true
            task = Task { [weak self, weak room] in
                guard let self, let room, !Task.isCancelled, self.active === attempt else { return }
                await self.post(attempt, in: room)
            }
        } else {
            if !attempt.woke && bus.link.status == .serviceUnavailable {
                attempt.woke = true
                bus.reconnect()
            }
            guard task == nil, active === attempt else { return }
            task = Task { [weak self, weak room] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, let room, !Task.isCancelled, self.active === attempt else { return }
                self.task = nil
                self.tick(room)
            }
        }
    }

    private func post(_ attempt: Attempt, in room: MuseContent) async {
        let permitted: @MainActor () -> Bool = { [weak self, weak room] in
            guard let self, let room else { return false }
            return self.allowed(attempt, in: room)
        }
        var retiredThread = false
        if permitted(), let post = room.bus?.postDevice {
            do {
                try await post(attempt.notice.instruction, attempt.thread, permitted) {
                    // Link runs this on the first write, after any subscription
                    // or queue delay. The day is already on disk. Neither a
                    // rollback nor an ambiguous response can now release it.
                    guard !attempt.submitted, permitted() else { throw LinkFailure.refused }
                    attempt.submitted = true
                }
            } catch LinkFailure.http(let status, _) where status == 404 || status == 410 {
                retiredThread = true
            } catch LinkFailure.uncertain {
                // Keep the day consumed even if the transport could not say
                // whether a write completed.
                attempt.submitted = true
            } catch {
                // A failed connection is not a reason for an automatic resend.
            }
        }
        guard !Task.isCancelled, current(attempt, in: room) else { return }
        task = nil
        retire(attempt, in: room, clearThread: retiredThread)
        tick(room)
    }

    private func retire(_ attempt: Attempt, in room: MuseContent, clearThread: Bool = false) {
        let undo = !attempt.submitted && timing(attempt, in: room) == .early
        // Invalidate the write immediately. Delay cancellation until after
        // saving, in case the time change was observed on the posting task.
        let worker = task
        active = nil
        task = nil
        defer { worker?.cancel() }
        guard undo || clearThread else { return }
        do {
            try room.commit {
                if undo { $0.attempted[attempt.notice.name] = attempt.previous }
                if clearThread { $0.deviceChat = nil }
            }
        } catch {
            // Preserve the durable reservation if its replacement cannot be saved.
            return
        }
    }
}
#endif
