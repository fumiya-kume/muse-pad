import Foundation

/// One instance per owner and VM. Each turn takes a fixed snapshot so its
/// own persistent corrections can still replace live text. The next turn
/// sees even the last partial batch delivered before cancellation or loss.
@MainActor final class LinkChatReplay {
    private struct Chat {
        var retired = Set<LinkTurn.Reference>()
        var consulted = Set<LinkTurn.Reference>()
        var requiresProof = false
    }
    private var chats = [UUID?: Chat]()
    private var untracked = false
    private var interruptedMain = false
    private var consultedSides = Set<LinkTurn.Reference>()
    private var incompleteSides = false
    private var remainingCount: Int
    private var remainingBytes: Int

    init(referenceLimit: Int = 32_768, byteLimit: Int = 4_194_304) {
        remainingCount = max(0, min(32_768, referenceLimit))
        remainingBytes = max(0, min(4_194_304, byteLimit))
    }

    func consultationFilter(for room: LinkDestination) -> LinkConsultationFilter {
        LinkConsultationFilter(same: chats[room.id]?.consulted ?? [],
                               sides: room.id == nil ? consultedSides : [],
                               incompleteSides: room.id == nil && incompleteSides)
    }

    func turn(_ room: LinkDestination, receipt: LinkReceipt) -> LinkTurn {
        let history = chats[room.id]
        let requireProof = room.id == nil ? interruptedMain : (history?.requiresProof ?? untracked)
        return LinkTurn(room: room, receipt: receipt, retired: history?.retired ?? [],
                        requiresProof: requireProof, consultations: consultationFilter(for: room))
    }

    /// A later subscription must not treat an unattributed private reply
    /// from an interrupted request as the answer to an ordinary message.
    fileprivate func incompleteConsultation(_ destination: LinkDestination) {
        guard let id = destination.id else { interruptedMain = true; return }
        if chats[id] == nil {
            guard remainingCount > 0 else { untracked = true; return }
            remainingCount -= 1
            chats[id] = Chat()
        }
        requireProof(for: id)
    }

    /// The reply can be shown to the owner even if retaining its opaque
    /// IDs would exceed the replay budget. Do not trust implicit replies
    /// in that chat if we can no longer suppress its repeated rows.
    fileprivate func completedConsultation(_ destination: LinkDestination) {
        if destination.id == nil, chats[nil]?.requiresProof ?? untracked { interruptedMain = true }
    }

    private func reserve(_ reference: LinkTurn.Reference) -> Bool {
        let size = reference.byteCount
        guard remainingCount > 0, remainingBytes >= size else { return false }
        remainingCount -= 1
        remainingBytes -= size
        return true
    }

    /// Keep bindings learned on a later subscription in the same bounded
    /// owner history. They indicate another route, not retired Main rows.
    func rememberAliases(_ filter: LinkConsultationFilter, after offset: inout Int) {
        if filter.incompleteSides { incompleteSides = true }
        guard offset < filter.learned.count else { return }
        defer { offset = filter.learned.count }
        for reference in filter.learned.dropFirst(offset) where !consultedSides.contains(reference) {
            guard reserve(reference) else { incompleteSides = true; return }
            consultedSides.insert(reference)
        }
    }

    fileprivate func remember(_ turn: LinkTurn, from offset: Int, consultation: Bool) {
        let key = turn.room.id
        // A previous interruption can require ancestry in this chat. We
        // still need to identify this consultation on a later Main stream.
        guard consultation || !(chats[key]?.requiresProof ?? untracked) else { return }
        for reference in turn.used.dropFirst(offset) {
            if chats[key]?.retired.contains(reference) != true {
                guard reserve(reference) else {
                    if consultation && key != nil { incompleteSides = true }
                    requireProof(for: key)
                    return
                }
                chats[key, default: Chat()].retired.insert(reference)
            }
            // These indexes contain only references charged to the same
            // bounded history above. They never include message bodies.
            if consultation {
                chats[key]?.consulted.insert(reference)
                if key != nil { consultedSides.insert(reference) }
            }
        }
        if turn.trackingIncomplete {
            if consultation && key != nil { incompleteSides = true }
            requireProof(for: key)
        }
    }

    // Never turn a forgotten ID into a new answer. Once a chat has an
    // incomplete history, require current ancestry for its implicit replies.
    // Unknown chats share one fallback flag so even the room list is bounded.
    private func requireProof(for key: UUID?) {
        if chats[key] == nil { untracked = true }
        else { chats[key]?.requiresProof = true }
    }
}

/// The request is single-use even if a service reconnects while the
/// owner is deciding what to do about an unconfirmed delivery.
enum LinkConsultationOutcome: Equatable {
    case notSent
    case unconfirmed
    case accepted(String?)
}

@MainActor final class LinkConsultation {
    let owner: String
    let destination: LinkDestination
    private let text: String
    private let visible: @MainActor () -> Bool
    private(set) var outcome = LinkConsultationOutcome.notSent
    private var used = false
    private var revoked = false

    init(owner: String, destination: LinkDestination, text: String,
         visible: @escaping @MainActor () -> Bool) {
        self.owner = owner
        self.destination = destination
        self.text = text
        self.visible = visible
    }

    func cancel() { revoked = true }
    var permitted: Bool {
        if !revoked && !visible() { revoked = true }
        return !revoked && !Task.isCancelled
    }

