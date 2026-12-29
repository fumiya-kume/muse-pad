import XCTest
@testable import MuseRooms

final class RoomModelTests: XCTestCase {
    private func arguments(_ value: [String: Any]) -> RoomArguments { RoomArguments(values: value) }

    func testVMPathsNamesAndWidgetWords() throws {
        XCTAssertEqual(try arguments(["name": "  TAKE_1 "]).name(), "take_1")
        for name in ["", "夜", "../x", String(repeating: "x", count: 33)] {
            XCTAssertThrowsError(try arguments(["name": name]).name())
        }
        for path in ["../outside.jpg", "/workspace/a/../b", "file:///x", "https://example.org/abc", "a\0file"] {
            XCTAssertThrowsError(try arguments(["path": path]).path())
        }
        XCTAssertEqual(try arguments(["path": "sandbox:///workspace/京都.png"]).path(), "sandbox:///workspace/京都.png")
        let words = try arguments(["words": ["雨", " 雨 ", "", "傘", "嵐", "予報", "天気", "明日"]]).words()
        XCTAssertEqual(words, ["雨", "傘", "嵐", "予報", "天気"])
    }

    func testNightWindowAndClockInput() throws {
        for raw in ["24:00", "12:60", "00:0", "6:03:00", "-1:05", "3", "03:４０"] {
            XCTAssertNil(RoomTime(raw))
        }
        XCTAssertEqual(RoomTime("6:00")?.description, "06:00")
        XCTAssertEqual(RoomTime("18:00")?.night, true)
        XCTAssertEqual(RoomTime("05:59")?.night, true)
        XCTAssertEqual(RoomTime("06:00")?.night, false)
        XCTAssertEqual(RoomTime("17:59")?.night, false)
        let night = try XCTUnwrap(RoomWindow.parse(arguments(["from": "23:30", "to": "01:05"])))
        for (raw, expected) in [("23:29", false), ("23:30", true), ("0:00", true), ("01:05", false)] {
            XCTAssertEqual(night.contains(try XCTUnwrap(RoomTime(raw))), expected)
        }
        XCTAssertThrowsError(try RoomWindow.parse(arguments(["from": "07:00"])))
    }

    func testNightSceneFreshnessAndClipNames() {
        let date = Date()
        let old = RoomAsset(id: UUID(), format: .mp4, updated: date)
        let new = RoomAsset(id: UUID(), format: .jpg, updated: date.addingTimeInterval(1))
        var room = RoomLibrary()
        room.night = old
        XCTAssertEqual(room.scene(night: false), old)
        room.day = new
        XCTAssertEqual(room.scene(night: true), new)
        room.day = old
        room.night = new
        XCTAssertEqual(room.scene(night: true), new)
        room.actions = ["think": old, "think-night": new, "bow": old]
        XCTAssertEqual(room.action("working", night: false), old)
        XCTAssertEqual(room.action("thinking", night: true), new)
        XCTAssertEqual(room.action("bow", night: true), old)
        XCTAssertNil(room.action("wave", night: true))
        XCTAssertEqual(RoomLibrary.canonicalAction("waking-night"), "connect-night")
        XCTAssertTrue(RoomDisk.panorama(width: 2048, height: 1024))
        XCTAssertTrue(RoomDisk.panorama(width: 1440, height: 480))
        XCTAssertFalse(RoomDisk.panorama(width: 300, height: 500))
    }

