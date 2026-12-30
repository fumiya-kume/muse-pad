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
