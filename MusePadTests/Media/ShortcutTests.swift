import Foundation
import XCTest
@testable import MusePad

final class ShortcutTests: XCTestCase {
    func testWidgetNamesAndAliasesWinOverModifiersWithoutBypassingDisabledCards() {
        let names = ["mynews": "mynews", "news": "news", "theater": "theater", "ater": "ater",
                     "habit": "habit", "h": "h", "myforecast": "outlook", "forecast": "weather"]
        for (word, target) in [("mynews", "mynews"), ("theater", "theater"), ("habit", "habit"),
                               ("myforecast", "outlook")] {
            var book = QuickBook()
            let requests = ["Show " + word, word + "を見せて", "显示" + word, "顯示" + word]
            for request in requests {
                XCTAssertEqual(book.match(request, widget: { names[$0] }),
                               [QuickStep(action: .show, name: target, seconds: 60)], request)
            }
            book.disabledWidgets.insert(target)
            for request in requests + ["Hide " + word] {
                XCTAssertNil(book.match(request, widget: { names[$0] }), request)
            }
            XCTAssertEqual(book.match("Show news", widget: { names[$0] })?.first?.name, "news")
        }
        var book = QuickBook()
        book.disabledWidgets.insert("outlook")
        XCTAssertNil(book.match("Show my forecast", widget: { names[$0] }))
        XCTAssertEqual(book.match("Show habit a bit", widget: { names[$0] })?.first?.name, "habit")
        book.disabledWidgets.insert("habit")
        XCTAssertNil(book.match("Show habit a bit", widget: { names[$0] }))
    }

    func testOnlySeparateEnglishModifiersCanBeOmittedForWidgetLookup() {
        let book = QuickBook()
        let names = ["news": "news", "ater": "ater", "h": "h"]
        for request in ["Show mynews", "Hide my-news", "Open theater", "Close the_ater",
                        "Show habit", "显示mynews", "顯示theater"] {
            XCTAssertNil(book.match(request, widget: { names[$0] }), request)
        }
        for request in ["Show my news", "Open the news", "Hey Muse, show the news please",
                        "Ｓｈｏｗ　ｍｙ　ｎｅｗｓ", "ちょっとニュースを見せて"] {
            XCTAssertEqual(book.match(request, widget: { $0 == "にゅーす" ? "news" : names[$0] }),
                           [QuickStep(action: .show, name: "news", seconds: 60)], request)
        }
        XCTAssertEqual(book.match("Hide the news", widget: { names[$0] }), [QuickStep(action: .hide)])
    }

    func testWakeWordsAndPoliteEndingsInsideNamesOrAliasesNeverSelectAShorterCard() {
        for (word, short, target) in [("newsplease", "news", "newsplease"), ("musepad", "pad", "musepad"),
                                      ("pleasecloud", "cloud", "Sky"), ("heymusepage", "page", "Journal"),
                                      ("sky_please", "sky", "Forecast"), ("muse-board", "board", "Notices"),
                                      ("chart-please", "chart", "Table"), ("ＭｕｓｅＰａｄ", "pad", "Original")] {
            var book = QuickBook()
            let names = [SpokenText.key(word): target, short: short]
            let requests = ["Show " + word, "Open " + word, word + "を見せて", "显示" + word, "顯示" + word,
                            "Hey Muse, please show " + word + " please."]
            for request in requests {
                XCTAssertEqual(book.match(request, widget: { names[$0] })?.first?.name, target, request)
                XCTAssertNil(book.match(request, widget: { $0 == short ? short : nil }), request)
            }
            book.disabledWidgets.insert(target)
            for request in requests + ["Hide " + word, word + "を閉じて"] {
                XCTAssertNil(book.match(request, widget: { names[$0] }), request)
            }
            for request in ["Hey Muse, show " + short + " please", "Please open the " + short,
                            "Muse, " + short + "を見せてください"] {
                XCTAssertEqual(book.match(request, widget: { names[$0] })?.first?.name, short, request)
            }
        }
    }

