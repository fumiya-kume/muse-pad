import Foundation

/// Minutes on the local wall clock. Never add 86,400 seconds to repeat a date.
struct RoomMinute: Codable, Equatable, Comparable, CustomStringConvertible {
    let minutes: Int

    init(_ text: String) throws {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...2).contains(parts[0].utf8.count), parts[1].utf8.count == 2,
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let hour = Int(parts[0]), let minute = Int(parts[1]), hour < 24, minute < 60 else {
            throw RoomFailure("Expected local time HH:MM")
        }
        minutes = hour * 60 + minute
    }

    init(at date: Date, calendar: Calendar = .autoupdatingCurrent) {
        minutes = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
    }

    private init(minutes: Int) { self.minutes = minutes }

    func shifted(by offset: Int) -> Self {
        Self(minutes: (minutes + offset % 1440 + 1440) % 1440)
    }

    var description: String { String(format: "%02d:%02d", minutes / 60, minutes % 60) }

    func localized(_ locale: Locale = .autoupdatingCurrent) -> String {
        // Use a fixed day and zone so the current day’s DST rules never move
        // a wall-clock label. Wire values always keep the HH:MM format above.
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSinceReferenceDate: Double(minutes) * 60))
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.minutes < rhs.minutes }
}

struct RoomSpan: Codable, Equatable, CustomStringConvertible {
    let from: RoomMinute
    let to: RoomMinute

    init(from: RoomMinute, to: RoomMinute) throws {
        guard from != to else { throw RoomFailure("Use two different times") }
        self.from = from
        self.to = to
    }

    static func window(_ fields: RoomCommand.Object) throws -> Self? {
        if fields["from"] == nil && fields["to"] == nil { return nil }
        guard let from = fields["from"] as? String, let to = fields["to"] as? String else {
            throw RoomFailure("Provide both from and to")
        }
        return try Self(from: RoomMinute(from), to: RoomMinute(to))
    }

    var description: String { "\(from)–\(to)" }
    var localized: String { "\(from.localized()) – \(to.localized())" }

    func contains(_ time: RoomMinute) -> Bool {
        from < to ? time >= from && time < to : time >= from || time < to
    }
}

