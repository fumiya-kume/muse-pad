import XCTest
import UIKit

/// Offline navigation only. No credentials, visits to external pages, new
/// screenshot attachments or changes to the room's saved preferences.
@MainActor final class LanguageJourney: XCTestCase {
    func testFourLanguagesKeepPairingAndUpdateControlsDistinctAtLargeTextSizes() {
        continueAfterFailure = false
        let form = LocalizedSettingsForm()
        form.runLanguages(at: .accessibilityLarge, journey: form.checkRoute)
    }
}

/// Keep both journeys on the same translations, launch settings and scrolling
/// behavior. Each test owns its own application and runs independently.
@MainActor final class LocalizedSettingsForm {
    let app = XCUIApplication()
    private var failures: [String] = []

    // Collect read-only observations across languages. Navigation and tap
    // preconditions still fail immediately, before any further interaction.
    func verifyInspection(_ condition: Bool, _ context: String, _ requirement: String) {
        guard !condition else { return }
        let issue = context + " " + requirement
        print("MusePad failed inspection", issue)
        failures.append(issue)
    }

    struct Labels {
        let tag: String
        let region: String
        let settings: String
        let cancel: String
        let done: String
        let pair: String
        let terms: String
        let tokenLink: String
        let prompt: String
        let save: String
        let shortcuts: String
        let browser: String
        let review: String
        let question: String
        let erase: String
        let versions: String
        let check: String
        let open: String
    }

    func reachable(_ item: XCUIElement, within seconds: TimeInterval = 5) -> Bool {
        let limit = ContinuousClock.now.advanced(by: .seconds(seconds))
        var observations = 0
        repeat {
            observations += 1
            if item.exists, let state = try? item.snapshot(),
               state.isEnabled, !state.frame.isEmpty, item.isHittable {
                return true
            }
            // A slow first query can consume the whole interval. Allow one
            // more observation after a miss, without restarting the clock.
            if observations >= 2 && ContinuousClock.now >= limit { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        } while observations < 2 || ContinuousClock.now < limit
        return false
    }

    private struct Sheet {
        let form: XCUIElement
        let visible: CGRect
        let window: CGRect

        func sameViewport(as other: Sheet) -> Bool {
            window == other.window && visible == other.visible
        }
    }

    private func sheet(below header: XCUIElement, expecting title: String) -> Sheet? {
        guard app.state == .runningForeground, header.exists, let control = try? header.snapshot(),
              control.label == title, control.isEnabled, header.isHittable else { return nil }
        let bar = control.frame
        let window = app.frame
        var active: (XCUIElement, CGRect)?
        for form in [app.collectionViews.firstMatch, app.tables.firstMatch, app.scrollViews.firstMatch] where form.exists {
            let bounds = form.frame.intersection(window)
            guard !bounds.isEmpty, bounds.minX <= bar.midX, bounds.maxX >= bar.midX, bounds.maxY > bar.maxY else { continue }
            active = (form, bounds)
            break
        }
        guard let (form, bounds) = active, !bar.isEmpty else { return nil }
        var visible = bounds
        let navigation = app.navigationBars.firstMatch
        var top = bar.maxY
        if navigation.exists {
            let frame = navigation.frame
            if frame.intersects(bar) { top = max(top, frame.maxY) }
        }
        if top > visible.minY {
            guard top < visible.maxY else { return nil }
            visible = visible.divided(atDistance: top - visible.minY, from: .minYEdge).remainder
        }
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            let frame = keyboard.frame
            if frame.intersects(visible) { visible.size.height = max(0, frame.minY - visible.minY) }
        }
        guard visible.width > 80, visible.height > 100 else { return nil }
        return Sheet(form: form, visible: visible, window: window)
    }

    /// Track actual movement on the long Settings form. Only keep geometry
    /// and known identifiers. Never traverse the enrollment form.
    private struct Landmarks: Equatable {
        var rows = [String: CGRect]()
        var cells = [CGRect]()

