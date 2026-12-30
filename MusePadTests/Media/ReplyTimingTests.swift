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
        XCTAssertEqual(log.lines.map(\.id), ["w/pending", "a/final"])
        XCTAssertEqual(clock.check(now: 26, available: true, busy: false), .finish)
    }

    func testDeferredWrittenRepliesStayWithTheirOwnerThroughNextTurnAndCorrection() {
        var log = ConversationLog()
        log.started()
        log.supplemental(id: "first", text: "火曜日", now: 0)
        XCTAssertTrue(log.owner(id: "date", text: "いつ？"))
        log.started()
        log.supplemental(id: "second", text: "正面の受付です", now: 1)
        log.response(id: "voice", text: "地図もあります。", final: true)
        XCTAssertTrue(log.owner(id: "place", text: "場所は？"))
        log.supplemental(id: "first", text: "水曜日", now: 2)
        XCTAssertEqual(log.lines.map(\.id), ["u/date", "u/place", "a/voice"])
        XCTAssertEqual(log.lastExchange.map(\.id), ["u/place", "w/second", "a/voice"])
        XCTAssertEqual(log.drain(now: 3, speaking: false), "水曜日")
        XCTAssertEqual(log.lines.map(\.id), ["u/date", "w/first", "u/place", "a/voice"])
        XCTAssertEqual(log.drain(now: 4, speaking: false), "正面の受付です")
        XCTAssertEqual(log.lines.map(\.text), ["いつ？", "水曜日", "場所は？", "正面の受付です", "地図もあります。"])
        XCTAssertEqual(log.lastExchange.map(\.id), ["u/place", "w/second", "a/voice"])
    }

    func testCorrectingAHiddenCopyRestoresItsOriginalPositionAndKeepsNewerWait() {
        var log = ConversationLog()
        var clock = CallClock(now: 0, preset: .standard)
        log.started()
        log.owner(id: "one", text: "いつ？")
        log.response(id: "answer", text: "来週です。", final: true)
        log.supplemental(id: "extra", text: "来週です！", now: 0)
        XCTAssertNil(log.drain(now: 3, speaking: false))
        log.started()
        log.owner(id: "two", text: "何時？")
        log.response(id: "time", text: "正午です。", final: true) { clock.caption($0) }
        _ = clock.check(now: 4, available: true, busy: false)
        log.supplemental(id: "extra", text: "水曜日はどうですか？", now: 5) { clock.caption($0) }
        XCTAssertFalse(clock.question)
        XCTAssertEqual(log.lines.map(\.id), ["u/one", "a/answer", "w/extra", "u/two", "a/time"])
        XCTAssertEqual(log.lastExchange.map(\.id), ["u/two", "a/time"])
        XCTAssertEqual(clock.check(now: 19, available: true, busy: false), .finish)
    }

    func testHangupResolvesOnlyConfirmedUniqueMessagesWithoutChangingLiveDelay() {
        var log = ConversationLog()
        log.started()
        log.supplemental(id: "detail", text: "駅前", now: 1)
        log.supplemental(id: "copy", text: "予定は明日です", now: 1)
        log.supplemental(id: "withdrawn", text: "取り消し予定", now: 1)
        log.supplemental(id: "withdrawn", text: "", now: 2)
        log.response(id: "early", text: "予定は", final: true)
        log.response(id: "late", text: "明日です。", final: true)
        log.response(id: "fragment", text: "駅前", final: false)
        log.owner(id: "q", text: "予定を教えて")
        XCTAssertNil(log.drain(now: 3, speaking: false))
        XCTAssertEqual(log.lastExchange.map(\.text), ["予定を教えて", "駅前", "予定は", "明日です。"])
        XCTAssertEqual(log.lines.map(\.id), ["u/q", "a/early", "a/late", "a/fragment"])
        log.interrupt()
        XCTAssertEqual(log.lastExchange.map(\.id), ["u/q", "a/early", "a/late"])
    }

    func testPartialOverlapIsShownOnceAndAChangedSpokenFinalRestoresWrittenText() {
        var log = ConversationLog()
        log.started()
        log.owner(id: "place", text: "待ち合わせは？")
        log.supplemental(id: "detail", text: "南口", now: 0)
        log.drain(now: 3, speaking: false)
        log.response(id: "voice", text: "南口", final: false)
        XCTAssertEqual(log.lines.map(\.id), ["u/place", "a/voice"])
        XCTAssertEqual(log.lastExchange.map(\.id), ["u/place", "w/detail"])
        log.response(id: "voice", text: "正午です。", final: true)
        XCTAssertEqual(log.lines.map(\.text), ["待ち合わせは？", "南口", "正午です。"])
        XCTAssertEqual(log.lastExchange, log.lines)
    }

    func testAConfirmedMatchSurvivesMoreThanEightFragmentsDuringTheOverlapDelay() {
        var log = ConversationLog()
        log.started()
        log.owner(id: "date", text: "次の予定は？")
        log.supplemental(id: "copy", text: "あしたの朝です", now: 0)
        log.response(id: "first", text: "あしたの", final: true)
        log.response(id: "second", text: "朝です。", final: true)
        for index in 0..<9 {
            log.response(id: String(index), text: "続き\(index)", final: true)
        }
        XCTAssertNil(log.drain(now: 3, speaking: false))
        XCTAssertFalse(log.lines.contains { $0.id == "w/copy" })
        XCTAssertTrue(log.supplemental(id: "copy", text: "電車で移動します", now: 4))
        XCTAssertEqual(log.lines.prefix(3).map(\.id), ["u/date", "w/copy", "a/first"])
    }

    func testRestoredWrittenBodyAfterEmptyDisplayDoesNotMoveIntoTheNextExchange() {
        for visible in [false, true] {
            var log = ConversationLog()
            log.started()
            log.owner(id: "one", text: "いつ？")
            log.supplemental(id: "place", text: "月曜日", now: 0)
            if visible { log.drain(now: 3, speaking: false) }
            let time = visible ? 4.0 : 1.0
            log.supplemental(id: "place", text: "", now: time)
            XCTAssertEqual(log.lastExchange.map(\.text), ["いつ？"])
            log.started()
            log.owner(id: "two", text: "場所は？")
            log.response(id: "answer", text: "駅前", final: true)
            log.supplemental(id: "place", text: "木曜日", now: time + 0.5)
            if !visible {
                XCTAssertNil(log.drain(now: 2, speaking: false))
                XCTAssertEqual(log.drain(now: 3, speaking: false), "木曜日")
            }
            XCTAssertEqual(log.lines.map(\.text), ["いつ？", "木曜日", "場所は？", "駅前"])
            XCTAssertEqual(log.lastExchange.map(\.text), ["場所は？", "駅前"])
        }
    }

    func testOverlapThresholdKeepsExactShortTextAndEightUtteranceBoundary() {
        XCTAssertTrue(ConversationLog.overlaps("ＡＢＣＤＥＦＧＨＩＪＫ", ["abc", "defgh"]))
        XCTAssertFalse(ConversationLog.overlaps("abcdefghijkl", ["abc", "defgh"]))
        XCTAssertTrue(ConversationLog.overlaps("かた", ["カ", "タ！"]))
        XCTAssertFalse(ConversationLog.overlaps("かた", ["かたち"]))
        XCTAssertFalse(ConversationLog.overlaps("先頭", ["先頭"] + Array(repeating: "尾", count: 8)))
        XCTAssertTrue(ConversationLog.overlaps("先頭", ["先頭"] + Array(repeating: "尾", count: 7)))
    }

    // Keep CI small and deterministic. Set MUSEPAD_CAPTION_BENCHMARK=1
    // in a Release test process for larger inputs and timing diagnostics.
    private var largeCaptionSample: Bool {
        #if DEBUG
        return false
        #else
        return ProcessInfo.processInfo.environment["MUSEPAD_CAPTION_BENCHMARK"] == "1"
        #endif
    }

    @MainActor func testShortWrittenRowsStayDistinctThroughLongSpokenDeltas() async {
        let measureLarge = largeCaptionSample
        let rows = measureLarge ? 2_400 : 24
        let deltas = measureLarge ? 512 : 5
        var log = ConversationLog()
        for i in 0..<rows {
            let now = Double((i / 32) * 4)
            log.supplemental(id: "row-\(i)", text: i.isMultiple(of: 2) ? "東" : "西", now: now)
            if i % 32 == 31 || i == rows - 1 { log.drain(now: now + 3, speaking: false) }
        }
        XCTAssertEqual(log.lines.count, rows)
        for i in 0..<7 {
            let words = String(repeating: "海", count: measureLarge ? 50 : 1) + String(i)
            log.response(id: "prior-\(i)", text: words, final: true)
        }
        log.started()
        log.owner(id: "request", text: "色は？")
        log.supplemental(id: "match", text: "ＡＢＣＤＥＦＧＨＩＪＫ", now: 320)
        log.supplemental(id: "distinct", text: "abcdefghijkl", now: 320)
        log.supplemental(id: "short", text: "赤", now: 320)
        log.drain(now: 323, speaking: false)

        #if os(iOS)
        let bus = RoomBus()
        let media = MuseMedia(bus: bus)
        let run = LiveAudioCall(origin: .tap, video: false, now: media.now, chat: bus.link.selection,
                                previous: [], wait: .standard, thread: bus.link.selectionID,
                                chatGeneration: bus.link.chatGeneration)
        media.call = run
        run.ready = true
        run.log = log
        media.updateLines(run)
        defer { media.finishCall(cue: false) }
        #endif
        var milliseconds = [Double]()
        @MainActor func receive(_ text: String, final: Bool) -> [String] {
            let start = ProcessInfo.processInfo.systemUptime
            #if os(iOS)
            media.event(.response(id: "speech", text: text, final: final), for: run)
            let ids = bus.lines.map(\.id)
            #else
            let previous = log.lines
            log.response(id: "speech", text: text, final: final)
            let ids = previous == log.lines ? [] : log.lines.map(\.id)
            #endif
            milliseconds.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            return ids
        }

        let partial = receive("赤", final: false)
        XCTAssertFalse(partial.contains("w/short"))
        XCTAssertTrue(partial.contains("w/match"))
        for step in 1...deltas {
            let ids = receive("abcdefgh" + String(repeating: "波", count: step), final: false)
            XCTAssertEqual(Array(ids.suffix(4)), ["u/request", "w/distinct", "w/short", "a/speech"])
        }
        let final = receive("abcdefgh" + String(repeating: "波", count: deltas) + "。", final: true)
        XCTAssertEqual(Array(final.suffix(4)), ["u/request", "w/distinct", "w/short", "a/speech"])
        XCTAssertGreaterThanOrEqual(final.filter { $0.hasPrefix("w/row-") }.count, measureLarge ? 1_000 : rows)
        #if os(iOS)
        log = run.log
        XCTAssertEqual(bus.lines.map(\.id), log.lines.map(\.id))
        #endif
        XCTAssertLessThanOrEqual(log.lines.reduce(0) { $0 + $1.text.count }, 2_400)
        XCTAssertEqual(log.lastExchange.map(\.id), ["u/request", "w/distinct", "w/short", "a/speech"])
        if measureLarge {
            let sorted = milliseconds.sorted()
            let median = sorted[sorted.count / 2], p95 = sorted[sorted.count * 95 / 100]
            print("MusePad captions rows=\(rows) events=\(sorted.count) median_ms=\(median) p95_ms=\(p95) max_ms=\(sorted.last ?? 0)")
        }
    }

    func testAnOldEditAfterTrimmingOrInterruptionCannotBecomeANewAnswer() {
        var log = ConversationLog()
        log.supplemental(id: "interrupted", text: "前の質問", now: 0)
        log.interrupt()
        for index in 0..<140 {
            let now = Double(index * 4)
            log.supplemental(id: String(index), text: String(repeating: "返", count: 20), now: now)
            log.drain(now: now + 3, speaking: false)
        }
        XCTAssertEqual(log.lines.reduce(0) { $0 + $1.text.count }, 2_400)
        XCTAssertFalse(log.supplemental(id: "interrupted", text: "古い返答", now: 600))
        XCTAssertFalse(log.supplemental(id: "0", text: "古い訂正", now: 600))
        XCTAssertTrue(log.supplemental(id: "139", text: "最新の訂正", now: 600))
        XCTAssertNil(log.drain(now: 605, speaking: false))
        XCTAssertEqual(log.lines.last?.text, "最新の訂正")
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
    @MainActor func testLiveHangupBeforeOverlapDelayKeepsOnlyTheCurrentDestination() {
        for edge in ["remote", "tap", "changed", "shortcut", "interrupted"] {
            let bus = RoomBus()
            let media = MuseMedia(bus: bus)
            media.volume = 0
            let run = LiveAudioCall(origin: .tap, video: false, now: media.now, chat: bus.link.selection,
                                    previous: [], wait: .standard, thread: bus.link.selectionID,
                                    chatGeneration: bus.link.chatGeneration)
            media.call = run
            run.ready = true
            media.event(.speechStarted, for: run)
            media.event(.transcript(id: "request", text: "集合場所を教えて"), for: run)
            media.event(.supplemental(id: "place", text: "駅前の時計台です"), for: run)
            XCTAssertEqual(bus.lines.map(\.text), ["集合場所を教えて"], edge)
            switch edge {
            case "remote":
                media.event(.remoteStop, for: run)
                media.advance(run, now: media.now + 1)
            case "tap": media.endTapped()
            case "changed":
                bus.link.selection = "Study"
                media.finishCall(cue: false)
            case "shortcut": media.finishCall(cue: false, preserve: true)
            default:
                media.interruptReply()
                media.finishCall(cue: false)
            }
            XCTAssertNil(media.call, edge)
            media.event(.supplemental(id: "stale", text: "古い返答"), for: run)
            if edge == "changed" || edge == "shortcut" {
                XCTAssertTrue(bus.lines.isEmpty, edge)
            } else if edge == "interrupted" {
                XCTAssertEqual(bus.lines.map(\.text), ["集合場所を教えて"], edge)
            } else {
                XCTAssertEqual(bus.lines.map(\.text), ["集合場所を教えて", "駅前の時計台です"], edge)
            }
        }
    }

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