    func testOnlyStandaloneEnglishWordsAreCommandsAndPoliteness() throws {
        var book = QuickBook()
        for word in ["showcase", "openhouse", "hideaway", "closet"] {
            XCTAssertNil(book.match(word, widget: { _ in "Other" }), word)
        }
        XCTAssertEqual(book.match("Show Please", widget: { $0 == "please" ? "Please" : nil })?.first?.name,
                       "Please")
        for word in ["nextplease", "musenext", "pleasenext", "heymusenext", "next-please", "muse_next"] {
            XCTAssertNil(book.match(word, widget: { _ in nil }), word)
        }
        _ = try book.register("nextplease", rules: [["command": "media.previous"]], widgets: [])
        _ = try book.register("Hey Muse, next please", rules: [["command": "media.restart"]], widgets: [])
        XCTAssertEqual(book.saved.count, 2)
        XCTAssertEqual(book.match("nextplease", widget: { _ in nil })?.first?.action, .previous)
        XCTAssertEqual(book.match("Next, please!", widget: { _ in nil })?.first?.action, .restart)
        book.setEnabled(false, phrase: "nextplease")
        XCTAssertNil(book.match("nextplease", widget: { _ in nil }))
        XCTAssertEqual(try book.remove("Next please"), "Hey Muse, next please")
        XCTAssertNil(book.match("nextplease", widget: { _ in nil }))
        XCTAssertEqual(book.match("Hey Muse, please next!", widget: { _ in nil })?.first?.action, .next)
    }

    func testJapaneseNamesKeepJoinedWakeAndSofteningWordsBeforeFallingBack() {
        for (long, short) in [("ミューズパッド", "パッド"), ("ミューズニュース", "ニュース"),
                              ("少し天気", "天気"), ("ちょっと予定", "予定"), ("少し再生リスト", "再生リスト")] {
            let names = [SpokenText.key(long): "Original", SpokenText.key(short): "Other"]
            var book = QuickBook()
            let explicit = [long + "を見せて", long + "を出して", "ねえミューズ、" + long + "を開いてください"]
            for request in explicit {
                XCTAssertEqual(book.match(request, widget: { names[$0] }),
                               [QuickStep(action: .show, name: "Original", seconds: 60)], request)
            }
            book.disabledWidgets.insert("Original")
            for request in explicit + [long + "を閉じて"] {
                XCTAssertNil(book.match(request, widget: { names[$0] }), request)
            }
            for wake in ["ミューズ、", "ねえミューズ、", "ねえ ミューズ ", "ヘイミューズ、", "ねえミューズ"] {
                let request = wake + short + "を出して"
                XCTAssertEqual(book.match(request, widget: { names[$0] })?.first?.name, "Other", request)
            }
        }
        let book = QuickBook()
        XCTAssertEqual(book.match("ミューズ次にして", widget: { _ in nil })?.first?.action, .next)
        XCTAssertEqual(book.match("ちょっと再生リストを見せて", widget: { _ in nil })?.first?.action, .queue)
        XCTAssertEqual(book.match("少しニュースを出して", widget: { $0 == "にゅーす" ? "News" : nil })?.first?.name, "News")
    }

    func testJoinedJapaneseWakeCannotBypassADisabledSavedCommandOrStealALongerName() throws {
        var book = QuickBook()
        for phrase in ["次", "ニュースを出して"] {
            _ = try book.register(phrase, rules: [["command": "media.previous"]], widgets: [])
            let request = "ミューズ" + phrase
            XCTAssertEqual(book.match(request, widget: { _ in nil })?.first?.action, .previous)
            book.setEnabled(false, phrase: phrase)
            XCTAssertNil(book.match(request, widget: { $0 == "にゅーす" ? "News" : nil }))
        }
        let labels = ["みゅーずにゅーす": "Original", "にゅーす": "News"]
        XCTAssertEqual(book.match("ミューズニュースを出して", widget: { labels[$0] })?.first?.name, "Original")
        XCTAssertNil(book.match("ミューズ、ニュースを出して", widget: { labels[$0] }))
        book.disabledWidgets.insert("Original")
        XCTAssertNil(book.match("ミューズニュースを出して", widget: { labels[$0] }))
    }

    func testActionBoundaries() {
        var book = QuickBook()
        func match(_ text: String) -> QuickStep? {
            book.match(text) { subject in
                ["にゅーす": "news", "天気予報": "forecast", "calendar": "agenda"][subject]
            }?.first
        }
        XCTAssertEqual(match("Ｈｅｙ Ｍｕｓｅ、次の曲にして")?.action, .next)
        XCTAssertEqual(match("一旦音楽を止めてください")?.action, .pause)
        XCTAssertEqual(match("Go back a track, please")?.action, .previous)
        XCTAssertEqual(match("ボリュームを少し上げて")?.small, true)
        XCTAssertEqual(match("Turn the volume down a bit")?.action, .quieter)
        XCTAssertEqual(match("ニュースを出して")?.name, "news")
        XCTAssertEqual(match("Show my calendar")?.seconds, 60)
        XCTAssertEqual(match("音楽のウィジェット見せて")?.name, "music_player")
        XCTAssertEqual(match("天気予報を閉じて")?.action, .hide)
        for text in ["次の曲について教えて", "skip this song?", "next and previous", "未知を見せて", "skipper"] {
            XCTAssertNil(match(text), text)
        }
        book.disabled.insert(.next)
        XCTAssertNil(match("次"))
        book.disabledWidgets.insert("news")
        XCTAssertNil(match("ニュースを出して"))
    }