    /// There is no attachment, spoken output, automatic retry, room transcript
    /// or notification. Only opaque replay identifiers join the shared filter.
    func deliver(using client: LinkChatClient, replay: LinkChatReplay,
                 authorized: @escaping @MainActor () -> Bool) async {
        guard !used else { return }
        used = true
        let allowed = { [weak self] in
            guard let self, self.permitted, authorized() else { return false }
            return true
        }
        guard !owner.isEmpty, destination.valid, allowed() else { return }
        let admission = LinkMultiplexer.Admission { [weak self] in
            try LinkMultiplexer.Admission.atHandoff { current in
                guard let self, current(), allowed() else { throw LinkFailure.refused }
                self.outcome = .unconfirmed
            }
        }
        let post = LinkPost(destination: destination, text: text)
        do {
            let (receipt, source) = try await client.post(post, creating: false, authorized: allowed,
                                                          admission: admission)
            outcome = .accepted(nil)
            guard let source else { replay.incompleteConsultation(destination); return }
            defer { source.stream.cancel() }
            guard allowed() else { throw CancellationError() }
            let start = replay.turn(destination, receipt: receipt)
            let result = try await client.replies(start, stream: source, replay: replay, consultation: true) { _ in
                guard allowed() else { throw CancellationError() }
            }
            guard allowed() else { throw CancellationError() }
            let reply = result.rows.filter(\.final).map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
            if reply.isEmpty { replay.incompleteConsultation(destination) }
            else {
                replay.completedConsultation(destination)
                outcome = .accepted(reply)
            }
        } catch {
            if admission.started { replay.incompleteConsultation(destination) }
        }
    }
}

/// Timeouts, conflicts and server errors can follow successful delivery.
/// Only these explicit rejections on the POST stream permit another attempt.
enum LinkDevicePost {
    /// A negative application receipt, distinct from an HTTP failure.
    struct Declined: Error {
        let retryAfter: TimeInterval?
        fileprivate init(_ delay: TimeInterval?) {
            retryAfter = delay.map { min(3600, max(30, $0)) }
        }
    }

    /// Track only this POST and only enough data for an unambiguous refusal.
    /// Never let a header alone overrule contradictory evidence in the body.
    @MainActor fileprivate final class Response {
        private var reply: LinkReply?
        private var complete = false
        private var invalid = false

        func observe(_ frame: LinkFrame) {
            guard !invalid else { return }
            switch frame {
            case .reply(let value, let end) where reply == nil && value.body.count <= 4096:
                reply = value
                complete = end
            case .chunk(let bytes, let end):
                guard let count = reply?.body.count, count + bytes.count <= 4096 else {
                    invalid = true
                    return
                }
                reply?.body.append(bytes)
                complete = end
            default: invalid = true
            }
        }

        func rejection(_ marker: LinkRejection) -> Error? {
            guard !invalid, let reply, consistentHeaders(reply) else { return nil }
            let http = marker.status == reply.status && LinkDevicePost.wasRejected(reply.status)
            // An authenticated HTTP refusal can outlive the connection. A
            // 2xx application refusal always needs a complete response.
            let kind = classify(reply.body)
            if http, kind == .empty || (complete && (kind == .declined || kind == .negative)) {
                return marker.cooldown ?? LinkFailure.http(reply.status, nil)
            }
            // Created, Accepted and partial responses cannot establish
            // non-delivery even when the application object says otherwise.
            guard reply.status == 200, complete, kind == .declined else { return nil }
            do {
                guard let raw = try reply.header("Retry-After") else { return Declined(nil) }
                guard let delay = LinkRetryAfter.parse(raw, responseDate: try reply.header("Date")) else {
                    return nil
                }
                return Declined(delay)
            } catch { return nil }
        }

        private func consistentHeaders(_ reply: LinkReply) -> Bool {
            for (name, _) in reply.headers {
                let field = name.lowercased().replacingOccurrences(of: "_", with: "-")
                if ["location", "content-location", "content-range", "message-id", "x-message-id",
                    "reply-to-message-id", "x-reply-to-message-id"].contains(field) { return false }
            }
            do {
                if let length = try reply.header("Content-Length") {
                    let digits = length.trimmingCharacters(in: .whitespaces)
                    guard digits.utf8.allSatisfy({ (48...57).contains($0) }),
                          Int(digits) == reply.body.count else { return false }
                }
                if !reply.body.isEmpty, let encoding = try reply.header("Content-Encoding"),
                   encoding.lowercased() != "identity" { return false }
                if !reply.body.isEmpty, let raw = try reply.header("Content-Type") {
                    let type = raw.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased()
                    guard type == "application/json" || type.hasSuffix("+json") else { return false }
                }
            } catch { return false }
            return true
        }

        private enum Body { case empty, declined, negative, unknown }

        private func classify(_ data: Data) -> Body {
            if data.isEmpty { return .empty }
            // Permit only a single recognized field, optionally in result.
            // Round-trip the exact tokens to reject duplicate keys, trailing
            // commas and any data a permissive JSON decoder might ignore.
            guard let object = try? LinkWire.object(data), object.count <= 1,
                  let encoded = try? LinkWire.encode(object),
                  data.filter({ ![9, 10, 13, 32].contains($0) }) == encoded else { return .unknown }
            if object.isEmpty { return .empty }
            let decision = object["result"] as? LinkObject ?? object
            guard decision.count == 1 else { return .unknown }
            if LinkWire.bool(decision["accepted"]) == false { return .declined }
            if let status = decision["status"] as? String,
               ["rejected", "denied", "declined"].contains(status) { return .declined }
            // These error fields alone prove nothing about delivery on a
            // 2xx response. They can accompany an explicit HTTP refusal.
            if LinkWire.bool(decision["ok"]) == false || LinkWire.bool(decision["success"]) == false {
                return .negative
            }
            if let error = decision["error"] as? String,
               ["forbidden", "unauthorized", "denied", "not_found", "gone", "rate_limited"].contains(error) {
                return .negative
            }
            return .unknown
        }
    }

    static func wasRejected(_ status: Int) -> Bool {
        switch status {
        case 400, 401, 403, 404, 405, 410, 413, 415, 422, 429: return true
        default: return false
        }
    }
}

/// Only a completed, empty rejection on the initial POST can provide this
/// local explanation. A receipt with conflicting evidence stays uncertain.
struct LinkGreetingRefusal: Error {}

/// Only a validated, matching receipt can establish that the greeting
/// arrived even though this iPad can no longer save the destination.
private struct LinkGreetingSaveFailure: Error {}

@MainActor struct LinkChatClient {
    let mux: LinkMultiplexer
    let node: String
    var history: LinkChatReplay? = nil

    struct Subscription {
        let stream: LinkStream
        let initial: Data
    }

