import Foundation

enum LinkCommands {
    private static func validName(_ name: String) -> Bool {
        let reserved = ["system.", "file.", "device.", "link."]
        guard !name.isEmpty, name.utf8.count <= 48,
              name == "device.guide" || !reserved.contains(where: { name.hasPrefix($0) }) else { return false }
        return name.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }
    }

    static func advertise(_ commands: [String: RoomCommand]) -> [String: RoomCommand] {
        commands.filter { name, command in
            name == command.name && validName(name) && !command.description.isEmpty &&
            command.description.utf8.count <= 300 && (1...600_000).contains(command.timeoutMS) &&
            command.required.keys.allSatisfy { command.optional[$0] == nil } &&
            (Array(command.required.values) + Array(command.optional.values)).allSatisfy {
                !$0.description.isEmpty && $0.description.utf8.count <= 300
            }
        }
    }

    static func register(id: String, node: String, commands: [String: RoomCommand]) -> LinkObject {
        func fields(_ source: [String: RoomCommand.Field]) -> LinkObject {
            source.mapValues { ["type": $0.type.rawValue, "description": $0.description] }
        }
        let descriptions = advertise(commands).mapValues { command -> LinkObject in
            ["description": command.description, "timeout_ms": command.timeoutMS,
             "required": fields(command.required), "optional": fields(command.optional)]
        }
        let params: LinkObject = [
            "node_id": node, "display_name": "MusePad", "platform": "ios", "version": LinkRules.version,
            "device_family": "gadget", "model_id": "musepad-ipad", "metadata": ["model_name": "MusePad for iPad"],
            "is_wakeup_supported": false, "commands_v2": descriptions
        ]
        return ["type": "req", "method": "link.register", "id": id, "params": params]
    }

    static func accepts(_ command: RoomCommand, args: LinkObject) -> Bool {
        guard command.required.keys.allSatisfy({ args[$0] != nil }) else { return false }
        return args.allSatisfy { key, value in
            guard let field = command.required[key] ?? command.optional[key] else { return false }
            switch field.type {
            case .array:
                // Keep the advertised array type. Only widget.save accepts
                // the older comma-separated spelling of its host list.
                if command.name == "widget.save", key == "hosts" {
                    return value is [String] || value is String
                }
                return value is [Any]
            case .boolean: return LinkWire.bool(value) != nil
            case .string: return value is String
            case .object: return value is LinkObject
            case .integer: return LinkWire.integer(value) != nil
            case .number:
                return LinkWire.bool(value) == nil && (value as? NSNumber)?.doubleValue.isFinite == true
            }
        }
    }

    static func guide(_ sections: [String: String]) -> String {
        var text = """
        # MusePad
        An iPad room with a local clock, widgets and conversations. Swipe between panels or tap the character to talk. Open settings to select the next chat, review permissions and reconnect. Use chat.current to check the active destination before changing it. chat.create sends an initial message only with owner approval.
        Only registered commands can run. Some require a local decision. Keep the app visible and online. On failure, ask the owner to check permissions and reconnect in Settings before retrying. Never repeat an uncertain send.
        """
        for key in sections.keys.sorted() {
            guard let body = sections[key] else { continue }
            let extra = "\n\n" + body
            if text.utf8.count + extra.utf8.count <= 4096 { text += extra }
        }
        return text
    }
}

/// IDs are opaque and can arrive in any order. Keep exact membership for
/// the whole connection, without storing invocation data on disk. Half the
/// budget remains available while a busy connection waits for a quiet time.
struct LinkInvocationHistory {
    enum Result { case fresh, repeated, full }
    static let maxCount = 65_536
    static let maxBytes = 8 * 1_024 * 1_024
    private var keys = Set<String>()
    private var bytes = 0

    var needsRenewal: Bool { keys.count >= Self.maxCount / 2 || bytes >= Self.maxBytes / 2 }

    mutating func insert(_ key: String) -> Result {
        guard !keys.contains(key) else { return .repeated }
        let size = key.utf8.count
        guard keys.count < Self.maxCount, size <= Self.maxBytes - bytes else { return .full }
        keys.insert(key)
        bytes += size
        return .fresh
    }
}

/// Control consumption never awaits a remote action. A removal can invalidate
/// in-flight commands, including a local prompt, as soon as the record arrives.
@MainActor final class LinkControl {
    private struct Running {
        let work: Task<Void, Never>
        let expiry: Task<Void, Never>
        let ordinary: Bool
        func cancel() { work.cancel(); expiry.cancel() }
    }
    private let commands: [String: RoomCommand]
    private let availableTraining: () -> Set<String>
    private(set) var offeredTraining: Set<String> = []
    private var pendingResults = Set<String>()
    private let registrationID = UUID().uuidString
    private var stream: LinkStream?
    private var running = [String: Running]()
    private var past = LinkInvocationHistory()
    private var renewal: Task<Void, Never>?
    private var decoder = LinkRecords()
    private(set) var registered = false
    private var valid = true
    var onReady: () -> Void = {}
    /// Capture the interested call when the invocation arrives. A completion
    /// received after an asynchronous command cannot attach to a newer call.
    var onAction: (String, LinkObject) -> ((LinkObject) -> Void)? = { _, _ in nil }
    var onRemoval: () -> Void = {}
    var onCooldown: ((TimeInterval) -> Void)?
    var onRenewal: (() -> Void)?

