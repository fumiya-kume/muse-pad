import Foundation

@MainActor struct LinkChatClient {
    let mux: LinkMultiplexer
    let node: String

    struct Subscription {
        let stream: LinkStream
        let initial: Data
    }

    func subscribe(_ destination: LinkDestination, authorized: (() -> Bool)? = nil) async throws -> Subscription {
        var object = LinkObject()
        object["session_id"] = destination.thread
        let request = try LinkRequest.post("/chat/subscribe", json: object, headers: [("Accept", "application/x-ndjson")])
        let stream = try await mux.open(request, timeout: 60, capacity: 524_288, authorized: authorized)
        do {
            let reply = try await stream.headers()
            guard reply.success else { throw LinkFailure.http(reply.status, nil) }
            guard stream.receiving else { throw LinkFailure.closed }
            stream.limit(nil)
            return Subscription(stream: stream, initial: reply.body)
        } catch {
            stream.cancel()
            throw error
        }
    }

    /// Responses may precede their receipt. The stream retains up to 512 KiB in
    /// order, without dispatching any events before the matching IDs are known.
    func post(_ post: LinkPost, creating: Bool,
              authorized: (() -> Bool)? = nil) async throws -> (LinkReceipt, Subscription?) {
        guard authorized?() != false else { throw LinkFailure.refused }
        let request = try post.request(node: node)
        var subscription: Subscription?
        do { subscription = try await subscribe(post.destination, authorized: authorized) }
        catch LinkFailure.http(404, _) where creating && post.destination.id != nil {
            subscription = nil
        }
        // The only nil source here is the explicit 404 creation exception.
        // Recheck when the writer actually takes each envelope off its queue.
        // After the POST the source may legitimately end before its receipt.
        let source = subscription?.stream
        let maySend = { authorized?() != false && source?.receiving != false }
        do {
            try Task.checkCancellation()
            guard maySend() else { throw LinkFailure.refused }
            let reply = try await mux.request(request, timeout: 60, authorized: maySend)
            guard authorized?() != false else { throw LinkFailure.uncertain }
            let receipt = try LinkReceipt(reply.checked(), destination: post.destination)
            if subscription == nil {
                // The post is already acknowledged. A missing reply stream must
                // not induce a duplicate send or discard the accepted thread.
                subscription = try? await subscribe(post.destination, authorized: authorized)
            }
            try Task.checkCancellation()
            return (receipt, subscription)
        } catch {
            subscription?.stream.cancel()
            if error is CancellationError { throw CancellationError() }
            if case LinkFailure.http(let status, _) = error, [404, 410].contains(status) { throw error }
            throw LinkFailure.uncertain
        }
    }

    func replies(_ initial: LinkTurn, stream: Subscription,
                 changed: (LinkTurn) throws -> Void) async throws -> LinkTurn {
        var current = initial
        var lines = LinkLines()
        let deadline = Date().addingTimeInterval(120)
        var next: Data? = stream.initial
        defer { stream.stream.cancel() }
        while true {
            try Task.checkCancellation()
            let ended = next == nil
            let decoded = try lines.read(next ?? Data(), final: ended)
            for line in decoded {
                if let event = LinkChatEvent(line) { try current.receive(event) }
            }
            if !decoded.isEmpty { try changed(current) }
            let now = Date()
            if let ready = current.settles, now >= ready || ended { return current }
            guard !ended else { throw LinkFailure.closed }
            guard now < deadline else { throw LinkFailure.timeout }
            let end = min(deadline, current.settles ?? deadline)
            stream.stream.limit(max(0.001, end.timeIntervalSince(now)))
            do { next = try await stream.stream.data() }
            catch LinkFailure.timeout {
                if let ready = current.settles, ready <= deadline, ready.timeIntervalSinceNow <= 0.05 {
                    return current
                }
                throw LinkFailure.timeout
            }
        }
    }

    func speech(_ serverID: String, authorized: (() -> Bool)? = nil) async throws -> Data {
        let query = "?message_id=" + LinkWire.escape(serverID)
        for path in ["/api/voice/tts-stream", "/voice/tts-stream"] {
            try Task.checkCancellation()
            let request = LinkRequest(path + query, headers: [("Accept", "audio/mpeg")])
            let response = try await mux.request(request, timeout: 45, cap: 8 * 1024 * 1024,
                                                 authorized: authorized)
            try Task.checkCancellation()
            guard authorized?() != false else { throw CancellationError() }
            if response.status == 404 && path.hasPrefix("/api/") { continue }
            guard response.success, !response.body.isEmpty else { throw LinkFailure.refused }
            if let mime = try response.header("Content-Type"), !mime.lowercased().hasPrefix("audio/mpeg") {
                throw LinkFailure.invalid
            }
            return response.body
        }
        throw LinkFailure.missing
    }