        @MainActor init(_ sheet: Sheet) {
            let names: Set<String> = ["settings.pair", "settings.mute", "settings.light",
                                      "settings.guidedAccess", "settings.rest", "settings.passcode",
                                      "settings.releases", "settings.reminders"]
            guard let root = try? sheet.form.snapshot() else { return }
            var elements = root.children
            while let node = elements.popLast() {
                elements.append(contentsOf: node.children)
                let frame = node.frame
                guard !frame.isEmpty, sheet.visible.intersects(frame) else { continue }
                if node.elementType == .cell { cells.append(frame) }
                if names.contains(node.identifier) { rows[node.identifier] = frame }
            }
            cells.sort { $0.minY < $1.minY }
        }

        var measured: Bool { !rows.isEmpty || !cells.isEmpty }
    }

    /// A lazy row can disappear above the toolbar as well as below the fold.
    /// Use its successor only to choose a scroll direction. Success always
    /// requires the target itself, fully inside the settled sheet twice.
    func reveal(_ item: XCUIElement, _ name: String, headerTitle: String, enabled: Bool = true,
                before successor: XCUIElement? = nil, navigation: XCUIElement? = nil) -> Bool {
        let header = navigation ?? app.buttons["sheet.close"]
        let settings = name == "settings.releases"
        var trace = [String]()
        var found = false
        defer {
            if !found {
                // Only fixed test IDs, geometry and flags. No field values,
                // accessibility descriptions, hierarchy dumps or screenshots.
                print("MusePad reveal failed", name, "requires hit", enabled, "sheet header", navigation == nil)
                for step in trace { print(step) }
                if app.state == .runningForeground {
                    print("MusePad window", app.frame, "keyboard", app.keyboards.firstMatch.exists,
                          "alert", app.alerts.firstMatch.exists, "menu", app.menus.firstMatch.exists)
                    for area in [app.collectionViews.firstMatch, app.tables.firstMatch, app.scrollViews.firstMatch,
                                 app.navigationBars.firstMatch] where area.exists {
                        print("MusePad area", area.elementType.rawValue, area.frame)
                    }
                    if header.exists {
                        print("MusePad header", header.frame, "expected", header.label == headerTitle,
                              "enabled", header.isEnabled, "hit", header.isHittable)
                    }
                    if item.exists { print("MusePad target", item.frame, "enabled", item.isEnabled, "hit", item.isHittable) }
                    if name.hasPrefix("setup.") {
                        for id in ["setup.save", "setup.continue", "setup.defer"] {
                            let row = app.buttons[id]
                            if row.exists { print("MusePad adjacent row", id, row.frame, "enabled", row.isEnabled) }
                        }
                    }
                    if settings {
                        for id in ["settings.pair", "settings.mute", "settings.light", "settings.guidedAccess",
                                   "settings.rest", "settings.passcode", "settings.releases", "settings.reminders",
                                   "releases.return", "setup.continue"] {
                            let row = app.descendants(matching: .any).matching(identifier: id).firstMatch
                            if row.exists { print("MusePad nearby", id, row.elementType.rawValue, row.frame) }
                        }
                    }
                }
            }
        }
        guard header.waitForExistence(timeout: 6) else { return false }
        var previous: Landmarks?
        var blocked: (sheet: Sheet, frame: CGRect)?
        var stalls = 0
        for attempt in 0...12 {
            var page = sheet(below: header, expecting: headerTitle)
            if page == nil {
                // A navigation or accessibility update can invalidate a
                // snapshot. Sample once more before any further gesture.
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                page = sheet(below: header, expecting: headerTitle)
            }
            guard let current = page else {
                trace.append("Expected active sheet not available at step \(attempt)")
                return false
            }
            let visible = current.visible
            let exists = item.exists
            let frame = exists ? item.frame : .zero
            let inside = !frame.isEmpty && visible.contains(frame)
            let ready = inside && (!enabled || item.isHittable)
            trace.append("Step \(attempt) viewport \(visible) exists \(exists) target \(frame) inside \(inside) ready \(ready)")
            // Scrolling a fully visible row cannot resolve an obstruction.
            // Recheck in place once. A moving row or sheet gets evaluated
            // afresh, still within the original step limit.
            if inside && !ready {
                if let blocked, blocked.frame == frame, blocked.sheet.sameViewport(as: current) {
                    trace.append("Fully visible target remained unreachable")
                    break
                }
                blocked = (current, frame)
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                continue
            }
            blocked = nil
            if ready {
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                if let settled = sheet(below: header, expecting: headerTitle),
                   settled.sameViewport(as: current), settled.visible.contains(frame),
                   item.exists, item.frame == frame, !enabled || item.isHittable {
                    if settings { print("MusePad reached updates row after", attempt, "steps", frame) }
                    found = true
                    return true
                }
                previous = nil
                trace.append("Geometry or reachability changed during confirmation")
                continue
            }
            // Only a possible scroll needs the Settings form's row geometry.
            let locations: Landmarks? = settings ? Landmarks(current) : nil
            if let locations {
                if locations.measured && previous == locations { stalls += 1 } else { stalls = 0 }
                previous = locations
                trace.append("Settings rows \(locations.rows) cells \(locations.cells) unchanged \(stalls)")
            }
            guard attempt < 12, stalls < 2 else { break }
            var following = locations?.rows["settings.reminders"] ?? .zero
            if following.isEmpty, let successor, successor.exists { following = successor.frame }
            let passed = !following.isEmpty && visible.intersects(following) &&
                (frame.isEmpty || frame.minY >= following.minY)
            let above = passed || (!frame.isEmpty && frame.minY < visible.minY)
            let gap = above ? visible.minY - frame.minY : frame.maxY - visible.maxY
            // Travel most of the viewport on the long form, with overlap
            // between successive views. Slow down near the System section.
            let approaching = locations?.rows["settings.passcode"] != nil
            let step = visible.height * (settings && !approaching ? 0.67 : 0.45)
            let distance = passed ? step / 2 : (frame.isEmpty ? step : min(step, max(64, gap + 36)))
            // Stay in the grouped form's side margin, away from menus,
            // switches, navigation buttons and the secure text field.
            // Switch sides if a gesture failed to move the measured rows.
            let edge = min(12, visible.width * 0.022)
            let right = locations?.measured == true ? stalls == 0 : attempt.isMultiple(of: 2)
            let x = (right ? visible.maxX - edge : visible.minX + edge) - current.window.minX
            let y = visible.midY - current.window.minY
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let upper = origin.withOffset(CGVector(dx: x, dy: y - distance / 2))
            let lower = origin.withOffset(CGVector(dx: x, dy: y + distance / 2))
            let (start, end) = above ? (upper, lower) : (lower, upper)
            trace.append("Successor \(following) drag center (\(x), \(y)) dy \(above ? distance : -distance)")
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.2)
        }
        return false
    }

    private var languages: [Labels] {
        [
            Labels(tag: "en", region: "en_US", settings: "Settings", cancel: "Cancel", done: "Done",
                   pair: "Pair Muse", terms: "Review SDK terms", tokenLink: "Get your personal SDK token",
                   prompt: "Paste or type your personal SDK token", save: "Save token",
                   shortcuts: "Voice shortcuts", browser: "Shared browser", review: "Clear website data",
                   question: "Clear saved website data?", erase: "Clear and sign out",
                   versions: "Versions and updates", check: "Check for updates", open: "Open MusePad releases in browser"),
            Labels(tag: "ja", region: "ja_JP", settings: "設定", cancel: "キャンセル", done: "完了",
                   pair: "Museと接続", terms: "SDK利用規約を確認", tokenLink: "自分のSDKトークンを取得",
                   prompt: "個人用SDKトークンを入力またはペースト", save: "トークンを保存",
                   shortcuts: "音声ショートカット", browser: "共有ブラウザ", review: "サイトデータを消去",
                   question: "保存したサイトデータを消去しますか？", erase: "消去してログアウト",
                   versions: "バージョンと更新", check: "アップデートを確認", open: "ブラウザでMusePadの公開版を見る"),
            Labels(tag: "zh-Hans", region: "zh_CN", settings: "设置", cancel: "取消", done: "完成",
                   pair: "配对 Muse", terms: "查看 SDK 条款", tokenLink: "获取个人 SDK 令牌",
                   prompt: "粘贴或输入个人 SDK 令牌", save: "保存令牌",
                   shortcuts: "语音快捷操作", browser: "共享浏览器", review: "清除网站数据",
                   question: "要清除保存的网站数据吗？", erase: "清除并退出登录",
                   versions: "版本和更新", check: "检查更新", open: "在浏览器中查看 MusePad 公开版本"),
            Labels(tag: "zh-Hant", region: "zh_TW", settings: "設定", cancel: "取消", done: "完成",
                   pair: "配對 Muse", terms: "檢視 SDK 條款", tokenLink: "取得個人 SDK 權杖",
                   prompt: "貼上或輸入個人 SDK 權杖", save: "儲存權杖",
                   shortcuts: "語音快捷操作", browser: "共享瀏覽器", review: "清除網站資料",
                   question: "要清除已儲存的網站資料嗎？", erase: "清除並登出",
                   versions: "版本與更新", check: "檢查更新", open: "在瀏覽器中查看 MusePad 公開版本")
        ]
    }

    func runLanguages(at size: UIContentSizeCategory, journey: (Labels) -> Void) {
        for labels in languages {
            if XCUIDevice.shared.orientation != .portrait { XCUIDevice.shared.orientation = .portrait }
            app.launchArguments = [
                "-AppleLanguages", "(\(labels.tag))", "-AppleLocale", labels.region,
                "-UIPreferredContentSizeCategoryName", size.rawValue
            ]
            app.launch()
            defer { app.terminate() }
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), labels.tag)
            XCTAssertEqual(XCUIDevice.shared.orientation, .portrait, labels.tag)
            journey(labels)
        }
        if !failures.isEmpty { XCTFail(failures.joined(separator: "\n")) }
    }

    func checkLinks(_ labels: Labels, header: String, navigation: XCUIElement? = nil) {
        let terms = app.links.matching(NSPredicate(format: "label == %@", labels.terms))
        let tokenLink = app.links.matching(NSPredicate(format: "label == %@", labels.tokenLink))
        let bar = navigation ?? app.buttons["sheet.close"]
        for (links, name, title, next) in [
            (terms, "setup.sdkTerms", labels.terms, tokenLink.firstMatch),
            (tokenLink, "setup.getToken", labels.tokenLink, app.staticTexts["setup.tokenPrompt"])
        ] {
            let context = labels.tag + " " + name
            let link = links.firstMatch
            if !link.exists { describeLink(name, title: title) }
            guard reveal(link, name, headerTitle: header, before: next, navigation: navigation),
                  let active = sheet(below: bar, expecting: header), let exposed = try? link.snapshot() else {
                describeLink(name, title: title)
                verifyInspection(false, context, "expected an individually tappable link")
                continue
            }
            let label = NSPredicate(format: "label == %@", title)
            verifyInspection(links.count == 1 && active.form.links.matching(label).count == 1,
                             context, "one named link in the active form")
            verifyInspection(exposed.elementType == .link && exposed.label == title,
                             context, "link role and exact spoken name")
            verifyInspection(exposed.isEnabled && link.isHittable && active.visible.contains(exposed.frame),
                             context, "enabled, visible and hittable")
            verifyInspection(exposed.frame.width >= 44 && exposed.frame.height >= 44, context, "44 point target")

            // A Link can match both typed queries. Count each node just
            // once with an untyped query, including a second action with a
            // matching name OR a reused ID. Never merge nodes by geometry.
            let sameNameOrID = NSPredicate(format: "label == %@ OR identifier == %@", title, name)
            let matches = app.descendants(matching: .any).matching(sameNameOrID).allElementsBoundByIndex
            let nodes = matches.compactMap { try? $0.snapshot() }
            let actions = nodes.filter { $0.elementType == .link || $0.elementType == .button }
            let buttons = active.form.buttons.matching(label).allElementsBoundByIndex
            let named = app.links.matching(identifier: name)
            let identified = exposed.identifier == name
            let correctID = identified || exposed.identifier.isEmpty || exposed.identifier == title
            print("MusePad SDK control", context, "role", exposed.elementType.rawValue,
                  "identified", identified, "frame", exposed.frame, "button matches", buttons.count,
                  "node roles", nodes.map { $0.elementType.rawValue }, "actions", actions.count)
            if actions.count != 1 {
                for node in actions {
                    print("MusePad SDK action", context, "role", node.elementType.rawValue,
                          "expected ID", node.identifier == name, "expected name", node.label == title,
                          "enabled", node.isEnabled, "frame", node.frame)
                }
            }
            verifyInspection(matches.count == nodes.count && actions.count == 1 &&
                             actions.first?.identifier == exposed.identifier && actions.first?.label == title &&
                             actions.first?.frame == exposed.frame && actions.first?.isEnabled == true,
                             context, "one independent control across button and link queries")
            verifyInspection(correctID && named.count == (identified ? 1 : 0),
                             context, "no swapped or duplicated link identifiers")
            if let button = buttons.first {
                let alias = try? button.snapshot()
                let hit = button.isHittable
                print("MusePad SDK button match", context, "role", alias?.elementType.rawValue ?? 0,
                      "same ID", alias?.identifier == exposed.identifier, "same frame", alias?.frame == exposed.frame,
                      "expected name", alias?.label == title, "enabled", alias?.isEnabled == true, "hit", hit)
                verifyInspection(buttons.count == 1 && alias?.identifier == exposed.identifier &&
                                 alias?.label == title && alias?.frame == exposed.frame &&
                                 alias?.isEnabled == true && hit,
                                 context, "button match refers to the same enabled link")
            }
        }
        // Both controls share a row. Reject additional unnamed links and
        // compare the two target rectangles in the same settled viewport.
        guard let active = sheet(below: bar, expecting: header),
              terms.firstMatch.exists, tokenLink.firstMatch.exists,
              let first = try? terms.firstMatch.snapshot(), let second = try? tokenLink.firstMatch.snapshot() else {
            verifyInspection(false, labels.tag, "both SDK links must be present together")
            return
        }
        verifyInspection(active.form.links.count == 2 && first.label != second.label,
                         labels.tag, "exactly two distinct SDK links")
        verifyInspection(!first.frame.isEmpty && !second.frame.isEmpty && !first.frame.intersects(second.frame),
                         labels.tag, "separate SDK link targets")
    }

    private func describeLink(_ name: String, title: String) {
        guard app.state == .runningForeground else { return }
        let item = app.descendants(matching: .any).matching(identifier: name).firstMatch
        let label = NSPredicate(format: "label == %@", title)
        print("MusePad SDK control", name, "links with expected label", app.links.matching(label).count,
              "buttons with expected label", app.buttons.matching(label).count, "identified", item.exists)
        if item.exists, let row = try? item.snapshot() {
            print("MusePad SDK role", name, row.elementType.rawValue, "expected name", row.label == title,
                  "enabled", row.isEnabled, "hit", item.isHittable, "frame", row.frame)
        }
    }

    fileprivate func checkRoute(_ labels: Labels) {
        let settings = app.buttons["room.settings"]
        let pair = app.buttons["room.pair"]
        let tour = app.buttons["room.tour"]
        let close = app.buttons["sheet.close"]
        let opening = UnpairedRoomOpening(app, orientation: .portrait)
        guard opening.check("language " + labels.tag, ready: {
            reachable(pair, within: 15)
        }) else {
            XCTFail("Expected a tappable pairing invitation in " + labels.tag)
            return
        }
        XCTAssertTrue(reachable(tour), labels.tag)
        XCTAssertTrue(reachable(settings), labels.tag)
        XCTAssertFalse(pair.frame.intersects(tour.frame), labels.tag)
        XCTAssertEqual(settings.label, labels.settings, labels.tag)

        pair.tap()
        XCTAssertTrue(reachable(close), labels.tag)
        XCTAssertEqual(close.label, labels.cancel, labels.tag)
        checkLinks(labels, header: labels.cancel)
        let prompt = app.staticTexts["setup.tokenPrompt"]
        let token = app.secureTextFields["setup.token"]
        let save = app.buttons["setup.save"]
        let next = app.buttons["setup.continue"]
        XCTAssertTrue(reveal(prompt, "setup.tokenPrompt", headerTitle: labels.cancel, before: token), labels.tag)
        XCTAssertEqual(prompt.label, labels.prompt, labels.tag)
        XCTAssertTrue(reveal(token, "setup.token", headerTitle: labels.cancel, before: save), labels.tag)
        XCTAssertEqual(token.label, labels.prompt, labels.tag)
        XCTAssertTrue(reveal(save, "setup.save", headerTitle: labels.cancel, enabled: false, before: next), labels.tag)
        XCTAssertEqual(save.label, labels.save, labels.tag)
        XCTAssertFalse(save.isEnabled, labels.tag)
        XCTAssertTrue(reveal(next, "setup.continue", headerTitle: labels.cancel, enabled: false,
                             before: app.buttons["setup.defer"]), labels.tag)
        XCTAssertFalse(next.isEnabled, labels.tag)
        XCTAssertFalse(close.frame.intersects(next.frame), labels.tag)
        close.tap()

        // Both sheets reuse sheet.close. Require dismissal of the old sheet
        // and a stable, enabled room control before opening the next one.
        guard stableTapTarget("room.settings", within: 8, observe: {
            guard !close.exists, settings.exists, let row = try? settings.snapshot(),
                  row.isEnabled, row.label == labels.settings, settings.isHittable else { return nil }
            return row.frame
        }) else {
            XCTFail("Did not return from pairing to the room in " + labels.tag)
            return
        }
        XCTAssertTrue(reachable(settings), labels.tag)
        settings.tap()
        XCTAssertTrue(reachable(close), labels.tag)
        XCTAssertEqual(close.label, labels.done, labels.tag)
        // Confirm the unpaired Settings form at its beginning, not just
        // a button in the shared navigation bar left over from pairing.
        let first = app.descendants(matching: .any).matching(identifier: "settings.pair").firstMatch
        guard stableTapTarget("settings.pair", within: 8, observe: {
            guard let top = self.sheet(below: close, expecting: labels.done),
                  first.exists, let row = try? first.snapshot(), top.visible.intersects(row.frame) else { return nil }
            return row.frame
        }) else {
            XCTFail("Did not reach the start of Settings in " + labels.tag)
            return
        }
        let releases = app.buttons["settings.releases"]
        XCTAssertTrue(reveal(releases, "settings.releases", headerTitle: labels.done,
                             before: app.buttons["settings.reminders"]), labels.tag)
        XCTAssertTrue(reachable(releases), labels.tag)
        XCTAssertEqual(releases.label, labels.versions, labels.tag)
        // A visible cell can still be moving after a drag. Check the entire
        // row twice below the toolbar before one physical tap in its center.
        guard stableTapTarget("settings.releases", observe: {
            guard self.app.buttons.matching(identifier: "settings.releases").count == 1,
                  let visible = self.sheet(below: close, expecting: labels.done)?.visible,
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
            XCTFail("Opening updates must expose a Settings return button in " + labels.tag)
            return
        }
        XCTAssertEqual(back.label, labels.settings, labels.tag)
        let check = app.buttons["releases.check"]
        XCTAssertTrue(reveal(check, "releases.check", headerTitle: labels.settings,
                             before: app.buttons["releases.open"], navigation: back), labels.tag)
        XCTAssertTrue(reachable(check), labels.tag)
        XCTAssertEqual(check.label, labels.check, labels.tag)
        XCTAssertFalse(check.frame.intersects(back.frame), labels.tag)
        let open = app.buttons["releases.open"]
        XCTAssertTrue(reveal(open, "releases.open", headerTitle: labels.settings, navigation: back), labels.tag)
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
