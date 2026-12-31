import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

struct LinkDestination: Codable, Equatable {
    let name: String
    let id: UUID?
    static let main = LinkDestination(name: "Main", id: nil)
    var thread: String? { id?.uuidString.lowercased() }

    static func isMain(_ value: String) -> Bool {
        ["main", "main chat", "メイン", "メインチャット", "主对话", "主對話"].contains(value.lowercased())
    }

    static func validLocalName(_ name: String) -> Bool {
        (1...32).contains(name.count) && name.trimmingCharacters(in: .whitespacesAndNewlines) == name
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    var valid: Bool { self == .main || (id != nil && Self.validLocalName(name)) }

    var label: String {
        guard valid else { return cabinText("Check chat settings", "保存先を確認", "检查对话设置", "檢查對話設定") }
        guard id != nil else { return cabinText("Main", "メイン", "主对话", "主對話") }
        if Self.isMain(name) { return name + cabinText(" (separate chat)", "（別の会話）", "（独立对话）", "（獨立對話）") }
        return name
    }
}

#if os(iOS)
extension RoomLinkState {
    /// A legacy side chat can share a display name with Main. Keep both
    /// identities and verify the complete list before admitting private work.
    var verifiedChatSelection: LinkDestination? {
        guard chatStorage == .ready, chatDestinations.first == .main,
              chatNames == chatDestinations.map(\.name) else { return nil }
        var names = Set<String>()
        var ids = Set<UUID>()
        for destination in chatDestinations.dropFirst() {
            guard let id = destination.id, destination.valid, ids.insert(id).inserted,
                  names.insert(destination.name).inserted else { return nil }
        }
        let next = LinkDestination(name: selection, id: selectionID)
        guard chatDestinations.contains(next) else { return nil }
        if let activeChat {
            let current = LinkDestination(name: activeChat, id: activeChatID)
            guard chatDestinations.contains(current) else { return nil }
        } else if activeChatID != nil { return nil }
        return next
    }
}
#endif

/// A one-use reservation can answer a membership question, never supply
/// a destination. The actual UUID belongs to the feature holding permission.
private enum DeviceChatMarker {
    #if canImport(CryptoKit)
    static let size = 32
    static func value(_ id: UUID) -> Data {
        Data(SHA256.hash(data: Data(id.uuidString.utf8)))
    }
    #elseif os(Linux)
    // Linux hosts only the SwiftPM test harness. Use a stable fixture tag,
    // with a distinct length that can never be accepted by an Apple build.
    static let size = 20
    static func value(_ id: UUID) -> Data {
        let label = id.uuidString
        return Data((String(label.prefix(8)) + String(label.suffix(12))).utf8)
    }
    #else
    #error("Device chat reservations require Apple CryptoKit")
    #endif
}

struct LinkChatBook: Codable {
    static let reservationLimit = 32_768
    private(set) var rooms = [LinkDestination]()
    private(set) var selected: UUID?
    private(set) var damaged = false
    private var deviceReservations = Set<Data>()
    private(set) var needsReservationMigration = false
    /// A full repair loses the reservation history. Dedicated destinations
    /// saved by other features must then be replaced before any subscription.
    private(set) var deviceChatGeneration: UUID?
    var all: [LinkDestination] { [.main] + rooms }

    private enum CodingKeys: String, CodingKey {
        case rooms, selected, damaged, deviceReservations, attemptedDeviceChats, deviceChatGeneration
    }

    init() {}