    /// A failed TTS request may use local speech. Cancellation and a changed
    /// destination revoke both playback routes, including after suspension.
    func speak(_ rows: [LinkChatRow], authorized: @escaping () -> Bool,
               play: (Data?, String) async -> Void) async {
        for row in rows where row.final && !row.text.isEmpty {
            guard !Task.isCancelled, authorized() else { return }
            let bytes: Data?
            do { bytes = try await speech(row.server, authorized: authorized) }
            catch is CancellationError { return }
            catch { bytes = nil }
            guard !Task.isCancelled, authorized() else { return }
            await play(bytes, row.text)
        }
    }
}

#if os(iOS)
extension RoomBus {
    /// While a call is open its captions stay with the admitted destination.
    /// Once it closes, the next selected chat owns the screen.
    func reconcileChatLines() {
        let name = link.activeChat ?? link.selection
        if lineDestination != name {
            lineDestination = name
            lines = []
        }
    }

    func priorLines(in name: String) -> [RoomLine] {
        lineDestination == name ? lines : []
    }
}

@MainActor final class LinkChats {
    private weak var owner: MuseLink?
    private var bus: RoomBus? { owner?.bus }
    private var book = LinkChatBook()
    private var stored: URL?
    private var scope: String?
    private var generation = UUID()
    private var selectionRevision = UUID()
    private var sendingTraining: UUID?
    private var speechEpoch = UUID()
    private var creating = false
    private var busy = Set<String>()
    private var retired = [String: [String]]()
    private var spoken: Task<Void, Never>?
    var idleForRegistration: Bool {
        sendingTraining == nil && busy.isEmpty && !creating && spoken == nil
    }

    private var greeting: String {
        cabinText("This chat is for conversations on MusePad.", "このチャットはMusePadでの会話に使います。")
    }

    func install(_ owner: MuseLink, bus: RoomBus) {
        self.owner = owner
        bus.link.greeting = greeting
        bus.linkAudio.training = LinkTrainingService(target: { [weak self] in
            guard let self else { throw LinkFailure.closed }
            return try self.trainingTarget()
        }, begin: { [weak self] target in
            guard let self, let bus = self.bus, !bus.link.sending, bus.link.activeChat == nil,
                  !bus.media.inCall, !bus.phoneBusy, bus.presenceAllowed,
                  self.busy.insert(target.chat.thread ?? "Main").inserted else { throw LinkFailure.busy }
            self.sendingTraining = target.revision
            bus.link.sending = true
        }, finish: { [weak self] target in
            guard let self, self.sendingTraining == target.revision else { return }
            self.sendingTraining = nil
            self.busy.remove(target.chat.thread ?? "Main")
            self.bus?.link.sending = false
        })
        bus.switchChat = { [weak self] name in
            guard let self else { throw LinkFailure.closed }
            try self.select(name)
        }
        bus.createChat = { [weak self] name, select in
            guard let self else { throw LinkFailure.closed }
            try await self.create(name, select: select, remote: false)
        }
        bus.sendText = { [weak self] text in
            guard let self else { throw LinkFailure.closed }
            try await self.send(text: text)
        }
        bus.linkAudio.sendNote = { [weak self] bytes, voice in
            guard let self else { throw LinkFailure.closed }
            let file = LinkAttachment(file: "voice_note.wav", mime: "audio/wav", bytes: bytes)
            try await self.send(text: "", attachment: file, voice: voice)
        }
        bus.postDevice = { [weak self] message, id in
            guard let self else { throw LinkFailure.closed }
            try await self.device(message: message, thread: id)
        }
        bus.onReset { [weak self] in self?.reset() }
        bus.onChange { [weak self] value in
            if !value.foreground || !value.presenceAllowed || value.phoneBusy || !value.ready {
                self?.bus?.linkAudio.training?.invalidate()
            }
            if value.muted || !value.foreground || value.phoneBusy || value.inCall { self?.stopSpeech() }
        }
        let label = RoomCommand.Field(.string, "Local chat name")
        for (method, description) in [
            ("chat.current", "Read the active and next conversation names."),
            ("chat.list", "List local destinations including Main."),
            ("chat.switch", "Select an existing chat for future conversations."),
            ("chat.create", "Ask the owner to approve a first message and create a separate chat.")
        ] {
            var fields: [String: RoomCommand.Field] = [:]
            if method == "chat.switch" || method == "chat.create" { fields["name"] = label }
            if method == "chat.create" {
                fields["select"] = .init(.boolean, "Use the new chat next")
                fields["confirmed"] = .init(.boolean, "The owner requested creation")
            }
            let budget = method == "chat.create" ? 240_000 : 10_000
            bus.register(RoomCommand(method, description, required: fields, timeoutMS: budget) { [weak self] args in
                guard let self, let bus = self.bus else { throw LinkFailure.closed }
                switch method {
                case "chat.switch":
                    guard let name = args["name"] as? String else { throw LinkFailure.invalid }
                    try self.select(name)
                case "chat.create":
                    guard let name = args["name"] as? String, let select = LinkWire.bool(args["select"]),
                          LinkWire.bool(args["confirmed"]) == true else { throw RoomFailure("Confirmation required") }
                    try await self.create(name, select: select, remote: true)
                default: break
                }
                let selected = try self.destination()
                var result: LinkObject = ["next": selected.name]
                if let active = bus.link.activeChat { result["active"] = active }
                else { result["active"] = NSNull() }
                if method == "chat.list" { result["names"] = self.book.all.map(\.name) }
                return result
            })
        }
    }

