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
