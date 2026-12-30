import XCTest
@testable import MusePad
#if os(iOS)
import AVFoundation
#endif

final class SpokenPlaybackTests: XCTestCase {
    func testQuietVoiceRecoversGraduallyToAtMostFourteenDecibels() {
        var playback = SpokenPlayback()
        let speech = [Int16](repeating: 380, count: 480)
        let first = playback.level(speech)
        let second = playback.level(speech)
        XCTAssertGreaterThan(first[479], first[0])
        XCTAssertGreaterThan(second[479], first[479])
        var final = second
        for _ in 0..<60 { final = playback.level(speech) }
        XCTAssertGreaterThan(final[479], 1_800)
        XCTAssertLessThanOrEqual(20 * log10(Double(final[479]) / 380), 14)
    }

    func testSilenceAndLowNoiseDoNotIncreaseAmplificationOrOpenTheGate() {
        var playback = SpokenPlayback()
        let noise = [Int16](repeating: 290, count: 480)
        for _ in 0..<10 { XCTAssertEqual(playback.level(noise), noise) }
        XCTAssertEqual(playback.gain, 1)
        _ = playback.level([Int16](repeating: 470, count: 480))
        let before = playback.gain
        XCTAssertEqual(playback.level(noise), noise)
        XCTAssertEqual(playback.gain, before)
        let quiet = [Int16](repeating: 0, count: 480)
        for _ in 0..<25 { XCTAssertEqual(playback.level(quiet), quiet) }
        XCTAssertEqual(playback.gain, 1)
    }

    func testTransientPeaksAndAlreadyLoudSpeechArePreserved() {
        var playback = SpokenPlayback()
        let loud = [Int16](repeating: -8_000, count: 480)
        XCTAssertEqual(playback.level(loud), loud)
        for _ in 0..<30 { _ = playback.level([Int16](repeating: 400, count: 480)) }
        var peak = [Int16](repeating: 400, count: 480)
        peak[95] = .min
        peak[330] = .max
        XCTAssertEqual(playback.level(peak), peak)
        XCTAssertEqual(playback.level(loud), loud)
    }

    func testPlaybackWavePreservesTheDecoderRateAndAllSamples() {
        let samples: [Int16] = [.min, 0, 23, -78, .max]
        let wave = VoicePCM.waveFile(samples, at: 24_000)
        XCTAssertEqual(Data(wave[24..<28]), Data([0xc0, 0x5d, 0, 0]))
        XCTAssertEqual(VoicePCM.samples(Data(wave.dropFirst(44))), samples)
    }

    #if os(iOS)
    private func buffer(_ values: [Float], rate: Double = 22_050) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let value = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format,
                                                  frameCapacity: AVAudioFrameCount(max(1, values.count))))
        value.frameLength = AVAudioFrameCount(values.count)
        let target = try XCTUnwrap(value.floatChannelData?[0])
        for (index, sample) in values.enumerated() { target[index] = sample }
        return value
    }

    func testLocalSpeechStreamsBorrowedDataOnceAndWaitsForTheSpeaker() throws {
        for rate in [16_000.0, 22_050, 24_000, 44_100, 48_000] {
            let feed = LocalSpeechFeed()
            let source = try buffer([0.125, -0.5, 0.75], rate: rate)
            feed.receiver(source)
            source.floatChannelData?[0][0] = 0
            guard case .play(let first) = try feed.next(at: 0) else { return XCTFail("Waited for end of speech") }
            XCTAssertEqual(first.format.sampleRate, rate)
            XCTAssertEqual(first.floatChannelData?[0][0], 0.125)
            XCTAssertEqual(first.floatChannelData?[0][1], -0.5)
            feed.receiver(try buffer([0, 0], rate: rate))
            feed.receiver(try buffer([]))
            feed.receiver(source)
            guard case .play(let silence) = try feed.next(at: 0.01) else { return XCTFail("Lost a pause") }
            XCTAssertEqual(silence.frameLength, 2)
            XCTAssertEqual(silence.floatChannelData?[0][0], 0)
            feed.played(frames: first.frameLength, at: 0.02)
            guard case .wait = try feed.next(at: 0.03) else { return XCTFail("Ended before playback") }
            feed.played(frames: silence.frameLength, at: 0.04)
            guard case .finished = try feed.next(at: 0.05) else { return XCTFail("Extra playback") }
        }
    }

    func testLocalSpeechIntegerPCMAndLatencyAwareQueue() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                  sampleRate: 24_000, channels: 1, interleaved: true))
        let source = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 12_000))
        source.frameLength = 12_000
        let address = try XCTUnwrap(source.int16ChannelData?[0])
        for i in 0..<12_000 { address[i] = 8_192 }
        let feed = LocalSpeechFeed()
        for _ in 0..<5 { feed.receiver(source) }
        for _ in 0..<4 {
            guard case .play(let block) = try feed.next(at: 0, latency: 1) else {
                return XCTFail("Long output latency must not empty the speaker")
            }
            XCTAssertEqual(block.frameLength, 12_000)
            XCTAssertEqual(try XCTUnwrap(block.floatChannelData?[0][0]), 0.25, accuracy: 0.001)
        }
        guard case .wait = try feed.next(at: 0, latency: 1) else { return XCTFail("Unbounded lead") }
        feed.played(frames: 12_000, at: 1.5)
        guard case .play = try feed.next(at: 1.5, latency: 1) else { return XCTFail("Lost queued speech") }
    }

    func testInvalidStalledOrStoppedSynthesisCannotReplay() throws {
        let empty = LocalSpeechFeed()
        empty.receiver(try buffer([]))
        XCTAssertThrowsError(try empty.next(at: 0))
        let stalled = LocalSpeechFeed()
        guard case .wait = try stalled.next(at: 0) else { return XCTFail("Waiting for voice") }
        XCTAssertThrowsError(try stalled.next(at: 16))
        for invalid in [try buffer([.nan]), try buffer([0.5], rate: 16_000)] {
            let feed = LocalSpeechFeed()
            feed.receiver(try buffer([0.5]))
            feed.receiver(invalid)
            XCTAssertThrowsError(try feed.next(at: 0))
        }
        let stopped = LocalSpeechFeed()
        stopped.receiver(try buffer([0.25]))
        stopped.stop()
        stopped.receiver(try buffer([0.5]))
        stopped.played(frames: 1, at: 1)
        XCTAssertThrowsError(try stopped.next(at: 2)) { XCTAssertTrue($0 is CancellationError) }
    }
    #endif
}
