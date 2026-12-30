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
