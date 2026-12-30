import Foundation

struct LinkAdmission {
    let id: String
    let start: Date
    let scope: String
    let node: String
    let destination: LinkDestination

    init(scope: String, node: String, destination: LinkDestination, now: Date = Date()) {
        id = UUID().uuidString.lowercased()
        start = now
        self.scope = scope
        self.node = node
        self.destination = destination
    }

    var request: LinkRequest {
        LinkRequest("/voice/realtime?call_id=" + id, method: "POST",
                    headers: [("Content-Type", "application/x-ndjson; charset=utf-8")])
    }

    func introduction(greeting: Bool) throws -> Data {
        var start: LinkObject = ["type": "hatch.voice.call.start", "call_id": id,
                                 "device_id": node, "call_media_type": "audio",
                                 "proactive_greeting_enabled": greeting, "timezone": TimeZone.current.identifier]
        start["thread_id"] = destination.thread
        return try LinkWire.line(start) + LinkWire.line(["type": "hatch.voice.capability.offer", "end_call_stop": 1])
    }

    func video(offer: Data, cosmos: Bool) throws -> LinkRequest {
        guard !offer.isEmpty, offer.count <= 64 * 1024 else { throw LinkFailure.invalid }
        var body: LinkObject = ["payload_b64": offer.base64EncodedString(), "call_id": id,
                                "device_id": node, "call_media_type": "video",
                                "proactive_greeting_enabled": false, "enable_media_to_cosmos": cosmos]
        body["thread_id"] = destination.thread
        return try LinkRequest.post("/voice/calls/join", json: body)
    }

    static func videoAnswer(_ reply: LinkReply) throws -> Data {
        let object = try reply.checked()
        guard LinkWire.bool(object["ok"]) == true, let result = object["result"] as? LinkObject,
              let encoded = result["payload_b64"] as? String, encoded.utf8.count <= 21_848,
              let data = Data(base64Encoded: encoded), (1...16_384).contains(data.count),
              data.base64EncodedString() == encoded else { throw LinkFailure.invalid }
        return data
    }
}

struct LinkEndNotice: Equatable {
    // Copies used for retransmission retain this token. A different immutable
    // request, even with a reused call ID, cannot unblock this notice.
    let token = UUID()
    let id: String
    let scope: String
    let body: Data
    let end: Date
    var retries = 0

    init(call: LinkAdmission, thread: String?, now: Date) throws {
        id = call.id
        scope = call.scope
        let startMS = Int64((call.start.timeIntervalSince1970 * 1000).rounded(.down))
        let finishMS = max(startMS + 1, Int64((now.timeIntervalSince1970 * 1000).rounded(.down)))
        end = Date(timeIntervalSince1970: Double(finishMS) / 1000)
        let utc = ISO8601DateFormatter()
        utc.timeZone = TimeZone(secondsFromGMT: 0)
        utc.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var json: LinkObject = [
            "call_id": call.id,
            "call_started_at": utc.string(from: Date(timeIntervalSince1970: Double(startMS) / 1000)),
            "call_ended_at": utc.string(from: end)
        ]
        json["thread_id"] = thread
        body = try LinkWire.encode(json)
    }

    var request: LinkRequest {
        LinkRequest("/voice/end-call", method: "POST", headers: [("Content-Type", "application/json")], body: body)
    }

    static func confirmed(_ reply: LinkReply) -> Bool {
        guard reply.success, let object = try? LinkWire.object(reply.body), LinkWire.bool(object["ok"]) == true,
              let result = object["result"] as? LinkObject else { return false }
        return LinkWire.bool(result["ok"]) == true
    }
}

/// An automatic listening hold exists exactly while an end is retryable.
/// Releasing that hold is independent from confirming a service receipt.
struct LinkEndQueue {
    enum Resolution: Equatable { case acknowledged, clientRefusal, exhausted, expired, evicted }
    private(set) var pending = [LinkEndNotice]()
    private(set) var resolution: Resolution?
    private var storageHold = false
    var paused: Bool { storageHold || !pending.isEmpty }

    mutating func failed(_ notice: LinkEndNotice, status: Int?) {
        let rejected = (400..<500).contains(status ?? 0)
        if notice.retries > 0 {
            guard let index = pending.firstIndex(of: notice) else { return }
            if rejected || notice.retries >= 3 {
                pending.remove(at: index)
                resolution = rejected ? .clientRefusal : .exhausted
            }
            return
        }
        guard !pending.contains(where: { $0.id == notice.id }) else { return }
        if rejected { resolution = .clientRefusal; return }
        pending.append(notice)
        if pending.count > 4 {
            pending.removeFirst()
            resolution = .evicted
        }
    }

