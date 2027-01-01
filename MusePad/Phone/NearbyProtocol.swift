import Foundation

#if os(iOS)
import CoreBluetooth

/// Local guidance shared by the two apps. Reading authorization never
/// starts a manager. Only an explicit search or connection may prompt.
enum NearbyBluetoothIssue: Equatable {
    enum Device: String { case iPad, iPhone }
    case denied, restricted, undecided, off, unavailable

    static func beforeUse(_ authorization: CBManagerAuthorization, mayRequest: Bool) -> Self? {
        switch authorization {
        case .allowedAlways: return nil
        case .notDetermined: return mayRequest ? nil : .undecided
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .unavailable
        }
    }

    /// An unauthorized manager alone is not evidence that the owner
    /// denied access. The authorization can already have changed.
    static func refusal(_ authorization: CBManagerAuthorization) -> Self {
        beforeUse(authorization, mayRequest: false) ?? .unavailable
    }

    var offersSettings: Bool { self == .denied }

    static var waitingForState: String {
        cabinText("Waiting for Bluetooth status…", "Bluetoothの状態を確認中です…",
                  "正在等待蓝牙状态…", "正在等候藍牙狀態…")
    }

    static var expired: String {
        cabinText("The Bluetooth connection window expired. Start again on both devices.",
                  "Bluetoothの接続受付時間が終了しました。両方の端末でもう一度開始してください。",
                  "蓝牙连接已超时。请在两台设备上重新开始。", "藍牙連線已逾時。請在兩部裝置上重新開始。")
    }

    func explanation(on device: Device, in language: CabinLanguage = .current) -> String {
        let name = device.rawValue
        switch self {
        case .denied:
            return language.select(
                "Bluetooth access was denied. Allow Bluetooth for this app in \(name) Settings, then try again.",
                "Bluetoothの使用が許可されていません。\(name)の設定でこのアプリのBluetooth使用を許可し、もう一度お試しください。",
                "未获准使用蓝牙。请在 \(name) 的“设置”中允许此应用使用蓝牙，然后重试。",
                "未獲准使用藍牙。請在 \(name) 的「設定」中允許此 App 使用藍牙，然後再試。")
        case .restricted:
            return language.select(
                "Bluetooth is restricted on this \(name). Try again after the restriction is lifted.",
                "この\(name)ではBluetoothの使用が制限されています。制限が解除されてから、もう一度お試しください。",
                "这台 \(name) 限制使用蓝牙。请在限制解除后重试。",
                "這部 \(name) 限制使用藍牙。請在限制解除後再試。")
        case .undecided:
            return language.select(
                "Bluetooth permission is pending. Start a new search or connection and respond to the request.",
                "Bluetoothの使用許可は未選択です。検索や接続を開始し、確認画面で選んでください。",
                "尚未选择是否允许使用蓝牙。请开始搜索或连接，并在提示中选择。",
                "尚未選擇是否允許使用藍牙。請開始搜尋或連線，並在提示中選擇。")
        case .off:
            return language.select("Bluetooth is off. Turn it on and try again.",
                                   "Bluetoothがオフです。オンにしてもう一度お試しください。",
                                   "蓝牙已关闭。请打开蓝牙后重试。", "藍牙已關閉。請開啟藍牙後再試。")
        case .unavailable:
            return language.select("Bluetooth status is unavailable. Try again later.",
                                   "Bluetoothの状態を確認できません。後でもう一度お試しください。",
                                   "无法确认蓝牙状态。请稍后重试。", "無法確認藍牙狀態。請稍後再試。")
        }
    }
}
#endif

/// The central writes one small part at a time, with ATT acknowledgements.
/// Dynamic reads return an immutable response and support long-read offsets.
enum NearbyWire {
    static let service = "37745D85-62C7-466A-B0E9-58FBDE465F22"
    static let exchange = "11264D76-3EF5-476F-A070-109F091EF726"
    static let maximum = 512
    static let interval = Duration.seconds(2)
    static let lease = Duration.seconds(7)
    static let responseLimit = Duration.seconds(5)

    enum Problem: Error {
        case invalid, wrongPeer, unexpected, expired, storage
    }

