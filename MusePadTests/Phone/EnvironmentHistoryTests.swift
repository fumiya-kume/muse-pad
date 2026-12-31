import Foundation
import XCTest
@testable import MusePad

final class EnvironmentHistoryTests: XCTestCase {
    private let base = ISO8601DateFormatter().date(from: "2026-02-13T21:05:00Z")!
    private let utc = TimeZone(secondsFromGMT: 0)!

    func testOperationsAcceptNoArgumentsAndKeepBothCategoriesSeparate() throws {
        let spec: [(String, PhoneOperation, PhoneScope)] = [
            ("light.now", .lightNow, .light), ("light.log", .lightLog, .light),
            ("phone.nearby", .nearby, .proximity), ("phone.nearby_log", .nearbyLog, .proximity)
        ]
        for (name, operation, category) in spec {
            XCTAssertEqual(try PhoneOperation.parse(name, [:]), operation)
            XCTAssertThrowsError(try PhoneOperation.parse(name, ["limit": 1]))
            XCTAssertEqual(operation.readScope, category)
            XCTAssertNil(operation.unavailable)
        }
        var permissions = PhonePermissions()
        permissions.record(.ongoing, for: .light)
        permissions.record(.declined, for: .proximity)
        XCTAssertEqual(permissions[.light], .ongoing)
        XCTAssertEqual(permissions[.proximity], .blocked)
        for scope: PhoneScope in [.notifications, .contacts, .calls] {
            XCTAssertEqual(permissions[scope], .ask)
        }
    }

    func testUnansweredRadioReadCannotBlockNextWindowOrChangeItsMedianWhenLate() throws {
        for late in [true, false] {
            var reads = PhoneSignalReads()
            let first = UUID()
            XCTAssertEqual(reads.begin(first), .primary)
            XCTAssertTrue(reads.request(first))
            for _ in 0..<4 { XCTAssertFalse(reads.request(first)) }
            XCTAssertEqual(PhoneRange.measure(reads.samples, previous: nil), .unknown)
            reads.end(first)

            let next = UUID()
            let source = try XCTUnwrap(reads.begin(next))
            XCTAssertEqual(source, .isolated(next))
            XCTAssertNil(reads.begin(UUID()))
            XCTAssertTrue(reads.request(next))
            if late { reads.receive(-25, from: .primary) }
            XCTAssertTrue(reads.samples.isEmpty)
            XCTAssertFalse(reads.request(next))
            reads.receive(-80, from: source)
            for value in [-73, -51] {
                XCTAssertTrue(reads.request(next))
                reads.receive(value, from: source)
            }
            let measurement = PhoneRange.measure(reads.samples, previous: nil)
            XCTAssertEqual(measurement.owner, .farther)
            XCTAssertEqual(measurement.signal, -73)
            reads.end(next)
            let following = UUID()
            XCTAssertEqual(reads.begin(following), late ? .primary : .isolated(following))
            XCTAssertTrue(reads.request(following))
        }
    }

    func testCancelledRecoveryReadAndErrorDoNotSupplyANewSignal() throws {
        var reads = PhoneSignalReads()
        let original = UUID()
        XCTAssertEqual(reads.begin(original), .primary)
        XCTAssertTrue(reads.request(original))
        reads.end(original)
        let cancelled = UUID()
        let oldSource = try XCTUnwrap(reads.begin(cancelled))
        XCTAssertTrue(reads.request(cancelled))
        reads.end(cancelled)
        let current = UUID()
        let source = try XCTUnwrap(reads.begin(current))
        XCTAssertNotEqual(source, oldSource)
        XCTAssertTrue(reads.request(current))
        reads.receive(-20, from: oldSource)
        reads.receive(-30, from: .primary)
        reads.end(cancelled)
        XCTAssertTrue(reads.samples.isEmpty)
        reads.receive(nil, from: source)
        XCTAssertTrue(reads.request(current))
        reads.receive(-78, from: source)
        XCTAssertTrue(reads.request(current))
        reads.receive(-79, from: source)
        XCTAssertEqual(PhoneRange.measure(reads.samples, previous: .beside), .unknown)
        reads.end(current)
        XCTAssertTrue(reads.samples.isEmpty)
        XCTAssertEqual(reads.begin(UUID()), .primary)
    }