    func testSavedPhrasesAreAtomicAndScoped() throws {
        var book = QuickBook()
        let command = ["command": "media.play"]
        for i in 0..<100 {
            _ = try book.register("test \(i)", rules: [command], widgets: [])
        }
        XCTAssertThrowsError(try book.register("another", rules: [command], widgets: []))
        let replacement = Array(repeating: ["command": "media.pause"], count: 5)
        _ = try book.register("Hey Muse test 4 please", rules: replacement, widgets: [])
        XCTAssertEqual(book.saved.count, 100)
        XCTAssertEqual(book.match("test4", widget: { _ in nil })?.count, 5)
        XCTAssertThrowsError(try book.register("test4", rules: Array(repeating: command, count: 6), widgets: []))
        XCTAssertThrowsError(try book.register("test4", rules: [["command": "quick.add"]], widgets: []))
        XCTAssertEqual(book.match("test 4", widget: { _ in nil })?.first?.action, .pause)
        _ = try book.remove("test4")
        XCTAssertNil(book.match("test4", widget: { _ in nil }))
    }

    func testNumericTypesAndQueueWindow() throws {
        XCTAssertNil(AudioInput.integer(true))
        XCTAssertNil(AudioInput.integer("1"))
        XCTAssertNil(AudioInput.integer(1.5))
        XCTAssertNil(AudioInput.bool(1))
        XCTAssertEqual(AudioInput.integer(20.0), 20)
        XCTAssertEqual(AudioInput.bool(true), true)
        XCTAssertThrowsError(try QuickStep.parse(["command": "audio.set_volume", "params": ["percent": false]], widgets: []))
        XCTAssertThrowsError(try QuickStep.parse(["command": "widget.show", "params": ["name": "gone"]], widgets: []))
        XCTAssertEqual(SpokenAction.quieter.level(current: 5, small: false), 0)
        XCTAssertEqual(SpokenAction.dimmer.level(current: 5, small: true), 1)
        XCTAssertEqual(MusicQueueWindow.rows(total: 75, current: 40), 26..<76)
        XCTAssertTrue(MusicQueueWindow.rows(total: 75, current: 76).isEmpty)
        XCTAssertTrue(MusicQueueWindow.rows(total: 75, current: 0).isEmpty)
        XCTAssertEqual(MusicQueueWindow.rows(total: 3, current: 1), 1..<4)
    }

    func testAuthorizedPathShape() throws {
        XCTAssertEqual(try AudioInput.path(" /sample/test.mp3 "), "sample/test.mp3")
        for path in ["", "//site", "a/../b", "a%2fb", "https://invalid", "a\nb", "a\\b"] {
            XCTAssertThrowsError(try AudioInput.path(path))
        }
    }
}

extension ShortcutTests {
    func testDisabledSavedPhraseDoesNotFallThroughAndKeepsItsPlaceOnReplacement() throws {
        var book = QuickBook()
        for word in ["one", "next", "three"] {
            _ = try book.register(word, rules: [["command": "media.play"]], widgets: [])
        }
        book.setEnabled(false, phrase: "next")
        XCTAssertNil(book.match("next", widget: { _ in nil }))
        _ = try book.register("Next", rules: [["command": "media.previous"]], widgets: [])
        let restored = try JSONDecoder().decode(QuickBook.self, from: JSONEncoder().encode(book))
        XCTAssertEqual(restored.saved.map(\.phrase), ["one", "Next", "three"])
        XCTAssertNil(restored.match("Next", widget: { _ in nil }))
        XCTAssertThrowsError(try book.register("Next", rules: [["command": "invalid"]], widgets: []))
        XCTAssertEqual(book, restored)
        book.setEnabled(true, phrase: "Next")
        XCTAssertEqual(book.match("next", widget: { _ in nil })?.first?.action, .previous)
        _ = try book.remove("Next")
        XCTAssertEqual(book.match("next", widget: { _ in nil })?.first?.action, .next)
    }
}