    static func split(_ message: Data, writeLimit: Int) throws -> [Data] {
        guard writeLimit >= 20, !message.isEmpty, message.count <= maximum else { throw Problem.invalid }
        let size = min(128, writeLimit) - 2
        let count = (message.count + size - 1) / size
        return (0..<count).map { index in
            var part = Data([UInt8(index), UInt8(count)])
            part.append(contentsOf: message.dropFirst(index * size).prefix(size))
            return part
        }
    }

    struct Inbox {
        private var content = Data()
        private var next = 0
        private var total = 0

        mutating func receive(_ part: Data) throws -> Data? {
            guard (3...128).contains(part.count) else { throw Problem.invalid }
            let index = Int(part[part.startIndex])
            let count = Int(part[part.startIndex + 1])
            guard (1...29).contains(count), index < count, index == next,
                  (index == 0 || total == count),
                  part.count - 2 + content.count <= maximum else { throw Problem.invalid }
            total = count
            content.append(contentsOf: part.dropFirst(2))
            next += 1
            guard next == total else { return nil }
            defer { self = Inbox() }
            return content
        }
    }
}

struct NearbyLease {
    private(set) var confirmed: ContinuousClock.Instant?

    func present(at time: ContinuousClock.Instant) -> Bool {
        guard let confirmed, time >= confirmed else { return false }
        return time < confirmed.advanced(by: NearbyWire.lease)
    }

    mutating func prove(sent: ContinuousClock.Instant, received: ContinuousClock.Instant) throws {
        guard received >= sent, received < sent.advanced(by: NearbyWire.responseLimit),
              confirmed == nil || present(at: received)
        else { throw NearbyWire.Problem.expired }
        confirmed = received
    }

    mutating func revoke() { confirmed = nil }
}

struct NearbyNote: Codable, Equatable, Identifiable {
    var id: UUID
    var text: String
    var source: String
    // Set together only for an explicitly queued note from a short outage.
    var recovery: UUID?
    var created: Date?
    var silent: Bool?

    var valid: Bool {
        guard (recovery == nil) == (created == nil), created?.timeIntervalSince1970.isFinite != false,
              !source.isEmpty, source.utf8.count <= 100,
              source.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 || $0 == 46 }),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return false }
        // Bound the encoded size, including JSON escapes.
        return ((try? JSONEncoder().encode(self).count) ?? Int.max) <= 350
    }
}

struct NearbyFrame: Codable, Equatable {
    var accepted: Bool
    var acceptsNotes = false
    var note: NearbyNote?
    var receipt: UUID?
    var withdrawn: UUID?
    var noteScope: UUID?
    // The iPhone echoes an independent request to signal support. Only
    // its explicitly approved response may carry the current activity bit.
    var pauseScope: UUID?
    var callActivity: Bool?
    var dialRequest: CompanionDialRequest?
    var dialReply: CompanionDialReply?
    var pickerAvailable: Bool?
    var selectedNumber: String?
    // The single response is bound to its poll. Only the iPad sends the
    // separate count request ID. A legacy peer can ignore it safely.
    var countScope: UUID?
    var callCounts: CompanionCallCounts?
    // iPad → iPhone only. There can be just one unresolved question.
    // Omitted on established grants and by peers without deadline support.
    var callQuestionMilliseconds: Int?

    enum CodingKeys: String, CodingKey {
        case accepted = "a", acceptsNotes = "b", note = "n", receipt = "r", withdrawn = "w", noteScope = "s"
        case pauseScope = "p", callActivity = "c", dialRequest = "d", dialReply = "h"
        case pickerAvailable = "k", selectedNumber = "u", countScope = "q", callCounts = "g"
        case callQuestionMilliseconds = "t"
    }