    func testMedianBandsHysteresisAndMissingSamples() {
        let limits: [(Int, PhoneRange.Band)] = [(-50, .beside), (-51, .near), (-72, .near), (-73, .farther)]
        for (level, expected) in limits {
            let value = PhoneRange.measure([-120, level, level, -1, level], previous: nil)
            XCTAssertEqual(value.owner, expected)
            XCTAssertEqual(value.result["signal_dbm"] as? Int, level)
            XCTAssertNotNil(value.result["distance"])
        }
        XCTAssertEqual(PhoneRange.measure([-90, -51, -50, -40], previous: nil).signal, -51)
        for band: PhoneRange.Band in [.beside, .near, .farther] {
            let edge = band == .beside ? -52 : (band == .near ? -48 : -70)
            XCTAssertEqual(PhoneRange.measure([edge, edge, edge], previous: band).owner, band)
            XCTAssertEqual(PhoneRange.measure([127, -130, -48, -45, 0], previous: band), .unknown)
        }
        XCTAssertEqual(PhoneRange.measure([-75, -75, -75], previous: .near).owner, .farther)
        for value in [PhoneRange.away, .unknown, .unavailable] {
            XCTAssertEqual(Set(value.result.keys), ["owner", "note"])
            XCTAssertFalse(value.close)
        }
        let light = EnvironmentEntry(time: base, screen: 0, range: .away).lightResult
        XCTAssertTrue(light["light_lux"] is NSNull)
        XCTAssertEqual(light["screen_percent"] as? Int, 0)
        XCTAssertTrue(EnvironmentEntry(time: base, screen: nil, range: nil).lightResult["screen_percent"] is NSNull)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(light))
    }

    func testLogsHaveLocalizedTimesAndOnlyTheRequestedColumnsAndDay() throws {
        var history = EnvironmentHistory()
        let entries: [PhoneRange] = [.unavailable, .away, .unknown, .measure([-35, -70, -50], previous: nil)]
        for (index, range) in entries.enumerated() {
            let time = base.addingTimeInterval(Double(index * 600))
            let screen: Int? = index == 1 ? nil : index * 20
            history.record(.init(time: time, screen: screen, range: range), now: time)
        }
        let now = base.addingTimeInterval(1800)
        let light = history.result(at: now, logging: true, proximity: false, zone: utc)
        XCTAssertEqual(light["count"] as? Int, 4)
        XCTAssertEqual(light["csv"] as? String,
                       "time,light_lux,screen_percent\n02-13 21:05,,0\n02-13 21:15,,\n02-13 21:25,,40\n02-13 21:35,,60")
        let local = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3600))
        let nearby = history.result(at: now, logging: true, proximity: true, zone: local)
        XCTAssertEqual(nearby["count"] as? Int, 3)
        XCTAssertEqual(nearby["csv"] as? String,
                       "time,owner,signal_dbm\n02-14 06:15,away,\n02-14 06:25,unknown,\n02-14 06:35,beside,-50")
        let empty = history.result(at: now.addingTimeInterval(86400), logging: true, proximity: true)
        XCTAssertEqual(empty["count"] as? Int, 0)
        XCTAssertEqual(empty["csv"] as? String, "time,owner,signal_dbm")
        for proximity in [false, true] {
            let off = history.result(at: now, logging: false, proximity: proximity)
            XCTAssertEqual(Set(off.keys), ["logging"])
            XCTAssertEqual(off["logging"] as? Bool, false)
        }
        let preserved = history
        for invalid in [Date(timeIntervalSince1970: 0), base.addingTimeInterval(-86400),
                        base.addingTimeInterval(86400 * 100), .distantFuture] {
            history.record(.init(time: invalid, screen: 92, range: .away), now: invalid)
            history.record(.init(time: invalid, screen: 92, range: .away), now: now)
            XCTAssertEqual(history, preserved)
        }
        let tomorrow = base.addingTimeInterval(86400)
        history.record(.init(time: tomorrow, screen: 42, range: nil), now: tomorrow)
        XCTAssertEqual(history.rows.count, 4)
        XCTAssertEqual(history.rows.first?.time, base.addingTimeInterval(600))
    }
}