    func subscribe(_ destination: LinkDestination, authorized: (() -> Bool)? = nil) async throws -> Subscription {
        var object = LinkObject()
        object["session_id"] = destination.thread
        let request = try LinkRequest.post("/chat/subscribe", json: object, headers: [("Accept", "application/x-ndjson")])
        let rejection = LinkRejection()
        var channel: LinkStream?
        do {
            let stream = try await mux.open(request, timeout: 60, capacity: 524_288,
                                            rejection: rejection, authorized: authorized)
            channel = stream
            let reply = try await stream.headers()
            guard reply.success else { throw LinkFailure.http(reply.status, nil) }
            guard stream.receiving else { throw LinkFailure.closed }
            stream.limit(nil)
            return Subscription(stream: stream, initial: reply.body)
        } catch {
            channel?.cancel()
            // Preserve the delay even if this subscription closed
            // immediately after the service sent its headers.
            if let cooldown = rejection.cooldown { throw cooldown }
            throw error
        }
    }

    /// Responses may precede their receipt. The stream retains up to 512 KiB in
    /// order, without dispatching any events before the matching IDs are known.
    func post(_ post: LinkPost, creating: Bool, authorized: (() -> Bool)? = nil,
              uploadAllowed: (() -> Bool)? = nil, admission: LinkMultiplexer.Admission? = nil,
              devicePost: Bool = false, beforePost: () throws -> Void = {}) async throws
        -> (LinkReceipt, Subscription?) {
        // Check all upload conditions up to the last outgoing byte. Only
        // the original owner and destination can accept a receipt.
        let posting = { authorized?() != false && uploadAllowed?() != false }
        guard posting() else { throw LinkFailure.refused }
        let request = try post.request(node: node)
        var subscription: Subscription?
        do { subscription = try await subscribe(post.destination, authorized: posting) }
        catch LinkFailure.http(404, _) where creating && post.destination.id != nil {
            subscription = nil
        }
        // The only nil source here is the explicit 404 creation exception.
        // Recheck when the writer actually takes each envelope off its queue.
        // After the POST the source may legitimately end before its receipt.
        let source = subscription?.stream
        let refusal = devicePost ? LinkRejection() : nil
        let response = devicePost ? LinkDevicePost.Response() : nil
        if let response { refusal?.inspectReply = { response.observe($0) } }
        let maySend = { [weak mux] in mux?.closed == false && posting() && source?.receiving != false }
        do {
            try Task.checkCancellation()
            guard maySend() else { throw LinkFailure.refused }
            try beforePost()
        } catch {
            // No POST has been attempted. In particular a local commit
            // error must not be reported as ambiguous service delivery.
            subscription?.stream.cancel()
            throw error
        }
        do {
            try Task.checkCancellation()
            guard maySend() else { throw LinkFailure.refused }
            let reply = try await mux.request(request, timeout: 60, rejection: refusal,
                                              admission: admission, authorized: maySend)
            guard authorized?() != false else { throw LinkFailure.uncertain }
            if creating, !devicePost, reply.body.isEmpty, LinkDevicePost.wasRejected(reply.status) {
                throw LinkGreetingRefusal()
            }
            let receipt = try LinkReceipt(reply.checked(), destination: post.destination)
            if creating, !devicePost, uploadAllowed?() == false {
                throw LinkGreetingSaveFailure()
            }
            if subscription == nil {
                // The post is already acknowledged. A missing reply stream must
                // not induce a duplicate send or discard the accepted thread.
                subscription = try? await subscribe(post.destination, authorized: posting)
            }
            try Task.checkCancellation()
            return (receipt, subscription)
        } catch {
            subscription?.stream.cancel()
            // A scheduled request still waiting in the writer did not reach
            // the transport. Once handed off its delivery can be uncertain.
            if admission?.started == false || error is LinkGreetingRefusal || error is LinkGreetingSaveFailure {
                throw error
            }
            // The exact stream can carry a refusal just before disconnect.
            // Other streams and transport errors cannot authorize a retry.
            if let refusal, let denial = response?.rejection(refusal) { throw denial }
            if error is CancellationError { throw CancellationError() }
            if devicePost { throw LinkFailure.uncertain }
            if case LinkFailure.http(let status, _) = error, [404, 410].contains(status) { throw error }
            throw LinkFailure.uncertain
        }
    }

    func replies(_ initial: LinkTurn, stream: Subscription, replay: LinkChatReplay? = nil,
                 consultation: Bool = false, changed: (LinkTurn) throws -> Void) async throws -> LinkTurn {
        var current = initial
        var remembered = 0
        var learned = 0
        var lines = LinkLines()
        let deadline = Date().addingTimeInterval(120)
        var next: Data? = stream.initial
        defer {
            replay?.rememberAliases(current.consultations, after: &learned)
            replay?.remember(current, from: remembered, consultation: consultation)
            stream.stream.cancel()
        }
        while true {
            try Task.checkCancellation()
            let ended = next == nil
            let decoded = try lines.read(next ?? Data(), final: ended)
            for line in decoded {
                if let event = LinkChatEvent(line) { try current.receive(event) }
            }
            if !decoded.isEmpty {
                replay?.rememberAliases(current.consultations, after: &learned)
                replay?.remember(current, from: remembered, consultation: consultation)
                remembered = current.used.count
                try changed(current)
            }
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

extension LinkChatStorage {
    /// Reserve selection changes before prompting and bind every queued write
    /// to this exact reservation, file snapshot and authenticated connection.
    func create(_ name: String, select: Bool, greeting: String, client: LinkChatClient,
                reserved: Creation? = nil, authorized: @escaping () -> Bool,
                onUnconfirmed: () -> Void = {},
                confirm: (String, String) async -> Bool) async throws {
        try Task.checkCancellation()
        guard authorized() else { throw LinkFailure.refused }
        let request = try reserved ?? beginCreation(name)
        defer { finish(request) }
        guard permits(request), request.room.name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              await confirm(request.room.name, greeting) else { throw LinkChatIssue.confirmation }
        try Task.checkCancellation()
        // The reservation and owner authorize the receipt. A writable book
        // is additionally required for every outgoing request and the save.
        let cancellation = LinkPostCancellation()
        let current = { [weak self] in authorized() && self?.holds(request) == true && cancellation.active }
        let canSave = { [weak self] in self?.permits(request) == true && cancellation.active }
        guard current(), canSave() else { throw LinkFailure.closed }
        let post = LinkPost(destination: request.room, text: greeting)
        let admission = LinkMultiplexer.Admission {
            guard current(), canSave() else { throw LinkFailure.refused }
        }
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let (_, preview) = try await client.post(post, creating: true, authorized: current,
                                                         uploadAllowed: canSave, admission: admission)
                preview?.stream.cancel()
                try Task.checkCancellation()
            } onCancel: {
                cancellation.cancel()
            }
        } catch {
            if error is LinkGreetingSaveFailure, !Task.isCancelled { throw LinkChatIssue.storage }
            // Only Settings holds a local reservation. The public chat.create
            // result codes stay unchanged for requests from a connection.
            if error is LinkGreetingRefusal {
                if reserved != nil { throw error }
                throw LinkChatIssue.unconfirmed
            }
            guard admission.started else { throw error }
            onUnconfirmed()
            throw LinkChatIssue.unconfirmed
        }
        guard !Task.isCancelled, current() else {
            onUnconfirmed()
            throw LinkChatIssue.unconfirmed
        }
        do { try complete(request, select: select) }
        catch { throw LinkChatIssue.storage }
    }
}

#if os(iOS)
import Combine

/// A tap or a first-message review belongs to one uninterrupted visit.
/// Observe the delivered values so even a call that ends before SwiftUI
/// redraws the sheet retires the operation. Muse voice calls are separate.
@MainActor final class ChatSettingsAccess {
    private var observation: AnyCancellable?
    private(set) var current = true