extension ShortcutTests {
    func testSavedWordsRequireAnUnambiguousRequestBeforePunctuationIsRemoved() throws {
        var book = QuickBook()
        let previous = [["command": "media.previous"]]
        for word in ["次", "Next", "早安", "早安呀", "休みますか", "what now"] {
            _ = try book.register(word, rules: previous, widgets: [])
        }
        for question in ["次？", "次？。", "次?", "Next?", "Hey Muse, next please?",
                         "早安？", "早安呀?", "休みますか。", "What now"] {
            XCTAssertNil(book.match(question, widget: { _ in nil }), question)
        }
        for request in ["次。", "次、お願いします！", "次ください", "Next!", "Hey Muse, next please.",
                        "早安！", "早安呀。"] {
            XCTAssertEqual(book.match(request, widget: { _ in nil }), [QuickStep(action: .previous)], request)
        }
    }

    func testQuotedBuiltInsAndSavedCommandsDoNotMatch() throws {
        var book = QuickBook()
        for phrase in ["『次の曲にして』", "“show weather”", "'next'", "‘skip this song’",
                       "「下一首」", "＂播放音樂＂", "Hey Muse, 'next' please."] {
            XCTAssertNil(book.match(phrase, widget: { _ in "Weather" }), phrase)
        }
        _ = try book.register("next", rules: [["command": "media.previous"]], widgets: [])
        XCTAssertNil(book.match("‘next’", widget: { _ in nil }))
        XCTAssertNil(book.match("Please 'next'!", widget: { _ in nil }))
        XCTAssertEqual(book.match("Please next!", widget: { _ in nil })?.first?.action, .previous)
    }

    func testEveryLocalizedSettingExampleExecutesItsOwnSingleOperationOnlyWhenEnabled() {
        for language in CabinLanguage.allCases {
            for action: SpokenAction in [.next, .previous, .play, .pause, .restart, .queue, .show, .hide,
                                         .louder, .quieter, .brighter, .dimmer] {
                var book = QuickBook()
                let example = action.example(in: language)
                XCTAssertEqual(book.match(example, widget: { $0.isEmpty ? "Morning" : nil })?.map(\.action),
                               [action], example)
                book.disabled.insert(action)
                XCTAssertNil(book.match(example, widget: { _ in "Morning" }), example)
            }
        }
    }

    func testChineseRequestsPreserveOwnerNamesAndRejectAmbiguousDirections() {
        let book = QuickBook()
        for request in ["显示天气", "顯示天氣"] {
            let name = String(request.dropFirst(2))
            let match = book.match(request, widget: { $0 == name ? "Widget 原名 " + name : nil })
            XCTAssertEqual(match?.first?.name, "Widget 原名 " + name)
        }
        for request in ["请把音量调低一点", "請把音量調低一點"] {
            let match = book.match(request, widget: { _ in nil })
            XCTAssertEqual(match?.first?.action, .quieter)
            XCTAssertEqual(match?.first?.small, true)
        }
        for request in ["为什么调高音量", "播放音乐还是暂停", "下一首再上一首", "調低亮度嗎", "暫停然後播放"] {
            XCTAssertNil(book.match(request, widget: { _ in nil }), request)
        }
    }

    func testOnDeviceLanguageAndTrainingConstraintsDoNotRewriteCustomNames() throws {
        let locales = CabinLanguage.allCases.map(\.speechIdentifier)
        XCTAssertEqual(locales, ["en-US", "ja-JP", "zh-CN", "zh-TW"])
        let name = "早安星空"
        XCTAssertEqual(CabinLanguage.simplified.recognitionLanguage(for: name), .simplified)
        XCTAssertEqual(CabinLanguage.traditional.recognitionLanguage(for: name), .traditional)
        XCTAssertEqual(CabinLanguage.simplified.recognitionLanguage(for: "こんにちは"), .japanese)
        XCTAssertEqual(CabinLanguage.traditional.recognitionLanguage(for: "Morning star"), .english)
        XCTAssertEqual(try XCTUnwrap(WakeLabel(name, reading: "あさのほし")).phrase, name)
        XCTAssertNil(WakeLabel(name, reading: name))
        XCTAssertNil(WakeLabel(name, reading: "あさ"))
    }
}