struct PanelNotice: Codable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let request: String
    let layout: CardLayout
    let span: RoomSpan
    /// ISO weekday, Monday = 1. Empty array means daily.
    let weekdays: [Int]
    let created: Date

    static let dayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    static func weekday(_ iso: Int, short: Bool = false, locale: Locale = .autoupdatingCurrent) -> String {
        guard (1...7).contains(iso) else { return "" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        let names = short ? calendar.shortWeekdaySymbols : calendar.weekdaySymbols
        return names[iso % 7]
    }

    static func dayList(_ weekdays: [Int]) -> String {
        weekdays.compactMap { day -> String? in
            guard (1...7).contains(day) else { return nil }
            return dayNames[day - 1].prefix(3).lowercased()
        }.joined(separator: ",")
    }

    init(_ fields: RoomCommand.Object, at creation: Date) throws {
        id = UUID()
        created = creation
        name = try SpaceInput.name(fields["name"])
        request = try SpaceInput.string(fields["request"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...600).contains(request.count), !request.contains("\0") else {
            throw RoomFailure("Request must have 1 to 600 characters")
        }
        layout = try CardLayout(fields)
        let from = try RoomMinute(SpaceInput.string(fields["time"]))
        let to = try fields["until"].map { try RoomMinute(SpaceInput.string($0)) } ?? from.shifted(by: 180)
        span = try RoomSpan(from: from, to: to)
        var set = Set<Int>()
        if let input = fields["days"] {
            let tokens = try SpaceInput.string(input).lowercased().split { $0.isWhitespace || $0 == "," }
            guard !tokens.isEmpty else { throw RoomFailure("Missing weekdays") }
            for token in tokens {
                guard let i = Self.dayNames.firstIndex(where: {
                    token == $0.lowercased() || token == $0.lowercased().prefix(3)
                }) else { throw RoomFailure("Invalid weekday") }
                set.insert(i + 1)
            }
        }
        weekdays = set.sorted()
    }

    var days: String { Self.dayList(weekdays) }

    var validStoredNotice: Bool {
        (try? SpaceInput.name(name)) == name &&
            request == request.trimmingCharacters(in: .whitespacesAndNewlines) &&
            (1...600).contains(request.count) && !request.contains("\0") &&
            ["left", "right"].contains(layout.side) && ["card", "full"].contains(layout.size) &&
            (0..<1440).contains(span.from.minutes) && (0..<1440).contains(span.to.minutes) &&
            span.from != span.to && weekdays.count <= 7 &&
            weekdays.allSatisfy { (1...7).contains($0) } && weekdays == Set(weekdays).sorted() &&
            created.timeIntervalSinceReferenceDate.isFinite
    }

    var summary: RoomCommand.Object {
        ["name": name, "time": span.from.description, "until": span.to.description,
         "days": days, "side": layout.side, "size": layout.size, "request": request]
    }

    var receipt: RoomCommand.Object {
        ["saved": name, "asks_at": span.from.shifted(by: -10).description, "shows": span.description,
         "days": days.isEmpty ? "every day" : days,
         "note": "For a preview now, send a separate widget. Automatic preparation starts at the next eligible time."]
    }

    var instruction: String {
        """
        Automatic MusePad request. Do not call, ring or send a chat response.
        Prepare \(name) on the \(layout.side), size \(layout.size), CSS \(layout.canvas), from \(span.from) to \(span.to) local time.
        Use widget.save with that daily window or widget.save_data for its existing matching template.
        Keep it private until the display window. Do not use widget.show.
        Requested information follows.
        \(request)
        """
    }

    struct Occurrence: Equatable {
        let day: Int
        let trigger: Date
    }

    enum Timing: Equatable { case early, eligible, expired }

    /// Recalculate a reserved display day in the *current* time zone. The
    /// timestamp of the original reservation may now be an hour too early.
    func timing(for day: Int, at now: Date, zone: TimeZone) -> Timing {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = DateComponents(year: day / 10000, month: day / 100 % 100, day: day % 100)
        guard let date = calendar.date(from: parts),
              let event = occurrence(on: date, in: calendar), event.day == day else { return .expired }
        if now < event.trigger { return .early }
        return now.timeIntervalSince(event.trigger) <= 3600 ? .eligible : .expired
    }

    /// The display day defines both the weekday filter and the durable once-only key.
    func due(at now: Date, after lastDay: Int?, zone: TimeZone = .autoupdatingCurrent) -> Occurrence? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.startOfDay(for: now)
        for offset in [-1, 0, 1] {
            guard let date = calendar.date(byAdding: .day, value: offset, to: today),
                  let event = occurrence(on: date, in: calendar),
                  (0...3600).contains(now.timeIntervalSince(event.trigger)) else { continue }
            if let lastDay, event.day <= lastDay { continue }
            return event
        }
        return nil
    }

    /// A missing civil time advances to the first valid minute. A repeated
    /// time uses its first occurrence, including during preflight checks.
    private func occurrence(on day: Date, in calendar: Calendar) -> Occurrence? {
        let weekday = (calendar.component(.weekday, from: day) + 5) % 7 + 1
        guard weekdays.isEmpty || weekdays.contains(weekday),
              let start = calendar.date(bySettingHour: span.from.minutes / 60,
                                        minute: span.from.minutes % 60, second: 0, of: day,
                                        matchingPolicy: .nextTime, repeatedTimePolicy: .first),
              calendar.isDate(start, inSameDayAs: day) else { return nil }
        let trigger = start.addingTimeInterval(-600)
        guard created <= trigger else { return nil }
        let number = calendar.component(.year, from: day) * 10000 +
            calendar.component(.month, from: day) * 100 + calendar.component(.day, from: day)
        return Occurrence(day: number, trigger: trigger)
    }
}

extension PanelNotice {
    /// Project only upcoming request times. This uses the same display day,
    /// creation cutoff and DST rules as actual dispatch, without claiming a day.
    func upcomingPreparationTimes(after now: Date, lastDay: Int?, zone: TimeZone) -> [Date] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.startOfDay(for: now)
        guard let end = calendar.date(byAdding: .day, value: 7, to: now) else { return [] }
        // A shortly-after-midnight display has its trigger the day before.
        return (0...8).compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: offset, to: today),
                  let event = occurrence(on: day, in: calendar),
                  event.trigger > now, event.trigger <= end,
                  lastDay.map({ event.day > $0 }) ?? true else { return nil }
            return event.trigger
        }
    }
}

extension RoomLibrary {
    /// A single nudge can cover several cards. No name, text or destination
    /// leaves the content service for the notification system.
    func preparationTimes(after now: Date, zone: TimeZone) -> [Date] {
        let dates = notices.flatMap { notice in
            notice.upcomingPreparationTimes(after: now, lastDay: attempted[notice.name], zone: zone)
        }
        return Set(dates).sorted()
    }
}
