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
        var gap = false
        var liveSequence: Int?
        var savedSequence: Int?
    }

    // A short row can still be on the 2,400-character card after hundreds
    // of other messages. Keep just its final text and persistent sequence
    // while retiring the draft state. Never reuse a forgotten ID as new.
    private struct Final {
        let text: String
        let sequence: Int?
        var length: Int { max(1, text.count) }
    }
    private struct Reference {
        var foreign = false
        var retired = false
        var displayed = false
        var saved: Final?
    }

    private let destination: LinkDestination
    private(set) var consultations: LinkConsultationFilter
    private let startMS: Double
    private var references = [String: Reference]()
    private var referenceBytes = 0
    private var messages = [String: Message]()
    private var completed = [String]()
    private var savedIDs = [String]()
    private var savedLength = 0
    private var bytes = 0

    init(_ call: LinkAdmission, consultations: LinkConsultationFilter = .init()) {
        destination = call.destination
        self.consultations = consultations
        startMS = (call.start.timeIntervalSince1970 * 1000).rounded(.down)
    }

    private mutating func admits(_ event: LinkChatEvent, id: String) throws -> Bool {
        let matches = event.matches(destination)
        guard matches || destination.id == nil else { return false }
        let fromSide = try consultations.fromSide(event, id: id)
        guard !consultations.previous(event, id: id) else { return false }
        // Supplemental rows have no owner receipt with which to prove
        // ancestry when the retained side-chat history is incomplete.
        if consultations.incompleteSides && !event.explicitlyRouted { return false }
        if references[id] == nil {
            let size = id.utf8.count
            guard references.count < 32_768, referenceBytes + size <= 1_048_576 else {
                throw LinkFailure.tooLarge
            }
            referenceBytes += size
            references[id] = Reference()
        }
        // An unaddressed alias after a side-chat packet cannot establish
        // Main ownership. An explicit Main row can still use the same ID.
        if !matches || fromSide {
            references[id]?.foreign = true
            return false
        }
        return references[id]?.foreign != true || event.explicitlyRouted
    }

    private mutating func archiveOldestFinal() throws {
        // If every entry is an incomplete draft, preserve the original cap
        // rather than joining future suffixes to a discarded prefix.
        guard let id = completed.first, let row = messages.removeValue(forKey: id) else {
            throw LinkFailure.tooLarge
        }
        completed.removeFirst()
        let saved = Final(text: row.text, sequence: row.savedSequence)
        savedIDs.append(id)
        savedLength += saved.length
        references[id]?.saved = saved
    }

    private mutating func compact() throws {
        while savedLength > 2_400 || bytes > 1_048_576 {
            if savedIDs.isEmpty { try archiveOldestFinal() }
            guard let id = savedIDs.first, let saved = references[id]?.saved else { throw LinkFailure.tooLarge }
            savedIDs.removeFirst()
            savedLength -= saved.length
            bytes -= saved.text.utf8.count
            references[id]?.saved = nil
            references[id]?.retired = true
        }
    }

    private mutating func exclude(_ id: String) -> LinkVoiceEvent? {
        if let message = messages.removeValue(forKey: id) {
            bytes -= message.text.utf8.count
            if message.completed { completed.removeAll { $0 == id } }
        } else if let saved = references[id]?.saved {
            savedIDs.removeAll { $0 == id }
            savedLength -= saved.length
            bytes -= saved.text.utf8.count
            references[id]?.saved = nil
        }
        let retract = references[id]?.displayed == true
        references[id]?.displayed = false
        references[id]?.retired = true
        return retract ? .supplemental(id: id, text: "") : nil
    }

    /// Retry can resume after lost packets. Never finalize a partial sentence
    /// across that gap without a fresh start or an authoritative full body.
    mutating func interrupted() {
        for id in Array(messages.keys) {
            guard var row = messages[id], !row.completed else { continue }
            bytes -= row.text.utf8.count
            row.text = ""
            row.gap = true
            messages[id] = row
        }
    }

    mutating func receive(_ event: LinkChatEvent) throws -> LinkVoiceEvent? {
        if event.name == "task.status" || event.name == "agent.status" {
            _ = try consultations.fromSide(event, id: event.message.map(LinkCaption.canonical))
            return nil
        }
        guard event.assistant, let message = event.message else { return nil }
        let id = LinkCaption.canonical(message)
        guard !id.isEmpty, try admits(event, id: id) else { return nil }
        let historical = event.earliestMS.map { Double($0) < startMS } ?? false
        // Privacy applies even to a repeated sequence or a retired row.
        if event.commentary || historical { return exclude(id) }
        guard references[id]?.retired != true else { return nil }
        let saved = references[id]?.saved
        var row = messages[id] ?? Message(text: saved?.text ?? "", completed: saved != nil,
                                           savedSequence: saved?.sequence)
        let wasComplete = row.completed
        let oldText = wasComplete ? row.text : ""
        let oldBytes = row.text.utf8.count
        let body = event.payload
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
            let clean = LinkCaption.readable(row.text)
            row.completed = true
            row.text = String(clean.prefix(600)) + (clean.count > 600 ? "…" : "")
        }
        let size = bytes - oldBytes + row.text.utf8.count
        if !row.completed && size > 1_048_576 {
            let drafts = messages.values.reduce(0) { $0 + ($1.completed ? 0 : $1.text.utf8.count) }
            guard drafts - oldBytes + row.text.utf8.count <= 1_048_576 else { throw LinkFailure.tooLarge }
        }
        if let saved {
            let changed = Final(text: row.text, sequence: row.savedSequence)
            savedLength += changed.length - saved.length
            references[id]?.saved = changed
        } else {
            if messages[id] == nil && messages.count >= 512 { try archiveOldestFinal() }
            if row.completed && !wasComplete { completed.append(id) }
            messages[id] = row
        }
        bytes = size
        try compact()
        references[id]?.displayed = row.completed && !row.text.isEmpty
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
        let filter = client.history?.consultationFilter(for: call.destination) ?? .init()
        var rows = LinkSupplementRows(call, consultations: filter)
        var learned = 0
        defer { client.history?.rememberAliases(rows.consultations, after: &learned) }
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
                        guard let event = LinkChatEvent(line) else { continue }
                        let update = try rows.receive(event)
                        client.history?.rememberAliases(rows.consultations, after: &learned)
                        guard !Task.isCancelled else { return }
                        if let update { emit(update) }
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