extension ShortcutTests {
    func testEquivalentWakeRequestsReplaceDisabledRowsAtCapacityInEveryLanguage() throws {
        let requests: [(String, String, String, SpokenAction)] = [
            ("next", "Hey Muse, next please", "Muse, please next", .next),
            ("次", "ミューズ次", "ねえミューズ、次お願いします", .next),
            ("播放音乐", "你好，缪斯，请播放音乐", "缪斯，请播放音乐", .play),
            ("播放音樂", "你好繆斯請播放音樂", "繆斯請播放音樂", .play)
        ]
        let previous = [["command": "media.previous"]]
        let sequence: [SpokenAction] = [.restart, .pause, .next, .previous, .play]
        let steps = sequence.map { ["command": $0.rawValue] }
        var book = QuickBook()
        for (plain, _, _, _) in requests {
            _ = try book.register(plain, rules: previous, widgets: [])
            book.setEnabled(false, phrase: plain)
        }
        for i in requests.count..<100 {
            _ = try book.register("entry \(i)", rules: previous, widgets: [])
        }
        let unaffected = Array(book.saved.dropFirst(requests.count))
        for (index, (plain, joined, other, _)) in requests.enumerated() {
            let original = book
            XCTAssertThrowsError(try book.register(joined, rules: steps + previous, widgets: []))
            XCTAssertThrowsError(try book.register(joined, rules: previous + [["command": "quick.add"]], widgets: []))
            XCTAssertEqual(book, original)
            let saved = try book.register(joined, rules: steps, widgets: [])
            XCTAssertEqual(book.saved[index], saved)
            XCTAssertEqual(book.saved.count, 100)
            XCTAssertEqual(saved.steps.map(\.action), sequence)
            XCTAssertEqual(saved.disabled, true)
            for phrase in [plain, joined, other] {
                XCTAssertNil(book.match(phrase, widget: { _ in nil }), phrase)
            }
        }
        XCTAssertThrowsError(try book.register("entry 100", rules: previous, widgets: []))
        book.enabled = false
        var restored = try JSONDecoder().decode(QuickBook.self, from: JSONEncoder().encode(book))
        XCTAssertEqual(book, restored)
        for (plain, joined, other, originalAction) in requests {
            let name = try XCTUnwrap(restored.saved.first?.phrase)
            restored.setEnabled(true, phrase: name)
            restored.enabled = false
            XCTAssertNil(restored.match(joined, widget: { _ in nil }))
            restored.enabled = true
            for phrase in [plain, joined, other] {
                XCTAssertEqual(restored.match(phrase, widget: { _ in nil })?.map(\.action), sequence, phrase)
            }
            XCTAssertEqual(try restored.remove(other), name)
            XCTAssertThrowsError(try restored.remove(joined))
            XCTAssertEqual(restored.match(joined, widget: { _ in nil })?.map(\.action), [originalAction])
        }
        XCTAssertEqual(restored.saved, unaffected)
    }

    func testPrefixedRegistrationAlsoMatchesBareRequestsAndRejectsEmptyForms() throws {
        let rules = [["command": "media.restart"]]
        for (name, plain, other) in [
            ("Hey Muse, cloud please", "cloud", "Please cloud"),
            ("ミューズ青空", "青空", "ミューズ、青空ください"),
            ("ねえ Muse、青空", "青空", "ヘイ Muse、青空ください"),
            ("嘿 Muse，请蓝天", "蓝天", "你好缪斯蓝天"),
            ("嘿繆斯請藍天", "藍天", "你好 Muse，請藍天")
        ] {
            var book = QuickBook()
            let saved = try book.register(name, rules: rules, widgets: [])
            XCTAssertEqual(saved.phrase, name)
            XCTAssertEqual(book.match(plain, widget: { _ in nil }), saved.steps)
            XCTAssertEqual(book.match(other, widget: { _ in nil }), saved.steps)
            let updated = try book.register(plain, rules: [["command": "media.previous"]], widgets: [])
            XCTAssertEqual(book.saved, [updated])
            XCTAssertEqual(book.match(name, widget: { _ in nil })?.first?.action, .previous)
            XCTAssertEqual(try book.remove(other), updated.phrase)
            XCTAssertNil(book.match(name, widget: { _ in nil }))
        }
        var book = QuickBook()
        _ = try book.register("Rain", rules: rules, widgets: [])
        let original = book
        for empty in ["Hey Muse please", "ミューズお願いします", "请", "請", "你好缪斯", "你好繆斯請", "嘿 Muse，请"] {
            XCTAssertThrowsError(try book.register(empty, rules: rules, widgets: []), empty)
            XCTAssertThrowsError(try book.remove(empty), empty)
        }
        XCTAssertEqual(book, original)
    }

