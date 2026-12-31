import Foundation
import XCTest
@testable import MusePad

final class RoomBehaviorTests: XCTestCase {
    func testOneStopSwipesIgnoreDiagonalAndReadingMovement() {
        let longSwipe = RoomMovement(dx: -1500, dy: 5, viewWidth: 1024)
        XCTAssertEqual(longSwipe.position(from: .widgets), .center)
        XCTAssertEqual(longSwipe.position(from: .center), .chat)
        XCTAssertEqual(longSwipe.position(from: .chat), .chat)
        XCTAssertEqual(RoomMovement(dx: 90, dy: 77, viewWidth: 1200), .none)
        XCTAssertEqual(RoomMovement(dx: 9, dy: 1, viewWidth: 320), .none)
        XCTAssertEqual(RoomMovement(dx: -12, dy: -130, viewWidth: 680), .next)
        XCTAssertEqual(RoomMovement.next.position(from: .chat), .chat)
        XCTAssertEqual(RoomMovement.previous.page(from: 0, count: 4), 3)
        XCTAssertEqual(RoomMovement.next.page(from: 3, count: 4), 0)
        XCTAssertNil(RoomMovement.next.page(from: 0, count: 0))
    }

    func testPanoramaIsNeverStretchedOrExposed() {
        for (w,h) in [(1194.0,834.0), (834,1194), (320,700), (640,300), (1366,1024)] {
            for p in RoomPanel.allCases {
                let art = PanoramaFrame(width: w, height: h, panel: p)
                XCTAssertEqual(art.width / art.height, 2, accuracy: 0.0001)
                XCTAssertGreaterThanOrEqual(art.width + 0.001, w + 2 * abs(art.offsetX))
                XCTAssertGreaterThanOrEqual(art.height + 0.001, h + 2 * abs(art.offsetY))
                if p == .center {
                    XCTAssertEqual(art.offsetX, 0)
                    XCTAssertEqual(art.offsetY, 0)
                } else if w >= 750, w > h {
                    XCTAssertGreaterThan(abs(art.offsetX), w * 0.2)
                }
            }
        }
    }

    func testTimerKeepsTimeAcrossPersistencePauseResumeAndExpiry() throws {
        let start = Date(timeIntervalSinceReferenceDate: 1_000_000)
        var timer = CabinTimer()
        timer.choose(0)
        XCTAssertEqual(timer.minutes, 1)
        timer.start(at: start)
        timer.choose(9)
        XCTAssertEqual(timer.minutes, 1)
        timer.pause(at: start.addingTimeInterval(22.5))
        timer = try JSONDecoder().decode(CabinTimer.self, from: JSONEncoder().encode(timer))
        XCTAssertEqual(timer.seconds(at: start.addingTimeInterval(200)), 38)
        timer.start(at: start.addingTimeInterval(200))
        XCTAssertFalse(timer.finished(at: start.addingTimeInterval(237.4)))
        XCTAssertTrue(timer.finished(at: start.addingTimeInterval(237.5)))
        XCTAssertEqual(timer.seconds(at: start.addingTimeInterval(18_000)), 0)
        timer.reset()
        XCTAssertEqual(timer.minutes, 1)
        XCTAssertFalse(timer.started)
        timer.cancel()
        XCTAssertEqual(timer.minutes, 5)
    }

    func testCenteringDoesNotRestartSleepAndProtectedPanelsStayPut() {
        let start = Date.now
        var idle = RoomInactivity(now: start)
        XCTAssertEqual(idle.event(at: start.addingTimeInterval(59), sleepMinutes: 10, protected: false), .stay)
        XCTAssertEqual(idle.event(at: start.addingTimeInterval(60), sleepMinutes: 10, protected: false), .recenter)
        XCTAssertEqual(idle.event(at: start.addingTimeInterval(599), sleepMinutes: 10, protected: false), .stay)
        XCTAssertEqual(idle.event(at: start.addingTimeInterval(600), sleepMinutes: 10, protected: true), .stay)
        XCTAssertEqual(idle.event(at: start.addingTimeInterval(600), sleepMinutes: 10, protected: false), .dim)
        XCTAssertEqual(idle.event(at: start.addingTimeInterval(12_000), sleepMinutes: 0, protected: false), .stay)
    }

    func testPasscodeAttemptsPersistBlockAndBackOff() throws {
        var delay = AttemptDelay()
        var now = Date(timeIntervalSinceReferenceDate: 50_000)
        for _ in 0..<4 { delay.failed(at: now) }
        XCTAssertEqual(delay.remaining(at: now), 0)
        for expected in [30, 60, 120, 240, 480, 900, 900] {
            delay.failed(at: now)
            delay = try JSONDecoder().decode(AttemptDelay.self, from: JSONEncoder().encode(delay))
            delay.failed(at: now)
            XCTAssertEqual(delay.remaining(at: now), expected)
            now.addTimeInterval(Double(expected))
        }
        XCTAssertFalse(AttemptDelay.validPIN("123"))
        XCTAssertFalse(AttemptDelay.validPIN("12a4"))
        XCTAssertFalse(AttemptDelay.validPIN("123456789"))
        XCTAssertTrue(AttemptDelay.validPIN("0184"))
    }

    func testClockKeepsHourCycleAndDayPeriodOrderIncludingNoonAndMidnight() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let midnight = Date(timeIntervalSince1970: 0)
        let noon = midnight.addingTimeInterval(12 * 3600)
        let afternoon = midnight.addingTimeInterval(17 * 3600 + 48 * 60)

        formatter.dateFormat = "hh:mm a"
        XCTAssertEqual(CabinTime(midnight, using: formatter).period, "AM")
        XCTAssertEqual(CabinTime(noon, using: formatter).period, "PM")
        let twelve = CabinTime(afternoon, using: formatter)
        XCTAssertEqual(twelve.digits, "05:48")
        XCTAssertEqual(twelve.period, "PM")
        XCTAssertFalse(twelve.prefix)

