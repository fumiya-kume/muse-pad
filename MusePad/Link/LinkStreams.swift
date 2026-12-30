import Foundation

/// Records a terminal HTTP refusal as soon as the authenticated reply arrives.
/// It survives loss of the response body. It cannot establish success.
@MainActor final class LinkRejection {
    fileprivate(set) var status: Int?
    // Keep throttling independent of the 4xx-only stop rule for call cleanup.
    fileprivate(set) var cooldown: LinkFailure?
    var onCooldown: ((TimeInterval) -> Void)?
    // A device POST must retain contradictory receipt evidence even when
    // a later disconnect clears this stream's queue before the reader runs.
    var inspectReply: (@MainActor (LinkFrame) -> Void)?
}

/// Protocol consumers read headers and body independently. A finished upload does
/// not end the download side and a remote finish does not close a pending upload.
@MainActor final class LinkStream {
    let id: UInt64
    let service: LinkService
    private weak var owner: LinkMultiplexer?
    private var timeout: Task<Void, Never>?
    private var buffered = 0
    private let capacity: Int
    private var receivedHeaders = false
    private let rejection: LinkRejection?
    private var readEnd = false
    private var writeEnd = false
    private var queue: [LinkFrame] = []
    private var suspended: CheckedContinuation<LinkFrame?, Error>?
    private var failure: Error?

    /// A buffered header may outlive a reset or be the entire response.
    /// Subscriptions must still have an open response side when posting.
    var receiving: Bool { receivedHeaders && !readEnd && failure == nil && owner?.closed == false }

    /// No received frame has resumed the reader and none is waiting for it.
    var aloneAndWaiting: Bool {
        receiving && suspended != nil && queue.isEmpty && owner?.onlyStream(self) == true
    }

    init(id: UInt64, service: LinkService, owner: LinkMultiplexer, capacity: Int,
         rejection: LinkRejection? = nil) {
        self.rejection = rejection
        self.id = id
        self.service = service
        self.owner = owner
        self.capacity = capacity
    }

