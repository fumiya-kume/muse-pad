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

    func testSilentReplyCountdownAcrossFractionalUptimeBoundaries() {
        // Double spacing increases at 512 seconds. Cross it during the
        // countdown or before the warning, with rounding in either direction.
        for (start, warning, end) in [(501.002, 511.002, 516.002),
                                      (503.002, 513.002, 518.002),
                                      (501.008, 511.008, 516.008)] {
            var clock = CallClock(now: 500, preset: .standard)
            clock.replyAudio(audible: true)
            XCTAssertEqual(clock.check(now: start, available: true, busy: false), .waiting(nil))
            for offset in 0..<5 {
                let boundary = warning + Double(offset)
                let previous: Int? = offset == 0 ? nil : 6 - offset
                clock.replyAudio(audible: false)
                XCTAssertEqual(clock.check(now: boundary - 0.001, available: true, busy: false),
                               .waiting(previous), "Before \(boundary)")
                XCTAssertEqual(clock.check(now: boundary, available: true, busy: false),
                               .waiting(5 - offset), "At \(boundary)")
            }
            clock.replyAudio(audible: false)
            XCTAssertEqual(clock.check(now: end - 0.001, available: true, busy: false), .waiting(1))
            XCTAssertEqual(clock.check(now: end, available: true, busy: false), .finish, "At \(end)")
        }
    }

    func testFractionalUptimeCallCeilingAndFinalReplyGrace() {
        // Both deadlines cross 2,048 seconds of uptime. Subtracting the
        // origin from either timestamp understates elapsed time by one ulp.
        var ordinary = CallClock(now: 1_501.008, preset: .standard)
        XCTAssertEqual(ordinary.check(now: 3_301.007, available: true, busy: false), .waiting(nil))
        ordinary.meter(level: 120, samples: 1_920)
        XCTAssertEqual(ordinary.check(now: 3_301.008, available: false, busy: false), .finish)

        var replying = CallClock(now: 1_501.008, preset: .standard)
        replying.replyAudio(audible: true)
        XCTAssertEqual(replying.check(now: 3_301.007, available: false, busy: true), .waiting(nil))
        XCTAssertEqual(replying.check(now: 3_301.008, available: false, busy: true), .waiting(nil))

        var completed = replying
        XCTAssertEqual(completed.check(now: 3_361.008, available: true, busy: false), .finish)
        XCTAssertEqual(replying.check(now: 3_421.007, available: false, busy: true), .waiting(nil))
        XCTAssertEqual(replying.check(now: 3_421.008, available: false, busy: true), .finish)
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

extension VoicePolicyTests {
    func testInvitationOpeningWordsRetainARequestAndIgnoreSoundsInsideWords() {
        for phrase in ["はい、明日の朝の集合場所と電車の時間をもう一度教えてください。",
                       "うんどうしたの？", "いいよ、何があったの", "Yes, what time is our meeting?",
                       "ＯＫ、予定を確認して。"] {
            XCTAssertEqual(InvitationAnswer.classify(phrase), .yes, phrase)
        }
        for phrase in ["はい、ちょっと待って", "ううん", "今はいいよ", "また後で", "いいけど忙しい",
                       "Yes, but later", "Not now", "No thanks", "はい、今はちょっと",
                       "はい、やっぱりいらない", "yes, but actually I don't want to"] {
            XCTAssertEqual(InvitationAnswer.classify(phrase), .no, phrase)
        }
        for phrase in ["はいしゃ", "うんどうかい", "はい？", "わからない", "はいとかいいえ",
                       "yesterday", "yes or no", "yes maybe", "no problem", "not sure", "はい、行けたら"] {
            XCTAssertEqual(InvitationAnswer.classify(phrase), .unclear, phrase)
        }
    }

    func testInvitationWindowWaitsForReadinessAndBoundsSpeechGraceAndRetries() {
        var window = InvitationWindow()
        XCTAssertFalse(window.expired(at: 70))
        window.ready(at: 70)
        window.speech(at: 82.4)
        XCTAssertTrue(window.expired(at: 85))
        window.speech(at: 85.5)
        XCTAssertTrue(window.expired(at: 85.5))
        window.ready(at: 90)
        window.speech(at: 102.5)
        XCTAssertFalse(window.expired(at: 110.99))
        window.work(true, at: 110)
        XCTAssertTrue(window.expired(at: 111))
        window.ready(at: 120)
        window.work(true, at: 134.9)
        window.work(false, at: 136)
        XCTAssertTrue(window.retry(at: 137))
        XCTAssertEqual(window.end, 152)
        XCTAssertTrue(window.retry(at: 140))
        XCTAssertFalse(window.retry(at: 141))
        XCTAssertEqual(window.retries, 2)
    }

    func testInvitationButtonWaitsForOriginalEndAndOpensExactlyOnce() {
        var handoff = InvitationHandoff(at: 10)
        XCTAssertEqual(handoff.next(at: 13.5, closing: true), .wait)
        XCTAssertEqual(handoff.next(at: 17.95, closing: true), .wait)
        XCTAssertEqual(handoff.next(at: 18, closing: false), .open)
        XCTAssertEqual(handoff.next(at: 18.1, closing: false), .inactive)
        var late = InvitationHandoff(at: 30)
        XCTAssertEqual(late.next(at: 38.3, closing: true), .expired)
        XCTAssertEqual(late.next(at: 39, closing: false), .inactive)
    }
}

extension VoicePolicyTests {
    func testWakeReloadScheduleUsesShortInitialAndMinuteSubsequentIntervals() {
        var timer = WakeReloadSchedule()
        XCTAssertFalse(timer.due(at: 100))
        timer.failed(at: 100)
        XCTAssertFalse(timer.due(at: 104.999))
        XCTAssertTrue(timer.due(at: 105))
        timer.failed(at: 105)
        XCTAssertEqual(timer.next, 165)
        timer.failed(at: 180)
        XCTAssertEqual(timer.next, 240)
        timer.clear()
        XCTAssertFalse(timer.due(at: 300))
        timer.failed(at: 350)
        XCTAssertEqual(timer.next, 355)
    }
}

extension VoicePolicyTests {
    func testReplyLeadIsSixtyMillisecondsPerBurstInsteadOfPerChunk() {
        var lead = ReplyLead()
        XCTAssertEqual(lead.append(samples: 480, at: 10), 1_440)
        XCTAssertEqual(lead.append(samples: 480, at: 10.010), 0)
        XCTAssertEqual(lead.append(samples: 480, at: 10.080), 0)
        XCTAssertEqual(lead.append(samples: 480, at: 11), 1_440)
        lead.reset()
        XCTAssertEqual(lead.append(samples: 480, at: 11.01), 1_440)
    }
}

extension VoicePolicyTests {
    func testChineseInvitationsAllowAClearLeadWithARequestAndNeverTurnHesitationIntoConsent() {
        for input in ["是的", "好，告诉我今天的天气", "好的，請問有什麼事？", "可以请说", "好啊，我在聽"] {
            XCTAssertEqual(InvitationAnswer.classify(input), .yes, input)
        }
        for input in ["不了", "晚点再说", "好的，但是我没空", "好，現在不方便", "等一下", "稍後再說"] {
            XCTAssertEqual(InvitationAnswer.classify(input), .no, input)
        }
        for input in ["好像", "好朋友", "是吗", "是嗎", "好的话", "可以，如果有空", "好，還是先想想",
                      "可以嗎？", "好，可能吧", "好，等一會", "嗯，不一定", "「好」", "是，否"] {
            XCTAssertEqual(InvitationAnswer.classify(input), .unclear, input)
        }
    }

    func testChineseGoodbyeIsAnEntireUtteranceAndNotPermissionOrAQuestion() {
        for input in ["结束通话", "請掛斷", "再见", "再見", "拜拜"] {
            XCTAssertTrue(SpokenText.goodbye(input, first: false), input)
        }
        for input in ["请解释结束通话", "怎样挂断电话？", "「再見」", "拜拜是什么意思", "是", "允許", "请别挂断"] {
            XCTAssertFalse(SpokenText.goodbye(input, first: true), input)
        }
        XCTAssertTrue(SpokenText.questionEnding("还要继续吗？"))
        XCTAssertTrue(SpokenText.questionEnding("需要我幫忙嗎"))
    }
}

extension VoicePolicyTests {
    func testInvitationRefusalOrPostponementOverridesAnOpeningYesInEveryLanguage() {
        let declined = ["Yes, I won't talk now", "Yes, I won’t talk now", "Sure, I will not answer",
                        "Yes, please call me tomorrow", "Yes, but let's postpone",
                        "はい、明日にして", "うん、今日はちょっと", "はい、またの機会に",
                        "好的，明天再联系", "好，晚一点", "好的，晚一点再聊", "好啊，下午再说",
                        "好的，明天再聯絡", "好，晚一點", "好，明天再聯繫", "好，晚上再談"]
        for reply in declined { XCTAssertEqual(InvitationAnswer.classify(reply), .no, reply) }
        for reply in ["Yes, I'm not sure", "はい、やっぱり…", "はい、ちょっと考えます", "好，我再想一下", "好，先保留"] {
            XCTAssertEqual(InvitationAnswer.classify(reply), .unclear, reply)
        }
    }

    func testClearInvitationFollowUpsCanStillAskAboutTomorrowOrLaterEvents() {
        for reply in ["Yes, what is on my calendar tomorrow?", "Yes, I can travel tomorrow",
                      "はい、明日の予定を確認して", "はい、明日何時に出発するの？",
                      "好的，告诉我明天的安排", "好，晚一点会下雨吗？",
                      "好的，明天的天氣如何？", "好，晚一點會下雨嗎？"] {
            XCTAssertEqual(InvitationAnswer.classify(reply), .yes, reply)
        }
    }

    func testInvitationPunctuationIsNotEvidenceOfConsent() {
        for answer in ["はい、今は話せません", "はい、断ります", "うん、今は時間がありません",
                       "はい、後ほどかけ直してください", "Yes, please call me back tomorrow",
                       "Sure, can we talk later?", "Okay, I cannot take the call", "Yes, I don't have time",
                       "好，现在没时间", "好，現在沒時間", "可以，明天再打给我", "嗯，現在接不了"] {
            XCTAssertEqual(InvitationAnswer.classify(answer), .no, answer)
        }
        for answer in ["はい、どうしよう", "はい、どうかな", "うん、考え中", "はいしゃの場所を教えて",
                       "うんどうかいは何時", "Yes, I’m undecided", "OK, let me think", "Sure, I haven't decided",
                       "好，我还没决定", "好，我還沒決定", "好，我不太确定", "好，我現在不確定",
                       "好朋友告诉我", "好，我想想看"] {
            XCTAssertEqual(InvitationAnswer.classify(answer), .unclear, answer)
        }
        for answer in ["はい明日の予定を調べて", "うん、来週の予定を教えてください",
                       "Yes, will it rain later today?", "Okay, I need help with my calendar",
                       "好明天几点出发", "好的，幫我查下週的行程"] {
            XCTAssertEqual(InvitationAnswer.classify(answer), .yes, answer)
        }
    }

    func testARequestToCallLaterIsNotAnInvitationToTalkAboutLaterEvents() {
        for reply in ["はい、また連絡してください", "はい、10分後に電話してください", "はい、少し時間をください",
                      "Yes, could you call me in ten minutes?", "Okay, would you mind calling me later?",
                      "Sure, can we do it later?", "好，请明天再给我打电话", "好，請十分鐘後再打",
                      "好的，请等我一下", "好，請明天再給我打電話"] {
            XCTAssertEqual(InvitationAnswer.classify(reply), .no, reply)
        }
        for reply in ["はい、明日の予定を読み上げて", "はい、明日の朝にアラームをかけて",
                      "はい、明日の予定を知りたい", "Yes, please tell me whether it will rain later",
                      "好的，今天有什么安排？", "好，晚點會下雨嗎？", "好，明天有什麼安排？"] {
            XCTAssertEqual(InvitationAnswer.classify(reply), .yes, reply)
        }
        for reply in ["はい ？ 何ですか", "Yes ? What is this?", "好 ？ 告訴我"] {
            XCTAssertEqual(InvitationAnswer.classify(reply), .unclear, reply)
        }
    }
}

extension VoicePolicyTests {
    func testInvitationPostponementOverridesPoliteRequestsInAllLanguages() {
        for reply in ["はい、来週にしてください", "来週にしてください", "うん、来月にお願いします",
                      "はい、来週の朝に連絡してください", "はい、らいしゅうにして",
                      "Yes, please try again later", "Sure, could you please try again next week?",
                      "Yes, please give me a second", "Okay, give me a second please",
                      "好，请稍等", "好的，请下周再联系我", "可以，请下个月再试",
                      "好，請稍等", "好的，請下週再聯繫我", "可以，請下個月再試"] {
            XCTAssertEqual(InvitationAnswer.classify(reply), .no, reply)
        }
    }

    func testInvitationHesitationAfterAnOpeningYesStillNeedsClarification() {
        for reply in ["はい、今からはちょっと…", "はい、今から考えます",
                      "Yes, please give me time to decide", "Sure, let me make up my mind",
                      "好，请让我想一想", "好的，我想一下", "好，請讓我想一想", "好的，我想一下再決定"] {
            XCTAssertEqual(InvitationAnswer.classify(reply), .unclear, reply)
        }
    }

    func testInvitationQuestionsKeepDatesAndMentionsOfWaitingInTheFirstTurn() {
        for reply in ["はい、来週の予定を教えてください", "はい、会議を来週にしてください",
                      "はい、今から何時まで空いていますか", "はい、来週の朝にアラームをかけて",
                      "Yes, please give me a second opinion", "Yes, please tell me when to try again tomorrow",
                      "Sure, can we talk about next week’s plans?",
                      "好，请告诉我下周的安排", "好，请解释稍等是什么意思", "好，请告诉我下周再联系谁",
                      "好，請告訴我下週的安排", "好，請解釋稍等是什麼意思", "好，請告訴我下週再聯繫誰"] {
            XCTAssertEqual(InvitationAnswer.classify(reply), .yes, reply)
        }
    }
}