        formatter.dateFormat = "HH:mm"
        let twentyFour = CabinTime(afternoon, using: formatter)
        XCTAssertEqual(twentyFour.digits, "17:48")
        XCTAssertNil(twentyFour.period)
        formatter.dateFormat = "ah:mm"
        formatter.amSymbol = "午前"
        formatter.pmSymbol = "午後"
        let japanese = CabinTime(afternoon, using: formatter)
        XCTAssertEqual(japanese.digits, "5:48")
        XCTAssertEqual(japanese.period, "午後")
        XCTAssertTrue(japanese.prefix)
    }

    func testWeekHeadingSpansTheDisplayedMonthsAndYearsInEachLanguage() throws {
        let locales = [("en_US", "December", "January"), ("ja_JP", "12月", "1月"),
                       ("zh_Hans_CN", "12月", "1月"), ("zh_Hant_TW", "12月", "1月")]
        for (identifier, december, january) in locales {
            let locale = Locale(identifier: identifier)
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = locale
            calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 14 * 3600))
            calendar.firstWeekday = 1
            let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 31)))
            let week = CabinWeek(containing: date, calendar: calendar, locale: locale)
            XCTAssertEqual(week.days.map { calendar.component(.day, from: $0) }, [27, 28, 29, 30, 31, 1, 2])
            for fragment in ["2026", december, "2027", january] {
                XCTAssertTrue(week.heading.contains(fragment), "\(identifier) \(week.heading)")
            }
            let januaryFirst = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: date))
            let sameWeek = CabinWeek(containing: januaryFirst, calendar: calendar, locale: locale)
            XCTAssertEqual(sameWeek.heading, week.heading)
            XCTAssertEqual(sameWeek.days, week.days)
        }
    }

    func testWeekHeadingStopsAtTheLastLocalDayAndRespectsTheFirstWeekday() throws {
        let locale = Locale(identifier: "en_US")
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 14 * 3600))
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 5, day: 31)))
        calendar.firstWeekday = 2
        let may = CabinWeek(containing: date, calendar: calendar, locale: locale)
        XCTAssertEqual(may.days.map { calendar.component(.day, from: $0) }, [25, 26, 27, 28, 29, 30, 31])
        XCTAssertEqual(may.heading, "May 2026")
        calendar.firstWeekday = 1
        let split = CabinWeek(containing: date, calendar: calendar, locale: locale)
        XCTAssertEqual(split.days.map { calendar.component(.day, from: $0) }, [31, 1, 2, 3, 4, 5, 6])
        XCTAssertTrue(split.heading.contains("May"))
        XCTAssertTrue(split.heading.contains("June"))
        XCTAssertTrue(split.heading.contains("2026"))
    }

    func testLocalLightingChangesAtSixWithoutPersistingPreview() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        for (hour,night) in [(0,true),(5,true),(6,false),(17,false),(18,true),(23,true)] {
            let date = calendar.date(from: DateComponents(year: 2025, month: 1, day: 1, hour: hour))!
            XCTAssertEqual(CabinLight.automatic.night(at: date, calendar: calendar), night)
            XCTAssertTrue(CabinLight.night.night(at: date, calendar: calendar))
            XCTAssertFalse(CabinLight.day.night(at: date, calendar: calendar))
        }
    }

    func testRejectsPartialOrPaddedTokenBeforeAnyAction() {
        XCTAssertNil(EnrollmentInput.token("not a token"))
        XCTAssertNil(EnrollmentInput.token("mgst_" + String(repeating: "=", count: 43)))
        XCTAssertNil(EnrollmentInput.token("mgst_" + String(repeating: "A", count: 42) + "!"))
    }
}

extension RoomBehaviorTests {
    func testIdleReviewClosesAtEarlierOfRestAndFifteenMinutes() {
        let start = ContinuousClock.now
        for (minutes, seconds) in [(0, 900), (5, 300), (10, 600), (30, 900), (60, 900)] {
            let screen = RoomReviewTimer.Screen.sheet(UUID())
            let end = start.advanced(by: .seconds(seconds))
            var timer = RoomReviewTimer()
            timer.show(screen, sleepMinutes: minutes, at: start)
            timer.show(screen, sleepMinutes: minutes, at: end.advanced(by: .seconds(-1)))
            XCTAssertNil(timer.expired(at: end.advanced(by: .milliseconds(-1))))
            timer.input(on: screen, sleepMinutes: minutes, at: end)
            XCTAssertEqual(timer.expired(at: end), screen)
        }
    }

    func testInteractionOnlyExtendsTheCurrentVisibleReview() {
        let start = ContinuousClock.now
        let first = RoomReviewTimer.Screen.widget(UUID())
        let next = RoomReviewTimer.Screen.sheet(UUID())
        var timer = RoomReviewTimer()
        timer.show(first, sleepMinutes: 5, at: start)
        timer.input(on: first, sleepMinutes: 5, at: start.advanced(by: .seconds(200)))
        XCTAssertEqual(timer.deadline, start.advanced(by: .seconds(500)))
        timer.show(next, sleepMinutes: 5, at: start.advanced(by: .seconds(400)))
        timer.input(on: first, sleepMinutes: 5, at: start.advanced(by: .seconds(450)))
        XCTAssertEqual(timer.deadline, start.advanced(by: .seconds(700)))
        timer.show(nil, sleepMinutes: 5, at: start.advanced(by: .seconds(600)))
        XCTAssertNil(timer.deadline)
        XCTAssertNil(timer.expired(at: start.advanced(by: .seconds(1_000))))
    }
}