    func load(scope: String) {
        if self.scope != scope {
            reset()
            self.scope = scope
        }
        guard let file = try? LinkOwnerStore.folder(scope).appendingPathComponent("destinations.json") else {
            stored = nil
            return
        }
        stored = file
        if FileManager.default.fileExists(atPath: file.path) {
            book = LinkChatBook.restore((try? Data(contentsOf: file)) ?? Data())
        }
        publish()
    }

    func destination() throws -> LinkDestination {
        guard stored != nil, scope != nil, scope == owner?.scope else { throw LinkFailure.closed }
        do { return try book.active() }
        catch {
            throw RoomFailure(cabinText("Select a valid chat in Settings.", "設定で有効なチャットを選択してください。"))
        }
    }

    func client() throws -> LinkChatClient {
        guard scope != nil, owner?.scope == scope, let mux = owner?.registered,
              let node = owner?.authority?.entry.account?.node else { throw LinkFailure.closed }
        return LinkChatClient(mux: mux, node: node)
    }

    private func trainingTarget() throws -> LinkTrainingTarget {
        guard let bus, let scope, bus.conditions.foreground, bus.conditions.presenceAllowed,
              !bus.conditions.phoneBusy, !bus.conditions.manualRest, bus.conditions.ready,
              bus.conditions.owner == scope, bus.link.owner == scope else { throw LinkFailure.closed }
        let chat = try destination()
        guard bus.link.selection == chat.name else { throw LinkFailure.closed }
        return LinkTrainingTarget(scope: scope, chat: chat, revision: selectionRevision, client: try client())
    }

    private func publish() {
        bus?.link.greeting = greeting
        bus?.link.chatNames = book.all.map(\.name)
        bus?.link.selection = (try? book.active().name) ?? cabinText("Choose a chat", "チャットを選択")
    }

    private func persist(_ next: LinkChatBook) throws {
        guard let stored, scope != nil, scope == owner?.scope else { throw LinkFailure.closed }
        try JSONEncoder().encode(next).write(to: stored, options: [.atomic, .completeFileProtection])
        if (try? book.active()) != (try? next.active()) {
            selectionRevision = UUID()
            stopSpeech()
            bus?.linkAudio.training?.invalidate()
        }
        book = next
        publish()
        bus?.reconcileChatLines()
    }

    private func select(_ name: String) throws {
        var next = book
        try next.choose(name)
        try persist(next)
    }

    private func stopSpeech() {
        speechEpoch = UUID()
        spoken?.cancel()
        spoken = nil
        bus?.linkAudio.cancelSpeech()
    }

    func disconnected() {
        generation = UUID()
        selectionRevision = UUID()
        sendingTraining = nil
        bus?.linkAudio.training?.invalidate()
        busy.removeAll()
        creating = false
        bus?.link.sending = false
        stopSpeech()
    }

    private func reset() {
        disconnected()
        stored = nil
        scope = nil
        book = LinkChatBook()
        retired.removeAll()
    }

    private func check(_ epoch: UUID, _ client: LinkChatClient) throws {
        try Task.checkCancellation()
        guard epoch == generation, client.mux === owner?.registered, owner?.scope == scope else {
            throw LinkFailure.closed
        }
    }