    func testNoticeAtMidnightTracksTheWeekdayWhoseWidgetWillShow() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        func at(_ day: Int, _ hour: Int, _ minute: Int) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute)))
        }
        var note = try RoomNotice(arguments(["name": "news", "request": "weather", "time": "00:05", "days": "mon,wed"]))
        XCTAssertEqual(note.asksAt, "23:55")
        XCTAssertEqual(note.until, "03:05")
        XCTAssertNil(note.dueDay(at: try at(27, 23, 54), calendar: calendar))
        let showing = try XCTUnwrap(note.dueDay(at: try at(27, 23, 55), calendar: calendar))
        XCTAssertEqual(note.dueDay(at: try at(28, 0, 40), calendar: calendar), showing)
        XCTAssertNil(note.dueDay(at: try at(28, 0, 56), calendar: calendar))
        XCTAssertNil(note.dueDay(at: try at(29, 0, 4), calendar: calendar))
        note.lastRun = showing
        XCTAssertNil(note.dueDay(at: try at(28, 0, 1), calendar: calendar))
        XCTAssertNotNil(note.dueDay(at: try at(29, 23, 55), calendar: calendar))
    }

    func testPermissionsArePerWidgetPerRevisionAndExactTLSHost() throws {
        let names = try RoomWidgetHosts.parse(["https://DATA.example.org/path", "data.example.org", "other.example.org"])
        XCTAssertEqual(names, ["data.example.org", "other.example.org"])
        var policy = RoomWidgetHosts(names)
        let url = try XCTUnwrap(URL(string: "https://data.example.org/day"))
        XCTAssertFalse(policy.permits(url))
        policy.set(.once, for: [names[0]])
        policy.set(.always, for: [names[1]])
        XCTAssertTrue(policy.permits(url))
        for blocked in ["http://data.example.org", "https://a.data.example.org", "https://data.example.org:8088",
                        "https://data.example.org.evildomain.org", "https://u@data.example.org"] {
            XCTAssertFalse(policy.permits(try XCTUnwrap(URL(string: blocked))))
        }
        let renewed = RoomWidgetHosts(names, previous: policy)
        XCTAssertEqual(renewed.allowed, ["other.example.org"])
        XCTAssertEqual(renewed.pending, ["data.example.org"])
        XCTAssertEqual(RoomWidgetHosts(names).allowed, [])
        for invalid in ["localhost", "office.local", "123.3.2.1", "router.lan", "[::1]", "a..org", "*.example.com"] {
            XCTAssertThrowsError(try RoomWidgetHosts.parse([invalid]))
        }
    }

    // In-memory Python zipfile fixture, two tiny files stored under a single folder.
    private let sample = "UEsDBBQAAAAAAAAAIQCUq85dEAAAABAAAAAPAAAAY2FyZC9pbmRleC5odG1sPGgxPldlbGNvbWU8L2gxPlBLAwQUAAAAAAAAACEArGHLhhAAAAAQAAAADgAAAGNhcmQvZGF0YS5qc29ueyJjaXR5IjoiS3lvdG8ifVBLAQIUAxQAAAAAAAAAIQCUq85dEAAAABAAAAAPAAAAAAAAAAAAAACAAQAAAABjYXJkL2luZGV4Lmh0bWxQSwECFAMUAAAAAAAAACEArGHLhhAAAAAQAAAADgAAAAAAAAAAAAAAgAE9AAAAY2FyZC9kYXRhLmpzb25QSwUGAAAAAAIAAgB5AAAAeQAAAAAA"

    func testZipRejectsTraversalCorruptionTruncationAndLargeDeclarations() throws {
        let data = try XCTUnwrap(Data(base64Encoded: sample))
        let contents = try RoomArchive(data).read()
        XCTAssertEqual(contents["index.html"], Data("<h1>Welcome</h1>".utf8))
        XCTAssertEqual(contents.count, 2)
        for end in 0..<data.count {
            XCTAssertThrowsError(try RoomArchive(data.prefix(end)).read())
        }
        var changed = data
        changed[47] ^= 1
        XCTAssertThrowsError(try RoomArchive(changed).read())
        changed = data
        for offset in [30, 121 + 46] { changed.replaceSubrange(offset..<(offset + 5), with: "../a/".utf8) }
        XCTAssertThrowsError(try RoomArchive(changed).read())
        changed = data
        changed[121 + 27] = 1
        XCTAssertThrowsError(try RoomArchive(changed).read())
    }

    #if canImport(Compression)
    func testCompressedWidgetArchive() throws {
        let deflated = "UEsDBBQAAAAIAAAAIQCUq85dEAAAABAAAAAPAAAAY2FyZC9pbmRleC5odG1ss8kwtAtPzUnOz0210QeyAVBLAwQUAAAACAAAACEArGHLhhIAAAAQAAAADgAAAGNhcmQvZGF0YS5qc29uq1ZKziypVLJS8q7ML8lXqgUAUEsBAhQDFAAAAAgAAAAhAJSrzl0QAAAAEAAAAA8AAAAAAAAAAAAAAIABAAAAAGNhcmQvaW5kZXguaHRtbFBLAQIUAxQAAAAIAAAAIQCsYcuGEgAAABAAAAAOAAAAAAAAAAAAAACAAT0AAABjYXJkL2RhdGEuanNvblBLBQYAAAAAAgACAHkAAAB7AAAAAAA="
        let contents = try RoomArchive(XCTUnwrap(Data(base64Encoded: deflated))).read()
        XCTAssertEqual(contents["data.json"], Data(#"{"city":"Kyoto"}"#.utf8))
    }
    #endif
}
