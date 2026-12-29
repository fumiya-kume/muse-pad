#if canImport(CryptoKit)
import Foundation
import CryptoKit
import CommonCrypto

/// RFC 3711 AES_CM_128_HMAC_SHA1_80. AES and HMAC operations are provided
/// entirely by Apple. The media and control protocols use distinct key labels.
struct VideoSecureKeys {
    private let encryption: Data
    private let salt: Data
    private let authentication: SymmetricKey

    init(master: Data, control: Bool) throws {
        guard master.count == 30 else { throw VideoError.protection }
        let key = Data(master.prefix(16))
        let padded = Data(master.suffix(14)) + Data([0, 0])
        func derive(_ label: UInt8, count: Int) throws -> Data {
            var initial = padded
            // The label precedes the six-byte key index, zero at KDR = 0.
            initial[7] ^= label
            return try Self.aes(Data(count: count), key: key, counter: initial)
        }
        let base: UInt8 = control ? 3 : 0
        encryption = try derive(base, count: 16)
        authentication = SymmetricKey(data: try derive(base + 1, count: 20))
        salt = try derive(base + 2, count: 14) + Data([0, 0])
    }

    private static func aes(_ input: Data, key: Data, counter: Data) throws -> Data {
        guard key.count == 16, counter.count == 16 else { throw VideoError.protection }
        if input.isEmpty { return Data() }
        var context: CCCryptorRef?
        let status = key.withUnsafeBytes { (keyBytes: UnsafeRawBufferPointer) in
            counter.withUnsafeBytes { (iv: UnsafeRawBufferPointer) in
                CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR),
                                        CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                        iv.baseAddress, keyBytes.baseAddress, keyBytes.count,
                                        nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &context)
            }
        }
        guard status == kCCSuccess, let context else { throw VideoError.protection }
        defer { CCCryptorRelease(context) }
        var output = Data(count: input.count)
        var written = 0
        let update = input.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            output.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
                CCCryptorUpdate(context, source.baseAddress, source.count,
                                target.baseAddress, target.count, &written)
            }
        }
        guard update == kCCSuccess, written == input.count else { throw VideoError.protection }
        return output
    }

    private func transform(_ body: Data, source: UInt32, index: UInt64) throws -> Data {
        var iv = salt
        for j in 0..<4 { iv[7 - j] ^= UInt8(truncatingIfNeeded: source >> (8 * j)) }
        for j in 0..<6 { iv[13 - j] ^= UInt8(truncatingIfNeeded: index >> (8 * j)) }
        return try Self.aes(body, key: encryption, counter: iv)
    }

    private func mac(_ input: Data) -> Data {
        Data(HMAC<Insecure.SHA1>.authenticationCode(for: input, using: authentication))
    }

    private func verified(_ input: Data, tag: Data) -> Bool {
        guard tag.count == 10 else { return false }
        // Reconstitute a full-size candidate so CryptoKit also performs the
        // timing-safe comparison for this profile's truncated authenticator.
        let candidate = tag + mac(input).suffix(10)
        return HMAC<Insecure.SHA1>.isValidAuthenticationCode(candidate, authenticating: input,
                                                             using: authentication)
    }

    func sealRTP(_ data: Data, index: UInt64) throws -> Data {
        guard let count = VideoRTP.headerSize(data), index < (1 << 48),
              data.video16(2) == UInt16(truncatingIfNeeded: index) else { throw VideoError.protection }
        var packet = Data(data.prefix(count))
        let body = try transform(Data(data.dropFirst(count)), source: data.video32(8), index: index)
        packet.append(body)
        var signed = packet
        signed.videoAppend(UInt32(index >> 16))
        packet.append(mac(signed).prefix(10))
        return packet
    }

    func openRTP(_ data: Data, index: UInt64) throws -> VideoRTP {
        guard data.count >= 23, index < (1 << 48) else { throw VideoError.protection }
        let packet = Data(data.dropLast(10))
        var signed = packet
        signed.videoAppend(UInt32(index >> 16))
        guard verified(signed, tag: Data(data.suffix(10))),
              let count = VideoRTP.headerSize(packet) else { throw VideoError.protection }
        let body = try transform(Data(packet.dropFirst(count)), source: packet.video32(8), index: index)
        guard let result = VideoRTP(Data(packet.prefix(count)) + body) else { throw VideoError.sample }
        return result
    }

    func sealControl(_ data: Data, index: UInt32) throws -> Data {
        guard data.count >= 8, index < 0x80000000 else { throw VideoError.protection }
        var packet = Data(data.prefix(8))
        let body = try transform(Data(data.dropFirst(8)), source: data.video32(4), index: UInt64(index))
        packet.append(body)
        packet.videoAppend(index | 0x80000000)
        let tag = mac(packet)
        packet.append(tag.prefix(10))
        return packet
    }

    func openControl(_ data: Data, index: UInt32) throws -> Data {
        guard data.count >= 22, index < 0x80000000,
              data.video32(data.count - 14) == index | 0x80000000,
              verified(Data(data.dropLast(10)), tag: Data(data.suffix(10))) else { throw VideoError.protection }
        let body = try transform(Data(data.dropFirst(8).dropLast(14)), source: data.video32(4), index: UInt64(index))
        return Data(data.prefix(8)) + body
    }
}

