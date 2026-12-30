import XCTest
@testable import MusePad

final class VideoSpeechTests: XCTestCase {
    private func speechSignal(_ start: Int, count: Int = 480) -> [Int16] {
        (start..<(start + count)).map { index in
            let phase = Double(index) * 2 * .pi / 24_000
            return Int16(4_000 * sin(730 * phase) + 1_900 * sin(1_470 * phase))
        }
    }

    func testRateConversionPreservesSpeedAndBoundaries() {
        let mono = speechSignal(0, count: 960)
        var sender = VideoSpeechRate(), receiver = VideoSpeechRate()
        let first = sender.upsample(Array(mono.prefix(480)))
        let second = sender.upsample(Array(mono.suffix(480)))
        XCTAssertEqual(first.count, 960)
        var all = VideoSpeechRate()
        XCTAssertTrue(first + second == all.upsample(mono))
        let recovered = receiver.downsample(first) + receiver.downsample(second)
        XCTAssertEqual(recovered.count, mono.count)
        var squared = 0.0
        for i in 46..<recovered.count {
            let error = Double(recovered[i]) - Double(mono[i - 23])
            squared += error * error
        }
        XCTAssertLessThan((squared / 914).squareRoot(), 10)
    }

    func testDownsamplingRejectsAboveNyquist() {
        let high = (0..<960).map { Float(sin(Double($0) * .pi * 0.75)) }
        var rate = VideoSpeechRate()
        let low = rate.downsample(high)
        XCTAssertLessThan(VoicePCM.rms(Array(low.dropFirst(32))), 100)
    }

    func testSilenceReplacesPendingMicAndCatchupIsBounded() {
        var pacer = VideoVoiceQueue()
        let voice = VoicePCM.bytes(speechSignal(0))
        pacer.add(voice + voice)
        XCTAssertEqual(pacer.take(now: 0), voice)
        XCTAssertNil(pacer.take(now: 0.01))
        pacer.silencePending()
        pacer.add(Data(count: 1_920))
        XCTAssertEqual(pacer.take(now: 0.02), Data(count: 960))
        XCTAssertEqual(pacer.take(now: 0.04), Data(count: 960))
        for _ in 0..<20 { pacer.add(voice) }
        XCTAssertEqual(pacer.pending, 8)
        XCTAssertNotNil(pacer.take(now: 0.1))
        XCTAssertNil(pacer.take(now: 0.106))
        pacer.discard()
        XCTAssertNil(pacer.take(now: 2))
    }

    func testFortyMillisecondCapturePreservesItsTailBeforeNaturalSilence() {
        let sender = VideoVoiceSender()
        let first = VoicePCM.bytes(speechSignal(0))
        let second = VoicePCM.bytes(speechSignal(480))
        var sent = [Data]()
        XCTAssertTrue(sender.enqueue(first + second, captured: sender.current))
        sender.sendNext(now: 0, prepare: { $0 }, deliver: { sent.append($0) })
        XCTAssertTrue(sender.enqueue(Data(count: 1_920), captured: sender.current))
        for now in [0.021, 0.042, 0.063] {
            sender.sendNext(now: now, prepare: { $0 }, deliver: { sent.append($0) })
        }
        XCTAssertEqual(sent, [first, second, Data(count: 960), Data(count: 960)])
    }

    func testRevocationDuringEncodeAndDelayedCaptureCannotReachHandoff() {
        let sender = VideoVoiceSender()
        let old = sender.current
        let privateAudio = VoicePCM.bytes(speechSignal(0, count: 960))
        let newAudio = VoicePCM.bytes(speechSignal(960))
        var sent = [Data]()
        XCTAssertTrue(sender.enqueue(privateAudio, captured: old))
        sender.sendNext(now: 0, prepare: { data in
            sender.revoke() // The speaker starts while the first block is encoding.
            return data
        }, deliver: { sent.append($0) })
        let held = sender.current
        XCTAssertTrue(sent.isEmpty)
        // The serial queue has not handled the revocation yet.
        sender.sendNext(now: 0.02, prepare: { _ in XCTFail("Revoked capture reached the encoder"); return nil },
                        deliver: { sent.append($0) })
        XCTAssertFalse(sender.enqueue(privateAudio, captured: old))
        let resumed = sender.revoke()
        XCTAssertFalse(sender.applyRevocation(held))
        XCTAssertTrue(sender.applyRevocation(resumed))
        XCTAssertFalse(sender.enqueue(privateAudio, captured: held))
        XCTAssertTrue(sender.enqueue(newAudio, captured: resumed))
        for now in [0.04, 0.061, 0.082] {
            sender.sendNext(now: now, prepare: { $0 }, deliver: { sent.append($0) })
        }
        XCTAssertEqual(sent, [Data(count: 960), newAudio])
        XCTAssertTrue(sender.enqueue(newAudio, captured: resumed))
        sender.revoke()
        sender.discard()
        sender.sendNext(now: 0.12, prepare: { $0 }, deliver: { _ in XCTFail("Sent after stop") })
    }

