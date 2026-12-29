import XCTest

@MainActor
final class RoomJourney: XCTestCase {
    private let app = XCUIApplication()

    private func launch(language: String) {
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

    private func capture(_ label: String, portrait: Bool) {
        let shot = app.screenshot()
        XCTAssertEqual(shot.image.size.width < shot.image.size.height, portrait)
        let image = XCTAttachment(data: shot.pngRepresentation, uniformTypeIdentifier: "public.png")
        image.name = "MusePad-" + (portrait ? "portrait-" : "landscape-") + label + ".png"
        image.lifetime = .keepAlways
        add(image)
    }

    private func inspect(portrait: Bool) {
        XCUIDevice.shared.orientation = portrait ? .portrait : .landscapeLeft
        XCTAssertTrue(app.buttons["room.settings"].waitForExistence(timeout: 8))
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