    func limit(_ seconds: Double?) {
        timeout?.cancel()
        timeout = nil
        guard let seconds else { return }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.abort(LinkFailure.timeout, code: 2)
        }
    }

    private func completeIfNeeded() {
        if readEnd && writeEnd {
            limit(nil)
            owner?.retire(self)
        }
    }

    func fail(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        limit(nil)
        queue.removeAll()
        buffered = 0
        let waiter = suspended
        suspended = nil
        waiter?.resume(throwing: error)
    }

    private func abort(_ error: Error, code: UInt64) {
        guard failure == nil, !readEnd || !writeEnd else { return }
        owner?.retire(self, reset: code)
        fail(error)
    }

    func cancel() { abort(CancellationError(), code: 1) }

    func uploadFinished() {
        writeEnd = true
        completeIfNeeded()
    }

    func write(_ data: Data, end: Bool = false, valid: (() -> Bool)? = nil,
               revalidate: (@MainActor () async -> Bool)? = nil, authorized: (() -> Bool)? = nil) async throws {
        guard failure == nil, !writeEnd, let owner else { throw failure ?? LinkFailure.closed }
        try Task.checkCancellation()
        if end { writeEnd = true }
        try await owner.send(self, kind: 4, payload: LinkFrame.chunk(data, end: end),
                             valid: valid, revalidate: revalidate, authorized: authorized)
        completeIfNeeded()
    }

    private static func weight(_ frame: LinkFrame) -> Int {
        switch frame {
        case .reply(let response, _): return response.body.count
        case .chunk(let data, _): return data.count
        case .reset: return 0
        }
    }

    func receive(_ frame: LinkFrame) {
        guard failure == nil else { return }
        if case .reset = frame {
            owner?.retire(self)
            fail(LinkFailure.closed)
            return
        }
        guard !readEnd else { return }
        rejection?.inspectReply?(frame)
        switch frame {
        case .reply(let reply, let end) where !receivedHeaders:
            if (400..<500).contains(reply.status) { rejection?.status = reply.status }
            if let rejection, reply.status == 429 || reply.status == 503,
               let interval = LinkRetryAfter.parse(try? reply.header("Retry-After"),
                                                   responseDate: try? reply.header("Date")) {
                rejection.cooldown = .http(reply.status, interval)
                rejection.onCooldown?(interval)
            }
            receivedHeaders = true
            readEnd = end
        case .chunk(_, let end) where receivedHeaders:
            readEnd = end
        default:
            abort(LinkFailure.invalid, code: 3)
            return
        }
        let size = Self.weight(frame)
        guard size + buffered <= capacity, queue.count < 512 else {
            // A complete response may already carry both end flags.
            owner?.retire(self, reset: 3)
            fail(LinkFailure.tooLarge)
            return
        }
        if let waiter = suspended {
            suspended = nil
            waiter.resume(returning: frame)
        } else {
            queue.append(frame)
            buffered += size
        }
        completeIfNeeded()
    }

    func next() async throws -> LinkFrame? {
        try Task.checkCancellation()
        if let failure { throw failure }
        if !queue.isEmpty {
            let result = queue.removeFirst()
            buffered -= Self.weight(result)
            return result
        }
        guard !readEnd else { return nil }
        guard suspended == nil else { throw LinkFailure.busy }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { suspended = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    func headers() async throws -> LinkReply {
        guard let frame = try await next(), case .reply(let reply, _) = frame else { throw LinkFailure.invalid }
        return reply
    }

    /// A rejected registration must still inspect any following records
    /// already received on this response. Never wait for another packet.
    func takeBufferedData() -> Data? {
        guard let frame = queue.first, case .chunk(let bytes, _) = frame else { return nil }
        queue.removeFirst()
        buffered -= bytes.count
        return bytes
    }

    func data() async throws -> Data? {
        guard let frame = try await next() else { return nil }
        guard case .chunk(let bytes, _) = frame else { throw LinkFailure.invalid }
        return bytes
    }
}

@MainActor final class LinkMultiplexer {
    /// The sink receives exactly one complete service envelope at a time.
    typealias Sink = @MainActor (Data) async throws -> Void
    typealias AuthorizedSink = @MainActor (Data, (() -> Bool)?) async throws -> Void

    /// Optional one-shot check for a request whose eligibility can expire
    /// in the queue. Mark handoff just before the transport can see bytes.
    @MainActor final class Admission {
        private var action: (@MainActor () throws -> Void)?
        fileprivate(set) var started = false
        // Only set while running the synchronous reservation on this actor.
        // Neither queued envelopes nor tasks launched by a callback inherit it.
        private static var confirming: Admission?
        typealias Publication = @MainActor (@MainActor () -> Bool) throws -> Void
        private var publication: Publication?
        private var undo: [@MainActor () -> Void] = []

        init(_ confirm: @escaping @MainActor () throws -> Void) {
            action = confirm
        }

        /// A local reservation may still fail its last owner or storage
        /// check. Undo it only while no bytes can have reached the sink.
        static func ifNotStarted(_ rollback: @escaping @MainActor () -> Void) {
            confirming?.undo.append(rollback)
        }

        /// Only one irreversible publication per request. A direct writer
        /// without a queue already calls its commit at the handoff boundary.
        static func atHandoff(_ publish: @escaping Publication) throws {
            guard let active = confirming else { try publish({ true }); return }
            guard active.publication == nil else { throw LinkFailure.refused }
            active.publication = publish
        }

        fileprivate func confirm() throws {
            guard let action else { throw LinkFailure.refused }
            self.action = nil
            let outer = Self.confirming
            Self.confirming = self
            defer { Self.confirming = outer }
            try action()
        }

        fileprivate func begin(while permitted: @MainActor () -> Bool) throws {
            try publication?(permitted)
            started = true
            publication = nil
            undo.removeAll()
        }

        fileprivate func abandon() {
            guard !started else { return }
            publication = nil
            let actions = undo
            undo.removeAll()
            for rollback in actions.reversed() { rollback() }
        }
    }

    private struct Pending {
        let stream: UInt64
        let envelope: Data
        let reset: Bool
        let admission: Admission?
        let valid: (() -> Bool)?
        let authorized: (() -> Bool)?
        let revalidate: (@MainActor () async -> Bool)?
        var done: CheckedContinuation<Void, Error>?
    }
    private let sink: AuthorizedSink
    private var counter: UInt64 = 0
    private var streams = [UInt64: LinkStream]()
    private var outgoing: [Pending] = []
    private var queuedBytes = 0
    private var sender: Task<Void, Never>?
    private(set) var closed = false
    var shutdown: (() -> Void)?

    init(sink: @escaping Sink) { self.sink = { data, _ in try await sink(data) } }
    init(authorizedSink: @escaping AuthorizedSink) { self.sink = authorizedSink }

    fileprivate func onlyStream(_ stream: LinkStream) -> Bool {
        !closed && streams.count == 1 && streams[stream.id] === stream && outgoing.isEmpty && sender == nil
    }

    private func schedule() {
        guard sender == nil else { return }
        sender = Task { [weak self] in await self?.drain() }
    }

    /// The front item remains queued while writing. Thus close() can resume every
    /// caller immediately without waiting for a blocked system send to complete.
    private func drain() async {
        defer { sender = nil }
        while !closed, let pending = outgoing.first {
            defer { pending.admission?.abandon() }
            // A cancelled stream can retire while the source (for example,
            // limited Contacts access) is being refreshed. Only the live queue
            // owns the continuation after that suspension.
            var current = true
            if let refresh = pending.revalidate, streams[pending.stream] != nil {
                if pending.authorized?() == false { current = false }
                else { current = await refresh() }
                guard !closed else { return }
            }
            var denied: Error?
            if let admission = pending.admission, current, streams[pending.stream] != nil {
                do {
                    guard pending.authorized?() != false, !closed, streams[pending.stream] != nil
                    else { throw LinkFailure.refused }
                    try admission.confirm()
                } catch { denied = error }
                // Local persistence can synchronously revoke the owner or
                // cancel the caller. Recheck both before entering the sink.
                guard !closed else { return }
            }
            if denied == nil, current { current = pending.authorized?() != false }
            guard !closed else { return }
            let skipped = denied == nil && current && pending.valid?() == false
            guard !closed else { return }
            if denied == nil, current, !skipped, streams[pending.stream] != nil {
                do {
                    try pending.admission?.begin {
                        pending.authorized?() != false && !self.closed && self.streams[pending.stream] != nil
                    }
                } catch { denied = error }
                guard !closed else { return }
            }
            if let denied {
                outgoing[0].done?.resume(throwing: denied)
            } else if !current {
                outgoing[0].done?.resume(throwing: LinkFailure.refused)
            } else if skipped {
                outgoing[0].done?.resume()
            } else if streams[pending.stream] == nil && !pending.reset {
                outgoing[0].done?.resume(throwing: LinkFailure.closed)
            } else {
                do { try await sink(pending.envelope, pending.authorized) }
                catch { close(error); return }
                guard !closed else { return }
                outgoing[0].done?.resume()
            }
            queuedBytes -= pending.envelope.count
            outgoing.removeFirst()
        }
    }

    func close(_ error: Error = LinkFailure.closed) {
        guard !closed else { return }
        closed = true
        sender?.cancel()
        for item in outgoing { item.done?.resume(throwing: error) }
        outgoing.removeAll()
        queuedBytes = 0
        for stream in streams.values { stream.fail(error) }
        streams.removeAll()
        shutdown?()
        shutdown = nil
    }

    func receive(_ envelope: Data) throws {
        guard !closed else { throw LinkFailure.closed }
        let (id, frame) = try LinkFrame.read(envelope)
        streams[id]?.receive(frame)
    }

    func retire(_ stream: LinkStream, reset: UInt64? = nil) {
        guard streams[stream.id] === stream else { return }
        streams.removeValue(forKey: stream.id)
        if let reset, !closed {
            // Release a cancelled waiter now. The writer still owns any frame
            // already sealed, and must finish that frame before the reset.
            for i in outgoing.indices where outgoing[i].stream == stream.id {
                let result = outgoing[i].done
                outgoing[i].done = nil
                result?.resume(throwing: reset == 2 ? LinkFailure.timeout : LinkFailure.closed)
            }
            let bytes = LinkFrame.wrap(service: stream.service, stream: stream.id, kind: 5,
                                       data: LinkProto.number(1, reset))
            guard outgoing.count < 1024 else { close(LinkFailure.tooLarge); return }
            outgoing.append(Pending(stream: stream.id, envelope: bytes, reset: true, admission: nil,
                                    valid: nil, authorized: nil, revalidate: nil, done: nil))
            queuedBytes += bytes.count
            schedule()
        }
    }

    func send(_ stream: LinkStream, kind: Int, payload: Data, valid: (() -> Bool)? = nil,
              admission: Admission? = nil, revalidate: (@MainActor () async -> Bool)? = nil,
              authorized: (() -> Bool)? = nil) async throws {
        guard authorized?() != false else { throw LinkFailure.refused }
        guard streams[stream.id] === stream, !closed else { throw LinkFailure.closed }
        let bytes = LinkFrame.wrap(service: stream.service, stream: stream.id, kind: kind, data: payload)
        guard outgoing.count < 1024, queuedBytes + bytes.count <= 8 * 1024 * 1024 else {
            throw LinkFailure.tooLarge
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                outgoing.append(Pending(stream: stream.id, envelope: bytes, reset: false, admission: admission,
                                        valid: valid, authorized: authorized, revalidate: revalidate, done: result))
                queuedBytes += bytes.count
                schedule()
            }
        } onCancel: {
            Task { @MainActor [weak stream] in stream?.cancel() }
        }
        try Task.checkCancellation()
    }

    func open(_ request: LinkRequest, duplex: Bool = false, timeout: Double? = 30,
              capacity: Int = 1_048_576, rejection: LinkRejection? = nil,
              admission: Admission? = nil, authorized: (() -> Bool)? = nil) async throws -> LinkStream {
        try Task.checkCancellation()
        guard authorized?() != false else { throw LinkFailure.refused }
        guard !closed, counter < UInt64(Int64.max) else { throw LinkFailure.closed }
        guard streams.count < 64 else { throw LinkFailure.busy }
        counter += 1
        let stream = LinkStream(id: counter, service: request.service, owner: self, capacity: capacity,
                                rejection: rejection)
        streams[counter] = stream
        stream.limit(timeout)
        do {
            var prepared = request
            let chunked = request.body.count > 65_536
            if chunked { prepared.body = Data() }
            let complete = !duplex && !chunked
            if complete { stream.uploadFinished() }
            try await send(stream, kind: 2, payload: prepared.payload(complete: complete),
                           admission: admission, authorized: authorized)
            if chunked {
                var offset = request.body.startIndex
                while offset < request.body.endIndex {
                    let end = min(offset + 16_384, request.body.endIndex)
                    try await stream.write(request.body[offset..<end], end: !duplex && end == request.body.endIndex,
                                           authorized: authorized)
                    offset = end
                }
            }
            return stream
        } catch { stream.cancel(); throw error }
    }

    func request(_ request: LinkRequest, timeout: Double = 30, cap: Int = 1_048_576,
                 rejection: LinkRejection? = nil, admission: Admission? = nil,
                 authorized: (() -> Bool)? = nil) async throws -> LinkReply {
        let stream = try await open(request, timeout: timeout, capacity: cap, rejection: rejection,
                                    admission: admission, authorized: authorized)
        defer { stream.cancel() }
        var reply = try await stream.headers()
        guard reply.body.count <= cap else { throw LinkFailure.tooLarge }
        while let bytes = try await stream.data() {
            guard reply.body.count + bytes.count <= cap else { throw LinkFailure.tooLarge }
            reply.body.append(bytes)
        }
        return reply
    }
}
