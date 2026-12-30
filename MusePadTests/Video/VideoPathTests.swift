import XCTest
@testable import MusePad
#if canImport(CryptoKit)
import CryptoKit
#endif

final class VideoPathTests: XCTestCase {
    private func paths() throws -> [VideoPath] {
        var wire = Data([0, 0x2c, 0x18, 1, 65])
        for address in ["192.0.2.1", "2001:db8::1"] {
            wire.append(contentsOf: [0x18, UInt8(address.utf8.count)])
            wire.append(Data(address.utf8))
        }
        wire.append(contentsOf: [0, 0])
        let addresses = try VideoAnswer(wire).addresses
        XCTAssertEqual(addresses.count, 2)
        return addresses.flatMap { [VideoPath(address: $0, tcp: false), VideoPath(address: $0, tcp: true)] }
    }

    func testNullFramesFragmentationAndCoalescing() throws {
        let first = Data(repeating: 7, count: 301)
        let last = Data([1, 2, 3])
        let stream = try XCTUnwrap(VideoTCPFrames.wrap(first)) + Data([0, 0]) + XCTUnwrap(VideoTCPFrames.wrap(last))
        for split in 0...stream.count {
            var framer = VideoTCPFrames()
            var received = [Data]()
            try framer.accept(Data(stream.prefix(split))) { received.append($0) }
            try framer.accept(Data(stream.dropFirst(split))) { received.append($0) }
            XCTAssertEqual(received, [first, last])
        }
        XCTAssertNil(VideoTCPFrames.wrap(Data(count: 65_536)))
    }

    func testEachTransportWinsAndOnlyOnePathGetsNominated() throws {
        let all = try paths()
        for winner in all {
            var consent = VideoConsent()
            let other = try XCTUnwrap(all.first { $0 != winner })
            for path in all { consent.ready(path, now: 0) }
            let initial = consent.checks(now: 0)
            XCTAssertEqual(initial.count, 4)
            XCTAssertTrue(initial.allSatisfy { !$0.nominate })
            XCTAssertTrue(consent.checks(now: 0.1).isEmpty)
            XCTAssertEqual(consent.checks(now: 0.2).count, 4)
            let reply = try XCTUnwrap(initial.first { $0.path == winner })
            XCTAssertFalse(consent.consume(reply.transaction, path: other, now: 0.3))
            XCTAssertTrue(consent.consume(reply.transaction, path: winner, now: 0.3))
            XCTAssertFalse(consent.consume(reply.transaction, path: winner, now: 0.3))
            XCTAssertEqual(consent.selected, winner)
            consent.ready(other, now: 0.4) // late DNS result
            let nominated = consent.checks(now: 0.4)
            XCTAssertEqual(nominated.map(\.path), [winner])
            XCTAssertTrue(try XCTUnwrap(nominated.first).nominate)
            XCTAssertTrue(consent.checks(now: 4.39).isEmpty)
            XCTAssertEqual(consent.checks(now: 4.4).count, 1)
        }
    }

    func testExpiredTransactionsAndOutstandingLimit() throws {
        let all = try paths()
        var consent = VideoConsent()
        for path in all { consent.ready(path, now: 0) }
        let expired = try XCTUnwrap(consent.checks(now: 0).first)
        XCTAssertFalse(consent.consume(expired.transaction, path: expired.path, now: 5.01))
        for i in 1...100 {
            _ = consent.checks(now: Double(i) * 0.21)
            XCTAssertLessThanOrEqual(consent.pending, 64)
        }
        consent.remove(expired.path)
        XCTAssertFalse(consent.checks(now: 22).contains { $0.path == expired.path })
    }

    func testConsentAndAcceptedRTPHaveIndependentClocks() throws {
        let all = try paths()
        let path = try XCTUnwrap(all.first)
        let loser = try XCTUnwrap(all.last)
        var consent = VideoConsent()
        consent.ready(path, now: 0)
        let check = try XCTUnwrap(consent.checks(now: 0).first)
        XCTAssertTrue(consent.consume(check.transaction, path: path, now: 0))
        var mediaOnly = consent
        for n in 1...29 { mediaOnly.receivedRTP(on: path, now: Double(n)) }
        XCTAssertNil(mediaOnly.failure(now: 29.99))
        XCTAssertEqual(mediaOnly.failure(now: 30), "consent_lost")
        for t in [0.0, 4.0, 8.0] {
            let fresh = try XCTUnwrap(consent.checks(now: t).first)
            XCTAssertTrue(consent.consume(fresh.transaction, path: path, now: t + 0.1))
            consent.receivedRTP(on: loser, now: t + 0.2)
        }
        XCTAssertNil(consent.failure(now: 9.99))
        XCTAssertEqual(consent.failure(now: 10), "media_lost")
        consent.receivedRTP(on: path, now: 11)
        XCTAssertEqual(consent.failure(now: 11), "media_lost")
    }

