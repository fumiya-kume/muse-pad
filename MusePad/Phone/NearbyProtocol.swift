import Foundation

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

struct NearbyNote: Codable, Equatable {
    var id: UUID
    var text: String
    var source: String

    var valid: Bool {
        guard !source.isEmpty, source.utf8.count <= 100,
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

    enum CodingKeys: String, CodingKey {
        case accepted = "a", acceptsNotes = "b", note = "n", receipt = "r", withdrawn = "w"
    }

    func valid(fromTablet: Bool) -> Bool {
        if !accepted && (acceptsNotes || note != nil || receipt != nil || withdrawn != nil) { return false }
        if fromTablet { return note == nil && withdrawn == nil }
        return !acceptsNotes && receipt == nil && !(note != nil && withdrawn != nil) && (note?.valid ?? true)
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
