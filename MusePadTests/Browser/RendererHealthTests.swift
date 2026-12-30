import XCTest
@testable import MusePad

final class RendererHealthTests: XCTestCase {
    func testStallNeedsThreeUnansweredWindowsAndAcceptsALateReply() throws {
        let start = ContinuousClock.now
        var detector = RendererHealth()
        var sent = [UUID]()
        var failures = [Int]()
        for second in 0...60 {
            switch detector.tick(eligible: true, now: start.advanced(by: .seconds(second))) {
            case .idle: break
            case .ask(let ticket): sent.append(ticket)
            case .stalled: failures.append(second)
            }
            if second == 29 { detector.responded(try XCTUnwrap(sent.first)) }
        }
        XCTAssertEqual(sent.count, 6)
        XCTAssertEqual(failures, [60])
    }

    func testSuspensionAndHiddenTimeNeverCountOrReviveAnOldCallback() throws {
        let start = ContinuousClock.now
        var detector = RendererHealth()
        guard case .ask(let former) = detector.tick(eligible: true, now: start) else { return XCTFail() }
        for second in 1...29 {
            XCTAssertNotEqual(detector.tick(eligible: true, now: start.advanced(by: .seconds(second))), .stalled)
        }
        for second in 300...320 {
            XCTAssertNotEqual(detector.tick(eligible: true, now: start.advanced(by: .seconds(second))), .stalled)
        }
        XCTAssertEqual(detector.tick(eligible: false, now: start.advanced(by: .seconds(321))), .idle)
        for second in 322...351 {
            XCTAssertNotEqual(detector.tick(eligible: true, now: start.advanced(by: .seconds(second))), .stalled)
        }
        detector.responded(former)
        XCTAssertEqual(detector.tick(eligible: true, now: start.advanced(by: .seconds(352))), .stalled)
    }
}
