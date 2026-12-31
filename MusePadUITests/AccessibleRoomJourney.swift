#if targetEnvironment(simulator)
import UIKit
import XCTest

/// An empty, unpaired simulator. All changes go through the Japanese UI.
@MainActor final class AccessibleRoomJourney: XCTestCase {
    private let app = XCUIApplication()
    private let empty = "ここに短いメモを残せます。"
    private let note = "58314026"
    private enum Problem: Error { case unexpected(String) }

    func testJapaneseTourReturnsToSelectedWidgetAndProtectsMemoChanges() throws {
        let original = XCUIDevice.shared.orientation
        if original != .portrait { XCUIDevice.shared.orientation = .portrait }
        app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
                               "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityMedium.rawValue]
        let monitor = addUIInterruptionMonitor(withDescription: "Unexpected system dialog during the local tour") { _ in
            XCTFail("The offline tour must not request any permissions")
            return false
        }
        defer {
            removeUIInterruptionMonitor(monitor)
            app.terminate()
            if original.isLandscape { XCUIDevice.shared.orientation = original }
        }
        app.launch()
        guard app.wait(for: .runningForeground, timeout: 15) else { throw Problem.unexpected("Launch") }
        let tour = try button("room.tour", "試してみる")
        guard app.buttons["room.pair"].exists, app.buttons["room.pair"].isHittable, !app.buttons["room.pair"].frame.intersects(tour.frame)
        else { throw Problem.unexpected("Unpaired welcome") }
        try panel(0, touring: false)
        tour.tap()
        try page(1, "今日", "widgets.today")
        try button("widgets.next", "次のウィジェット").tap()
        try page(2, "タイマー", "widgets.timer")
        try button("widgets.sample", "サンプル会話を試す").tap()
        let back = try button("chat.close", "ウィジェットに戻る")
        let finish = try button("sample.finish", "体験を終える")
        try panel(1, touring: true)
        guard back.frame.maxY < finish.frame.minY,
              app.descendants(matching: .any).matching(identifier: "sample.offline").firstMatch.exists
        else { throw Problem.unexpected("Offline chat with a separate upper Back button") }
        try button("sample.choice.0", "海へ行くときの持ち物は？").tap()
        guard app.staticTexts["sample.answer"].waitForExistence(timeout: 8)
        else { throw Problem.unexpected("Sample answer") }
        try button("chat.close", "ウィジェットに戻る").tap()
        try page(2, "タイマー", "widgets.timer")
        guard !app.buttons["sample.finish"].exists, !app.staticTexts["sample.answer"].exists,
              app.buttons["timer.start"].isHittable else { throw Problem.unexpected("Return to timer") }
        try button("widgets.next", "次のウィジェット").tap()
        try memoCard(empty)
        try button("memo.edit", "メモを書く").tap()
        try draft("")
        let input = app.textViews["memo.input"]
        guard input.isHittable else { throw Problem.unexpected("Editable memo") }
        input.tap()
        input.typeText(note)
        try draft(note, typing: true)

        // Only this run's verified write to a previously empty room may be removed.
        var restored = false
        defer {
            if !restored {
                app.terminate()
                app.launch()
                do {
                    try memoCard(note, touring: false)
                    try eraseOwnNote(touring: false)
                } catch { XCTFail("Could not verify and remove the test memo after relaunch") }
            }
        }
        save.tap()
        try memoCard(note)
        try clearOwnDraft()
        try tapOutsideIfExposed()
        cancel.tap()
        try respondToDiscard(keep: true)
        try draft("")
        cancel.tap()
        try respondToDiscard(keep: false)
        try memoCard(note)
        try eraseOwnNote()
        restored = true
        try button("widgets.close", "閉じる").tap()
        _ = try button("room.tour", "試してみる")
        try panel(0, touring: false)
        guard !app.alerts.firstMatch.exists,
              !XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.exists
        else { throw Problem.unexpected("Unexpected alert") }
    }

    private var save: XCUIElement { app.buttons["memo.save"] }
    private var cancel: XCUIElement { app.buttons["sheet.close"] }

    private func button(_ id: String, _ title: String) throws -> XCUIElement {
        let matches = app.buttons.matching(identifier: id)
        let item = matches.firstMatch
        guard stableTapTarget(id, observe: {
            guard matches.count == 1, let state = try? item.snapshot(), state.isEnabled,
                  state.label == title, self.app.frame.contains(state.frame), item.isHittable else { return nil }
            return state.frame
        }) else { throw Problem.unexpected(id) }
        return item
    }

    /// Check the spoken names separately from the identifiers. A second
    /// control with a different identifier can still repeat the same name.
    private func panel(_ selected: Int, touring: Bool) throws {
        var labels = [("position.-1", "左の画面、ウィジェット", selected == -1),
                      ("position.0", "中央の画面、部屋", selected == 0),
                      ("position.1", touring ? "右の画面、サンプル会話" : "右の画面、会話", selected == 1)]
        if selected == 0 {
            labels += [("room.widgets", "ウィジェットを開く", false), ("room.chat", "会話を開く", false)]
        }
        for (id, title, chosen) in labels {
            let matches = app.buttons.matching(NSPredicate(format: "label == %@", title))
            guard matches.count == 1, let state = try? matches.firstMatch.snapshot(),
                  state.identifier == id, state.isEnabled, state.isSelected == chosen,
                  !state.frame.isEmpty, app.frame.contains(state.frame) else { throw Problem.unexpected(id) }
        }
    }