    mutating func next(scope: String, now: Date, skipping: Set<String> = []) -> LinkEndNotice? {
        expire(at: now)
        guard let index = pending.firstIndex(where: {
            $0.scope == scope && $0.retries < 3 && !skipping.contains($0.id)
        }) else { return nil }
        pending[index].retries += 1
        return pending[index]
    }

    mutating func confirmed(_ notice: LinkEndNotice) {
        if let index = pending.firstIndex(where: { $0.id == notice.id }) {
            guard pending[index] == notice else { return }
            pending.remove(at: index)
        } else if notice.retries > 0 { return }
        resolution = .acknowledged
    }

    mutating func expire(at now: Date) {
        let before = pending.count
        pending.removeAll { now.timeIntervalSince($0.end) >= 600 }
        if before != pending.count { resolution = .expired }
    }

    mutating func expireStorageHold() {
        guard storageHold else { return }
        storageHold = false
        resolution = .expired
    }

    mutating func restorePause() { storageHold = true }
    mutating func explicitResume() { storageHold = false }
}

enum LinkPCM {
    static func input(_ data: Data, now: Date = Date()) throws -> Data {
        guard (2...1920).contains(data.count), data.count.isMultiple(of: 2) else { throw LinkFailure.invalid }
        let ms = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        return try LinkWire.line(["type": "input_audio_buffer.append", "audio": data.base64EncodedString(),
                                  "send_timestamp_ms": ms])
    }

    static func output(_ event: LinkObject) throws -> Data? {
        let encoded: Any?
        if event["type"] as? String == "continuous_audio_video.delta" {
            guard let raw = event["audio_delta"], !(raw is NSNull) else { return nil }
            guard let audio = raw as? LinkObject else { throw LinkFailure.invalid }
            if let config = audio["format"] {
                guard let format = config as? LinkObject, LinkWire.integer(format["rate"]) == 24_000,
                      format["type"] == nil || format["type"] as? String == "audio/pcm" else {
                    throw LinkFailure.invalid
                }
            }
            if let channels = audio["num_channels"], LinkWire.integer(channels) != 1 { throw LinkFailure.invalid }
            encoded = audio["audio_frames"]
        } else { encoded = event["delta"] }
        guard let text = encoded as? String, !text.isEmpty, text.utf8.count <= 256_000,
              let bytes = Data(base64Encoded: text), bytes.count.isMultiple(of: 2),
              bytes.count <= 192_000, bytes.base64EncodedString() == text else { throw LinkFailure.invalid }
        return bytes
    }
}

private struct LinkRecent {
    private var ids = [String]()
    mutating func insert(_ id: String) {
        guard !ids.contains(id) else { return }
        ids.append(id)
        if ids.count > 128 { ids.removeFirst() }
    }
    func contains(_ id: String) -> Bool { ids.contains(id) }
}

/// A voice session uses distinct namespaces for local admissions, remote session,
/// input items, accepted submissions, model replies and media-provider streams.
struct LinkVoiceConversation {
    let admission: LinkAdmission
    private(set) var ready = false
    private(set) var held = false
    private(set) var acceptedThread: String?
    private(set) var stopped = false
    private(set) var sessionID: String?
    private var item: String?
    private var seenSpeech = LinkRecent()
    private var captions = LinkRecent()
    private var retired = LinkRecent()
    private var suppressed = LinkRecent()
    private var settled = LinkRecent()
    private var submissions = [(item: String, submission: String)]()
    private var active: String?
    private var activeKnown = false
    private var provider: String?
    struct PendingTurn: Equatable {
        let submission: String
        let response: String
        let deadline: ContinuousClock.Instant
    }

    private(set) var pendingTurn: PendingTurn?
    var waitingFor: String? { pendingTurn?.submission }
    private var outstanding: String?
    private var silenceLate = false
    private var transcript = ""
    private var finalCaption = false
    private var waiting = [LinkVoiceEvent]()
    private var waitingBytes = 0
    private var waitingText = 0
    private var responseDone = false

    init(admission: LinkAdmission) { self.admission = admission }

    private mutating func retire() {
        if let active { retired.insert(active) }
        if let provider { retired.insert(provider) }
        active = nil
        activeKnown = false
        provider = nil
        pendingTurn = nil
        responseDone = false
        finalCaption = false
        transcript = ""
        waiting.removeAll()
        waitingBytes = 0
        waitingText = 0
    }

