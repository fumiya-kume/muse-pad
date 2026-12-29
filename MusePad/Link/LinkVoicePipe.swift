import Foundation

/// Captured input is never buffered ahead of authorization. A short network
/// stall may drop stale frames. No frame queued before a hold can escape later.
@MainActor final class LinkVoicePipe {
    private let call: LinkAdmission
    private let mux: LinkMultiplexer
    private var state: LinkVoiceConversation
    private var channel: LinkStream?
    private var generation = UUID()
    private var sending: Task<Void, Never>?
    private var backlog = [Data]()
    private var closed = false
    private var cancelledOutputs = Set<String>()
    private var acceptanceTimer: Task<Void, Never>?
    var onAdmission: () throws -> Void = {}
    var onSpeechItem: (String) -> Void = { _ in }
    var onThread: (String?) -> Void = { _ in }
    var onEvent: (LinkVoiceEvent) -> Void = { _ in }

    init(call: LinkAdmission, mux: LinkMultiplexer) {
        self.call = call
        self.mux = mux
        state = LinkVoiceConversation(admission: call)
    }

    func run(greeting: Bool) async throws {
        let start = try call.introduction(greeting: greeting)
        let channel = try await mux.open(call.request, duplex: true, timeout: 35, capacity: 524_288)
        guard !closed, !Task.isCancelled else { channel.cancel(); throw CancellationError() }
        self.channel = channel
        try onAdmission()
        try await channel.write(start)
        let header = try await channel.headers()
        guard header.success else { throw LinkFailure.http(header.status, nil) }
        var lines = LinkLines(limit: 320 * 1024)
        var data: Data? = header.body
        while !closed {
            try Task.checkCancellation()
            for line in try lines.read(data ?? Data(), final: data == nil) {
                guard !closed else { return }
                let object = try LinkWire.object(line)
                let old = state.pendingTurn
                let events = try state.receive(object)
                if state.pendingTurn != old { armAcceptance() }
                for event in events {
                    guard !closed else { return }
                    switch event {
                    case .ready:
                        channel.limit(nil)
                        onThread(state.acceptedThread)
                    case .hold(true):
                        discardInput()
                    case .audio(let bytes):
                        if Self.audible(bytes) { discardInput() }
                    case .speechStarted:
                        if let id = LinkWire.identifier(object["item_id"]) { onSpeechItem(id) }
                    default: break
                    }
                    onEvent(event)
                }
                if state.stopped { return }
            }
            if data == nil {
                guard state.ready else { throw LinkFailure.invalid }
                return
            }
            if !closed { data = try await channel.data() }
        }
    }

    private func armAcceptance() {
        acceptanceTimer?.cancel()
        guard let expected = state.pendingTurn else { return }
        acceptanceTimer = Task { [weak self] in
            do { try await Task.sleep(until: expected.deadline, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled, !self.closed, self.state.pendingTurn == expected else { return }
            for event in self.state.expirePending(at: ContinuousClock().now) {
                guard !self.closed else { return }
                self.onEvent(event)
            }
        }
    }

    private static func audible(_ pcm: Data) -> Bool {
        guard !pcm.isEmpty else { return false }
        var energy = 0.0
        var cursor = pcm.startIndex
        while cursor + 1 < pcm.endIndex {
            let sample = Int16(bitPattern: UInt16(pcm[cursor]) | UInt16(pcm[cursor + 1]) << 8)
            energy += Double(sample) * Double(sample)
            cursor += 2
        }
        return energy >= 90_000 * Double(pcm.count / 2)
    }

    func discardInput() {
        generation = UUID()
        backlog.removeAll()
    }

    func stop() {
        guard !closed else { return }
        closed = true
        acceptanceTimer?.cancel()
        discardInput()
    }

    func halfClose() async {
        if let channel { try? await channel.write(Data(), end: true) }
    }

    func send(_ frame: Data) {
        guard !closed, state.ready, !state.held, !state.stopped, channel != nil,
              (2...1920).contains(frame.count), frame.count.isMultiple(of: 2) else { return }
        if backlog.count >= 3 { backlog.removeFirst() }
        backlog.append(frame)
        guard sending == nil else { return }
        sending = Task { [weak self] in
            guard let self else { return }
            defer { self.sending = nil }
            while !self.closed, !self.state.held, !self.backlog.isEmpty, let channel = self.channel {
                let frame = self.backlog.removeFirst()
                let id = self.generation
                do {
                    try await channel.write(LinkPCM.input(frame), valid: { [weak self] in
                        self?.generation == id && self?.closed == false && self?.state.held == false
                    })
                } catch {
                    if !self.closed { channel.cancel() }
                    return
                }
            }
        }
    }

    func interrupt() {
        guard !closed, state.ready else { return }
        discardInput()
        acceptanceTimer?.cancel()
        let output = state.interrupt()
        onEvent(.pending(false))
        onEvent(.thinking(false))
        guard let output, let channel, !cancelledOutputs.contains(output) else { return }
        if cancelledOutputs.count >= 128 { cancelledOutputs.removeAll() }
        cancelledOutputs.insert(output)
        let latest = Date().addingTimeInterval(1)
        Task { [weak self] in
            guard let self, !self.closed else { return }
            let cancel: LinkObject = ["type": "response.cancel", "response_id": output]
            try? await channel.write(LinkWire.line(cancel), valid: { [weak self] in
                self?.closed == false && Date() < latest
            })
        }
    }
}

/// Only the matching, current subscription is eligible for captions. No history
/// endpoints are requested. Media owns the spoken-caption overlap filter.
@MainActor enum LinkSupplement {
    static func follow(_ client: LinkChatClient, call: LinkAdmission,
                       emit: @escaping (LinkVoiceEvent) -> Void) async {
        var seen = [String]()
        var visibility = LinkChatVisibility()
        for attempt in 0...5 {
            guard !Task.isCancelled, !client.mux.closed else { return }
            if attempt > 0 {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
            do {
                let source = try await client.subscribe(call.destination)
                defer { source.stream.cancel() }
                var lines = LinkLines()
                var bytes: Data? = source.initial
                while !Task.isCancelled {
                    for line in try lines.read(bytes ?? Data(), final: bytes == nil) {
                        guard let event = LinkChatEvent(line), event.matches(call.destination),
                              try !visibility.excludes(event), event.final,
                              let message = event.message, LinkWire.bool(event.payload["display_text_ready"]) != false,
                              let text = LinkCaption.final(event.payload, id: message), !text.isEmpty else { continue }
                        if let ms = LinkWire.integer(event.payload["created_at_ms"] ?? event.payload["timestamp_ms"]),
                           Double(ms) / 1000 < call.start.timeIntervalSince1970 { continue }
                        let id = LinkCaption.canonical(message)
                        guard !seen.contains(id), !Task.isCancelled else { continue }
                        seen.append(id)
                        if seen.count > 128 { seen.removeFirst() }
                        let clean = LinkCaption.clean(text).replacingOccurrences(of: "**", with: "")
                        if !clean.isEmpty { emit(.supplemental(id: id, text: clean)) }
                    }
                    if bytes == nil { break }
                    bytes = try await source.stream.data()
                }
            } catch is CancellationError { return }
            catch LinkFailure.tooLarge { return }
            catch { continue }
        }
    }
}
