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

        // Only arm cleanup after checking the empty card, empty editor and
        // complete draft, then attempting the first save. Its outcome may
        // still be unknown if the next UI observation fails.
        save.tap()
        var restored = false
        defer {
            if !restored {
                do { try restoreEmptyMemo() }
                catch Problem.unexpected(let stage) { XCTFail("Memo cleanup failed at " + stage) }
                catch { XCTFail("Unexpected memo cleanup failure") }
            }
        }
        try memoCard(note)
        try clearOwnDraft()
        try tapOutsideIfExposed()
        cancel.tap()
        try respondToDiscard(keep: true)
        try draft("")
        try requireDismissedQuestion()
        cancel.tap()
        try respondToDiscard(keep: false)
        try memoCard(note)
        try requireDismissedQuestion()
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
        let inputs = app.textViews.matching(identifier: "memo.input")
        guard inputs.count == 1, let field = try? inputs.firstMatch.snapshot(), field.isEnabled,
              field.value as? String == note else { throw Problem.unexpected("Memo identity before Clear") }
        guard !clear.frame.intersects(app.staticTexts["memo.count"].frame),
              !clear.frame.intersects(field.frame) else { throw Problem.unexpected("Clear target") }
        clear.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        try draft("")
    }

    private func eraseOwnNote(touring: Bool = true) throws {
        try clearOwnDraft()
        save.tap()
        try memoCard(empty, touring: touring)
    }

    private enum RecoveryState: Equatable { case welcome, empty, ownMemo }

    // Neither a missing card nor the placeholder text alone proves emptiness.
    // Never print the contents of a card or input that we cannot identify.
    private func recoveryState(allowWelcome: Bool) throws -> RecoveryState {
        let cards = app.staticTexts.matching(identifier: "memo.text")
        let edits = app.buttons.matching(identifier: "memo.edit")
        let memo = app.buttons["widgets.memo"]
        let room = app.buttons["room.widgets"]
        var observed: RecoveryState?
        guard stableTapTarget("memo cleanup", observe: {
            guard !self.save.exists, !self.cancel.exists, !self.app.alerts.firstMatch.exists else { return nil }
            let state: RecoveryState
            let frame: CGRect
            if allowWelcome, room.exists, !memo.exists, self.app.buttons["room.pair"].exists,
               self.app.buttons["room.tour"].exists, room.isHittable {
                state = .welcome
                frame = room.frame
            } else {
                guard !room.exists, memo.exists, memo.isSelected,
                      cards.count == 1, edits.count == 1,
                      let card = try? cards.firstMatch.snapshot(),
                      let edit = try? edits.firstMatch.snapshot(),
                      self.app.frame.contains(card.frame), edit.isEnabled else { return nil }
                if card.label == self.empty && edit.label == "メモを書く" { state = .empty }
                else if card.label == self.note && edit.label == "編集" { state = .ownMemo }
                else { return nil }
                frame = card.frame
            }
            // A transition can reuse a frame for two different states.
            defer { observed = state }
            if let observed, observed != state { return nil }
            return frame
        }), let observed else { throw Problem.unexpected("identifying the room or memo") }
        return observed
    }

    private func restoreEmptyMemo() throws {
        // An assertion about the tour may have failed after a successful
        // clear. Skip the relaunch only when the visible card proves it.
        let edits = app.buttons.matching(identifier: "memo.edit")
        if app.state == .runningForeground, edits.count == 1, edits.firstMatch.label == "メモを書く",
           (try? recoveryState(allowWelcome: false)) == .empty { return }

        app.terminate()
        app.launch()
        guard app.wait(for: .runningForeground, timeout: 15) else { throw Problem.unexpected("cleanup launch") }
        switch try recoveryState(allowWelcome: true) {
        case .empty: return
        case .ownMemo:
            // A pinned memo can open on launch. Confirm this is still the
            // unpaired room before returning to it through the ordinary UI.
            try button("widgets.close", "閉じる").tap()
        case .welcome: break
        }
        let open = try button("room.widgets", "ウィジェットを開く")
        guard app.buttons["room.pair"].exists, app.buttons["room.tour"].exists else {
            throw Problem.unexpected("unpaired room after relaunch")
        }
        open.tap()
        let memo = app.buttons["widgets.memo"]
        guard memo.waitForExistence(timeout: 15) else { throw Problem.unexpected("memo shortcut") }
        if !memo.isSelected { try button("widgets.memo", "メモ").tap() }
        switch try recoveryState(allowWelcome: false) {
        case .welcome: throw Problem.unexpected("opening the memo")
        case .empty: return
        case .ownMemo:
            // Recheck the exact draft in the editor before clearing it.
            try eraseOwnNote(touring: false)
            guard try recoveryState(allowWelcome: false) == .empty else {
                throw Problem.unexpected("confirming the empty card after cleanup")
            }
        }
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
        let title = app.staticTexts.matching(identifier: "memo.discardQuestion")
        guard title.firstMatch.waitForExistence(timeout: 8) else { throw Problem.unexpected("Discard confirmation") }
        let edit = app.buttons.matching(identifier: "memo.keepEditing")
        let discard = app.buttons.matching(identifier: "memo.discard")
        let editName = app.buttons.matching(NSPredicate(format: "label == %@", "編集を続ける"))
        let discardName = app.buttons.matching(NSPredicate(format: "label == %@", "変更を破棄"))
        var otherFrame: CGRect?
        var stage = "controls"
        guard stableTapTarget("Memo confirmation", observe: {
            // Inspect both IDs and both spoken names independently. Never
            // choose a destructive action by position or log a memo value.
            let ids = (edit.count, discard.count)
            let names = (editName.count, discardName.count)
            stage = "button IDs \(ids), spoken names \(names)"
            guard ids == (1, 1), names == (1, 1), title.count == 1,
                  let heading = try? title.firstMatch.snapshot(),
                  let first = try? edit.firstMatch.snapshot(),
                  let second = try? discard.firstMatch.snapshot() else { return nil }
            stage = "title and button labels"
            guard heading.label == "メモの変更を破棄しますか？",
                  first.label == "編集を続ける", second.label == "変更を破棄" else { return nil }
            stage = "actions available without the editor"
            guard first.isEnabled, second.isEnabled, edit.firstMatch.isHittable, discard.firstMatch.isHittable,
                  !self.cancel.exists, !self.save.exists, !self.app.textViews["memo.input"].exists,
                  !self.app.alerts.firstMatch.exists else { return nil }
            stage = "question and action frames"
            let window = self.app.frame
            guard !heading.frame.isEmpty, window.contains(heading.frame),
                  [first.frame, second.frame].allSatisfy({ $0.width >= 44 && $0.height >= 44 && window.contains($0) }),
                  heading.frame.maxY < first.frame.minY, first.frame.maxY < second.frame.minY,
                  !first.frame.intersects(second.frame) else { return nil }
            let other = keep ? second.frame : first.frame
            defer { otherFrame = other }
            if let otherFrame, otherFrame != other { return nil }
            return keep ? first.frame : second.frame
        }) else { throw Problem.unexpected("Two distinct memo decisions, " + stage) }
        (keep ? edit : discard).firstMatch.tap()
    }

    private func requireDismissedQuestion() throws {
        guard !app.staticTexts["memo.discardQuestion"].exists,
              !app.buttons["memo.keepEditing"].exists, !app.buttons["memo.discard"].exists else {
            throw Problem.unexpected("Memo question remained after the choice")
        }
    }
}
#endif