    mutating func interrupt() -> String? {
        let id = activeKnown ? active : nil
        if let item { suppressed.insert(item) }
        retire()
        item = nil
        outstanding = nil
        silenceLate = true
        return id
    }

    private mutating func deliver(_ event: LinkVoiceEvent) throws -> [LinkVoiceEvent] {
        guard pendingTurn != nil else { return [event] }
        switch event {
        case .audio(let data): waitingBytes += data.count
        case .response(_, let text, _):
            // Only the latest accumulated hypothesis needs to be retained.
            waiting.removeAll { if case .response = $0 { return true }; return false }
            waitingText = text.utf8.count
        default: break
        }
        guard waitingBytes <= 240_000, waitingText <= 65_536, waiting.count < 1024 else {
            throw LinkFailure.tooLarge
        }
        waiting.append(event)
        return []
    }

    private mutating func acceptOutputID(_ field: Any?) throws -> Bool {
        var observed: String?
        if let field {
            guard let id = LinkWire.identifier(field) else { throw LinkFailure.invalid }
            if retired.contains(id) { return false }
            observed = id
        }
        if active == nil {
            guard !silenceLate else { return false }
            active = observed ?? UUID().uuidString
        }
        if let observed, observed != active {
            guard provider == nil || observed == provider else { return false }
            provider = observed
        }
        return !responseDone
    }

    /// An unaccepted response can expire without suppressing the current
    /// microphone item. The latter can still acquire its own accepted turn.
    mutating func expirePending(at now: ContinuousClock.Instant) -> [LinkVoiceEvent] {
        guard let pendingTurn, now >= pendingTurn.deadline else { return [] }
        retire()
        silenceLate = true
        return [.pending(false), .thinking(false)]
    }

    mutating func receive(_ object: LinkObject,
                          at now: ContinuousClock.Instant = ContinuousClock().now) throws -> [LinkVoiceEvent] {
        guard !stopped, let kind = object["type"] as? String else { return [] }
        let expired = expirePending(at: now)
        return try expired + process(kind, object, at: now)
    }