extension EnvironmentHistoryTests {
    func testShortStartupClockAdvanceCannotEvictEitherLogAtTheDayBoundary() throws {
        var original = EnvironmentHistory()
        for index in 0..<144 {
            let time = base.addingTimeInterval(Double(index * 600))
            let entry = EnvironmentEntry(time: time, lightLux: 12.34, screen: 35, range: .away)
            original.record(entry, now: time, stableClock: true, elapsed: 600)
        }
        let oldest = try XCTUnwrap(original.rows.first)
        let boundary = base.addingTimeInterval(EnvironmentHistory.day)
        XCTAssertEqual(original.rows.count, 144)

        // The last sample was at 23h50. A restart with the clock eight
        // minutes fast puts the first one-minute sample at 24h, although
        // it is really only 23h52. Also cover a one-minute error where
        // the incorrect entry is closer than the last correct sample.
        for advance in [480.0, 60.0] {
            var history = original
            let wrong = EnvironmentEntry(time: boundary, lightLux: 99, screen: 88, range: .unknown)
            history.record(wrong, now: boundary, stableClock: true, elapsed: 60)
            XCTAssertFalse(history.rows.contains(oldest))
            XCTAssertEqual(history.rows.last, wrong)
            let bytes = try PropertyListEncoder().encode(history)
            history = try PropertyListDecoder().decode(EnvironmentHistory.self, from: bytes)
            let corrected = boundary.addingTimeInterval(-advance)
            for nearby in [false, true] {
                XCTAssertFalse(history.visible(at: boundary, proximity: nearby).contains(oldest))
                XCTAssertEqual(history.visible(at: corrected, proximity: nearby), original.rows)
                let log = history.result(at: corrected, logging: true, proximity: nearby, zone: utc)
                XCTAssertEqual(log["count"] as? Int, 144)
                let csv = try XCTUnwrap(log["csv"] as? String)
                XCTAssertTrue(csv.contains(nearby ? "02-13 21:05,away," : "02-13 21:05,12.34,35"))
                XCTAssertFalse(csv.contains(nearby ? "unknown" : ",99,88"))
                XCTAssertEqual(Set(history.result(at: corrected, logging: false, proximity: nearby).keys), ["logging"])
            }
            var removed = history
            removed.removeIlluminance()
            let retained = removed.visible(at: corrected, proximity: false)
            XCTAssertEqual(retained.count, 144)
            XCTAssertTrue(retained.allSatisfy { $0.lightLux == nil && $0.screenPercent == 35 && $0.proximity == .away })

            // A stable observation on the corrected clock must keep the
            // original rows even if it is too soon to append another one.
            history.record(.init(time: corrected, screen: 40, range: .away), now: corrected,
                           stableClock: true, elapsed: 60)
            XCTAssertEqual(history.rows, original.rows)
            for nearby in [false, true] {
                let expired = history.visible(at: boundary, proximity: nearby)
                XCTAssertEqual(expired, Array(original.rows.dropFirst()))
                XCTAssertFalse(expired.contains(wrong))
            }
        }
    }

    func testObservedExpiryNeedsNoClockRecoveryEvenWhenTheReadEndsAtTheBoundary() throws {
        for elapsed in [600.0, 599.5] {
            var history = EnvironmentHistory()
            let oldest = EnvironmentEntry(time: base, lightLux: 0, screen: 0, range: .away)
            history.record(oldest, now: base)
            let boundary = base.addingTimeInterval(EnvironmentHistory.day)
            let previous = boundary.addingTimeInterval(-600)
            history.record(.init(time: previous, screen: 30, range: .unknown), now: previous)
            let measured = previous.addingTimeInterval(elapsed)
            history.record(.init(time: measured, screen: 40, range: .unknown), now: boundary,
                           stableClock: true, elapsed: elapsed)
            let saved = try JSONEncoder().encode(history)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
            XCTAssertNil(fields["prior"])
            XCTAssertEqual(history.rows.count, 2)
            for nearby in [false, true] {
                XCTAssertFalse(history.visible(at: previous, proximity: nearby).contains(oldest))
            }
        }
    }