    init(_ bus: RoomBus) {
        let interrupted = bus.$conditions.map {
            !$0.foreground || !$0.modal || !$0.authorized || $0.phoneBusy
        }
        observation = bus.$phoneBusy.merge(with: bus.$phoneCardVisible, interrupted)
            .sink { [weak self] blocked in
                if blocked { self?.current = false }
            }
    }
}

extension RoomBus {
    var chatSelectionPaused: Bool { phoneBusy || conditions.phoneBusy || phoneCardVisible }

    static func callRecoveryHelp(in language: CabinLanguage) -> String {
        language.select(
            "Wait for all calls to end. If audio stays paused, check your iPhone first, then manually release the pause in Settings → Phone.",
            "すべての通話が終わるまでお待ちください。音声の一時停止が続く場合は、iPhoneで終話を確認してから「設定」→「スマートフォン」で手動で解除してください。",
            "请等待所有通话结束。如果音频仍处于暂停状态，请先在 iPhone 上确认通话已结束，再到“设置”→“手机”中手动解除暂停。",
            "請等待所有通話結束。若音訊仍處於暫停狀態，請先在 iPhone 上確認通話已結束，再到「設定」→「手機」中手動解除暫停。")
    }

    /// A closed conversation gate doesn't reveal whether an iPhone is paired.
    /// Keep both choices conditional and defer setup while a call has priority.
    func chatPhoneHelp(firstMessage: Bool = false, in language: CabinLanguage = .current) -> String {
        let reason = firstMessage
            ? language.select("You can’t send the first message yet.", "最初のメッセージを送信できません。",
                              "暂时无法发送首条消息。", "暫時無法傳送首則訊息。")
            : language.select("Sending is unavailable.", "メッセージを送信できません。",
                              "暂时无法发送消息。", "暫時無法傳送訊息。")
        if chatSelectionPaused { return reason + "\n" + Self.callRecoveryHelp(in: language) }
        return reason + "\n" + language.select(
            "Check “Require iPhone to talk” in Settings → Phone. If on and no iPhone is paired, start pairing in MusePad on iPhone, then tap “Find an iPhone” on iPad. If already paired, allow presence on iPhone. For a manual connection, tap “Reconnect” on iPad.",
            "「設定」→「スマートフォン」で「会話にはiPhoneが必要」を確認してください。オンで未登録の場合は、iPhone版MusePadで登録を始め、iPadで「iPhoneを探す」を選びます。登録済みの場合は、iPhoneで在席確認を許可してください。手動でつなぐにはiPadで「再接続」を選びます。",
            "请在“设置”→“手机”中检查“对话时必须有 iPhone 在附近”。如果已开启且尚未配对，请在 iPhone 版 MusePad 上开始配对，再在 iPad 上轻点“查找 iPhone”。如果已配对，请在 iPhone 上允许确认在附近。要手动连接，请在 iPad 上轻点“重新连接”。",
            "請在「設定」→「手機」中檢查「對話時必須有 iPhone 在附近」。若已開啟且尚未配對，請在 iPhone 版 MusePad 上開始配對，再於 iPad 上點一下「尋找 iPhone」。若已配對，請在 iPhone 上允許確認在附近。若要手動連線，請於 iPad 上點一下「重新連線」。")
    }

    func chatPermission() throws -> () -> Bool {
        guard chatAllowed else { throw RoomFailure(chatPhoneHelp()) }
        let revision = chatPermissionRevision
        return { [weak self] in self?.chatAllowed == true && self?.chatPermissionRevision == revision }
    }

    /// While a call is open its captions stay with the admitted destination.
    /// Once it closes, the next selected chat owns the screen.
    func reconcileChatLines() {
        let name = link.activeChat ?? link.selection
        let thread = link.activeChat == nil ? link.selectionID : link.activeChatID
        if lineDestination != name || lineThread != thread {
            lineDestination = name
            lines = []
        }
    }

    func priorLines(in name: String) -> [RoomLine] {
        let thread = link.activeChat == nil ? link.selectionID : link.activeChatID
        return lineDestination == name && lineThread == thread ? lines : []
    }
}

/// Waiting for a receipt, captions or synthesized audio must not keep a
/// dismissed room alive. Only a synchronous check borrows the current room.
@MainActor struct LinkChatPresentation {
    private weak var source: RoomBus?
    private let owner: String
    private let revision: UInt64
    private let permission: () -> Bool
    let destination: LinkDestination