    func testLongerCardNamesAndEnglishWordPartsKeepSeparateSavedCommands() throws {
        for (long, short, card) in [
            ("nextplease", "next", "nextplease"),
            ("musepad", "pad", "musepad"),
            ("嘿 MusePad", "pad", "MusePad"),
            ("ミューズパッドを見せて", "パッドを見せて", "ミューズパッド"),
            ("ミューズニュースのウィジェットを出して", "ニュースのウィジェットを出して", "ミューズニュース"),
            ("缪斯新闻", "新闻", "缪斯新闻"),
            ("繆斯新聞", "新聞", "繆斯新聞")
        ] {
            var book = QuickBook()
            let names = [SpokenText.key(card): card]
            let first = try book.register(short, rules: [["command": "media.previous"]], widgets: [card])
            let second = try book.register(long, rules: [["command": "media.restart"]], widgets: [card])
            XCTAssertEqual(book.saved, [first, second])
            XCTAssertEqual(book.match(long, widget: { names[$0] }), second.steps)
            book.setEnabled(false, phrase: long)
            XCTAssertNil(book.match(long, widget: { names[$0] }))
            XCTAssertEqual(book.match(short, widget: { names[$0] }), first.steps)
            XCTAssertEqual(try book.remove(short), short)
            XCTAssertNil(book.match(long, widget: { names[$0] }))
            XCTAssertEqual(try book.remove(long), long)
        }
    }

    func testBareLongerCardNameCannotExposeABuiltInBehindADisabledSavedAction() throws {
        for (name, short, wake, show) in [
            ("ミューズ次", "次", "ミューズ、次", "ミューズ次を見せて"),
            ("缪斯下一首", "下一首", "你好缪斯，请下一首", "显示缪斯下一首"),
            ("繆斯下一首", "下一首", "你好繆斯，請下一首", "顯示繆斯下一首")
        ] {
            var book = QuickBook()
            let names = [SpokenText.key(name): name]
            _ = try book.register(short, rules: [["command": "media.pause"]], widgets: [name])
            book.setEnabled(false, phrase: short)
            XCTAssertNil(book.match(name, widget: { names[$0] }))
            XCTAssertNil(book.match(wake, widget: { names[$0] }))
            XCTAssertEqual(book.match(show, widget: { names[$0] })?.first?.name, name)
            book.setEnabled(true, phrase: short)
            XCTAssertEqual(book.match(wake, widget: { names[$0] })?.first?.action, .pause)
            XCTAssertNil(book.match(name, widget: { names[$0] }))
            _ = try book.register(name, rules: [["command": "media.restart"]], widgets: [name])
            XCTAssertEqual(book.match(name, widget: { names[$0] })?.first?.action, .restart)
            XCTAssertEqual(book.match(wake, widget: { names[$0] })?.first?.action, .pause)
        }
    }

    func testMixedWakeWordBoundariesNeverChooseAnEmbeddedEnglishName() throws {
        for greeting in ["你好", "嘿", "ねえ", "ヘイ"] {
            var book = QuickBook()
            let joined = greeting + " MusePad"
            let separate = greeting + " Muse, pad"
            let original = try book.register(joined, rules: [["command": "media.play"]], widgets: [])
            XCTAssertNil(book.match(separate, widget: { _ in nil }))
            XCTAssertThrowsError(try book.remove(separate))
            let pad = try book.register(separate, rules: [["command": "media.pause"]], widgets: [])
            XCTAssertEqual(book.saved, [original, pad])
            XCTAssertEqual(book.match(separate, widget: { _ in nil }), pad.steps)
            XCTAssertEqual(book.match("pad", widget: { _ in nil }), pad.steps)
            XCTAssertEqual(book.match(joined, widget: { _ in nil }), original.steps)
            XCTAssertEqual(try book.remove("pad"), pad.phrase)
            XCTAssertEqual(book.saved, [original])
        }
    }