    func testLargeStartupDateErrorCannotEvictTheExistingWindowOrBlockCorrectedMeasurements() throws {
        for direction in [-1.0, 1.0] {
            var history = EnvironmentHistory()
            let original = EnvironmentEntry(time: base, screen: 37, range: .away)
            history.record(original, now: base)
            let jumped = base.addingTimeInterval(direction * 30 * EnvironmentHistory.day)
            for offset in [60.0, 660, 1260] {
                let date = jumped.addingTimeInterval(offset)
                history.record(.init(time: date, screen: 80, range: .unknown), now: date,
                               stableClock: true, elapsed: offset == 60 ? 60 : 600)
            }
            let saved = try JSONEncoder().encode(history)
            history = try JSONDecoder().decode(EnvironmentHistory.self, from: saved)
            let returned = base.addingTimeInterval(1800)
            for nearby in [false, true] {
                XCTAssertEqual(history.visible(at: returned, proximity: nearby), [original])
                let csv = try XCTUnwrap(history.result(at: returned, logging: true, proximity: nearby,
                                                       zone: utc)["csv"] as? String)
                XCTAssertFalse(csv.contains(",80") || csv.contains("unknown"))
            }
            history.record(.init(time: returned, screen: 38, range: .unknown), now: returned,
                           stableClock: true, elapsed: 540)
            XCTAssertEqual(history.rows.map { $0.screenPercent }, [37, 38])
            XCTAssertTrue(history.visible(at: jumped.addingTimeInterval(1800), proximity: false).isEmpty)
        }
    }

    func testColdStartAfterNormalAbsenceProtectsTheNewDayAcrossFurtherClockErrors() throws {
        for direction in [-1.0, 1.0] {
            var history = EnvironmentHistory()
            history.record(.init(time: base, screen: 2, range: .unknown), now: base)
            let today = base.addingTimeInterval(2 * EnvironmentHistory.day)
            let valid = EnvironmentEntry(time: today, screen: 37, range: .away)
            history.record(valid, now: today, stableClock: true, elapsed: 60)
            let saved = try JSONEncoder().encode(history)
            XCTAssertNil((try JSONSerialization.jsonObject(with: saved) as? [String: Any])?["additional"])
            history = try JSONDecoder().decode(EnvironmentHistory.self, from: saved)

            for days in [30.0, 45.0] {
                let wrong = today.addingTimeInterval(direction * days * EnvironmentHistory.day)
                history.record(.init(time: wrong, screen: 89, range: .unknown), now: wrong,
                               stableClock: true, elapsed: 60)
                history = try JSONDecoder().decode(EnvironmentHistory.self, from: JSONEncoder().encode(history))
                XCTAssertEqual(history.visible(at: wrong, proximity: false).map { $0.screenPercent }, [89])
            }

            let fixed = today.addingTimeInterval(600)
            for nearby in [false, true] {
                XCTAssertEqual(history.visible(at: fixed, proximity: nearby), [valid])
            }
            history.record(.init(time: fixed, screen: 40, range: .away), now: fixed,
                           stableClock: true, elapsed: 480)
            XCTAssertEqual(history.rows.map { $0.screenPercent }, [37, 40])
            XCTAssertTrue(history.visible(at: base, proximity: false).isEmpty)
            XCTAssertTrue(history.visible(at: today.addingTimeInterval(direction * 30 * EnvironmentHistory.day),
                                          proximity: true).isEmpty)
        }
    }