    func testFeedbackAtConnectThenAfterDisplayAndLoss() {
        var feedback = VideoFeedback(now: 100)
        XCTAssertTrue(feedback.shouldSend(now: 100))
        feedback.displayed(now: 100.1)
        XCTAssertFalse(feedback.shouldSend(now: 101))
        XCTAssertTrue(feedback.shouldSend(now: 101.1))
        feedback.recover()
        XCTAssertFalse(feedback.shouldSend(now: 102))
        XCTAssertTrue(feedback.shouldSend(now: 102.1))
        XCTAssertTrue(feedback.stalled(now: 103))
        feedback.displayed(now: 103)
        XCTAssertFalse(feedback.stalled(now: 103.1))
        XCTAssertFalse(feedback.shouldSend(now: 103.1))
    }

    #if canImport(CryptoKit)
    func testBindingAuthenticationNominationAndFingerprint() throws {
        let answer = try VideoAnswer(Data([0, 0x2c, 0x18, 2, 97, 98, 0, 0]))
        let secrets = VideoSecrets()
        let key = SymmetricKey(data: Data(secrets.serverPassword.utf8))
        let binding = VideoBinding(answer: answer, secrets: secrets)
        var tie: UInt64?
        for path in try paths() {
            for nominate in [false, true] {
                let check = VideoCheck(path: path, transaction: LinkWire.randomBytes(12), time: 0, nominate: nominate)
                let request = binding.request(check)
                XCTAssertEqual(request.video16(0), 1)
                XCTAssertEqual(Int(request.video16(2)), request.count - 20)
                XCTAssertEqual(request.video32(4), 0x2112a442)
                XCTAssertTrue(request.subdata(in: 8..<20) == check.transaction)
                XCTAssertEqual(request.video16(20), 6)
                XCTAssertEqual(request.video16(22), 7)
                XCTAssertTrue(request.subdata(in: 24..<31) == Data(("ab:" + secrets.clientName).utf8))
                XCTAssertEqual(request.video16(32), 0x24)
                XCTAssertEqual(request.video32(36), path.tcp ? 0x5affffff : 0x6effffff)
                XCTAssertEqual(request.video16(40), 0x802a)
                let value = UInt64(request.video32(44)) << 32 | UInt64(request.video32(48))
                if let tie { XCTAssertTrue(tie == value) } else { tie = value }
                if nominate { XCTAssertEqual(request.video32(52), 0x00250000) }
                let offset = nominate ? 56 : 52
                XCTAssertEqual(request.video32(offset), 0x00080014)
                var signed = Data(request.prefix(offset))
                signed.videoSetLength(offset + 4)
                XCTAssertTrue(HMAC<Insecure.SHA1>.isValidAuthenticationCode(
                    request.subdata(in: (offset + 4)..<(offset + 24)), authenticating: signed, using: key))
                XCTAssertEqual(request.video32(offset + 24), 0x80280004)
                XCTAssertEqual(request.video32(offset + 28), VideoBinding.fingerprint(Data(request.dropLast(8))))
                var success = Data(request.prefix(20))
                success[0] = 1
                success.videoSetLength(24)
                let tag = HMAC<Insecure.SHA1>.authenticationCode(for: success, using: key)
                success.append(contentsOf: [0, 8, 0, 20])
                success.append(Data(tag))
                XCTAssertTrue(binding.verifiedTransaction(success) == check.transaction)
                success.videoSetLength(32)
                let fingerprint = VideoBinding.fingerprint(success)
                success.videoAppend(UInt32(0x80280004))
                success.videoAppend(fingerprint)
                XCTAssertTrue(binding.verifiedTransaction(success) == check.transaction)
                for index in [0, 5, 10, 23, 24, 48] {
                    var damaged = success
                    damaged[index] ^= 1
                    XCTAssertNil(binding.verifiedTransaction(damaged))
                }
                var untrusted = Data(success.prefix(20))
                untrusted.videoSetLength(8)
                let crc = VideoBinding.fingerprint(untrusted)
                untrusted.videoAppend(UInt32(0x80280004))
                untrusted.videoAppend(crc)
                XCTAssertNil(binding.verifiedTransaction(untrusted))
            }
        }
    }
    #endif
}

extension VideoPathTests {
    func testCongestedUDPDoesNotTearDownTheSocketOrExtendTheMediaDeadline() throws {
        for path in try paths() {
            for code: POSIXErrorCode in [.EAGAIN, .EINTR, .ENOBUFS, .ENETUNREACH, .ETIMEDOUT] {
                XCTAssertEqual(path.canDropDatagram(code), !path.tcp)
            }
            XCTAssertFalse(path.canDropDatagram(.EBADF))
            var consent = VideoConsent()
            consent.ready(path, now: 0)
            let check = try XCTUnwrap(consent.checks(now: 0).first)
            XCTAssertTrue(consent.consume(check.transaction, path: path, now: 0))
            consent.receivedRTP(on: path, now: 1)
            consent.ready(path, now: 10)
            XCTAssertNil(consent.failure(now: 10.99))
            XCTAssertEqual(consent.failure(now: 11), "media_lost")
        }
    }
}