    static func replacingDamagedBook() -> Self {
        var replacement = Self()
        replacement.deviceChatGeneration = UUID()
        return replacement
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        rooms = try fields.decode([LinkDestination].self, forKey: .rooms)
        selected = try fields.decodeIfPresent(UUID.self, forKey: .selected)
        damaged = try fields.decode(Bool.self, forKey: .damaged)
        if fields.contains(.deviceChatGeneration) {
            deviceChatGeneration = try fields.decode(UUID.self, forKey: .deviceChatGeneration)
        }
        if fields.contains(.attemptedDeviceChats) {
            guard !fields.contains(.deviceReservations) else { throw LinkFailure.invalid }
            let legacy = try fields.decodeIfPresent([UUID].self, forKey: .attemptedDeviceChats) ?? []
            guard legacy.count <= 512 else { throw LinkFailure.tooLarge }
            deviceReservations = Set(legacy.map(DeviceChatMarker.value))
            guard deviceReservations.count == legacy.count else { throw LinkFailure.invalid }
            needsReservationMigration = true
        } else if fields.contains(.deviceReservations) {
            let entries = try fields.decode([Data].self, forKey: .deviceReservations)
            guard entries.count <= Self.reservationLimit,
                  entries.allSatisfy({ $0.count == DeviceChatMarker.size }) else { throw LinkFailure.invalid }
            deviceReservations = Set(entries)
            guard deviceReservations.count == entries.count else { throw LinkFailure.invalid }
        }
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(rooms, forKey: .rooms)
        try fields.encodeIfPresent(selected, forKey: .selected)
        try fields.encode(damaged, forKey: .damaged)
        try fields.encodeIfPresent(deviceChatGeneration, forKey: .deviceChatGeneration)
        if !deviceReservations.isEmpty { try fields.encode(deviceReservations, forKey: .deviceReservations) }
    }

    func serialized() throws -> Data {
        // At most 47 bytes per 32-byte Base64 marker in the protected file.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    func active() throws -> LinkDestination {
        guard !damaged, let room = all.first(where: { $0.id == selected }) else {
            throw LinkFailure.missing
        }
        return room
    }

    func proposed(_ raw: String) throws -> LinkDestination {
        _ = try active()
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard LinkDestination.validLocalName(name), !LinkDestination.isMain(name) else {
            throw LinkChatIssue.invalidName
        }
        guard !rooms.contains(where: { $0.name == name }) else { throw LinkChatIssue.duplicate }
        return LinkDestination(name: name, id: UUID())
    }

    mutating func insert(_ room: LinkDestination, select: Bool) throws {
        guard let id = room.id, !deviceReservations.contains(DeviceChatMarker.value(id)),
              !rooms.contains(where: { $0.id == id }),
              try proposed(room.name).name == room.name else { throw LinkFailure.invalid }
        rooms.append(room)
        if select { selected = room.id }
    }

    /// An old ID must never regain the 404 creation exception. Existing
    /// dedicated conversations still work when no new marker would fit.
    private func newReservation(_ id: UUID) throws -> Data? {
        _ = try active()
        guard !rooms.contains(where: { $0.id == id }) else { throw LinkFailure.invalid }
        let marker = DeviceChatMarker.value(id)
        guard !deviceReservations.contains(marker) else { return nil }
        guard deviceReservations.count < Self.reservationLimit else { throw LinkFailure.tooLarge }
        return marker
    }

    func needsDeviceChat(_ id: UUID) throws -> Bool { try newReservation(id) != nil }

    mutating func claimDeviceChat(_ id: UUID) throws -> Bool {
        guard let marker = try newReservation(id) else { return false }
        deviceReservations.insert(marker)
        return true
    }

    mutating func choose(_ name: String) throws {
        _ = try active()
        guard LinkDestination.validLocalName(name) else { throw LinkChatIssue.invalidName }
        if let room = rooms.first(where: { $0.name == name }) { selected = room.id }
        else if LinkDestination.isMain(name) { selected = nil }
        else { throw LinkChatIssue.unknown }
    }

    mutating func choose(destination: LinkDestination) throws {
        _ = try active()
        guard all.contains(destination) else { throw LinkChatIssue.unknown }
        selected = destination.id
    }

    /// One-use attempts for notices and updates stay with the old pairing.
    func transferable() throws -> Data {
        _ = try active()
        var copy = self
        copy.deviceReservations = []
        copy.deviceChatGeneration = nil
        let data = try copy.serialized()
        guard !Self.restore(data).damaged else { throw LinkChatIssue.invalidChats }
        return data
    }

    private static func records(_ data: Data) -> Self? {
        guard let saved = try? JSONDecoder().decode(Self.self, from: data), !saved.damaged else { return nil }
        var names = Set<String>()
        var ids = Set<UUID>()
        for room in saved.rooms {
            guard let id = room.id, ids.insert(id).inserted, names.insert(room.name).inserted,
                  !saved.deviceReservations.contains(DeviceChatMarker.value(id)),
                  LinkDestination.validLocalName(room.name) else { return nil }
        }
        return saved
    }

    static func restore(_ data: Data) -> LinkChatBook {
        if let saved = records(data), (try? saved.active()) != nil { return saved }
        var invalid = LinkChatBook()
        invalid.damaged = true
        return invalid
    }