    init(commands: [String: RoomCommand], availableTraining: @escaping () -> Set<String> = { [] }) {
        self.commands = LinkCommands.advertise(commands)
        self.availableTraining = availableTraining
    }

    /// Refresh uses a fresh connection. Preserve pending prompts, split
    /// records, active streams and unsent results before asking to reconnect.
    var idleForRegistration: Bool {
        valid && registered && running.isEmpty && pendingResults.isEmpty &&
        !decoder.hasPartialRecord && stream?.aloneAndWaiting == true
    }

    private func planRenewal() {
        guard past.needsRenewal, renewal == nil, onRenewal != nil else { return }
        renewal = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self, self.valid else { return }
                if self.idleForRegistration { self.onRenewal?() }
            }
        }
    }

    private func permits(_ name: String) -> Bool {
        !name.hasPrefix("wakeword.") || (offeredTraining.contains(name) && availableTraining().contains(name))
    }

    func run(_ mux: LinkMultiplexer, node: String) async throws {
        let rejection = LinkRejection()
        rejection.onCooldown = onCooldown
        do {
            try await register(mux, node: node, rejection: rejection)
        } catch {
            // A reset can interrupt open/write or clear buffered headers,
            // but never cancels an authenticated server deadline.
            if let cooldown = rejection.cooldown { throw cooldown }
            throw error
        }
    }

    private func register(_ mux: LinkMultiplexer, node: String, rejection: LinkRejection) async throws {
        let request = LinkRequest("/api/gadget/control", service: .gadget, method: "POST")
        let channel = try await mux.open(request, duplex: true, timeout: 20, capacity: 4_194_308,
                                         rejection: rejection)
        guard valid else { channel.cancel(); throw LinkFailure.closed }
        stream = channel
        defer { stop() }
        if let cooldown = rejection.cooldown { throw cooldown }
        // Snapshot the menu immediately before encoding. A subsequent grant
        // cannot admit anything missing from this authenticated registration.
        let available = availableTraining()
        let offered = commands.filter { !$0.key.hasPrefix("wakeword.") || available.contains($0.key) }
        offeredTraining = Set(offered.keys.filter { $0.hasPrefix("wakeword.") })
        let registration = LinkCommands.register(id: registrationID, node: node, commands: offered)
        try await channel.write(LinkRecords.encode(registration))
        let headers = try await channel.headers()
        guard headers.success else { throw LinkFailure.http(headers.status, nil) }
        try process(headers.body)
        while valid, let bytes = try await channel.data() { try process(bytes) }
        throw LinkFailure.closed
    }

    func stop() {
        valid = false
        registered = false
        renewal?.cancel()
        renewal = nil
        past = LinkInvocationHistory()
        pendingResults.removeAll()
        for task in running.values { task.cancel() }
        running.removeAll()
        stream?.cancel()
        stream = nil
    }

    private func records(_ bytes: Data) throws -> [LinkObject] {
        guard valid else { throw LinkFailure.closed }
        let values = try decoder.read(bytes)
        // A coalesced registration outcome must never hide an authenticated
        // removal or briefly grant access when the same batch revokes it.
        let removals = ["link.unpaired", "node.unpaired"]
        if values.contains(where: { record in
            removals.contains(record["method"] as? String ?? "") ||
            removals.contains(record["event"] as? String ?? "")
        }) {
            stop()
            onRemoval()
            throw LinkFailure.revoked
        }
        return values
    }

    private func process(_ bytes: Data) throws {
        for object in try records(bytes) {
            guard valid else { throw LinkFailure.closed }
            let method = object["method"] as? String
            if !registered {
                if object["id"] as? String == registrationID, object["method"] == nil {
                    guard LinkWire.validReply(object) else {
                        // Only terminal removals matter once registration
                        // fails. Buffered commands can never run on this path.
                        while let received = stream?.takeBufferedData() { _ = try records(received) }
                        throw LinkFailure.refused
                    }
                    stream?.limit(nil)
                    registered = true
                    onReady()
                }
                continue
            }
            if method == "link.invoke" { invoke(object) }
        }
    }

    private func invoke(_ record: LinkObject) {
        guard let id = record["id"] else { return }
        let key: String
        if let name = LinkWire.identifier(id, maximum: 512) { key = "s" + name }
        else if let number = LinkWire.integer(id) { key = "n" + String(number) }
        else { return }
        guard running[key] == nil, !pendingResults.contains(key) else { return }
        switch past.insert(key) {
        case .repeated: return
        case .full:
            // An uninterrupted burst consumed even the renewal reserve.
            // Refuse without side effects or forgetting an older invocation.
            send(id, key: key, error: "Device busy. Wait for a fresh connection.")
            return
        case .fresh: planRenewal()
        }
        guard let name = record["command"] as? String, let command = commands[name], permits(name) else {
            send(id, key: key, error: "Command unavailable")
            return
        }
        let params = record["params"] ?? LinkObject()
        if name == "chat.create", LinkWire.bool((params as? LinkObject)?["confirmed"]) != true {
            send(id, key: key, error: LinkChatIssue.confirmation.rawValue)
            return
        }
        if ["chat.create", "chat.switch"].contains(name), (params as? LinkObject)?["name"] as? String == nil {
            send(id, key: key, error: LinkChatIssue.invalidName.rawValue)
            return
        }
        guard let args = params as? LinkObject, LinkCommands.accepts(command, args: args),
              let budget = LinkWire.integer(record["timeout_ms"] ?? command.timeoutMS), budget > 0 else {
            send(id, key: key, error: "Invalid parameters")
            return
        }
        let ordinary = name != "device.guide"
        guard running.count < 12, !ordinary || running.values.filter({ $0.ordinary }).count < 4 else {
            send(id, key: key, error: "Device busy")
            return
        }
        let duration = min(budget, command.timeoutMS)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(duration))
        let observed = ShortcutCompletion.localArguments(name, input: args)
        let completion = observed.flatMap { onAction(name, $0) }
        let work = Task { @MainActor [weak self] in
            guard let self, self.valid, !Task.isCancelled else { return }
            do {
                guard self.permits(name) else { throw RoomFailure("Command unavailable") }
                let reply = try await command.prepare(args)
                guard !Task.isCancelled, self.valid, let active = self.running.removeValue(forKey: key) else {
                    reply.finish()
                    return
                }
                active.expiry.cancel()
                // The device action has taken place. Record that fact once,
                // independently of when the protected response can be written.
                // The full payload still needs authorization at every send.
                if let completion, let observed, reply.authorized,
                   let receipt = ShortcutCompletion.localReceipt(name, arguments: observed, result: reply.payload) {
                    completion(receipt)
                }
                self.send(id, key: key, reply: reply, deadline: deadline)
            } catch {
                guard !Task.isCancelled, self.valid, let active = self.running.removeValue(forKey: key) else { return }
                active.expiry.cancel()
                let reason = (error as? RoomFailure)?.reason ?? "Action failed"
                self.send(id, key: key, error: String(reason.prefix(180)))
            }
        }
        let expiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, self.valid, let active = self.running.removeValue(forKey: key) else { return }
            active.work.cancel()
            self.send(id, key: key, error: "Action timed out")
        }
        running[key] = Running(work: work, expiry: expiry, ordinary: ordinary)
    }

    private func send(_ id: Any, key: String, reply: RoomReply? = nil,
                      deadline: ContinuousClock.Instant? = nil, error: String? = nil) {
        var result: LinkObject = ["method": "link.result", "id": id, "ok": reply != nil]
        result["payload"] = reply?.payload
        result["error"] = error
        let failure: LinkObject = ["method": "link.result", "id": id, "ok": false, "error": "Result unavailable"]
        guard let fallback = try? LinkRecords.encode(failure) else { reply?.finish(); return }
        let encoded = try? LinkRecords.encode(result)
        pendingResults.insert(key)
        Task { @MainActor [weak self] in
            defer {
                reply?.finish()
                self?.pendingResults.remove(key)
            }
            guard let self, self.valid, let stream = self.stream else { return }
            do {
                guard let reply, reply.isProtected else {
                    try await stream.write(encoded ?? fallback)
                    return
                }
                guard let deadline, let encoded else {
                    reply.finish()
                    try await stream.write(fallback)
                    return
                }
                let allowed: () -> Bool = { [weak self, weak stream] in
                    guard let self, let stream else { return false }
                    return self.valid && self.stream === stream && stream.receiving &&
                        ContinuousClock.now < deadline && reply.authorized
                }
                do {
                    try await stream.write(encoded, revalidate: reply.revalidate, authorized: allowed)
                } catch LinkFailure.refused {
                    // A preflight refusal left the payload unsent. If the sink
                    // failed after starting a write, the mux is already closed.
                    guard self.valid, self.stream === stream, stream.receiving else { return }
                    reply.finish()
                    try await stream.write(fallback)
                }
            } catch { self.stop() }
        }
    }
}