    func testAStartupClockReturningToAnOlderDayCannotEraseTheCorrectDay() throws {
        for delay in [60.0, 600] {
            var history = EnvironmentHistory()
            let today = base.addingTimeInterval(2 * EnvironmentHistory.day)
            let valid = EnvironmentEntry(time: today, screen: 37, range: .away)
            history.record(.init(time: base, screen: 2, range: .unknown), now: base)
            history.record(valid, now: today, stableClock: true, elapsed: 60)
            // A later startup clock lands close to an older saved day.
            // Test both an early sample and one eligible for a new row.
            let wrong = base.addingTimeInterval(delay)
            history.record(.init(time: wrong, screen: 84, range: .unknown), now: wrong,
                           stableClock: true, elapsed: 60)
            history = try JSONDecoder().decode(EnvironmentHistory.self, from: JSONEncoder().encode(history))
            let fixed = today.addingTimeInterval(600)
            let saved = history
            for nearby in [false, true] {
                XCTAssertTrue(history.visible(at: fixed, proximity: nearby).isEmpty)
                XCTAssertEqual(history.result(at: fixed, logging: true, proximity: nearby)["count"] as? Int, 0)
            }
            history.record(.init(time: fixed, screen: 50, range: .away), now: fixed)
            history.record(.init(time: fixed, screen: nil, range: nil), now: fixed, stableClock: true, elapsed: 60)
            XCTAssertEqual(history, saved)
            let next = EnvironmentEntry(time: fixed, screen: 39, range: .unknown)
            history.record(next, now: fixed, stableClock: true, elapsed: 480)
            XCTAssertEqual(history.rows, [valid, next])
            for nearby in [false, true] {
                XCTAssertEqual(history.visible(at: fixed, proximity: nearby), [valid, next])
                XCTAssertTrue(history.visible(at: wrong, proximity: nearby).isEmpty)
            }
        }
    }

    func testRecoveryAfterASecondCorrectionHonorsObservedDayBoundaryAcrossRestart() throws {
        for age in [EnvironmentHistory.day - 1, EnvironmentHistory.day] {
            var history = EnvironmentHistory()
            let day = base.addingTimeInterval(2 * EnvironmentHistory.day)
            history.record(.init(time: base, screen: 10, range: .unknown), now: base)
            history.record(.init(time: day, screen: 37, range: .away), now: day, stableClock: true, elapsed: 60)
            let wrong = base.addingTimeInterval(600)
            history.record(.init(time: wrong, screen: 81, range: .unknown), now: wrong,
                           stableClock: true, elapsed: 60)
            history = try JSONDecoder().decode(EnvironmentHistory.self, from: JSONEncoder().encode(history))
            let fixed = day.addingTimeInterval(600)
            history.record(.init(time: fixed, screen: 39, range: .away), now: fixed,
                           stableClock: true, elapsed: age - 60)
            let expected = age < EnvironmentHistory.day ? [37, 39] : [39]
            XCTAssertEqual(history.visible(at: fixed, proximity: false).compactMap(\.screenPercent), expected)
            history = try JSONDecoder().decode(EnvironmentHistory.self, from: JSONEncoder().encode(history))
            let expired = fixed.addingTimeInterval(1)
            XCTAssertEqual(history.visible(at: expired, proximity: true).compactMap(\.screenPercent), [39])
            let next = fixed.addingTimeInterval(600)
            history.record(.init(time: next, screen: 42, range: .away), now: next, stableClock: true, elapsed: 600)
            XCTAssertEqual(history.rows.compactMap(\.screenPercent), [39, 42])
        }
    }

    func testRepeatedStartupClockChangesShareOneRecoveryRowLimit() throws {
        var history = EnvironmentHistory()
        for index in 0..<130 {
            let date = base.addingTimeInterval(Double(index * 600))
            history.record(.init(time: date, screen: 12, range: .away), now: date)
        }
        for offset in 1...80 {
            let date = base.addingTimeInterval(Double(offset * 2) * EnvironmentHistory.day)
            history.record(.init(time: date, screen: 72, range: .unknown), now: date,
                           stableClock: true, elapsed: 60)
            let data = try JSONEncoder().encode(history)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let first = try XCTUnwrap(object["prior"] as? [String: Any])
            let others = object["additional"] as? [[String: Any]] ?? []
            let stored = try ([first] + others).map { try XCTUnwrap($0["rows"] as? [Any]).count }
            XCTAssertLessThanOrEqual(stored.reduce(0, +), 150)
            XCTAssertLessThanOrEqual(history.rows.count, 150)
        }
        let anchor = base.addingTimeInterval(129 * 600)
        XCTAssertEqual(history.visible(at: anchor, proximity: false).count, 130)
        let newest = base.addingTimeInterval(158 * EnvironmentHistory.day)
        XCTAssertEqual(history.visible(at: newest, proximity: true).map { $0.screenPercent }, [72])

        // Exchange the large original window with one of the recent ones.
        // The same total limit includes every undisclosed candidate.
        for reference in [anchor, newest] {
            let date = reference.addingTimeInterval(600)
            history.record(.init(time: date, screen: 51, range: .away), now: date, stableClock: true, elapsed: 600)
            let data = try JSONEncoder().encode(history)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let first = try XCTUnwrap(object["prior"] as? [String: Any])
            let others = object["additional"] as? [[String: Any]] ?? []
            let stored = try ([first] + others).map { try XCTUnwrap($0["rows"] as? [Any]).count }
            XCTAssertLessThanOrEqual(stored.reduce(0, +), 150)
            XCTAssertEqual(history.rows.last?.screenPercent, 51)
        }
    }

