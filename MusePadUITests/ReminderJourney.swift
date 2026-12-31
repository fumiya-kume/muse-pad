import UIKit
import XCTest

/// An unpaired room with default notification choices. Only the hour changes.
@MainActor final class ReminderJourney: XCTestCase {
    private let app = XCUIApplication()
    private enum Problem: Error { case unavailable(String) }
    private let guideID = "settings.guidedAccess"
    private let exitID = "settings.guidedAccess.exit"
    private let exitPhrase = "本人確認をして「終了」"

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
        try checkOff("preparation")
        try checkOff("release")
        try expectHour(3)

        // A failure can leave the hour list open, or the app between launches.
        // Diagnose it first, then recover through the same visible controls.
        var restored = false
        defer {
            if !restored {
                do {
                    app.terminate()
                    try openReminders(checkGuide: false)
                    try reveal(picker, "Recover saved hour")
                    guard stableTapTarget("Recover saved hour", within: 8, observe: {
                        self.selectedFrame(3) ?? self.selectedFrame(4)
                    }) else { throw failure("No saved hour to restore") }
                    if selectedFrame(4) != nil { try choose(3, from: 4) }
                    try expectHour(3)
                    try checkOff("release")
                    try noPrompt()
                } catch { XCTFail("Could not restore the reminder hour: \(error)") }
            }
        }
        try choose(4, from: 3)
        try checkOff("release")
        try noPrompt()
        app.terminate()
        try openReminders(checkGuide: false)
        try checkOff("release")
        try expectHour(4)
        try choose(3, from: 4)
        try checkOff("release")
        try expectHour(3)
        try noPrompt()
        restored = true
    }

    private func openReminders(checkGuide: Bool) throws {
        app.launch()
        let pair = app.buttons["room.pair"]
        let close = app.buttons["widgets.close"]
        let memo = app.buttons["widgets.memo"]
        var pinned = false
        let opening = UnpairedRoomOpening(app, orientation: .portrait)
        guard opening.check("reminders", ready: {
            stableTapTarget("unpaired room") {
                if pair.exists && pair.isHittable {
                    pinned = false
                    return pair.frame
                }
                guard close.exists, close.isHittable, memo.exists, memo.isSelected,
                      self.app.buttons["memo.edit"].exists else { return nil }
                pinned = true
                return close.frame
            }
        }) else { throw failure("Unpaired room") }
        if pinned { close.tap() }
        guard pair.waitForExistence(timeout: 5) else { throw failure("Pairing invitation") }
        try tap(app.buttons["room.settings"], "Settings")
        guard app.buttons["sheet.close"].waitForExistence(timeout: 6) else { throw failure("Settings sheet") }
        if checkGuide {
            let guide = app.buttons[guideID]
            try reveal(guide, "Guided Access")
            let instructions = app.descendants(matching: .any).matching(identifier: exitID)
            let copy = NSPredicate(format: "label CONTAINS %@", exitPhrase)
            guard !instructions.firstMatch.exists, !app.staticTexts.matching(copy).firstMatch.exists else {
                throw failure("Exit instructions already expanded")
            }
            try tap(guide, "Guided Access")
            if guide.exists, let state = try? guide.snapshot() {
                print("MusePad guide after tap", state.frame, "expanded",
                      (state.value as? String)?.contains("展開中") == true)
            }
            // A Form may expose a text row as a cell. Require the independent
            // instruction to be visible and to contain both actual directions.
            let exit = instructions.firstMatch
            try reveal(exit, "Authenticated exit instructions")
            guard let row = try? exit.snapshot() else { throw failure("Missing exit instructions") }
            if !row.label.contains(exitPhrase) || !row.label.contains("3回押し") {
                let child = exit.staticTexts.matching(copy).firstMatch
                guard child.exists, let text = try? child.snapshot(), !text.frame.isEmpty,
                      row.frame.contains(text.frame), text.label.contains("3回押し") else {
                    throw failure("Missing triple click or authenticated exit")
                }
            }
        }
        let link = app.buttons["settings.reminders"]
        let viewport = try reveal(link, "Local reminders")
        try tap(link, "Local reminders", inside: viewport)
        // Prove that navigation succeeded independently of how this OS
        // exposes a Form's Toggle. One tap must open the destination.
        let page = app.descendants(matching: .any).matching(identifier: "reminders.explanation").firstMatch
        guard page.waitForExistence(timeout: 8) else { throw failure("Local reminders page") }
        try reveal(page, "Reminder privacy explanation")
        try noPrompt()
        try checkOff("timer")
    }

    private func noPrompt() throws {
        guard app.state == .runningForeground, !app.alerts.firstMatch.exists,
              !XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.exists
        else { throw failure("Unexpected alert or permission request") }
    }

    private func checkOff(_ name: String) throws {
        let id = "reminders." + name
        let row = app.descendants(matching: .any).matching(identifier: id).firstMatch
        let viewport = try reveal(row, name)
        // SwiftUI can put the identifier on the form row or on the switch.
        // Read the real switch, including when it has a valueless wrapper.
        let named = app.switches.matching(identifier: id).firstMatch
        let item = named.exists ? named : row.switches.firstMatch
        guard item.exists, let outer = try? item.snapshot() else { throw failure("Missing switch " + name) }
        let outerValue = outer.value as? String ?? (outer.value as? NSNumber)?.stringValue ?? ""
        let control = outerValue.isEmpty ? item.switches.firstMatch : item
        guard control.exists, let state = try? control.snapshot(),
              !state.frame.isEmpty, viewport.contains(state.frame) else {
            throw failure("Missing visible switch " + name)
        }
        let value = state.value as? String ?? (state.value as? NSNumber)?.stringValue
        print("MusePad reminder switch", name, state.frame, "enabled", state.isEnabled, "off", value == "0")
        guard value == "0" else { throw failure("Reminder must remain off: " + name) }
        if name == "preparation" && state.isEnabled { throw failure("Widget preparation requires pairing") }
    }

    private var picker: XCUIElement { app.buttons["reminders.hour"] }

    private func displays(_ hour: Int, in text: String) -> Bool {
        guard !text.contains("午後"), !text.uppercased().contains("PM") else { return false }
        return text.range(of: "(?<![0-9])0?\(hour):00(?![0-9])", options: .regularExpression) != nil
    }

    private func selectedFrame(_ hour: Int) -> CGRect? {
        let item = picker
        guard item.exists, let row = try? item.snapshot(), item.isHittable else { return nil }
        if displays(hour, in: row.label + " " + (row.value as? String ?? "")) { return row.frame }
        // Some OS versions expose the visible time as a child of the button.
        let visible = item.staticTexts.allElementsBoundByIndex.contains { label in
            guard let text = try? label.snapshot() else { return false }
            return !text.frame.isEmpty && row.frame.contains(text.frame) && displays(hour, in: text.label)
        }
        return visible ? row.frame : nil
    }

    private func expectHour(_ hour: Int) throws {
        try reveal(picker, "Local hour \(hour)")
        // During a pop the list may already be gone before the underlying
        // form has settled and exposes the newly saved value.
        guard stableTapTarget("Saved hour \(hour)", within: 8, observe: {
            self.selectedFrame(hour)
        }) else { throw failure("Expected \(hour):00 in the reminder row") }
    }

    private func choose(_ hour: Int, from previous: Int) throws {
        try noPrompt()
        try tap(picker, "Local hour")
        let current = app.buttons["reminders.hour.\(previous)"]
        let option = app.buttons["reminders.hour.\(hour)"]
        guard current.waitForExistence(timeout: 8) else { throw failure("Hour choices") }
        try reveal(current, "Current hour")
        guard current.isSelected, displays(previous, in: current.label) else {
            throw failure("Expected checkmark at \(previous):00")
        }
        let viewport = try reveal(option, "Hour \(hour)")
        guard !option.isSelected, displays(hour, in: option.label) else { throw failure("Wrong hour choice") }
        try tap(option, "Hour \(hour)", inside: viewport)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while option.exists && ContinuousClock.now < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        guard !option.exists else { throw failure("Return from hour choices") }
        try expectHour(hour)
        try noPrompt()
    }

    private func tap(_ item: XCUIElement, _ name: String, inside viewport: CGRect? = nil) throws {
        guard stableTapTarget(name, within: 8, observe: {
            guard item.exists, let state = try? item.snapshot(), state.isEnabled, item.isHittable else { return nil }
            if let viewport, !viewport.contains(state.frame) { return nil }
            return state.frame
        }) else { throw failure(name) }
        print("MusePad reminder tap", name, item.frame)
        item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    /// Scroll inside the sheet. Wait for each drag to stop so a short form
    /// row cannot pass above the toolbar while the next query is in flight.
    @discardableResult
    private func reveal(_ item: XCUIElement, _ name: String) throws -> CGRect {
        let forms = [app.collectionViews.firstMatch, app.tables.firstMatch, app.scrollViews.firstMatch]
        guard let form = forms.first(where: { $0.exists && !$0.frame.isEmpty }) else { throw failure(name) }
        let window = app.frame
        let bounds = form.frame.intersection(window)
        let bar = app.navigationBars.firstMatch
        let top = max(bounds.minY, bar.exists ? bar.frame.maxY : bounds.minY)
        let visible = CGRect(x: bounds.minX, y: top, width: bounds.width, height: bounds.maxY - top)
        guard visible.height > 100, visible.width > 0 else { throw failure("Sheet viewport") }
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let x = visible.midX - window.minX
        let y = visible.minY - window.minY
        let upper = origin.withOffset(CGVector(dx: x, dy: y + visible.height * 0.29))
        let lower = origin.withOffset(CGVector(dx: x, dy: y + visible.height * 0.73))
        for attempt in 0...10 {
            let frame = item.exists ? item.frame : .zero
            if !frame.isEmpty && visible.contains(frame) { return visible }
            guard attempt < 10 else { break }
            let above = !frame.isEmpty && frame.minY < visible.minY
            print("MusePad reminder scroll", name, attempt, above ? "up" : "down", "row", frame, "viewport", visible)
            let (start, end) = above ? (upper, lower) : (lower, upper)
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.15)
        }
        throw failure(name)
    }

    /// Only fixed controls and checks on known copy. Never log the user's
    /// text, a screen capture, or the complete accessibility hierarchy.
    private func failure(_ name: String) -> Problem {
        print("MusePad reminder failure", name, "app state", app.state.rawValue)
        if app.state == .runningForeground {
            let ids = ["room.settings", "sheet.close", guideID, guideID + ".setup", guideID + ".start", exitID,
                       "settings.rest", "settings.reminders", "reminders.explanation", "reminders.timer", "reminders.preparation",
                       "reminders.release", "reminders.hour", "reminders.hour.3", "reminders.hour.4"]
            for id in ids {
                let item = app.descendants(matching: .any).matching(identifier: id).firstMatch
                guard item.exists, let info = try? item.snapshot() else { continue }
                print("MusePad reminder control", id, info.elementType.rawValue, info.frame,
                      "selected", info.isSelected, "enabled", info.isEnabled, "hittable", item.isHittable)
                let value = info.value as? String ?? (info.value as? NSNumber)?.stringValue ?? ""
                if info.elementType == .switch { print("MusePad reminder off", id, value == "0") }
                if id == guideID { print("MusePad guide expanded", value.contains("展開中")) }
                if id == exitID { print("MusePad exit", info.label.contains(exitPhrase), info.label.contains("3回押し")) }
                if id == "reminders.hour" {
                    print("MusePad hour 3/4", displays(3, in: info.label + value), displays(4, in: info.label + value))
                }
            }
        }
        return .unavailable(name)
    }
}
