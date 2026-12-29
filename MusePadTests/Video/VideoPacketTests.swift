import XCTest
@testable import MusePad
#if canImport(CryptoKit)
import CryptoKit
import CommonCrypto
#endif

final class VideoPacketTests: XCTestCase {
    func testHeaderExtensionsSourcesAndPadding() throws {
        var data = Data([0xb1, 255, 0xff, 0xfe, 0, 1, 2, 3, 0, 0, 0, 201,
                         0, 0, 0, 7, 0xbe, 0xde, 0, 1, 32, 1, 0, 0, 65, 92, 0, 0, 3])
        let packet = try XCTUnwrap(VideoRTP(data))
        XCTAssertTrue(packet.marked)
        XCTAssertEqual(packet.sequence, 65_534)
        XCTAssertEqual(packet.source, 201)
        XCTAssertEqual(packet.timestamp, 0x010203)
        XCTAssertEqual(packet.type, 127)
        XCTAssertEqual(packet.payload, Data([65, 92]))
        for i in 0..<25 { XCTAssertNil(VideoRTP(Data(data.prefix(i)))) }
        data[28] = 0
        XCTAssertNil(VideoRTP(data))
        data[28] = 3
        data[19] = 7
        XCTAssertNil(VideoRTP(data))
        for value in 0...255 {
            XCTAssertEqual(VideoRTP.isControl(Data([128, UInt8(value)])), (192...223).contains(value))
        }
    }

    func testVoiceClockRollsBothFieldsAndCountsEncoderDelay() throws {
        var clock = VideoVoiceClock(sequence: 65_535, timestamp: UInt32.max - 959)
        XCTAssertNil(clock.packet(nil))
        let first = try XCTUnwrap(clock.packet(Data([7])))
        let original = try XCTUnwrap(VideoRTP(first.data))
        XCTAssertEqual(original.timestamp, 0)
        XCTAssertFalse(original.marked)
        XCTAssertEqual(original.sequence, 65_535)
        XCTAssertEqual(original.type, 111)
        XCTAssertEqual(original.source, 100)
        XCTAssertNil(clock.packet(Data()))
        let second = try XCTUnwrap(clock.packet(Data([8])))
        XCTAssertEqual(second.index, 65_536)
        XCTAssertEqual(VideoRTP(second.data)?.timestamp, 1_920)
        XCTAssertEqual(VideoRTP(second.data)?.sequence, 0)
    }

    func testRolloverAndReplayWindowAtExactLimits() throws {
        var state = VideoReplay()
        state.accept(65_531)
        XCTAssertEqual(state.estimate(0), 65_536)
        state.accept(65_536)
        XCTAssertEqual(state.estimate(65_535), 65_535)
        XCTAssertFalse(state.admits(65_531))
        XCTAssertTrue(state.admits(65_535))
        XCTAssertTrue(state.admits(65_536 - 63))
        XCTAssertFalse(state.admits(65_536 - 64))
        state.accept(65_536 - 63)
        XCTAssertFalse(state.admits(65_536 - 63))
        state.accept(66_536)
        XCTAssertTrue(state.admits(66_535))
        XCTAssertFalse(state.admits(65_536))
        var start = VideoReplay()
        start.accept(1)
        XCTAssertNil(start.estimate(65_535))
    }