    func testRecoveryAfterARealDayCannotReviveDisplacedReadings() {
        var history = EnvironmentHistory()
        for days in [0.0, 4.0, 8.0] {
            let day = base.addingTimeInterval(days * EnvironmentHistory.day)
            history.record(.init(time: day, screen: 42, range: .away), now: day, stableClock: true, elapsed: 60)
        }
        let end = base.addingTimeInterval(9 * EnvironmentHistory.day)
        history.record(.init(time: end, screen: 62, range: .away), now: end,
                       stableClock: true, elapsed: EnvironmentHistory.day)
        for days in [0.0, 4.0, 8.0] {
            let corrected = base.addingTimeInterval(days * EnvironmentHistory.day + 600)
            XCTAssertTrue(history.visible(at: corrected, proximity: false).isEmpty)
        }
        XCTAssertEqual(history.visible(at: end, proximity: false).map { $0.screenPercent }, [62])
    }

    func testLongAbsenceStartsFreshReadingsAndPriorWindowExpiresAfterARealDay() {
        var history = EnvironmentHistory()
        history.record(.init(time: base, screen: 37, range: .away), now: base)
        let after = base.addingTimeInterval(30 * EnvironmentHistory.day)
        for index in 0...144 {
            let date = after.addingTimeInterval(60 + Double(index) * 600)
            history.record(.init(time: date, screen: 40, range: .away), now: date,
                           stableClock: true, elapsed: index == 0 ? 60 : 600)
            let visible = history.visible(at: date, proximity: false)
            XCTAssertFalse(visible.isEmpty)
            XCTAssertTrue(visible.allSatisfy { $0.screenPercent == 40 })
            XCTAssertTrue(visible.allSatisfy { (0..<86_400).contains(date.timeIntervalSince($0.time)) })
        }
        XCTAssertEqual(history.rows.count, 144)
        XCTAssertTrue(history.visible(at: base.addingTimeInterval(600), proximity: true).isEmpty)
    }

    func testDisplacedRowsStayIsolatedThroughRepeatedJumpsAndCalendarCorrection() throws {
        var history = EnvironmentHistory()
        let oldest = EnvironmentEntry(time: base, screen: 10, range: .away)
        history.record(oldest, now: base)
        let last = base.addingTimeInterval(22 * 3600)
        history.record(.init(time: last, screen: 12, range: .unknown), now: last)
        for gap in [3, 300, 900] {
            let wrong = last.addingTimeInterval(Double(gap * 3600))
            history.record(.init(time: wrong, screen: 81, range: .unknown), now: wrong,
                           stableClock: true, elapsed: 60)
            XCTAssertFalse(history.visible(at: wrong, proximity: false).contains(oldest))
            XCTAssertEqual(history.visible(at: last.addingTimeInterval(600), proximity: false).first, oldest)
        }
        let restored = last.addingTimeInterval(1200)
        history.record(.init(time: restored, screen: 15, range: .away), now: restored, stableClock: true, elapsed: 600)
        XCTAssertEqual(history.rows.map { $0.screenPercent }, [10, 12, 15])
    }
}
