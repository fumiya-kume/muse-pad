import UIKit
import XCTest

/// The unpaired tour is entirely local. No login, grants, captures or writes.
@MainActor final class SampleLanguageJourney: XCTestCase {
    private let app = XCUIApplication()

    private struct Copy {
        let tag: String
        let locale: String
        let tour: String
        let sample: String
        let question: String
        let answer: String
        let finish: String
        let intro: String
    }

    func testLocalizedTourReturnsToAnEmptyLocalConversationAtLargeTextSizes() {
        continueAfterFailure = false
        let languages = [
            Copy(tag: "en", locale: "en_US", tour: "Take a tour", sample: "Try a sample conversation",
                 question: "What can I pack for the beach?",
                 answer: "A towel, a hat and a bottle of water. Leave a little room for a book, too.",
                 finish: "Finish tour", intro: "Try a sample"),
            Copy(tag: "ja", locale: "ja_JP", tour: "試してみる", sample: "サンプル会話を試す",
                 question: "海へ行くときの持ち物は？",
                 answer: "タオル、帽子、水筒がおすすめ。本を一冊入れる余裕も残してね。",
                 finish: "体験を終える", intro: "サンプルを試す"),
            Copy(tag: "zh-Hans", locale: "zh_CN", tour: "查看导览", sample: "试用示例对话",
                 question: "去海边可以带些什么？",
                 answer: "带条毛巾、一顶帽子和一瓶水。别忘了留点地方放本书。",
                 finish: "结束导览", intro: "试用示例"),
            Copy(tag: "zh-Hant", locale: "zh_TW", tour: "查看導覽", sample: "試用範例對話",
                 question: "去海邊可以帶些什麼？",
                 answer: "帶條毛巾、一頂帽子和一瓶水。別忘了留點空間放本書。",
                 finish: "結束導覽", intro: "試用範例")
        ]
        XCUIDevice.shared.orientation = .portrait
        for labels in languages {
            app.launchArguments = [
                "-AppleLanguages", "(\(labels.tag))", "-AppleLocale", labels.locale,
                "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityLarge.rawValue
            ]
            app.launch()
            defer { app.terminate() }
            runTour(labels)
        }
    }

    private func runTour(_ labels: Copy) {
        let pair = app.buttons["room.pair"]
        let tour = app.buttons["room.tour"]
        XCTAssertTrue(ready(pair, timeout: 15), labels.tag)
        XCTAssertTrue(ready(tour), labels.tag)
        XCTAssertFalse(pair.frame.intersects(tour.frame), labels.tag)
        XCTAssertEqual(tour.label, labels.tour, labels.tag)
        tour.tap()

        let sample = app.buttons["widgets.sample"]
        XCTAssertTrue(ready(sample), labels.tag)
        XCTAssertEqual(sample.label, labels.sample, labels.tag)
        sample.tap()
        let finish = app.buttons["sample.finish"]
        let first = app.buttons["sample.choice.0"]
        XCTAssertTrue(ready(finish), labels.tag)
        XCTAssertEqual(finish.label, labels.finish, labels.tag)
        XCTAssertTrue(reveal(first), labels.tag)
        XCTAssertEqual(first.label, labels.question, labels.tag)
        XCTAssertFalse(first.frame.intersects(finish.frame), labels.tag)
        first.tap()

        let prompt = app.staticTexts["sample.prompt"]
        let answer = app.staticTexts["sample.answer"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5), labels.tag)
        XCTAssertEqual(prompt.label, labels.question, labels.tag)
        XCTAssertTrue(answer.waitForExistence(timeout: 5), labels.tag)
        XCTAssertEqual(answer.label, labels.answer, labels.tag)
        XCTAssertTrue(reveal(app.buttons["sample.again"]), labels.tag)
        XCTAssertTrue(ready(finish), labels.tag)
        XCTAssertFalse(app.buttons["sample.again"].frame.intersects(finish.frame), labels.tag)
        finish.tap()

        let chat = app.buttons["room.chat"]
        XCTAssertTrue(ready(pair), labels.tag)
        XCTAssertTrue(ready(chat), labels.tag)
        chat.tap()
        let intro = app.buttons["chat.sample"]
        XCTAssertTrue(reveal(intro), labels.tag)
        XCTAssertEqual(intro.label, labels.intro, labels.tag)
        XCTAssertFalse(prompt.exists, labels.tag)
        XCTAssertFalse(answer.exists, labels.tag)
        XCTAssertFalse(app.staticTexts[labels.answer].exists, labels.tag)
        intro.tap()
        XCTAssertTrue(reveal(first), labels.tag)
        XCTAssertFalse(answer.exists, labels.tag)
        XCTAssertTrue(ready(finish), labels.tag)
        finish.tap()
        XCTAssertTrue(ready(pair), labels.tag)
    }

    /// Wait through the sliding panel transition before comparing targets.
    private func ready(_ item: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let limit = Date().addingTimeInterval(timeout)
        var lastFrame: CGRect?
        repeat {
            if item.exists, item.isHittable, item.isEnabled, !item.frame.isEmpty {
                let frame = item.frame
                if frame == lastFrame { return true }
                lastFrame = frame
            } else { lastFrame = nil }
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        } while Date() < limit
        return false
    }

    private func reveal(_ item: XCUIElement) -> Bool {
        guard item.waitForExistence(timeout: 5) else { return false }
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<10 {
            guard scroll.exists, !scroll.frame.isEmpty else { return ready(item) }
            if scroll.frame.contains(item.frame), ready(item, timeout: 1) { return true }
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.75))
            let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.4))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        return false
    }
}
