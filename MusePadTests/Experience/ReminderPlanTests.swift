import XCTest
@testable import MusePad

final class ReminderPlanTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    func testDefaultsDistinctGrantsAndLocalHourSurviveRoundTrip() throws {
        var choices = RoomReminderChoices()
        XCTAssertFalse(choices.enabled)
        XCTAssertEqual(choices.hour, 3)
        XCTAssertTrue(RoomReminder.plan(choices, end: now.addingTimeInterval(5),
                                        preparations: [now.addingTimeInterval(10)], now: now).isEmpty)
        choices.set(.release, enabled: true)
        let receipt = try XCTUnwrap(choices[.release])
        for hour in 0..<24 {
            choices.chooseHour(hour)
            XCTAssertEqual(RoomReminder.plan(choices, end: nil, preparations: [], now: now).map(\.trigger),
                           [.daily(hour)])
        }
        XCTAssertNotEqual(receipt, choices[.release])
        choices.chooseHour(-1)
        choices.chooseHour(24)
        choices.set(.release, enabled: false)
        let saved = try JSONEncoder().encode(choices)
        var restored = try JSONDecoder().decode(RoomReminderChoices.self, from: saved)
        XCTAssertEqual(restored, choices)
        XCTAssertEqual(restored.hour, 23)
        XCTAssertFalse(restored.enabled)
        restored.set(.release, enabled: true)
        XCTAssertNotEqual(restored[.release], receipt)
        XCTAssertNil(restored[.timer])
        XCTAssertNil(restored[.preparation])
        restored.revokeAll()
        XCTAssertFalse(restored.enabled)
        XCTAssertEqual(restored.hour, 23)
    }

    func testBoundedPlanPreservesTimerAndDailyReminderBeforeFutureDistinctSlots() {
        var choices = RoomReminderChoices()
        RoomReminderKind.allCases.forEach { choices.set($0, enabled: true) }
        let times = (-2...85).reversed().map { now.addingTimeInterval(Double($0)) }
        let end = now.addingTimeInterval(60)
        let plan = RoomReminder.plan(choices, end: end, preparations: times + times, now: now)
        XCTAssertEqual(plan.count, 58)
        XCTAssertEqual(Set(plan.map(\.id)), RoomReminder.identifiers)
        XCTAssertEqual(plan.prefix(2).map(\.trigger), [.once(end), .daily(3)])
        XCTAssertEqual(plan.dropFirst(2).map(\.trigger),
                       (1...56).map { RoomReminder.Trigger.once(now.addingTimeInterval(Double($0))) })
        choices.set(.release, enabled: false)
        XCTAssertTrue(RoomReminder.plan(choices, end: now, preparations: [now], now: now).isEmpty)
        choices.set(.preparation, enabled: false)
        XCTAssertTrue(RoomReminder.plan(choices, end: nil, preparations: [end], now: now).isEmpty)
    }

    func testTapsCannotAuthorizeNewOrExpiredOperations() throws {
        var choices = RoomReminderChoices()
        RoomReminderKind.allCases.forEach { choices.set($0, enabled: true) }
        let end = now.addingTimeInterval(60)
        let plan = RoomReminder.plan(choices, end: end, preparations: [end], now: now)
        let timer = try XCTUnwrap(plan.first { $0.kind == .timer })
        let release = try XCTUnwrap(plan.first { $0.kind == .release })
        let preparation = try XCTUnwrap(plan.first { $0.kind == .preparation })
        func target(_ item: RoomReminder, _ date: Date, _ currentEnd: Date?) -> RoomReminderKind? {
            RoomReminder.destination(id: item.id, receipt: item.receipt, delivered: end,
                                     at: date, choices: choices, end: currentEnd)
        }
        XCTAssertEqual(target(timer, end, end), .timer)
        XCTAssertEqual(target(release, end, nil), .release)
        XCTAssertNil(target(preparation, end, end))
        XCTAssertNil(target(release, now, end))
        XCTAssertNil(target(timer, end.addingTimeInterval(3601), end))
        XCTAssertNil(target(timer, end, nil))
        XCTAssertNil(target(timer, end, end.addingTimeInterval(5)))
        choices.chooseHour(8)
        XCTAssertNil(target(release, end, nil))
        choices.renewTimer()
        XCTAssertNil(target(timer, end, end))
        let renewed = choices[.timer]
        choices.set(.timer, enabled: false)
        choices.set(.timer, enabled: true)
        XCTAssertNotEqual(renewed, choices[.timer])
    }

    func testPreparationReusesDisplayDayWithoutClaimingIt() throws {
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let formatter = ISO8601DateFormatter()
        let sunday = try XCTUnwrap(formatter.date(from: "2026-01-04T23:54:00Z"))
        var library = RoomLibrary()
        for key in ["one", "two"] {
            try library.put(PanelNotice(["name": key, "request": "test", "days": "Mon", "time": "00:05"],
                                        at: sunday))
        }
        let trigger = sunday.addingTimeInterval(60)
        XCTAssertEqual(library.preparationTimes(after: sunday, zone: zone), [trigger])
        XCTAssertTrue(library.attempted.isEmpty)
        XCTAssertEqual(library.preparationTimes(after: trigger, zone: zone),
                       [trigger.addingTimeInterval(7 * 86_400)])
        library.attempted = ["one": 20260105, "two": 20260105]
        XCTAssertTrue(library.preparationTimes(after: sunday, zone: zone).isEmpty)
        let late = try PanelNotice(["name": "late", "request": "test", "days": "Mon", "time": "00:05"],
                                   at: trigger.addingTimeInterval(1))
        XCTAssertTrue(late.upcomingPreparationTimes(after: sunday, lastDay: nil, zone: zone).isEmpty)
    }

    func testPreparationAcrossSeasonalClockChangesMatchesDispatchExactly() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let formatter = ISO8601DateFormatter()
        for (before, time, expected) in [
            ("2026-03-08T05:00:00Z", "02:30", "2026-03-08T06:50:00Z"),
            ("2026-11-01T04:00:00Z", "01:30", "2026-11-01T05:20:00Z")
        ] {
            let start = try XCTUnwrap(formatter.date(from: before))
            let first = try XCTUnwrap(formatter.date(from: expected))
            let notice = try PanelNotice(["name": "panel", "request": "test", "time": time, "days": "Sun"],
                                         at: start)
            let dates = notice.upcomingPreparationTimes(after: start, lastDay: nil, zone: zone)
            XCTAssertEqual(dates, [first])
            XCTAssertEqual(notice.due(at: first, after: nil, zone: zone)?.trigger, first)
        }
    }
}