    func testOlderCollidingWakeVariantsNeedAnExactChoiceAndSurviveRoundTrips() throws {
        let rows: [[String: Any]] = [
            ["phrase": "请下一首", "steps": [["action": "media.restart"]], "disabled": true],
            ["phrase": "你好缪斯下一首", "steps": [["action": "media.pause"]]],
            ["phrase": "次", "steps": [["action": "media.previous"]]],
            ["phrase": "ミューズ次", "steps": [["action": "media.play"]], "disabled": true]
        ]
        let stored: [String: Any] = ["enabled": true, "disabled": [String](),
                                     "disabledWidgets": [String](), "saved": rows]
        var book = try JSONDecoder().decode(QuickBook.self, from: JSONSerialization.data(withJSONObject: stored))
        let original = book
        XCTAssertNil(book.match("下一首", widget: { _ in nil }))
        XCTAssertThrowsError(try book.remove("下一首"))
        XCTAssertThrowsError(try book.register("下一首", rules: [["command": "media.play"]], widgets: []))
        XCTAssertEqual(book, original)
        XCTAssertNil(book.match("请下一首", widget: { _ in nil }))
        XCTAssertEqual(book.match("你好缪斯下一首", widget: { _ in nil })?.first?.action, .pause)
        XCTAssertEqual(book.match("次", widget: { _ in nil })?.first?.action, .previous)
        XCTAssertNil(book.match("ミューズ次", widget: { _ in nil }))
        _ = try book.register("ミューズ次", rules: [["command": "media.pause"]], widgets: [])
        XCTAssertEqual(Array(book.saved.prefix(3)), Array(original.saved.prefix(3)))
        XCTAssertEqual(book.saved.last?.disabled, true)
        XCTAssertEqual(try book.remove("你好缪斯下一首"), "你好缪斯下一首")
        let restored = try JSONDecoder().decode(QuickBook.self, from: JSONEncoder().encode(book))
        XCTAssertEqual(restored, book)
        XCTAssertNil(restored.match("下一首", widget: { _ in nil }))
        XCTAssertEqual(restored.saved.map(\.phrase), ["请下一首", "次", "ミューズ次"])
    }
}

extension ShortcutTests {
    func testLatinWakeNextToKanaOrHanReplacesAndRemovesAtCapacity() throws {
        var book = QuickBook()
        let examples = ["次の曲にして", "つぎ", "播放音乐", "播放音樂"]
        let original = [["command": "media.restart"]]
        for phrase in examples {
            _ = try book.register(phrase, rules: original, widgets: [])
            book.setEnabled(false, phrase: phrase)
        }
        for index in examples.count..<100 {
            _ = try book.register("sample \(index)", rules: original, widgets: [])
        }
        for (index, name) in examples.enumerated() {
            let joined = "Hey Muse" + name
            let residual = "Muse" + name
            let updated = try book.register(joined, rules: [["command": "media.previous"]], widgets: [])
            XCTAssertEqual(book.saved.count, 100)
            XCTAssertEqual(book.saved[index], updated)
            XCTAssertEqual(updated.disabled, true)
            XCTAssertNil(book.match(residual, widget: { _ in nil }))
            XCTAssertNil(book.match(joined, widget: { _ in nil }))
            book.setEnabled(true, phrase: updated.phrase)
            for phrase in [name, joined, residual, "Ｈｅｙ　Ｍｕｓｅ" + name] {
                XCTAssertEqual(book.match(phrase, widget: { _ in nil }), [QuickStep(action: .previous)], phrase)
            }
        }
        let restored = try JSONDecoder().decode(QuickBook.self, from: JSONEncoder().encode(book))
        XCTAssertEqual(restored, book)
        for name in examples {
            XCTAssertEqual(try book.remove("Muse" + name), name)
            XCTAssertThrowsError(try book.remove("Hey Muse" + name))
        }
        XCTAssertEqual(book.saved, Array(restored.saved.dropFirst(examples.count)))
        XCTAssertEqual(book.match("Hey Muse次の曲にして", widget: { _ in nil }), [QuickStep(action: .next)])
        XCTAssertEqual(book.match("Muse播放音樂", widget: { _ in nil }), [QuickStep(action: .play)])
    }

    func testJoinedLatinWakePreservesEnglishWordsAndLongerCardNames() throws {
        var book = QuickBook()
        let previous = [["command": "media.previous"]]
        for (word, short) in [("MusePad", "Pad"), ("heymusenext", "next"), ("muse-étoile", "étoile"),
                              ("Muse-次", "次"), ("Muse_予定", "予定")] {
            let exact = try book.register(word, rules: previous, widgets: [])
            XCTAssertNil(book.match(word + "?", widget: { _ in nil }))
            XCTAssertThrowsError(try book.remove(short))
            _ = try book.register(short, rules: [["command": "media.restart"]], widgets: [])
            XCTAssertEqual(book.match(word, widget: { _ in nil }), exact.steps)
            XCTAssertEqual(try book.remove(short), short)
            XCTAssertEqual(try book.remove(word), word)
        }
        _ = try book.register("ニュースを出して", rules: previous, widgets: [])
        let names = ["museにゅーす": "Full", "にゅーす": "Short"]
        XCTAssertEqual(book.match("Museニュースを出して", widget: { names[$0] })?.first?.name, "Full")
        XCTAssertEqual(book.match("Muse、ニュースを出して", widget: { names[$0] })?.first?.action, .previous)
        book.disabledWidgets.insert("Full")
        XCTAssertNil(book.match("Museニュースを出して", widget: { names[$0] }))
        XCTAssertNil(book.match("Hey Muse次の曲にして？", widget: { _ in nil }))
        XCTAssertNil(book.match("「Muse次の曲にして」", widget: { _ in nil }))
    }