    /// Preserve all validated names and one-time device reservations when
    /// only the selected UUID has gone missing. Never used for normal loading.
    static func resettingUnknownSelection(_ data: Data) -> Self? {
        guard var saved = records(data), (try? saved.active()) == nil else { return nil }
        saved.selected = nil
        saved.needsReservationMigration = false
        return saved
    }
}

struct LinkAttachment {
    let file: String?
    let mime: String
    let bytes: Data

    func item() throws -> LinkObject {
        guard (1...2_097_152).contains(bytes.count) else { throw LinkFailure.tooLarge }
        let image = ["image/png", "image/jpeg", "image/webp", "image/gif"].contains(mime)
        guard LinkTransferFile.validType(mime) else {
            throw LinkFailure.invalid
        }
        var object: LinkObject = ["type": image ? "image" : "file", "mime_type": mime,
                                  "data_base64": bytes.base64EncodedString()]
        if let file {
            guard !file.isEmpty, file.utf8.count <= 255, file.rangeOfCharacter(from: .controlCharacters) == nil,
                  !file.contains("/"), !file.contains("\\") else { throw LinkFailure.invalid }
            object["filename"] = file
        } else if !image { throw LinkFailure.invalid }
        return object
    }
}

struct LinkPost {
    let destination: LinkDestination
    let text: String
    var voice = false
    var attachment: LinkAttachment?

