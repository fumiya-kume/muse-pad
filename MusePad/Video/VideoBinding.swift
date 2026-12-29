#if canImport(CryptoKit)
import Foundation
import CryptoKit
import zlib

/// An ICE-controlling short-term-credential client. The peer's fragment is the
/// one that actually came back in the answer, independent of the proposed one.
struct VideoBinding {
    private let username: Data
    private let password: SymmetricKey
    private let tieBreaker = UInt64.random(in: .min ... .max)
    private static let cookie: UInt32 = 0x2112a442

    init(answer: VideoAnswer, secrets: VideoSecrets) {
        username = Data((answer.username + ":" + secrets.clientName).utf8)
        password = SymmetricKey(data: Data(secrets.serverPassword.utf8))
    }

    private static func append(_ type: UInt16, _ value: Data, to data: inout Data) {
        data.videoAppend(type)
        data.videoAppend(UInt16(value.count))
        data.append(value)
        while !data.count.isMultiple(of: 4) { data.append(0) }
    }

    static func fingerprint(_ data: Data) -> UInt32 {
        let checksum = data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            crc32(0, buffer.bindMemory(to: UInt8.self).baseAddress, UInt32(buffer.count))
        }
        return UInt32(truncatingIfNeeded: checksum) ^ 0x5354554e
    }

    func request(_ check: VideoCheck) -> Data {
        var message = Data([0, 1, 0, 0])
        message.videoAppend(Self.cookie)
        message.append(check.transaction)
        Self.append(6, username, to: &message)
        var priority = Data()
        priority.videoAppend(UInt32(check.path.tcp ? 0x5affffff : 0x6effffff))
        Self.append(0x0024, priority, to: &message)
        Self.append(0x802a, LinkWire.bigEndian(tieBreaker), to: &message)
        if check.nominate { Self.append(0x0025, Data(), to: &message) }
        message.videoSetLength(message.count - 20 + 24)
        let integrity = HMAC<Insecure.SHA1>.authenticationCode(for: message, using: password)
        Self.append(8, Data(integrity), to: &message)
        message.videoSetLength(message.count - 20 + 8)
        var fingerprint = Data()
        fingerprint.videoAppend(Self.fingerprint(message))
        Self.append(0x8028, fingerprint, to: &message)
        return message
    }

    func verifiedTransaction(_ data: Data) -> Data? {
        guard (44...65_535).contains(data.count), data.count.isMultiple(of: 4),
              data.video16(0) == 0x0101, Int(data.video16(2)) == data.count - 20,
              data.video32(4) == Self.cookie else { return nil }
        let packet = Data(data)
        var cursor = 20
        var integrity = false
        while cursor < packet.count {
            guard cursor + 4 <= packet.count else { return nil }
            let type = packet.video16(cursor)
            let length = Int(packet.video16(cursor + 2))
            let value = cursor + 4
            let end = value + length
            let aligned = (end + 3) & ~3
            guard aligned <= packet.count else { return nil }
            switch type {
            case 8:
                guard !integrity, length == 20 else { return nil }
                var signed = Data(packet.prefix(cursor))
                signed.videoSetLength(end - 20)
                let tag = packet.subdata(in: value..<end)
                guard HMAC<Insecure.SHA1>.isValidAuthenticationCode(tag, authenticating: signed,
                                                                    using: password) else { return nil }
                integrity = true
            case 0x8028:
                guard integrity, length == 4, end == packet.count,
                      packet.video32(value) == Self.fingerprint(Data(packet.prefix(cursor))) else { return nil }
            case 0x0020, 0x0001:
                guard !integrity, (length == 8 || length == 20), packet[value] == 0,
                      packet[value + 1] == (length == 8 ? 1 : 2) else { return nil }
            default:
                guard !integrity, type & 0x8000 != 0 else { return nil }
            }
            cursor = aligned
        }
        guard integrity else { return nil }
        return packet.subdata(in: 8..<20)
    }
}
#endif
