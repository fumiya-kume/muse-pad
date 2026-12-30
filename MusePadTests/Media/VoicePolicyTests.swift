import Foundation
import XCTest
@testable import MusePad

final class VoicePolicyTests: XCTestCase {
    func testOpeningAndAnswerDeadlines() {
        for (mode, first, normal, question) in [
            (AnswerWait.short, 7.0, 10.0, 20.0), (.standard, 7, 15, 30), (.long, 14, 30, 60)
        ] {
            var clock = CallClock(now: 0, preset: mode)
            XCTAssertEqual(clock.check(now: 3, available: true, busy: false), .waiting(nil))
            XCTAssertEqual(clock.check(now: first - 1.5, available: true, busy: false), .waiting(5))
            XCTAssertEqual(clock.check(now: first + 3, available: true, busy: false), .finish)
            clock.activity(reply: "続けますか？」… ")
            XCTAssertEqual(clock.check(now: 99, available: false, busy: true), .waiting(nil))
            XCTAssertEqual(clock.check(now: 100, available: true, busy: false), .waiting(nil))
            XCTAssertEqual(clock.check(now: 100 + question, available: true, busy: false), .finish)
            clock.activity(reply: "続ける？今日は終わり。")
            XCTAssertEqual(clock.check(now: 200, available: true, busy: false), .waiting(nil))
            XCTAssertEqual(clock.check(now: 200 + normal, available: true, busy: false), .finish)
        }
    }
    func testAudioOnlyWaitStartsAtDrainAndKeepsCaptionedQuestionsForAllPresets() {
        for (preset, initial, normal, question) in [
            (AnswerWait.short, 7.0, 10.0, 20.0), (.standard, 7, 15, 30), (.long, 14, 30, 60)
        ] {
            var silent = CallClock(now: 0, preset: preset)
            _ = silent.check(now: 0, available: true, busy: false)
            silent.replyAudio(audible: false)
            XCTAssertTrue(silent.first)
            XCTAssertEqual(silent.check(now: initial, available: true, busy: false), .finish)
            var clock = CallClock(now: 0, preset: preset)
            _ = clock.check(now: 0, available: true, busy: false)
            clock.replyAudio(audible: true)
            XCTAssertFalse(clock.first)
            XCTAssertEqual(clock.check(now: 77, available: false, busy: true), .waiting(nil))
            XCTAssertEqual(clock.check(now: 78, available: true, busy: false), .waiting(nil))
            XCTAssertEqual(clock.check(now: 78 + normal - 0.1, available: true, busy: false), .waiting(1))
            XCTAssertEqual(clock.check(now: 78 + normal, available: true, busy: false), .finish)
            clock.activity(reply: "よろしいですか？")
            clock.replyAudio(audible: true)
            clock.replyAudio(audible: false)
            XCTAssertTrue(clock.question)
            _ = clock.check(now: 200, available: true, busy: false)
            XCTAssertEqual(clock.check(now: 200 + question - 0.1, available: true, busy: false), .waiting(1))
            XCTAssertEqual(clock.check(now: 200 + question, available: true, busy: false), .finish)
        }
    }

    func testQuietSpeechAndCeiling() {
        var clock = CallClock(now: 0, preset: .standard)
        _ = clock.check(now: 0, available: true, busy: false)
        for _ in 0..<3 { clock.meter(level: 120, samples: 480) }
        XCTAssertEqual(clock.check(now: 6.9, available: true, busy: false), .waiting(1))
        clock.meter(level: 120, samples: 480)
        XCTAssertEqual(clock.check(now: 7, available: true, busy: false), .waiting(nil))
        XCTAssertEqual(clock.check(now: 1_800, available: true, busy: false), .finish)
        XCTAssertEqual(clock.check(now: 1_819, available: false, busy: true), .waiting(nil))
        XCTAssertEqual(clock.check(now: 1_920, available: false, busy: true), .finish)
    }
    func testHalfDuplexAndStaleCompletion() throws {
        var gate = PlaybackGate()
        gate.inputLatency = .nan
        gate.outputLatency = 4
        XCTAssertEqual(gate.tail, 2.2)
        let old = try XCTUnwrap(gate.enqueue(samples: 96_000, audible: true))
        XCTAssertNil(gate.enqueue(samples: 30_000, audible: true))
        gate.flush(now: 1)
        let current = try XCTUnwrap(gate.enqueue(samples: 960, audible: true))
        gate.played(samples: 96_000, audible: true, epoch: old, now: 4)
        XCTAssertFalse(gate.permits(5))
        gate.video = true
        gate.played(samples: 960, audible: true, epoch: current, now: 6)
        XCTAssertFalse(gate.permits(6.29))
        XCTAssertTrue(gate.permits(6.31))
        gate.held = true
        XCTAssertFalse(gate.permits(10))
    }
    func testFinalTrainedIntervalProtectsContinuousConsonantsAndIsNeverSharedAfterPause() {
        let old = [Int16](repeating: 1_234, count: 480)
        let soft = [Int16](repeating: 60, count: 480)
        let speech = [Int16](repeating: 180, count: 480)
        let quiet = [Int16](repeating: 0, count: 480)
        var detector = TrainedWakeInterval()
        for _ in 0..<30 { detector.observe(old) }
        for _ in 0..<4 { detector.observe(soft) }
        var immediate = detector.matched()
        for _ in 0..<19 { immediate.add(speech) }
        XCTAssertEqual(immediate.decision, .waiting)
        immediate.add(speech)
        let heard = immediate.take()
        XCTAssertEqual(heard.count, 24)
        XCTAssertEqual(Array(heard.prefix(4)), Array(repeating: soft, count: 4))
        XCTAssertFalse(heard.contains(old))
        var separated = detector.matched()
        for _ in 0..<6 { separated.add(quiet) }
        for _ in 0..<4 { separated.add(speech) }
        XCTAssertEqual(separated.decision, .speech)
        XCTAssertFalse(separated.take().contains(soft))
        for _ in 0..<4 { detector.observe(old) }
        var paused = detector.matched()
        for _ in 0..<6 { paused.add(quiet) }
        for _ in 0..<4 { paused.add(speech) }
        XCTAssertFalse(paused.take().contains(old))
        detector.observe(old)
        var alone = detector.matched()
        for _ in 0..<35 { alone.add(quiet) }
        XCTAssertEqual(alone.decision, .cue)
        XCTAssertTrue(alone.take().isEmpty)
    }

