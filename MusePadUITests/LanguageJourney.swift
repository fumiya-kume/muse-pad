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
        let prompt: String
        let save: String
        let versions: String
        let back: String
        let check: String
        let open: String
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

    private func formViewport(below header: XCUIElement) -> CGRect? {
        let form = [app.collectionViews.firstMatch, app.tables.firstMatch, app.scrollViews.firstMatch]
            .first(where: { $0.exists && !$0.frame.isEmpty })
        guard let form, let bar = (try? header.snapshot())?.frame, !bar.isEmpty else { return nil }
        var visible = app.frame.intersection(form.frame)
        if bar.intersects(visible) {
            visible = visible.divided(atDistance: bar.maxY - visible.minY, from: .minYEdge).remainder
        }
        return visible.isEmpty ? nil : visible
    }

    /// Form controls can be lazily created when the text size increases.
    /// Scroll only inside the active sheet and do not touch any control.
    private func reveal(_ item: XCUIElement, enabled: Bool = true, navigation: String = "sheet.close") -> Bool {
        let header = app.buttons[navigation]
        guard header.waitForExistence(timeout: 6) else { return false }
        for _ in 0..<12 {
            guard let visible = formViewport(below: header) else { return false }
            let frame = item.exists ? item.frame : .zero
            if !frame.isEmpty, visible.contains(frame), !enabled || item.isHittable { return true }
            let above = !frame.isEmpty && frame.minY < visible.minY
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = visible.midX - app.frame.minX
            let y = visible.minY - app.frame.minY
            let upper = origin.withOffset(CGVector(dx: x, dy: y + visible.height * 0.31))
            let lower = origin.withOffset(CGVector(dx: x, dy: y + visible.height * 0.68))
            let (start, end) = above ? (upper, lower) : (lower, upper)
            start.press(forDuration: 0.1, thenDragTo: end)
        }
        return false
    }

    func testFourLanguagesKeepPairingAndUpdateControlsDistinctAtLargeTextSizes() {
        continueAfterFailure = false
        let languages = [
            Labels(tag: "en", region: "en_US", settings: "Settings", cancel: "Cancel", done: "Done",
                   prompt: "Paste or type your personal SDK token", save: "Save token",
                   versions: "Versions and updates", back: "Back to Settings", check: "Check for updates", open: "Open MusePad releases in browser"),
            Labels(tag: "ja", region: "ja_JP", settings: "設定", cancel: "キャンセル", done: "完了",
                   prompt: "個人用SDKトークンを入力またはペースト", save: "トークンを保存",
                   versions: "バージョンと更新", back: "設定に戻る", check: "アップデートを確認", open: "ブラウザでMusePadの公開版を見る"),
            Labels(tag: "zh-Hans", region: "zh_CN", settings: "设置", cancel: "取消", done: "完成",
                   prompt: "粘贴或输入个人 SDK 令牌", save: "保存令牌",
                   versions: "版本和更新", back: "返回设置", check: "检查更新", open: "在浏览器中查看 MusePad 公开版本"),
            Labels(tag: "zh-Hant", region: "zh_TW", settings: "設定", cancel: "取消", done: "完成",
                   prompt: "貼上或輸入個人 SDK 權杖", save: "儲存權杖",
                   versions: "版本與更新", back: "返回設定", check: "檢查更新", open: "在瀏覽器中查看 MusePad 公開版本")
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
        let prompt = app.staticTexts["setup.tokenPrompt"]
        XCTAssertTrue(reveal(prompt), labels.tag)
        XCTAssertEqual(prompt.label, labels.prompt, labels.tag)
        let token = app.secureTextFields["setup.token"]
        XCTAssertTrue(reveal(token), labels.tag)
        XCTAssertEqual(token.label, labels.prompt, labels.tag)
        let save = app.buttons["setup.save"]
        XCTAssertTrue(reveal(save, enabled: false), labels.tag)
        XCTAssertEqual(save.label, labels.save, labels.tag)
        XCTAssertFalse(save.isEnabled, labels.tag)
        let next = app.buttons["setup.continue"]
        XCTAssertTrue(reveal(next, enabled: false), labels.tag)
        XCTAssertFalse(next.isEnabled, labels.tag)
        XCTAssertFalse(close.frame.intersects(next.frame), labels.tag)
        close.tap()

        XCTAssertTrue(reachable(settings), labels.tag)
        settings.tap()
        XCTAssertTrue(reachable(close), labels.tag)
        XCTAssertEqual(close.label, labels.done, labels.tag)
        let releases = app.buttons["settings.releases"]
        XCTAssertTrue(reveal(releases), labels.tag)
        XCTAssertTrue(reachable(releases), labels.tag)
        XCTAssertEqual(releases.label, labels.versions, labels.tag)
        // A visible cell can still be moving after a drag. Check the entire
        // row twice below the toolbar before one physical tap in its center.
        guard stableTapTarget("settings.releases", observe: {
            guard self.app.buttons.matching(identifier: "settings.releases").count == 1,
                  let visible = self.formViewport(below: close),
                  let row = try? releases.snapshot(), row.isEnabled, !row.frame.isEmpty,
                  visible.contains(row.frame), releases.isHittable else { return nil }
            return row.frame
        }) else {
            XCTFail("Expected one stable, tappable update row in " + labels.tag)
            return
        }
        releases.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let back = app.buttons["releases.return"]
        guard reachable(back, within: 15) else {
            for name in ["settings.releases", "sheet.close", "releases.return", "releases.check", "releases.open"] {
                let item = app.buttons[name]
                if item.exists { print("MusePad update control", name, item.frame, item.isHittable) }
            }
            XCTFail("Opening updates must expose a Back to Settings button in " + labels.tag)
            return
        }
        XCTAssertEqual(back.label, labels.back, labels.tag)
        let check = app.buttons["releases.check"]
        XCTAssertTrue(reveal(check, navigation: "releases.return"), labels.tag)
        XCTAssertTrue(reachable(check), labels.tag)
        XCTAssertEqual(check.label, labels.check, labels.tag)
        XCTAssertFalse(check.frame.intersects(back.frame), labels.tag)
        let open = app.buttons["releases.open"]
        XCTAssertTrue(reveal(open, navigation: "releases.return"), labels.tag)
        XCTAssertTrue(reachable(open), labels.tag)
        XCTAssertEqual(open.label, labels.open, labels.tag)
        XCTAssertNotEqual(open.label, labels.check, labels.tag)
        XCTAssertTrue(reachable(back), labels.tag)
        XCTAssertFalse(open.frame.intersects(back.frame), labels.tag)
        back.tap()
        XCTAssertTrue(reachable(releases), labels.tag)
        XCTAssertFalse(back.exists, labels.tag)
        XCTAssertTrue(reachable(close), labels.tag)
        XCTAssertEqual(close.label, labels.done, labels.tag)
        close.tap()
        XCTAssertTrue(reachable(pair), labels.tag)
        XCTAssertEqual(settings.label, labels.settings, labels.tag)
    }
}