    #if canImport(CryptoKit)
    func testAuthenticatedVoiceAcrossWrapAndIsolatedVideo() throws {
        let master = LinkWire.randomBytes(30)
        var channel = try VideoSecureChannel(master: master)
        let protect = try VideoSecureKeys(master: master, control: false)
        func packet(_ index: UInt64, video: Bool = false) throws -> Data {
            var raw = Data([128, video ? 255 : 111])
            raw.videoAppend(UInt16(truncatingIfNeeded: index))
            raw.videoAppend(UInt32(1234))
            raw.videoAppend(UInt32(video ? 201 : 200))
            raw.append(contentsOf: [0x41, 0, 0, 3, 7, 1])
            return try protect.sealRTP(raw, index: index)
        }
        let original = try packet(65_534)
        XCTAssertEqual(channel.receive(original)?.sequence, 65_534)
        XCTAssertNil(channel.receive(original))
        for position in [0, 5, 11, 12, 18, 27] {
            var damaged = try packet(65_536)
            damaged[position] ^= 1
            XCTAssertNil(channel.receive(damaged))
        }
        XCTAssertEqual(try channel.receive(packet(65_536))?.sequence, 0)
        XCTAssertNil(try channel.receive(packet(65_535)))
        XCTAssertEqual(try channel.receive(packet(65_537))?.sequence, 1)
        XCTAssertEqual(try channel.receive(packet(1, video: true))?.source, 201)
        XCTAssertNil(try channel.receive(packet(1, video: true)))
        let own = try XCTUnwrap(channel.sendVoice(Data([1, 2, 3])))
        XCTAssertNil(channel.receive(own))
    }

    func testFeedbackAndEncryptedControlNeverCountAsMedia() throws {
        let master = LinkWire.randomBytes(30)
        let control = try VideoSecureKeys(master: master, control: true)
        var channel = try VideoSecureChannel(master: master)
        for n in 1...3 {
            let pli = try channel.requestPicture()
            XCTAssertEqual(pli.video32(12), 0x80000000 | UInt32(n))
            let body = try control.openControl(pli, index: UInt32(n))
            XCTAssertEqual(body, VideoRTP.pictureLoss)
        }
        let report = Data([129, 203, 0, 1, 0, 0, 0, 200])
        let secure = try control.sealControl(report, index: 1)
        var forged = secure
        forged[forged.count - 1] ^= 8
        XCTAssertFalse(channel.acceptReport(forged))
        XCTAssertTrue(channel.acceptReport(secure))
        XCTAssertFalse(channel.acceptReport(secure))
        let next = try control.sealControl(report, index: 2)
        XCTAssertNil(channel.receive(next))
        XCTAssertFalse(channel.acceptReport(next))
        XCTAssertNil(channel.receive(report))
    }

    /// Verify independent counter packing using native single-block AES and
    /// a fresh synthetic master. Never print or persist session material.
    func testNativeBlockCheckOfFirstMediaPacket() throws {
        let master = LinkWire.randomBytes(30)
        let channelKeys = try VideoSecureKeys(master: master, control: false)
        func block(_ key: Data, _ input: Data) throws -> Data {
            var output = Data(count: 16)
            var written = 0
            let result = key.withUnsafeBytes { (k: UnsafeRawBufferPointer) in
                input.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
                    output.withUnsafeMutableBytes { (o: UnsafeMutableRawBufferPointer) in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                                k.baseAddress, 16, nil, p.baseAddress, 16, o.baseAddress, 16, &written)
                    }
                }
            }
            guard result == kCCSuccess && written == 16 else { throw VideoError.protection }
            return output
        }
        let rawKey = Data(master.prefix(16))
        let base = Data(master.dropFirst(16)) + Data(count: 2)
        let mediaKey = try block(rawKey, base)
        var label = base
        label[7] ^= 2
        var iv = try block(rawKey, label)
        iv[7] ^= 100
        iv[11] ^= 1
        iv[12] ^= 0x12
        iv[13] ^= 0x34
        iv[14] = 0
        iv[15] = 0
        let expected = try block(mediaKey, iv)
        let media = Data([128, 111, 0x12, 0x34, 0, 0, 0, 8, 0, 0, 0, 100]) + Data(count: 16)
        let packet = try channelKeys.sealRTP(media, index: 0x11234)
        XCTAssertTrue(packet.subdata(in: 12..<28) == expected)
        label = base
        label[7] ^= 1
        var auth = try block(rawKey, label)
        label[15] = 1
        auth.append(try block(rawKey, label).prefix(4))
        let message = Data(packet.dropLast(10)) + Data([0, 0, 0, 1])
        let tag = HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: auth))
        XCTAssertTrue(Data(tag).prefix(10) == packet.suffix(10))
    }
    #endif
}
