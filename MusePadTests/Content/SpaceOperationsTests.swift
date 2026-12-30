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
        XCTAssertEqual(widget.optional["hosts"]?.type, .array)
        for input: Any in [["a.example.org", "b.example.org"], "a.example.org,b.example.org"] as [Any] {
            XCTAssertTrue(LinkCommands.accepts(widget, args: ["name": "a", "path": "a.zip", "hosts": input]))
        }
        XCTAssertFalse(LinkCommands.accepts(widget, args: ["name": "a", "path": "a.zip", "hosts": [2]]))
        XCTAssertFalse(LinkCommands.accepts(widget, args: ["name": "a", "path": "a.zip", "words": "a,b"]))
    }

    func testBriefUsesOneReferenceAndChecksBothSamplesBeforeAnyPaidRetry() {
        for fragment in ["2:1", "2048x1024", "y 92", "341–1707", "0–1366", "682–2048", "clock",
                         "captions", "settings", "controls", "first, middle and last", "motion sample",
                         "round objects", "furniture", "head-to-body", "colors", "ceiling, floor, head or feet",
                         "two retries", "owner consent before each paid attempt"] {
            XCTAssertTrue(RoomDesign.brief.contains(fragment), fragment)
        }
        XCTAssertFalse(RoomDesign.brief.contains("1024x512"))
        XCTAssertFalse(RoomDesign.brief.contains("3:1"))
        XCTAssertFalse(RoomDesign.brief.contains("cost less"))
    }
}