    func valid(fromTablet: Bool) -> Bool {
        if let dialRequest, !accepted || !fromTablet || !dialRequest.valid { return false }
        if dialReply != nil && (!accepted || fromTablet) { return false }
        if pickerAvailable != nil && (pickerAvailable != true || dialReply == nil) { return false }
        if dialReply == .selected {
            guard pickerAvailable == true, let selectedNumber,
                  PhoneDestination.forCompanion(selectedNumber) != nil else { return false }
        } else if selectedNumber != nil { return false }
        if pauseScope != nil && !accepted { return false }
        if callActivity != nil && (fromTablet || pauseScope == nil) { return false }
        if let countScope, !fromTablet || pauseScope == nil || countScope == pauseScope { return false }
        if let callQuestionMilliseconds {
            guard fromTablet, pauseScope != nil,
                  (1...CompanionCallQuestion.maximumMilliseconds).contains(callQuestionMilliseconds) else { return false }
        }
        if let callCounts {
            guard let callActivity, callCounts.matches(activity: callActivity) else { return false }
        }
        if noteScope != nil && (!fromTablet || !acceptsNotes) { return false }
        if !accepted && (acceptsNotes || note != nil || receipt != nil || withdrawn != nil) { return false }
        if fromTablet { return note == nil && withdrawn == nil }
        return !acceptsNotes && receipt == nil && !(note != nil && withdrawn != nil) && (note?.valid ?? true)
    }
}

/// An opt-in, foreground-only queue on iPhone. A new session must prove
/// continuity of the iPad's note permission before it gets any text.
struct NoteOutbox: Equatable {
    private(set) var notes = [NearbyNote]()
    private var scope: UUID?
    private var lost: ContinuousClock.Instant?
    private var resumed: ContinuousClock.Instant?
    private var offered: UUID?
    private(set) var confirmed = 0
    private(set) var unconfirmed = 0

    enum Progress: Equatable {
        case waiting, received(UUID), noReceipt, stopped, expired
    }

    mutating func interrupted(scope: UUID, at now: ContinuousClock.Instant) {
        self = Self()
        self.scope = scope
        lost = now
    }

    func waiting(at now: ContinuousClock.Instant) -> Bool {
        guard let lost else { return false }
        return resumed == nil && now >= lost && now <= lost.advanced(by: .seconds(120))
    }

    func candidate(_ item: NearbyNote, date: Date, at now: ContinuousClock.Instant) -> NearbyNote? {
        guard waiting(at: now), notes.count < 40, let scope, item.silent != true else { return nil }
        var queued = item
        queued.recovery = scope
        queued.created = date
        return queued.valid ? queued : nil
    }

    mutating func queue(_ item: NearbyNote, date: Date, at now: ContinuousClock.Instant) -> Bool {
        guard let queued = candidate(item, date: date, at: now),
              !notes.contains(where: { $0.id == queued.id }) else { return false }
        notes.append(queued)
        return true
    }

    mutating func remove(_ id: UUID) {
        if id == offered { offered = nil }
        notes.removeAll { $0.id == id }
    }

    /// The devices alternate an authenticated poll and exactly one response.
    /// A subsequent poll settles only the head offered on the preceding one.
    /// Missing confirmation is never a receipt or permission to retry.
    mutating func settle(_ poll: NearbyFrame, at now: ContinuousClock.Instant) -> Progress {
        guard let offered, notes.first?.id == offered else { return .waiting }
        guard poll.accepted, poll.valid(fromTablet: true) else {
            self = Self()
            return .stopped
        }
        if poll.receipt == offered {
            remove(offered)
            confirmed += 1
            return .received(offered)
        }
        guard poll.acceptsNotes, poll.noteScope == scope else {
            self = Self()
            return .stopped
        }
        guard delivering(at: now) else {
            self = Self()
            return .expired
        }
        remove(offered)
        unconfirmed += 1
        return .noReceipt
    }

    mutating func next(scope current: UUID?, at now: ContinuousClock.Instant) -> NearbyNote? {
        guard let current, current == scope, !notes.isEmpty,
              waiting(at: now) || delivering(at: now) else {
            self = Self()
            return nil
        }
        if resumed == nil { resumed = now }
        offered = notes.first?.id
        return notes.first
    }

    func delivering(at now: ContinuousClock.Instant) -> Bool {
        guard let resumed else { return false }
        return resumed <= now && now < resumed.advanced(by: .seconds(15))
    }
}

/// Compare the authorization at the poll with the one at publication. The
/// receiver returns true only for a saved note or a confirmed duplicate.
enum NoteReceipt: Equatable {
    case unauthorized, unconfirmed, confirmed(UUID)

    static func review(_ note: NearbyNote, requested: UUID?, current: UUID?,
                       receive: (NearbyNote) -> Bool) -> Self {
        guard let requested, requested == current, note.recovery == nil || note.recovery == requested else {
            return .unauthorized
        }
        guard note.valid, note.silent != true, receive(note) else { return .unconfirmed }
        return .confirmed(note.id)
    }
}

