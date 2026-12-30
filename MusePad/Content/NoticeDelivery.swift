#if os(iOS)
import Foundation

/// The saved day blocks a second writer even after relaunch. Only a confirmed
/// unsent request can leave a retry record next to that day.
@MainActor final class NoticeDelivery {
    private final class Attempt {
        let notice: PanelNotice
        let record: PendingNotice
        let thread: UUID
        let owner: String
        let permission: UInt64
        let epoch: UUID
        let deadline: ContinuousClock.Instant
        var checkAfter: ContinuousClock.Instant
        var posting = false
        var calledSender = false
        var submitted = false
        var rejectedTime: PanelNotice.Timing?

        init(_ notice: PanelNotice, record: PendingNotice, thread: UUID, owner: String,
             permission: UInt64, epoch: UUID, start: ContinuousClock.Instant) {
            self.notice = notice
            self.record = record
            self.thread = thread
            self.owner = owner
            self.permission = permission
            self.epoch = epoch
            deadline = start.advanced(by: .seconds(240))
            checkAfter = start
        }

        func matches(_ library: RoomLibrary) -> Bool {
            library.deviceChat == thread && library.attempted[notice.name] == record.day &&
                library.notices.contains(notice)
        }
    }

    var zone: () -> TimeZone = { .autoupdatingCurrent }
    var instant: () -> ContinuousClock.Instant = { ContinuousClock.now }
    private var active: Attempt?
    private var interrupted: Attempt?
    private var task: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var authority: (owner: String, permission: UInt64)?
    var uptime: () -> TimeInterval = { LinkInstant.uptime }
    var busy: Bool { active != nil }

    deinit {
        task?.cancel()
        preparation?.cancel()
    }

    func stop() {
        interrupted = nil
        cancelWriter()
    }

    /// A queued sender will fail its final admission once active is cleared.
    /// Retain proof of non-submission only for this live registration. A new
    /// process, locked archive or changed owner cannot infer it from silence.
    func suspend() {
        if let active, active.posting, !active.submitted { interrupted = active }
        cancelWriter()
    }

    private func cancelWriter() {
        active = nil
        task?.cancel()
        task = nil
        preparation?.cancel()
        preparation = nil
    }

    func cancelIfChanged(in library: RoomLibrary) {
        if let attempt = active, !attempt.matches(library) { stop() }
        if let interrupted, !interrupted.matches(library) { self.interrupted = nil }
    }

    /// The old writer is never resumed. Record a delayed, separately
    /// authorized retry after returning to readable foreground storage.
    private func recoverInterruption(in room: MuseContent, bus: RoomBus) throws {
        guard let old = interrupted else { return }
        let record = old.record
        let count = record.attempts + (old.calledSender ? 1 : 0)
        guard !old.submitted, count < 3, old.epoch == room.epoch, old.owner == room.owner,
              old.permission == bus.chatPermissionRevision, old.matches(room.library),
              room.library.pendingNotices?[old.notice.name] == nil,
              old.rejectedTime != .expired,
              old.notice.timing(for: record.day, at: room.now(), zone: zone()) != .expired else {
            interrupted = nil
            return
        }
        let next = PendingNotice(revision: record.revision, day: record.day, previous: record.previous,
                                 attempts: count, retryAfter: room.now().addingTimeInterval(30),
                                 serviceDelay: LinkCooldown(start: uptime(), duration: 30))
        try room.commit { $0.setPending(next, for: old.notice.name) }
        interrupted = nil
    }

    func tick(_ room: MuseContent) {
        guard let bus = room.bus, room.available, let owner = room.owner,
              owner == bus.link.verifiedMediaOwner, bus.postDevice != nil else { stop(); return }
        let changed = authority?.owner == owner && authority?.permission != bus.chatPermissionRevision
        if changed || !bus.chatAllowed {
            stop()
            // An off/on cycle cannot restore an earlier queued send.
            do {
                try room.commit { library in
                    for (name, _) in library.pendingNotices ?? [:] { library.closePending(for: name) }
                }
            } catch { return }
        }
        authority = (owner, bus.chatPermissionRevision)
        guard bus.chatAllowed else { return }
        do { try recoverInterruption(in: room, bus: bus) } catch { return }
        if let attempt = active {
            guard current(attempt, in: room) else { stop(); return }
            if eligible(attempt, in: room) {
                advance(attempt, in: room, bus: bus)
                return
            }
            retire(attempt, in: room, retry: !attempt.submitted)
        }
        let time = room.now()
        let local = zone()
        for notice in room.library.notices.sorted(by: { $0.name < $1.name }) {
            if let retry = room.library.pendingNotices?[notice.name],
               notice.timing(for: retry.day, at: time, zone: local) == .expired {
                do { try room.commit { $0.closePending(for: notice.name) } } catch { return }
            }
            guard let event = notice.due(at: time, after: nil, zone: local) else { continue }
            let last = room.library.attempted[notice.name]
            let record: PendingNotice
            if let retry = room.library.pendingNotices?[notice.name], retry.day == event.day,
               retry.matches(notice, after: last) {
                // A civil clock correction may move the display window,
                // but must not change a live server's Retry-After interval.
                let clock = LinkInstant(wall: time, elapsed: uptime())
                record = retry.restored(at: clock)
                if record != retry {
                    do { try room.commit { $0.setPending(record, for: notice.name) } } catch { return }
                }
                guard record.ready(at: clock) else { continue }
            } else {
                guard event.day > (last ?? 0) else { continue }
                record = PendingNotice(revision: notice.id, day: event.day, previous: last,
                                       attempts: 0, retryAfter: event.trigger)
            }
            let thread = room.library.deviceChat ?? UUID()
            let attempt = Attempt(notice, record: record, thread: thread, owner: owner,
                                  permission: bus.chatPermissionRevision, epoch: room.epoch, start: instant())
            do {
                try room.commit {
                    $0.attempted[notice.name] = event.day
                    $0.deviceChat = thread
                    $0.setPending(connected(bus) ? nil : record, for: notice.name)
                }
            } catch { return }
            active = attempt
            advance(attempt, in: room, bus: bus)
            return
        }
    }