    private func page(_ index: Int, _ title: String, _ selected: String) throws {
        let position = "3枚中\(index)枚目、標準"
        let header = app.descendants(matching: .any).matching(identifier: "widgets.title").firstMatch
        guard stableTapTarget("widgets.title", observe: {
            guard header.exists, let state = try? header.snapshot(),
                  state.label == title, state.value as? String == position else { return nil }
            return state.frame
        }) else { throw Problem.unexpected("Widget \(index) title or position") }
        let announcement = NSPredicate(format: "value == %@ OR label == %@", position, position)
        guard app.descendants(matching: .any).matching(announcement).count == 1,
              app.buttons["widgets.sample"].isHittable else { throw Problem.unexpected("Unique tour position") }
        for id in ["widgets.today", "widgets.timer", "widgets.memo"] {
            guard app.buttons[id].exists, app.buttons[id].isSelected == (id == selected)
            else { throw Problem.unexpected("Widget selection \(id)") }
        }
        try panel(-1, touring: true)
    }

    private func memoCard(_ expected: String, touring: Bool = true) throws {
        let card = app.staticTexts["memo.text"]
        guard stableTapTarget("memo.text", observe: {
            guard !self.save.exists, !self.cancel.exists, card.exists, let state = try? card.snapshot(),
                  state.label == expected, self.app.frame.contains(state.frame) else { return nil }
            return state.frame
        }) else { throw Problem.unexpected("Saved memo on the card") }
        if touring { try page(3, "メモ", "widgets.memo") }
    }

    private func draft(_ expected: String, typing: Bool = false) throws {
        let input = app.textViews["memo.input"]
        let count = app.staticTexts["memo.count"]
        let clear = app.buttons["memo.clear"]
        guard stableTapTarget("memo.input", observe: {
            guard input.exists, let field = try? input.snapshot(), field.isEnabled,
                  field.value as? String == expected || (expected.isEmpty && field.value == nil),
                  !self.app.alerts.firstMatch.exists else { return nil }
            // The keyboard can move the count row out of the lazy form.
            if !typing {
                guard count.exists, count.label == "\(expected.count) / 200",
                      clear.exists, clear.isEnabled == !expected.isEmpty else { return nil }
            }
            return field.frame
        }) else { throw Problem.unexpected("Memo draft or count") }
        let cancel = try button("sheet.close", "キャンセル")
        let save = try button("memo.save", "保存")
        let keyboard = app.keyboards.firstMatch
        guard [cancel.frame, save.frame].allSatisfy({ $0.width >= 44 && $0.height >= 44 }),
              !cancel.frame.intersects(save.frame),
              !keyboard.exists || (!keyboard.frame.intersects(save.frame) && !keyboard.frame.intersects(cancel.frame))
        else { throw Problem.unexpected("Separate memo actions above keyboard") }
    }

    private func clearOwnDraft() throws {
        try button("memo.edit", "編集").tap()
        try draft(note)
        let clear = try button("memo.clear", "消去")
        guard !clear.frame.intersects(app.staticTexts["memo.count"].frame),
              !clear.frame.intersects(app.textViews["memo.input"].frame) else { throw Problem.unexpected("Clear target") }
        clear.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        try draft("")
    }

    private func eraseOwnNote(touring: Bool = true) throws {
        try clearOwnDraft()
        save.tap()
        try memoCard(empty, touring: touring)
    }

    private func tapOutsideIfExposed() throws {
        let bar = app.navigationBars.firstMatch
        guard bar.exists, !app.keyboards.firstMatch.exists else { throw Problem.unexpected("Unfocused editor") }
        let window = app.frame
        let sheet = bar.frame.union(cancel.frame).union(save.frame)
        // A sheet may fill the available width. Only use an actual side
        // margin, well clear of the system edge, the sheet and its buttons.
        let gap = sheet.minX - window.minX
        guard gap >= 64 else {
            print("MusePad memo has no safe side margin for an outside tap", gap)
            return
        }
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: gap / 2, dy: cancel.frame.midY - window.minY)).tap()
        try draft("")
        print("MusePad memo kept its unsaved change after an outside tap")
    }

    private func respondToDiscard(keep: Bool) throws {
        let alert = app.alerts.firstMatch
        let title = "メモの変更を破棄しますか？"
        guard alert.waitForExistence(timeout: 8), alert.label == title || alert.staticTexts[title].exists
        else { throw Problem.unexpected("Discard confirmation") }
        // UIKit may drop custom identifiers when presenting SwiftUI alerts.
        let edit = alert.buttons.matching(NSPredicate(format: "label == %@", "編集を続ける"))
        let discard = alert.buttons.matching(NSPredicate(format: "label == %@", "変更を破棄"))
        guard stableTapTarget("Memo confirmation", observe: {
            guard edit.count == 1, discard.count == 1, edit.firstMatch.isHittable, discard.firstMatch.isHittable,
                  !edit.firstMatch.frame.intersects(discard.firstMatch.frame) else { return nil }
            return (keep ? edit : discard).firstMatch.frame
        }) else { throw Problem.unexpected("Two distinct memo decisions") }
        (keep ? edit : discard).firstMatch.tap()
    }
}
#endif
