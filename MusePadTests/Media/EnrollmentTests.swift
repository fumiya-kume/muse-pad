import Foundation
import XCTest
@testable import MusePad

final class EnrollmentTests: XCTestCase {
    private let speech = [Int16](repeating: 400, count: 480)
    private let quiet = [Int16](repeating: 0, count: 480)

    func testAcceptedSequenceAndOneDistanceChange() {
        var capture = EnrollmentCapture(now: 0, cueLength: 0.4)
        var now = 0.0
        XCTAssertEqual(capture.append(speech, now: 0.35), .settling)
        XCTAssertEqual(capture.promptEnds, 1)
        var counts = [String: Int]()
        for index in 0..<25 {
            guard let line = capture.line else { return XCTFail("Missing recording line") }
            XCTAssertEqual(line.far, index >= 13)
            counts[line.group.rawValue, default: 0] += 1
            now = capture.promptEnds + 0.02
            for _ in 0..<20 { _ = capture.append(speech, now: now); now += 0.02 }
            for _ in 0..<22 { _ = capture.append(quiet, now: now); now += 0.02 }
            let outcome = capture.append(quiet, now: now)
            XCTAssertEqual(capture.count, index + 1)
            XCTAssertEqual(capture.recordings.last?.count, 20 * 960)
            if index == 12 {
                XCTAssertEqual(outcome, .changeDistance)
                XCTAssertEqual(capture.append(speech, now: now + 2), .settling)
                capture.moved(now: now + 7, cueLength: 0.2)
            } else if index == 24 {
                XCTAssertEqual(outcome, .completed)
            } else {
                XCTAssertEqual(outcome, .accepted)
                capture.cue(now: now, length: 0.2)
                XCTAssertEqual(capture.append(speech, now: now + 0.5), .settling)
            }
        }
        XCTAssertEqual(counts, ["word": 10, "sentences": 10, "talk": 5])
        XCTAssertNil(capture.line)
        XCTAssertEqual(capture.recordings.count, 25)
        capture.erase()
        XCTAssertTrue(capture.recordings.isEmpty)
    }

    func testContinuousRoomNoiseCueLeakAndEarlySyllableAtTwentyMillisecondIntervals() {
        var capture = EnrollmentCapture(now: 0, cueLength: 0.40)
        let room = [Int16](repeating: 170, count: 480)
        let syllable = [Int16](repeating: 900, count: 480)
        let impact = [Int16](repeating: 8_000, count: 480)
        var frame = 0
        func feed(_ block: [Int16], _ count: Int) -> EnrollmentCapture.Event {
            var event = EnrollmentCapture.Event.settling
            for _ in 0..<count {
                event = capture.append(block, now: Double(frame) / 50)
                frame += 1
            }
            return event
        }
        // The initial cue and an isolated impact are followed by steady room
        // noise above the default onset. The owner starts 100 ms early.
        _ = feed(impact, 23)
        _ = feed(room, 12)
        _ = feed(impact, 1)
        _ = feed(room, 9)
        _ = feed(syllable, 30)
        XCTAssertEqual(feed(room, 23), .accepted)
        XCTAssertEqual(capture.count, 1)
        XCTAssertEqual(capture.recordings.first?.count, 25 * 960)
        for _ in 0..<4 {
            capture.cue(now: Double(frame) / 50, length: 0.4)
            _ = feed(impact, 23)
            _ = feed(room, 2)
            // The five 20 ms blocks just before the prompt are also the
            // owner's speech. They must not raise the ambient threshold.
            _ = feed(syllable, 31)
            XCTAssertEqual(feed(room, 23), .accepted)
        }
        XCTAssertEqual(capture.count, 5)
        XCTAssertTrue(capture.recordings.allSatisfy { VoicePCM.samples($0).allSatisfy { $0 == 900 } })
    }

    func testOneEarlyNoiseFrameCannotPoisonAnOtherwiseEmptySurvey() {
        var capture = EnrollmentCapture(now: 0, cueLength: 0.4)
        XCTAssertEqual(capture.append(speech, now: 0.98), .settling)
        for i in 0..<20 { _ = capture.append(speech, now: 1 + Double(i) / 50) }
        for i in 0..<22 { _ = capture.append(quiet, now: 1.4 + Double(i) / 50) }
        XCTAssertEqual(capture.append(quiet, now: 1.84), .accepted)
    }

    func testRejectionsAndDeadlineDoNotAdvance() {
        for (count, strength, rejection) in [(10, Int16(500), VoiceSample.Rejection.short),
                                              (126, 500, .long), (20, Int16.min, .clipped)] {
            var capture = EnrollmentCapture(now: 10, cueLength: 0.12)
            let frame = [Int16](repeating: strength, count: 480)
            var results = [EnrollmentCapture.Event]()
            for index in 0..<(count + 23) {
                results.append(capture.append(index < count ? frame : quiet, now: 12 + Double(index) / 50))
            }
            XCTAssertTrue(results.contains(.retry(rejection)))
            XCTAssertEqual(capture.count, 0)
            XCTAssertEqual(capture.deadline, 100)
            XCTAssertEqual(capture.append(quiet, now: 100), .timedOut)
        }
    }
}

extension EnrollmentTests {
    func testAllPracticePromptsUseTheChosenLanguageWithoutRenamingTheOwnersPhrase() {
        let phrase = "原樣 · 雪あかり"
        let requests = ["what time is it?", "今何時？", "现在几点？", "現在幾點？"]
        for (language, firstRequest) in zip(CabinLanguage.allCases, requests) {
            var capture = EnrollmentCapture(now: 0, cueLength: 0)
            for line in TrainerLine.plan {
                let prompt = line.prompt(phrase: phrase, language: language)
                switch line.group {
                case .word: XCTAssertEqual(prompt, phrase)
                case .sentences:
                    XCTAssertTrue(prompt.hasPrefix(phrase))
                    if line.number == 1 { XCTAssertTrue(prompt.hasSuffix(firstRequest)) }
                case .talk:
                    XCTAssertFalse(prompt.contains(phrase))
                    XCTAssertFalse(prompt.isEmpty)
                }
            }
            XCTAssertTrue(capture.recordings.isEmpty)
            capture.erase()
        }
    }

    func testChineseEverydayPromptsAvoidTheOwnersPhraseEvenWhenAStandardLineContainsIt() throws {
        let example = try XCTUnwrap(TrainerLine.plan.first { $0.group == .talk })
        for language: CabinLanguage in [.simplified, .traditional] {
            let hint = example.prompt(phrase: "喝杯茶", language: language)
            XCTAssertFalse(hint.contains("喝杯茶"))
        }
    }
}
