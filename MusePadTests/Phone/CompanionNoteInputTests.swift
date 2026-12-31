import XCTest
@testable import MusePad

final class CompanionNoteInputTests: XCTestCase {
    private let source = "test.helper"
    private let date = Date(timeIntervalSinceReferenceDate: 600_000_000)
    private let instant = ContinuousClock.now

    private func message(_ input: CompanionNoteInput, queue: NoteOutbox? = nil) -> NearbyNote? {
        input.candidate(source: source, queue: queue, date: date, at: instant)
    }

    func testSelectingRowsIsSeparateFromEditingOrSending() throws {
        var input = CompanionNoteInput()
        input.edit("予定")
        input.paste(["  一行目 \r\n\r\n除外\n  一行目", "  \t🌿\u{2028}散歩\t公園  "])
        let review = try XCTUnwrap(input.review)
        XCTAssertEqual(review.rows, ["一行目", "除外", "一行目", "🌿", "散歩 公園"])
        XCTAssertTrue(review.selected.isEmpty)
        XCTAssertNil(message(input))
        input.apply(review.id)
        XCTAssertNotNil(input.review)
        input.select(100, in: review.id, enabled: true)
        input.select(-1, in: review.id, enabled: true)
        for row in [4, 2, 1, 3] { input.select(row, in: review.id, enabled: true) }
        input.select(1, in: review.id, enabled: false)
        XCTAssertEqual(input.review?.selected, Set([2, 3, 4]))
        XCTAssertEqual(input.draft, "予定")
        XCTAssertNil(message(input))
        input.apply(review.id)
        XCTAssertEqual(input.draft, "予定 一行目 🌿 散歩 公園")
        XCTAssertNil(input.review)
        input.edit("散歩 🌿")
        let note = try XCTUnwrap(message(input))
        XCTAssertEqual(note.source, source)
        XCTAssertEqual(note.text, "散歩 🌿")
        XCTAssertNil(note.recovery)
        XCTAssertNil(note.created)
        XCTAssertTrue(NearbyFrame(accepted: true, note: note).valid(fromTablet: false))
    }

    func testKeyboardPasteCanReplaceMultilineDraftOnlyAfterReview() throws {
        var input = CompanionNoteInput()
        let original = "先頭\n第二行\r末尾"
        input.edit(original)
        XCTAssertTrue(input.multiline)
        XCTAssertNil(message(input))
        input.reviewDraft()
        let first = try XCTUnwrap(input.review?.id)
        input.select(0, in: first, enabled: true)
        input.dismiss(first)
        XCTAssertEqual(input.draft, original)
        input.reviewDraft()
        let second = try XCTUnwrap(input.review?.id)
        input.select(0, in: first, enabled: true)
        input.apply(first)
        input.dismiss(first)
        XCTAssertTrue(input.review?.selected.isEmpty == true)
        input.select(1, in: second, enabled: true)
        input.apply(second)
        XCTAssertEqual(message(input)?.text, "第二行")
    }

    func testPhotoResultAfterCancelOrNewEditorCannotReplaceASelection() throws {
        var input = CompanionNoteInput()
        input.edit("Local draft")
        let first = try XCTUnwrap(input.beginPhoto())
        XCTAssertNil(message(input))
        XCTAssertNil(input.beginPhoto())
        input.paste(["Other"])
        XCTAssertNil(input.review)
        input.cancelPhoto()
        let second = try XCTUnwrap(input.beginPhoto())
        input.finishPhoto(.success(["Old result"]), ticket: first)
        XCTAssertEqual(input.reading, second)
        input.finishPhoto(.success(["Skip", "Keep"]), ticket: second)
        let review = try XCTUnwrap(input.review)
        XCTAssertTrue(review.selected.isEmpty)
        XCTAssertEqual(input.draft, "Local draft")
        XCTAssertNil(message(input))
        input.select(1, in: review.id, enabled: true)
        input.apply(review.id)
        XCTAssertEqual(message(input)?.text, "Local draft Keep")

        let third = try XCTUnwrap(input.beginPhoto())
        let oldID = input.id
        input = CompanionNoteInput()
        XCTAssertNotEqual(input.id, oldID)
        let next = try XCTUnwrap(input.beginPhoto())
        input.finishPhoto(.success(["From a prior permission"]), ticket: third)
        input.apply(review.id)
        XCTAssertEqual(input.reading, next)
        XCTAssertNil(input.review)
        XCTAssertTrue(input.draft.isEmpty)
        input.finishPhoto(.failure(.unreadableImage), ticket: next)
        XCTAssertEqual(input.problem, .unreadableImage)
        XCTAssertNil(message(input))
    }

    func testInvalidOrOversizeImportsLeaveNoPartialSelectionOrSilentSend() throws {
        var input = CompanionNoteInput()
        input.edit("Retained")
        let cases: [([String], CompanionNoteInput.Problem)] = [
            ([" \t \n\u{2029}"], .noText),
            (["Visible", "Hidden\u{202E}"], .invalidText),
            (["A\0B"], .invalidText),
            (["First", String(repeating: "文", count: CompanionNoteInput.maximumBytes / 3)], .tooMuchText),
            ([String(repeating: "a\n", count: CompanionNoteInput.maximumLines + 1)], .tooMuchText),
            (Array(repeating: "a", count: CompanionNoteInput.maximumLines + 1), .tooMuchText)
        ]
        for (items, reason) in cases {
            input.paste(items)
            XCTAssertEqual(input.problem, reason)
            XCTAssertNil(input.review)
            XCTAssertEqual(input.draft, "Retained")
            XCTAssertNil(message(input))
            input.dismissProblem()
            XCTAssertEqual(message(input)?.text, "Retained")
        }
        input.edit(String(repeating: "x", count: CompanionNoteInput.maximumBytes + 1))
        XCTAssertEqual(input.problem, .tooMuchText)
        XCTAssertEqual(input.draft, "Retained")
        XCTAssertNil(message(input))
        input.edit("Retry")
        XCTAssertEqual(message(input)?.text, "Retry")
    }

    func testPacketLimitsUseActualSourceEscapesAndQueueFieldsWithoutTruncation() throws {
        var input = CompanionNoteInput()
        let long = String(repeating: "漢", count: 160)
        let ticket = try XCTUnwrap(input.beginPhoto())
        input.finishPhoto(.success([long]), ticket: ticket)
        let review = try XCTUnwrap(input.review)
        input.select(0, in: review.id, enabled: true)
        input.apply(review.id)
        XCTAssertEqual(input.draft, long)
        XCTAssertNil(message(input))
        input.edit(String(repeating: "\"", count: 150))
        XCTAssertNil(message(input))
        var queue = NoteOutbox()
        let scope = UUID()
        queue.interrupted(scope: scope, at: instant)
        input.edit(String(repeating: "a", count: 225))
        XCTAssertNotNil(message(input))
        XCTAssertNil(message(input, queue: queue))
        input.edit("Short")
        let queued = try XCTUnwrap(message(input, queue: queue))
        XCTAssertEqual(queued.recovery, scope)
        XCTAssertEqual(queued.created, date)
        XCTAssertTrue(queue.notes.isEmpty)
        XCTAssertTrue(queue.queue(queued, date: date, at: instant))
        XCTAssertNil(queue.next(scope: UUID(), at: instant))
        XCTAssertTrue(queue.notes.isEmpty)
    }
}