    func testInterruptRejectsOldTalkspurtUntilSilenceOrMarker() {
        var output = VideoTalkspurt()
        XCTAssertTrue(output.play(now: 0, marked: true, audible: true))
        output.interrupt(now: 0.02)
        for n in 2...12 { XCTAssertFalse(output.play(now: 0.02 * Double(n), marked: false, audible: true)) }
        XCTAssertTrue(output.play(now: 0.26, marked: true, audible: true))
        output.interrupt(now: 0.27)
        XCTAssertFalse(output.play(now: 0.28, marked: false, audible: true))
        XCTAssertTrue(output.play(now: 1, marked: false, audible: true))
    }

    func testMonoTwentyMillisecondTOC() {
        XCTAssertTrue(VideoOpusFrame.valid(Data([8, 4])))
        XCTAssertTrue(VideoOpusFrame.valid(Data([1, 1, 1])))
        XCTAssertTrue(VideoOpusFrame.valid(Data([0xf8, 10, 10])))
        XCTAssertTrue(VideoOpusFrame.valid(Data([0x83, 8, 7])))
        for invalid in [Data(), Data([0x80]), Data([3]), Data([0xfc]), Data([0x83, 0]), Data(count: 2_000)] {
            XCTAssertFalse(VideoOpusFrame.valid(invalid))
        }
    }

    func testPartialOpusPlayoutPreservesEverySampleAndClockPhase() throws {
        var input = VideoSpeechRate(), reference = VideoSpeechRate()
        let samples = input.upsample(speechSignal(0, count: 480 * 12))
        let expected = VoicePCM.bytes(reference.downsample(samples))
        var playout = VideoOpusPlayout()
        var rendered = Data()
        var cursor = 0
        let lengths = [647, 960, 0, 31, 959, 960, 1, 833]
        var part = 0
        while cursor < samples.count {
            let length = min(lengths[part % lengths.count], samples.count - cursor)
            let slice = Array(samples[cursor..<(cursor + length)])
            if let wave = try playout.append(slice) {
                XCTAssertEqual(wave.count, 960)
                rendered.append(wave)
            }
            cursor += length
            part += 1
            XCTAssertEqual(playout.pending, cursor % 960)
            XCTAssertEqual(rendered.count, cursor / 960 * 960)
        }
        XCTAssertTrue(rendered == expected)
    }

    func testResetDropsOpusRemainderAndFilterHistory() throws {
        var playout = VideoOpusPlayout()
        let loud = [Float](repeating: 0.5, count: 960)
        XCTAssertNotNil(try playout.append(loud))
        XCTAssertNil(try playout.append(Array(loud.prefix(647))))
        XCTAssertEqual(playout.pending, 647)
        playout.reset()
        XCTAssertEqual(playout.pending, 0)
        XCTAssertNil(try playout.append([Float](repeating: 0, count: 313)))
        let quiet = try playout.append([Float](repeating: 0, count: 647))
        XCTAssertEqual(quiet, Data(count: 960))
        XCTAssertThrowsError(try playout.append(loud + [1]))
        XCTAssertEqual(playout.pending, 0)
    }

    #if canImport(AVFAudio)
    func testNativeOpusRoundTrip() throws {
        XCTAssertTrue(VideoOpus.available())
        let send = try VideoOpus(), receive = try VideoOpus()
        var emitted = 0
        var decoded = [Int16]()
        for index in 0..<20 {
            let voice = VoicePCM.bytes(speechSignal(index * 480))
            guard let packet = try send.encode(voice) else { continue }
            XCTAssertTrue(VideoOpusFrame.valid(packet))
            emitted += 1
            if let wave = try receive.decode(packet) {
                XCTAssertEqual(wave.count, 960)
                decoded += VoicePCM.samples(wave)
            }
        }
        XCTAssertGreaterThan(emitted, 15)
        XCTAssertGreaterThan(decoded.count, 14 * 480)
        XCTAssertGreaterThan(VoicePCM.rms(decoded), 200)
        // A single priming delay is acceptable. It must not accrue again
        // with every packet or the call will gradually lose speech.
        let initialLag = emitted - decoded.count / 480
        for index in 20..<120 {
            guard let packet = try send.encode(VoicePCM.bytes(speechSignal(index * 480))) else { continue }
            emitted += 1
            if let wave = try receive.decode(packet) {
                XCTAssertEqual(wave.count, 960)
                decoded += VoicePCM.samples(wave)
            }
        }
        XCTAssertGreaterThan(emitted, 110)
        XCTAssertEqual(emitted - decoded.count / 480, initialLag)
        receive.resetOutput()
        var quiet = [Int16]()
        for _ in 0..<6 {
            if let packet = try send.encode(Data(count: 960)), let wave = try receive.decode(packet) {
                quiet += VoicePCM.samples(wave)
            }
        }
        XCTAssertGreaterThan(quiet.count, 960)
        XCTAssertLessThan(VoicePCM.rms(Array(quiet.suffix(960))), 100)
    }
    #endif
}
