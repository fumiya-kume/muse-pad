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
        let navigation = app.navigationBars.firstMatch
        var top = bar.maxY
        if navigation.exists, navigation.frame.intersects(bar) {
            top = max(top, navigation.frame.maxY)
        }
        if top > visible.minY {
            guard top < visible.maxY else { return nil }
            visible = visible.divided(atDistance: top - visible.minY, from: .minYEdge).remainder
        }
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists, keyboard.frame.intersects(visible) {
            visible.size.height = max(0, keyboard.frame.minY - visible.minY)
        }
        return visible.isEmpty ? nil : visible
    }

    /// A lazy row can disappear above the toolbar as well as below the fold.
    /// Use its successor only to choose a scroll direction. Success always
    /// requires the target itself, fully inside the settled sheet twice.
    private func reveal(_ item: XCUIElement, _ name: String, enabled: Bool = true,
                        before successor: XCUIElement? = nil, navigation: String = "sheet.close") -> Bool {
        let header = app.buttons[navigation]
        var trace = [String]()
        var found = false
        defer {
            if !found {
                // Only fixed test IDs, geometry and flags. No field values,
                // accessibility descriptions, hierarchy dumps or screenshots.
                print("MusePad reveal failed", name, "requires hit", enabled, "navigation", navigation)
                for step in trace { print(step) }
                if app.state == .runningForeground {
                    print("MusePad window", app.frame, "keyboard", app.keyboards.firstMatch.exists)
                    for area in [app.collectionViews.firstMatch, app.tables.firstMatch, app.scrollViews.firstMatch,
                                 app.navigationBars.firstMatch] where area.exists {
                        print("MusePad area", area.elementType.rawValue, area.frame)
                    }
                    if header.exists { print("MusePad header", header.frame) }
                    if item.exists { print("MusePad target", item.frame, "enabled", item.isEnabled, "hit", item.isHittable) }
                    if name.hasPrefix("setup.") {
                        for id in ["setup.save", "setup.continue", "setup.defer"] {
                            let row = app.buttons[id]
                            if row.exists { print("MusePad adjacent row", id, row.frame, "enabled", row.isEnabled) }
                        }
                    }
                }
            }
        }
        guard header.waitForExistence(timeout: 6) else { return false }
        let paths: [(x: CGFloat, y: CGFloat)] = [(0.08, 0.50), (0.50, 0.62), (0.86, 0.38)]
        for attempt in 0...12 {
            guard let visible = formViewport(below: header) else { return false }
            let exists = item.exists
            let frame = exists ? item.frame : .zero
            let inside = !frame.isEmpty && visible.contains(frame)
            let ready = inside && (!enabled || item.isHittable)
            trace.append("Step \(attempt) viewport \(visible) exists \(exists) target \(frame) inside \(inside) ready \(ready)")
            if ready {
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                if let settled = formViewport(below: header), settled.contains(frame),
                   item.exists, item.frame == frame, !enabled || item.isHittable {
                    found = true
                    return true
                }
                trace.append("Geometry or reachability changed during confirmation")
                continue
            }
            guard attempt < 12 else { break }
            var following = CGRect.zero
            if let successor, successor.exists { following = successor.frame }
            let passed = !following.isEmpty && visible.intersects(following) &&
                (frame.isEmpty || frame.minY >= following.minY)
            let above = passed || (!frame.isEmpty && frame.minY < visible.minY)
            let gap = above ? visible.minY - frame.minY : frame.maxY - visible.maxY
            // Vary both axes so the same field or row cannot intercept
            // every drag. Limit travel for partial rows and stop before lifting.
            let step = visible.height * 0.42
            let distance = passed ? step / 2 : (frame.isEmpty ? step : min(step, max(72, gap + 36)))
            let path = paths[attempt % paths.count]
            let window = app.frame
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = visible.minX + visible.width * path.x - window.minX
            let y = visible.minY + visible.height * path.y - window.minY
            let upper = origin.withOffset(CGVector(dx: x, dy: y - distance / 2))
            let lower = origin.withOffset(CGVector(dx: x, dy: y + distance / 2))
            let (start, end) = above ? (upper, lower) : (lower, upper)
            trace.append("Successor \(following) drag center (\(x), \(y)) dy \(above ? distance : -distance)")
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.15)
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
        let token = app.secureTextFields["setup.token"]
        let save = app.buttons["setup.save"]
        let next = app.buttons["setup.continue"]
        XCTAssertTrue(reveal(prompt, "setup.tokenPrompt", before: token), labels.tag)
        XCTAssertEqual(prompt.label, labels.prompt, labels.tag)
        XCTAssertTrue(reveal(token, "setup.token", before: save), labels.tag)
        XCTAssertEqual(token.label, labels.prompt, labels.tag)
        XCTAssertTrue(reveal(save, "setup.save", enabled: false, before: next), labels.tag)
        XCTAssertEqual(save.label, labels.save, labels.tag)
        XCTAssertFalse(save.isEnabled, labels.tag)
        XCTAssertTrue(reveal(next, "setup.continue", enabled: false, before: app.buttons["setup.defer"]), labels.tag)
        XCTAssertFalse(next.isEnabled, labels.tag)
        XCTAssertFalse(close.frame.intersects(next.frame), labels.tag)
        close.tap()

        XCTAssertTrue(reachable(settings), labels.tag)
        settings.tap()
        XCTAssertTrue(reachable(close), labels.tag)
        XCTAssertEqual(close.label, labels.done, labels.tag)
        let releases = app.buttons["settings.releases"]
        XCTAssertTrue(reveal(releases, "settings.releases"), labels.tag)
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
        XCTAssertTrue(reveal(check, "releases.check", before: app.buttons["releases.open"], navigation: "releases.return"), labels.tag)
        XCTAssertTrue(reachable(check), labels.tag)
        XCTAssertEqual(check.label, labels.check, labels.tag)
        XCTAssertFalse(check.frame.intersects(back.frame), labels.tag)
        let open = app.buttons["releases.open"]
        XCTAssertTrue(reveal(open, "releases.open", navigation: "releases.return"), labels.tag)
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
