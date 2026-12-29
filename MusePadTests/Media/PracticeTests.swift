import Foundation
import XCTest
@testable import MusePad

final class PracticeTests: XCTestCase {
    func testReading() throws {
        let label = try XCTUnwrap(WakeLabel(" 呼びかけ  ", reading: "　ねえ　 ミューズ "))
        XCTAssertEqual(label.phrase, "呼びかけ")
        XCTAssertEqual(label.reading, "ねえ ミューズ")
        XCTAssertNil(WakeLabel("呼びかけ", reading: "みゅーず"))
        XCTAssertNil(WakeLabel("呼びかけ", reading: "ねえ みゅーず?"))
        XCTAssertNil(WakeLabel("名前|表示", reading: "ねえ みゅーず"))
        XCTAssertNil(WakeLabel("呼びかけ", reading: String(repeating: "こ", count: 13)))
        XCTAssertNotNil(WakeLabel("呼びかけ", reading: "ちょっと ねえ"))
        XCTAssertEqual(WakeSensitivity(saved: "damaged"), .normal)
    }

    func testQualityChecks() {
        func record(blocks: Int, level: Int16) -> VoiceSample.Outcome {
            var capture = VoiceSample()
            for _ in 0..<20 { capture.measureNoise(Array(repeating: 30, count: 480)) }
            for index in 0..<(blocks + 24) {
                let result = capture.append(Array(repeating: index < blocks ? level : 0, count: 480))
                if case .waiting = result { continue }
                return result
            }
            return .waiting
        }
        guard case .rejected(.short) = record(blocks: 12, level: 200),
              case .rejected(.long) = record(blocks: 127, level: 200),
              case .rejected(.clipped) = record(blocks: 40, level: .min),
              case let .accepted(samples) = record(blocks: 18, level: 200) else {
            return XCTFail("Expected separate quality classifications")
        }
        XCTAssertEqual(samples.count, 18 * 480)
    }

    func testAdoptionRequiresFreshIndependentCheck() throws {
        var practice = LocalPractice(label: try XCTUnwrap(WakeLabel("星空", reading: "ほしぞら")))
        let positive = SoundShape(frames: Array(repeating: [1] + Array(repeating: 0, count: 11), count: 14))
        let negative = SoundShape(frames: Array(repeating: [-1] + Array(repeating: 0, count: 11), count: 14))
        for _ in 0..<10 { practice.submit(positive) }
        for _ in 0..<5 { practice.submit(negative) }
        XCTAssertNil(practice.usable)
        for _ in 0..<2 { practice.submit(positive) }
        for _ in 0..<5 { practice.submit(negative) }
        XCTAssertTrue(practice.finished)
        XCTAssertNil(practice.usable)
        practice.retryCheck()
        for _ in 0..<5 { practice.submit(positive) }
        for _ in 0..<2 { practice.submit(negative) }
        XCTAssertEqual(practice.score.falseAlarms, 1)
        XCTAssertNil(practice.usable)
        practice.retryCheck()
        for _ in 0..<3 { practice.submit(positive) }
        for _ in 0..<3 { practice.submit(negative) }
        XCTAssertNil(practice.usable)
        practice.submit(negative)
        let saved = try XCTUnwrap(practice.usable)
        XCTAssertTrue(saved.valid)
        XCTAssertTrue(saved.detects(positive, sensitivity: .normal))
        XCTAssertFalse(saved.detects(negative, sensitivity: .high))
        let bytes = try JSONEncoder().encode(saved)
        XCTAssertEqual(try JSONDecoder().decode(LocalWakeProfile.self, from: bytes), saved)
    }

    func testFeatureExtractionAndStreamingOnNonSpeechPulses() throws {
        func block(_ width: Int) -> [Int16] {
            (0..<480).map { $0 % width == 0 ? 1_500 : 0 }
        }
        let a = block(9)
        let b = block(38)
        let shape = SoundShape(pcm: Array(repeating: a, count: 30).flatMap { $0 })
        let other = SoundShape(pcm: Array(repeating: b, count: 30).flatMap { $0 })
        XCTAssertTrue(shape.valid)
        let label = try XCTUnwrap(WakeLabel("星空", reading: "ほしぞら"))
        let profile = LocalWakeProfile(label: label, examples: Array(repeating: shape, count: 10),
                                       contrasts: Array(repeating: other, count: 5))
        var scan = OfflineListener(profile: profile, sensitivity: .normal)
        for _ in 0..<40 { XCTAssertFalse(scan.feed(b)) }
        for _ in 0..<30 { XCTAssertFalse(scan.feed(Array(repeating: 0, count: 480))) }
        var found = false
        for _ in 0..<30 { if scan.feed(a) { found = true } }
        XCTAssertTrue(found)
    }

    func testPCMAndNote() throws {
        let samples = [Int16.min, -1, 0, 1, .max]
        XCTAssertEqual(VoicePCM.samples(VoicePCM.bytes(samples)), samples)
        XCTAssertEqual(VoicePCM.rms([120, -120]), 120)
        let note = try XCTUnwrap(VoicePCM.note(Array(repeating: 50, count: 24_000)))
        XCTAssertEqual(note.count, 32_044)
        XCTAssertEqual(note.prefix(4), Data("RIFF".utf8))
        XCTAssertEqual(note[24...27], Data([0x80, 0x3e, 0, 0]))
        XCTAssertNil(VoicePCM.note([]))
        XCTAssertNil(VoicePCM.note(Array(repeating: 0, count: 1_320_001)))
    }
}