    func testMixedLanguageGreetingLeavesAWholeEnglishWidgetCommand() throws {
        let aliases = ["news": "Digest", "newsplease": "Headlines", "musepad": "Dashboard"]
        for wake in ["ねえ Muse, ", "ヘイ Muse、", "你好 Muse, ", "嘿 Muse，", "你好缪斯，", "你好繆斯，"] {
            var book = QuickBook()
            for (request, target) in [("Show news", "Digest"), ("Please open my news", "Digest"),
                                      ("Show newsplease", "Headlines"), ("Show MusePad please", "Dashboard")] {
                XCTAssertEqual(book.match(wake + request, widget: { aliases[$0] }),
                               [QuickStep(action: .show, name: target, seconds: 60)], wake + request)
            }
            XCTAssertEqual(book.match(wake + "Hide news", widget: { aliases[$0] }), [QuickStep(action: .hide)])
            for phrase in ["Show news?", "“Show news”", "Showcase news", "Show news please why"] {
                XCTAssertNil(book.match(wake + phrase, widget: { aliases[$0] }), wake + phrase)
            }
            book.disabledWidgets.insert("Headlines")
            XCTAssertNil(book.match(wake + "Show newsplease", widget: { aliases[$0] }))
            _ = try book.register("show news", rules: [["command": "media.pause"]], widgets: [])
            XCTAssertEqual(book.match(wake + "Show news", widget: { aliases[$0] })?.first?.action, .pause)
            book.setEnabled(false, phrase: "show news")
            XCTAssertNil(book.match(wake + "Show news", widget: { aliases[$0] }))
        }
    }
}

extension ShortcutTests {
    func testPolitenessDoesNotConsumeTheOnlyNamedWidgetAfterMixedWakes() throws {
        var book = QuickBook()
        let saved = [["command": "media.restart"]]
        for phrase in ["show", "显示", "顯示", "を見せて"] {
            _ = try book.register(phrase, rules: saved, widgets: ["Please"])
        }
        let names = ["please": "Please", "news": "News"]
        for request in ["Show Please", "Hey Muse, Show Please", "ねえ Muse, Show Please",
                        "你好缪斯，Show Please", "你好繆斯，Please show Please please",
                        "ねえ Muse, Please を見せてください", "请显示 Please", "請顯示 Please",
                        "你好缪斯，请，显示 Please", "你好繆斯，請，顯示 Please"] {
            XCTAssertEqual(book.match(request, widget: { names[$0] }),
                           [QuickStep(action: .show, name: "Please", seconds: 60)], request)
            XCTAssertNil(book.match(request, widget: { _ in nil }), request)
            XCTAssertThrowsError(try book.remove(request), request)
        }
        XCTAssertEqual(book.saved.count, 4)
        XCTAssertEqual(book.match("ねえ Muse, show", widget: { names[$0] })?.first?.action, .restart)
        XCTAssertEqual(book.match("你好缪斯，please show news please", widget: { names[$0] })?.first?.name, "News")
        book.disabledWidgets.insert("Please")
        XCTAssertNil(book.match("ねえ Muse, Show Please", widget: { names[$0] }))
        XCTAssertNil(book.match("你好缪斯，Show Please", widget: { names[$0] }))
    }

    func testBuiltInLengthCountsTheRequestAfterEveryRecognizedGreeting() {
        let book = QuickBook()
        let expected = [QuickStep(action: .quieter, small: true)]
        let limit = "turn the volume down a little"
        let over = "turn the volume down a bit a bit"
        XCTAssertEqual(SpokenText.key(limit).count, 24)
        XCTAssertEqual(SpokenText.key(over).count, 25)
        for wake in ["", "Hey Muse, ", "ねえ Muse, ", "你好 Muse, ", "你好缪斯，", "你好繆斯，"] {
            XCTAssertEqual(book.match(wake + "turn the volume down a bit", widget: { _ in nil }), expected, wake)
            XCTAssertEqual(book.match(wake + limit, widget: { _ in nil }), expected, wake)
            XCTAssertNil(book.match(wake + over, widget: { _ in nil }), wake)
            XCTAssertNil(book.match(wake + limit + "?", widget: { _ in nil }), wake)
        }
    }
}
