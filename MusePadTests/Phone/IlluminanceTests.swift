import Foundation
import XCTest
@testable import MusePad

final class IlluminanceTests: XCTestCase {
    func testStandardLittleEndianHundredthsAndUnknownValue() throws {
        XCTAssertEqual(Illuminance.characteristic, "2AFB")
        for (bytes, amount, text) in [
            (Data([0, 0, 0]), 0.0, "0"),
            (Data([1, 0, 0]), 0.01, "0.01"),
            (Data([5, 0, 0]), 0.05, "0.05"),
            (Data([0xFA, 0, 0]), 2.5, "2.5"),
            (Data([0x39, 0x30, 0]), 123.45, "123.45"),
            (Data([0xFE, 0xFF, 0xFF]), 167_772.14, "167772.14")
        ] {
            let value = try XCTUnwrap(Illuminance(bytes: bytes))
            XCTAssertEqual(value.lux, amount, accuracy: 0.00001)
            XCTAssertEqual(value.csv, text)
            XCTAssertEqual(Illuminance(lux: value.lux), value)
        }
        for invalid in [Data(), Data([0]), Data([1, 0]), Data([1, 0, 0, 0]), Data([255, 255, 255])] {
            XCTAssertNil(Illuminance(bytes: invalid))
        }
        for invalid in [-0.01, 167_772.15, Double.infinity, Double.nan] {
            XCTAssertNil(Illuminance(lux: invalid))
        }
    }

    func testPartialReadingsRemainIndependentInCurrentAndHistoryResponses() throws {
        let start = Date(timeIntervalSince1970: 1_735_689_600)
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        var history = EnvironmentHistory()
        for (offset, lux, screen) in [(0, 0.0 as Double?, nil as Int?), (600, 1.07, 0), (1200, nil, 73)] {
            let at = start.addingTimeInterval(Double(offset))
            let entry = EnvironmentEntry(time: at, lightLux: lux, screen: screen, range: .away)
            XCTAssertEqual(entry.lightResult["light_lux"] as? Double, lux)
            XCTAssertEqual(entry.lightResult["screen_percent"] as? Int, screen)
            XCTAssertEqual(entry.lightResult["light_lux"] is NSNull, lux == nil)
            XCTAssertEqual(entry.lightResult["screen_percent"] is NSNull, screen == nil)
            history.record(entry, now: at)
        }
        let bytes = try PropertyListEncoder().encode(history)
        let decoded = try PropertyListDecoder().decode(EnvironmentHistory.self, from: bytes)
        let now = start.addingTimeInterval(1200)
        let output = decoded.result(at: now, logging: true, proximity: false, zone: zone)
        XCTAssertEqual(output["csv"] as? String,
                       "time,light_lux,screen_percent\n01-01 00:00,0,\n01-01 00:10,1.07,0\n01-01 00:20,,73")
        let hidden = decoded.result(at: now, logging: true, proximity: false, zone: zone, includeIlluminance: false)
        XCTAssertEqual(hidden["csv"] as? String,
                       "time,light_lux,screen_percent\n01-01 00:00,,\n01-01 00:10,,0\n01-01 00:20,,73")
        XCTAssertEqual(Set(decoded.result(at: now, logging: false, proximity: false).keys), ["logging"])
    }

    func testClearingMeterAlsoStripsRetainedClockRecoveryWindows() throws {
        let first = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let second = first.addingTimeInterval(3 * EnvironmentHistory.day)
        var history = EnvironmentHistory()
        history.record(.init(time: first, lightLux: 12.34, screen: 30, range: .away), now: first)
        history.record(.init(time: second, lightLux: 78.91, screen: 40, range: .unknown),
                       now: second, stableClock: true, elapsed: 60)
        XCTAssertEqual(history.visible(at: first, proximity: false).first?.lightLux, 12.34)
        history.removeIlluminance()
        let saved = try JSONEncoder().encode(history)
        let restored = try JSONDecoder().decode(EnvironmentHistory.self, from: saved)
        for (date, percent, range) in [(first, 30, PhoneRange.away), (second, 40, .unknown)] {
            let row = try XCTUnwrap(restored.visible(at: date, proximity: false).first)
            XCTAssertNil(row.lightLux)
            XCTAssertEqual(row.screenPercent, percent)
            XCTAssertEqual(row.proximity, range)
        }
    }
}