    func testPostWakeCarryAndSilence() {
        let whisper = [Int16](repeating: 50, count: 480)
        let speech = [Int16](repeating: 200, count: 480)
        var bridge = WakeBridge()
        for _ in 0..<6 { bridge.add(whisper) }
        for _ in 0..<4 { bridge.add(speech) }
        XCTAssertEqual(bridge.decision, .speech)
        for _ in 0..<100 { bridge.add(speech) }
        let samples = bridge.take()
        XCTAssertEqual(samples.count, 50)
        XCTAssertEqual(samples.first, whisper)
        var continuous = WakeBridge()
        for _ in 0..<20 { continuous.add(speech) }
        XCTAssertEqual(continuous.decision, .speech)
        var alone = WakeBridge()
        for _ in 0..<35 { alone.add(whisper) }
        XCTAssertEqual(alone.decision, .cue)
        XCTAssertTrue(alone.take().isEmpty)
        var pacer = FramePacer()
        for block in samples { pacer.add(block, buffered: true) }
        XCTAssertEqual(pacer.packet(now: 0)?.count, 1_920)
        XCTAssertNil(pacer.packet(now: 0.01))
        XCTAssertNotNil(pacer.packet(now: 0.014))
        pacer.discard()
        XCTAssertEqual(pacer.packet(now: 1), Data(repeating: 0, count: 1_920))
    }
    func testStandaloneUtterances() {
        for yes in ["うん、どうしたの？", "はい", "イイヨ", "オッケー", "お願いします", "Sure!"] {
            XCTAssertTrue(SpokenText.acceptsInvitation(yes), yes)
        }
        for maybe in ["今はいいよ", "はい、ちょっと待って", "ううん", "後で", "Yes but later", "yesterday"] {
            XCTAssertFalse(SpokenText.acceptsInvitation(maybe), maybe)
        }
        for bye in ["bye!", "またね、またね", "切ってくださいね", "That's all."] {
            XCTAssertTrue(SpokenText.goodbye(bye, first: false), bye)
        }
        XCTAssertTrue(SpokenText.goodbye("大丈夫", first: true))
        XCTAssertTrue(SpokenText.goodbye("何でもない", first: true))
        XCTAssertFalse(SpokenText.goodbye("大丈夫", first: false))
        XCTAssertFalse(SpokenText.goodbye("please explain what goodbye means", first: true))
    }
    func testOrderedCaptionsAndDeduplication() {
        var log = ConversationLog()
        log.started()
        log.response(id: "a", text: "前半", final: false)
        log.owner(id: "b", text: "質問")
        log.response(id: "a", text: "前半の答え。", final: true)
        log.response(id: "c", text: "後半の答え。", final: true)
        XCTAssertEqual(log.lines.map(\.text), ["質問", "前半の答え。", "後半の答え。"])
        XCTAssertTrue(log.supplemental(id: "d", text: "前半の答え、後半の答え", now: 1))
        XCTAssertFalse(log.supplemental(id: "d", text: "前半の答え、後半の答え", now: 1))
        XCTAssertNil(log.drain(now: 5, speaking: false))
        log.supplemental(id: "e", text: "追加の情報", now: 6)
        XCTAssertNil(log.drain(now: 11, speaking: true))
        XCTAssertEqual(log.drain(now: 29, speaking: true), "追加の情報")
        XCTAssertEqual(log.lines.count, 4)
    }

    func testSupplementalCorrectionsReplaceWaitingAndVisibleRowsWithoutRestartingDelay() {
        var log = ConversationLog()
        log.supplemental(id: "a", text: "pending", now: 1)
        XCTAssertTrue(log.supplemental(id: "a", text: "corrected", now: 3.8))
        XCTAssertEqual(log.drain(now: 4, speaking: false), "corrected")
        log.supplemental(id: "b", text: "second", now: 5)
        log.drain(now: 8, speaking: false)
        XCTAssertTrue(log.supplemental(id: "a", text: "final", now: 10))
        XCTAssertEqual(log.lines.map(\.text), ["final", "second"])
        XCTAssertFalse(log.supplemental(id: "a", text: "final", now: 11))
        XCTAssertTrue(log.supplemental(id: "a", text: "", now: 12))
        log.supplemental(id: "c", text: "hidden", now: 13)
        XCTAssertTrue(log.supplemental(id: "c", text: "", now: 14))
        XCTAssertNil(log.drain(now: 50, speaking: false))
        XCTAssertEqual(log.lines.map(\.text), ["second"])
    }

    func testCorrectedVisibleSupplementOverlappingSpokenPartsIsRemoved() {
        var log = ConversationLog()
        log.supplemental(id: "a", text: "訂正前", now: 1)
        log.drain(now: 4, speaking: false)
        log.response(id: "spoken1", text: "こちらの", final: true)
        log.response(id: "spoken2", text: "予定です。", final: true)
        XCTAssertTrue(log.supplemental(id: "a", text: "こちらの予定です", now: 7))
        XCTAssertEqual(log.lines.map(\.text), ["こちらの", "予定です。"])
    }
}
