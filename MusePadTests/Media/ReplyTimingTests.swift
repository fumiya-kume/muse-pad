import Foundation
import XCTest
@testable import MusePad

final class ReplyTimingTests: XCTestCase {
    func testLateCopyOfEarlierQuestionNeverRestartsTheLastStatementInterval() {
        for preset in AnswerWait.allCases {
            var log = ConversationLog()
            var clock = CallClock(now: 0, preset: preset)
            let duration = preset.seconds(first: false, question: false)
            log.started()
            clock.activity()
            log.response(id: "q", text: "明日も続けますか？", final: true) { clock.caption($0) }
            XCTAssertTrue(clock.question)
            log.response(id: "a", text: "今日の予定は以上です。", final: true) { clock.caption($0) }
            XCTAssertFalse(clock.question)
            _ = clock.check(now: 1, available: true, busy: false)
            let incoming = 1 + duration - 4
            XCTAssertEqual(clock.check(now: incoming, available: true, busy: false), .waiting(4))
            log.supplemental(id: "old", text: "明日も続けますか?", now: incoming) { clock.caption($0) }
            log.response(id: "q", text: "明日も続けますか？", final: true) { clock.caption($0) }
            XCTAssertFalse(clock.question)
            XCTAssertEqual(clock.check(now: incoming, available: true, busy: false), .waiting(4))
            XCTAssertNil(log.drain(now: incoming + 3, speaking: false, report: { clock.caption($0) }))
            XCTAssertEqual(clock.check(now: incoming + 3, available: true, busy: false), .waiting(1))
            clock.ownerTranscript(beforeFinalAnswer: log.owner(id: "u", text: "予定は？"))
            XCTAssertEqual(clock.check(now: incoming + 4, available: true, busy: false), .finish)
            XCTAssertEqual(log.lines.map(\.id), ["u/u", "a/q", "a/a"])
        }
    }

    func testNewQuestionDuringCountdownCountsOnceEvenWithDelayedDisplayAndOwnerCaption() {
        for preset in AnswerWait.allCases {
            var log = ConversationLog()
            var clock = CallClock(now: 0, preset: preset)
            log.started()
            clock.activity()
            let ordinary = preset.seconds(first: false, question: false)
            let question = preset.seconds(first: false, question: true)
            _ = clock.check(now: 0, available: true, busy: false)
            let time = ordinary - 1
            XCTAssertEqual(clock.check(now: time, available: true, busy: false), .waiting(1))
            log.supplemental(id: "new", text: "次はどうしますか？", now: time) { clock.caption($0) }
            XCTAssertTrue(clock.question)
            XCTAssertEqual(clock.check(now: time, available: true, busy: false), .waiting(nil))
            XCTAssertTrue(log.lines.isEmpty)
            clock.ownerTranscript(beforeFinalAnswer: log.owner(id: "late", text: "相談です"))
            XCTAssertTrue(clock.question)
            XCTAssertNil(log.drain(now: time + 2, speaking: false))
            XCTAssertEqual(log.drain(now: time + 3, speaking: false, report: { clock.caption($0) }),
                           "次はどうしますか？")
            XCTAssertFalse(log.supplemental(id: "new", text: "次はどうしますか？", now: time + 4,
                                            report: { clock.caption($0) }))
            XCTAssertEqual(clock.check(now: time + question, available: true, busy: false), .finish)
            XCTAssertEqual(log.lines.map(\.id), ["u/late", "w/new"])
        }
    }

    func testCorrectionsChangeOnlyTheLatestRelevantReplyAndRetractionsRestoreItsPredecessor() {
        var log = ConversationLog()
        var clock = CallClock(now: 0, preset: .standard)
        log.response(id: "old", text: "続けますか？", final: true) { clock.caption($0) }
        log.response(id: "last", text: "終了しました。", final: true) { clock.caption($0) }
        _ = clock.check(now: 0, available: true, busy: false)
        log.supplemental(id: "one", text: "続けますか？", now: 1) { clock.caption($0) }
        XCTAssertFalse(clock.question)
        log.supplemental(id: "one", text: "資料が必要ですか？", now: 2) { clock.caption($0) }
        XCTAssertTrue(clock.question)
        _ = clock.check(now: 2, available: true, busy: false)
        XCTAssertEqual(log.drain(now: 4, speaking: false), "資料が必要ですか？")
        log.supplemental(id: "two", text: "別の補足です。", now: 5) { clock.caption($0) }
        XCTAssertFalse(clock.question)
        _ = clock.check(now: 5, available: true, busy: false)
        log.drain(now: 8, speaking: false)
        log.supplemental(id: "one", text: "地図が必要ですか？", now: 10) { clock.caption($0) }
        XCTAssertFalse(clock.question)
        XCTAssertEqual(clock.check(now: 19, available: true, busy: false), .waiting(1))
        log.supplemental(id: "two", text: "", now: 19) { clock.caption($0) }
        XCTAssertTrue(clock.question)
        log.supplemental(id: "one", text: "続けますか？", now: 19) { clock.caption($0) }
        XCTAssertFalse(clock.question)
        XCTAssertEqual(clock.check(now: 20, available: true, busy: false), .finish)
        XCTAssertEqual(log.lines.map(\.id), ["a/old", "a/last"])
    }

