import XCTest
@testable import MusePad

final class VoiceNoteTests: XCTestCase {
    func testAutoSendOnlyAfterOneSecondOfSilenceFollowingSpeech() {
        var note = VoiceNoteBuffer()
        let silent = [Int16](repeating: 40, count: 480)
        let spoken = [Int16](repeating: 140, count: 480)
        for _ in 0..<110 { XCTAssertFalse(note.append(silent)) }
        XCTAssertFalse(note.spoke)
        for _ in 0..<4 { XCTAssertFalse(note.append(spoken)) }
        XCTAssertTrue(note.spoke)
        for _ in 0..<49 { XCTAssertFalse(note.append(silent)) }
        XCTAssertTrue(note.append(silent))
    }

    func testVoiceNoteStopsAtTheDurationBound() {
        var note = VoiceNoteBuffer()
        let block = [Int16](repeating: 100, count: 480)
        for _ in 0..<2_749 { XCTAssertFalse(note.append(block)) }
        XCTAssertTrue(note.append(block))
        XCTAssertEqual(note.seconds, 55)
        XCTAssertFalse(note.spoke)
    }
}