    private func create(_ name: String, select: Bool, remote: Bool) async throws {
        guard !creating, let bus else { throw LinkFailure.busy }
        let api = try client()
        let epoch = generation
        let room = try book.proposed(name)
        let initial = greeting
        creating = true
        defer { if epoch == generation { creating = false } }
        if remote {
            guard await bus.confirmChat?(room.name, initial) == true else { throw RoomFailure("Not approved") }
        }
        try check(epoch, api)
        let post = LinkPost(destination: room, text: initial)
        let (_, preview) = try await api.post(post, creating: true)
        preview?.stream.cancel()
        try check(epoch, api)
        var next = book
        try next.insert(room, select: select)
        try persist(next)
    }

    private func device(message: String, thread: UUID) async throws {
        let api = try client()
        let epoch = generation
        let room = LinkDestination(name: "", id: thread)
        let key = thread.uuidString.lowercased()
        guard busy.insert(key).inserted else { throw LinkFailure.busy }
        defer { if epoch == generation { busy.remove(key) } }
        var next = book
        let creating = try next.claimDeviceChat(thread)
        if creating { try persist(next) }
        let (_, subscription) = try await api.post(LinkPost(destination: room, text: message), creating: creating)
        subscription?.stream.cancel()
        try check(epoch, api)
    }

    func send(text: String, attachment: LinkAttachment? = nil, voice: Bool = false) async throws {
        guard let bus, !bus.link.sending, bus.link.activeChat == nil else { throw LinkFailure.busy }
        let room = try destination()
        let key = room.thread ?? "Main"
        let api = try client()
        let epoch = generation
        guard busy.insert(key).inserted else { throw LinkFailure.busy }
        defer {
            if generation == epoch { busy.remove(key); bus.link.sending = false }
        }
        stopSpeech()
        let speech = speechEpoch
        let revision = selectionRevision
        let current = { [weak self, weak bus] in
            guard let self, let bus else { return false }
            return self.generation == epoch && self.selectionRevision == revision &&
                self.owner?.registered === api.mux && self.owner?.scope == self.scope &&
                bus.link.selection == room.name && bus.link.activeChat == nil
        }
        bus.link.sending = true
        let post = LinkPost(destination: room, text: text, voice: voice, attachment: attachment)
        let (receipt, channel) = try await api.post(post, creating: false, authorized: current)
        guard let channel else { throw LinkFailure.uncertain }
        defer { channel.stream.cancel() }
        try check(epoch, api)
        let turn = LinkTurn(room: room, receipt: receipt, retired: Set(retired[key] ?? []))
        let subject = text.isEmpty ? (attachment?.file == "voice_note.wav" ? cabinText("Voice note", "音声メモ") : attachment?.file ?? "") : text
        let prior = bus.priorLines(in: room.name)
        func display(_ value: LinkTurn) throws {
            try check(epoch, api)
            guard current() else { return }
            bus.lineDestination = room.name
            let user = value.ownerText?.isEmpty == false ? (value.ownerText ?? subject) : subject
            var lines = prior + [RoomLine(id: "user-" + receipt.user, speaker: .owner, text: user)]
            lines += value.rows.compactMap { row -> RoomLine? in
                guard !row.text.isEmpty else { return nil }
                return RoomLine(id: "assistant-" + row.key, speaker: .muse, text: row.text, partial: !row.final)
            }
            bus.lines = Array(lines.suffix(40))
        }
        try display(turn)
        let final: LinkTurn
        do { final = try await api.replies(turn, stream: channel, changed: display) }
        catch {
            try check(epoch, api)
            bus.notify(cabinText("The message was sent. The reply couldn’t be confirmed.",
                                 "送信済みです。返信を確認できませんでした。"))
            return
        }
        try check(epoch, api)
        retired[key] = Array(((retired[key] ?? []) + final.used).suffix(512))
        guard voice, speechEpoch == speech, current(), !bus.conditions.muted else { return }
        let playback = Task { @MainActor [weak self] in
            await api.speak(final.rows, authorized: { [weak self] in
                current() && self?.speechEpoch == speech && !bus.conditions.muted &&
                    bus.conditions.foreground && !bus.conditions.phoneBusy && !bus.conditions.inCall
            }) { bytes, text in
                await bus.linkAudio.spokenReply?(bytes, text)
            }
        }
        spoken = playback
        await withTaskCancellationHandler(operation: { await playback.value }, onCancel: { playback.cancel() })
        if speechEpoch == speech {
            spoken = nil
            if Task.isCancelled { stopSpeech() }
        }
    }
}
#endif
