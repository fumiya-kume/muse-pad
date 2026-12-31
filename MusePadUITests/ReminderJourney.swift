import UIKit
import XCTest

/// An unpaired room with default notification choices. Only the hour changes.
@MainActor final class ReminderJourney: XCTestCase {
    private let app = XCUIApplication()
    private enum Problem: Error { case unavailable(String) }

    func testOfflineGuidedExitAndReminderHourWithoutNotificationPermission() throws {
        let original = XCUIDevice.shared.orientation
        if original != .portrait { XCUIDevice.shared.orientation = .portrait }
        app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
                               "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.large.rawValue]
        let monitor = addUIInterruptionMonitor(withDescription: "Unexpected system permission request") { _ in
            XCTFail("Opening reminders or changing the hour must not request permission")
            return false
        }
        defer {
            removeUIInterruptionMonitor(monitor)
            app.terminate()
            if original.isLandscape { XCUIDevice.shared.orientation = original }
        }
        try openReminders(checkGuide: true)
        for name in ["timer", "preparation", "release"] {
            let item = app.switches.matching(identifier: "reminders." + name).firstMatch
            try reveal(item, name)
            guard item.value as? String == "0" else { throw Problem.unavailable(name + " must start off") }
            if name == "preparation" { XCTAssertFalse(item.isEnabled, "Widget preparation requires pairing") }
        }
        try reveal(picker, "local hour")
        guard selected(3) else { throw Problem.unavailable("Expected the original 03:00 hour") }

        // Also restore after a failed assertion or a failed second navigation.
        defer {
            do {
                if !selected(3) && !selected(4) {
                    app.terminate()
                    try openReminders(checkGuide: false)
                }
                if selected(4) { try choose(3) }
                XCTAssertTrue(selected(3), "Restore the original hour")
            } catch { XCTFail("Could not restore the reminder hour: \(error)") }
        }
        try choose(4)
        app.terminate()
        try openReminders(checkGuide: false)
        XCTAssertTrue(selected(4), "The new hour must survive relaunch with reminders off")
        let daily = app.switches.matching(identifier: "reminders.release").firstMatch
        try reveal(daily, "daily reminder")
        XCTAssertEqual(daily.value as? String, "0")
        try reveal(picker, "saved hour")
        try noPrompt()
    }

    private func openReminders(checkGuide: Bool) throws {
        app.launch()
        let pair = app.buttons["room.pair"]
        let close = app.buttons["widgets.close"]
        let memo = app.buttons["widgets.memo"]
        guard stableTapTarget("unpaired room", observe: {
            if pair.exists && pair.isHittable { return pair.frame }
            guard close.exists, close.isHittable, memo.exists, memo.isSelected,
                  self.app.buttons["memo.edit"].exists else { return nil }
            return close.frame
        }) else { throw Problem.unavailable("Unpaired room") }
        if !pair.exists { close.tap() }
        guard pair.waitForExistence(timeout: 5) else { throw Problem.unavailable("Pairing invitation") }
        try tap(app.buttons["room.settings"], "Settings")
        guard app.buttons["sheet.close"].waitForExistence(timeout: 6) else { throw Problem.unavailable("Settings sheet") }
        if checkGuide {
            let guide = control("settings.guidedAccess")
            let exit = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "本人確認をして「終了」")).firstMatch
            try reveal(guide, "Guided Access")
            XCTAssertFalse(exit.exists)
            try tap(guide, "Guided Access")
            try reveal(exit, "Authenticated exit instructions")
            XCTAssertTrue(exit.label.contains("3回押し"))
        }
        let link = control("settings.reminders")
        try reveal(link, "Local reminders")
        try tap(link, "Local reminders")
        guard app.switches.matching(identifier: "reminders.timer").firstMatch.waitForExistence(timeout: 6)
        else { throw Problem.unavailable("Local reminders page") }
        try noPrompt()
        if !checkGuide { try reveal(picker, "restored hour") }
    }

    private func noPrompt() throws {
        guard app.state == .runningForeground, !app.alerts.firstMatch.exists,
              !XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.exists
        else { throw Problem.unavailable("Unexpected alert or permission request") }
    }

    private func control(_ name: String) -> XCUIElement {
        let button = app.buttons.matching(identifier: name).firstMatch
        if button.exists { return button }
        return app.descendants(matching: .any).matching(identifier: name).firstMatch
    }

    private var picker: XCUIElement { control("reminders.hour") }

    private func selected(_ hour: Int) -> Bool {
        let item = picker
        guard item.exists else { return false }
        let display = item.label + " " + (item.value as? String ?? "")
        guard !display.contains("午後"), !display.contains("PM") else { return false }
        if display.range(of: "(?<![0-9])0?\(hour):00(?![0-9])", options: .regularExpression) != nil { return true }
        return item.staticTexts.matching(hourLabel(hour)).firstMatch.exists
    }

    private func hourLabel(_ hour: Int) -> NSPredicate {
        NSPredicate(format: "label MATCHES %@", "^(午前\\s*)?0?\(hour):00(\\s*AM)?$")
    }

    private func choose(_ hour: Int) throws {
        try noPrompt()
        try tap(picker, "Local hour")
        let option = app.descendants(matching: .any).matching(hourLabel(hour)).firstMatch
        try tap(option, "Hour \(hour)")
        guard stableTapTarget("Changed hour", within: 5, observe: {
            self.selected(hour) && self.picker.isHittable ? self.picker.frame : nil
        }) else { throw Problem.unavailable("Selected hour \(hour)") }
        try noPrompt()
    }

    private func tap(_ item: XCUIElement, _ name: String) throws {
        guard stableTapTarget(name, within: 5, observe: {
            item.exists && item.isEnabled && item.isHittable ? item.frame : nil
        }) else { throw Problem.unavailable(name) }
        item.tap()
    }

    /// Use the sheet's visible viewport on both mini and Pro. Disabled
    /// switches and static guidance need to be visible, never tapped.
    private func reveal(_ item: XCUIElement, _ name: String) throws {
        let forms = [app.collectionViews.firstMatch, app.tables.firstMatch, app.scrollViews.firstMatch]
        let bar = app.navigationBars.firstMatch
        for _ in 0..<7 {
            guard let form = forms.first(where: { $0.exists && !$0.frame.isEmpty }) else { break }
            let bounds = form.frame.intersection(app.frame)
            let top = max(bounds.minY, bar.exists ? bar.frame.maxY : bounds.minY)
            let height = bounds.maxY - top
            guard height > 100 else { break }
            let frame = item.exists ? item.frame : .zero
            if !frame.isEmpty, frame.minY >= top, frame.maxY <= bounds.maxY { return }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = bounds.midX - app.frame.minX
            let upper = origin.withOffset(CGVector(dx: x, dy: top - app.frame.minY + height * 0.30))
            let lower = origin.withOffset(CGVector(dx: x, dy: top - app.frame.minY + height * 0.73))
            let (start, end) = !frame.isEmpty && frame.minY < top ? (upper, lower) : (lower, upper)
            start.press(forDuration: 0.1, thenDragTo: end)
        }
        throw Problem.unavailable(name)
    }
}
