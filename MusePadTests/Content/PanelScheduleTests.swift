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
        XCTAssertEqual(notice.days, "mon")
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

    func testEveryWeekdayRoundTripsThroughEditorAndAutomaticInstruction() throws {
        let names = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
        let labels = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
        let display = date("2026-01-05T00:05:00Z")
        let created = date("2026-01-02T23:55:00Z")
        for (index, name) in names.enumerated() {
            let iso = index + 1
            let entry = PanelNotice.dayList([iso])
            XCTAssertEqual(entry, labels[index])
            let fields: RoomCommand.Object = ["name": "tomorrow", "request": "weather", "time": "00:05",
                                               "days": "  \(name.uppercased()),   \(entry)\t \(name) "]
            let notice = try PanelNotice(fields, at: created)
            XCTAssertEqual(notice.weekdays, [iso])
            XCTAssertEqual(notice.summary["days"] as? String, entry)
            let day = display.addingTimeInterval(TimeInterval(index) * 86400)
            let trigger = day.addingTimeInterval(-600)
            XCTAssertEqual(notice.due(at: trigger, after: nil, zone: utc)?.day, 20260105 + index)
            XCTAssertNil(notice.due(at: trigger.addingTimeInterval(-86400), after: nil, zone: utc))
            for language in ["en_US", "ja_JP", "zh_Hans_CN", "zh_Hant_TW"] {
                let locale = Locale(identifier: language)
                let label = DateFormatter()
                label.locale = locale
                label.timeZone = utc
                label.dateFormat = "EEEE"
                XCTAssertEqual(PanelNotice.weekday(iso, locale: locale), label.string(from: day))
                XCTAssertFalse(PanelNotice.weekday(iso, short: true, locale: locale).isEmpty)
                let civil = try RoomMinute("00:05")
                let expected = DateFormatter()
                expected.locale = locale
                expected.timeZone = utc
                expected.timeStyle = .short
                XCTAssertEqual(civil.localized(locale), expected.string(from: day))
            }
        }
        var daily: RoomCommand.Object = ["name": "daily", "request": "weather", "time": "00:05"]
        let all = try PanelNotice(daily, at: created)
        XCTAssertEqual(all.summary["days"] as? String, "")
        for offset in 0...6 {
            XCTAssertNotNil(all.due(at: display.addingTimeInterval(TimeInterval(offset) * 86400), after: nil, zone: utc))
        }
        daily["days"] = "sun,Tue , MoN, Tuesday "
        XCTAssertEqual(try PanelNotice(daily, at: created).summary["days"] as? String, "mon,tue,sun")
    }

    func testDamagedScheduleRowsDoNotHideGoodRowsOrLoseClosedDays() throws {
        var library = RoomLibrary()
        let created = date("2026-01-01T00:00:00Z")
        for name in ["first", "broken", "last"] {
            try library.put(PanelNotice(["name": name, "request": "weather", "time": "00:05"], at: created))
        }
        library.attempted["first"] = 20260105
        let raw = try PropertyListEncoder().encode(library)
        var body = try XCTUnwrap(PropertyListSerialization.propertyList(from: raw, format: nil) as? [String: Any])
        let rows = try XCTUnwrap(body["notices"] as? [[String: Any]])
        var wrongDay = rows[1]
        wrongDay["weekdays"] = [-1, 9]
        var wrongTime = rows[1]
        wrongTime["span"] = ["from": ["minutes": 1440], "to": ["minutes": 1450]]
        let invalid: [Any] = ["not a record", ["weekdays": [1]], wrongDay, wrongTime]
        for row in invalid {
            body["notices"] = [rows[0], row, rows[2]] as [Any]
            let data = try PropertyListSerialization.data(fromPropertyList: body, format: .binary, options: 0)
            let saved = try PropertyListDecoder().decode(RoomLibrary.self, from: data)
            XCTAssertEqual(saved.notices.map(\.name), ["first", "last"])
            XCTAssertEqual(saved.attempted, ["first": 20260105])
            XCTAssertNil(saved.pendingNotices)
        }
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

extension PanelScheduleTests {
    private func noticeLedger() throws -> RoomLibrary {
        var library = RoomLibrary()
        library.memo = "Local memo"
        library.deviceChat = UUID()
        let created = date("2026-01-01T00:00:00Z")
        for name in ["accepted", "damaged", "waiting", "fresh"] {
            let notice = try PanelNotice(["name": name, "request": "weather", "time": "00:05"], at: created)
            try library.put(notice)
            if name == "fresh" { continue }
            library.attempted[name] = 20260105
            if name == "accepted" { continue }
            library.setPending(PendingNotice(revision: notice.id, day: 20260105, previous: 20260104,
                                             attempts: 1, retryAfter: date("2026-01-04T23:55:30Z")), for: name)
        }
        return library
    }

    /// Exercise the real binary archive representation and a second, clean
    /// save/load. A decision lost on the next save would permit a duplicate.
    private func reloadLedger(_ original: RoomLibrary,
                              changing edit: (inout [String: Any]) throws -> Void) throws -> RoomLibrary {
        let data = try PropertyListEncoder().encode(original)
        var fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        try edit(&fields)
        let damaged = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        let loaded = try PropertyListDecoder().decode(RoomLibrary.self, from: damaged)
        let rewritten = try PropertyListEncoder().encode(loaded)
        let again = try PropertyListDecoder().decode(RoomLibrary.self, from: rewritten)
        XCTAssertEqual(again, loaded)
        XCTAssertEqual(again.memo, original.memo)
        XCTAssertEqual(again.deviceChat, original.deviceChat)
        return again
    }

    func testOldNoticeDeadlinesAndDeviceRestartPreserveOnlyTheOriginalRetryBudget() throws {
        var library = try noticeLedger()
        let old = try XCTUnwrap(library.pendingNotices?["waiting"])
        let wall = old.retryAfter.addingTimeInterval(-30)
        let migrated = old.restored(at: .init(wall: wall, elapsed: 10))
        XCTAssertFalse(migrated.ready(at: .init(wall: wall.addingTimeInterval(3600), elapsed: 15)))
        library.setPending(migrated, for: "waiting")
        let reloaded = try reloadLedger(library) { _ in }
        let stored = try XCTUnwrap(reloaded.pendingNotices?["waiting"])
        XCTAssertTrue(stored.ready(at: .init(wall: wall.addingTimeInterval(-3600), elapsed: 40)))
        let reboot = stored.restored(at: .init(wall: wall, elapsed: 5))
        XCTAssertFalse(reboot.ready(at: .init(wall: wall, elapsed: 29)))
        XCTAssertTrue(reboot.ready(at: .init(wall: wall, elapsed: 30)))
        XCTAssertEqual(reboot.revision, old.revision)
        XCTAssertEqual(reboot.day, old.day)
        XCTAssertEqual(reboot.previous, old.previous)
        XCTAssertEqual(reboot.attempts, old.attempts)
        XCTAssertNil(reloaded.pendingNotices?["accepted"])
        let rollback = old.restored(at: .init(wall: wall.addingTimeInterval(-86400), elapsed: 60))
        XCTAssertFalse(rollback.ready(at: .init(wall: wall, elapsed: 3659)))
        XCTAssertTrue(rollback.ready(at: .init(wall: wall, elapsed: 3660)))
        XCTAssertTrue(old.ready(at: .init(wall: old.retryAfter, elapsed: 1)))
    }

    func testInvalidStoredRetryIntervalClosesOnlyItsOwnReservation() throws {
        let library = try noticeLedger()
        for invalid in [LinkCooldown(start: -1, duration: 30), LinkCooldown(start: 10, duration: 3601),
                        LinkCooldown(start: 10, duration: 0)] {
            var damaged = library
            damaged.pendingNotices?["damaged"]?.serviceDelay = invalid
            let saved = try reloadLedger(damaged) { _ in }
            XCTAssertNil(saved.pendingNotices?["damaged"])
            XCTAssertEqual(saved.attempted["damaged"], 20260105)
            XCTAssertEqual(saved.pendingNotices?["waiting"], library.pendingNotices?["waiting"])
            XCTAssertNil(saved.pendingNotices?["accepted"])
        }
    }

    func testInvalidClosedDayCannotReopenAReservationOrDisableItsNeighbors() throws {
        let old = try noticeLedger()
        let invalid: [Any] = ["20260105", -1, 0, 20260229, 20260431, 20261301, Int.max, ["bad": 1]]
        for value in invalid {
            var saved = try reloadLedger(old) { fields in
                var days = try XCTUnwrap(fields["attempted"] as? [String: Any])
                days["damaged"] = value
                fields["attempted"] = days
            }
            XCTAssertEqual(saved.notices.map(\.name), ["accepted", "waiting", "fresh"])
            XCTAssertEqual(saved.attempted, ["accepted": 20260105, "waiting": 20260105])
            XCTAssertNil(saved.pendingNotices?["damaged"])
            XCTAssertEqual(saved.pendingNotices?["waiting"], old.pendingNotices?["waiting"])
            let when = date("2026-01-04T23:55:00Z")
            XCTAssertFalse(saved.claim(old.notices[0], at: when, zone: utc))
            XCTAssertFalse(saved.claim(old.notices[1], at: when, zone: utc))
            XCTAssertTrue(saved.claim(old.notices[3], at: when, zone: utc))
        }
    }

    func testMissingOrMalformedRetryProofKeepsTheDayClosedAndOtherRetryIntact() throws {
        let old = try noticeLedger()
        let damaged = old.notices[1]
        let changes: [(String, Any)] = [
            ("attempts", "one"), ("attempts", 3), ("attempts", -1), ("previous", 20251307),
            ("day", 20251035), ("revision", UUID().uuidString), ("retryAfter", "not a date")
        ]
        for (field, value) in changes {
            var saved = try reloadLedger(old) { fields in
                var rows = try XCTUnwrap(fields["pendingNotices"] as? [String: Any])
                var broken = try XCTUnwrap(rows["damaged"] as? [String: Any])
                broken[field] = value
                rows["damaged"] = broken
                fields["pendingNotices"] = rows
            }
            XCTAssertEqual(saved.notices, old.notices)
            XCTAssertEqual(saved.attempted, old.attempted)
            XCTAssertNil(saved.pendingNotices?["damaged"])
            XCTAssertEqual(saved.pendingNotices?["waiting"], old.pendingNotices?["waiting"])
            let when = date("2026-01-04T23:55:00Z")
            XCTAssertFalse(saved.claim(damaged, at: when, zone: utc))
            let replacement = try PanelNotice(["name": "damaged", "request": "updated", "time": "00:05"],
                                              at: date("2026-01-01T00:00:00Z"))
            try saved.put(replacement)
            XCTAssertFalse(saved.claim(replacement, at: when, zone: utc))
            XCTAssertTrue(saved.claim(replacement, at: date("2026-01-05T23:55:00Z"), zone: utc))
        }
    }

    func testLegacyLedgerAndEarlyClockRollbackRequirePositiveRetryEvidence() throws {
        var old = try noticeLedger()
        let legacy = try reloadLedger(old) { $0.removeValue(forKey: "pendingNotices") }
        XCTAssertEqual(legacy.attempted, old.attempted)
        XCTAssertEqual(legacy.notices, old.notices)
        XCTAssertNil(legacy.pendingNotices)
        let notice = old.notices[1]
        for previous: Int? in [nil, 20260104] {
            old.attempted["damaged"] = previous
            let unsubmitted = PendingNotice(revision: notice.id, day: 20260105, previous: previous, attempts: 0,
                                            retryAfter: date("2026-01-04T23:00:00Z"))
            old.setPending(unsubmitted, for: "damaged")
            let valid = try reloadLedger(old) { _ in }
            XCTAssertEqual(valid.pendingNotices?["damaged"], unsubmitted)
            XCTAssertEqual(valid.attempted["damaged"], previous)
            let damaged = try reloadLedger(old) { fields in
                var rows = try XCTUnwrap(fields["pendingNotices"] as? [String: Any])
                rows["damaged"] = ["day": 20260105]
                fields["pendingNotices"] = rows
            }
            XCTAssertEqual(damaged.attempted["damaged"], 20260105)
            XCTAssertNil(damaged.pendingNotices?["damaged"])
            XCTAssertEqual(damaged.pendingNotices?["waiting"], old.pendingNotices?["waiting"])
        }
        old.attempted["damaged"] = nil
        let unknown = try reloadLedger(old) { fields in
            var rows = try XCTUnwrap(fields["pendingNotices"] as? [String: Any])
            rows["damaged"] = "unreadable"
            fields["pendingNotices"] = rows
        }
        XCTAssertEqual(unknown.notices.map(\.name), ["accepted", "waiting", "fresh"])
        XCTAssertNil(unknown.pendingNotices?["damaged"])
        let noLedger = try reloadLedger(old) { $0.removeValue(forKey: "attempted") }
        XCTAssertTrue(noLedger.notices.isEmpty)
        XCTAssertNil(noLedger.pendingNotices)
    }
}
