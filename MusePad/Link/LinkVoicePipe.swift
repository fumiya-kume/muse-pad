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

/// Only completed chat replies enter the call. Live fragments, canonical
/// persistent rows and retractions share one ID throughout the admission.
struct LinkSupplementRows {
    private struct Message {
        var text = ""
        var completed = false
        var excluded = false
        var gap = false
        var liveSequence: Int?
        var savedSequence: Int?
    }

    private let destination: LinkDestination
    private let startMS: Double
    private var messages = [String: Message]()
    private var bytes = 0

    init(_ call: LinkAdmission) {
        destination = call.destination
        startMS = (call.start.timeIntervalSince1970 * 1000).rounded(.down)
    }

    /// Retry can resume after lost packets. Never finalize a partial sentence
    /// across that gap without a fresh start or an authoritative full body.
    mutating func interrupted() {
        for id in Array(messages.keys) {
            guard var row = messages[id], !row.completed, !row.excluded else { continue }
            bytes -= row.text.utf8.count
            row.text = ""
            row.gap = true
            messages[id] = row
        }
    }

    mutating func receive(_ event: LinkChatEvent) throws -> LinkVoiceEvent? {
        guard event.assistant, event.matches(destination), let message = event.message else { return nil }
        let id = LinkCaption.canonical(message)
        guard !id.isEmpty else { return nil }
        guard messages[id] != nil || messages.count < 512 else { throw LinkFailure.tooLarge }
        var row = messages[id] ?? Message()
        guard !row.excluded else { return nil }
        let oldText = row.completed ? row.text : ""
        let oldBytes = row.text.utf8.count
        let body = event.payload
        let stamp = body["created_at_ms"] ?? body["timestamp_ms"]
        let historical = stamp.map { value in
            guard let ms = LinkWire.integer(value) else { return true }
            return Double(ms) < startMS
        } ?? false
        // Visibility and call-period markers apply even on a late or repeated
        // sequence. Once private, later fragments cannot reopen the message.
        if event.commentary || historical {
            bytes -= oldBytes
            row.text = ""
            row.excluded = true
            messages[id] = row
            return oldText.isEmpty ? nil : .supplemental(id: id, text: "")
        }
        let persistent = event.name == "message.assistant"
        guard persistent || !row.completed else { return nil }
        let previous = persistent ? row.savedSequence : row.liveSequence
        if let seq = event.seq, let previous, seq <= previous { return nil }
        if persistent {
            guard event.final else { return nil }
            row.savedSequence = event.seq ?? row.savedSequence
        } else {
            row.liveSequence = event.seq ?? row.liveSequence
        }
        let final = event.final && LinkWire.bool(body["display_text_ready"]) != false
        if event.name == "delta.message_start" {
            row.gap = false
            row.text = LinkCaption.final(body, id: message) ?? ""
        } else if event.name == "delta.text_append" {
            if !row.gap, let part = body["text"] as? String { row.text += part }
        } else if let supplied = LinkCaption.final(body, id: message) {
            row.gap = false
            row.text = supplied
        }
        guard row.text.utf8.count <= 65_536 else { throw LinkFailure.tooLarge }
        if final && !row.gap {
            let clean = LinkCaption.clean(row.text).replacingOccurrences(of: "**", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            row.completed = true
            row.text = String(clean.prefix(600)) + (clean.count > 600 ? "…" : "")
        }
        let size = bytes - oldBytes + row.text.utf8.count
        guard size <= 1_048_576 else { throw LinkFailure.tooLarge }
        bytes = size
        messages[id] = row
        guard row.completed, row.text != oldText else { return nil }
        return .supplemental(id: id, text: row.text)
    }
}

/// Only the matching, current subscription is eligible for captions. No history
/// endpoints are requested. Media owns the spoken-caption overlap filter.
@MainActor enum LinkSupplement {
    static func follow(_ client: LinkChatClient, call: LinkAdmission,
                       wait: () async throws -> Void = { try await Task.sleep(for: .seconds(3)) },
                       emit: @escaping (LinkVoiceEvent) -> Void) async {
        var rows = LinkSupplementRows(call)
        for attempt in 0...5 {
            guard !Task.isCancelled, !client.mux.closed else { return }
            if attempt > 0 {
                rows.interrupted()
                do { try await wait() } catch { return }
                guard !Task.isCancelled, !client.mux.closed else { return }
            }
            do {
                let source = try await client.subscribe(call.destination)
                defer { source.stream.cancel() }
                var lines = LinkLines()
                var bytes: Data? = source.initial
                while !Task.isCancelled {
                    for line in try lines.read(bytes ?? Data(), final: bytes == nil) {
                        guard let event = LinkChatEvent(line), let update = try rows.receive(event) else { continue }
                        guard !Task.isCancelled else { return }
                        emit(update)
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