/// Advance past a declined recovery item without a two-second gap. An older
/// helper may keep offering it. Never poll rapidly for the same refused item.
struct NotePollInterval {
    private var refused: UUID?

    mutating func next(after note: NearbyNote, requested scope: UUID, received: Bool) -> Duration {
        guard note.recovery == scope else { return NearbyWire.interval }
        if received {
            refused = nil
        } else {
            guard refused != note.id else { return NearbyWire.interval }
            refused = note.id
        }
        return .milliseconds(100)
    }
}

/// In-memory iPad recovery window for exactly one selected sender. Long
/// absences, permission changes and restarts create a different scope.
struct NoteRecovery: Equatable {
    enum Decision: Equatable { case accept, duplicate, ignore }
    private struct Moment: Equatable {
        let date: Date
        let elapsed: ContinuousClock.Instant
    }
    private var scope: UUID?
    private var lost: Moment?
    private var resumed: Moment?
    private var delivered = [NearbyNote]()
    private var withdrawn = Set<UUID>()
    var recovering: Bool { lost != nil }

    mutating func disconnected(date: Date, at now: ContinuousClock.Instant) {
        guard scope != nil, lost == nil || resumed != nil else { return }
        lost = Moment(date: date, elapsed: now)
        resumed = nil
        delivered.removeAll()
        withdrawn.removeAll()
    }

    mutating func connected(date: Date, at now: ContinuousClock.Instant) -> UUID {
        if let resumed, now >= resumed.elapsed.advanced(by: .seconds(15)) {
            self.resumed = nil
            lost = nil
            delivered.removeAll()
            withdrawn.removeAll()
        }
        if let lost, resumed == nil {
            let seconds = date.timeIntervalSince(lost.date)
            if (-5...125).contains(seconds), now >= lost.elapsed, now <= lost.elapsed.advanced(by: .seconds(120)) {
                resumed = Moment(date: date, elapsed: now)
            } else { self = Self() }
        }
        if let scope { return scope }
        let value = UUID()
        scope = value
        return value
    }

    mutating func withdraw(_ id: UUID) {
        if withdrawn.count < 80 { withdrawn.insert(id) }
    }

    /// Keep the identifier of the stored card when the sender issues a
    /// different receipt ID for the same message in this recovery window.
    func originalID(for note: NearbyNote) -> UUID? {
        guard let event = note.created, let scope, note.recovery == scope else { return nil }
        return delivered.first {
            $0.text == note.text && $0.source == note.source &&
                ($0.id == note.id || abs(event.timeIntervalSince($0.created ?? .distantPast)) <= 5)
        }?.id
    }

    func check(_ note: NearbyNote, date: Date, at now: ContinuousClock.Instant) -> Decision {
        guard note.valid, note.silent != true, !withdrawn.contains(note.id) else { return .ignore }
        guard let origin = note.recovery else { return .accept }
        guard origin == scope, let lost, let resumed, let event = note.created,
              now >= resumed.elapsed, now < resumed.elapsed.advanced(by: .seconds(15)),
              (-5...20).contains(date.timeIntervalSince(resumed.date)),
              event >= lost.date.addingTimeInterval(-5), event <= resumed.date.addingTimeInterval(5) else {
            return .ignore
        }
        if let prior = delivered.first(where: { $0.id == note.id }) {
            return prior.text == note.text && prior.source == note.source ? .duplicate : .ignore
        }
        if originalID(for: note) != nil { return .duplicate }
        return delivered.count < 40 ? .accept : .ignore
    }

    mutating func published(_ note: NearbyNote) {
        if note.recovery == scope, scope != nil, delivered.count < 40 { delivered.append(note) }
    }
}

#if canImport(CryptoKit)
import CryptoKit

/// Only the approved pairing key is retained. Per-connection secrets and
/// transcripts are discarded on disconnect, inactivity or radio interruption.
struct NearbyIdentity: Codable, Equatable {
    let key: Data

    var label: String {
        let digest = HMAC<SHA256>.authenticationCode(for: Data("MusePad nearby identity v1".utf8),
                                                     using: SymmetricKey(data: key))
        return digest.prefix(5).map { String(format: "%02X", $0) }.joined()
    }
}