    // A 2xx envelope can carry a message ID and still decline the post.
    // Keep that decision identical for ordinary turns and reference files.
    static func accepted(_ value: LinkObject) -> Bool {
        let status = (value["status"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return LinkWire.validReply(value) &&
            (value["success"] == nil || LinkWire.bool(value["success"]) == true) &&
            (value["accepted"] == nil || LinkWire.bool(value["accepted"]) == true) &&
            !["error", "failed", "failure", "rejected", "denied", "declined", "cancelled", "canceled"].contains(status)
    }

    func request(node: String) throws -> LinkRequest {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachment != nil,
              text.utf8.count <= 65_536 else { throw LinkFailure.invalid }
        var json: LinkObject = ["message": text, "output_modality": voice ? "voice" : "text", "device_id": node]
        json["session_id"] = destination.thread
        if let attachment {
            var items = [LinkObject]()
            if !text.isEmpty { items.append(["type": "text", "text": text]) }
            items.append(try attachment.item())
            json["items"] = items
        }
        return try .post("/chat/stream", json: json)
    }
}

struct LinkReceipt {
    let user: String
    let ids: Set<String>
    let session: String?

    init(_ object: LinkObject, destination: LinkDestination) throws {
        let value = object["result"] as? LinkObject ?? object
        guard let user = LinkWire.identifier(value["message_id"], maximum: 512) else {
            throw LinkFailure.uncertain
        }
        // The result supplies the receipt. Routing or error fields elsewhere
        // on the response must not contradict that receipt.
        let received = value["session_id"] as? String
        func consistent(_ envelope: LinkObject) -> Bool {
            guard LinkPost.accepted(envelope) else { return false }
            if let raw = envelope["is_thread"], LinkWire.bool(raw) != (destination.id != nil) {
                return false
            }
            guard let session = envelope["session_id"] else { return true }
            if let thread = destination.thread { return session as? String == thread }
            if session is NSNull { return true }
            guard let named = session as? String else { return false }
            return named.isEmpty || named == "main" || named == received
        }
        guard consistent(object) else { throw LinkFailure.uncertain }
        for key in ["result", "payload"] {
            if let nested = object[key] as? LinkObject {
                guard consistent(nested) else { throw LinkFailure.uncertain }
            } else if LinkWire.bool(object[key]) == false { throw LinkFailure.uncertain }
        }
        var ids: Set<String> = [user]
        if let alt = LinkWire.identifier(value["reply_to_message_id"], maximum: 512) { ids.insert(alt) }
        if let thread = destination.thread {
            guard received == thread, LinkWire.bool(value["is_thread"]) == true else { throw LinkFailure.uncertain }
        } else if LinkWire.bool(value["is_thread"]) == true ||
                    (received != nil && received != "" && received != "main" && LinkWire.bool(value["is_thread"]) != false) {
            throw LinkFailure.uncertain
        }
        self.ids = ids
        self.user = user
        session = received
    }
}

enum LinkCaption {
    static func clean(_ raw: String, limit: Int = 65_536) -> String {
        var output = ""
        var remaining = raw[...]
        while let marker = remaining.range(of: "[[hatch_widget:") {
            output += remaining[..<marker.lowerBound]
            guard let end = remaining[marker.upperBound...].range(of: "]]") else {
                remaining = ""
                break
            }
            remaining = remaining[end.upperBound...]
        }
        output += remaining
        // A stream can stop in the middle of the marker name. Never display
        // that prefix, even when no colon or closing brackets have arrived.
        if let marker = output.range(of: "[[", options: .backwards),
           "[[hatch_widget:".hasPrefix(output[marker.lowerBound...]) {
            output.removeSubrange(marker.lowerBound...)
        }
        var result = ""
        for scalar in output.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar), ![9, 10, 13].contains(scalar.value) { continue }
            guard result.utf8.count + scalar.utf8.count <= limit else { break }
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    static func readable(_ raw: String) -> String {
        clean(raw).replacingOccurrences(of: "**", with: "")
            .components(separatedBy: .newlines)
            .filter { $0.rangeOfCharacter(from: .alphanumerics) != nil }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func canonical(_ id: String) -> String {
        let prefix = "assistant-msg-"
        return id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : id
    }

    static func hidden(_ row: LinkObject) -> Bool {
        let metadata = row["metadata"] as? LinkObject
        return LinkWire.bool(metadata?["is_commentary"]) == true || LinkWire.bool(row["is_commentary"]) == true ||
            LinkWire.bool(metadata?["is_private"]) == true || LinkWire.bool(row["is_private"]) == true ||
            row["recipient"] as? String == "commentary" ||
            row["channel"] as? String == "commentary" || row["to"] as? String == "commentary"
    }

    static func concealed(_ row: LinkObject, id: String) -> Bool {
        if hidden(row) { return true }
        guard let transcript = row["transcript"] as? LinkObject,
              let messages = transcript["messages"] as? [LinkObject] else { return false }
        return messages.contains { message in
            message["role"] as? String == "assistant" &&
                canonical(message["id"] as? String ?? "") == canonical(id) && hidden(message)
        }
    }

    private static func content(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        guard let array = value as? [LinkObject] else { return nil }
        return array.compactMap { item -> String? in
            guard !hidden(item), ["text", "output_text"].contains(item["type"] as? String ?? "text") else { return nil }
            return item["text"] as? String
        }.joined()
    }

    static func final(_ row: LinkObject, id: String) -> String? {
        if concealed(row, id: id) { return "" }
        if let text = row["display_text"] as? String { return text }
        if let text = row["transcript"] as? String { return text }
        if let transcript = row["transcript"] as? LinkObject, let rows = transcript["messages"] as? [LinkObject],
           let match = rows.first(where: {
               canonical($0["id"] as? String ?? "") == canonical(id) && $0["role"] as? String == "assistant"
           }) {
            return hidden(match) ? "" : content(match["content"])
        }
        return content(row["content"])
    }
}

struct LinkChatEvent {
    let name: String
    let payload: LinkObject
    let message: String?
    let parent: String?
    let task: String?
    let seq: Int?
    let session: String?
    let threaded: Bool?
    let earliestMS: Int?
    let commentary: Bool

    var assistant: Bool {
        ["delta.message_start", "delta.text_append", "delta.message_done", "message.assistant"].contains(name)
    }

    var final: Bool {
        name == "delta.message_done" ||
            (name == "message.assistant" && LinkWire.bool(payload["display_text_ready"]) != false)
    }

    init?(_ line: Data) {
        guard let value = try? LinkWire.object(line), value["type"] as? String == "event",
              let name = value["event"] as? String, let body = value["payload"] as? LinkObject else { return nil }
        let outer = value["session_id"] as? String, inner = body["session_id"] as? String
        if value["session_id"] != nil, body["session_id"] != nil, inner != outer { return nil }
        var earliest: Int?
        for fields in [value, body] {
            if let raw = fields["session_id"], !(raw is String || raw is NSNull) { return nil }
            if let raw = fields["is_thread"], LinkWire.bool(raw) == nil { return nil }
            for key in ["ts_ms", "created_at_ms", "timestamp_ms"] {
                guard let raw = fields[key] else { continue }
                earliest = min(earliest ?? Int.max, LinkWire.integer(raw) ?? Int.min)
            }
        }
        let outerThread = LinkWire.bool(value["is_thread"])
        let innerThread = LinkWire.bool(body["is_thread"])
        if let outerThread, let innerThread, outerThread != innerThread { return nil }
        self.session = inner ?? outer
        self.threaded = innerThread ?? outerThread
        self.earliestMS = earliest
        self.name = name
        payload = body
        let server = LinkWire.identifier(body["message_id"] ?? value["message_id"] ?? body["id"], maximum: 512)
        message = server
        commentary = LinkCaption.hidden(value) || LinkCaption.concealed(body, id: server ?? "")
        let reference: Any?
        if let reply = body["reply_to_message_id"], !(reply is NSNull) { reference = reply }
        else { reference = body["parent_message_id"] }
        parent = LinkWire.identifier(reference, maximum: 512).map(LinkCaption.canonical)
        if reference != nil && !(reference is NSNull) && parent == nil { return nil }
        task = LinkWire.identifier(body["task_id"], maximum: 512)
        seq = LinkWire.integer(body["seq"] ?? value["seq"])
    }

    /// Only meaningful after matches() has checked the destination.
    var explicitlyRouted: Bool { threaded == false || session?.isEmpty == false }

    func matches(_ destination: LinkDestination, accepted: String? = nil) -> Bool {
        if let thread = destination.thread { return session == thread && threaded != false }
        guard threaded != true else { return false }
        return session == nil || session == "" || session == "main" || session == accepted
    }
}

/// Opaque references observed during earlier consultations. A server
/// may omit a side route on the persistent alias of a live reply. An
/// explicit Main route still distinguishes a different chat's same ID.
struct LinkConsultationFilter {
    private let same: Set<LinkTurn.Reference>
    private let sides: Set<LinkTurn.Reference>
    private(set) var incompleteSides: Bool
    private var aliases = Set<LinkTurn.Reference>()
    private(set) var learned = [LinkTurn.Reference]()

    init(same: Set<LinkTurn.Reference> = [], sides: Set<LinkTurn.Reference> = [], incompleteSides: Bool = false) {
        self.same = same
        self.sides = sides
        self.incompleteSides = incompleteSides
    }

    func previous(_ event: LinkChatEvent, id: String) -> Bool {
        same.contains(.message(id)) || event.task.map { same.contains(.task($0)) } == true
    }

    mutating func fromSide(_ event: LinkChatEvent, id: String?, accepted: String? = nil) throws -> Bool {
        // A known private reply can acquire its task on a later, explicitly
        // routed side packet. Only a positive Main route disambiguates it.
        guard !sides.isEmpty, !event.explicitlyRouted || !event.matches(.main, accepted: accepted)
        else { return false }
        let keys = [id.map(LinkTurn.Reference.message), event.task.map(LinkTurn.Reference.task)].compactMap { $0 }
        guard keys.contains(where: { sides.contains($0) || aliases.contains($0) }) else { return false }
        // A late alias may be the first packet to identify the task. Its
        // siblings and their taskless suffixes must stay out of this stream.
        for key in keys where !sides.contains(key) && !aliases.contains(key) {
            guard aliases.count < 512 else {
                incompleteSides = true
                throw LinkFailure.tooLarge
            }
            aliases.insert(key)
            learned.append(key)
        }
        return true
    }
}

/// A side message may declare its route on its first packet only. After
/// observing a foreign ID, an unaddressed suffix or persistent alias cannot
/// be attributed to Main. Explicit Main rows still stand on their own.
struct LinkChatRouting {
    private var foreign = Set<String>()

    mutating func permits(_ event: LinkChatEvent, in destination: LinkDestination,
                          accepted: String? = nil) throws -> Bool {
        let matches = event.matches(destination, accepted: accepted)
        guard destination.id == nil, event.assistant, let message = event.message else { return matches }
        let key = LinkCaption.canonical(message)
        if !matches {
            guard foreign.count < 512 || foreign.contains(key) else { throw LinkFailure.tooLarge }
            foreign.insert(key)
            return false
        }
        return !foreign.contains(key) || event.explicitlyRouted
    }
}

/// Visibility belongs to a logical message, even if later packets omit
/// metadata or change from the live ID to the persistent server ID.
struct LinkChatVisibility {
    private var hidden = Set<String>()

    mutating func excludes(_ event: LinkChatEvent) throws -> Bool {
        guard event.assistant, let server = event.message else { return false }
        let key = LinkCaption.canonical(server)
        if hidden.contains(key) { return true }
        guard event.commentary else { return false }
        guard hidden.count < 512 else { throw LinkFailure.tooLarge }
        hidden.insert(key)
        return true
    }
}

struct LinkChatRow: Equatable {
    let key: String
    var server: String
    var text: String
    var final: Bool
}

/// Session-scoped event reducer. Parentless shared-chat replies follow the
/// most recent user boundary. Explicit ancestry can continue across boundaries.
struct LinkTurn {
    let room: LinkDestination
    let receipt: LinkReceipt
    enum Reference: Hashable {
        case message(String), task(String)

        var byteCount: Int {
            switch self {
            case .message(let id), .task(let id): return id.utf8.count
            }
        }
    }
    private var retired: Set<Reference>
    private let requiresProof: Bool
    private(set) var consultations: LinkConsultationFilter
    private(set) var trackingIncomplete = false
    private var matchesUser: Bool?
    private var routing = LinkChatRouting()
    private var visibility = LinkChatVisibility()
    private var foreign = Set<Reference>()
    private var silentCompletion = false
    private var known: Set<String>
    private var activeTasks = Set<String>()
    private var sequences = [String: Int]()
    private var live = [String: String]()
    private var terminal = false
    private(set) var changed = Date()
    private(set) var ownerText: String?
    private(set) var rows = [LinkChatRow]()
    private(set) var used: [Reference] = []
    private var tracked = Set<Reference>()

    private func belongsToTurn(_ reference: Reference) -> Bool {
        tracked.contains(reference) && !foreign.contains(reference)
    }

    // Count excluded replies in the same bounded set. A persistent row may
    // omit its parent and task, even when repeated in a later subscription.
    private mutating func track(_ reference: Reference, excluded: Bool = false) throws {
        if excluded { foreign.insert(reference) } else { foreign.remove(reference) }
        guard tracked.insert(reference).inserted else { return }
        guard used.count < 512 else {
            trackingIncomplete = true
            throw LinkFailure.tooLarge
        }
        used.append(reference)
    }

    init(room: LinkDestination, receipt: LinkReceipt, retired: Set<Reference> = [],
         requiresProof: Bool = false, consultations: LinkConsultationFilter = .init()) {
        self.room = room
        self.receipt = receipt
        self.retired = retired
        self.requiresProof = requiresProof
        self.consultations = consultations
        known = Set(receipt.ids.map(LinkCaption.canonical))
    }

    mutating func receive(_ event: LinkChatEvent, now: Date = Date()) throws {
        let id = event.message.map(LinkCaption.canonical)
        let body = event.payload
        let status = event.name == "task.status" || event.name == "agent.status"
        if event.assistant || status {
            if try consultations.fromSide(event, id: id, accepted: receipt.session) { return }
            // Even a matching ID can name a previous reply when the side
            // history is full. Require a route or explicit ancestry.
            if consultations.incompleteSides && !event.explicitlyRouted && event.parent == nil { return }
        }
        guard try routing.permits(event, in: room, accepted: receipt.session) else { return }
        if event.name != "message.user" {
            if let id, retired.contains(.message(id)) {
                // A persistent alias can be the first packet to name an
                // old task. Its other rows and failure must stay outside
                // this turn. Do not disown a proven local task on replay.
                if event.assistant || status, let task = event.task,
                   !retired.contains(.task(task)), !belongsToTurn(.task(task)) {
                    try track(.task(task), excluded: true)
                }
                return
            }
            if let task = event.task, retired.contains(.task(task)) {
                // Later fragments often omit the task. Bind its replayed
                // message alias now, even when this packet has no text.
                if event.assistant, let id {
                    retired.insert(.message(id))
                    try track(.message(id), excluded: true)
                    known.remove(id)
                    live[id] = nil
                    rows.removeAll { $0.key == id }
                }
                return
            }
        }
        // A late visibility or ancestry marker still applies to later
        // fragments. Sequence numbers order the actual text and status.
        let hidden = try visibility.excludes(event)
        if event.assistant || status {
            let currentMessage = id.map { belongsToTurn(.message($0)) } == true
            let currentTask = event.task.map { belongsToTurn(.task($0)) } == true
            let otherTask = event.task.map { foreign.contains(.task($0)) } == true
            let otherMessage = id.map { foreign.contains(.message($0)) } == true
            // An author boundary may change between a live start and the
            // final row. Preserve existing local corrections and task ends.
            let implicitOther = (matchesUser == false || otherTask) && !(event.assistant ? currentMessage : currentTask)
            let other = event.parent.map { !known.contains($0) } ?? (otherMessage || implicitOther)
            if other, let task = event.task, !currentTask { try track(.task(task), excluded: true) }
            if event.assistant, let id {
                if other {
                    try track(.message(id), excluded: true)
                    known.remove(id)
                }
                if hidden || other {
                    live[id] = nil
                    rows.removeAll { $0.key == id }
                }
            }
            if other || (status && otherTask) { return }
        }
        let lane = event.name.hasPrefix("delta.") ? "live" : event.name
        if let seq = event.seq, let previous = sequences[lane], seq <= previous { return }
        if event.name == "message.user" {
            sequences[lane] = event.seq ?? sequences[lane]
            guard let author = event.message else { matchesUser = false; return }
            matchesUser = receipt.ids.contains(author)
            if matchesUser == true {
                if requiresProof, let task = event.task,
                   !retired.contains(.task(task)), !foreign.contains(.task(task)) {
                    known.insert(task)
                    try track(.task(task))
                }
                ownerText = LinkCaption.final(body, id: author).map { LinkCaption.clean($0) }
                changed = now
            }
            return
        }
        // A dedicated subscription may omit the initial owner row. After any
        // author change, neither an implicit side chat nor a shared task ID
        // proves that a new parentless answer belongs to the local sender.
        // After an interrupted private request, an unaddressed reply may
        // arrive even after the next owner row in Main. Require ancestry
        // there too. Explicit replies, their fragments and siblings of a
        // proved task still work, as in a side chat with incomplete history.
        let boundary = !requiresProof && (matchesUser ?? (room.id != nil))
        let continuation = id.map { belongsToTurn(.message($0)) } == true
        let relatedTask = event.task.map { belongsToTurn(.task($0)) } == true
        let attributable = event.parent.map { known.contains($0) } ??
            (boundary || continuation || (relatedTask && (!event.assistant || matchesUser != false)))
        guard attributable else { return }
        if let seq = event.seq, sequences.count < 24 { sequences[lane] = seq }
        if status {
            let key = event.task ?? event.name
            if event.task != nil { known.insert(key); try track(.task(key)) }
            let values = ["status", "activity_code", "activity_text"].compactMap { body[$0] as? String }
                .map { $0.lowercased() }
            let failed = ["failed", "errored", "cancelled", "canceled"]
            if values.contains(where: failed.contains) { throw LinkFailure.refused }
            if values.contains("completed") {
                activeTasks.remove(key)
                terminal = true
            } else if values.contains(where: { !["", "idle", "online"].contains($0) }) {
                activeTasks.insert(key)
                terminal = false
            } else {
                activeTasks.remove(key)
            }
            changed = now
            return
        }
        guard let id, !id.isEmpty, let server = event.message, event.assistant else { return }
        known.insert(id)
        try track(.message(id))
        if let task = event.task, !foreign.contains(.task(task)) { try track(.task(task)) }
        if hidden {
            if event.final { silentCompletion = true; changed = now }
            return
        }
        let index = rows.firstIndex { $0.key == id }
        if let index, rows[index].final, event.name != "message.assistant" { return }
        if let index, rows[index].final, LinkWire.bool(body["display_text_ready"]) == false { return }
        let final = event.final
        var raw = live[id] ?? index.map { rows[$0].text } ?? ""
        if event.name == "delta.text_append" { raw += body["text"] as? String ?? "" }
        else if let text = LinkCaption.final(body, id: server) { raw = text }
        guard raw.utf8.count <= 65_536, rows.count < 128 || index != nil else { throw LinkFailure.tooLarge }
        live[id] = final ? nil : raw
        let row = LinkChatRow(key: id, server: server, text: LinkCaption.clean(raw), final: final)
        if let index { rows[index] = row } else { rows.append(row) }
        changed = now
    }

    var settles: Date? {
        guard activeTasks.isEmpty, rows.allSatisfy(\.final), terminal || silentCompletion || !rows.isEmpty else { return nil }
        return changed.addingTimeInterval(terminal ? 0.8 : 3)
    }
}
