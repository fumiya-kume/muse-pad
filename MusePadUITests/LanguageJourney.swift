import XCTest
import UIKit

/// Offline navigation only. No credentials, visits to external pages, new
/// screenshot attachments or changes to the room's saved preferences.
@MainActor final class LanguageJourney: XCTestCase {
    private let app = XCUIApplication()

    private struct Labels {
        let tag: String
        let region: String
        let settings: String
        let cancel: String
        let done: String
        let check: String
    }

    private func reachable(_ item: XCUIElement, within seconds: TimeInterval = 5) -> Bool {
        let limit = Date().addingTimeInterval(seconds)
        repeat {
            if item.exists && item.isEnabled && item.isHittable && !item.frame.isEmpty {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        } while Date() < limit
        return false
    }

    /// Form controls can be lazily created when the text size increases.
    /// Scroll only inside the active sheet and do not touch any control.
    private func reveal(_ item: XCUIElement, enabled: Bool = true, navigation: String = "sheet.close") -> Bool {
        guard app.buttons[navigation].waitForExistence(timeout: 6) else { return false }
        for _ in 0..<12 {
            let form = [app.collectionViews.firstMatch, app.tables.firstMatch, app.scrollViews.firstMatch]
                .first(where: { $0.exists && !$0.frame.isEmpty })
            guard let form else { return false }
            let visible = app.frame.intersection(form.frame)
            if item.exists, !item.frame.isEmpty,
               visible.contains(CGPoint(x: item.frame.midX, y: item.frame.midY)),
               !enabled || item.isHittable { return true }
            let start = form.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.77))
            let end = form.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.32))
            start.press(forDuration: 0.1, thenDragTo: end)
        }
        return false
    }

    func testFourLanguagesKeepPairingAndUpdateControlsDistinctAtLargeTextSizes() {
        continueAfterFailure = false
        let languages = [
            Labels(tag: "en", region: "en_US", settings: "Settings", cancel: "Cancel", done: "Done",
                   check: "Check for updates"),
            Labels(tag: "ja", region: "ja_JP", settings: "設定", cancel: "キャンセル", done: "完了",
                   check: "アップデートを確認"),
            Labels(tag: "zh-Hans", region: "zh_CN", settings: "设置", cancel: "取消", done: "完成",
                   check: "检查更新"),
            Labels(tag: "zh-Hant", region: "zh_TW", settings: "設定", cancel: "取消", done: "完成",
                   check: "檢查更新")
        ]
        for labels in languages {
            XCUIDevice.shared.orientation = .portrait
            app.launchArguments = [
                "-AppleLanguages", "(\(labels.tag))", "-AppleLocale", labels.region,
                "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityLarge.rawValue
            ]
            app.launch()
            defer { app.terminate() }
            checkRoute(labels)
        }
    }

    private func checkRoute(_ labels: Labels) {
        let settings = app.buttons["room.settings"]
        let pair = app.buttons["room.pair"]
        let tour = app.buttons["room.tour"]
        let close = app.buttons["sheet.close"]
        XCTAssertTrue(reachable(pair, within: 15), labels.tag)
        XCTAssertTrue(reachable(tour), labels.tag)
        XCTAssertTrue(reachable(settings), labels.tag)
        XCTAssertFalse(pair.frame.intersects(tour.frame), labels.tag)
        XCTAssertEqual(settings.label, labels.settings, labels.tag)

        pair.tap()
        XCTAssertTrue(reachable(close), labels.tag)
        XCTAssertEqual(close.label, labels.cancel, labels.tag)
        let token = app.secureTextFields["setup.token"]
        XCTAssertTrue(reveal(token), labels.tag)
        let next = app.buttons["setup.continue"]
        XCTAssertTrue(reveal(next, enabled: false), labels.tag)
        XCTAssertFalse(next.isEnabled, labels.tag)
        XCTAssertFalse(close.frame.intersects(next.frame), labels.tag)
        close.tap()

        XCTAssertTrue(reachable(settings), labels.tag)
        settings.tap()
        XCTAssertTrue(reachable(close), labels.tag)
        XCTAssertEqual(close.label, labels.done, labels.tag)
        let releases = app.descendants(matching: .any).matching(identifier: "settings.releases").firstMatch
        XCTAssertTrue(reveal(releases), labels.tag)
        XCTAssertTrue(reachable(releases), labels.tag)
        releases.tap()
        let back = app.buttons["releases.return"]
        XCTAssertTrue(reachable(back), labels.tag)
        let check = app.buttons["releases.check"]
        XCTAssertTrue(reveal(check, navigation: "releases.return"), labels.tag)
        XCTAssertTrue(reachable(check), labels.tag)
        XCTAssertEqual(check.label, labels.check, labels.tag)
        let open = app.buttons["releases.open"]
        XCTAssertTrue(reveal(open, navigation: "releases.return"), labels.tag)
        XCTAssertTrue(reachable(open), labels.tag)
        XCTAssertNotEqual(open.label, labels.check, labels.tag)
        XCTAssertTrue(reachable(back), labels.tag)
        back.tap()
        XCTAssertTrue(reachable(releases), labels.tag)
        XCTAssertTrue(reachable(close), labels.tag)
        XCTAssertEqual(close.label, labels.done, labels.tag)
        close.tap()
        XCTAssertTrue(reachable(pair), labels.tag)
        XCTAssertEqual(settings.label, labels.settings, labels.tag)
    }
}
