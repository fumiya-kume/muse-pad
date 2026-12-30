import Foundation
import XCTest
@testable import MusePad

final class LinkEnrollmentWindowTests: XCTestCase {
    func testDiscoveryAndEachStageRemainBoundedAcrossPermissionInterruptions() {
        let start = Date(timeIntervalSince1970: 1_840_000_000)
        let first = LinkPairingWindow(start: start)
        XCTAssertEqual(first.cutoff, start.addingTimeInterval(600))
        let resume = start.addingTimeInterval(35)
        let window = LinkPairingWindow(start: resume, previous: first.cutoff)
        XCTAssertEqual(window.cutoff, first.cutoff)
        XCTAssertEqual(window.limit(60, now: resume), resume.addingTimeInterval(60))
        XCTAssertEqual(window.limit(120, now: resume), resume.addingTimeInterval(120))
        XCTAssertEqual(window.limit(120, now: start.addingTimeInterval(515)), first.cutoff)
        XCTAssertEqual(window.limit(600, now: start.addingTimeInterval(580)), first.cutoff)
        XCTAssertEqual(window.limit(120, now: start.addingTimeInterval(605)), first.cutoff)
    }

    func testWholePasteAndContinuationUseTheSameStrictCanonicalValidation() {
        let body = LinkWire.url64(LinkWire.randomBytes(32))
        let whole = EnrollmentInput.prefix + body
        let pasted = EnrollmentInput.editing(EnrollmentInput.prefix + "  " + whole + "\n")
        XCTAssertTrue(EnrollmentInput.token(pasted) == whole)
        XCTAssertEqual(EnrollmentInput.count(pasted), 48)
        XCTAssertEqual(EnrollmentInput.count(" \n" + whole + "\t "), 48)
        XCTAssertTrue(EnrollmentInput.token(EnrollmentInput.editing(whole)) == whole)
        XCTAssertNil(EnrollmentInput.token(String(whole.dropLast()) + "B"))
        XCTAssertNil(EnrollmentInput.token(EnrollmentInput.prefix + "!" + body.dropFirst()))
        XCTAssertEqual(EnrollmentInput.count(EnrollmentInput.prefix), 5)
        XCTAssertNil(EnrollmentInput.token(EnrollmentInput.prefix))
    }
}