struct VideoSecureChannel {
    private let rtp: VideoSecureKeys
    private let control: VideoSecureKeys
    private var sources = [UInt32: VideoReplay]()
    private var reports = [UInt32: VideoReplay]()
    private var lastVoice: UInt64?
    private var voiceClock: VideoVoiceClock
    private var feedbackIndex: UInt32 = 1

    init(master: Data, voiceClock: VideoVoiceClock = VideoVoiceClock()) throws {
        rtp = try VideoSecureKeys(master: master, control: false)
        control = try VideoSecureKeys(master: master, control: true)
        self.voiceClock = voiceClock
    }

    mutating func sendVoice(_ frame: Data?) throws -> Data? {
        guard let next = voiceClock.packet(frame) else { return nil }
        return try rtp.sealRTP(next.data, index: next.index)
    }

    mutating func requestPicture() throws -> Data {
        let packet = try control.sealControl(VideoRTP.pictureLoss, index: feedbackIndex)
        feedbackIndex += 1
        return packet
    }

    /// Authentication failures, wrong stream IDs and RTCP (including BYE)
    /// cannot be mistaken for fresh incoming media by the owning transport.
    mutating func receive(_ data: Data) -> VideoRTP? {
        guard (22...65_535).contains(data.count), let first = data.first, first >> 6 == 2 else { return nil }
        if VideoRTP.isControl(data) {
            _ = acceptReport(data)
            return nil
        }
        let source = data.video32(8)
        let type = data[data.startIndex + 1] & 127
        guard (source == 200 && type == 111) || (source == 201 && type == 127) else { return nil }
        var window = sources[source] ?? VideoReplay()
        guard let index = window.estimate(data.video16(2)), window.admits(index),
              let packet = try? rtp.openRTP(data, index: index) else { return nil }
        if source == 200 {
            guard packet.payload.count <= 1_275, lastVoice.map({ index > $0 }) ?? true else { return nil }
            lastVoice = index
        }
        window.accept(index)
        sources[source] = window
        return packet
    }

    @discardableResult
    mutating func acceptReport(_ data: Data) -> Bool {
        guard (22...65_535).contains(data.count), VideoRTP.isControl(data) else { return false }
        let source = data.video32(4)
        guard source == 200 || source == 201 else { return false }
        let index = data.video32(data.count - 14) & 0x7fff_ffff
        var window = reports[source] ?? VideoReplay()
        guard window.admits(UInt64(index)),
              let clear = try? control.openControl(data, index: index) else { return false }
        var offset = 0
        while offset < clear.count {
            guard clear.count - offset >= 4, clear[offset] >> 6 == 2,
                  (192...223).contains(clear[offset + 1]) else { return false }
            let length = 4 * (Int(clear.video16(offset + 2)) + 1)
            guard length <= clear.count - offset else { return false }
            if clear[offset] & 32 != 0 {
                let padding = Int(clear[offset + length - 1])
                guard offset + length == clear.count, padding > 0, padding <= length - 4 else { return false }
            }
            offset += length
        }
        window.accept(UInt64(index))
        reports[source] = window
        return true
    }
}
#endif
