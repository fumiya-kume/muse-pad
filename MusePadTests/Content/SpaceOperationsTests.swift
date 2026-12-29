import XCTest
@testable import MusePad

final class SpaceOperationsTests: XCTestCase {
    func testDiscoveryAndBudgets() throws {
        let descriptors = SpaceOperation.allCases.map { $0.command { _ in [:] } }
        let commands = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.name, $0) })
        XCTAssertEqual(commands.count, 18)
        XCTAssertEqual(LinkCommands.advertise(commands).count, commands.count)
        XCTAssertEqual(commands["display.set_scene"]?.timeoutMS, 180_000)
        XCTAssertEqual(commands["scene.add_action"]?.timeoutMS, 180_000)
        XCTAssertEqual(commands["widget.save"]?.timeoutMS, 120_000)
        XCTAssertEqual(commands["widget.save_data"]?.timeoutMS, 60_000)
        let widget = try XCTUnwrap(commands["widget.save"])
        XCTAssertEqual(Set(widget.required.keys), ["name", "path"])
        XCTAssertEqual(Set(widget.optional.keys), ["from", "to", "side", "size", "words", "hosts"])
        XCTAssertFalse(LinkCommands.accepts(widget, args: ["path": "a.zip"]))
        XCTAssertTrue(LinkCommands.accepts(widget, args: ["name": "a", "path": "a.zip", "words": ["a"]]))
    }

    func testBriefUsesSelectedCoordinates() {
        XCTAssertTrue(RoomDesign.brief(half: false).contains("2048x1024"))
        XCTAssertTrue(RoomDesign.brief(half: false).contains("y 92"))
        XCTAssertTrue(RoomDesign.brief(half: true).contains("1024x512"))
        XCTAssertTrue(RoomDesign.brief(half: true).contains("y 46"))
        XCTAssertFalse(RoomDesign.brief(half: true).contains("2048x1024"))
    }
}