    private func current(_ attempt: Attempt, in room: MuseContent) -> Bool {
        guard let bus = room.bus else { return false }
        return active === attempt && room.epoch == attempt.epoch && room.available &&
            room.owner == attempt.owner && bus.link.verifiedMediaOwner == attempt.owner &&
            bus.chatAllowed && bus.chatPermissionRevision == attempt.permission &&
            attempt.matches(room.library)
    }

    private func timing(_ attempt: Attempt, in room: MuseContent) -> PanelNotice.Timing {
        if let rejected = attempt.rejectedTime { return rejected }
        let result = attempt.notice.timing(for: attempt.record.day, at: room.now(), zone: zone())
        if result != .eligible { attempt.rejectedTime = result }
        return result
    }

    private func connected(_ bus: RoomBus) -> Bool {
        bus.link.status == .ready && !bus.link.suspended
    }

    private func eligible(_ attempt: Attempt, in room: MuseContent) -> Bool {
        current(attempt, in: room) && (attempt.submitted || instant() < attempt.deadline) &&
            timing(attempt, in: room) == .eligible
    }

    private func advance(_ attempt: Attempt, in room: MuseContent, bus: RoomBus) {
        guard !attempt.posting, current(attempt, in: room) else { return }
        if connected(bus) {
            if room.library.pendingNotices?[attempt.notice.name] != nil {
                // Clear retry permission before a sender is handed the message.
                // This save must succeed even for the first send after a wait.
                do { try room.commit { $0.setPending(nil, for: attempt.notice.name) } }
                catch { stop(); return }
            }
            task?.cancel()
            preparation?.cancel()
            preparation = nil
            attempt.posting = true
            task = Task { [weak self, weak room] in
                guard let self, let room, !Task.isCancelled, self.active === attempt else { return }
                await self.post(attempt, in: room)
            }
        } else {
            if instant() >= attempt.checkAfter, preparation == nil {
                attempt.checkAfter = instant().advanced(by: .seconds(15))
                if let check = bus.prepareNotice {
                    let allowed: @MainActor () -> Bool = { [weak self, weak room, weak bus] in
                        guard let self, let room, let bus else { return false }
                        return !attempt.posting && self.eligible(attempt, in: room) &&
                            (bus.link.waitingForService || bus.link.suspended)
                    }
                    preparation = Task { [weak self] in
                        if !Task.isCancelled, allowed() { await check(attempt.owner, allowed) }
                        guard let self, !Task.isCancelled, self.active === attempt else { return }
                        self.preparation = nil
                    }
                } else if bus.link.status == .serviceUnavailable {
                    bus.reconnect()
                }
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
            guard let self, let room, let bus = room.bus else { return false }
            return self.eligible(attempt, in: room) && self.connected(bus)
        }
        var retiredThread = false
        var retry = false
        var retryDelay: TimeInterval?
        if permitted(), let post = room.bus?.postDevice {
            attempt.calledSender = true
            do {
                try await post(attempt.notice.instruction, attempt.thread, permitted) {
                    guard !attempt.submitted, permitted() else { throw LinkFailure.refused }
                    attempt.submitted = true
                }
            } catch let refusal as LinkDevicePost.Declined {
                retry = true
                retryDelay = refusal.retryAfter
            } catch LinkFailure.http(let status, let delay) {
                // A missing dedicated session or an explicit rejection proves
                // the message was not accepted. A server error does not.
                retiredThread = status == 404 || status == 410
                retry = !attempt.submitted || LinkDevicePost.wasRejected(status)
                if let delay, delay.isFinite { retryDelay = min(3600, max(30, delay)) }
            } catch LinkFailure.uncertain {
                attempt.submitted = true
            } catch LinkFailure.retryAfter(let delay) {
                retry = !attempt.submitted
                if delay.isFinite { retryDelay = min(3600, max(30, delay)) }
            } catch {
                retry = !attempt.submitted
            }
        } else {
            retry = true
            attempt.posting = false
        }
        guard !Task.isCancelled, active === attempt else { return }
        guard current(attempt, in: room) else { stop(); return }
        task = nil
        retire(attempt, in: room, retry: retry, delay: retryDelay, clearThread: retiredThread)
        tick(room)
    }

    private func retire(_ attempt: Attempt, in room: MuseContent, retry: Bool,
                        delay: TimeInterval? = nil, clearThread: Bool = false) {
        let record = attempt.record
        let state = timing(attempt, in: room)
        let count = record.attempts + (attempt.calledSender ? 1 : 0)
        let again = retry && state != .expired && count < 3
        let undo = again && !attempt.submitted && state == .early
        let worker = task
        task = nil
        stop()
        defer { worker?.cancel() }
        let interval = delay ?? (undo ? 0 : 30)
        let pending = PendingNotice(revision: record.revision, day: record.day, previous: record.previous,
                                    attempts: count, retryAfter: room.now().addingTimeInterval(interval),
                                    serviceDelay: interval > 0 ? LinkCooldown(start: uptime(), duration: interval) : nil)
        do {
            try room.commit {
                if undo { $0.attempted[attempt.notice.name] = record.previous }
                if clearThread { $0.deviceChat = nil }
                $0.setPending(again ? pending : nil, for: attempt.notice.name)
            }
        } catch {
            // Without a durable replacement, the existing record remains authoritative.
        }
    }
}
#endif