struct NearbyHandshake {
    enum Role: UInt8 { case tablet = 1, phone = 2 }
    private let role: Role
    private let saved: NearbyIdentity?
    private let agreement: Curve25519.KeyAgreement.PrivateKey?
    let hello: Data

    init(role: Role, saved: NearbyIdentity?) {
        self.role = role
        self.saved = saved
        let ephemeral = saved == nil ? Curve25519.KeyAgreement.PrivateKey() : nil
        agreement = ephemeral
        var offer = Data([1, role.rawValue, saved == nil ? 0 : 1])
        offer.append(SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) })
        if let ephemeral { offer.append(ephemeral.publicKey.rawRepresentation) }
        hello = offer
    }

    func accept(_ other: Data) throws -> NearbySession {
        let peer = role == .tablet ? Role.phone : .tablet
        guard other.count == hello.count, other.prefix(3) == Data([1, peer.rawValue, saved == nil ? 0 : 1]) else {
            throw NearbyWire.Problem.wrongPeer
        }
        var transcript = Data("MusePad nearby BLE v1".utf8)
        transcript.append(role == .tablet ? hello : other)
        transcript.append(role == .tablet ? other : hello)
        let identity: NearbyIdentity
        if let saved, saved.key.count == 32 {
            identity = saved
        } else if let agreement {
            let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(other.suffix(32)))
            let shared = try agreement.sharedSecretFromKeyAgreement(with: publicKey)
            let master = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript,
                                                         sharedInfo: Data("pair".utf8), outputByteCount: 32)
            identity = NearbyIdentity(key: master.withUnsafeBytes { Data($0) })
        } else { throw NearbyWire.Problem.invalid }
        return NearbySession(identity: identity, transcript: transcript, tablet: role == .tablet)
    }
}

struct NearbySession {
    let identity: NearbyIdentity
    let comparison: String
    private let tablet: Bool
    private let outbound: SymmetricKey
    private let inbound: SymmetricKey
    private var next: UInt64 = 0
    private var lastChallenge = Data()
    private var sending: Bool

    fileprivate init(identity: NearbyIdentity, transcript: Data, tablet: Bool) {
        self.identity = identity
        self.tablet = tablet
        self.sending = tablet
        let master = SymmetricKey(data: identity.key)
        func key(_ role: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: transcript,
                                   info: Data(role.utf8), outputByteCount: 32)
        }
        outbound = key(tablet ? "tablet" : "phone")
        inbound = key(tablet ? "phone" : "tablet")
        let display = key("visible comparison").withUnsafeBytes { Array($0.prefix(10)) }
        comparison = stride(from: 0, to: display.count, by: 2).map { i in
            String(format: "%02X%02X", display[i], display[i + 1])
        }.joined(separator: " ")
    }

    private var challenge: Data {
        var value = next.bigEndian
        return withUnsafeBytes(of: &value) { Data($0) } + lastChallenge
    }

    /// The first exchange and each following heartbeat must alternate. Both
    /// roles authenticate the sequence, fresh session transcript and previous
    /// random-nonce GCM tag. A future proof cannot be prepared in advance.
    mutating func seal(_ frame: NearbyFrame) throws -> Data {
        guard sending, next < .max, frame.valid(fromTablet: tablet) else { throw NearbyWire.Problem.unexpected }
        let body = try JSONEncoder().encode(frame)
        let box = try AES.GCM.seal(body, using: outbound, authenticating: challenge)
        guard let packet = box.combined, packet.count <= NearbyWire.maximum else { throw NearbyWire.Problem.invalid }
        lastChallenge = box.tag
        sending = false
        next += 1
        return packet
    }

    mutating func open(_ packet: Data) throws -> NearbyFrame {
        guard !sending, next < .max, packet.count <= NearbyWire.maximum else { throw NearbyWire.Problem.unexpected }
        let box = try AES.GCM.SealedBox(combined: packet)
        let bytes = try AES.GCM.open(box, using: inbound, authenticating: challenge)
        let frame = try JSONDecoder().decode(NearbyFrame.self, from: bytes)
        guard frame.valid(fromTablet: !tablet) else { throw NearbyWire.Problem.invalid }
        lastChallenge = box.tag
        sending = true
        next += 1
        return frame
    }
}
#endif
