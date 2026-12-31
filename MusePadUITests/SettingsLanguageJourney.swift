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
        XCTAssertTrue(reachable(app.buttons["room.pair"], within: 15), labels.tag)
        XCTAssertTrue(reachable(open), labels.tag)
        XCTAssertEqual(open.label, labels.settings, labels.tag)
        open.tap()
        XCTAssertTrue(reachable(done), labels.tag)
        XCTAssertEqual(done.label, labels.done, labels.tag)

        visit("settings.pair", title: labels.pair, labels: labels) { back in
            checkLinks(labels, header: labels.settings, navigation: back)
        }
        visit("settings.shortcuts", title: labels.shortcuts, labels: labels) { _ in
            let master = app.switches[labels.shortcuts]
            let context = labels.tag + " settings.shortcuts master switch"
            XCTAssertTrue(master.waitForExistence(timeout: 5), context)
            XCTAssertEqual(master.label, labels.shortcuts, context)
            XCTAssertFalse(master.isEnabled, context)
        }
        visit("settings.browser", title: labels.browser, labels: labels) { back in
            checkSiteCancellation(labels, back: back)
        }

        let context = labels.tag + " sheet.close"
        XCTAssertEqual(done.label, labels.done, context)
        done.tap()
        verifyReturn(context, from: done, to: open, title: labels.settings)
    }

    private func visit(_ name: String, title: String, labels: Labels, inspect: (XCUIElement) -> Void) {
        let context = labels.tag + " " + name
        print("MusePad settings", context, "open")
        let row = app.buttons[name]
        guard reveal(row, name, headerTitle: labels.done), row.label == title, row.isEnabled else {
            XCTFail("Expected the settings row " + name + " in " + labels.tag)
            return
        }
        row.tap()
        // Require the selected page's title and its own native return control.
        let child = app.navigationBars[title]
        let back = child.buttons[labels.settings]
        guard reachable(back, within: 8), back.label == labels.settings else {
            if app.state == .runningForeground {
                // Log only known test IDs and counts, never page text or field values.
                let hasBar = child.exists
                print("MusePad settings", context, "expected bar", hasBar,
                      "buttons in bar", hasBar ? child.buttons.count : 0, "expected return", hasBar && back.exists)
            }
            XCTFail("Expected a usable Settings return button after opening " + context)
            return
        }
        print("MusePad settings", context, "inspect")
        inspect(back)
        guard reachable(back), back.label == labels.settings else {
            XCTFail("Lost the Settings return button while inspecting " + context)
            return
        }
        print("MusePad settings", context, "return")
        back.tap()
        verifyReturn(context, from: child, to: row, title: title,
                     header: (app.buttons["sheet.close"], labels.done))
    }

    /// A pop can expose the parent row while the old navigation bar is still
    /// present. Wait for two matching frames after dismissal without tapping again.
    private func verifyReturn(_ context: String, from child: XCUIElement, to target: XCUIElement,
                              title: String, header: (control: XCUIElement, title: String)? = nil) {
        let restored = stableTapTarget(context, within: 10) {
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
        if !restored {
            if app.state == .runningForeground {
                print("MusePad settings", context, "child remains", child.exists,
                      "target exists", target.exists, "target hittable", target.exists && target.isHittable)
                if let header { print("MusePad settings", context, "header exists", header.control.exists) }
            }
            XCTFail("Expected dismissal and a stable, usable return target after " + context)
        }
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
        print("MusePad settings", context, "review")
        review.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 6), context)
        let cancel = alert.buttons[labels.cancel]
        let destructive = alert.buttons[labels.erase]
        // Scope both queries to this alert. Never tap a position, select by
        // index or fall back to another action if the named cancel is missing.
        guard reachable(cancel), reachable(destructive),
              cancel.label == labels.cancel, destructive.label == labels.erase,
              !cancel.frame.intersects(destructive.frame) else {
            XCTFail("Expected separate cancel and erase buttons in " + labels.tag)
            return
        }
        print("MusePad settings", context, "cancel")
        cancel.tap()
        verifyReturn(context, from: alert, to: review, title: labels.review,
                     header: (back, labels.settings))
    }
}