    func testPendingMessageCannotReplaceANewerSpokenFinalAtDisplayTime() {
        var log = ConversationLog()
        var clock = CallClock(now: 0, preset: .standard)
        log.supplemental(id: "pending", text: "次の色は？", now: 0) { clock.caption($0) }
        XCTAssertTrue(clock.question)
        log.response(id: "final", text: "ほかの案です。", final: true) { clock.caption($0) }
        XCTAssertFalse(clock.question)
        XCTAssertNil(log.drain(now: 3, speaking: true, report: { clock.caption($0) }))
        XCTAssertEqual(clock.check(now: 10, available: true, busy: true), .waiting(nil))
        _ = clock.check(now: 11, available: true, busy: false)
        XCTAssertEqual(log.drain(now: 12, speaking: false, report: { clock.caption($0) }), "次の色は？")
        XCTAssertFalse(clock.question)
        XCTAssertEqual(clock.check(now: 26, available: true, busy: false), .finish)
    }

    func testSpokenFragmentsExcludeWrittenCopyAndPermitARealPersistentCorrection() {
        var log = ConversationLog()
        var clock = CallClock(now: 0, preset: .standard)
        log.response(id: "s1", text: "次の", final: true) { clock.caption($0) }
        log.response(id: "s2", text: "予定です。", final: true) { clock.caption($0) }
        log.supplemental(id: "copy", text: "次の予定です？", now: 10) { clock.caption($0) }
        XCTAssertFalse(clock.question)
        XCTAssertNil(log.drain(now: 13, speaking: false, report: { clock.caption($0) }))
        log.supplemental(id: "copy", text: "列車を使いますか？", now: 14) { clock.caption($0) }
        XCTAssertTrue(clock.question)
        XCTAssertEqual(log.lines.last?.text, "列車を使いますか？")
        _ = clock.check(now: 14, available: true, busy: false)
        log.supplemental(id: "copy", text: "徒歩の経路はこちら。", now: 29) { clock.caption($0) }
        XCTAssertFalse(clock.question)
        XCTAssertEqual(clock.check(now: 29, available: true, busy: false), .waiting(nil))
        XCTAssertEqual(clock.check(now: 44, available: true, busy: false), .finish)
        XCTAssertEqual(log.lines.map(\.id), ["a/s1", "a/s2", "w/copy"])
    }

    #if os(iOS)
    @MainActor func testLiveDuplicateAfterPendingWorkDoesNotExtendAStatement() {
        let bus = RoomBus()
        let media = MuseMedia(bus: bus)
        let run = LiveAudioCall(origin: .tap, video: false, now: 0, chat: "Main", previous: [], wait: .standard)
        media.call = run
        run.ready = true
        media.event(.pending(true), for: run)
        media.event(.response(id: "earlier", text: "荷物はありますか？", final: true), for: run)
        media.event(.response(id: "latest", text: "準備できました。", final: true), for: run)
        XCTAssertEqual(run.clock.check(now: 90, available: true, busy: run.pending), .waiting(nil))
        media.event(.pending(false), for: run)
        _ = run.clock.check(now: 91, available: true, busy: run.pending)
        media.event(.supplemental(id: "copy", text: "荷物はありますか？"), for: run)
        XCTAssertEqual(run.clock.check(now: 105, available: true, busy: run.pending), .waiting(1))
        XCTAssertEqual(run.clock.check(now: 106, available: true, busy: run.pending), .finish)
        XCTAssertEqual(bus.lines.map(\.text), ["荷物はありますか？", "準備できました。"])
        XCTAssertTrue(media.call === run)
    }
    #endif
}
