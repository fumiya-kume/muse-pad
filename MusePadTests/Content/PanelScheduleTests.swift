import XCTest
@testable import MusePad

final class PanelScheduleTests: XCTestCase {
    let utc = TimeZone(secondsFromGMT: 0)!

    func date(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: string)!
    }

    func testClockParsingAndWrapping() throws {
        for invalid in ["-1:00", "03:60", "24:00", "6:0", "09:00x", " 8:10", "4:3:1", "１２:００"] {
            XCTAssertThrowsError(try RoomMinute(invalid))
        }
        XCTAssertEqual(try RoomMinute("3:04").description, "03:04")
        let evening = try RoomSpan.window(["from": "21:00", "to": "6:00"])
        XCTAssertTrue(try XCTUnwrap(evening).contains(RoomMinute("0:00")))
        XCTAssertTrue(try XCTUnwrap(evening).contains(RoomMinute("21:00")))
        XCTAssertFalse(try XCTUnwrap(evening).contains(RoomMinute("6:00")))
        XCTAssertThrowsError(try RoomSpan.window(["from": "20:00"]))
        XCTAssertThrowsError(try RoomSpan.window(["from": "20:00", "to": "20:00"]))
    }

    func testMidnightClaimRestartAndRollback() throws {
        let notice = try PanelNotice(["name": "Monday", "time": "0:05", "request": "雨",
                                      "days": "Monday, mon MON"],
                                     at: date("2026-01-04T23:54:00Z"))
        XCTAssertEqual(notice.days, "Mon")
        XCTAssertEqual(notice.receipt["asks_at"] as? String, "23:55")
        XCTAssertEqual(notice.span.to.description, "03:05")
        var library = RoomLibrary()
        try library.put(notice)
        XCTAssertFalse(library.claim(notice, at: date("2026-01-04T23:54:59Z"), zone: utc))
        XCTAssertTrue(library.claim(notice, at: date("2026-01-04T23:55:00Z"), zone: utc))
        XCTAssertEqual(library.attempted["monday"], 20260105)
        let bytes = try PropertyListEncoder().encode(library)
        var restored = try PropertyListDecoder().decode(RoomLibrary.self, from: bytes)
        for time in ["2026-01-05T00:04:00Z", "2026-01-05T00:55:00Z", "2026-01-04T23:55:00Z"] {
            XCTAssertFalse(restored.claim(notice, at: date(time), zone: utc))
        }
        XCTAssertNil(notice.due(at: date("2026-01-05T00:55:01Z"), after: nil, zone: utc))
        XCTAssertNil(notice.due(at: date("2026-01-05T23:55:00Z"), after: nil, zone: utc))
        XCTAssertTrue(restored.claim(notice, at: date("2026-01-11T23:56:00Z"), zone: utc))
    }

    func testReservedDayIsRecalculatedForTheClockAndCurrentZone() throws {
        let panel = try PanelNotice(["name": "paper", "time": "00:05", "request": "headlines", "days": "Mon"],
                                    at: date("2026-01-03T00:00:00Z"))
        let day = 20260105
        let correct = date("2026-01-04T23:55:00Z")
        let west = try XCTUnwrap(TimeZone(secondsFromGMT: -3600))
        XCTAssertEqual(panel.timing(for: day, at: correct.addingTimeInterval(-3600), zone: utc), .early)
        XCTAssertEqual(panel.timing(for: day, at: correct, zone: west), .early)
        XCTAssertEqual(panel.timing(for: day, at: correct.addingTimeInterval(3600), zone: west), .eligible)
        XCTAssertEqual(panel.timing(for: day, at: correct.addingTimeInterval(3600), zone: utc), .eligible)
        XCTAssertEqual(panel.timing(for: day, at: correct.addingTimeInterval(3601), zone: utc), .expired)
        XCTAssertEqual(panel.timing(for: day, at: date("2026-01-11T23:55:00Z"), zone: utc), .expired)
        XCTAssertEqual(panel.timing(for: 20260112, at: date("2026-01-11T23:55:00Z"), zone: utc), .eligible)
        XCTAssertEqual(panel.timing(for: 20260106, at: date("2026-01-05T23:55:00Z"), zone: utc), .expired)
    }

    func testDaylightChanges() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let spring = try PanelNotice(["name": "am", "time": "02:20", "request": "clouds"],
                                     at: date("2026-01-04T10:00:00Z"))
        // A skipped hour advances the display to 03:00 EDT, asking at 01:50 EST.
        XCTAssertEqual(spring.due(at: date("2026-03-08T06:50:00Z"), after: nil, zone: zone)?.day, 20260308)
        XCTAssertEqual(spring.timing(for: 20260308, at: date("2026-03-08T06:50:00Z"), zone: zone), .eligible)
        let fall = try PanelNotice(["name": "am", "time": "01:15", "request": "clouds"],
                                   at: date("2026-01-04T10:00:00Z"))
        XCTAssertEqual(fall.due(at: date("2026-11-01T05:05:00Z"), after: nil, zone: zone)?.day, 20261101)
        XCTAssertNil(fall.due(at: date("2026-11-01T06:05:00Z"), after: 20261101, zone: zone))
        XCTAssertEqual(fall.timing(for: 20261101, at: date("2026-11-01T06:05:01Z"), zone: zone), .expired)
        XCTAssertNil(fall.due(at: date("2026-11-01T05:05:00Z"), after: nil, zone: utc))
    }

    func testUpdateAtLimitAndNoBackfill() throws {
        var library = RoomLibrary()
        func schedule(_ name: String) throws -> PanelNotice {
            try PanelNotice(["name": name, "request": "agenda", "time": "10:00"],
                            at: date("2026-01-04T09:51:00Z"))
        }
        for n in 0..<8 { try library.put(schedule("news\(n)")) }
        let revised = try schedule("news0")
        try library.put(revised)
        XCTAssertThrowsError(try library.put(schedule("extra")))
        XCTAssertFalse(library.claim(revised, at: date("2026-01-04T09:55:00Z"), zone: utc))
        XCTAssertTrue(library.claim(revised, at: date("2026-01-05T09:50:15Z"), zone: utc))
        try library.removeNotice("news0")
        XCTAssertFalse(library.claim(revised, at: date("2026-01-06T09:50:15Z"), zone: utc))
        XCTAssertThrowsError(try library.removeNotice("news0"))
        XCTAssertThrowsError(try PanelNotice(["name": "a", "time": "12:00", "request": "list", "days": "Moody"],
                                            at: .now))
    }
}
