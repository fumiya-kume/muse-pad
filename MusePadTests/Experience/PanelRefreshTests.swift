#if os(iOS)
import XCTest
@testable import MusePad

final class PanelRefreshTests: XCTestCase {
    @MainActor func testInCallDataRefreshDoesNotReplaceOrRetimeTheExplicitPanel() async throws {
        let room = RoomFixture()
        defer { room.close() }
        room.source["panel.zip"] = WidgetFixtureFile.zip([WidgetFixtureFile("index.html", "<p>Clock</p>")])
        room.source["change.json"] = Data("[2]".utf8)
        for name in ["clock", "weather"] {
            _ = try await room.command(.save, ["name": name, "path": "panel.zip"])
        }
        room.bus.media.phase = .listen
        _ = try await room.command(.show, ["name": "clock", "seconds": 60])
        let other = try await room.command(.refresh, ["name": "weather", "path": "change.json"])
        XCTAssertEqual(other["shown_in_call"] as? Bool, false)
        let inventory = try await room.command(.panels)
        XCTAssertEqual(inventory["showing"] as? String, "clock")
        let same = try await room.command(.refresh, ["name": "clock", "path": "change.json"])
        XCTAssertEqual(same["shown_in_call"] as? Bool, true)
        XCTAssertEqual(room.displayed.map { $0.0 }, ["clock"])
        XCTAssertEqual(room.displayed.map { $0.1 }, [60])

        _ = try await room.command(.hide)
        let free = try await room.command(.refresh, ["name": "weather", "path": "change.json"])
        XCTAssertEqual(free["shown_in_call"] as? Bool, true)
        XCTAssertEqual(room.displayed.map { $0.0 }, ["clock", "weather"])
        XCTAssertEqual(room.displayed.map { $0.1 }, [60, 30])
    }
}
#endif
