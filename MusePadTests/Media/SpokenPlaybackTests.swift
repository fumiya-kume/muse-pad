import XCTest
@testable import MusePad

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
}