    private mutating func process(_ kind: String, _ object: LinkObject,
                                  at now: ContinuousClock.Instant) throws -> [LinkVoiceEvent] {
        if kind == "error" {
            let error = object["error"] as? LinkObject
            if !ready || error?["code"] as? String == "session_dead" { throw LinkFailure.refused }
            return []
        }
        if kind == "hatch.voice.session" {
            guard !ready, object["call_id"] as? String == admission.id,
                  let session = LinkWire.identifier(object["session_id"]) else { throw LinkFailure.invalid }
            if let raw = object["thread_id"] {
                guard let thread = LinkWire.identifier(raw) else { throw LinkFailure.invalid }
                acceptedThread = thread
            }
            if let expected = admission.destination.thread, expected != acceptedThread { throw LinkFailure.invalid }
            ready = true
            sessionID = session
            return [.ready]
        }
        guard ready else {
            if ["continuous_audio_video.delta", "response.output_audio.delta", "response.audio.delta"].contains(kind),
               let audio = try LinkPCM.output(object), !audio.allSatisfy({ $0 == 0 }) {
                throw LinkFailure.invalid
            }
            return []
        }
        switch kind {
        case "hatch.voice.switch_input_hold":
            guard let value = LinkWire.bool(object["held"]) else { throw LinkFailure.invalid }
            held = value
            return [.hold(value)]
        case "input_audio_buffer.speech_started":
            let incoming = LinkWire.identifier(object["item_id"])
            if object["item_id"] != nil, incoming == nil { throw LinkFailure.invalid }
            if let incoming {
                // Acceptance or a final caption may have preceded the start.
                guard incoming != item, !seenSpeech.contains(incoming),
                      !suppressed.contains(incoming) else { return [] }
                seenSpeech.insert(incoming)
            }
            var events = [LinkVoiceEvent]()
            if let item {
                suppressed.insert(item)
                events.append(.inputRetired)
            }
            retire()
            item = incoming
            outstanding = nil
            silenceLate = true
            return events + [.speechStarted, .thinking(false), .pending(false)]
        case "conversation.item.input_audio_transcription.completed":
            guard let id = LinkWire.identifier(object["item_id"]), !captions.contains(id),
                  !suppressed.contains(id), let text = object["transcript"] as? String else { return [] }
            let clean = LinkCaption.clean(text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return [] }
            captions.insert(id)
            let caption = LinkVoiceEvent.transcript(id: id, text: clean)
            // A final caption alone can reveal a different utterance. Keep
            // it visible without changing the accepted reply's association.
            if let item, item != id { return [.inputRetired, caption] }
            if item == nil { item = id }
            return [caption]
        case "hatch.voice.input_suppressed":
            guard let id = LinkWire.identifier(object["item_id"]) else { throw LinkFailure.invalid }
            suppressed.insert(id)
            guard id == item else { return [] }
            _ = interrupt()
            return [.inputRetired, .pending(false), .thinking(false)]
        case "hatch.voice.turn_started":
            guard let id = LinkWire.identifier(object["item_id"]),
                  let submission = LinkWire.identifier(object["submission_message_id"]) else { throw LinkFailure.invalid }
            if let previous = submissions.first(where: { $0.item == id || $0.submission == submission }) {
                guard previous.item == id, previous.submission == submission else { throw LinkFailure.invalid }
                return []
            }
            guard !suppressed.contains(id), !settled.contains(submission), item == nil || item == id else { return [] }
            submissions.append((id, submission))
            if submissions.count > 128 { submissions.removeFirst() }
            item = id
            outstanding = submission
            silenceLate = false
            var events: [LinkVoiceEvent] = [.pending(true), .thinking(true)]
            if let pending = pendingTurn?.submission {
                if pending == submission {
                    events += waiting
                    waiting.removeAll()
                    waitingBytes = 0
                    waitingText = 0
                    pendingTurn = nil
                    if responseDone { retire() }
                } else { retire() }
            }
            return events
        case "hatch.voice.turn_settled":
            guard let id = LinkWire.identifier(object["response_message_id"]),
                  let remaining = LinkWire.integer(object["async_handoffs_pending"] ?? 0), remaining >= 0 else {
                throw LinkFailure.invalid
            }
            guard outstanding == id else { return [] }
            if remaining == 0 { settled.insert(id); outstanding = nil }
            return [.thinking(false), .pending(remaining > 0 || active != nil)]
        case "response.created":
            guard let reply = object["response"] as? LinkObject, let id = LinkWire.identifier(reply["id"]) else {
                throw LinkFailure.invalid
            }
            guard !retired.contains(id), active != id else { return [] }
            let submission = LinkWire.identifier(reply["submission_message_id"])
            if reply["submission_message_id"] != nil, submission == nil { throw LinkFailure.invalid }
            if let submission {
                // Validate in both directions before touching the active output.
                // A late, never-accepted submission has no reverse lookup but
                // still cannot replace an already accepted, different turn.
                let accepted = submissions.first { $0.submission == submission }
                let current = submissions.last { $0.item == item }
                if let accepted, accepted.item != item || suppressed.contains(accepted.item) {
                    retired.insert(id)
                    return []
                }
                if let current, current.submission != submission {
                    retired.insert(id)
                    return []
                }
            }
            if silenceLate, item == nil { retired.insert(id); return [] }
            retire()
            active = id
            activeKnown = true
            silenceLate = false
            if let submission, !submissions.contains(where: { $0.submission == submission }) {
                pendingTurn = PendingTurn(submission: submission, response: id,
                                          deadline: now.advanced(by: .seconds(3)))
            }
            return [.pending(true)]
        case "response.done", "response.completed":
            guard let response = object["response"] as? LinkObject, let id = LinkWire.identifier(response["id"]),
                  id == active else { return [] }
            if pendingTurn != nil { responseDone = true; return [] }
            retire()
            silenceLate = true
            return [.thinking(false), .pending(outstanding != nil)]
        case "response.output_audio_transcript.delta", "response.output_audio_transcript.done":
            guard !finalCaption, try acceptOutputID(object["response_id"]), let active else { return [] }
            let done = kind.hasSuffix(".done")
            guard let text = object[done ? "transcript" : "delta"] as? String else { throw LinkFailure.invalid }
            if done { transcript = text } else { transcript.append(text) }
            guard transcript.utf8.count <= 65_536 else { throw LinkFailure.tooLarge }
            finalCaption = done
            return try deliver(.response(id: active, text: LinkCaption.clean(transcript), final: done))
        case "continuous_audio_video.delta", "response.output_audio.delta", "response.audio.delta":
            guard let bytes = try LinkPCM.output(object), try acceptOutputID(object["response_id"]) else { return [] }
            return try deliver(.audio(bytes))
        case "conversation.item.added":
            guard let control = object["item"] as? LinkObject, control["type"] as? String == "session_control",
                  control["name"] as? String == "stop", LinkWire.identifier(control["call_id"]) != nil else { return [] }
            stopped = true
            return [.remoteStop]
        default: return []
        }
    }
}
