import XCTest
import UIKit

/// Exercise only unpaired settings. Opening the deletion review is reversible.
@MainActor final class SettingsLanguageJourney: XCTestCase {
    func testFourLanguagesKeepPairingLinksVoiceShortcutsAndSiteCancellationAccessible() {
        continueAfterFailure = false
        let form = LocalizedSettingsForm()
        form.runLanguages(at: .large, journey: form.checkSettings)
    }
}

fileprivate extension LocalizedSettingsForm {
    func checkSettings(_ labels: Labels) {
        print("MusePad settings", labels.tag, "room.settings", "open")
        let open = app.buttons["room.settings"]
        let done = app.buttons["sheet.close"]
        let opening = UnpairedRoomOpening(app, orientation: .portrait)
        guard opening.check("settings " + labels.tag, ready: {
            reachable(app.buttons["room.pair"], within: 15)
        }) else {
            XCTFail("Expected a tappable pairing invitation in " + labels.tag)
            return
        }
        XCTAssertTrue(reachable(open), labels.tag)
        XCTAssertEqual(open.label, labels.settings, labels.tag)
        open.tap()
        XCTAssertTrue(reachable(done), labels.tag)
        XCTAssertEqual(done.label, labels.done, labels.tag)

        visit("settings.pair", title: labels.pair, labels: labels) { back in
            checkLinks(labels, header: labels.settings, navigation: back)
        }
        visit("settings.shortcuts", title: labels.shortcuts, labels: labels) { _ in
            checkShortcutSwitch(labels)
        }
        visit("settings.browser", title: labels.browser, labels: labels) { back in
            checkSiteCancellation(labels, back: back)
        }

        let context = labels.tag + " sheet.close"
        XCTAssertEqual(done.label, labels.done, context)
        done.tap()
        verifyReturn(context, from: done, to: open, title: labels.settings)
    }

    private func checkShortcutSwitch(_ labels: Labels) {
        let context = labels.tag + " settings.shortcuts"
        let name = NSPredicate(format: "label == %@", labels.shortcuts)
        let matches = app.switches.matching(name)
        guard matches.firstMatch.waitForExistence(timeout: 5) else {
            print("MusePad shortcut switch", context, "missing", "switches", app.switches.count)
            verifyInspection(false, context, "missing named master switch")
            return
        }
        // Some Forms expose a named wrapper as well as its actual switch.
        // Require one hierarchy and one disabled control inside it. The
        // stored on/off preference is independent of whether it can change.
        let named = matches.allElementsBoundByIndex
        guard let root = named.first(where: { $0.switches.matching(name).count == named.count - 1 }),
              let outer = try? root.snapshot(), outer.label == labels.shortcuts else {
            print("MusePad shortcut switch", context, "named controls", named.count)
            verifyInspection(false, context, "one named master switch hierarchy")
            return
        }
        let children = root.switches.allElementsBoundByIndex
        let controls = children.isEmpty ? [root] : children.filter { !$0.switches.firstMatch.exists }
        guard controls.count == 1, let item = controls.first, let state = try? item.snapshot() else {
            print("MusePad shortcut switch", context, "named", named.count, "children", children.count)
            verifyInspection(false, context, "one master switch control")
            return
        }
        print("MusePad shortcut switch", context, "named", named.count, "children", children.count,
              "enabled", state.isEnabled, "frame", state.frame)
        verifyInspection(!state.isEnabled && !state.frame.isEmpty, context, "unpaired master switch is disabled")
    }

    private func visit(_ name: String, title: String, labels: Labels, inspect: (XCUIElement) -> Void) {
        let context = labels.tag + " " + name
        print("MusePad settings", context, "open")
        let rows = app.buttons.matching(identifier: name)
        let row = rows.firstMatch
        guard reveal(row, name, headerTitle: labels.done), rows.count == 1,
              row.label == title, row.isEnabled else {
            XCTFail("Expected the settings row " + name + " in " + labels.tag)
            return
        }
        row.tap()
        // A native bar can export its title as its name or as a separate
        // heading. Only inspect the bar, never a matching switch or list row.
        let bars = app.navigationBars
        let bar = bars.firstMatch
        let named = bars.matching(identifier: title).firstMatch
        let headings = bar.staticTexts.matching(NSPredicate(format: "label == %@", title))
        let returns = bar.buttons.matching(NSPredicate(format: "label == %@", labels.settings))
        let back = returns.firstMatch
        var child: XCUIElement?
        func destinationFrame() -> CGRect? {
            guard bars.count == 1, let navigation = try? bar.snapshot(), !navigation.frame.isEmpty,
                  returns.count == 1, let control = try? back.snapshot(),
                  control.label == labels.settings, control.isEnabled, back.isHittable,
                  navigation.frame.intersects(control.frame), !row.exists || !row.isHittable else { return nil }
            let count = headings.count
            if count == 1 {
                guard let heading = try? headings.firstMatch.snapshot(), heading.label == title,
                      !heading.frame.isEmpty, navigation.frame.intersects(heading.frame),
                      !heading.frame.intersects(control.frame) else { return nil }
                child = headings.firstMatch
            } else if count == 0, named.exists, navigation.label == title || navigation.identifier == title {
                child = named
            } else { return nil }
            return control.frame
        }
        guard stableTapTarget(context, within: 8, observe: destinationFrame) else {
            if app.state == .runningForeground {
                // A missing destination and a missing native title require
                // different fixes. Report only fixed IDs, geometry and counts.
                print("MusePad settings", context, "bars", bars.count, "named", named.exists,
                      "headings", headings.count, "return buttons", returns.count,
                      "parent row hittable", row.exists && row.isHittable,
                      "master controls", app.descendants(matching: .any).matching(identifier: "shortcuts.master").count,
                      "browser action", app.buttons["browser.open"].exists)
                if back.exists { print("MusePad settings return", context, back.frame, back.isEnabled, back.isHittable) }
            }
            XCTFail("Expected the translated heading and a usable Settings return button after opening " + context)
            return
        }
        print("MusePad settings", context, "inspect")
        inspect(back)
        guard reachable(back), destinationFrame() != nil, let child else {
            XCTFail("Lost the Settings return button or heading while inspecting " + context)
            return
        }
        print("MusePad settings", context, "return")
        back.tap()
        verifyReturn(context, from: child, to: row, title: title,
                     header: (app.buttons["sheet.close"], labels.done, name))
    }

    /// A pop can expose the parent row while the old navigation bar is still
    /// present. Wait for two matching frames after dismissal without tapping again.
    private func verifyReturn(_ context: String, from child: XCUIElement, to target: XCUIElement,
                              title: String, header: (control: XCUIElement, title: String, targetID: String)? = nil) {
        func restoredFrame() -> CGRect? {
            guard self.app.state == .runningForeground, !child.exists, target.exists,
                  let row = try? target.snapshot(), row.label == title,
                  row.isEnabled, !row.frame.isEmpty, target.isHittable else { return nil }
            if let header {
                guard header.control.exists, let bar = try? header.control.snapshot(),
                      bar.label == header.title, bar.isEnabled, !bar.frame.isEmpty,
                      header.control.isHittable, !bar.frame.intersects(row.frame) else { return nil }
            }
            return row.frame
        }
        if stableTapTarget(context, within: 10, observe: restoredFrame) { return }
        // A restored toolbar can reduce the height of the form. Only scroll
        // after the child is gone and the original parent header is usable.
        if let header, !child.exists, reachable(header.control), header.control.label == header.title,
           reveal(target, header.targetID, headerTitle: header.title, navigation: header.control),
           stableTapTarget(context, within: 8, observe: restoredFrame) { return }
        if app.state == .runningForeground {
            print("MusePad settings", context, "child remains", child.exists,
                  "target exists", target.exists, "target hittable", target.exists && target.isHittable)
            if let header { print("MusePad settings", context, "header exists", header.control.exists) }
        }
        XCTFail("Expected dismissal and a stable, usable return target after " + context)
    }

    private func checkSiteCancellation(_ labels: Labels, back: XCUIElement) {
        let name = "browser.reviewSiteClear"
        let review = app.buttons[name]
        guard reveal(review, name, headerTitle: labels.settings, navigation: back),
              review.label == labels.review, review.isEnabled else {
            XCTFail("Expected the site data review action in " + labels.tag)
            return
        }
        let context = labels.tag + " " + name
        print("MusePad settings", context, "review", review.frame, "back", back.exists && back.isHittable)
        review.tap()
        let questions = app.staticTexts.matching(identifier: "browser.siteClearQuestion")
        let question = questions.firstMatch
        let warning = app.staticTexts["browser.siteClearWarning"]
        let outcome = app.staticTexts["browser.siteClearResult"]
        let cancel = app.buttons.matching(identifier: "browser.cancelSiteClear")
        let erase = app.buttons.matching(identifier: "browser.confirmSiteClear")
        func reportReviewState() {
            // Report only known controls, roles and geometry. A result before
            // any approval means the review request was unavailable.
            print("MusePad site review", context, "back", back.exists, back.exists && back.isHittable,
                  "request", review.exists, review.exists && review.isHittable,
                  "unavailable", outcome.exists, "navigation bars", app.navigationBars.count)
            for id in [name, "browser.open", "browser.siteClearResult", "browser.siteClearQuestion",
                       "browser.siteClearWarning", "browser.cancelSiteClear", "browser.confirmSiteClear"] {
                let matches = app.descendants(matching: .any).matching(identifier: id)
                let element = matches.firstMatch
                guard element.exists, let state = try? element.snapshot() else {
                    print("MusePad site control", id, "absent")
                    continue
                }
                print("MusePad site control", id, "count", matches.count, "kind", state.elementType.rawValue,
                      "enabled", state.isEnabled, "hit", element.isHittable, "frame", state.frame)
            }
        }
        // Only this review's named Cancel action may be tapped. Check both
        // choices and the exact translated question while the form is inert.
        guard question.waitForExistence(timeout: 6), questions.count == 1, question.label == labels.question else {
            print("MusePad site review", context, "question exists", question.exists,
                  "cancel count", cancel.count, "erase count", erase.count)
            reportReviewState()
            XCTFail("Expected the website data question in " + context)
            return
        }
        guard stableTapTarget(context, within: 8, observe: {
            guard question.exists, let heading = try? question.snapshot(),
                  heading.label == labels.question, !heading.frame.isEmpty,
                  warning.exists, let notice = try? warning.snapshot(), !notice.label.isEmpty,
                  !notice.frame.isEmpty, heading.frame.maxY <= notice.frame.minY,
                  !review.exists || !review.isHittable, !back.exists || !back.isHittable,
                  cancel.count == 1, erase.count == 1,
                  let keep = try? cancel.firstMatch.snapshot(), let clear = try? erase.firstMatch.snapshot(),
                  keep.label == labels.cancel, clear.label == labels.erase,
                  keep.isEnabled, clear.isEnabled, cancel.firstMatch.isHittable, erase.firstMatch.isHittable,
                  keep.frame.height >= 44, clear.frame.height >= 44,
                  notice.frame.maxY <= keep.frame.minY, keep.frame.maxY <= clear.frame.minY,
                  !keep.frame.intersects(clear.frame) else { return nil }
            return keep.frame
        }) else {
            print("MusePad site review", context, "question", question.exists,
                  "cancel count", cancel.count, "erase count", erase.count)
            reportReviewState()
            for (query, id, title) in [(cancel, "browser.cancelSiteClear", labels.cancel),
                                       (erase, "browser.confirmSiteClear", labels.erase)] {
                if query.firstMatch.exists, let control = try? query.firstMatch.snapshot() {
                    print("MusePad site action", id, "expected", control.label == title,
                          "enabled", control.isEnabled, "hit", query.firstMatch.isHittable, control.frame)
                }
            }
            XCTFail("Expected two distinct, accessible site data decisions in " + context)
            return
        }
        print("MusePad settings", context, "cancel")
        cancel.firstMatch.tap()
        verifyReturn(context, from: question, to: review, title: labels.review,
                     header: (back, labels.settings, name))
        XCTAssertFalse(warning.exists, context)
        XCTAssertFalse(outcome.exists, context)
        XCTAssertEqual(cancel.count, 0, context)
        XCTAssertEqual(erase.count, 0, context)
    }
}