    init(_ bus: RoomBus, destination: LinkDestination, permission: @escaping () -> Bool) throws {
        guard let owner = bus.link.verifiedMediaOwner, bus.link.verifiedChatSelection == destination else {
            throw LinkFailure.closed
        }
        source = bus
        self.owner = owner
        revision = bus.shortcutDestinationRevision
        self.permission = permission
        self.destination = destination
    }

    var current: RoomBus? {
        guard let bus = source, permission(), bus.conditions.foreground, bus.link.status == .ready,
              bus.link.verifiedMediaOwner == owner, bus.shortcutDestinationRevision == revision,
              bus.link.selection == destination.name, bus.link.selectionID == destination.id,
              bus.link.activeChat == nil else { return nil }
        return bus
    }

    var canSpeak: Bool {
        guard let bus = current else { return false }
        return !bus.conditions.muted && !bus.conditions.phoneBusy && !bus.phoneBusy &&
            !bus.phoneCardVisible && !bus.conditions.inCall
    }

    func speak(_ rows: [LinkChatRow], client: LinkChatClient, authorized: @escaping () -> Bool) async {
        await client.speak(rows, authorized: { authorized() && self.canSpeak }) { bytes, text in
            guard authorized(), self.canSpeak, let play = self.current?.linkAudio.spokenReply else { return }
            await play(bytes, text)
        }
    }
}

/// Always read the live registration. A chat cannot retain an earlier
/// connection or authority after the host has retired it.
@MainActor protocol LinkChatHost: AnyObject {
    var bus: RoomBus? { get }
    var scope: String? { get }
    var registered: LinkMultiplexer? { get }
    var authority: LinkAuthority? { get }
}

extension MuseLink: LinkChatHost {}

@MainActor final class LinkChats {
    private weak var owner: (any LinkChatHost)?
    private let openStorage: @MainActor (String) -> LinkChatStorage

    init() { openStorage = Self.protectedStorage }

    #if DEBUG
    init(openStorage: @escaping @MainActor (String) -> LinkChatStorage) {
        self.openStorage = openStorage
    }
    #endif

    private var bus: RoomBus? { owner?.bus }
    private var storage: LinkChatStorage?
    private var scope: String?
    private var generation = UUID()
    private var selectionRevision = UUID()
    private struct LocalReview {
        let confirmation: LinkChatStorage.Confirmation
        let access: ChatSettingsAccess
    }
    private var localReview: LocalReview?
    private var sendingTraining: UUID?
    private var speechEpoch = UUID()
    private var busy = Set<String>()
    private var replay = LinkChatReplay()
    private var spoken: Task<Void, Never>?
    var idleForRegistration: Bool {
        sendingTraining == nil && busy.isEmpty && storage?.creating != true && spoken == nil
    }

    private var greeting: String {
        cabinText("This chat is for conversations on MusePad.", "このチャットはMusePadでの会話に使います。",
                  "此对话用于在 MusePad 上交流。", "此對話用於在 MusePad 上交談。")
    }

    func install(_ owner: any LinkChatHost, bus: RoomBus) {
        self.owner = owner
        bus.link.greeting = greeting
        bus.linkAudio.stopSpeech = { [weak self] in self?.stopSpeech() }
        bus.linkAudio.training = LinkTrainingService(target: { [weak self] in
            guard let self else { throw LinkFailure.closed }
            return try self.trainingTarget()
        }, capturePermission: { [weak bus] in
            guard let bus else { throw LinkFailure.closed }
            return try bus.chatPermission()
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
        bus.reloadChats = { [weak self] in
            guard let self, let storage = try? self.localStorage(), !storage.creating else {
                throw LinkFailure.busy
            }
            storage.load()
        }
        bus.reviewChatRepair = { [weak self] in
            guard let self, let bus = self.bus, bus.link.activeChat == nil else { throw LinkFailure.busy }
            let storage = try self.localStorage()
            return try await storage.review {
                guard await bus.authorizeOwner?() == true else { return false }
                return (try? self.localStorage()) === storage && bus.link.activeChat == nil
            }
        }
        bus.repairChats = { [weak self] review, approved in
            guard let self, self.bus?.link.activeChat == nil else { throw LinkFailure.busy }
            try self.localStorage().repair(review, approved: approved)
        }
        bus.cancelChatRepair = { [weak self] in self?.storage?.cancelReview() }
        bus.switchChat = { [weak self] name in
            guard let self else { throw LinkChatIssue.unpaired }
            try self.select(name, local: true)
        }
        bus.switchDestination = { [weak self] destination in
            guard let self else { throw LinkChatIssue.unpaired }
            try self.select(destination.name, local: true, exact: destination)
        }
        bus.createChat = { [weak self] name, select in
            guard let self else { throw LinkChatIssue.unpaired }
            try await self.create(name, select: select)
        }
        bus.reviewChat = { [weak self] name, select in
            guard let self else { throw LinkChatIssue.unpaired }
            return try self.review(name, select: select)
        }
        bus.cancelChat = { [weak self] review in self?.cancel(review) }
        bus.approveChat = { [weak self] review in
            guard let self else { throw LinkChatIssue.unpaired }
            try await self.approve(review)
        }
        bus.sendText = { [weak self] text in
            guard let self else { throw LinkFailure.closed }
            try await self.send(text: text)
        }
        bus.sendConsultation = { [weak self] request in
            await self?.consult(request)
        }
        bus.sendWakeText = { [weak self] text, allowed in
            guard let self else { throw LinkFailure.closed }
            try await self.send(text: text, uploadAllowed: { allowed() })
        }
        bus.linkAudio.sendNote = { [weak self] bytes, voice, visible in
            guard let self else { throw LinkFailure.closed }
            let file = LinkAttachment(file: "voice_note.wav", mime: "audio/wav", bytes: bytes)
            try await self.send(text: "", attachment: file, voice: voice, uploadAllowed: { visible() })
        }
        bus.postDevice = { [weak self] message, id, eligible, beforeWrite in
            guard let self else { throw LinkFailure.closed }
            try await self.device(message: message, thread: id, eligible: eligible, beforeWrite: beforeWrite)
        }
        bus.postUpdate = { [weak self, weak bus] message, thread, allowed, beforePost in
            guard let self, let bus, let storage = self.storage, allowed() else { throw LinkFailure.closed }
            let permission = try bus.chatPermission()
            let api = try self.client()
            let epoch = self.generation
            let revision = self.selectionRevision
            let key = thread.uuidString.lowercased()
            guard self.busy.insert(key).inserted else { throw LinkFailure.busy }
            defer { if epoch == self.generation { self.busy.remove(key) } }
            try await storage.postUpdate(message, thread: thread, generation: bus.link.deviceChatGeneration,
                                         client: api, authorized: { [weak self, weak storage] in
                guard let self, let storage, self.storage === storage, self.generation == epoch,
                      self.selectionRevision == revision, self.owner?.registered === api.mux,
                      self.owner?.scope == self.scope else { return false }
                return allowed() && permission()
            }, beforePost: beforePost)
            try self.check(epoch, api)
        }
        bus.onReset { [weak self] in self?.reset() }
        bus.onChange { [weak self] value in
            if !value.foreground || !value.modal || value.phoneBusy || !value.authorized {
                self?.storage?.cancelReview()
                if let review = self?.localReview { self?.cancel(review.confirmation) }
            }
            if !value.foreground || !value.presenceAllowed || value.phoneBusy || !value.ready {
                self?.bus?.linkAudio.training?.invalidate()
            }
            if value.muted || !value.foreground || !value.presenceAllowed || value.phoneBusy || value.inCall {
                self?.stopSpeech()
            }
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
                guard let self, let bus = self.bus else { throw RoomFailure(LinkChatIssue.unpaired.rawValue) }
                do {
                    switch method {
                    case "chat.switch":
                        guard let name = args["name"] as? String else { throw LinkChatIssue.invalidName }
                        try self.select(name, local: false)
                    case "chat.create":
                        guard LinkWire.bool(args["confirmed"]) == true else { throw LinkChatIssue.confirmation }
                        guard let name = args["name"] as? String else { throw LinkChatIssue.invalidName }
                        guard let select = LinkWire.bool(args["select"]) else { throw LinkChatIssue.confirmation }
                        try await self.create(name, select: select)
                    default:
                        guard let owner = bus.link.verifiedMediaOwner else { throw LinkChatIssue.unpaired }
                        guard owner == self.scope else { throw LinkChatIssue.changed }
                        guard self.owner?.registered != nil else { throw LinkChatIssue.disconnected }
                    }
                    let selected = try self.destination()
                    var result: LinkObject = ["next": selected.name]
                    if let active = bus.link.activeChat { result["active"] = active }
                    else { result["active"] = NSNull() }
                    if method == "chat.list" { result["names"] = bus.link.chatNames }
                    return result
                } catch {
                    let issue = LinkChatIssue.classify(error, state: self.storage?.state)
                    throw RoomFailure(issue.rawValue)
                }
            })
        }
    }

