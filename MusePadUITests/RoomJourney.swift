import XCTest
import UIKit

/// Query latency on a loaded simulator can exceed an entire short polling
/// interval. Always make two observations, and give a late first valid frame
/// one confirming sample. Never repeat a tap to obtain the desired outcome.
@MainActor
func stableTapTarget(_ name: String, within seconds: Int = 15, observe: () -> CGRect?) -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
    var previous: CGRect?
    var observations = 0
    var finalConfirmation = false
    repeat {
        observations += 1
        let current = observe()
        if let current, !current.isEmpty, previous == current { return true }
        previous = current
        if observations >= 2 && ContinuousClock.now >= deadline {
            guard current != nil, !finalConfirmation else { break }
            finalConfirmation = true
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    } while true
    print("MusePad unstable control", name, "observations", observations)
    return false
}

/// Scoped to the untouched opening of a single launch. Only a sustained
/// loss of hit testing on independent controls qualifies for one round trip.
/// No inference about the cause, and no tap, dismissal or relaunch here.
@MainActor
final class UnpairedRoomOpening {
    private let app: XCUIApplication
    private let orientation: UIDeviceOrientation
    private var rotated = false

    init(_ app: XCUIApplication, orientation: UIDeviceOrientation) {
        self.app = app
        self.orientation = orientation
    }

    private static func matches(_ size: CGSize, _ direction: UIDeviceOrientation) -> Bool {
        size.width > 0 && size.height > 0 &&
            ((direction.isPortrait && size.height > size.width) ||
             (direction.isLandscape && size.width > size.height))
    }

