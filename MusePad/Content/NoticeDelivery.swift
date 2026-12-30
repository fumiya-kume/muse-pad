#if os(iOS)
import CryptoKit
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
        let writerPermission: UInt64
        let generation: UUID?
        let epoch: UUID
        let deadline: ContinuousClock.Instant
        var checkAfter: ContinuousClock.Instant
        var posting = false
        var calledSender = false
        var submitted = false
        var rejectedTime: PanelNotice.Timing?

        init(_ notice: PanelNotice, record: PendingNotice, thread: UUID, owner: String,
             permission: UInt64, writerPermission: UInt64, generation: UUID?, epoch: UUID,
             start: ContinuousClock.Instant) {
            self.notice = notice
            self.record = record
            self.thread = thread
            self.owner = owner
            self.permission = permission
            self.writerPermission = writerPermission
            self.generation = generation
            self.epoch = epoch
            deadline = start.advanced(by: .seconds(240))
            checkAfter = start
        }

        func matches(_ library: RoomLibrary) -> Bool {
            library.deviceChat == thread && library.deviceChatGeneration == generation &&
                library.attempted[notice.name] == record.day &&
                library.notices.contains(notice)
        }
    }

    /// A known rejection or preflight failure may coincide with temporary
    /// loss of writable storage. Keep only one decision for this live owner.
    private struct Retirement {
        let attempt: Attempt
        let pending: PendingNotice?
        let undoDay: Bool
        let clearThread: Bool

        func matches(_ library: RoomLibrary) -> Bool {
            attempt.matches(library) && library.pendingNotices?[attempt.notice.name] == nil
        }

        func apply(to library: inout RoomLibrary) {
            let name = attempt.notice.name
            if undoDay { library.attempted[name] = attempt.record.previous }
            if clearThread { library.deviceChat = nil }
            library.setPending(pending, for: name)
        }
    }

    var zone: () -> TimeZone = { .autoupdatingCurrent }
    var instant: () -> ContinuousClock.Instant = { ContinuousClock.now }
    private var active: Attempt?
    private var interrupted: Attempt?
    private var unsaved: Retirement?
    private var expired = [String: PendingNotice]()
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
        unsaved = nil
        expired.removeAll()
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
        if let unsaved, !unsaved.matches(library) { self.unsaved = nil }
    }

    private struct ReplacedArchive: Error {}

    /// A previous writer can finish after the protected room was replaced.
    /// Never use load() here: an owner mismatch in load() replaces the room.
    private func verifyArchive(in room: MuseContent, beforeSave: Bool = false) throws {
        guard let archive = room.archive,
              try archive.matchesPublished(room.library, applyingStops: { panel, host in
                  beforeSave && room.widgetStopsPending && room.stopPending(panel, host: host)
              }) else {
            interrupted = nil
            unsaved = nil
            throw ReplacedArchive()
        }
    }

    /// Every reservation, expiry, cancellation and retirement uses this
    /// same comparison, including a no-op retirement before the next item.
    private func save(in room: MuseContent, _ edit: (inout RoomLibrary) -> Void) throws {
        // A prior widget refusal may join this publication. The transport
        // still requires strict on-disk equality at the final handoff.
        try verifyArchive(in: room, beforeSave: true)
        try room.commit(edit)
    }

    /// These opaque, registration-scoped marks are strictly negative.
    /// Losing the process loses any unsaved evidence that could allow a retry.
    private func dayStop(_ record: PendingNotice, owner: String) -> Data {
        let key = "day/" + record.revision.uuidString + "/" + String(record.day) + "/" + owner
        return Data(SHA256.hash(data: Data(key.utf8)))
    }

    private func threadStop(_ id: UUID, generation: UUID?, owner: String) -> Data {
        let key = "thread/" + id.uuidString + "/" + (generation?.uuidString ?? "") + "/" + owner
        return Data(SHA256.hash(data: Data(key.utf8)))
    }

    private func closePending(_ rows: [String: PendingNotice], in room: MuseContent) throws {
        do {
            try save(in: room) { library in
                for name in rows.keys where library.pendingNotices?[name] == rows[name] {
                    library.closePending(for: name)
                }
            }
        } catch is ReplacedArchive {
            throw ReplacedArchive()
        } catch {
            if let owner = room.owner, let archive = room.archive {
                try? archive.addNoticeStops(Set(rows.values.map { dayStop($0, owner: owner) }))
            }
            throw error
        }
    }

    /// Apply the stop to the exact same item, then remove the auxiliary
    /// record only after the authoritative room is safely published.
    private func recoverStops(in room: MuseContent, owner: String) throws {
        guard let archive = room.archive else { throw ReplacedArchive() }
        let stops = try archive.loadNoticeStops()
        guard !stops.isEmpty else { return }
        let rejected = room.library.deviceChat.map {
            stops.contains(threadStop($0, generation: room.library.deviceChatGeneration, owner: owner))
        } ?? false
        if let active, rejected || stops.contains(dayStop(active.record, owner: owner)) { cancelWriter() }
        try save(in: room) { library in
            for (name, record) in library.pendingNotices ?? [:] where stops.contains(dayStop(record, owner: owner)) {
                library.closePending(for: name)
            }
            if rejected { library.deviceChat = nil }
        }
        try archive.clearNoticeStops(stops)
    }

    /// The old writer is never resumed. Record a delayed, separately
    /// authorized retry after returning to readable foreground storage.
    private func recoverInterruption(in room: MuseContent, bus: RoomBus) throws {
        guard let old = interrupted else { return }
        let record = old.record
        let count = record.attempts + (old.calledSender ? 1 : 0)
        guard !old.submitted, count < 3, old.epoch == room.epoch, old.owner == room.owner,
              old.permission == bus.noticePermissionRevision, record.noticePolicyID == bus.noticePolicyID,
              old.matches(room.library),
              room.library.pendingNotices?[old.notice.name] == nil,
              old.rejectedTime != .expired,
              old.notice.timing(for: record.day, at: room.now(), zone: zone()) != .expired else {
            interrupted = nil
            return
        }
        let next = PendingNotice(revision: record.revision, day: record.day, previous: record.previous,
                                 attempts: count, retryAfter: room.now().addingTimeInterval(30),
                                 serviceDelay: LinkCooldown(start: uptime(), duration: 30),
                                 noticePolicyID: record.noticePolicyID)
        try save(in: room) { $0.setPending(next, for: old.notice.name) }
        interrupted = nil
    }

    /// Never send straight from memory. First restore the exact authorized
    /// retry and its original delay in the same protected room and day.
    private func recoverFailedSave(in room: MuseContent, bus: RoomBus) throws {
        guard let result = unsaved else { return }
        let old = result.attempt
        guard old.epoch == room.epoch, old.owner == room.owner,
              old.permission == bus.noticePermissionRevision, old.record.noticePolicyID == bus.noticePolicyID,
              result.matches(room.library) else {
            unsaved = nil
            return
        }
        try save(in: room) { result.apply(to: &$0) }
        unsaved = nil
    }

    /// The clock still advances while phone policy or chat storage is
    /// unavailable. A later rewind must not reopen an observed expiry.
    private func closeExpired(in room: MuseContent, bus: RoomBus) throws {
        let now = room.now()
        let local = zone()
        func elapsed(_ attempt: Attempt) -> Bool {
            attempt.rejectedTime == .expired ||
                attempt.notice.timing(for: attempt.record.day, at: now, zone: local) == .expired
        }
        if let active, elapsed(active) { active.rejectedTime = .expired }
        if let interrupted, elapsed(interrupted) { self.interrupted = nil }
        if let old = unsaved, elapsed(old.attempt) {
            // A terminal refusal also invalidates the thread for later
            // days. That local correction cannot authorize another post.
            unsaved = old.clearThread
                ? Retirement(attempt: old.attempt, pending: nil, undoDay: false, clearThread: true) : nil
        }
        guard let pending = room.library.pendingNotices else { expired.removeAll(); return }
        expired = expired.filter { pending[$0.key] == $0.value }
        for notice in room.library.notices {
            if let record = pending[notice.name],
               notice.timing(for: record.day, at: now, zone: local) == .expired ||
                (!bus.noticePermissionPending && record.noticePolicyID != bus.noticePolicyID) {
                expired[notice.name] = record
            }
        }
        guard !expired.isEmpty else { return }
        if let active, expired[active.notice.name] == active.record { cancelWriter() }
        try closePending(expired, in: room)
        expired.removeAll()
    }

    func tick(_ room: MuseContent) {
        guard let bus = room.bus, room.available, let owner = room.owner,
              owner == bus.link.verifiedMediaOwner, bus.postDevice != nil else { stop(); return }
        // Establish the owner's revision even while the companion's policy
        // is being restored. A real off/on cycle between pulses still counts.
        if authority?.owner != owner { authority = (owner, bus.noticePermissionRevision) }
        let changed = authority?.permission != bus.noticePermissionRevision
        if changed || (!bus.noticePermissionPending && !bus.chatAllowed) {
            stop()
            // An off/on cycle cannot restore an earlier queued send.
            if let pending = room.library.pendingNotices {
                do { try closePending(pending, in: room) } catch { return }
            }
        }
        authority = (owner, bus.noticePermissionRevision)
        // A queued writer cannot survive a temporary gate closure or repair.
        // A post already handed off can still return a definite refusal
        // while the chat file alone is inaccessible. Wait for that receipt.
        if let active, !writerAllowed(active, bus: bus) {
            if active.submitted, sameReservation(active, in: room, bus: bus),
               phoneAllows(active, bus: bus) {
                try? closeExpired(in: room, bus: bus)
                return
            }
            suspend()
        }
        do {
            try closeExpired(in: room, bus: bus)
            guard !bus.noticePermissionPending, bus.chatAllowed else { return }
            // The schedule file can still record a definite preflight
            // failure while the independent chat file is unavailable.
            try recoverInterruption(in: room, bus: bus)
            guard bus.link.chatStorage == .ready,
                  room.library.deviceChatGeneration == nil || bus.link.deviceChatGeneration != nil else { return }
            try recoverFailedSave(in: room, bus: bus)
            try recoverStops(in: room, owner: owner)
        } catch { return }
        let generation = bus.link.deviceChatGeneration
        if let attempt = active {
            guard current(attempt, in: room) else { stop(); return }
            if eligible(attempt, in: room) {
                advance(attempt, in: room, bus: bus)
                return
            }
            guard retire(attempt, in: room, retry: !attempt.submitted) else { return }
        }
        let time = room.now()
        let local = zone()
        for notice in room.library.notices.sorted(by: { $0.name < $1.name }) {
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
                    do { try save(in: room) { $0.setPending(record, for: notice.name) } } catch { return }
                }
                guard record.ready(at: clock) else { continue }
            } else {
                guard event.day > room.library.reservedThrough(notice.name) else { continue }
                record = PendingNotice(revision: notice.id, day: event.day, previous: last,
                                       attempts: 0, retryAfter: event.trigger, noticePolicyID: bus.noticePolicyID)
            }
            let thread = room.library.deviceChatGeneration == generation ? (room.library.deviceChat ?? UUID()) : UUID()
            let attempt = Attempt(notice, record: record, thread: thread, owner: owner,
                                  permission: bus.noticePermissionRevision, writerPermission: bus.chatPermissionRevision,
                                  generation: generation, epoch: room.epoch, start: instant())
            do {
                try save(in: room) {
                    $0.attempted[notice.name] = event.day
                    $0.deviceChat = thread
                    $0.deviceChatGeneration = generation
                    $0.setPending(connected(bus) ? nil : record, for: notice.name)
                }
            } catch { return }
            active = attempt
            advance(attempt, in: room, bus: bus)
            return
        }
    }

    private func sameReservation(_ attempt: Attempt, in room: MuseContent, bus: RoomBus) -> Bool {
        active === attempt && room.epoch == attempt.epoch && room.available &&
            room.owner == attempt.owner && bus.link.verifiedMediaOwner == attempt.owner &&
            bus.noticePermissionRevision == attempt.permission && attempt.matches(room.library)
    }

    private func phoneAllows(_ attempt: Attempt, bus: RoomBus) -> Bool {
        !bus.noticePermissionPending && bus.chatAllowed && bus.chatPermissionRevision == attempt.writerPermission &&
            bus.noticePolicyID == attempt.record.noticePolicyID
    }

    private func writerAllowed(_ attempt: Attempt, bus: RoomBus) -> Bool {
        phoneAllows(attempt, bus: bus) && bus.link.chatStorage == .ready &&
            bus.link.deviceChatGeneration == attempt.generation
    }

    private func current(_ attempt: Attempt, in room: MuseContent) -> Bool {
        guard let bus = room.bus else { return false }
        return sameReservation(attempt, in: room, bus: bus) && writerAllowed(attempt, bus: bus)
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
                do { try save(in: room) { $0.setPending(nil, for: attempt.notice.name) } }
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
                    // The chat file and the queue can still refuse this
                    // reservation before the first byte leaves the device.
                    try LinkMultiplexer.Admission.atHandoff { [weak self, weak room] revalidate in
                        guard let self, let room, !attempt.submitted, permitted() else { throw LinkFailure.refused }
                        try self.verifyArchive(in: room)
                        guard let archive = room.archive else { throw ReplacedArchive() }
                        let stops = try archive.loadNoticeStops()
                        if !stops.isEmpty {
                            let day = self.dayStop(attempt.record, owner: attempt.owner)
                            let thread = self.threadStop(attempt.thread, generation: attempt.generation, owner: attempt.owner)
                            guard !stops.contains(day), !stops.contains(thread) else { throw ReplacedArchive() }
                        }
                        guard permitted(), revalidate() else { throw LinkFailure.refused }
                        attempt.submitted = true
                    }
                }
            } catch is ReplacedArchive {
                if active === attempt { stop() }
                return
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
        }
        guard !Task.isCancelled, active === attempt else { return }
        task = nil
        guard let bus = room.bus, sameReservation(attempt, in: room, bus: bus) else { stop(); return }
        guard phoneAllows(attempt, bus: bus) else {
            suspend()
            tick(room)
            return
        }
        // Recording a refusal needs the original schedule and permission.
        // Only a new writer needs a verified chat file as well.
        if retire(attempt, in: room, retry: retry, delay: retryDelay, clearThread: retiredThread) {
            tick(room)
        }
    }

    private func retire(_ attempt: Attempt, in room: MuseContent, retry: Bool,
                        delay: TimeInterval? = nil, clearThread: Bool = false) -> Bool {
        let record = attempt.record
        let state = timing(attempt, in: room)
        let count = record.attempts + (attempt.calledSender ? 1 : 0)
        let again = retry && state != .expired && count < 3
        let undo = again && !attempt.submitted && state == .early
        let worker = task
        task = nil
        cancelWriter()
        defer { worker?.cancel() }
        let interval = delay ?? (undo ? 0 : 30)
        let pending = PendingNotice(revision: record.revision, day: record.day, previous: record.previous,
                                    attempts: count, retryAfter: room.now().addingTimeInterval(interval),
                                    serviceDelay: interval > 0 ? LinkCooldown(start: uptime(), duration: interval) : nil,
                                    noticePolicyID: record.noticePolicyID)
        let result = Retirement(attempt: attempt, pending: again ? pending : nil,
                                undoDay: undo, clearThread: clearThread)
        do {
            try save(in: room) { result.apply(to: &$0) }
            return true
        } catch is ReplacedArchive {
            return false
        } catch {
            // The existing day remains closed. Never infer from a lost
            // response that the service did not receive this post.
            if (again || clearThread), result.matches(room.library) {
                unsaved = result
                if clearThread, let archive = room.archive {
                    let stop = threadStop(attempt.thread, generation: attempt.generation, owner: attempt.owner)
                    try? archive.addNoticeStops([stop])
                }
            }
            return false
        }
    }
}
#endif
