import Foundation

/// First attempts belong to their original media sessions. Retries can share
/// the current control link, but never another pairing or VM. Only the first
/// attempts hold a new explicit admission, with one absolute local deadline.
@MainActor final class LinkEndOperations {
    typealias Sleep = @MainActor (ContinuousClock.Instant) async throws -> Void
    private struct Retry {
        let notice: LinkEndNotice
        let rejection: LinkRejection
        let work: Task<Void, Never>
    }

    private var scope: String?
    private var initial = [UUID: LinkEndNotice]()
    private var retries = [UUID: Retry]()
    private var waiters = [UUID: CheckedContinuation<Void, Never>]()
    private var holdUntil: ContinuousClock.Instant?
    private let now: () -> Date
    private let instant: () -> ContinuousClock.Instant
    private let sleep: Sleep
    private(set) var queue = LinkEndQueue()
    var onChange: () -> Void = {}
    var closing: Bool { !initial.isEmpty }
    var paused: Bool { queue.paused }
    var retryCount: Int { retries.count }

    init(now: @escaping () -> Date = Date.init,
         instant: @escaping () -> ContinuousClock.Instant = { ContinuousClock().now },
         sleep: @escaping Sleep = { try await Task.sleep(until: $0, clock: .continuous) }) {
        self.now = now
        self.instant = instant
        self.sleep = sleep
    }

    func load(_ newScope: String, restorePause: Bool) {
        guard scope != newScope else { return }
        reset()
        scope = newScope
        if restorePause { queue.restorePause() }
        onChange()
    }

    func reset() {
        scope = nil
        initial.removeAll()
        holdUntil = nil
        for retry in retries.values { retry.work.cancel() }
        retries.removeAll()
        queue = LinkEndQueue()
        releaseAll()
    }

    func restorePause() { queue.restorePause() }

    func expireStorageHold() {
        queue.expireStorageHold()
        onChange()
    }

    func explicitResume() {
        guard !closing else { return }
        queue.explicitResume()
        onChange()
    }

    func begin(_ notice: LinkEndNotice) -> Bool {
        guard notice.scope == scope, notice.retries == 0, initial[notice.token] == nil,
              !initial.values.contains(where: { $0.id == notice.id }),
              !queue.pending.contains(where: { $0.id == notice.id }) else { return false }
        initial[notice.token] = notice
        holdUntil = instant().advanced(by: .seconds(8))
        onChange()
        return true
    }

    func inProgress(_ notice: LinkEndNotice) -> Bool {
        notice.scope == scope && initial[notice.token] == notice
    }

    func finish(_ notice: LinkEndNotice, reply: LinkReply?, rejection: LinkRejection? = nil) {
        guard inProgress(notice) else { return }
        initial.removeValue(forKey: notice.token)
        if !closing {
            holdUntil = nil
            releaseAll()
        }
        record(notice, reply: reply, rejection: rejection)
    }

    /// Keep a rejection separate from the complete response. A known 4xx
    /// terminates retries even when the reply parser lost its buffered bytes.
    private func record(_ notice: LinkEndNotice, reply: LinkReply?, rejection: LinkRejection?) {
        if let status = rejection?.status {
            queue.failed(notice, status: status)
        } else if let reply, LinkEndNotice.confirmed(reply) {
            queue.confirmed(notice)
        } else {
            queue.failed(notice, status: reply?.status)
        }
        expire()
        onChange()
    }

    func expire() {
        let before = queue.pending.count
        queue.expire(at: now())
        let stale = retries.filter { !queue.pending.contains($0.value.notice) }
        for (id, attempt) in stale {
            retries[id] = nil
            attempt.work.cancel()
        }
        if before != queue.pending.count { onChange() }
    }

    private func releaseAll() {
        let suspended = Array(waiters.values)
        waiters.removeAll()
        for continuation in suspended { continuation.resume() }
    }

    private func release(_ key: UUID) { waiters.removeValue(forKey: key)?.resume() }

    private func waitForEnd() async throws {
        try Task.checkCancellation()
        guard closing, let end = holdUntil, instant() < end else { return }
        let key = UUID()
        // Waiting on the network tasks directly would tie cancellation and
        // the eight-second limit to the remote response times.
        var timer: Task<Void, Never>?
        defer { timer?.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (suspended: CheckedContinuation<Void, Never>) in
                guard closing, !Task.isCancelled else { suspended.resume(); return }
                waiters[key] = suspended
                timer = Task { @MainActor [weak self, sleep] in
                    do { try await sleep(end) } catch { return }
                    self?.release(key)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.release(key) }
        }
        try Task.checkCancellation()
    }

    func prepare(_ mux: LinkMultiplexer, scope expected: String,
                 authorized: @escaping () -> Bool) async throws {
        try Task.checkCancellation()
        guard expected == scope, !mux.closed, authorized() else { throw LinkFailure.closed }
        let existing = Set(queue.pending.map(\.id))
        retry(mux, scope: expected, authorized: authorized)
        try await waitForEnd()
        guard expected == scope, !mux.closed, authorized() else { throw LinkFailure.closed }
        // Include a failed first attempt that finished while we were waiting.
        // Do not immediately repeat any retry already issued for this start.
        retry(mux, scope: expected, skipping: existing, authorized: authorized)
        if !retries.isEmpty { await Task.yield() }
        try Task.checkCancellation()
        guard expected == scope, !mux.closed, authorized() else { throw LinkFailure.closed }
    }

    func disconnectRetries() {
        let old = Array(retries.values)
        retries.removeAll()
        for attempt in old {
            attempt.work.cancel()
            queue.failed(attempt.notice, status: attempt.rejection.status)
        }
        if !old.isEmpty { onChange() }
    }

    func retry(_ mux: LinkMultiplexer, scope expected: String, skipping: Set<String> = [],
               authorized: @escaping () -> Bool) {
        guard expected == scope, !mux.closed, authorized() else { return }
        expire()
        var seen = skipping.union(retries.values.map { $0.notice.id })
        while let item = queue.next(scope: expected, now: now(), skipping: seen) {
            seen.insert(item.id)
            let id = UUID()
            let permitted = { [weak self] in
                guard let self else { return false }
                return self.scope == expected && self.retries[id]?.notice == item &&
                    self.queue.pending.contains(item) && self.now().timeIntervalSince(item.end) < 600 &&
                    authorized()
            }
            let rejection = LinkRejection()
            let task = Task { @MainActor [weak self] in
                let reply = try? await mux.request(item.request, timeout: 9, cap: 65_536,
                                                   rejection: rejection, authorized: permitted)
                guard let self, !Task.isCancelled, self.retries[id]?.notice == item else { return }
                let valid = permitted()
                self.retries.removeValue(forKey: id)
                self.record(item, reply: valid ? reply : nil, rejection: rejection)
            }
            retries[id] = Retry(notice: item, rejection: rejection, work: task)
        }
    }
}