    static func waitForWindow(_ app: XCUIApplication, orientation: UIDeviceOrientation,
                              seconds: TimeInterval) -> Bool {
        let window = app.windows.firstMatch
        let end = ContinuousClock.now.advanced(by: .seconds(seconds))
        var previous = CGRect.zero, stable = 0, observations = 0
        var lastObservation: Int?
        repeat {
            observations += 1
            let oriented = app.state == .runningForeground && XCUIDevice.shared.orientation == orientation
            let frame = oriented && window.exists ? window.frame : CGRect.zero
            if matches(frame.size, orientation) {
                stable = frame == previous ? stable + 1 : 1
                if stable == 4 { return true }
                previous = frame
            } else {
                previous = .zero
                stable = 0
            }
            // Even a slow simulator must give four consecutive matching
            // frames. Allow a late candidate only its remaining confirmations.
            if observations >= 4 && ContinuousClock.now >= end {
                let limit = lastObservation ?? (observations + 4 - stable)
                guard stable > 0, observations < limit else { return false }
                lastObservation = limit
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while true
    }

    private struct Control: Equatable {
        let frame: CGRect
        let hittable: Bool
    }

    private struct Sample: Equatable {
        let window: CGRect
        let pair, tour, center, settings: Control

        var blocked: Bool { !pair.hittable && !tour.hittable && !center.hittable }
        var restored: Bool { pair.hittable && tour.hittable && center.hittable && settings.hittable }
    }

    private func clearSurface() -> Bool {
        let excluded = ["sheet.close", "chat.close", "widgets.close", "widgets.memo", "memo.edit",
                        "memo.input", "memo.save", "rest.wake", "shortcut.dismiss", "room.notice.dismiss",
                        "room.phoneNotice.dismiss", "decision.end", "setup.token"]
        let blocked = NSPredicate(format: "identifier IN %@", excluded as NSArray)
        let overlays = app.descendants(matching: .any).matching(blocked)
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        return app.state == .runningForeground && !overlays.firstMatch.exists &&
            !app.alerts.firstMatch.exists && !app.sheets.firstMatch.exists && !app.popovers.firstMatch.exists &&
            !app.navigationBars.firstMatch.exists && !app.keyboards.firstMatch.exists && !app.menus.firstMatch.exists &&
            !system.alerts.firstMatch.exists && !system.sheets.firstMatch.exists && !system.keyboards.firstMatch.exists
    }

    private func sample(_ stage: String) -> Sample? {
        guard app.state == .runningForeground, XCUIDevice.shared.orientation == orientation,
              let bounds = (try? app.windows.firstMatch.snapshot())?.frame,
              Self.matches(bounds.size, orientation), Self.matches(app.frame.size, orientation) else {
            print("MusePad opening", stage, "foreground or orientation unavailable")
            return nil
        }
        func control(_ name: String, selected: Bool = false) -> Control? {
            let buttons = app.buttons.matching(identifier: name)
            let count = buttons.count
            guard count == 1, let state = try? buttons.firstMatch.snapshot(),
                  state.isEnabled, !selected || state.isSelected,
                  !state.frame.isEmpty, bounds.contains(state.frame) else {
                print("MusePad opening", stage, "ineligible control", name, "count", count)
                return nil
            }
            return Control(frame: state.frame, hittable: buttons.firstMatch.isHittable)
        }
        guard let pair = control("room.pair"), let tour = control("room.tour"),
              let center = control("position.0", selected: true), let settings = control("room.settings"),
              !pair.frame.intersects(tour.frame), pair.frame.intersection(center.frame).isEmpty,
              tour.frame.intersection(center.frame).isEmpty, clearSurface(),
              XCUIDevice.shared.orientation == orientation,
              (try? app.windows.firstMatch.snapshot())?.frame == bounds else { return nil }
        print("MusePad opening", stage, "window", bounds, "hit pair/tour/center/settings",
              pair.hittable, tour.hittable, center.hittable, settings.hittable)
        return Sample(window: bounds, pair: pair, tour: tour, center: center, settings: settings)
    }

    /// The caller supplies its original, read-only launch checks. Never
    /// accept the window dimensions alone as evidence that a tap will work.
    func check(_ stage: String, ready: () -> Bool) -> Bool {
        if ready() {
            print("MusePad opening", stage, "ready, rotated", rotated)
            return true
        }
        guard !rotated, let first = sample("before"), first.blocked, sample("confirm") == first else {
            print("MusePad opening", stage, "no rotation, ineligible or already used")
            return false
        }
        rotated = true
        let other: UIDeviceOrientation = orientation.isPortrait ? .landscapeLeft : .portrait
        print("MusePad opening", stage, "one orientation round trip", orientation.rawValue, other.rawValue)
        XCUIDevice.shared.orientation = other
        let intermediate = Self.waitForWindow(app, orientation: other, seconds: 10) && clearSurface()
        // Always finish the return leg, even if the first window never
        // settled. Restoring the orientation cannot erase that failure.
        XCUIDevice.shared.orientation = orientation
        let returned = Self.waitForWindow(app, orientation: orientation, seconds: 10)
        guard intermediate else {
            print("MusePad opening", stage, "intermediate window unavailable", "returned", returned)
            return false
        }
        guard returned, ready(),
              let current = sample("returned"), current.restored, sample("recheck") == current else {
            print("MusePad opening", stage, "failed after rotation")
            return false
        }
        print("MusePad opening", stage, "stable and hittable after rotation")
        return true
    }
}

@MainActor
final class RoomJourney: XCTestCase {
    private let app = XCUIApplication()
    private let sampleMemo = "714062853"
    private let emptyMemo = "ここに短いメモを残せます。"
    private var requestedOrientation: UIDeviceOrientation = .portrait

    private func eventually(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        } while Date() < deadline
        return false
    }

    private func orient(_ target: UIDeviceOrientation) {
        requestedOrientation = target
        // Avoid requesting the same rotation again as the app opens.
        if XCUIDevice.shared.orientation != target { XCUIDevice.shared.orientation = target }
    }

    private var foregroundAndOriented: Bool {
        app.state == .runningForeground && XCUIDevice.shared.orientation == requestedOrientation
    }

    private func launch(language: String, restoringMemo: Bool = false) {
        orient(language == "ja" ? .portrait : .landscapeLeft)
        app.launchArguments = ["-AppleLanguages", "(\(language))", "-AppleLocale",
                               language == "ja" ? "ja_JP" : "en_US"]
        app.launch()
        guard app.wait(for: .runningForeground, timeout: 15) else {
            XCTFail("MusePad did not enter the foreground")
            return
        }
        if restoringMemo {
            // The pinned memo can open on its own during the first foreground update.
            XCTAssertTrue(eventually(15) {
                self.app.buttons["room.widgets"].exists || self.app.buttons["widgets.memo"].exists
            }, "Expected the room or its restored widget pane")
        } else {
            XCTAssertTrue(app.buttons["room.pair"].waitForExistence(timeout: 15),
                          "Expected an unpaired test room with no pinned memo")
        }
    }

    private func tap(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[name]
        guard eventually(6, { button.exists && button.isEnabled && button.isHittable }) else {
            describeButton(name)
            XCTFail("Cannot tap " + name, file: file, line: line)
            return
        }
        button.tap()
    }

    /// Log geometry for fixed app controls only. Avoid dumping text, the
    /// accessibility hierarchy, or any fields from the enrollment sheet.
    private func describeButton(_ name: String) {
        let button = app.buttons.matching(identifier: name).firstMatch
        guard button.exists else { print("MusePad button", name, "absent"); return }
        print("MusePad button", name, "frame", button.frame, "enabled", button.isEnabled,
              "hittable", button.isHittable, "selected", button.isSelected)
    }

    /// Compare the app with its window and test fixed points at the top,
    /// center and bottom. Never print a query, snapshot, label or value.
    private func describeOpening(_ stage: String) {
        let state = app.state
        print("MusePad opening", stage, "state", state.rawValue,
              "device", XCUIDevice.shared.orientation.rawValue, "requested", requestedOrientation.rawValue)
        guard state == .runningForeground else { return }
        let window = app.windows.firstMatch
        if window.exists { print("MusePad opening", stage, "app", app.frame, "window", window.frame) }
        for name in ["room.settings", "room.avatar", "room.widgets", "room.pair", "room.tour", "position.0"] {
            let item = app.buttons.matching(identifier: name).firstMatch
            guard item.exists, let info = try? item.snapshot() else {
                print("MusePad opening", stage, name, "unavailable")
                continue
            }
            print("MusePad opening", stage, name, "frame", info.frame,
                  "enabled", info.isEnabled, "hittable", item.isHittable)
        }
    }

    private func describeTour() {
        let window = app.windows.firstMatch
        if window.exists { print("MusePad tour window", window.frame) }
        // Inspect other element types only on failure, never as tap targets.
        for name in ["room.tour", "room.pair", "sheet.close", "position.0", "position.-1",
                     "chat.close", "widgets.close", "widgets.today", "widgets.sample"] {
            let matches = app.descendants(matching: .any).matching(identifier: name).allElementsBoundByIndex
            print("MusePad tour", name, "count", matches.count)
            for (index, element) in matches.enumerated() where element.exists {
                print("MusePad tour", name, index, "type", element.elementType.rawValue,
                      "frame", element.frame, "enabled", element.isEnabled,
                      "hittable", element.isHittable, "selected", element.isSelected)
            }
        }
    }

    private func actionableFrame(_ buttons: XCUIElementQuery, in bounds: CGRect) -> CGRect? {
        guard buttons.count == 1 else { return nil }
        let button = buttons.firstMatch
        // Resolve existence, enabled state and geometry together. Hit testing
        // remains a live query against the unique control before each sample.
        guard let state = try? button.snapshot(), state.isEnabled, button.isHittable else { return nil }
        let frame = state.frame
        return !frame.isEmpty && bounds.contains(frame) ? frame : nil
    }

    private func stableWelcome(portrait: Bool) -> Bool {
        let window = app.windows.firstMatch
        let tour = app.buttons.matching(identifier: "room.tour")
        let pair = app.buttons.matching(identifier: "room.pair")
        let sheet = app.buttons["sheet.close"]
        let close = app.buttons["widgets.close"]
        let chat = app.buttons["chat.close"]
        // The window can settle before the adaptive welcome buttons do.
        // Require consecutive valid observations of the same tap target.
        return stableTapTarget("room.tour") {
            guard self.foregroundAndOriented, let bounds = (try? window.snapshot())?.frame,
                  !sheet.exists, !close.exists, !chat.exists,
                  self.matches(bounds.size, portrait: portrait),
                  let neighbor = self.actionableFrame(pair, in: bounds),
                  let target = self.actionableFrame(tour, in: bounds),
                  !target.intersects(neighbor) else { return nil }
            return target
        }
    }

    private func enterSample(portrait: Bool, initialLaunch: Bool) -> Bool {
        // Both sides of the screenshot share one allowance. It expires
        // before the first tap and is never used in the memo relaunches.
        let opening = UnpairedRoomOpening(app, orientation: requestedOrientation)
        if initialLaunch { describeOpening("before capture") }
        guard opening.check("before room capture", ready: { stableWelcome(portrait: portrait) }) else {
            describeTour()
            XCTFail("Expected a stable, tappable welcome before capturing the room")
            return false
        }
        capture("room", portrait: portrait)
        if initialLaunch { describeOpening("after capture") }
        guard opening.check("after room capture", ready: { stableWelcome(portrait: portrait) }) else {
            describeTour()
            XCTFail("Expected one stable, tappable room.tour clear of room.pair")
            return false
        }
        let window = app.windows.firstMatch
        let tour = app.buttons.matching(identifier: "room.tour")
        let pair = app.buttons.matching(identifier: "room.pair")
        let sheet = app.buttons["sheet.close"]
        let close = app.buttons["widgets.close"]
        let today = app.buttons["widgets.today"]
        let sample = app.buttons.matching(identifier: "widgets.sample")
        tour.firstMatch.tap()

        guard eventually(4, {
            window.exists && close.exists && close.isHittable && !sheet.exists &&
                !tour.firstMatch.exists && !pair.firstMatch.exists && today.exists && today.isSelected &&
                self.actionableFrame(sample, in: window.frame) != nil
        }) else {
            describeTour()
            XCTFail("One tour tap must open Today with one tappable widgets.sample")
            return false
        }
        capture("widgets", portrait: portrait)
        guard eventually(6, {
            window.exists && self.actionableFrame(sample, in: window.frame) != nil
        }) else {
            describeTour()
            XCTFail("Expected one tappable widgets.sample after capture")
            return false
        }
        sample.firstMatch.tap()
        return true
    }

    private func swipeToWidgets() {
        let target = app.buttons["room.widgets"]
        let close = app.buttons["widgets.close"]
        guard eventually(6, {
            target.exists && target.isHittable && !self.app.buttons["chat.close"].exists &&
                !close.exists && !self.app.buttons["sheet.close"].exists
        }) else {
            describeButton("room.widgets")
            XCTFail("The chat did not close to the center position")
            return
        }

        // Start away from the screen edge and drag beyond the starting
        // button, so the same gesture cannot also activate the character.
        let window = app.windows.firstMatch
        let start = target.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: 0.50))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.50))
        start.press(forDuration: 0.05, thenDragTo: end)
        guard eventually(6, {
            close.exists && close.isHittable && !target.exists && !self.app.buttons["room.pair"].exists
        }) else {
            print("MusePad window after swipe", window.frame)
            for name in ["room.widgets", "sheet.close", "widgets.close", "widgets.timer", "position.-1"] {
                describeButton(name)
            }
            XCTFail("One rightward swipe must open the widget pane")
            return
        }
    }

    private func chooseWidget(_ name: String, expecting control: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        let window = app.windows.firstMatch
        let buttons = app.buttons.matching(identifier: name)
        let button = buttons.firstMatch
        let destination = app.buttons[control]
        let close = app.buttons["widgets.close"]
        guard eventually(6, {
            guard close.exists, close.isHittable, button.exists, button.isEnabled else { return false }
            let frame = button.frame
            return !frame.isEmpty && window.frame.contains(frame) && !self.app.buttons["sheet.close"].exists
        }) else {
            print("MusePad widget window", window.frame)
            describeButton(name)
            describeButton("widgets.close")
            XCTFail("Expected a visible and enabled " + name, file: file, line: line)
            return
        }
        describeButton(name)
        let alreadyShown = button.isSelected || destination.exists
        if alreadyShown || button.isHittable {
            if alreadyShown {
                // A restored memo can already be open. An unchanged card
                // cannot prove that an otherwise unhittable tap landed.
                guard stableTapTarget(name, within: 6, observe: {
                    guard close.exists, close.isHittable, !self.app.buttons["sheet.close"].exists,
                          button.exists, button.isSelected, destination.exists, destination.isEnabled
                    else { return nil }
                    return self.actionableFrame(buttons, in: window.frame)
                }) else {
                    describeButton(name)
                    XCTFail("Expected a tappable selected " + name, file: file, line: line)
                    return
                }
                print("MusePad widget", name, "already selected, checking access only")
            }
            button.tap()
        } else {
            // A coordinate tap needs an observable change from an unselected
            // shortcut and an absent destination to the requested card.
            let frame = button.frame
            let origin = window.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: frame.midX - window.frame.minX,
                                       dy: frame.midY - window.frame.minY)).tap()
        }
        guard eventually(6, {
            destination.exists && destination.isEnabled && close.exists && button.exists && button.isSelected
        }) else {
            describeButton(name)
            describeButton(control)
            XCTFail(name + " did not reveal " + control, file: file, line: line)
            return
        }
    }

    /// SwiftUI creates Form rows lazily. Scroll in the sheet, keeping the
    /// gesture above the keyboard and away from the room's own pan controls.
    private func reveal(_ row: XCUIElement, forTap: Bool = false, fullTarget: Bool = false) -> Bool {
        let close = app.buttons["sheet.close"]
        guard close.waitForExistence(timeout: 5) else { return false }
        let containers = [app.collectionViews.firstMatch, app.tables.firstMatch, app.scrollViews.firstMatch]
        for attempt in 0...4 {
            let form = containers.first(where: { $0.exists }) ?? app
            var visible = form.frame.intersection(app.frame)
            if fullTarget {
                let top = max(visible.minY, close.frame.maxY + 1)
                visible = CGRect(x: visible.minX, y: top, width: visible.width, height: max(0, visible.maxY - top))
            }
            let keyboard = app.keyboards.firstMatch
            if keyboard.exists, keyboard.frame.intersects(visible) {
                visible.size.height = max(0, keyboard.frame.minY - visible.minY)
            }
            if eventually(0.8, {
                guard row.exists else { return false }
                let bounds = row.frame
                if fullTarget && (bounds.isEmpty || !visible.contains(bounds)) { return false }
                if forTap { return row.isEnabled && row.isHittable }
                return !bounds.isEmpty && visible.contains(CGPoint(x: bounds.midX, y: bounds.midY))
            }) { return true }
            guard attempt < 4, visible.height > 64, visible.width > 0 else { break }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = visible.midX - app.frame.minX
            let y = visible.minY - app.frame.minY
            let start = origin.withOffset(CGVector(dx: x, dy: y + visible.height * 0.77))
            let end = origin.withOffset(CGVector(dx: x, dy: y + visible.height * 0.28))
            if fullTarget && row.exists && !row.frame.isEmpty && row.frame.minY < visible.minY {
                end.press(forDuration: 0.05, thenDragTo: start)
            } else {
                start.press(forDuration: 0.05, thenDragTo: end)
            }
        }
        return false
    }

    /// Correction changes both the keyboard and the Form's visible height.
    /// Sample the actual controls twice, then tap only the center of the
    /// stable button. Never log or snapshot the token's contents.
    private func tapFormControl(_ name: String, clearOf other: [XCUIElement], diagnose: () -> Void) -> Bool {
        let target = app.buttons.matching(identifier: name)
        let close = app.buttons["sheet.close"]
        let keyboard = app.keyboards.firstMatch
        let forms = [app.collectionViews.firstMatch, app.tables.firstMatch, app.scrollViews.firstMatch]
        var adjustedForKeyboard = false
        guard stableTapTarget(name, observe: {
            guard close.exists, let form = forms.first(where: { $0.exists && !$0.frame.isEmpty }) else { return nil }
            let visible = form.frame.intersection(self.app.frame)
            let button = target.firstMatch
            if !adjustedForKeyboard, button.exists {
                let frame = button.frame
                if !frame.isEmpty, !visible.contains(frame) || frame.minY <= close.frame.maxY ||
                    (keyboard.exists && keyboard.frame.intersects(frame)) {
                    // The keyboard may have finished opening after reveal.
                    // Scroll only. Still require two fresh observations.
                    adjustedForKeyboard = true
                    _ = self.reveal(button, forTap: true, fullTarget: true)
                    return nil
                }
            }
            guard let frame = self.actionableFrame(target, in: visible),
                  frame.width >= 44, frame.height >= 44, frame.minY > close.frame.maxY,
                  !keyboard.exists || !keyboard.frame.intersects(frame),
                  !other.contains(where: { $0.exists && $0.frame.intersects(frame) }) else { return nil }
            return frame
        }) else {
            diagnose()
            XCTFail("Expected one unobstructed and stable " + name + " above the keyboard")
            return false
        }
        target.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        return true
    }

    private func describeTokenControls() {
        for name in ["setup.cancelEdit", "setup.save", "setup.correct", "setup.continue", "sheet.close"] {
            describeButton(name)
        }
        let count = app.staticTexts["setup.tokenCount"]
        let keyboard = app.keyboards.firstMatch
        print("MusePad token controls", "validation visible", app.staticTexts["setup.error"].exists,
              "prefix count", count.exists && count.label == "5 / 48", "keyboard", keyboard.exists)
        if keyboard.exists { print("MusePad keyboard frame", keyboard.frame) }
    }

    private func checkInvalidToken() {
        tap("room.avatar")
        let secure = app.secureTextFields["setup.token"]
        let prompt = app.staticTexts["setup.tokenPrompt"]
        let hint = app.staticTexts["setup.tokenHint"]
        let count = app.staticTexts["setup.tokenCount"]
        let save = app.buttons["setup.save"]
        XCTAssertTrue(eventually(5) {
            let forms = [self.app.collectionViews.firstMatch, self.app.tables.firstMatch, self.app.scrollViews.firstMatch]
            guard let form = forms.first(where: { $0.exists && !$0.frame.isEmpty }) else { return false }
            let bounds = self.app.frame.intersection(form.frame)
            return [prompt, hint, secure, count, save].allSatisfy {
                $0.exists && !$0.frame.isEmpty && bounds.contains($0.frame)
            }
        }, "The Japanese portrait sheet must show the entire token entry and Save before any scroll")
        XCTAssertEqual(prompt.label, "個人用SDKトークンを入力またはペースト")
        XCTAssertEqual(secure.label, prompt.label)
        XCTAssertTrue(hint.label.contains("先頭の5文字は入力済みです"))
        XCTAssertTrue(hint.label.contains("残りの43文字"))
        XCTAssertTrue(hint.label.contains("48文字すべて"))
        XCTAssertFalse(save.isEnabled)
        XCTAssertFalse(count.frame.intersects(save.frame))
        XCTAssertEqual(count.label, "5 / 48")
        XCTAssertTrue(reveal(secure, forTap: true, fullTarget: true), "Find the secure token entry")
        secure.tap()
        let delete = XCUIKeyboardKey.delete.rawValue
        secure.typeText(delete + delete + "bad")
        XCTAssertTrue(reveal(save, forTap: true, fullTarget: true), "Reach Save token")
        XCTAssertTrue(eventually(3) { count.exists && count.label == "8 / 48" },
                      "Backspace must leave the fixed prefix intact and typing must count it once")
        let cancel = app.buttons["setup.cancelEdit"]
        guard tapFormControl("setup.save", clearOf: [count, cancel, secure], diagnose: describeTokenControls) else { return }

        // A validation failure must reveal itself. Do not scroll on behalf
        // of the owner until we have observed the post-submit layout.
        let alert = app.staticTexts["setup.error"]
        func validationVisible() -> Bool {
            guard alert.exists, !alert.frame.isEmpty else { return false }
            let bounds = alert.frame
            let keyboard = self.app.keyboards.firstMatch
            return self.app.frame.contains(bounds) &&
                (!keyboard.exists || !keyboard.frame.intersects(bounds)) && alert.isHittable
        }
        guard eventually(5, validationVisible) else {
            for control in ["setup.save", "setup.cancelEdit", "setup.correct", "sheet.close"] { describeButton(control) }
            if alert.exists { print("MusePad validation geometry", alert.frame, alert.isHittable) }
            XCTFail("Show the validation message above the keyboard without manual scrolling")
            return
        }
        let edit = app.buttons["setup.correct"]
        XCTAssertTrue(eventually(3) { edit.exists && edit.isEnabled && edit.isHittable })
        XCTAssertEqual(edit.label, "トークンを訂正")
        XCTAssertFalse(edit.frame.intersects(alert.frame))
        let next = app.buttons["setup.continue"]
        XCTAssertTrue(reveal(next), "Continue must remain present after invalid input")
        XCTAssertFalse(next.isEnabled, "An invalid token must never allow pairing")
        XCTAssertTrue(eventually(3, validationVisible), "Keep the token error visible below the setup actions")
        let message = "mgst_で始まる48文字すべてを確認してください。"
        XCTAssertTrue(alert.label.contains(message) || app.staticTexts[message].exists,
                      "Explain the invalid token format in Japanese")
        XCTAssertTrue(eventually(3) { alert.label.contains(message) },
                      "The error row itself must explain what to correct")
        tap("setup.correct")
        XCTAssertTrue(eventually(5) { !alert.exists && !edit.exists && secure.exists && secure.isHittable },
                      "Correction must return to the protected field without another scroll")
        XCTAssertTrue(reveal(cancel, forTap: true, fullTarget: true))
        XCTAssertEqual(cancel.label, "編集を取り消す")
        guard tapFormControl("setup.cancelEdit", clearOf: [count, save, secure, next], diagnose: describeTokenControls) else { return }
        guard stableTapTarget("setup.save after discard", observe: {
            // Read the save state even if a cancelled row has not yet left
            // the accessibility tree. All four conditions must hold together.
            let noError = !alert.exists && !edit.exists
            let noCancel = !cancel.exists
            let disabled = save.exists && !save.isEnabled
            guard noError, noCancel, disabled else { return nil }
            return save.frame
        }) else {
            describeTokenControls()
            XCTFail("One discard tap must clear the error and remove Cancel with Save disabled")
            return
        }
        XCTAssertTrue(reveal(count, fullTarget: true))
        XCTAssertEqual(count.label, "5 / 48")
        XCTAssertTrue(reveal(next))
        XCTAssertFalse(next.isEnabled)
        tap("sheet.close")
        XCTAssertTrue(eventually(5) { !self.app.buttons["sheet.close"].exists })
    }

    private func describeMemoControls() {
        // Diagnose the transition without including any note in the log.
        for name in ["memo.edit", "memo.clear", "memo.save", "widgets.memo", "widgets.close", "room.pair"] {
            describeButton(name)
        }
        let memo = app.staticTexts["memo.text"]
        let count = app.staticTexts["memo.count"]
        print("MusePad memo", "on card", memo.exists, "empty hint", memo.exists && memo.label == emptyMemo,
              "editing", app.textViews["memo.input"].exists, "zero count", count.exists && count.label == "0 / 200")
    }

    private func checkMemo(_ expected: String, after stage: String,
                           file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let memo = app.staticTexts["memo.text"]
        let edit = app.buttons["memo.edit"]
        guard eventually(8, {
            guard !self.app.buttons["memo.save"].exists, !self.app.buttons["sheet.close"].exists,
                  let state = try? memo.snapshot(), let action = try? edit.snapshot(),
                  action.label == (expected == self.emptyMemo ? "メモを書く" : "編集") else { return false }
            return state.label == expected && !state.frame.isEmpty && self.app.frame.contains(state.frame)
        }) else {
            describeMemoControls()
            XCTFail("The room must display the exact saved memo after " + stage, file: file, line: line)
            return false
        }
        return true
    }

    private func checkEmptyDraft(_ field: XCUIElement, after stage: String,
                                 file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let clear = app.buttons["memo.clear"]
        let count = app.staticTexts["memo.count"]
        // An empty UITextView can expose nil or an empty string. Also check
        // the live SwiftUI draft via its count and the disabled Clear button.
        guard stableTapTarget("empty memo draft", observe: {
            guard field.exists, let text = try? field.snapshot(), text.isEnabled,
                  text.value == nil || (text.value as? String) == "",
                  clear.exists, !clear.isEnabled, count.exists, count.label == "0 / 200" else { return nil }
            return text.frame
        }) else {
            describeMemoControls()
            XCTFail("Expected an empty memo editor after " + stage, file: file, line: line)
            return false
        }
        return true
    }

    private func typeMemoOnce(in field: XCUIElement) -> Bool {
        let inputs = app.textViews.matching(identifier: "memo.input")
        let keyboard = app.keyboards.firstMatch
        let save = app.buttons["memo.save"]
        guard inputs.count == 1, field.isHittable else {
            XCTFail("Expected one editable memo before focusing the keyboard")
            return false
        }
        field.tap()
        // A tap can still be moving the sheet when the input becomes editable.
        // With a hardware keyboard the editor itself is the visible target.
        guard stableTapTarget("memo keyboard", observe: {
            guard self.foregroundAndOriented, inputs.count == 1,
                  let input = try? field.snapshot(), input.isEnabled, !input.frame.isEmpty,
                  input.value == nil || (input.value as? String) == "",
                  let button = try? save.snapshot(), button.isEnabled, !button.frame.isEmpty,
                  !self.app.alerts.firstMatch.exists, field.isHittable else { return nil }
            guard keyboard.exists else { return input.frame }
            guard let keys = try? keyboard.snapshot(), !keys.frame.isEmpty,
                  !keys.frame.intersects(button.frame) else { return nil }
            return keys.frame
        }) else {
            XCTFail("The empty memo editor and keyboard did not settle before typing")
            return false
        }
        // Submit the complete numeric note through the keyboard exactly once.
        field.typeText(sampleMemo)
        return checkWrittenDraft(field, reopened: false)
    }

    private func checkWrittenDraft(_ field: XCUIElement, reopened: Bool) -> Bool {
        let count = app.staticTexts["memo.count"]
        let clear = app.buttons["memo.clear"]
        guard stableTapTarget(reopened ? "reopened memo" : "typed memo", observe: {
            guard let input = try? field.snapshot(), input.isEnabled,
                  (input.value as? String) == self.sampleMemo else { return nil }
            // The keyboard may move this Form row offscreen. On reopening
            // both the counter and Clear must be present before any removal.
            if reopened || count.exists {
                guard let counter = try? count.snapshot(),
                      counter.label == "\(self.sampleMemo.count) / 200" else { return nil }
            }
            if reopened {
                guard self.app.textViews.matching(identifier: "memo.input").count == 1,
                      clear.exists, clear.isEnabled else { return nil }
            }
            return input.frame
        }) else {
            XCTFail(reopened ? "The reopened editor must contain the exact memo written by this test"
                             : "Finish typing the entire test memo before saving")
            return false
        }
        return true
    }

    private func matches(_ size: CGSize, portrait: Bool) -> Bool {
        size.width > 0 && size.height > 0 && (portrait ? size.height > size.width : size.width > size.height)
    }

    private func waitForWindow(portrait: Bool, seconds: TimeInterval) -> Bool {
        requestedOrientation.isPortrait == portrait &&
            UnpairedRoomOpening.waitForWindow(app, orientation: requestedOrientation, seconds: seconds)
    }

    /// UIKit applies the image's own orientation, including mirroring. The
    /// requested device orientation never participates in the raster transform.
    private func uprightPNG(_ shot: XCUIScreenshot) -> Data? {
        let source = shot.image
        let image: UIImage
        if source.imageOrientation == .up,
           let encoded = UIImage(data: shot.pngRepresentation, scale: source.scale),
           encoded.imageOrientation != .up {
            image = encoded
        } else {
            image = source
        }
        guard let original = image.cgImage, image.scale > 0 else { return nil }
        let pixels: CGSize
        switch image.imageOrientation {
        case .left, .leftMirrored, .right, .rightMirrored:
            pixels = CGSize(width: original.height, height: original.width)
        case .up, .upMirrored, .down, .downMirrored:
            pixels = CGSize(width: original.width, height: original.height)
        @unknown default: return nil
        }
        let points = CGSize(width: pixels.width / image.scale, height: pixels.height / image.scale)
        let format = image.imageRendererFormat
        format.scale = image.scale
        let upright = UIGraphicsImageRenderer(size: points, format: format).image { context in
            context.cgContext.interpolationQuality = .none
            context.cgContext.setShouldAntialias(false)
            image.draw(in: CGRect(origin: .zero, size: points), blendMode: .copy, alpha: 1)
        }
        guard upright.imageOrientation == .up, let png = upright.pngData(),
              let decoded = UIImage(data: png, scale: image.scale), decoded.imageOrientation == .up,
              let raster = decoded.cgImage, raster.width == Int(pixels.width),
              raster.height == Int(pixels.height) else { return nil }
        return png
    }

    private func capture(_ label: String, portrait: Bool) {
        guard app.state == .runningForeground else { XCTFail("MusePad must be visible"); return }
        let window = app.windows.firstMatch
        guard waitForWindow(portrait: portrait, seconds: 6) else {
            XCTFail("The actual iPad app window did not rotate to the requested orientation")
            return
        }
        let shot = window.screenshot()
        let frame = window.frame
        guard foregroundAndOriented, matches(frame.size, portrait: portrait),
              let png = uprightPNG(shot), let upright = UIImage(data: png),
              upright.imageOrientation == .up, let raster = upright.cgImage else {
            XCTFail("Could not capture the full upright iPad window")
            return
        }
        let pixels = CGSize(width: raster.width, height: raster.height)
        print("MusePad", label, "window", frame, "source orientation",
              shot.image.imageOrientation.rawValue, "upright pixels", pixels)
        XCTAssertTrue(matches(pixels, portrait: portrait), "The upright PNG does not match the window orientation")
        XCTAssertEqual(pixels.width / frame.width, pixels.height / frame.height, accuracy: 0.005,
                       "The captured pixel aspect ratio differs from the iPad window")
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "MusePad-" + (portrait ? "portrait-" : "landscape-") + label + ".png"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func inspect(portrait: Bool, initialLaunch: Bool = false) {
        XCTAssertTrue(app.buttons["room.settings"].waitForExistence(timeout: 8))
        guard waitForWindow(portrait: portrait, seconds: 7) else {
            describeOpening("window did not settle")
            XCTFail("The active iPad window did not settle in the requested orientation")
            return
        }
        guard enterSample(portrait: portrait, initialLaunch: initialLaunch) else { return }
        tap("sample.choice.0")
        XCTAssertTrue(app.staticTexts["sample.answer"].waitForExistence(timeout: 4))
        capture("sample", portrait: portrait)
        tap("sample.finish")
        tap("room.pair")
        XCTAssertTrue(app.secureTextFields["setup.token"].waitForExistence(timeout: 5))
        capture("setup", portrait: portrait)
        tap("sheet.close")
        tap("room.settings")
        XCTAssertTrue(app.buttons["sheet.close"].waitForExistence(timeout: 5))
        capture("settings", portrait: portrait)
        tap("sheet.close")
    }

    func testOfflineJourney() {
        continueAfterFailure = false
        launch(language: "en")
        inspect(portrait: false, initialLaunch: true)
        app.terminate()
        launch(language: "ja")
        inspect(portrait: true)
        checkInvalidToken()
        tap("room.chat")
        tap("chat.close")
        swipeToWidgets()
        chooseWidget("widgets.timer", expecting: "timer.plus")
        tap("timer.plus")
        tap("timer.start")
        tap("timer.pause")
        tap("timer.resume")
        tap("timer.reset")
        tap("timer.start")
        tap("timer.cancel")
        XCTAssertTrue(app.buttons["timer.start"].waitForExistence(timeout: 5))
        chooseWidget("widgets.memo", expecting: "memo.edit")
        // Never replace pre-existing content, even if it happens to match
        // the synthetic text used by this journey.
        guard checkMemo(emptyMemo, after: "opening a clean test room") else { return }
        tap("memo.edit")
        let field = app.textViews["memo.input"]
        XCTAssertTrue(reveal(field, forTap: true), "Find memo editor")
        guard checkEmptyDraft(field, after: "opening the editor"), typeMemoOnce(in: field) else { return }
        tap("memo.save")
        guard checkMemo(sampleMemo, after: "Save") else { return }
        app.terminate()
        launch(language: "ja", restoringMemo: true)
        if !app.buttons["widgets.memo"].exists { tap("room.widgets") }
        chooseWidget("widgets.memo", expecting: "memo.edit")
        guard checkMemo(sampleMemo, after: "relaunch") else { return }
        tap("memo.edit")
        let reopened = app.textViews["memo.input"]
        XCTAssertTrue(reveal(reopened, forTap: true), "Reopen saved memo")
        let clear = app.buttons["memo.clear"]
        let count = app.staticTexts["memo.count"]
        guard checkWrittenDraft(reopened, reopened: true) else { return }
        XCTAssertTrue(reveal(clear, forTap: true, fullTarget: true), "Reach Clear memo")
        guard tapFormControl("memo.clear", clearOf: [count, reopened, app.buttons["memo.save"]],
                             diagnose: describeMemoControls),
              checkEmptyDraft(reopened, after: "one Clear tap") else { return }
        tap("memo.save")
        guard checkMemo(emptyMemo, after: "saving the cleared draft") else { return }
        tap("widgets.close")
        XCTAssertTrue(app.buttons["room.pair"].waitForExistence(timeout: 4))
        app.terminate()
        launch(language: "ja")
        tap("room.widgets")
        chooseWidget("widgets.memo", expecting: "memo.edit")
        guard checkMemo(emptyMemo, after: "relaunch following Clear") else { return }
        tap("widgets.close")
        XCTAssertTrue(app.buttons["room.pair"].waitForExistence(timeout: 4))
    }
}