    private static func protectedStorage(_ scope: String) -> LinkChatStorage {
        // A read failure is different from an absent file. Keep retry
        // available even if the protected directory was initially locked.
        var location: URL?
        func file() throws -> URL {
            if let location, FileManager.default.fileExists(atPath: location.deletingLastPathComponent().path) {
                return location
            }
            let path = try LinkOwnerStore.folder(scope).appendingPathComponent("destinations.json")
            location = path
            return path
        }
        return LinkChatStorage(read: {
            do { return try Data(contentsOf: file()) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        }, write: { data in
            try data.write(to: file(), options: [.atomic, .completeFileProtection])
        }, writable: {
            guard let directory = try? file().deletingLastPathComponent() else { return false }
            return FileManager.default.isWritableFile(atPath: directory.path)
        })
    }

    func load(scope: String, newPairing: Bool) {
        if self.scope != scope || storage == nil {
            reset()
            self.scope = scope
            let store = openStorage(scope)
            self.storage = store
            store.changed = { [weak self, weak store] in
                guard let self, let store, self.storage === store else { return }
                self.publish(store)
            }
        }
        storage?.load(newPairing: newPairing)
    }

    func validatedBook(for owner: String) -> LinkChatBook? {
        guard owner == scope, self.owner?.scope == scope else { return nil }
        return try? storage?.checkedBook()
    }

    private func localStorage() throws -> LinkChatStorage {
        guard let storage, let scope, let bus, scope == owner?.scope,
              bus.link.vaultAccess == .ready, bus.conditions.foreground, bus.conditions.modal,
              bus.conditions.authorized else { throw LinkFailure.locked }
        guard !bus.chatSelectionPaused else { throw LinkChatIssue.busy }
        return storage
    }

    func destination() throws -> LinkDestination {
        guard let storage, scope != nil, scope == owner?.scope else { throw LinkFailure.closed }
        do { return try storage.active() }
        catch {
            throw RoomFailure(cabinText("Check the chat destination in Settings.", "設定で会話の保存先を確認してください。",
                      "请在“设置”中核对对话目标。", "請在「設定」中核對對話對象。"))
        }
    }

    func client() throws -> LinkChatClient {
        guard scope != nil, owner?.scope == scope, let mux = owner?.registered,
              let node = owner?.authority?.entry.account?.node else { throw LinkFailure.closed }
        return LinkChatClient(mux: mux, node: node, history: replay)
    }

    private func trainingTarget() throws -> LinkTrainingTarget {
        guard let bus, let scope, bus.conditions.foreground, bus.conditions.presenceAllowed,
              !bus.conditions.phoneBusy, !bus.conditions.manualRest, bus.conditions.ready,
              bus.conditions.owner == scope, bus.link.owner == scope else { throw LinkFailure.closed }
        let chat = try destination()
        guard bus.link.verifiedChatSelection == chat,
              bus.link.activeChat == nil || (bus.link.activeChat == chat.name && bus.link.activeChatID == chat.id)
        else { throw LinkFailure.closed }
        return LinkTrainingTarget(scope: scope, chat: chat, revision: selectionRevision, client: try client())
    }

    private func publish(_ store: LinkChatStorage) {
        guard let bus else { return }
        let active = try? store.book?.active()
        let lost = bus.link.chatStorage == .ready && store.state != .ready
        let changed = bus.link.selection != active?.name || bus.link.selectionID != active?.id
        if changed || lost {
            selectionRevision = UUID()
            stopSpeech()
            bus.linkAudio.training?.invalidate()
            if bus.link.activeChat == nil {
                bus.lineDestination = nil
                bus.lines = []
            }
        }
        var next = bus.link
        if store.state.canRepair && !next.chatStorage.canRepair { next.chatGeneration &+= 1 }
        next.greeting = greeting
        next.chatStorage = store.state
        next.deviceChatGeneration = store.book?.deviceChatGeneration
        next.chatCreating = store.creating
        next.chatDestinations = store.book?.all ?? []
        next.chatNames = next.chatDestinations.map(\.name)
        next.selection = active?.name ?? cabinText("Check chat settings", "保存先を確認", "检查对话设置", "檢查對話設定")
        next.selectionID = active?.id
        if next != bus.link { bus.link = next }
        bus.reconcileChatLines()
    }

    private func access(local: Bool, choosing: Bool, reserved: Bool = false) throws -> LinkChatStorage {
        guard let bus, let storage else { throw LinkChatIssue.unpaired }
        try LinkChatIssue.check(owner: bus.link.owner, scope: scope, registered: owner?.registered != nil,
                                localChoice: local && choosing,
                                verified: bus.link.registrationVerified && owner?.authority != nil,
                                busy: (storage.creating && !reserved) || bus.link.sending, state: storage.state)
        if local { _ = try localStorage() }
        guard let account = owner?.authority?.entry.account,
              (try? LinkOwnerStore.scope(account)) == scope else { throw LinkChatIssue.changed }
        return storage
    }

    private func select(_ name: String, local: Bool, exact: LinkDestination? = nil) throws {
        do {
            try Task.checkCancellation()
            let store = try access(local: local, choosing: true)
            if let exact { try store.choose(destination: exact) }
            else { try store.choose(name) }
        } catch { throw LinkChatIssue.classify(error, state: storage?.state) }
    }

    private func review(_ name: String, select: Bool) throws -> LinkChatStorage.Confirmation {
        let store = try access(local: true, choosing: false)
        guard let bus, let scope else { throw LinkChatIssue.unpaired }
        _ = try bus.chatPermission()
        let visit = ChatSettingsAccess(bus)
        let permission = bus.chatPermissionRevision
        let request = try store.beginCreation(name)
        let review = LinkChatStorage.Confirmation(request: request, greeting: greeting, select: select,
                                                  owner: scope, connection: generation, revision: selectionRevision,
                                                  permission: permission)
        localReview = LocalReview(confirmation: review, access: visit)
        return review
    }

    private func cancel(_ review: LinkChatStorage.Confirmation) {
        guard localReview?.confirmation == review else { return }
        localReview = nil
        storage?.finish(review.request)
    }

    private func approve(_ review: LinkChatStorage.Confirmation) async throws {
        guard review.owner == scope else { throw LinkChatIssue.changed }
        guard generation == review.connection else { throw LinkChatIssue.disconnected }
        guard let pending = localReview, pending.confirmation == review, let storage else {
            throw LinkChatIssue.confirmation
        }
        localReview = nil
        defer { storage.finish(review.request) }
        guard pending.access.current, review.revision == selectionRevision,
              review.permission == bus?.chatPermissionRevision,
              review.greeting == greeting, storage.permits(review.request) else { throw LinkChatIssue.confirmation }
        try await create(review.request.room.name, select: review.select, reviewed: pending)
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
        localReview = nil
        storage?.disconnect()
        bus?.link.sending = false
        stopSpeech()
    }

    private func reset() {
        storage?.changed = nil
        disconnected()
        storage = nil
        scope = nil
        replay = LinkChatReplay()
    }

    private func check(_ epoch: UUID, _ client: LinkChatClient) throws {
        try Task.checkCancellation()
        guard epoch == generation, client.mux === owner?.registered, owner?.scope == scope else {
            throw LinkFailure.closed
        }
    }

    private func create(_ name: String, select: Bool, reviewed: LocalReview? = nil) async throws {
        guard let bus, !bus.link.sending else { throw LinkFailure.busy }
        let permission = try bus.chatPermission()
        let storage = try access(local: reviewed != nil, choosing: false, reserved: reviewed != nil)
        guard let registration = scope else { throw LinkChatIssue.unpaired }
        let api = try client()
        let epoch = generation
        let revision = selectionRevision
        try await storage.create(name, select: select, greeting: greeting, client: api,
                                 reserved: reviewed?.confirmation.request, authorized: { [weak self, weak storage] in
            guard let self, let storage else { return false }
            let local = reviewed == nil || (reviewed?.access.current == true && (try? self.localStorage()) === storage)
            return local && permission() && self.storage === storage && self.generation == epoch && self.selectionRevision == revision &&
                self.owner?.registered === api.mux && self.owner?.scope == self.scope
        }, onUnconfirmed: {
            // A remote result may never get back over a lost connection.
            // Local creation already records its own settings review ID.
            if reviewed == nil { ChatCreationNotice.recordRemote(for: registration, in: bus) }
        }, confirm: { label, initial in
            if let review = reviewed?.confirmation { return review.greeting == initial && review.request.room.name == label }
            return await bus.confirmChat?(label, initial) == true
        })
    }

    private func device(message: String, thread: UUID, eligible: @escaping @MainActor () -> Bool,
                        beforeWrite: @escaping @MainActor () throws -> Void) async throws {
        try Task.checkCancellation()
        guard let storage, let scope, eligible() else { throw LinkFailure.closed }
        let api = try client()
        let epoch = generation
        let key = thread.uuidString.lowercased()
        guard busy.insert(key).inserted else { throw LinkFailure.busy }
        defer { if epoch == generation { busy.remove(key) } }
        // The schedule owns its day and dedicated conversation. A change
        // to the user's chat or version-sharing preference is independent.
        try await storage.postNotice(message, thread: thread, generation: bus?.link.deviceChatGeneration,
                                     client: api, authorized: { [weak self, weak storage] in
            guard let self, let storage, self.storage === storage, self.generation == epoch,
                  self.owner?.registered === api.mux, self.scope == scope, self.owner?.scope == scope,
                  self.bus?.link.verifiedMediaOwner == scope, self.bus?.conditions.foreground == true
            else { return false }
            return eligible()
        }, beforeWrite: beforeWrite)
        try check(epoch, api)
    }

    func shareRecording(_ approval: LinkRecordingReview, progress: (Int) -> Void) async throws {
        defer { approval.revoke() }
        guard let scope, let bus, !bus.link.sending, bus.link.activeChat == nil, storage?.creating != true,
              !bus.phoneBusy, !bus.media.inCall, approval.access.permits() else { throw LinkFailure.refused }
        let recipient = try destination()
        let api = try client()
        let permission = try bus.chatPermission()
        let epoch = generation
        let revision = selectionRevision
        let key = recipient.thread ?? "Main"
        guard busy.insert(key).inserted else { throw LinkFailure.busy }
        defer {
            if generation == epoch { busy.remove(key); bus.link.sending = false }
        }
        stopSpeech()
        bus.link.sending = true
        try await approval.submit(approved: true, scope: scope, client: api, current: recipient,
                                  authorized: { [weak self] in
            guard let self, permission(), self.generation == epoch, self.selectionRevision == revision,
                  self.owner?.registered === api.mux, self.owner?.scope == scope,
                  self.bus?.link.activeChat == nil else { return false }
            return (try? self.destination()) == recipient
        }, progress: progress)
    }

    /// The owner may choose a saved destination other than the room's
    /// current chat. Validate its full identity without changing selection.
    private func consult(_ request: LinkConsultation) async {
        guard request.permitted, let bus, let scope, scope == request.owner,
              !bus.link.sending, let permission = try? bus.chatPermission(),
              let api = try? client(), let book = validatedBook(for: scope),
              bus.link.chatDestinations == book.all, book.all.contains(request.destination),
              let selection = bus.link.verifiedChatSelection else { return }
        let epoch = generation
        let revision = selectionRevision
        let destinations = book.all
        let chatGeneration = bus.link.chatGeneration
        let allowed = { [weak self, weak bus] in
            guard let self, let bus, permission(), self.generation == epoch, self.selectionRevision == revision,
                  self.owner?.registered === api.mux, self.owner?.scope == scope, self.scope == scope,
                  bus.link.verifiedMediaOwner == scope, bus.link.status == .ready,
                  bus.link.chatGeneration == chatGeneration, bus.link.verifiedChatSelection == selection,
                  bus.link.chatDestinations == destinations, bus.link.activeChat == nil, !bus.link.chatCreating,
                  !bus.phoneBusy, !bus.phoneCardVisible, !bus.phonePromptVisible, !bus.browserVisible,
                  !bus.trainingVisible, !bus.media.inCall, !bus.media.noteRecording, !bus.media.capturing,
                  bus.media.invitation == nil else { return false }
            let state = bus.conditions
            return state.owner == scope && state.authorized && state.modal && state.foreground && state.ready &&
                !state.phoneBusy && !state.inCall && !state.pendingDecision && !state.manualRest && !state.autoRest
        }
        let key = request.destination.thread ?? "Main"
        guard allowed(), busy.insert(key).inserted else { return }
        defer {
            if generation == epoch { busy.remove(key); bus.link.sending = false }
        }
        stopSpeech()
        bus.link.sending = true
        await request.deliver(using: api, replay: replay, authorized: allowed)
    }

    private func presentation() throws -> LinkChatPresentation {
        guard let bus, !bus.link.sending, bus.link.activeChat == nil, storage?.creating != true else {
            throw LinkFailure.busy
        }
        let permission = try bus.chatPermission()
        return try LinkChatPresentation(bus, destination: destination(), permission: permission)
    }

    func send(text: String, attachment: LinkAttachment? = nil, voice: Bool = false,
              authorized: (() -> Bool)? = nil, uploadAllowed: (() -> Bool)? = nil) async throws {
        guard authorized?() != false, uploadAllowed?() != false else { throw LinkFailure.refused }
        let view = try presentation()
        let room = view.destination
        let key = room.thread ?? "Main"
        let api = try client()
        let epoch = generation
        guard busy.insert(key).inserted else { throw LinkFailure.busy }
        defer {
            if generation == epoch { busy.remove(key); bus?.link.sending = false }
        }
        stopSpeech()
        let speech = speechEpoch
        let speechAllowedAtStart = voice && view.canSpeak
        let revision = selectionRevision
        let current = { [weak self] in
            guard let self else { return false }
            return authorized?() != false && view.current != nil && self.generation == epoch &&
                self.selectionRevision == revision && self.owner?.registered === api.mux &&
                self.owner?.scope == self.scope && (try? self.destination()) == room
        }
        bus?.link.sending = true
        let post = LinkPost(destination: room, text: text, voice: voice, attachment: attachment)
        let (receipt, channel) = try await api.post(post, creating: false, authorized: current,
                                                    uploadAllowed: uploadAllowed)
        guard let channel else { throw LinkFailure.uncertain }
        defer { channel.stream.cancel() }
        try check(epoch, api)
        let turn = replay.turn(room, receipt: receipt)
        let subject = text.isEmpty ? (attachment?.file == "voice_note.wav" ? cabinText("Voice note", "音声メモ", "语音备忘录", "語音備忘錄") : attachment?.file ?? "") : text
        let prior = view.current?.priorLines(in: room.name) ?? []
        func display(_ value: LinkTurn) throws {
            try check(epoch, api)
            guard current(), let bus = view.current else { return }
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
        do { final = try await api.replies(turn, stream: channel, replay: replay, changed: display) }
        catch {
            try check(epoch, api)
            guard current() else { return }
            view.current?.notify(cabinText("The message was sent. The reply couldn’t be confirmed.",
                                 "送信済みです。返信を確認できませんでした。",
                      "消息已发送，无法确认回复。", "訊息已傳送，無法確認回覆。"))
            return
        }
        try check(epoch, api)
        guard speechAllowedAtStart, speechEpoch == speech, current(), view.canSpeak else { return }
        let playback = Task { @MainActor [weak self] in
            await view.speak(final.rows, client: api) { [weak self] in
                current() && self?.speechEpoch == speech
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
