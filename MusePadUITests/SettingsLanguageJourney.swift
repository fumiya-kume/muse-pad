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
            XCTAssertTrue(master.waitForExistence(timeout: 5), labels.tag)
            XCTAssertEqual(master.label, labels.shortcuts, labels.tag)
            XCTAssertFalse(master.isEnabled, labels.tag)
        }
        visit("settings.browser", title: labels.browser, labels: labels) { back in
            checkSiteCancellation(labels, back: back)
        }

        XCTAssertEqual(done.label, labels.done, labels.tag)
        done.tap()
        XCTAssertTrue(reachable(open), labels.tag)
        XCTAssertFalse(done.exists, labels.tag)
    }

    private func visit(_ name: String, title: String, labels: Labels, inspect: (XCUIElement) -> Void) {
        let row = app.buttons[name]
        guard reveal(row, name, headerTitle: labels.done), row.label == title, row.isEnabled else {
            XCTFail("Expected the settings row " + name + " in " + labels.tag)
            return
        }
        row.tap()
        // Require the selected page's title and its own native return control.
        let back = app.navigationBars[title].buttons[labels.settings]
        XCTAssertTrue(reachable(back, within: 8), labels.tag)
        XCTAssertEqual(back.label, labels.settings, labels.tag)
        inspect(back)
        XCTAssertTrue(reachable(back), labels.tag)
        back.tap()
        XCTAssertTrue(reachable(row), labels.tag)
        XCTAssertTrue(reachable(app.buttons["sheet.close"]), labels.tag)
    }

    private func checkSiteCancellation(_ labels: Labels, back: XCUIElement) {
        let name = "browser.reviewSiteClear"
        let review = app.buttons[name]
        guard reveal(review, name, headerTitle: labels.settings, navigation: back),
              review.label == labels.review, review.isEnabled else {
            XCTFail("Expected the site data review action in " + labels.tag)
            return
        }
        review.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 6), labels.tag)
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
        cancel.tap()
        XCTAssertTrue(reachable(review), labels.tag)
        XCTAssertFalse(alert.exists, labels.tag)
        XCTAssertEqual(review.label, labels.review, labels.tag)
    }
}
