import XCTest
import UIKit

@MainActor
final class RoomJourney: XCTestCase {
    private let app = XCUIApplication()

    private func launch(language: String) {
        XCUIDevice.shared.orientation = language == "ja" ? .portrait : .landscapeLeft
        app.launchArguments = ["-AppleLanguages", "(\(language))", "-AppleLocale",
                               language == "ja" ? "ja_JP" : "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["room.pair"].waitForExistence(timeout: 15))
    }

    private func tap(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[name]
        XCTAssertTrue(button.waitForExistence(timeout: 5), name, file: file, line: line)
        button.tap()
    }

    private func matches(_ size: CGSize, portrait: Bool) -> Bool {
        size.width > 0 && size.height > 0 && (portrait ? size.height > size.width : size.width > size.height)
    }

    private func waitForWindow(portrait: Bool, seconds: TimeInterval) -> Bool {
        let window = app.windows.firstMatch
        let end = Date().addingTimeInterval(seconds)
        var previous = CGRect.zero, stable = 0
        while Date() < end {
            if window.exists {
                let frame = window.frame
                if matches(frame.size, portrait: portrait), frame == previous { stable += 1 }
                else { stable = 0 }
                if stable == 3 { return true }
                previous = frame
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return false
    }

    private func capture(_ label: String, portrait: Bool) {
        guard app.state == .runningForeground else { XCTFail("MusePad must be visible"); return }
        let window = app.windows.firstMatch
        let settled = waitForWindow(portrait: portrait, seconds: 6)
        var shot = window.screenshot()
        func imageMatches(_ screenshot: XCUIScreenshot) -> Bool {
            guard let raster = screenshot.image.cgImage else { return false }
            return matches(screenshot.image.size, portrait: portrait) &&
                matches(CGSize(width: raster.width, height: raster.height), portrait: portrait)
        }
        print("MusePad", label, "window", window.frame, "app", app.frame,
              "window screenshot", shot.image.size, "orientation", shot.image.imageOrientation.rawValue)
        if !imageMatches(shot), app.state == .runningForeground {
            let display = XCUIScreen.main.screenshot()
            print("MusePad screen screenshot", display.image.size, "orientation", display.image.imageOrientation.rawValue)
            if imageMatches(display) { shot = display }
        }
        let image = XCTAttachment(data: shot.pngRepresentation, uniformTypeIdentifier: "public.png")
        image.name = "MusePad-" + (portrait ? "portrait-" : "landscape-") + label + ".png"
        image.lifetime = .keepAlways
        add(image)
        XCTAssertTrue(settled, "The actual iPad app window did not rotate to the requested orientation")
        XCTAssertTrue(imageMatches(shot), "Screenshot pixel dimensions do not match the requested orientation")
    }

    private func inspect(portrait: Bool) {
        XCUIDevice.shared.orientation = portrait ? .portrait : .landscapeLeft
        XCTAssertTrue(app.buttons["room.settings"].waitForExistence(timeout: 8))
        if !waitForWindow(portrait: portrait, seconds: 7) {
            print("MusePad retry rotation from", app.windows.firstMatch.frame)
            XCUIDevice.shared.orientation = portrait ? .landscapeLeft : .portrait
            _ = waitForWindow(portrait: !portrait, seconds: 3)
            XCUIDevice.shared.orientation = portrait ? .portrait : .landscapeRight
        }
        capture("room", portrait: portrait)
        tap("room.tour")
        XCTAssertTrue(app.buttons["widgets.sample"].waitForExistence(timeout: 4))
        capture("widgets", portrait: portrait)
        tap("widgets.sample")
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
        inspect(portrait: false)
        app.terminate()
        launch(language: "ja")
        inspect(portrait: true)
        tap("room.avatar")
        let secure = app.secureTextFields["setup.token"]
        XCTAssertTrue(secure.waitForExistence(timeout: 5))
        secure.tap()
        secure.typeText("bad")
        tap("setup.save")
        XCTAssertFalse(app.buttons["setup.continue"].isEnabled)
        tap("sheet.close")
        tap("room.chat")
        tap("chat.close")
        app.swipeRight()
        tap("widgets.timer")
        tap("timer.plus")
        tap("timer.start")
        tap("timer.pause")
        tap("timer.resume")
        tap("timer.reset")
        tap("widgets.memo")
        tap("memo.edit")
        let field = app.textViews["memo.input"]
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        field.tap()
        field.typeText("Seashell")
        tap("memo.save")
        XCTAssertTrue(app.staticTexts["memo.text"].waitForExistence(timeout: 5))
        app.terminate()
        launch(language: "ja")
        tap("room.widgets")
        tap("widgets.memo")
        XCTAssertTrue(app.staticTexts["memo.text"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["memo.text"].label.contains("Seashell"))
        tap("memo.edit")
        tap("memo.clear")
        tap("memo.save")
        tap("widgets.close")
        XCTAssertTrue(app.buttons["room.pair"].waitForExistence(timeout: 4))
    }
}
